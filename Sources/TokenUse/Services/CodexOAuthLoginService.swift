import Foundation
import CryptoKit
import Darwin
import AppKit
import Security
import os

struct CodexOAuthLoginResult: Sendable {
    let accountId: String
    let chatgptAccountId: String?
    let email: String?
    let planBadge: String?
    let authFilePath: String
    let activatedAsSystemAccount: Bool
}

enum LocalCodexSessionError: LocalizedError {
    case discoveryDisabled
    case unavailable

    var errorDescription: String? {
        switch self {
        case .discoveryDisabled: return "请在「多账号管理」中开启「自动扫描本机配置」。"
        case .unavailable: return "未找到可用的本机 Codex 会话，请使用浏览器登录。"
        }
    }
}

extension CodexOAuthLoginService {
    static func canReuse(_ root: [String: Any], now: Date = Date()) -> Bool {
        guard let tokens = root["tokens"] as? [String: Any] else { return false }
        if let refresh = tokens["refresh_token"] as? String,
           !refresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard let access = tokens["access_token"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let expiry = AccountDiscoveryService.extractJWTExpiration(access) else { return false }
        return expiry > now.addingTimeInterval(60)
    }
}

enum CodexOAuthLoginError: Error, LocalizedError, Sendable {
    case alreadyInProgress
    case portUnavailable(UInt16)
    case timeout
    case oauthRejected(String)
    case invalidCallback(String)
    case tokenExchangeFailed(String)
    case storageFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyInProgress:
            return "已有 Codex 登录流程正在进行中"
        case .portUnavailable(let port):
            return "本地回调端口 \(port) 已被占用，请关闭其他正在登录的 Codex / CLI 进程后重试"
        case .timeout:
            return "等待浏览器授权超时（\(CodexOAuthLoginService.timeoutMinutes) 分钟），请重试"
        case .oauthRejected(let msg):
            return "OpenAI 授权被拒绝: \(msg)"
        case .invalidCallback(let msg):
            return "无效的 OAuth 回调参数: \(msg)"
        case .tokenExchangeFailed(let msg):
            return "换取 Codex OAuth Token 失败: \(msg)"
        case .storageFailed(let msg):
            return "保存 Codex 凭证失败: \(msg)"
        }
    }
}

/// 原生 Swift 6 OpenAI OAuth 2.0 PKCE 浏览器登录服务（完全脱离外部工具，直接托管至 TokenUse）
actor CodexOAuthLoginService {
    static let shared = CodexOAuthLoginService()
    static let timeoutMinutes = 10

    private static let clientId = "app_EMoamEEZ73f0CkXaXp7hrann"
    private static let authorizeEndpoint = "https://auth.openai.com/oauth/authorize"
    private static let tokenEndpoint = "https://auth.openai.com/oauth/token"
    private static let callbackPort: UInt16 = 1455
    private static let redirectURI = "http://localhost:1455/auth/callback"
    private static let scope = "openid profile email offline_access"
    private static let originator = "codex_cli_rs"

    private var isLoginActive = false

    private init() {}

    func performBrowserLogin(activateAfterLogin: Bool = false) async throws -> CodexOAuthLoginResult {
        guard !isLoginActive else {
            throw CodexOAuthLoginError.alreadyInProgress
        }
        isLoginActive = true
        defer { isLoginActive = false }

        let verifier = try Self.randomBase64URL(byteCount: 32)
        let challenge = Self.pkceChallenge(for: verifier)
        let state = try Self.randomBase64URL(byteCount: 24)

        let authorizeURL = try Self.buildAuthorizeURL(challenge: challenge, state: state)
        let listenerSockets = Self.openLoopbackListeners(port: Self.callbackPort)
        guard !listenerSockets.isEmpty else {
            throw CodexOAuthLoginError.portUnavailable(Self.callbackPort)
        }

        let opened = await MainActor.run {
            NSWorkspace.shared.open(authorizeURL)
        }
        if !opened {
            for fd in listenerSockets { Darwin.close(fd) }
            throw CodexOAuthLoginError.invalidCallback("无法调起系统浏览器打开授权页面")
        }

        let code = try await Self.waitForAuthorizationCode(
            listeners: listenerSockets,
            expectedState: state,
            timeoutSeconds: TimeInterval(Self.timeoutMinutes * 60)
        )

        let tokens = try await exchangeAuthorizationCode(code: code, verifier: verifier)
        let idToken = tokens.idToken
        let chatgptAcctId = AccountDiscoveryService.extractChatGPTAccountIdFromJWT(idToken)
            ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(tokens.accessToken)
        let email = AccountDiscoveryService.extractEmailFromJWT(idToken)
            ?? AccountDiscoveryService.extractEmailFromJWT(tokens.accessToken)
        let rawPlan = AccountDiscoveryService.extractChatGPTPlanTypeFromJWT(idToken)
            ?? AccountDiscoveryService.extractChatGPTPlanTypeFromJWT(tokens.accessToken)

        var tokenDict: [String: Any] = [
            "access_token": tokens.accessToken,
            "refresh_token": tokens.refreshToken,
        ]
        if let idToken, !idToken.isEmpty {
            tokenDict["id_token"] = idToken
        }
        if let chatgptAcctId, !chatgptAcctId.isEmpty {
            tokenDict["account_id"] = chatgptAcctId
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let payload: [String: Any] = [
            "auth_mode": "chatgpt",
            "OPENAI_API_KEY": NSNull(),
            "tokens": tokenDict,
            "last_refresh": formatter.string(from: Date()),
        ]

        let hadNoLiveAuth = CodexAccountSwitchService.currentActiveIdentity().chatgptAccountId == nil
        let shouldActivate = activateAfterLogin || hadNoLiveAuth

        let savedURL: URL
        do {
            savedURL = try CodexAccountSwitchService.saveManagedAccountAuth(
                payload: payload,
                chatgptAccountId: chatgptAcctId,
                email: email,
                alsoUpdateLiveIfActive: true
            )
            if shouldActivate {
                let liveAuthURL = CodexAccountSwitchService.codexHomeDirectory().appendingPathComponent("auth.json")
                try CodexAccountSwitchService.writeAuthPayloadAtomically(payload, to: liveAuthURL)
            }
        } catch {
            throw CodexOAuthLoginError.storageFailed(error.localizedDescription)
        }

        let accountId = CodexAccountSwitchService.canonicalAccountId(
            chatgptAccountId: chatgptAcctId,
            fallbackSeed: email ?? savedURL.deletingLastPathComponent().lastPathComponent
        )
        await ProviderQuotaService.shared.invalidateCodexTokenCache(for: accountId)

        return CodexOAuthLoginResult(
            accountId: accountId,
            chatgptAccountId: chatgptAcctId,
            email: email,
            planBadge: Self.formatPlanBadge(rawPlan),
            authFilePath: savedURL.path,
            activatedAsSystemAccount: shouldActivate
        )
    }

    // MARK: - Token Exchange

    private func exchangeAuthorizationCode(
        code: String,
        verifier: String
    ) async throws -> (accessToken: String, refreshToken: String, idToken: String?) {
        guard let url = URL(string: Self.tokenEndpoint) else {
            throw CodexOAuthLoginError.tokenExchangeFailed("Token 端点 URL 无效")
        }

        let formBody = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", Self.redirectURI),
            ("client_id", Self.clientId),
            ("code_verifier", verifier),
        ]
        .map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }
        .joined(separator: "&")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formBody.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String, !accessToken.isEmpty,
              let refreshToken = json["refresh_token"] as? String, !refreshToken.isEmpty else {
            let errDetail: String = {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let desc = json["error_description"] as? String, !desc.isEmpty { return desc }
                    if let err = json["error"] as? String, !err.isEmpty { return err }
                }
                return "HTTP \(status)"
            }()
            throw CodexOAuthLoginError.tokenExchangeFailed(errDetail)
        }

        return (
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: json["id_token"] as? String
        )
    }

    // MARK: - PKCE & URL Helpers

    private static func randomBase64URL(byteCount: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw CodexOAuthLoginError.storageFailed("随机数生成失败 (\(status))")
        }
        return base64URL(Data(bytes))
    }

    private static func pkceChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private static func buildAuthorizeURL(challenge: String, state: String) throws -> URL {
        guard var components = URLComponents(string: authorizeEndpoint) else {
            throw CodexOAuthLoginError.invalidCallback("无法构造授权 URL")
        }
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "originator", value: originator),
        ]
        guard let url = components.url else {
            throw CodexOAuthLoginError.invalidCallback("授权 URL 参数编码失败")
        }
        return url
    }

    private static func formatPlanBadge(_ raw: String?) -> String? {
        guard let raw else { return nil }
        switch raw.lowercased() {
        case "": return nil
        case "prolite": return "Pro 100"
        case "pro": return "Pro 200"
        case "promax": return "Pro 500"
        case "max": return "Max"
        case "plus": return "Plus"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "business": return "Business"
        case "edu": return "Edu"
        case "free": return "Free"
        default: return raw.capitalized
        }
    }

    // MARK: - Loopback HTTP Callback Server (IPv4 127.0.0.1 + IPv6 ::1)

    private static func openLoopbackListeners(port: UInt16) -> [Int32] {
        var fds: [Int32] = []

        if let v4 = createIPv4Listener(port: port) {
            fds.append(v4)
        }
        if let v6 = createIPv6Listener(port: port) {
            fds.append(v6)
        }
        return fds
    }

    private static func createIPv4Listener(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func createIPv6Listener(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var v6Only: Int32 = 1
        Darwin.setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func waitForAuthorizationCode(
        listeners: [Int32],
        expectedState: String,
        timeoutSeconds: TimeInterval
    ) async throws -> String {
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        for fd in listeners {
                            Darwin.close(fd)
                        }
                    }

                    let deadline = Date().addingTimeInterval(timeoutSeconds)
                    var pollFds = listeners.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }

                    while true {
                        if cancelledFlag.withLock({ $0 }) {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        if Date() >= deadline {
                            continuation.resume(throwing: CodexOAuthLoginError.timeout)
                            return
                        }

                        for idx in pollFds.indices {
                            pollFds[idx].revents = 0
                        }
                        let ready = pollFds.withUnsafeMutableBufferPointer { buf in
                            Darwin.poll(buf.baseAddress, nfds_t(buf.count), 200)
                        }
                        if ready <= 0 {
                            continue
                        }

                        for pfd in pollFds where (pfd.revents & Int16(POLLIN)) != 0 {
                            let clientFD = Darwin.accept(pfd.fd, nil, nil)
                            guard clientFD >= 0 else { continue }

                            let outcome = handleCallbackSocket(clientFD, expectedState: expectedState)
                            Darwin.close(clientFD)

                            switch outcome {
                            case .ignored:
                                continue
                            case .success(let code):
                                continuation.resume(returning: code)
                                return
                            case .failure(let error):
                                continuation.resume(throwing: error)
                                return
                            }
                        }
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    private enum CallbackOutcome {
        case ignored
        case success(String)
        case failure(CodexOAuthLoginError)
    }

    private static func handleCallbackSocket(_ clientFD: Int32, expectedState: String) -> CallbackOutcome {
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 16_384)
        let bytesRead = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard bytesRead > 0,
              let requestText = String(bytes: buffer[..<bytesRead], encoding: .utf8),
              let firstLine = requestText.components(separatedBy: "\r\n").first else {
            return .ignored
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return .ignored }
        let target = String(parts[1])

        guard let components = URLComponents(string: "http://localhost\(target)"),
              components.path == "/auth/callback" else {
            let notFound = "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
            sendHTTPString(notFound, to: clientFD)
            return .ignored
        }

        let items = Dictionary(
            (components.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let val = item.value else { return nil }
                return (item.name, val)
            },
            uniquingKeysWith: { first, _ in first }
        )

        if let oauthErr = items["error"], !oauthErr.isEmpty {
            let desc = items["error_description"] ?? oauthErr
            sendHTMLResponse(
                to: clientFD,
                statusLine: "400 Bad Request",
                title: "OpenAI 授权失败",
                message: "原因：\(escapeHTML(desc))。请返回 TokenUse 重试。"
            )
            return .failure(.oauthRejected(desc))
        }

        guard let state = items["state"], state == expectedState else {
            sendHTMLResponse(
                to: clientFD,
                statusLine: "400 Bad Request",
                title: "OAuth 状态校验失败",
                message: "回调 state 参数不匹配，请关闭此页面并在 TokenUse 重新发起登录。"
            )
            return .failure(.invalidCallback("state 不匹配"))
        }

        guard let code = items["code"], !code.isEmpty else {
            sendHTMLResponse(
                to: clientFD,
                statusLine: "400 Bad Request",
                title: "缺少授权码",
                message: "回调中未包含授权 code，请返回 TokenUse 重试。"
            )
            return .failure(.invalidCallback("缺少授权 code"))
        }

        sendHTMLResponse(
            to: clientFD,
            statusLine: "200 OK",
            title: "Codex 登录成功",
            message: "已保存至 TokenUse，可以关闭此页面并返回菜单栏查看最新额度。"
        )
        return .success(code)
    }

    private static func sendHTMLResponse(to fd: Int32, statusLine: String, title: String, message: String) {
        let html = """
        <!doctype html>
        <html lang="zh-Hans">
        <head>
          <meta charset="utf-8" />
          <title>\(title)</title>
          <style>
            body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0f172a; color: #f8fafc; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }
            .card { background: rgba(255,255,255,0.06); border: 1px solid rgba(255,255,255,0.14); border-radius: 16px; padding: 28px 32px; max-width: 440px; text-align: center; }
            h1 { font-size: 20px; margin: 0 0 10px; }
            p { font-size: 14px; color: #cbd5e1; line-height: 1.6; margin: 0; }
          </style>
        </head>
        <body>
          <div class="card">
            <h1>\(title)</h1>
            <p>\(message)</p>
          </div>
        </body>
        </html>
        """
        let bodyData = Data(html.utf8)
        let header = "HTTP/1.1 \(statusLine)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(bodyData)
        sendData(payload, to: fd)
    }

    private static func sendHTTPString(_ str: String, to fd: Int32) {
        sendData(Data(str.utf8), to: fd)
    }

    private static func sendData(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuf.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), rawBuf.count - totalSent, 0)
                if sent <= 0 { break }
                totalSent += sent
            }
        }
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
