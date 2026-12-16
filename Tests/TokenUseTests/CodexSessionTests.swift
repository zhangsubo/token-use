import Foundation
import Testing
@testable import TokenUse

struct CodexSessionTests {
    @Test func browserWindow() {
        #expect(CodexOAuthLoginService.timeoutMinutes == 10)
        #expect(CodexOAuthLoginError.timeout.localizedDescription.contains("10 分钟"))
    }

    @Test func localCredentials() {
        let now = Date(timeIntervalSince1970: 1000)
        func usable(_ tokens: [String: String]) -> Bool {
            CodexOAuthLoginService.canReuse(["tokens": tokens], now: now)
        }
        #expect(!CodexOAuthLoginService.canReuse([:]))
        #expect(!usable([:]))
        #expect(!usable(["refresh_token": "  "]))
        #expect(!usable(["access_token": UUID().uuidString]))
        #expect(usable(["refresh_token": UUID().uuidString]))
    }

    @Test(arguments: [999, 1060, 1061])
    func accessLifetime(expiry: Int) throws {
        let payload = try JSONSerialization.data(withJSONObject: ["exp": expiry]).base64EncodedString()
        let now = Date(timeIntervalSince1970: 1000)
        var tokens = ["access_token": ["header", payload, "signature"].joined(separator: ".")]
        #expect(CodexOAuthLoginService.canReuse(["tokens": tokens], now: now) == (expiry > 1060))
        tokens["refresh_token"] = UUID().uuidString
        #expect(CodexOAuthLoginService.canReuse(["tokens": tokens], now: now))
    }
}
