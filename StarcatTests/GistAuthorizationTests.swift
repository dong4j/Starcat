//
//  显式 Gist 补权使用本地 OAuth UI 协议与 Keychain fixture，不启动系统认证窗口。
//

import Foundation
import Testing
@testable import Starcat

@MainActor
@Suite("Gist 同账号补权")
struct GistAuthorizationTests {
    @Test("OAuth 取消和晚到回调保留原会话；新令牌同账号且真实授予 gist 才保存")
    func webAuthorization() async throws {
        let old = GistAPITests.credential.token
        let replacement = "oauth-fixture-upgraded"
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken(old)
        let session = Self.session(keychain)
        let web = GistWebFixture()
        let api = GistFixtureProtocol.api { request in
            let isUpgraded = request.value(forHTTPHeaderField: "Authorization") == "Bearer \(replacement)"
            let scopes = isUpgraded ? "user,public_repo,gist,notifications" : "user,public_repo,notifications"
            return (200, ["X-OAuth-Scopes": scopes], Data(#"{"id":7}"#.utf8))
        }
        var requested: [String] = []
        let authorization = GistAuthorization(session: session, api: api, webSession: web) {
            requested = $0
            return MockGithubOAuthService(simulatedDelay: 0, mockToken: replacement)
        }
        authorization.authorize()
        try await GistServiceTests.waitUntil { web.callback != nil }
        #expect(requested.contains("gist") && requested.contains("notifications"))
        let callback = try #require(web.callback)
        let url = try web.resultURL()
        authorization.cancel()
        callback(.success(url))
        #expect(try keychain.loadGithubToken() == old)
        #expect(session.state.user?.id == 7 && session.gistCredentialRevision == 0)

        authorization.authorize()
        try await GistServiceTests.waitUntil { web.callback != nil }
        let next = try web.resultURL()
        web.callback?(.success(next))
        try await GistServiceTests.waitUntil { !authorization.isAuthorizing }
        #expect(try keychain.loadGithubToken() == replacement)
        #expect(session.state.user?.id == 7 && session.gistCredentialRevision == 1)
    }

    @Test("PAT 权限不足或身份不同不会替换，成功后仅推进凭据代次")
    func patAuthorization() async throws {
        let old = "ghp_fixture_old"
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken(old)
        let session = Self.session(keychain)
        let api = GistFixtureProtocol.api { request in
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            switch authorization {
            case "Bearer ghp_fixture_other":
                return (200, ["X-OAuth-Scopes": "gist"], Data(#"{"id":18}"#.utf8))
            case "Bearer ghp_fixture_good":
                return (200, ["X-OAuth-Scopes": "gist"], Data(#"{"id":7}"#.utf8))
            default:
                return (200, ["X-OAuth-Scopes": "user"], Data(#"{"id":7}"#.utf8))
            }
        }
        let authorization = GistAuthorization(session: session, api: api, webSession: GistWebFixture())
        authorization.replacePAT("ghp_fixture_missing")
        try await GistServiceTests.waitUntil { !authorization.isAuthorizing }
        #expect(authorization.error == .missingScope)
        #expect(try keychain.loadGithubToken() == old)
        authorization.replacePAT("ghp_fixture_other")
        try await GistServiceTests.waitUntil { !authorization.isAuthorizing }
        #expect(authorization.error == .accountChanged)
        #expect(try keychain.loadGithubToken() == old)
        authorization.replacePAT("ghp_fixture_good")
        try await GistServiceTests.waitUntil { !authorization.isAuthorizing }
        #expect(authorization.error == nil)
        #expect(try keychain.loadGithubToken() == "ghp_fixture_good")
        #expect(session.state.user?.id == 7 && session.gistCredentialRevision == 1)
    }

    private static func session(_ keychain: InMemoryKeychain) -> AuthSession {
        let session = AuthSession(oauthService: MockGithubOAuthService(), apiClient: MockGitHubAPIClient(),
                                  keychain: keychain, distributionGate: DistributionGate(channel: .direct))
        session.state = .authenticated(user: .init(id: 7, login: "fixture", name: nil, avatarUrl: nil))
        return session
    }
}

/// 模拟系统认证返回，提供旧回调保留能力以验证取消竞争。
@MainActor
private final class GistWebFixture: WebAuthenticationSessionProviding {
    var callback: (@MainActor @Sendable (Result<URL, WebAuthenticationSessionError>) -> Void)?
    private var authorizationURL: URL?

    func start(
        authorizationURL: URL, callbackURLScheme: String,
        completion: @escaping @MainActor @Sendable (Result<URL, WebAuthenticationSessionError>) -> Void
    ) throws {
        self.authorizationURL = authorizationURL
        callback = completion
    }

    func cancel() { callback = nil }

    func resultURL() throws -> URL {
        let start = try #require(authorizationURL)
        let state = try #require(URLComponents(url: start, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "state" }?.value)
        return try #require(URL(string: "starcat://callback?code=fixture&state=\(state)"))
    }
}
