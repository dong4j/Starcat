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

    /// 最近一次错误（用户取消、网络失败等），UI 用于展示。
    var lastError: (any LocalizedError)?

    /// 是否处于登录进行中（用于禁用按钮、显示 Spinner）。
    var isAuthenticating: Bool = false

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
    /// D-02：依赖协议而非具体 actor，便于单测注入 Mock。
    private let apiClient: any GitHubAPIClientProtocol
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

    /// 2026-06-12 多账号 DB 隔离：登录态变化时通知 `AppDependencies` 切换 SQLite 数据库。
    ///
    /// **触发时机**（参数语义：非 nil = 切到该 user 的 DB，nil = 切到 `_anonymous`）：
    /// - `runDeviceFlow` 拿到 user 后、emit `.authenticated` 之前 → 传 `user.id`
    /// - `restoreSessionIfAvailable` 命中用户资料缓存后、emit `.authenticated` 之前 → 传 `user.id`
    /// - 启动校验 `/user` 成功后，若尚未为已恢复账号完成切库，则在 emit `.authenticated` 前传 `user.id`
    /// - `signOut` 末尾、调 `onSignOut?()` 之前 → 传 `nil`
    /// - `invalidateSession` 末尾、调 `onSignOut?()` 之前 → 传 `nil`
    ///
    /// **时序约束（关键！）**：必须 `await` 完成 DB 切换后再 emit state。
    /// 否则 HomeView `.task` 观察到 `.authenticated` 后立刻启动 SyncManager 拉 stars，
    /// Repository.database.writer 还指向上一个用户的 pool，会把新账号数据写到旧 DB。
    ///
    /// **场景**：dong4j 拍板"先退出再登录"，不存在登录态硬切，
    /// 因此 DB reopen 时所有后台任务都该已停（由 onSignOut 链路保证）。
    var onUserSessionChanged: (@MainActor (Int64?) async -> Void)?

    /// 当前实际打开的账号数据库 ID（由装配方注入，如 `{ [db] in db.currentUserId }`）。
    ///
    /// P2-4 启动恢复去重：缓存激活路径已为账号完成切库后，`/user` 验证成功
    /// 无需再走一次完整的 `onUserSessionChanged` 重型屏障（服务重置 + Spotlight +
    /// RAG 回填等）。以「实际打开的数据库」为准：
    /// - 查询结果等于 `user.id` → 切库已生效，验证路径跳过重复回调；
    /// - 返回 `nil` 或不同 ID（未注入 / 首次切库失败仍停留旧库）→ 照常重试完整回调；
    /// - 属性本身 `nil`（测试夹具未装配）→ 行为退回原有的无条件切换。
    var activeDatabaseUserID: (@MainActor () -> Int64?)?

    /// Gist 补权只替换当前账号的凭据。观察此代次可重新探测能力，且不触发切库或全量同步。
    private(set) var gistCredentialRevision = 0

    func currentGistCredential() -> GistCredential? {
        guard !isAuthenticating, let user = state.user,
              let token = try? keychain.loadGithubToken(), !token.isEmpty
        else { return nil }
        return GistCredential(accountID: user.id, token: token)
    }

    /// 候选令牌已用专属请求确认身份及权限后才替换，失败或取消时现有会话仍可用。
    func replaceGistCredential(_ token: String, expected: GistCredential, identity: GistIdentity) throws {
        guard currentGistCredential() == expected, identity.id == expected.accountID else {
            throw GistError.accountChanged
        }
        try keychain.storeGithubToken(token)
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
        distributionGate: DistributionGate = DistributionGate()
    ) {
        self.oauthService = oauthService
        self.apiClient = apiClient
        self.keychain = keychain
        self.webAuthenticationSession = webAuthenticationSession
        self.distributionGate = distributionGate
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

        let diagnostic = DiagnosticOperation(category: "auth", name: "restore")
        let tokenOpt: String?
        do {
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

        // ① UserProfileService prime：磁盘上有 cached profile 时立刻 emit state，
        //    让 sidebar / detail 0 ms 就能渲染出内容，避免启动期 200-800ms 空白窗。
        //    随后 ② 路径异步拉 /user 校验 token + 刷新数据，期间 sidebar 已经渲染好了。
        if let cached = userProfileService?.primeFromCache() {
            await activateCachedSession(cached)
            AppLog.auth.info("restore: primed from cache login=\(cached.login, privacy: .public); verifying via /user...")
        }

        do {
            let user = try await apiClient.getCurrentUser()
            // 多账号 DB 隔离：先把 SQLite 切到该 user 的目录，再 emit state。
            // 注入方 AppDependencies 拿到 user.id 调 database.reopen，
            // 让后续 SyncManager 等所有 Repository query 都打到正确的 DB 文件。
            // P2-4：缓存激活已为同账号完成切库时，这里省掉第二次完整回调。
            await syncDatabaseAfterVerification(for: user.id)
            self.state = .authenticated(user: user)
            // ② 用真实数据覆盖 prime 出来的快照，并让 service 写盘
            userProfileService?.acceptFromAuth(user)
            contributionService?.load(login: user.login)
            developerLanguageService?.load(login: user.login)
            AppLog.auth.info("restore: success login=\(user.login, privacy: .public)")
            diagnostic.finish(fields: ["authenticated": .boolean(true)])
        } catch NetworkError.unauthorized {
            diagnostic.finish(.failed, error: NetworkError.unauthorized,
                              fields: ["credentialRetained": .boolean(false)])
            AppLog.auth.warning("restore: token invalid (401); clearing")
            try? keychain.deleteGithubToken()
            // 401 时清掉 cached profile，避免下次启动 prime 出错误账号的数据
            let staleLogin = state.user?.login
            userProfileService?.reset(login: staleLogin)
            // 2026-06-15 修复:与 userProfileService 对称清掉草坪缓存。
            // 启动期 401 极少能命中(此时 ContributionService 多半还没 load 过、payload/lastFetchedAt 都是 nil),
            // 但保持与 signOut / invalidateSession 三处对称,任何"token 失效"路径都同款清理,语义更可靠。
            contributionService?.reset(login: staleLogin)
            developerLanguageService?.reset(login: staleLogin)
            // 多账号 DB 隔离：token 失效 = 进入未登录态，DB 切到 _anonymous
            await onUserSessionChanged?(nil)
            self.state = .unauthenticated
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
        await onUserSessionChanged?(user.id)
        // 语言统计也必须在首屏挂载前恢复；这里只读磁盘，离线或 `/user` 缓慢时仍可显示。
        developerLanguageService?.primeFromCache(login: user.login)
        state = .authenticated(user: user)
    }

    /// `/user` 启动校验成功后的切库决策（P2-4）。
    ///
    /// 缓存激活路径（`activateCachedSession`）已为同一账号完成切库时，第二次完整
    /// 回调（服务重置 + Spotlight + RAG 回填的重型屏障）可以省掉；以「实际打开
    /// 的数据库」为准：注入缺失或首次切库失败（currentUserId 未变）时照常触发，
    /// 保留冷启动无缓存、换号、切库失败重试等既有语义。
    /// 收口成独立方法便于单测——restoreSessionIfAvailable 整体被测试 host 的
    /// Keychain 门控挡住，端到端跑不到这里。
    func syncDatabaseAfterVerification(for userID: Int64) async {
        // `?()` 结果是 Int64??，Optional 提升后与 userID 比较：
        // 属性 nil / currentUserId nil / 不同账号都判不等 → 走完整回调。
        if activeDatabaseUserID?() != userID {
            await onUserSessionChanged?(userID)
        }
    }

    // MARK: - 登录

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
        guard !isAuthenticating else { return }
        isAuthenticating = true
        lastError = nil

        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.runDeviceFlow()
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
        guard !state.isAuthenticated else { return }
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
        // 与 Device Flow 同款守门：一次只允许一个登录流程进行中
        guard !isAuthenticating else { return }
        isAuthenticating = true
        lastError = nil
        shouldShowLoginSheet = false  // Web Flow 主动触发（用户在登录页内点 Web Flow 入口）→ 清 flag

        Task { [weak self] in
            guard let self else { return }
            await self.runWebFlow()
        }
    }

    /// Web Flow 主流程：beginWebFlow → emit state → 展示系统认证页 → 等回调。
    private func runWebFlow() async {
        defer {
            isAuthenticating = false
        }
        do {
            let info = try await oauthService.beginWebFlow()
            self.state = .awaitingWebCallback(info)
            try webAuthenticationSession.start(
                authorizationURL: info.authorizationURL,
                callbackURLScheme: AppConstants.oauthCallbackScheme
            ) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let callbackURL):
                    Task { await self.handleWebFlowCallback(url: callbackURL) }
                case .failure(.cancelled):
                    self.finishCancelledWebFlow()
                case .failure(let error):
                    AppLog.auth.error("Web Flow: system session failed: \(error.localizedDescription, privacy: .public)")
                    self.lastError = error
                    self.state = .unauthenticated
                    Task { await self.oauthService.resetWebFlow() }
                }
            }
            AppLog.auth.info("Web Flow: presented ASWebAuthenticationSession, waiting for starcat://callback")
        } catch {
            AppLog.auth.error("Web Flow: begin failed: \(error.localizedDescription, privacy: .public)")
            self.lastError = error as? LocalizedError
            self.state = .unauthenticated
            Task { await oauthService.resetWebFlow() }
        }
    }

    /// 取消 Web Flow（用户在 awaitingWebCallback 态点 Cancel）。
    func cancelWebFlow() {
        webAuthenticationSession.cancel()
        finishCancelledWebFlow()
    }

    /// 用户关闭系统认证窗口或点击 Web Flow 的 Cancel 时统一收尾。
    private func finishCancelledWebFlow() {
        isAuthenticating = false
        state = .unauthenticated
        lastError = nil
        shouldShowLoginSheet = false
        Task { await oauthService.resetWebFlow() }
    }

    /// 处理 `starcat://callback?code=...&state=...` 回调 URL。
    ///
    /// 主入口：`ASWebAuthenticationSession` completion。App 的 `.onOpenURL` 保留为兼容兜底。
    ///
    /// 行为：
    /// 1. 校验当前 state 必须是 `.awaitingWebCallback`（否则忽略，避免误处理 Device Flow 路径
    ///    或已登出态的回调）
    /// 2. 校验 callback 的 state 必须匹配（防 CSRF）
    /// 3. 校验未过期（expiresAt 之后）
    /// 4. `oauthService.exchangeCodeForToken(code)` 换 token
    /// 5. 落 Keychain + 拉 /user + emit `.authenticated(user)`
    /// 6. 失败回滚：state 切回 .unauthenticated + lastError
    func handleWebFlowCallback(url: URL) async {
        // 1. URL 合法性校验：scheme == starcat && path == /callback
        guard url.scheme == AppConstants.oauthCallbackScheme else { return }
        guard url.host == "callback" else { return }

        // 2. state 必须是 .awaitingWebCallback（防误处理：Device Flow / 登出后收到 URL）
        guard case let .awaitingWebCallback(info) = state else {
            AppLog.auth.warning("Web Flow callback ignored: state is not .awaitingWebCallback")
            return
        }

        // 3. 解析 query
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            self.lastError = GithubOAuthError.unexpectedResponse(message: "Callback URL missing query items")
            self.state = .unauthenticated
            return
        }
        let code = queryItems.first(where: { $0.name == "code" })?.value ?? ""
        let callbackState = queryItems.first(where: { $0.name == "state" })?.value ?? ""

        // 4. 校验 state 一致（防 CSRF）
        guard !callbackState.isEmpty, callbackState == info.state else {
            AppLog.auth.warning("Web Flow callback: state mismatch (expected_prefix=\(info.state.prefix(8), privacy: .public), got=\(callbackState.prefix(8), privacy: .public))")
            self.lastError = GithubOAuthError.unexpectedResponse(message: "OAuth state mismatch")
            self.state = .unauthenticated
            return
        }

        // 5. 校验未过期
        guard Date() < info.expiresAt else {
            AppLog.auth.warning("Web Flow callback: expired (expires_at=\(info.expiresAt, privacy: .public))")
            self.lastError = GithubOAuthError.codeExpired
            self.state = .unauthenticated
            return
        }

        // 6. 校验 code 非空
        guard !code.isEmpty else {
            self.lastError = GithubOAuthError.unexpectedResponse(message: "Callback missing code")
            self.state = .unauthenticated
            return
        }

        // 7. 换 token + 落 Keychain + 拉 /user
        do {
            let token = try await oauthService.exchangeCodeForToken(code: code)
            try keychain.storeGithubToken(token)

            // 8. 拉 /user 验证
            let user = try await apiClient.getCurrentUser()
            await onUserSessionChanged?(user.id)
            self.shouldShowLoginSheet = false
            self.state = .authenticated(user: user)
            userProfileService?.acceptFromAuth(user)
            contributionService?.load(login: user.login)
            developerLanguageService?.load(login: user.login)
            AppLog.auth.info("Web Flow: success login=\(user.login, privacy: .public)")
        } catch {
            AppLog.auth.error("Web Flow: callback failed: \(error.localizedDescription, privacy: .public)")
            // 失败回滚：清掉临时写入的 token（如果 storeGithubToken 成功过但后面失败）
            try? keychain.deleteGithubToken()
            self.lastError = error as? LocalizedError
            self.state = .unauthenticated
        }
    }

    /// 取消进行中的登录。
    func cancelSignIn() {
        pollingTask?.cancel()
        pollingTask = nil
        isAuthenticating = false
        state = .unauthenticated
        // 同步清 flag：用户点 X 关 sheet 时也要走这条路径
        shouldShowLoginSheet = false
        Task { await oauthService.reset() }
    }

    private func runDeviceFlow() async {
        defer {
            self.isAuthenticating = false
            self.pollingTask = nil
        }

        do {
            // 阶段 1：拿 user_code
            let info = try await oauthService.beginDeviceFlow()
            self.state = .awaitingUserCode(info)

            // 阶段 2：轮询 token
            let token = try await oauthService.awaitAccessToken()
            try keychain.storeGithubToken(token)
            AppLog.auth.info("Token stored to local file")

            // 阶段 3：拉 /user 验证 + 取信息
            let user = try await apiClient.getCurrentUser()
            // 多账号 DB 隔离：先把 SQLite 切到该 user 的目录，再 emit state。
            // 必须在 emit .authenticated 之前完成，否则 HomeView 观察到状态变化
            // 启动的 SyncManager 会把新账号 stars 写到老 DB。
            await onUserSessionChanged?(user.id)
            // 2026-06-29：登录成功 → 同步清 shouldShowLoginSheet，sheet 自动 dismiss。
            self.shouldShowLoginSheet = false
            self.state = .authenticated(user: user)
            // 让 UserProfileService 持久化这次 user，下次启动可以秒显
            userProfileService?.acceptFromAuth(user)
            contributionService?.load(login: user.login)
            developerLanguageService?.load(login: user.login)
            AppLog.auth.info("Sign-in complete: login=\(user.login, privacy: .public)")
        } catch is CancellationError {
            AppLog.auth.info("Sign-in cancelled by user")
            self.state = .unauthenticated
        } catch NetworkError.cancelled {
            AppLog.auth.info("Sign-in cancelled")
            self.state = .unauthenticated
        } catch let error as LocalizedError {
            AppLog.auth.error("Sign-in failed: \(error.localizedDescription, privacy: .public)")
            self.lastError = error
            self.state = .unauthenticated
        } catch {
            AppLog.auth.error("Sign-in failed (unknown): \(error.localizedDescription, privacy: .public)")
            self.state = .unauthenticated
        }
    }

    // MARK: - 登出

    /// 主动登出。
    ///
    /// **2026-06-12 起改为 async**：内部要 `await onUserSessionChanged?(nil)`
    /// 让 SQLite 在本调用返回前切到 `_anonymous` 占位库。否则会出现
    /// "signOut 同步返回 → 用户立即点登录 B → reopen(nil) 与 reopen(B.id) 并发，
    /// 后排队的 reopen(nil) 把刚切到 B 的 DB 又切回 anonymous" 的时序 bug。
    /// 调用方（SidebarHeaderView）需在 Button action 内 `Task { await ... }` 包一下。
    func signOut() async {
        let currentLogin = state.user?.login
        do {
            try keychain.deleteGithubToken()
        } catch {
            AppLog.auth.error("Logout: failed to delete token: \(error.localizedDescription, privacy: .public)")
        }
        // 清掉 cached profile（含磁盘 + lastLogin），下次启动是干净的未登录态
        userProfileService?.reset(login: currentLogin)
        // 2026-06-15 修复:与 userProfileService 对称清掉草坪 service 的内存 + 磁盘缓存。
        // 否则切到 B 账号后 sidebar `.task` 触发 `load(login: B)` 会因 lastFetchedAt 还在 A
        // 那次成功的 3h TTL 窗口内被直接 no-op,草坪一直挂着 A 的数据(详见 contributionService 字段注释)。
        contributionService?.reset(login: currentLogin)
        developerLanguageService?.reset(login: currentLogin)
        state = .unauthenticated
        lastError = nil
        // 2026-06-29：登出 → 同步清 shouldShowLoginSheet
        shouldShowLoginSheet = false
        // R-01：清空 StarredRegistry，避免下个用户登录看到上个用户的 star 状态
        onSignOut?()
        // 多账号 DB 隔离：DB 切到 _anonymous 占位库（同步 await，保证返回前 DB 已切换）
        await onUserSessionChanged?(nil)
        AppLog.auth.info("Signed out")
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
    /// **2026-06-12 起改为 async**：与 `signOut()` 同源，需 await `onUserSessionChanged?(nil)`
    /// 同步完成 DB 切换。调用方（GitHubAPIClient 的 unauthorizedHandler）已在 Task 里，
    /// 加 await 即可。
    func invalidateSession() async {
        guard state.isAuthenticated else { return }
        AppLog.auth.warning("Session invalidated (401/unauthorized in use); clearing token")
        let currentLogin = state.user?.login
        do {
            try keychain.deleteGithubToken()
        } catch {
            AppLog.auth.error("invalidateSession: failed to delete token: \(error.localizedDescription, privacy: .public)")
        }
        userProfileService?.reset(login: currentLogin)
        // 2026-06-15 修复:与 signOut 路径同步清草坪 service,避免 B 登录后 sidebar 显示 A 的草坪。
        contributionService?.reset(login: currentLogin)
        developerLanguageService?.reset(login: currentLogin)
        state = .unauthenticated
        // 2026-06-29：401 被动失效 → 同步清 shouldShowLoginSheet，让 sheet 自动 dismiss
        shouldShowLoginSheet = false
        // 复用 network.error.unauthorized 文案（"未授权，请重新登录。"）在登录页提示用户。
        lastError = NetworkError.unauthorized
        // R-01：清空 StarredRegistry（与 token 同步失效）
        onSignOut?()
        // 多账号 DB 隔离：401 被动失效时也切到 _anonymous，与主动 signOut 同语义
        await onUserSessionChanged?(nil)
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

    /// 用用户手动粘贴的 GitHub Personal Access Token 登录。
    ///
    /// 与 Device Flow (`signIn()` → `runDeviceFlow()`) 的区别：
    /// - Device Flow 走"beginDeviceFlow → 轮询 token"两阶段，由 `oauthService` 协议包；
    /// - PAT 直接输入**不**走 `oauthService`——用户已经把 token 拿到手了，只缺 GitHub
    ///   端的 `/user` 校验。直接复用 `KeychainManager.storeGithubToken` + `getCurrentUser`
    ///   即可，**不**新增 grant type、不动 `GithubOAuthServiceProtocol`。
    ///
    /// 状态机走"无中间态"——不发 `awaitingUserCode`，直接三段：
    /// ① 临时把 token 写入 Keychain（让 `KeychainTokenProvider.currentToken()` 立刻可用）
    /// ② `apiClient.getCurrentUser()` 校验
    /// ③ 成功 → 切 `.authenticated(user)` + 触发 onUserSessionChanged + 让 service 加载；
    ///    失败 → 回滚 Keychain（防下次启动 `restoreSessionIfAvailable` 误判为已登录）
    ///    + `lastError` 标记 + 保持 `.unauthenticated`。
    ///
    /// 关键约束：
    /// - 一次只允许一个登录流程进行中（与 `signIn()` 同样的 `isAuthenticating` 守门）。
    /// - 不强制 token prefix（`ghp_*` / `github_pat_*` / `gho_*` 都接受）—— 校验交给
    ///   GitHub 服务端 401，靠 `errorDescription` 提示用户。
    /// - 任何失败路径（401 / 403 / 网络错）都必须回滚 Keychain，**不留垃圾 token**。
    /// - `lastError` 区分 401 / 403 走 `GithubPATError` 让 UI 给出精准文案；网络错沿用
    ///   `NetworkError.transport` 文案。
    /// - 验证后 token 保留（不会因为后续 401 之外的错误丢掉 PAT）——只有失败路径才删。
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
        guard !isAuthenticating else { return }
        isAuthenticating = true
        lastError = nil

        // 阶段 1：临时写入 Keychain
        // 复用 storeGithubToken，让 KeychainTokenProvider.currentToken() 立刻可用，
        // 走 `GitHubAPIClient` 内部的 Authorization 注入路径。
        do {
            try keychain.storeGithubToken(token)
            AppLog.auth.info("PAT sign-in: token written to Keychain (length=\(token.count, privacy: .public))")
        } catch {
            AppLog.auth.error("PAT sign-in: storeGithubToken failed: \(error.localizedDescription, privacy: .public)")
            // Keychain 错误通常是 KeychainError（实现 LocalizedError），但 catch 块类型是 any Error，
            // 这里走 `as? LocalizedError` 安全降级；cast 失败时 lastError 为 nil，UI 走兜底文案。
            self.lastError = error as? LocalizedError
            self.state = .unauthenticated
            isAuthenticating = false
            return
        }

        // 阶段 2：拉 /user 校验 + 阶段 3：成功/失败收尾
        // 把所有 catch 集中到一个 do 块里，避免在每个 catch 里重复写 isAuthenticating = false。
        do {
            let user = try await apiClient.getCurrentUser()

            // 成功路径——与 runDeviceFlow 尾段对称
            // （多账号 DB 隔离 → 必须 await onUserSessionChanged 后再 emit .authenticated）
            await onUserSessionChanged?(user.id)
            // 2026-06-29：登录成功 → 同步清 shouldShowLoginSheet
            self.shouldShowLoginSheet = false
            self.state = .authenticated(user: user)
            userProfileService?.acceptFromAuth(user)
            contributionService?.load(login: user.login)
            developerLanguageService?.load(login: user.login)
            AppLog.auth.info("PAT sign-in: success login=\(user.login, privacy: .public)")
            isAuthenticating = false
        } catch NetworkError.unauthorized {
            // 401：Token 无效 / 已过期 / 被撤销
            rollbackPATToken()
            self.lastError = GithubPATError.invalidToken
            self.state = .unauthenticated
            AppLog.auth.warning("PAT sign-in: 401 (token invalid/expired/revoked)")
            isAuthenticating = false
        } catch NetworkError.clientError(statusCode: 403, _) {
            // 403：scope 不足（典型：用户只勾 repo 没勾 public_repo）
            // GitHub /user 在 scope 不足时返回 403 而不是 401，所以单独 catch。
            rollbackPATToken()
            self.lastError = GithubPATError.insufficientScope
            self.state = .unauthenticated
            AppLog.auth.warning("PAT sign-in: 403 (insufficient scope)")
            isAuthenticating = false
        } catch {
            // 网络错 / 其它 4xx / 5xx：回滚 token + 透传 lastError 让 UI 显示原始原因
            // NetworkError 已实现 LocalizedError，cast 几乎不会失败；cast 失败时 UI 走兜底文案。
            rollbackPATToken()
            self.lastError = error as? LocalizedError
            self.state = .unauthenticated
            AppLog.auth.error("PAT sign-in: failed: \(error.localizedDescription, privacy: .public)")
            isAuthenticating = false
        }
    }

    /// PAT 登录失败时回滚 Keychain 中的临时 token。
    ///
    /// 关键约束（与 runDeviceFlow 路径不同：Device Flow 成功后 token 也保留，
    /// 失败时由 reset() 兜底；PAT 路径必须在每条 catch 里显式删掉，否则下次启动
    /// `restoreSessionIfAvailable` 会用失效 token 调 /user → 401 → 误清掉其它状态。
    ///
    /// 失败容忍：delete 自身失败也不抛错（已经走到 catch 分支，状态机不能再坏）。
    private func rollbackPATToken() {
        do {
            try keychain.deleteGithubToken()
        } catch {
            AppLog.auth.error("PAT sign-in: rollback deleteGithubToken failed: \(error.localizedDescription, privacy: .public)")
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
