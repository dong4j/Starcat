//
//  AuthSession.swift
//  Starcat
//
//  全局登录态门面。
//
//  职责：
//  - 启动时从 Keychain 读 token，决定 unauthenticated / authenticated 初始态
//  - 触发 Device Flow（两阶段：拿 user_code → 等用户授权）
//  - 登录成功后落库 token + 拉一次 /user 信息
//  - 登出：清 Keychain + 重置状态
//
//  @MainActor 保证状态变更只在主线程，SwiftUI 观察安全。
//

import Foundation
import Observation

/// 登录态。
enum AuthState: Equatable {
    /// 未登录。
    case unauthenticated
    /// Device Flow 已发起，等待用户在浏览器输 code。
    case awaitingUserCode(OAuthDeviceCodeInfo)
    /// 2026-06-29 新增：**专用于 Web Application Flow（PKCE）**——已展示系统认证页，
    /// 等待 GitHub 回调 `starcat://callback?code=...&state=...`。
    /// 与 `.awaitingUserCode` 区别：Device Flow 让用户去浏览器输 code；Web Flow 让
    /// 系统认证会话截获 `starcat://callback` 并直接把 URL 返回给 AuthSession。
    case awaitingWebCallback(WebFlowStartInfo)
    /// 已登录。
    case authenticated(user: GitHubUserDTO)

    var isAuthenticated: Bool {
        if case .authenticated = self { return true }
        return false
    }

    /// 2026-06-29：与 `isAuthenticated` 对称，方便调用方判断 Web Flow 中间态。
    /// 用于测试 / Debug 时不用 `if case .awaitingWebCallback = state` 写一长串。
    var isAwaitingWebCallback: Bool {
        if case .awaitingWebCallback = self { return true }
        return false
    }

    /// 已登录态下的 user；未登录返回 nil。
    /// 2026-06-06 加入：UserProfileService 整合后，reset / accept 路径
    /// 需要从当前 state 拿 login，避免重复用 `case let ...` 解构。
    var user: GitHubUserDTO? {
        if case .authenticated(let user) = self { return user }
        return nil
    }
}

/// 登录态视图模型，全局唯一。
@MainActor
@Observable
final class AuthSession {

    // MARK: - 状态

    /// 当前登录状态。
    var state: AuthState = .unauthenticated {
        didSet {
            if oldValue.user?.id != state.user?.id { onAccountStatePublished?() }
        }
    }

    /// 账号状态在切库后才发布。缓存恢复也发信号，接收方自行进行联网身份校验。
    var onAccountStatePublished: (@MainActor () -> Void)?
    var onLegacyCredentialVerified: (@MainActor (Int64) -> Void)?

    /// 最近一次错误（用户取消、网络失败等），UI 用于展示。
    var lastError: (any LocalizedError)?

    /// 是否处于登录进行中（用于禁用按钮、显示 Spinner）。
    var isAuthenticating: Bool = false
    private(set) var isChangingAccount = false
    private(set) var isRestoring = false
    private var isResettingLocalData = false

    private var accountVault = GitHubAccountVault()
    private var verificationID: UUID?
    private var accountLogin: AccountLogin?
    private var pendingAccountLoginState: AuthState = .unauthenticated

    private struct AccountLogin {
        let expectedID: Int64?
    }

    var isPresentingAccountLogin: Bool { accountLogin != nil }
    var isAccountOperationInProgress: Bool {
        isChangingAccount || isRestoring || isAuthenticating || isResettingLocalData
    }
    var loginPresentationState: AuthState { accountLogin == nil ? state : pendingAccountLoginState }

    var savedAccounts: [SavedGitHubAccount] {
        var accounts = accountVault.entries.mapValues(\.account)
        if let user = state.user { accounts[user.id] = SavedGitHubAccount(user) }
        let currentID = state.user?.id
        return accounts.values.sorted {
            if ($0.id == currentID) != ($1.id == currentID) { return $0.id == currentID }
            return $0.login.localizedStandardCompare($1.login) == .orderedAscending
        }
    }

    func needsReauthorization(_ account: SavedGitHubAccount) -> Bool {
        state.user?.id != account.id && accountVault.entries[account.id]?.token == nil
    }

    /// 2026-06-29：是否请求弹出登录 sheet。
    ///
    /// 与 `isAuthenticating` 的区别：
    /// - `isAuthenticating` 是"已经在跑登录流程"（Device Flow 启动了），由 `signIn()` 设 true
    /// - `shouldShowLoginSheet` 是"有用户希望登录，但还没选 flow"——只设 flag 不启动流程
    ///
    /// 调用方：11 个详情页的"未登录引导"调 `requestLoginSheet()`，让 ContentView 弹 sheet
    /// 展示 idle 态的 `GithubAuthView`。App Store 只提供 Web Flow，Direct 另外提供
    /// Device Flow 与 PAT，用户在 sheet 内选择可用方式。
    ///
    /// 收尾路径（5 处）都清 flag：① runDeviceFlow 成功 emit .authenticated ② signInWithPAT
    /// 成功 emit .authenticated ③ cancelSignIn ④ signOut ⑤ invalidateSession。
    var shouldShowLoginSheet: Bool = false

    // MARK: - 依赖

    private let oauthService: any GithubOAuthServiceProtocol
    private let verifyCredential: @MainActor (String) async throws -> GitHubUserDTO
    private let keychain: any KeychainManaging
    /// Web Flow 的系统认证窗口。通过协议注入，避免单测弹出真实 UI。
    private let webAuthenticationSession: any WebAuthenticationSessionProviding
    /// 分发渠道门控。Device Flow 与 PAT 是 Direct 版备选登录方式。
    private let distributionGate: DistributionGate

    /// 当前构建是否允许展示和启动 Device Flow。
    var isDeviceFlowAvailable: Bool {
        distributionGate.isAvailable(.deviceFlowLogin)
    }

    /// 当前构建是否允许展示和使用 PAT 登录。
    var isPATSignInAvailable: Bool {
        distributionGate.isAvailable(.personalAccessTokenLogin)
    }

    /// 当前构建是否存在可展示的备选登录方式。
    var hasAlternativeSignInMethods: Bool {
        isDeviceFlowAvailable || isPATSignInAvailable
    }

    /// 2026-06-06 UserProfileService（A 方案）：可选注入，便于：
    /// ① 启动期从磁盘缓存 prime 出 user → state 秒显（消除 sidebar 200-800ms 空白）；
    /// ② OAuth 登录成功 / restore 成功后把 user 顺手 push 给 service 持久化；
    /// ③ signOut / invalidate 时清 service。
    ///
    /// 用 var + 外部注入而非构造器参数:装配时 AppDependencies 先建 AuthSession,
    /// 再建 UserProfileService(持有 AuthSession weak 反向引用),最后回填 `session.userProfileService = svc`。
    /// 这样避免两者构造器循环依赖。
    var userProfileService: UserProfileService?

    /// 2026-06-15 ContributionService 联动清理:与 `userProfileService` 对称的"登出清缓存"hook。
    ///
    /// **修复的 bug**(dong4j 2026-06-15 报):用户 A 登出 → B 登录后,sidebar 草坪仍显示 A 的数据,
    /// 必须手动点账号菜单"刷新个人信息"才会更新。
    ///
    /// **根因**:之前 `signOut` / `invalidateSession` 只调 `userProfileService.reset`,漏了
    /// `contributionService`。导致 service 内存里 `payload` + `lastFetchedAt` 仍是 A 的;
    /// B 登录后 sidebar `.task(id: user.login)` 触发 `contributionService.load(login: B)`,
    /// 因 `lastFetchedAt` 还在 3h TTL 窗口内,`load` 直接 no-op 返回,**根本不发请求**。
    ///
    /// **修复**:本字段与 `userProfileService` 对称注入,在登出 / 401 时调 `reset(login:)`
    /// 把内存 + 磁盘缓存清掉。B 登录后 sidebar `.task` 再调 `load` 时,`lastFetchedAt == nil`,
    /// 自然走网络拉新数据,不需要额外的 force 刷新。
    ///
    /// 持有语义同 `userProfileService`:`var` 而非构造器参数避免双向构造依赖;`AppDependencies`
    /// 装配末尾回填 `session.contributionService = contributionService`。
    var contributionService: ContributionService?

    /// 分享卡开发语言服务联动：登录 / 恢复成功后后台预热，登出 / 401 时清缓存。
    ///
    /// 这份数据统计“用户自己拥有的公开仓库语言”，不同于 HomeViewModel 的 starred 语言分布。
    /// 挂在 AuthSession 上的原因与 ContributionService 相同：账号切换时必须同步 reset，
    /// 否则 B 登录后分享卡可能短暂显示 A 的语言画像。
    var developerLanguageService: DeveloperLanguageService?

    /// R-01（2026-06-09）：登出 / 会话失效时的回调。
    ///
    /// 注入方：`AppDependencies` 用此 hook 让 `StarredRegistryBootstrapper.clearOnSignOut()`
    /// 在 token 被清除的瞬间把 registry 也清空，避免下个用户登录后看到上个用户的
    /// star 状态（registry 与 token 必须同步）。
    ///
    /// 调用时机：① `signOut()` 主动登出末尾;② `invalidateSession()` 401 被动失效末尾。
    /// 仅在状态成功切到 `.unauthenticated` 之后调用。
    var onSignOut: (@MainActor () -> Void)?

    /// 排空旧任务后，依次提交凭据、发布目标库和账号。三个动作之间不让出主线程。
    typealias AccountChange = @MainActor (
        _ userID: Int64?, _ persist: @MainActor () throws -> Void, _ publish: @MainActor () -> Void
    ) async throws -> Void

    var onUserSessionChanged: AccountChange?

    /// 缓存恢复已切库时，网络校验仅刷新当前账号资料。
    var activeDatabaseUserID: (@MainActor () -> Int64?)?

    /// Gist 补权只替换当前账号的凭据。观察此代次可重新探测能力，且不触发切库或全量同步。
    private(set) var gistCredentialRevision = 0

    func currentGistCredential() -> GistCredential? {
        guard let user = state.user,
              let token = try? keychain.loadGithubToken(), !token.isEmpty
        else { return nil }
        return GistCredential(accountID: user.id, token: token)
    }

    /// 候选令牌已用专属请求确认身份及权限后才替换，失败或取消时现有会话仍可用。
    func replaceGistCredential(_ token: String, expected: GistCredential, identity: GistIdentity) throws {
        guard !isChangingAccount, !isRestoring,
              currentGistCredential() == expected, identity.id == expected.accountID else {
            throw GistError.accountChanged
        }
        try keychain.storeGithubToken(token)
        accountVault.entries[expected.accountID]?.token = token
        gistCredentialRevision &+= 1
    }

    /// 当前进行中的 Device Flow 轮询 Task，便于取消。
    private var pollingTask: Task<Void, Never>?

    // MARK: - 初始化

    /// - Parameters:
    ///   - oauthService: Device Flow 实现（Real 或 Mock）。
    ///   - apiClient: 用于登录后立刻拉 /user 验证 token。
    ///   - keychain: token 存储。
    ///   - webAuthenticationSession: Web Flow 的系统认证窗口实现。
    ///   - distributionGate: App Store / Direct 分发渠道能力门控。
    init(
        oauthService: any GithubOAuthServiceProtocol,
        apiClient: any GitHubAPIClientProtocol,
        keychain: any KeychainManaging = KeychainManager.shared,
        webAuthenticationSession: any WebAuthenticationSessionProviding = SystemWebAuthenticationSession(),
        distributionGate: DistributionGate = DistributionGate(),
        verifyCredential: (@MainActor (String) async throws -> GitHubUserDTO)? = nil
    ) {
        self.oauthService = oauthService
        self.keychain = keychain
        self.webAuthenticationSession = webAuthenticationSession
        self.distributionGate = distributionGate
        self.verifyCredential = verifyCredential ?? { _ in try await apiClient.getCurrentUser() }
    }

    // MARK: - 启动时恢复登录

    /// 启动期调用。Keychain 有 token 时尝试拉 /user 验证。
    /// 验证失败（401）则视为未登录，清除 token。
    ///
    /// 诊断"每次启动都要重新登录"问题：
    /// 查看 Console.app subsystem `com.starcat.app` 过滤 category `auth`：
    /// - "restore: keychain miss" → token 没存进/没读出（多半 entitlements 问题）
    /// - "restore: token invalid (401)" → token 被 GitHub 撤销
    /// - "restore: network error" → 拉 /user 网络失败，token 仍保留
    /// - "restore: success" → 正常恢复
    func restoreSessionIfAvailable() async {
        // 测试期跳过：ad-hoc 签名下 keychain.loadGithubToken() 会触发 ACL 授权弹窗，
        // 测试 host 无窗口接收 → 主线程 hang → testmanagerd 超时。
        // 详见 docs/4-工程进度/踩坑与故障记录/2026-05-30-Keychain-临时绕过方案.md
        if TestEnvironment.isRunning {
            AppLog.auth.info("restore: test host detected, skip session restore")
            return
        }
        await restoreStoredSession()
    }

    /// 单测可直接注入加密存储替身，启动入口仍保留系统钥匙串门控。
    func restoreStoredSession() async {
        guard !isAccountOperationInProgress else { return }
        isRestoring = true
        defer { isRestoring = false }

        let diagnostic = DiagnosticOperation(category: "auth", name: "restore")
        let tokenOpt: String?
        do {
            accountVault = try keychain.loadGitHubAccounts()
            tokenOpt = try keychain.loadGithubToken()
        } catch {
            diagnostic.finish(.failed, error: error, fields: ["stage": .string("keychain")])
            AppLog.auth.error("restore: keychain read error: \(error.localizedDescription, privacy: .public)")
            return
        }

        guard let token = tokenOpt, !token.isEmpty else {
            diagnostic.finish(.skipped, fields: ["reason": .string("noCredential")])
            AppLog.auth.info("restore: keychain miss (no token); starting unauthenticated")
            return
        }

        AppLog.auth.info("restore: keychain hit (token length=\(token.count, privacy: .public)); verifying via /user...")

        // 旧格式没有已绑定的数值身份，必须先确认令牌归属才能打开用户库。
        if let id = accountVault.activeID, let account = accountVault.entries[id]?.account {
            let cached = userProfileService?.primeFromCache()
            let cachedUser = cached.flatMap { $0.id == id ? $0 : nil } ?? account.cachedUser
            await activateCachedSession(cachedUser)
        }

        do {
            let user = try await verifyCredential(token)
            if let activeID = accountVault.activeID, activeID != user.id {
                throw NetworkError.unauthorized
            }
            if accountVault.activeID == nil {
                onLegacyCredentialVerified?(user.id)
            }
            try await activateAccount(user, token: token)
            AppLog.auth.info("restore: success login=\(user.login, privacy: .public)")
            diagnostic.finish(fields: ["authenticated": .boolean(true)])
        } catch NetworkError.unauthorized {
            diagnostic.finish(.failed, error: NetworkError.unauthorized)
            await endSession(retainingAccount: true)
        } catch {
            diagnostic.finish(.failed, error: error, fields: ["credentialRetained": .boolean(true)])
            // 网络错误：token 保留 + cached state 也保留（避免离线时把刚 prime 的快照擦掉）
            AppLog.auth.error("restore: network error (token retained): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 使用磁盘缓存恢复登录态，但必须先把共享 Repository 切到对应账户数据库。
    ///
    /// 缓存资料用于缩短首屏等待时间，不代表可以跳过数据库作用域屏障。若先发布
    /// `.authenticated`，SwiftUI 会立即挂载依赖账户数据的页面，并在 `_anonymous`
    /// 数据库上触发读取或写入。把这段顺序收口为独立方法，也便于测试锁定该约束。
    func activateCachedSession(_ user: GitHubUserDTO) async {
        do {
            try await changeAccount(to: user.id, persist: {}) {
                self.developerLanguageService?.primeFromCache(login: user.login)
                self.state = .authenticated(user: user)
            }
        } catch {
            AppLog.auth.error("Cached account database unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 登录

    /// 新账号的授权 Sheet 只观察候选登录态，工作区继续使用当前账号。
    func requestAccountLogin(expectedID: Int64? = nil) {
        guard !isAccountOperationInProgress, accountLogin == nil else { return }
        lastError = nil
        shouldShowLoginSheet = false
        accountLogin = AccountLogin(expectedID: expectedID)
        pendingAccountLoginState = .unauthenticated
    }

    /// 已保存账号先用独立令牌确认身份，然后进入与登录共用的切库屏障。
    func switchAccount(to id: Int64) async {
        guard !isAccountOperationInProgress, accountLogin == nil,
              state.user?.id != id, let entry = accountVault.entries[id],
              let token = entry.token else { return }
        isChangingAccount = true
        defer { isChangingAccount = false }
        lastError = nil
        do {
            let user = try await verifyCredential(token)
            guard user.id == id else { throw NetworkError.unauthorized }
            try await activateAccount(user, token: token)
        } catch NetworkError.unauthorized {
            do {
                var next = try keychain.loadGitHubAccounts()
                next.expire(id)
                try keychain.saveGitHubAccounts(next)
                accountVault = next
                lastError = NetworkError.unauthorized
            } catch {
                lastError = error as? LocalizedError ?? AccountSessionError.activationFailed
            }
        } catch {
            lastError = error as? LocalizedError ?? AccountSessionError.activationFailed
        }
    }

    private func presentLoginState(_ next: AuthState) {
        if accountLogin == nil {
            state = next
        } else {
            pendingAccountLoginState = next
        }
    }

    /// 目标库与加密记录均就绪后，才向主窗口和设置页发布已验证的账号。
    private func activateAccount(_ user: GitHubUserDTO, token: String) async throws {
        let previous = state.user
        try await changeAccount(to: user.id, persist: {
            var next = try self.keychain.loadGitHubAccounts()
            next.activate(user, token: token)
            try self.keychain.saveGitHubAccounts(next)
            if next.activeToken != self.accountVault.activeToken { self.gistCredentialRevision &+= 1 }
            self.accountVault = next
        }) {
            if let previous, previous.id != user.id {
                self.userProfileService?.reset(login: nil)
                self.contributionService?.reset(login: nil)
                self.developerLanguageService?.reset(login: nil)
            }
            self.shouldShowLoginSheet = false
            self.state = .authenticated(user: user)
            if self.accountLogin != nil { self.pendingAccountLoginState = .authenticated(user: user) }
            self.userProfileService?.acceptFromAuth(user)
        }
        contributionService?.load(login: user.login)
        developerLanguageService?.load(login: user.login)
    }

    private func changeAccount(
        to userID: Int64?,
        persist: @MainActor () throws -> Void,
        publish: @MainActor () -> Void
    ) async throws {
        if let onUserSessionChanged, activeDatabaseUserID.map({ $0() != userID }) ?? true {
            try await onUserSessionChanged(userID, persist, publish)
        } else {
            try persist()
            publish()
        }
    }

    private func verifyAndActivate(_ token: String, attempt: UUID) async throws {
        guard verificationID == attempt else { throw CancellationError() }
        let user = try await verifyCredential(token)
        guard verificationID == attempt else { throw CancellationError() }
        if let expected = accountLogin?.expectedID, user.id != expected {
            throw AccountSessionError.differentAccount
        }
        isChangingAccount = true
        defer { isChangingAccount = false }
        try await activateAccount(user, token: token)
    }

    private func beginVerification() -> UUID? {
        guard !isAccountOperationInProgress else { return nil }
        let attempt = UUID()
        verificationID = attempt
        isAuthenticating = true
        lastError = nil
        return attempt
    }

    private func finishVerification(_ attempt: UUID, error: (any LocalizedError)? = nil) {
        guard verificationID == attempt else { return }
        verificationID = nil
        isAuthenticating = false
        pollingTask = nil
        if error != nil {
            presentLoginState(.unauthenticated)
        } else {
            accountLogin = nil
            pendingAccountLoginState = .unauthenticated
        }
        lastError = error
    }

    /// 触发 Device Flow 登录。
    /// 一次只允许一个登录流程进行中。
    func signIn() {
        do {
            // App Store 构建不能只靠 UI 隐藏入口；执行层也必须拒绝会打开默认浏览器的流程。
            try distributionGate.requireAvailable(.deviceFlowLogin)
        } catch {
            AppLog.auth.warning("Device Flow: blocked for App Store distribution")
            return
        }
        guard let attempt = beginVerification() else { return }

        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.runDeviceFlow(attempt: attempt)
        }
    }

    /// 2026-06-29：仅请求弹出登录 sheet，不预设走哪个 flow。
    ///
    /// 与 `signIn()` 的区别：
    /// - `signIn()`：立刻启动 Device Flow（`isAuthenticating = true` + 后台 task 跑 beginDeviceFlow），
    ///   sheet 弹出来已经是 awaitingUserCode 态
    /// - `requestLoginSheet()`：**只**设 `shouldShowLoginSheet = true`，不启动任何 OAuth 流程。
    ///   sheet 弹出来是 idle 态，展示当前分发渠道允许的登录方式，让用户自己选
    ///
    /// 调用方：11 个详情页的"未登录引导"——用户点这些按钮时**没指定**走哪个 flow，
    /// 应当给用户选择权，而不是被强制走 Device Flow。
    ///
    /// 守门：已经在登录态时（state == .authenticated）清 flag 并 return，避免无意义弹 sheet。
    func requestLoginSheet() {
        guard !state.isAuthenticated, !isResettingLocalData, accountLogin == nil else { return }
        shouldShowLoginSheet = true
    }

    // MARK: - Web Application Flow / PKCE（2026-06-29 新增）

    /// 触发 Web Application Flow（PKCE 模式）登录。
    ///
    /// 与 Device Flow 区别：
    /// - Device Flow：客户端轮询 `/login/oauth/access_token` 等用户授权
    /// - Web Flow (PKCE)：客户端**不**轮询，由 `ASWebAuthenticationSession` 展示 GitHub
    ///   授权页并截获 `starcat://callback?code=...&state=...`
    ///
    /// 流程：
    /// ① 调 `oauthService.beginWebFlow()` 拿到 authorizationURL + state + expiresAt
    /// ② emit `.awaitingWebCallback(info)`，UI 切到 awaitingWebCallbackView
    /// ③ `ASWebAuthenticationSession` 在 App 内展示系统认证页
    /// ④ 系统会话截获 `starcat://callback` → `handleWebFlowCallback(url:)`
    /// ⑤ handleWebFlowCallback 用 code 换 token + 落 Keychain + 拉 /user + emit .authenticated
    func signInWithWebFlow() {
        guard let attempt = beginVerification() else { return }
        let separateAccount = accountLogin != nil
        shouldShowLoginSheet = false  // Web Flow 主动触发（用户在登录页内点 Web Flow 入口）→ 清 flag

        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.runWebFlow(attempt: attempt, separateAccount: separateAccount)
        }
    }

    /// Web Flow 主流程：beginWebFlow → emit state → 展示系统认证页 → 等回调。
    private func runWebFlow(attempt: UUID, separateAccount: Bool) async {
        do {
            let info = try await oauthService.beginWebFlow()
            guard verificationID == attempt else { return }
            presentLoginState(.awaitingWebCallback(info))
            try webAuthenticationSession.start(
                authorizationURL: info.authorizationURL,
                callbackURLScheme: AppConstants.oauthCallbackScheme,
                ephemeral: separateAccount
            ) { [weak self] result in
                guard let self, self.verificationID == attempt else { return }
                switch result {
                case .success(let callbackURL):
                    Task { await self.handleWebFlowCallback(url: callbackURL) }
                case .failure(.cancelled):
                    self.resetLogin(closeWebSession: false)
                case .failure(let error):
                    AppLog.auth.error("Web Flow: system session failed: \(error.localizedDescription, privacy: .public)")
                    self.finishVerification(attempt, error: error)
                }
            }
            AppLog.auth.info("Web Flow: presented ASWebAuthenticationSession, waiting for starcat://callback")
        } catch {
            guard verificationID == attempt else { return }
            AppLog.auth.error("Web Flow: begin failed: \(error.localizedDescription, privacy: .public)")
            finishVerification(attempt, error: error as? LocalizedError ?? AccountSessionError.activationFailed)
        }
    }

    /// 取消 Web Flow（用户在 awaitingWebCallback 态点 Cancel）。
    func cancelWebFlow() {
        cancelSignIn()
    }

    /// 处理 `starcat://callback?code=...&state=...` 回调 URL。
    ///
    /// 系统回调和 App URL 路由可能同时送达，先消费等待状态，再交换一次性 code。
    func handleWebFlowCallback(url: URL) async {
        guard url.scheme == AppConstants.oauthCallbackScheme, url.host == "callback",
              case let .awaitingWebCallback(info) = loginPresentationState,
              let attempt = verificationID else { return }

        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let callbackState = query?.first(where: { $0.name == "state" })?.value
        let code = query?.first(where: { $0.name == "code" })?.value
        guard callbackState == info.state, let code, !code.isEmpty else {
            webAuthenticationSession.cancel()
            finishVerification(attempt, error: GithubOAuthError.unexpectedResponse(message: "Invalid OAuth callback"))
            return
        }
        guard Date() < info.expiresAt else {
            webAuthenticationSession.cancel()
            finishVerification(attempt, error: GithubOAuthError.codeExpired)
            return
        }

        presentLoginState(.unauthenticated)
        webAuthenticationSession.cancel()
        do {
            let token = try await oauthService.exchangeCodeForToken(code: code)
            try await verifyAndActivate(token, attempt: attempt)
            finishVerification(attempt)
        } catch is CancellationError {
            finishVerification(attempt)
        } catch {
            finishVerification(attempt, error: error as? LocalizedError ?? AccountSessionError.activationFailed)
        }
    }

    /// 取消进行中的登录。
    func cancelSignIn() {
        resetLogin(closeWebSession: true)
    }

    private func resetLogin(closeWebSession: Bool) {
        guard !isChangingAccount else { return }
        let wasWebFlow = loginPresentationState.isAwaitingWebCallback
        if closeWebSession, wasWebFlow { webAuthenticationSession.cancel() }
        pollingTask?.cancel()
        pollingTask = nil
        verificationID = nil
        isAuthenticating = false
        if !state.isAuthenticated { state = .unauthenticated }
        accountLogin = nil
        pendingAccountLoginState = .unauthenticated
        shouldShowLoginSheet = false
        lastError = nil
    }

    private func runDeviceFlow(attempt: UUID) async {
        do {
            let info = try await oauthService.beginDeviceFlow()
            guard verificationID == attempt else { return }
            presentLoginState(.awaitingUserCode(info))
            let token = try await oauthService.awaitAccessToken()
            try await verifyAndActivate(token, attempt: attempt)
            finishVerification(attempt)
        } catch is CancellationError {
            if verificationID == attempt { cancelSignIn() }
        } catch NetworkError.cancelled {
            if verificationID == attempt { cancelSignIn() }
        } catch {
            finishVerification(attempt, error: error as? LocalizedError ?? AccountSessionError.activationFailed)
        }
    }

    // MARK: - 登出

    /// 主动登出。
    ///
    /// SQLite 切到匿名库后才发布退出，用户可以继续从设置里选择其他已保存账号。
    func signOut() async {
        guard !isChangingAccount, !isRestoring, !isResettingLocalData else { return }
        cancelSignIn()
        await endSession(retainingAccount: false)
    }

    /// 恢复出厂持有当前账号，避免删除期间通过设置切到另一个用户库。
    func withLocalDataReset(userID: Int64, operation: @MainActor () async throws -> Void) async throws {
        guard state.user?.id == userID, !isAccountOperationInProgress, accountLogin == nil else {
            throw AccountSessionError.activationFailed
        }
        isResettingLocalData = true
        defer { isResettingLocalData = false }
        try await operation()
        try reloadSavedAccounts()
    }

    func releaseSessionForLocalDataReset() async throws {
        guard isResettingLocalData else { throw AccountSessionError.activationFailed }
        cancelSignIn()
        await endSession(retainingAccount: false)
        guard !state.isAuthenticated else { throw AccountSessionError.activationFailed }
    }

    private func clearActiveCredential(retainingAccount: Bool) throws {
        var next = try keychain.loadGitHubAccounts()
        if retainingAccount {
            if let id = next.activeID { next.expire(id) }
            if let user = state.user {
                next.entries[user.id] = .init(account: SavedGitHubAccount(user), token: nil)
            }
        } else {
            next.signOut(state.user?.id ?? next.activeID)
        }
        try keychain.saveGitHubAccounts(next)
        accountVault = next
    }

    /// 清理会话期间禁止再次切换，持久化失败时保留原会话。
    private func endSession(retainingAccount: Bool) async {
        isChangingAccount = true
        defer { isChangingAccount = false }
        let currentLogin = state.user?.login
        do {
            try await changeAccount(to: nil, persist: {
                try self.clearActiveCredential(retainingAccount: retainingAccount)
            }) {
                self.userProfileService?.reset(login: currentLogin)
                self.contributionService?.reset(login: currentLogin)
                self.developerLanguageService?.reset(login: currentLogin)
                self.state = .unauthenticated
                self.lastError = retainingAccount ? NetworkError.unauthorized : nil
                self.shouldShowLoginSheet = false
                self.onSignOut?()
            }
        } catch {
            lastError = error as? LocalizedError ?? AccountSessionError.activationFailed
            return
        }
        AppLog.auth.info("Signed out")
    }

    /// 恢复出厂成功删除加密文件后，同步清除设置窗口仍持有的账号摘要。
    private func reloadSavedAccounts() throws {
        accountVault = try keychain.loadGitHubAccounts()
    }

    // MARK: - 会话被动失效（集中式 401 处理入口）

    /// token 在使用中失效（被 GitHub 吊销 / 改密码 / 权限变更）时调用。
    ///
    /// 与 `signOut()` 的区别：
    /// - `signOut()` 是用户主动登出，不留错误提示；
    /// - 本方法是**被动失效**，会保留一条 `lastError`（"未授权，请重新登录"）给登录页展示。
    ///
    /// 调用来源：`GitHubAPIClient` 的集中式 401 回调（见 `AppDependencies` 接线）。
    /// 所有端点的 401 都汇聚到这里，避免每个调用点各写一套"清 token + 回登录"逻辑。
    ///
    /// 关键约束（防误伤 + 幂等）：
    /// - 仅当当前为"已登录"态才处理。登录流程中（`.unauthenticated` / `.awaitingUserCode`）
    ///   出现的 401 由各自流程处理，这里跳过，避免把进行中的 Device Flow 误判为失效。
    /// - 并发的多个 401 会重复调用本方法，首个把状态切走后，后续因 guard 直接 no-op。
    /// - `@MainActor`：状态变更只在主线程，由回调侧负责 hop 到主线程。
    func invalidateSession() async {
        guard state.isAuthenticated, !isAccountOperationInProgress else { return }
        cancelSignIn()
        await endSession(retainingAccount: true)
    }

    func invalidateSession(requestToken: String?) async {
        guard let requestToken,
              let activeToken = try? keychain.loadGithubToken(),
              activeToken.trimmingCharacters(in: .whitespacesAndNewlines) == requestToken else { return }
        await invalidateSession()
    }

    // MARK: - 接收 service 推送的最新 user（反向 push）

    /// `UserProfileService` 在后台拉到新 user（TTL 到期 / 用户手动刷新）后调用本方法，
    /// 把新数据写回 `state.user`，让所有观察 `authSession.state` 的视图自然重渲染。
    ///
    /// 与 `signIn` / `restoreSessionIfAvailable` 的区别：
    /// - 那两条路径是"从未登录 → 已登录"的状态迁移，可能伴随 token 落 Keychain；
    /// - 本方法是"已登录态内的 profile 字段刷新"，**仅替换 user，不动 token / lastError**。
    ///
    /// 关键约束（防误伤）：
    /// - 仅在当前是 `.authenticated` 且 **user.id 匹配**时替换。否则视为：
    ///   ① 已登出（state == .unauthenticated）—— 拉到的过期结果直接丢；
    ///   ② 切账号（user.id 不同）—— 也丢，避免把旧账号数据覆盖新账号视图。
    /// - 用 `Equatable` 判等：字段无变化时不重新 emit `state`，避免无意义 SwiftUI diff。
    func acceptRefreshedUser(_ user: GitHubUserDTO) {
        guard case .authenticated(let cur) = state else {
            AppLog.auth.debug("acceptRefreshedUser: not authenticated; ignore")
            return
        }
        guard cur.id == user.id else {
            AppLog.auth.info("acceptRefreshedUser: id mismatch (cur=\(cur.id, privacy: .public), got=\(user.id, privacy: .public)); ignore")
            return
        }
        if cur != user {
            state = .authenticated(user: user)
            AppLog.auth.debug("acceptRefreshedUser: state updated for login=\(user.login, privacy: .public)")
        }
    }

    // MARK: - PAT 直接登录（2026-06-29 新增）

    /// PAT 复用候选验证与账号提交。校验失败只反馈输入问题，原凭据继续有效。
    func signInWithPAT(_ token: String) async {
        do {
            // App Store 登录必须统一走 ASWebAuthenticationSession，PAT 不能只靠 UI 隐藏。
            try distributionGate.requireAvailable(.personalAccessTokenLogin)
        } catch {
            AppLog.auth.warning("PAT sign-in: blocked for App Store distribution")
            return
        }
        // 与 signIn() 同款守门：一次只允许一个登录流程进行中。
        // 用户在 PAT 折叠区连点两次「使用此 Token 登录」时，第二次 await 立刻返回。
        guard let attempt = beginVerification() else { return }

        do {
            try await verifyAndActivate(token, attempt: attempt)
            finishVerification(attempt)
        } catch NetworkError.unauthorized {
            // 401：Token 无效 / 已过期 / 被撤销
            finishVerification(attempt, error: GithubPATError.invalidToken)
        } catch NetworkError.clientError(statusCode: 403, _) {
            // 403：scope 不足（典型：用户只勾 repo 没勾 public_repo）
            // GitHub /user 在 scope 不足时返回 403 而不是 401，所以单独 catch。
            finishVerification(attempt, error: GithubPATError.insufficientScope)
        } catch is CancellationError {
            finishVerification(attempt)
        } catch {
            finishVerification(attempt, error: error as? LocalizedError ?? AccountSessionError.activationFailed)
        }
    }
}

/// 设置页可恢复的账号错误。
enum AccountSessionError: LocalizedError, Equatable {
    case differentAccount
    case activationFailed

    var errorDescription: String? {
        switch self {
        case .differentAccount: String.l10n("settings.account.differentAccount")
        case .activationFailed: String.l10n("settings.account.activationFailed")
        }
    }
}

// MARK: - PAT 登录错误（2026-06-29 新增）

/// PAT 直接登录路径特有的错误类型。
///
/// 与 `NetworkError` 区分：本枚举专门表达"用户手动输入的 PAT 校验失败"——UI 层
/// 可针对 `invalidToken` / `insufficientScope` 给出"重新粘贴 / 补勾 scope"等精准
/// 引导，而不必从通用 `NetworkError.unauthorized` / `clientError(403)` 反推。
///
/// `Equatable` 让 `AuthSessionPATSignInTests` 可以直接 `#expect(patError == .invalidToken)`。
enum GithubPATError: LocalizedError, Equatable {
    /// 401：Token 无效、已过期或被撤销。
    case invalidToken
    /// 403：Token 有效但 scope 不足（典型场景：用户只勾了 `repo` 没勾 `public_repo`）。
    case insufficientScope

    var errorDescription: String? {
        switch self {
        case .invalidToken:
            return String.l10n("authV2.pat.error.invalidToken")
        case .insufficientScope:
            return String.l10n("authV2.pat.error.insufficientScope")
        }
    }
}
