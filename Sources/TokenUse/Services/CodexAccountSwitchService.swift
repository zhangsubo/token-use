import Foundation

/// Codex 本机系统账号自托管与一键切换服务：
/// 1. 所有 OAuth 账号统一托管在 `~/Library/Application Support/com.tokenuse.app/managed-codex-homes/<id>/auth.json`（`0o600`）；
/// 2. 自动同步并备份 `$CODEX_HOME/auth.json`，确保切换或外部 CLI 刷新后 Token 始终在托管库与系统活跃文件之间保持一致；
/// 3. 将目标账号的 OAuth `tokens`（含工作区 `account_id`）写入临时文件并设置 `0o600` 权限，再原子替换 `$CODEX_HOME/auth.json`。
enum CodexAccountSwitchService {
    enum SwitchError: LocalizedError {
        case unsupportedAccountType
        case missingSourceCredentials
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedAccountType:
                return "仅支持切换 ChatGPT OAuth 类型的 Codex 账号"
            case .missingSourceCredentials:
                return "未能读取目标 Codex 账号的 OAuth 凭证"
            case .writeFailed(let detail):
                return "写入 ~/.codex/auth.json 失败: \(detail)"
            }
        }
    }

    static func codexHomeDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let env = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            let expanded = env.hasPrefix("~/")
                ? home.appendingPathComponent(String(env.dropFirst(2))).path
                : env
            return URL(fileURLWithPath: expanded)
        }
        return home.appendingPathComponent(".codex")
    }

    static func managedHomesDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("com.tokenuse.app/managed-codex-homes", isDirectory: true)
    }

    /// 规范化生成稳定的 Codex 账号 ID（无论当前处于 `~/.codex/auth.json` 还是托管目录，ID 始终一致，不丢失用户覆盖配置）
    static func canonicalAccountId(chatgptAccountId: String?, fallbackSeed: String) -> String {
        let normalizedAcct = chatgptAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let seed = (normalizedAcct?.isEmpty == false)
            ? normalizedAcct!
            : fallbackSeed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "auto.codex.oauth.\(AccountDiscoveryService.shortHash(seed))"
    }

    /// 计算一份 auth.json 凭证的新鲜度时间戳（用于防止旧副本覆盖较新已旋转的 Token）
    static func authFreshnessDate(in root: [String: Any]) -> Date {
        var best = Date.distantPast
        if let lastRefresh = root["last_refresh"] as? String {
            if let d = FastDateParser.parseISO8601(lastRefresh) {
                best = max(best, d)
            } else {
                let fmt = ISO8601DateFormatter()
                fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let d = fmt.date(from: lastRefresh) ?? ISO8601DateFormatter().date(from: lastRefresh) {
                    best = max(best, d)
                }
            }
        }
        if let tokens = root["tokens"] as? [String: Any],
           let access = tokens["access_token"] as? String,
           let exp = AccountDiscoveryService.extractJWTExpiration(access) {
            best = max(best, exp)
        }
        return best
    }

    /// 在托管目录中查找匹配的 `auth.json` 路径；找不到则返回标准化的新建路径
    static func managedAuthURL(matching chatgptAccountId: String?, fallbackSeed: String) -> URL {
        let managedDir = managedHomesDirectory()
        let normalizedTarget = chatgptAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let target = normalizedTarget, !target.isEmpty,
           let folders = try? FileManager.default.contentsOfDirectory(at: managedDir, includingPropertiesForKeys: nil) {
            for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let authFile = folder.appendingPathComponent("auth.json")
                guard let root = AccountDiscoveryService.readJSONDictionary(at: authFile),
                      let tokens = root["tokens"] as? [String: Any] else { continue }
                let acctId = (tokens["account_id"] as? String)
                    ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(tokens["access_token"] as? String)
                    ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(tokens["id_token"] as? String)
                if acctId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target {
                    return authFile
                }
            }
        }

        let seed = (normalizedTarget?.isEmpty == false)
            ? normalizedTarget!
            : fallbackSeed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let folderName = "codex-\(AccountDiscoveryService.shortHash(seed))"
        return managedDir
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("auth.json")
    }

    static func writeAuthPayloadAtomically(_ payload: [String: Any], to destURL: URL) throws {
        let fm = FileManager.default
        let dir = destURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let tmpURL = dir.appendingPathComponent(".\(destURL.lastPathComponent).tokenuse-\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmpURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: destURL)
            }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw SwitchError.writeFailed(error.localizedDescription)
        }
    }

    /// 保存或更新 OAuth 登录凭证到 TokenUse 自托管库；若该账号当前活跃则同步写入 `$CODEX_HOME/auth.json`
    @discardableResult
    static func saveManagedAccountAuth(
        payload: [String: Any],
        chatgptAccountId: String?,
        email: String?,
        alsoUpdateLiveIfActive: Bool = true,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> URL {
        let destURL = managedAuthURL(
            matching: chatgptAccountId,
            fallbackSeed: email ?? UUID().uuidString
        )
        try writeAuthPayloadAtomically(payload, to: destURL)

        if alsoUpdateLiveIfActive,
           let targetId = chatgptAccountId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !targetId.isEmpty,
           let liveId = currentActiveIdentity(home: home).chatgptAccountId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           liveId == targetId {
            let liveAuthURL = codexHomeDirectory(home: home).appendingPathComponent("auth.json")
            try? writeAuthPayloadAtomically(payload, to: liveAuthURL)
        }
        return destURL
    }

    /// 将当前 `$CODEX_HOME/auth.json` 的活跃 OAuth 登录态同步到托管库（仅当不存在或本地较新时覆盖）
    @discardableResult
    static func syncLiveAuthToManagedStore(
        liveRoot: [String: Any],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        guard let tokens = liveRoot["tokens"] as? [String: Any],
              let refresh = tokens["refresh_token"] as? String,
              !refresh.isEmpty else {
            return nil
        }
        let accessToken = tokens["access_token"] as? String
        let idToken = tokens["id_token"] as? String
        let acctId = (tokens["account_id"] as? String)
            ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(accessToken)
            ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(idToken)
        let email = AccountDiscoveryService.extractEmailFromJWT(idToken)
            ?? AccountDiscoveryService.extractEmailFromJWT(accessToken)

        let destURL = managedAuthURL(
            matching: acctId,
            fallbackSeed: email ?? "default"
        )

        if let existingRoot = AccountDiscoveryService.readJSONDictionary(at: destURL),
           let existingTokens = existingRoot["tokens"] as? [String: Any],
           let existingRefresh = existingTokens["refresh_token"] as? String,
           !existingRefresh.isEmpty {
            let existingFresh = authFreshnessDate(in: existingRoot)
            let liveFresh = authFreshnessDate(in: liveRoot)
            if existingFresh > liveFresh {
                return destURL
            }
        }

        try? writeAuthPayloadAtomically(liveRoot, to: destURL)
        return destURL
    }

    /// 刷新 Token 后双向镜像：写托管库时若为当前活跃账号同步回写 `~/.codex/auth.json`；写 `~/.codex/auth.json` 时同步托管库
    static func mirrorUpdatedAuthIfNeeded(
        root: [String: Any],
        writtenURL: URL,
        chatgptAccountId: String?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        guard let acctId = chatgptAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !acctId.isEmpty else {
            return
        }
        let writtenPath = writtenURL.standardizedFileURL.path
        let managedDirPath = managedHomesDirectory().standardizedFileURL.path
        let liveAuthURL = codexHomeDirectory(home: home).appendingPathComponent("auth.json")
        let liveAuthPath = liveAuthURL.standardizedFileURL.path

        if writtenPath.hasPrefix(managedDirPath + "/") {
            if currentActiveIdentity(home: home).chatgptAccountId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == acctId {
                try? writeAuthPayloadAtomically(root, to: liveAuthURL)
            }
        } else if writtenPath == liveAuthPath {
            let managedURL = managedAuthURL(matching: acctId, fallbackSeed: acctId)
            try? writeAuthPayloadAtomically(root, to: managedURL)
        }
    }

    /// 判断账号是否存在于 TokenUse 托管目录中
    static func isManagedAccount(_ account: ProviderAccountConfig) -> Bool {
        guard account.provider == .codex, account.authKind == .oauthToken else {
            return false
        }
        let managedPath = managedHomesDirectory().standardizedFileURL.path
        if let credPath = account.credentialFilePath,
           URL(fileURLWithPath: credPath).standardizedFileURL.path.hasPrefix(managedPath + "/") {
            return true
        }
        guard let ext = account.externalAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !ext.isEmpty else {
            return false
        }
        let candidate = managedAuthURL(matching: ext, fallbackSeed: ext)
        return FileManager.default.fileExists(atPath: candidate.path)
    }

    /// 从 TokenUse 托管库中删除非当前活跃的 Codex 账号（绝不删除 `$CODEX_HOME/auth.json`）
    static func deleteManagedAccount(
        _ account: ProviderAccountConfig,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        guard account.provider == .codex, account.authKind == .oauthToken else {
            throw SwitchError.unsupportedAccountType
        }
        let liveAcctId = currentActiveIdentity(home: home).chatgptAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let targetAcctId = account.externalAccountId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let liveAcctId, !liveAcctId.isEmpty, liveAcctId == targetAcctId {
            throw SwitchError.writeFailed("请先切换到其他 Codex 账号后再删除当前活跃账号")
        }

        let fm = FileManager.default
        let managedDir = managedHomesDirectory().standardizedFileURL
        var foldersToDelete: [URL] = []

        if let credPath = account.credentialFilePath {
            let credURL = URL(fileURLWithPath: credPath).standardizedFileURL
            if credURL.path.hasPrefix(managedDir.path + "/") {
                foldersToDelete.append(credURL.deletingLastPathComponent())
            }
        }

        if let targetAcctId, !targetAcctId.isEmpty,
           let folders = try? fm.contentsOfDirectory(at: managedDir, includingPropertiesForKeys: nil) {
            for folder in folders {
                let authFile = folder.appendingPathComponent("auth.json")
                guard let root = AccountDiscoveryService.readJSONDictionary(at: authFile),
                      let tokens = root["tokens"] as? [String: Any] else { continue }
                let acctId = (tokens["account_id"] as? String)
                    ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(tokens["access_token"] as? String)
                    ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(tokens["id_token"] as? String)
                if acctId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetAcctId {
                    foldersToDelete.append(folder.standardizedFileURL)
                }
            }
        }

        var seenPaths = Set<String>()
        for folder in foldersToDelete {
            guard folder.path.hasPrefix(managedDir.path + "/"),
                  seenPaths.insert(folder.path).inserted else { continue }
            if fm.fileExists(atPath: folder.path) {
                try fm.removeItem(at: folder)
            }
        }
    }

    /// 读取当前 `$CODEX_HOME/auth.json` 激活的 `(chatgptAccountId, email)`
    static func currentActiveIdentity(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> (chatgptAccountId: String?, email: String?) {
        let authURL = codexHomeDirectory(home: home).appendingPathComponent("auth.json")
        guard let root = AccountDiscoveryService.readJSONDictionary(at: authURL),
              let tokens = root["tokens"] as? [String: Any] else {
            return (nil, nil)
        }
        let accessToken = tokens["access_token"] as? String
        let idToken = tokens["id_token"] as? String
        let acctId = (tokens["account_id"] as? String)
            ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(accessToken)
            ?? AccountDiscoveryService.extractChatGPTAccountIdFromJWT(idToken)
        let email = AccountDiscoveryService.extractEmailFromJWT(idToken)
            ?? AccountDiscoveryService.extractEmailFromJWT(accessToken)
        return (acctId, email)
    }

    /// 一键将指定 Codex 账号切换为本机当前活跃 `$CODEX_HOME/auth.json` 账号
    static func switchActiveSystemAccount(to target: ProviderAccountConfig) async throws {
        guard target.provider == .codex, target.authKind == .oauthToken else {
            throw SwitchError.unsupportedAccountType
        }

        let codexHome = codexHomeDirectory()
        let liveAuthURL = codexHome.appendingPathComponent("auth.json")

        // 1. 先自动备份当前活跃的 ~/.codex/auth.json 至 managed-codex-homes（防止切走后丢失原账号）
        preserveCurrentLiveAuthIfNeeded(liveAuthURL: liveAuthURL)

        // 2. 提取并确保目标账号拥有可用的 access_token + refresh_token + id_token
        let data = try await ProviderQuotaService.shared.exportCodexAuthJSONData(for: target)

        // 3. 原子写入 0o600 的 auth.json
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let tmpURL = codexHome.appendingPathComponent(".auth.json.tokenuse-\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmpURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
            if FileManager.default.fileExists(atPath: liveAuthURL.path) {
                _ = try FileManager.default.replaceItemAt(liveAuthURL, withItemAt: tmpURL)
            } else {
                try FileManager.default.moveItem(at: tmpURL, to: liveAuthURL)
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: liveAuthURL.path)
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            throw SwitchError.writeFailed(error.localizedDescription)
        }
    }

    private static func preserveCurrentLiveAuthIfNeeded(liveAuthURL: URL) {
        guard let root = AccountDiscoveryService.readJSONDictionary(at: liveAuthURL) else {
            return
        }
        _ = syncLiveAuthToManagedStore(liveRoot: root)
    }
}
