//
//  ProjectAccessSessionTests.swift
//  StarcatTests
//
//  验证独立授权状态、凭据轮换、撤销和 OAuth fallback 不互相污染。
//

import Foundation
import Testing
@testable import Starcat

@Suite("ProjectAccessSession")
struct ProjectAccessSessionTests {
    private final class MockOAuth: ProjectAccessOAuthServiceProtocol, @unchecked Sendable {
        var beginResult = ProjectAccessAuthorizationInfo(
            authorizationURL: URL(
                string: "https://github.com/apps/starcat-for-github/installations/new?state=test"
            )!,
            expiresAt: Date(timeIntervalSince1970: 10_900)
        )
        var credential: ProjectAccessCredential
        var refreshed: ProjectAccessCredential
        var refreshError: ProjectAccessOAuthError?
        var refreshDelayNanoseconds: UInt64 = 0
        var revokeError: ProjectAccessOAuthError?
        private(set) var refreshInputs: [String] = []
        private(set) var revokedTokens: [String] = []
        private(set) var beginModes: [ProjectAccessAuthorizationMode] = []
        private(set) var resetCallCount = 0

        init(credential: ProjectAccessCredential, refreshed: ProjectAccessCredential? = nil) {
            self.credential = credential
            self.refreshed = refreshed ?? credential
        }

        func beginAuthorization(
            mode: ProjectAccessAuthorizationMode
        ) async throws -> ProjectAccessAuthorizationInfo {
            beginModes.append(mode)
            return beginResult
        }
        func exchangeCallback(_ callbackURL: URL) async throws -> ProjectAccessCredential {
            credential
        }
        func refreshCredential(using refreshToken: String) async throws -> ProjectAccessCredential {
            refreshInputs.append(refreshToken)
            if refreshDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: refreshDelayNanoseconds)
            }
            if let refreshError { throw refreshError }
            return refreshed
        }
        func revokeAuthorization(accessToken: String) async throws {
            if let revokeError { throw revokeError }
            revokedTokens.append(accessToken)
        }
        func reset() async {
            resetCallCount += 1
        }
    }

    /// 项目权限测试使用独立替身，验证安装页和 callback 都经过发起进程的系统认证会话。
    @MainActor
    private final class MockProjectWebAuthenticationSession:
        WebAuthenticationSessionProviding
    {
        private(set) var authorizationURL: URL?
        private(set) var callbackURLScheme: String?
        private(set) var cancelCallCount = 0
        var startError: WebAuthenticationSessionError?
        private var completion: (@MainActor @Sendable (
            Result<URL, WebAuthenticationSessionError>
        ) -> Void)?

        func start(
            authorizationURL: URL,
            callbackURLScheme: String,
            completion: @escaping @MainActor @Sendable (
                Result<URL, WebAuthenticationSessionError>
            ) -> Void
        ) throws {
            if let startError {
                throw startError
            }
            self.authorizationURL = authorizationURL
            self.callbackURLScheme = callbackURLScheme
            self.completion = completion
        }

        func cancel() {
            cancelCallCount += 1
            completion = nil
        }

        func complete(with result: Result<URL, WebAuthenticationSessionError>) {
            let completion = completion
            self.completion = nil
            completion?(result)
        }
    }

    @MainActor
    private final class ConnectionResultRecorder {
        var value: ProjectAccessConnectionResult?
    }

    @MainActor
    private final class MockConnectionHistory: ProjectAccessConnectionHistoryStoring {
        private var completedUserIDs: Set<Int64>

        init(hasCompletedAuthorization: Bool, userID: Int64 = 7) {
            completedUserIDs = hasCompletedAuthorization ? [userID] : []
        }

        func hasCompletedAuthorization(for userID: Int64) -> Bool {
            completedUserIDs.contains(userID)
        }

        func markAuthorizationCompleted(for userID: Int64) {
            completedUserIDs.insert(userID)
        }
    }

    private let now = Date(timeIntervalSince1970: 10_000)
    private let callbackURL = URL(
        string: "starcat://github-app/callback?code=code&state=test"
    )!

    private func credential(
        token: String,
        accessOffset: TimeInterval,
        refreshToken: String? = "refresh",
        refreshOffset: TimeInterval? = 10_000
    ) -> ProjectAccessCredential {
        ProjectAccessCredential(
            accessToken: token,
            accessExpiresAt: now.addingTimeInterval(accessOffset),
            refreshToken: refreshToken,
            refreshExpiresAt: refreshOffset.map { now.addingTimeInterval($0) }
        )
    }

    private func storedCredential(
        _ keychain: InMemoryKeychain,
        _ credential: ProjectAccessCredential
    ) throws {
        let data = try JSONEncoder().encode(credential)
        try keychain.storeProjectAccessCredential(String(decoding: data, as: UTF8.self))
    }

    @Test("授权历史按 GitHub 用户隔离并迁移旧全局标记")
    @MainActor
    func connectionHistoryIsScopedByUser() {
        let suiteName = "ProjectAccessSessionTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("无法创建隔离的 UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacyKey = "projectAccess.history.legacy"
        defaults.set(true, forKey: legacyKey)
        let history = UserDefaultsProjectAccessConnectionHistory(
            defaults: defaults,
            keyPrefix: "projectAccess.history.user",
            legacyKey: legacyKey,
            persistenceEnabled: true
        )

        // 旧版全局标记只迁移给首次读取的当前用户，不能泄漏给后续切换的账号。
        #expect(history.hasCompletedAuthorization(for: 11))
        #expect(!history.hasCompletedAuthorization(for: 22))

        history.markAuthorizationCompleted(for: 22)
        #expect(history.hasCompletedAuthorization(for: 22))
    }

    @Test("GitHub App Web Flow 只写项目凭据，不覆盖 OAuth token")
    @MainActor
    func connectionIsIndependentFromMainOAuth() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let oauth = MockOAuth(credential: issued)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-project-access",
            installationCheck: { _, _ in .allRepositories },
            initialUserID: 7,
            verifyAccountID: { _ in 7 },
            now: { self.now }
        )

        let info = try await session.beginConnection(userID: 7)
        #expect(info.authorizationURL.host == "github.com")
        #expect(oauth.beginModes == [.installation])
        #expect(session.state == .awaitingAuthorization)
        try await session.completeConnection(callbackURL: callbackURL, userID: 7)

        #expect(session.state == .connected(expiresAt: issued.accessExpiresAt))
        #expect(try keychain.loadGithubToken() == "oauth-main")
        #expect(try keychain.loadProjectAccessCredential() != nil)
    }

    @Test("安装授权由发起进程的 ASWebAuthenticationSession 完成")
    @MainActor
    func connectionUsesProcessBoundWebAuthenticationSession() async {
        let keychain = InMemoryKeychain()
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let webAuthenticationSession = MockProjectWebAuthenticationSession()
        let recorder = ConnectionResultRecorder()
        let connectionHistory = MockConnectionHistory(hasCompletedAuthorization: false)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            webAuthenticationSession: webAuthenticationSession,
            connectionHistory: connectionHistory,
            isConfigured: true,
            appSlug: "starcat-project-access",
            installationCheck: { _, _ in .allRepositories },
            initialUserID: 7,
            verifyAccountID: { _ in 7 },
            now: { self.now }
        )

        session.startConnection(userID: 7) { recorder.value = $0 }
        await Self.waitUntil { webAuthenticationSession.authorizationURL != nil }

        #expect(
            webAuthenticationSession.authorizationURL?.path
                == "/apps/starcat-for-github/installations/new"
        )
        #expect(
            webAuthenticationSession.callbackURLScheme == AppConstants.oauthCallbackScheme
        )
        #expect(session.state == .awaitingAuthorization)

        webAuthenticationSession.complete(with: .success(callbackURL))
        await Self.waitUntil { recorder.value != nil }

        #expect(recorder.value == .connected(.allRepositories))
        #expect(session.state == .connected(expiresAt: issued.accessExpiresAt))
        let storedCredential = try? keychain.loadProjectAccessCredential()
        #expect(storedCredential != nil)
        #expect(connectionHistory.hasCompletedAuthorization(for: 7))
    }

    @Test("曾连接过的 GitHub App 直接进入重新授权而非安装页")
    @MainActor
    func reconnectUsesExplicitOAuthAuthorization() async {
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let oauth = MockOAuth(credential: issued)
        oauth.beginResult = ProjectAccessAuthorizationInfo(
            authorizationURL: URL(
                string:
                    "https://github.com/login/oauth/authorize?client_id=client&state=test"
            )!,
            expiresAt: now.addingTimeInterval(900)
        )
        let webAuthenticationSession = MockProjectWebAuthenticationSession()
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: InMemoryKeychain(),
            webAuthenticationSession: webAuthenticationSession,
            connectionHistory: MockConnectionHistory(hasCompletedAuthorization: true),
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.startConnection(userID: 7) { _ in }
        await Self.waitUntil { webAuthenticationSession.authorizationURL != nil }

        #expect(oauth.beginModes == [.reauthorization])
        #expect(webAuthenticationSession.authorizationURL?.path == "/login/oauth/authorize")
    }

    @Test("断开重试可以强制进入重新授权")
    @MainActor
    func disconnectRetryOverridesInstallationMode() async throws {
        let issued = credential(token: "project", accessOffset: 3_600)
        let oauth = MockOAuth(credential: issued)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: InMemoryKeychain(),
            connectionHistory: MockConnectionHistory(hasCompletedAuthorization: false),
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        _ = try await session.beginConnection(
            userID: 7,
            modeOverride: .reauthorization
        )

        #expect(oauth.beginModes == [.reauthorization])
    }

    @Test("关闭项目授权系统窗口按正常取消处理")
    @MainActor
    func systemAuthenticationCancellationResetsConnection() async {
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let oauth = MockOAuth(credential: issued)
        let webAuthenticationSession = MockProjectWebAuthenticationSession()
        let recorder = ConnectionResultRecorder()
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: InMemoryKeychain(),
            webAuthenticationSession: webAuthenticationSession,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.startConnection(userID: 7) { recorder.value = $0 }
        await Self.waitUntil { webAuthenticationSession.authorizationURL != nil }
        webAuthenticationSession.complete(with: .failure(.cancelled))
        await Self.waitUntil { recorder.value != nil }

        #expect(recorder.value == .cancelled)
        #expect(session.state == .disconnected)
        #expect(oauth.resetCallCount == 1)
    }

    @Test("项目权限取消只关闭自己的系统认证会话")
    @MainActor
    func explicitCancellationStopsProjectWebSession() async {
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let webAuthenticationSession = MockProjectWebAuthenticationSession()
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: InMemoryKeychain(),
            webAuthenticationSession: webAuthenticationSession,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.startConnection(userID: 7) { _ in }
        await Self.waitUntil { webAuthenticationSession.authorizationURL != nil }
        await session.cancelConnection()

        #expect(webAuthenticationSession.cancelCallCount == 1)
        #expect(session.state == .disconnected)
    }

    @Test("系统认证窗口启动失败会清理待授权状态")
    @MainActor
    func systemAuthenticationStartFailureResetsOAuthState() async {
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let oauth = MockOAuth(credential: issued)
        let webAuthenticationSession = MockProjectWebAuthenticationSession()
        webAuthenticationSession.startError = .failed(message: "presentation unavailable")
        let recorder = ConnectionResultRecorder()
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: InMemoryKeychain(),
            webAuthenticationSession: webAuthenticationSession,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.startConnection(userID: 7) { recorder.value = $0 }
        await Self.waitUntil { recorder.value != nil }

        #expect(recorder.value == .failed)
        #expect(session.state == .failed(.unknown))
        #expect(oauth.resetCallCount == 1)
    }

    @Test("Web Flow 成功但未安装 App 时保留凭据并回退 Public 项目")
    @MainActor
    func missingInstallationPreservesCredentialAndFallsBack() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-project-access",
            installationCheck: { _, _ in .notInstalled },
            initialUserID: 7,
            verifyAccountID: { _ in 7 },
            now: { self.now }
        )

        _ = try await session.beginConnection(userID: 7)
        try await session.completeConnection(callbackURL: callbackURL, userID: 7)

        #expect(session.state == .installationRequired)
        #expect(try keychain.loadProjectAccessCredential() != nil)

        let route = try await ProjectCredentialRouter(
            projectAccessSession: session,
            keychain: keychain
        ).resolve()
        #expect(route.authorizationSource == .oauth)
        #expect(route.accessToken == "oauth-main")
    }

    @Test("完成安装后可复查并直接进入已连接状态")
    @MainActor
    func installationCanBeRecheckedWithoutDeviceFlow() async throws {
        let keychain = InMemoryKeychain()
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        try storedCredential(keychain, issued)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-project-access",
            installationCheck: { token, slug in
                token == "ghu-project" && slug == "starcat-project-access"
                    ? .allRepositories
                    : .notInstalled
            },
            initialUserID: 7,
            now: { self.now }
        )

        let access = try await session.refreshInstallationState()

        #expect(access == .allRepositories)
        #expect(session.state == .connected(expiresAt: issued.accessExpiresAt))
    }

    @Test("指定仓库安装范围映射为部分授权")
    @MainActor
    func selectedRepositoriesMapToPartialAuthorization() async throws {
        let keychain = InMemoryKeychain()
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        try storedCredential(keychain, issued)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-for-github",
            installationCheck: { _, _ in .selectedRepositories },
            initialUserID: 7,
            now: { self.now }
        )

        let access = try await session.refreshInstallationState()

        #expect(access == .selectedRepositories)
        #expect(session.state == .partialAuthorization)
    }

    @Test("项目授权状态使用明确的图标与语义色")
    func projectAccessStatePresentationIsConsistent() {
        #expect(ProjectAccessState.disconnected.statusSymbolName == "lock.shield")
        #expect(ProjectAccessState.disconnected.statusTone == .neutral)

        #expect(
            ProjectAccessState.connected(expiresAt: nil).statusSymbolName
                == "checkmark.circle.fill"
        )
        #expect(ProjectAccessState.connected(expiresAt: nil).statusTone == .success)

        #expect(ProjectAccessState.connecting.statusTone == .active)
        #expect(ProjectAccessState.awaitingAuthorization.statusTone == .active)
        #expect(ProjectAccessState.partialAuthorization.statusTone == .warning)
        #expect(ProjectAccessState.organizationApprovalPending.statusTone == .warning)
        #expect(ProjectAccessState.revoked.statusTone == .failure)
        #expect(ProjectAccessState.disconnectionFailed(.network).statusTone == .failure)
        #expect(ProjectAccessState.failed(.network).statusTone == .failure)
    }

    @Test("安装校验断网时保留凭据并进入可重试状态")
    @MainActor
    func installationCheckFailureKeepsCredential() async throws {
        let keychain = InMemoryKeychain()
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-project-access",
            installationCheck: { _, _ in
                throw NetworkError.transport(underlying: URLError(.notConnectedToInternet))
            },
            initialUserID: 7,
            verifyAccountID: { _ in 7 },
            now: { self.now }
        )

        _ = try await session.beginConnection(userID: 7)
        await #expect(throws: NetworkError.self) {
            try await session.completeConnection(callbackURL: callbackURL, userID: 7)
        }

        #expect(session.state == .installationCheckFailed(.network))
        #expect(try keychain.loadProjectAccessCredential() != nil)
    }

    @Test("安装复查返回 401 时进入撤销状态并保留主 OAuth")
    @MainActor
    func unauthorizedInstallationCheckMarksCredentialRevoked() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let issued = credential(token: "ghu-project", accessOffset: 3_600)
        try storedCredential(keychain, issued)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: keychain,
            isConfigured: true,
            appSlug: "starcat-for-github",
            installationCheck: { _, _ in
                throw NetworkError.unauthorized
            },
            initialUserID: 7,
            now: { self.now }
        )

        do {
            try await session.refreshInstallationState()
            Issue.record("预期安装复查抛出 unauthorized")
        } catch NetworkError.unauthorized {
            // 401 是本用例要验证的明确撤销信号。
        } catch {
            Issue.record("收到非预期错误：\(error)")
        }

        #expect(session.state == .revoked)
        #expect(try keychain.loadProjectAccessCredential() == nil)
        #expect(try keychain.loadGithubToken() == "oauth-main")
    }

    @Test("access token 过期前自动轮换整份凭据")
    @MainActor
    func refreshesExpiringCredential() async throws {
        let keychain = InMemoryKeychain()
        let old = credential(token: "old", accessOffset: 10, refreshToken: "refresh-old")
        let new = credential(token: "new", accessOffset: 3_600, refreshToken: "refresh-new")
        try storedCredential(keychain, old)
        let oauth = MockOAuth(credential: old, refreshed: new)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        let token = try await session.validAccessToken()

        #expect(token == "new")
        #expect(oauth.refreshInputs == ["refresh-old"])
        #expect(session.state == .connected(expiresAt: new.accessExpiresAt))
        #expect(try keychain.loadProjectAccessCredential()?.contains("refresh-new") == true)
    }

    @Test("并发私有请求共享一次 refresh token 轮换")
    @MainActor
    func concurrentRequestsShareCredentialRefresh() async throws {
        let keychain = InMemoryKeychain()
        let old = credential(token: "old", accessOffset: -10, refreshToken: "refresh-old")
        let new = credential(token: "new", accessOffset: 3_600, refreshToken: "refresh-new")
        try storedCredential(keychain, old)
        let oauth = MockOAuth(credential: old, refreshed: new)
        // 制造明确的 suspension window，复现 MainActor 重入后重复消费 refresh token 的旧问题。
        oauth.refreshDelayNanoseconds = 50_000_000
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        async let firstToken = session.validAccessToken()
        async let secondToken = session.validAccessToken()
        let (first, second) = try await (firstToken, secondToken)
        let tokens = [first, second]

        #expect(tokens == ["new", "new"])
        #expect(oauth.refreshInputs == ["refresh-old"])
        #expect(try keychain.loadProjectAccessCredential()?.contains("refresh-new") == true)
    }

    @Test("服务端提前返回 401 时强制轮换尚未到期的 access token")
    @MainActor
    func unauthorizedResponseForcesCredentialRefresh() async throws {
        let keychain = InMemoryKeychain()
        let old = credential(token: "old", accessOffset: 3_600, refreshToken: "refresh-old")
        let new = credential(token: "new", accessOffset: 7_200, refreshToken: "refresh-new")
        try storedCredential(keychain, old)
        let oauth = MockOAuth(credential: old, refreshed: new)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        let token = try await session.refreshAccessTokenAfterUnauthorized(rejectedToken: "old")

        #expect(token == "new")
        #expect(oauth.refreshInputs == ["refresh-old"])
        #expect(session.state == .connected(expiresAt: new.accessExpiresAt))
    }

    @Test("refresh token 过期进入 expired，但 OAuth token 保留")
    @MainActor
    func expiredRefreshFallsBackWithoutLoggingOut() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let expired = credential(
            token: "old",
            accessOffset: -10,
            refreshToken: "expired",
            refreshOffset: -10
        )
        try storedCredential(keychain, expired)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: expired),
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        await #expect(throws: ProjectAccessSessionError.expired) {
            try await session.validAccessToken()
        }

        #expect(session.state == .expired)
        #expect(try keychain.loadGithubToken() == "oauth-main")
    }

    @Test("401 撤销只清理项目凭据")
    @MainActor
    func revokedDoesNotDeleteOAuthToken() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("credentials.json")
        let keychain = KeychainManager(credentialsFile: file)
        let projectCredential = credential(token: "project", accessOffset: 100)
        let encoded = String(decoding: try JSONEncoder().encode(projectCredential), as: UTF8.self)
        try keychain.storeGithubToken("oauth-main")
        try keychain.storeProjectAccessCredential(encoded, userID: 7)
        try #require(try keychain.loadProjectAccessCredential(userID: 7) == encoded)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: projectCredential),
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.markRevoked(userID: 7, rejectedToken: "project")

        #expect(session.state == .revoked)
        #expect(try keychain.loadProjectAccessCredential(userID: 7) == nil)
        let reopened = KeychainManager(credentialsFile: file)
        #expect(try reopened.loadGithubToken() == "oauth-main")
    }

    @Test("旧项目授权只在 GitHub 数值身份相符时迁移，A 的 401 不能刷新或撤销 B 的授权")
    @MainActor
    func migratedProjectCredentialRemainsAccountScoped() async throws {
        let keychain = InMemoryKeychain()
        let first = credential(token: "project-one", accessOffset: 600)
        let legacyJSON = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        try keychain.storeProjectAccessCredential(legacyJSON, userID: nil)
        let oauth = MockOAuth(credential: first)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            verifyAccountID: { _ in 7 },
            now: { self.now }
        )
        session.finishAccountChange(userID: 8)
        await #expect(throws: ProjectAccessSessionError.missingCredential) {
            try await session.validAccessToken()
        }
        #expect(try keychain.loadProjectAccessCredential(userID: nil) == legacyJSON)
        #expect(try keychain.loadProjectAccessCredential(userID: 8) == nil)

        await session.prepareForAccountChange()
        session.finishAccountChange(userID: 7)
        #expect(try await session.validAccessToken() == "project-one")
        #expect(try keychain.loadProjectAccessCredential(userID: nil) == nil)

        let second = credential(token: "project-two", accessOffset: 600)
        let secondJSON = String(decoding: try JSONEncoder().encode(second), as: UTF8.self)
        try keychain.storeProjectAccessCredential(secondJSON, userID: 8)
        await session.prepareForAccountChange()
        session.finishAccountChange(userID: 8)
        await #expect(throws: CancellationError.self) {
            try await session.refreshAccessTokenAfterUnauthorized(rejectedToken: "project-one")
        }
        #expect(!session.markRevoked(userID: 7, rejectedToken: "project-one"))
        #expect(try await session.validAccessToken() == "project-two")
        #expect(oauth.refreshInputs.isEmpty)
    }

    @Test("凭据路由优先 GitHub App，断开后回退 OAuth")
    @MainActor
    func credentialRouterPrefersAppThenOAuth() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let appCredential = credential(token: "github-app", accessOffset: 3_600)
        try storedCredential(keychain, appCredential)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: appCredential),
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )
        let router = ProjectCredentialRouter(projectAccessSession: session, keychain: keychain)

        let appRoute = try await router.resolve()
        #expect(appRoute.authorizationSource == .githubApp)
        #expect(appRoute.accessToken == "github-app")

        try await session.disconnect(userID: 7)
        let oauthRoute = try await router.resolve()
        #expect(oauthRoute.authorizationSource == .oauth)
        #expect(oauthRoute.accessToken == "oauth-main")
    }

    @Test("已授权项目刷新失败时不降级成 public-only OAuth 同步")
    @MainActor
    func credentialRouterDoesNotHideProjectRefreshFailure() async throws {
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("oauth-main")
        let expired = credential(token: "old", accessOffset: -10, refreshToken: "refresh-old")
        try storedCredential(keychain, expired)
        let oauth = MockOAuth(credential: expired)
        oauth.refreshError = .network
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )
        let router = ProjectCredentialRouter(projectAccessSession: session, keychain: keychain)

        await #expect(throws: ProjectAccessOAuthError.network) {
            try await router.resolve()
        }
        #expect(oauth.refreshInputs == ["refresh-old"])
        #expect(try keychain.loadProjectAccessCredential() != nil)
    }

    @Test("断开连接先撤销远端 grant 再删除本机凭据")
    @MainActor
    func disconnectRevokesGrantBeforeLocalCleanup() async throws {
        let keychain = InMemoryKeychain()
        let appCredential = credential(token: "github-app", accessOffset: 3_600)
        try storedCredential(keychain, appCredential)
        let oauth = MockOAuth(credential: appCredential)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        try await session.disconnect(userID: 7)

        #expect(oauth.revokedTokens == ["github-app"])
        #expect(try keychain.loadProjectAccessCredential() == nil)
        #expect(session.state == .disconnected)
    }

    @Test("远端 grant 撤销失败时保留本机凭据以便重试")
    @MainActor
    func disconnectFailurePreservesCredential() async throws {
        let keychain = InMemoryKeychain()
        let appCredential = credential(token: "github-app", accessOffset: 3_600)
        try storedCredential(keychain, appCredential)
        let oauth = MockOAuth(credential: appCredential)
        oauth.revokeError = .network
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        await #expect(throws: ProjectAccessOAuthError.network) {
            try await session.disconnect(userID: 7)
        }

        #expect(try keychain.loadProjectAccessCredential() != nil)
        #expect(session.state == .disconnectionFailed(.network))
    }

    @Test("grant 撤销返回 404 时保留凭据且不报告成功")
    @MainActor
    func disconnect404PreservesCredential() async throws {
        let keychain = InMemoryKeychain()
        let appCredential = credential(token: "github-app", accessOffset: 3_600)
        try storedCredential(keychain, appCredential)
        let oauth = MockOAuth(credential: appCredential)
        oauth.revokeError = .httpStatus(404)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        await #expect(throws: ProjectAccessOAuthError.httpStatus(404)) {
            try await session.disconnect(userID: 7)
        }

        #expect(try keychain.loadProjectAccessCredential() != nil)
        #expect(session.state == .disconnectionFailed(.invalidResponse))
    }

    @Test("断开时 refresh token 已过期会保留凭据等待重新授权")
    @MainActor
    func disconnectWithExpiredRefreshPreservesCredential() async throws {
        let keychain = InMemoryKeychain()
        let appCredential = credential(
            token: "expired-access",
            accessOffset: -1,
            refreshToken: nil,
            refreshOffset: nil
        )
        try storedCredential(keychain, appCredential)
        let oauth = MockOAuth(credential: appCredential)
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        await #expect(throws: ProjectAccessSessionError.expired) {
            try await session.disconnect(userID: 7)
        }

        #expect(try keychain.loadProjectAccessCredential() != nil)
        #expect(oauth.revokedTokens.isEmpty)
        #expect(session.state == .disconnectionFailed(.reauthorizationRequired))
    }

    @Test("断开时 refresh token 被拒绝不会提前删除凭据")
    @MainActor
    func disconnectWithRejectedRefreshPreservesCredential() async throws {
        let keychain = InMemoryKeychain()
        let appCredential = credential(token: "expired-access", accessOffset: -1)
        try storedCredential(keychain, appCredential)
        let oauth = MockOAuth(credential: appCredential)
        oauth.refreshError = .badRefreshToken
        let session = ProjectAccessSession(
            oauthService: oauth,
            keychain: keychain,
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        await #expect(throws: ProjectAccessSessionError.expired) {
            try await session.disconnect(userID: 7)
        }

        #expect(try keychain.loadProjectAccessCredential() != nil)
        #expect(oauth.revokedTokens.isEmpty)
        #expect(session.state == .disconnectionFailed(.reauthorizationRequired))
    }

    @Test("部分授权与组织待审批为独立可见状态")
    @MainActor
    func exposesPartialAndApprovalStates() {
        let issued = credential(token: "project", accessOffset: 100)
        let session = ProjectAccessSession(
            oauthService: MockOAuth(credential: issued),
            keychain: InMemoryKeychain(),
            isConfigured: true,
            initialUserID: 7,
            now: { self.now }
        )

        session.markPartialAuthorization()
        #expect(session.state == .partialAuthorization)
        session.markOrganizationApprovalPending()
        #expect(session.state == .organizationApprovalPending)
    }

    @MainActor
    private static func waitUntil(_ predicate: () -> Bool) async {
        for _ in 0..<100 {
            if predicate() { return }
            await Task.yield()
        }
    }
}
