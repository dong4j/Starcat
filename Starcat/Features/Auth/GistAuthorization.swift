//
//  Gist 显式补权协调。候选凭据留在当前授权操作内，完成身份核验后才替换活跃会话。
//

import Foundation
import Observation

/// 使用项目已有的 Web/Device Flow 和渠道门控。单次尝试持有独立 PKCE / device code，
/// 取消后即使旧回调到达，也无法覆盖新尝试或更换后的账号。
@MainActor
@Observable
final class GistAuthorization {
    private(set) var isAuthorizing = false
    private(set) var deviceCode: OAuthDeviceCodeInfo?
    private(set) var error: GistError?

    private let session: AuthSession
    private let api: GistAPI
    private let webSession: any WebAuthenticationSessionProviding
    private let makeOAuth: ([String]) -> any GithubOAuthServiceProtocol
    private var attempt: UUID?
    private var task: Task<Void, Never>?

    init(
        session: AuthSession, api: GistAPI,
        webSession: any WebAuthenticationSessionProviding = SystemWebAuthenticationSession(),
        makeOAuth: @escaping ([String]) -> any GithubOAuthServiceProtocol = { scopes in
            CombinedGithubOAuthService(
                device: GithubDeviceFlowService(scopes: scopes), web: GithubWebFlowService(scopes: scopes)
            )
        }
    ) {
        self.session = session
        self.api = api
        self.webSession = webSession
        self.makeOAuth = makeOAuth
    }

    /// Web 为两渠道公共入口，Device 仅在项目原有渠道允许时提供。
    func authorize(useDeviceFlow: Bool = false) {
        guard !useDeviceFlow || session.isDeviceFlowAvailable,
              let current = session.currentGistCredential(), !current.isPAT, let attempt = begin()
        else { return }
        task = Task { [weak self] in
            await self?.runOAuth(attempt, current: current, useDeviceFlow: useDeviceFlow)
        }
    }

    func replacePAT(_ token: String) {
        guard session.isPATSignInAvailable, let current = session.currentGistCredential(),
              current.isPAT, let attempt = begin() else { return }
        let candidate = token.trimmingCharacters(in: .whitespacesAndNewlines)
        task = Task { [weak self] in
            await self?.verify(candidate, current: current, attempt: attempt, requireScope: false)
        }
    }

    func cancel() {
        finish()
        error = nil
        webSession.cancel()
    }

    private func begin() -> UUID? {
        guard attempt == nil else { return nil }
        error = nil
        isAuthorizing = true
        let attempt = UUID()
        self.attempt = attempt
        return attempt
    }

    private func runOAuth(_ attempt: UUID, current: GistCredential, useDeviceFlow: Bool) async {
        do {
            let previous: Set<String>
            do {
                previous = try await api.identity(current).scopes ?? []
            } catch GistError.expired {
                previous = []
            }
            guard self.attempt == attempt, session.currentGistCredential() == current else {
                throw GistError.accountChanged
            }
            let scopes = Set(AppConstants.githubOAuthScopes + ["gist"]).union(previous).sorted()
            let oauth = makeOAuth(scopes)
            if useDeviceFlow {
                let code = try await oauth.beginDeviceFlow()
                guard self.attempt == attempt else { return }
                deviceCode = code
                let candidate = try await oauth.awaitAccessToken()
                await verify(candidate, current: current, attempt: attempt, requireScope: true)
            } else {
                let info = try await oauth.beginWebFlow()
                guard self.attempt == attempt else { return }
                try webSession.start(
                    authorizationURL: info.authorizationURL, callbackURLScheme: AppConstants.oauthCallbackScheme
                ) { [weak self] result in
                    self?.handleWebResult(result, info: info, oauth: oauth, current: current, attempt: attempt)
                }
            }
        } catch {
            fail(error, attempt: attempt)
        }
    }

    /// 系统会话只处理自己发起的回调。拒绝重复或不匹配的 state，也不把 URL 写入诊断。
    private func handleWebResult(
        _ result: Result<URL, WebAuthenticationSessionError>, info: WebFlowStartInfo,
        oauth: any GithubOAuthServiceProtocol, current: GistCredential, attempt: UUID
    ) {
        guard self.attempt == attempt else { return }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let callback = try result.get()
                let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems
                guard callback.scheme == AppConstants.oauthCallbackScheme, callback.host == "callback",
                      Date() < info.expiresAt,
                      items?.first(where: { $0.name == "state" })?.value == info.state,
                      let code = items?.first(where: { $0.name == "code" })?.value, !code.isEmpty
                else { throw GistError.rejected }
                let candidate = try await oauth.exchangeCodeForToken(code: code)
                await self.verify(candidate, current: current, attempt: attempt, requireScope: true)
            } catch {
                self.fail(error, attempt: attempt)
            }
        }
    }

    /// 细粒度凭据可通过真实读取验证可用性，远端写权限继续由每个写接口裁决。
    private func verify(_ token: String, current: GistCredential, attempt: UUID, requireScope: Bool) async {
        guard self.attempt == attempt else { return }
        do {
            guard !token.isEmpty else { throw GistError.rejected }
            let credential = GistCredential(accountID: current.accountID, token: token)
            let identity = try await api.identity(credential)
            switch identity.permission(for: credential) {
            case .granted: break
            case .serverChecked where !requireScope:
                _ = try await api.list(.mine, page: 1, credential: credential)
            case .missingScope, .serverChecked:
                throw GistError.missingScope
            }
            try Task.checkCancellation()
            guard self.attempt == attempt else { return }
            try session.replaceGistCredential(token, expected: current, identity: identity)
            finish()
        } catch {
            fail(error, attempt: attempt)
        }
    }

    private func fail(_ error: any Error, attempt: UUID) {
        guard self.attempt == attempt else { return }
        let declined: Bool
        if case GithubOAuthError.userDeclined = error { declined = true }
        else { declined = false }
        let cancelled = error is CancellationError || (error as? WebAuthenticationSessionError) == .cancelled || declined
        finish()
        self.error = cancelled ? nil : (error as? GistError ?? .rejected)
    }

    private func finish() {
        attempt = nil
        task?.cancel()
        task = nil
        deviceCode = nil
        isAuthorizing = false
    }
}
