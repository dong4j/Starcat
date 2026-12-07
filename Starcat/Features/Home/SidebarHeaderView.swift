//
//  SidebarHeaderView.swift
//  Starcat
//
//  Sidebar 顶部用户信息卡片。
//
//  布局参考用户提供的设计图：
//  - 头像（圆形，56pt）
//  - 显示名 + @login
//  - 三栏统计：本地 Starred / 远程 Followers / 远程 Following
//  - 点击头像 → 跳转 GitHub 主页；右上角"…"按钮 → 账户浮层；左上角分享按钮 → 分享卡 sheet
//
//  设计约束：
//  - 账户资料以主窗口边缘定位，按钮只提供箭头锚点。
//  - 数据来源：本地 starred 计数走 HomeViewModel.totalCount；
//    Followers/Following 走 AuthSession 的 user 字段（首次 /user 调用时拉到）
//  - 未授权态：不渲染（Sidebar 在登录后才挂载）
//

import SwiftUI
import AppKit
import Combine

struct SidebarHeaderView: View {
    /// 浮层沿头像行右缘加上留白，定位到实际侧栏边缘。
    private static let horizontalInset: CGFloat = 14
    private static let accountMenuHitSize: CGFloat = 22

    /// 图谱由主窗口承载，统计卡不自行创建窗口或持有网络任务。
    var onOpenFollowGraph: (FollowGraphRelation) -> Void = { _ in }
    var onOpenStarHistory: () -> Void = {}
    /// 与 Explore 侧栏共享的新功能标识状态，保证同一功能在任一入口点击后不再提示。
    var newFeatureBadgeStore: NewFeatureBadgeStore

    @Environment(AuthSession.self) private var authSession
    @Environment(HomeViewModel.self) private var viewModel
    /// 减少动态效果时直接更新背景颜色，不播放选中项的颜色过渡。
    @Environment(\.starcatReduceMotion) private var reduceMotion
    /// HOM-173：分享卡需要消费贡献草坪 payload；ContributionService 已在 AppDependencies 注入。
    @Environment(ContributionService.self) private var contributionService
    /// HOM-174：Pro 用户标识需要从 AppSettings 获取。
    @Environment(AppSettings.self) private var appSettings
    @Environment(AppDependencies.self) private var dependencies
    /// 用户名 Pro 渐变随明暗主题切换：浅色要保证对比度，深色对齐暖色头像环。
    @Environment(\.colorScheme) private var colorScheme
    /// 2026-06-06 A 方案：accountMenu 中"刷新个人信息"项触发 `load(force: true)`，
    /// 同时让贡献草坪和开发语言也跟着刷一下（用户主动刷新时一并更新）。
    @Environment(UserProfileService.self) private var userProfileService
    /// 刷新时间的相对文案必须跟随 App 内语言设置，不能退回系统 locale。
    @Environment(\.locale) private var locale
    /// 个人语言条与分享卡共用自有公开仓库的统计，不使用 starred 项目语言分布。
    @Environment(DeveloperLanguageService.self) private var developerLanguageService

    /// 当前在 Trending 页面选中的 repo（仅在 Trending 页面有效，Manage 页面为 nil）。
    ///
    /// 用于让 sidebar 头像背景的语言色在 Trending 页也能联动：
    /// - Manage 页面：用 `viewModel.selectedRepo?.language`
    /// - Trending 页面：用 `trendingRepo?.language`
    /// `HomeView` 持有真源 `@State selectedTrendingRepo`，通过 `SidebarView` 透传到这里。
    /// 取色优先级：Manage 选中 > Trending 选中 > Activity 选中 > `.accentColor`（系统蓝兜底）。
    var trendingRepo: TrendingRepo?
    /// 当前在 Activity 页面选中卡片的强调色。
    ///
    /// `ActivityItem.accentColor` 已经把“repo 主语言色优先、无语言时分类色兜底”的规则收口，
    /// 这里只消费最终颜色，避免 SidebarHeaderView 反向理解 Activity 的分类 / repo 细节。
    var activityTintColor: Color?

    /// 登录表单 sheet 显示状态。
    @State private var showLoginSheet: Bool = false

    /// HOM-173：分享卡 sheet 显示状态。
    /// 点击头像左侧分享图标时打开；sheet 关闭回调置回 false。
    @State private var showShareCardSheet: Bool = false

    /// 每次打开资料浮层时更新基准时间，避免刷新提示停留在旧值。
    @State private var accountMenuReferenceDate = Date()
    @State private var accountPopoverUserID: Int64?
    @State private var switchingAccountID: Int64?
    @State private var accountSwitchError: String?

    var body: some View {
        VStack(spacing: 6) {
            switch authSession.state {
            case .authenticated(let user):
                avatarRow(user: user)
                identity(user: user)
                // HOM-PROFILE 2026-06-05：bio + 个人主页快捷链接图标行；
                // 全部字段为空时该 view 自身不渲染内容，不会浪费垂直空间。
                ProfileLinksRow(user: user)
                // 15pt 热区在 3pt 色条上下各留 6pt，组内不再叠加外层间距。
                VStack(spacing: 0) {
                    statsRow(user: user)
                    developerLanguageBar
                }
            case .unauthenticated, .awaitingUserCode, .awaitingWebCallback:
                // 2026-06-29：把 .awaitingWebCallback 也归到 unauthenticated 显示分支
                // ——sidebar 头像卡不需要区分"正在走哪个 flow"，反正都是未登录态
                unauthenticatedAvatarRow()
                unauthenticatedIdentity()
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.top, 8)
        // 登录态由色条下方 6pt 热区与草坪顶部 2pt 组成 8pt 间距。
        .padding(.bottom, authSession.state.isAuthenticated ? 0 : 12)
        .background(alignment: .top) { sidebarTintBackground }
        // HOM-175：防御性兜底，强制整张头像卡严格按内容尺寸（垂直方向不被拉伸）。
        // 即便未来子视图（avatarRow / ProfileLinksRow / statsRow）再次引入垂直
        // flexible 元素（Spacer / .frame(maxHeight: .infinity) 等），SidebarHeaderView
        // 整体高度依然由 ideal size 决定，不会与同栏的 sidebarList 抢占可用高度。
        // 水平方向继续随父级宽度扩展（保持 sidebar 240~320pt 范围内填满）。
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $showLoginSheet) {
            GithubAuthView()
                .appLocaleEnvironment()
        }
        // HOM-173：分享卡 sheet。仅在登录态可触发（按钮本身只在 authenticated 行渲染）。
        // 闭包里取 user 是为了避开 SwiftUI sheet 闭包捕获 outer state 的延迟问题——
        // sheet 内部不再读 authSession.state，避免登出态飘进卡片导致空内容。
        .sheet(isPresented: $showShareCardSheet) {
            if case .authenticated(let user) = authSession.state {
                ShareCardSheet(
                    user: user,
                    starredCount: viewModel.totalCount,
                    contribution: contributionService.payload,
                    developerLanguages: developerLanguageService.snapshot,
                    isProUser: appSettings.isProUser,
                    onClose: { showShareCardSheet = false }
                )
                .environment(dependencies.userProfileService)
                .appSheetRootEnvironment(dependencies)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedOpenShareCardRequested)) { _ in
            guard case .authenticated = authSession.state else { return }
            showShareCardSheet = true
            NotificationCenter.default.post(name: .gettingStartedDidShareProfile, object: nil)
        }
        .onChange(of: authSession.state) { oldState, newState in
            if oldState.user?.id != newState.user?.id {
                accountPopoverUserID = nil
                accountSwitchError = nil
            }
            if newState.isAuthenticated {
                showLoginSheet = false
            } else {
                // 登出时强制关闭分享卡（防止后台 sheet 残留显示旧用户信息）
                showShareCardSheet = false
            }
        }
    }

    /// 直接消费现有快照，以详情页相同的 Top 5 + Other 规则展示完整比例。
    /// 只增加展示入口，加载、缓存与手动刷新仍由现有开发语言服务负责。
    private var developerLanguageBar: some View {
        let bytesByLanguage = developerLanguageService.snapshot?.languages.reduce(
            into: [String: Int]()
        ) { result, entry in
            result[entry.name] = entry.bytes
        } ?? [:]

        return LanguageDistributionBar(
            segments: RepositoryLanguageDistributionViewModel.makeSegments(from: bytesByLanguage),
            barHeight: 3,
            hoverHeight: 15
        )
    }

    // MARK: - 选中 repo 语言色背景

    /// 当前选中 repo 的语言色 → 头像卡区主题色。
    ///
    /// 取色优先级（沿用 `LanguageColor.color(for:)` 单一信任源，与列表 row / 详情页 hero 同源）：
    /// 1. Manage 页面选中 repo 的 `language`（`viewModel.selectedRepo?.language`）
    /// 2. Trending 页面选中 repo 的 `language`（`trendingRepo?.language`，2026-06-02 21:38 接入）
    /// 3. Activity 页面选中卡片的 `accentColor`（2026-06-05 接入；repo 语言色优先，分类色兜底）
    /// 4. 都没选中 → `.accentColor`（系统蓝兜底）
    ///
    /// 设计上 Manage / Trending 同时只能有一个选中：
    /// - 切到 Trending 页面时 `HomeView.onChange(of: selectedSidebarPage)` 会清掉 Manage 选中
    /// - 反之亦然
    /// 所以"优先 Manage"的顺序在正常状态下不会有歧义；保留这个顺序仅作防御性兜底。
    private var sidebarTintColor: Color {
        if let language = viewModel.selectedRepo?.language, !language.isEmpty {
            return LanguageColor.color(for: language)
        }
        if let language = trendingRepo?.language, !language.isEmpty {
            return LanguageColor.color(for: language)
        }
        if let activityTintColor {
            return activityTintColor
        }
        return .accentColor
    }

    /// 沿用原静态帧的双层遮罩：四边透明，亮部集中在头像附近，不在标题栏形成硬边。
    /// 颜色与形状分开，只有选中色变化时才补间，不为静止背景保留刷新时钟。
    private var sidebarTintBackground: some View {
        let tint = sidebarTintColor
        return Rectangle()
            .fill(tint.opacity(0.35))
            .mask(Self.verticalFadeMask)
            .mask(Self.horizontalFadeMask)
            // 向标题栏延伸，但不改变头像区尺寸或命中区域。
            .ignoresSafeArea(edges: .top)
            .animation(
                reduceMotion || dependencies.sidebarAnimationCoordinator.suppressSidebarTintAnimation
                    ? nil
                    : .easeInOut(duration: 0.45),
                value: tint
            )
            .allowsHitTesting(false)
    }

    private static let verticalFadeMask = LinearGradient(
        gradient: Gradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.18),
            .init(color: .black.opacity(0.30), location: 0.62),
            .init(color: .clear, location: 1)
        ]),
        startPoint: .top, endPoint: .bottom
    )

    private static let horizontalFadeMask = LinearGradient(
        gradient: Gradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.28),
            .init(color: .black, location: 0.72),
            .init(color: .clear, location: 1)
        ]),
        startPoint: .leading, endPoint: .trailing
    )

    // MARK: - 未登录态

    private func unauthenticatedAvatarRow() -> some View {
        ZStack(alignment: .topTrailing) {
            UserAvatar(
                isLoggedIn: false,
                avatarUrl: nil,
                login: nil,
                onLoginTapped: { showLoginSheet = true }
            )
            .gettingStartedAnchor(.signIn)
        }
    }

    private func unauthenticatedIdentity() -> some View {
        VStack(spacing: 2) {
            Text("auth.unauthenticated")
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
        }
    }

    // MARK: - 头像行（含账户菜单入口）

    private func avatarRow(user: GitHubUserDTO) -> some View {
        // 头像 + 左右两个浮动按钮。
        // - 左上角：分享卡按钮
        // - 右上角：账户菜单
        // 两按钮垂直对齐，share 与 ellipsis 都用 16pt SF Symbol 保持高度一致。
        // 之所以用 ZStack 而非把按钮塞在 UserAvatar 内：
        // ① UserAvatar 是 Button（点击跳 GitHub 主页），把另一个 Button 嵌进它的 label 里
        //    会产生嵌套 Button 的命中冲突；外层 ZStack 让两个按钮各自独立可点。
        // ② 与右上角已有的 accountMenu() 处理方式保持一致。
        //
        // **HOM-175 2026-06-06 修复（dong4j 反馈：窗口最大化时头像区域被拉长）**：
        // 之前用两个 `VStack { HStack {...}; Spacer() }` 把按钮推到顶部。
        // `Spacer()` 在垂直方向是无限灵活的（min 0、max ∞），
        // 让两个 VStack 的 ideal 高度变成"想要无限大"，
        // 进而让 ZStack 的 ideal 高度也变成"想要无限大"。
        // 这条灵活性传染到外层 `VStack(spacing: 10)`、`SidebarHeaderView`、
        // `SidebarView` 最外层 `VStack(spacing: 0) { sidebarFixedHeader; sidebarList }`，
        // 与 `sidebarList`（List 本身也 flexible）一起变成"按比例分配可用高度"，
        // 窗口越高 → sidebarFixedHeader 越被拉长 → ZStack 内 UserAvatar 居中显示，
        // profile links 行和 stats 区域之间凭空多出一段空白。
        //
        // 修复：用 `ZStack(alignment: .top)` 让所有子项顶部对齐，
        // 并把两个独立 VStack 合并成一条 HStack（左按钮 + Spacer + 右按钮）。
        // 此时 ZStack ideal 高度 = max(UserAvatar 高 62pt, HStack 高 22pt) = 62pt，
        // 不再含 Spacer → 不再 flexible → 不再传染拉伸。
        // HStack 内部水平方向上的 `Spacer()` 不影响垂直 ideal 高度，是合法用法。
        //
        // 视觉上完全等效：原方案中按钮也是顶对齐（VStack 顶部 = ZStack 顶部 = 头像顶部）。
        ZStack(alignment: .top) {
            // 头像（最底层）
            UserAvatar(
                isLoggedIn: true,
                avatarUrl: user.avatarUrl,
                login: user.login,
                status: user.activeStatus,
                avatarCacheVersion: user.updatedAt,
                onLoginTapped: { showLoginSheet = true }
            )
            .gettingStartedAnchor(.signIn)

            // 顶部浮动按钮行：左侧分享卡入口、右侧账户菜单。
            HStack {
                shareCardButton()
                Spacer()
                accountMenu(userID: user.id)
            }
            .background {
                if accountPopoverUserID == user.id {
                    accountPopover(user: user)
                }
            }
        }
    }

    /// HOM-173：分享卡入口按钮。
    /// 头像右侧的浮动图标（2026-06-06 由左侧调换至右侧），
    /// 与左侧"…"账户菜单图标垂直对齐（同样 16pt）。
    /// 点击打开 `ShareCardSheet`，导出当前登录用户的"星际杂志卡 v2"。
    @ViewBuilder
    private func shareCardButton() -> some View {
        Button {
            showShareCardSheet = true
            NotificationCenter.default.post(name: .gettingStartedDidShareProfile, object: nil)
        } label: {
            Image(systemName: "square.and.arrow.up.circle")
                .font(.system(size: 16, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .gettingStartedAnchor(.shareProfile)
        .help(Text("sharecard.button.help"))
        .accessibilityLabel(Text("sharecard.button.help"))
    }

    private func accountMenu(userID: Int64) -> some View {
        Button {
            accountMenuReferenceDate = Date()
            if accountPopoverUserID == userID {
                accountPopoverUserID = nil
            } else {
                accountSwitchError = nil
                accountPopoverUserID = userID
            }
        } label: {
            Image(systemName: "ellipsis.circle.fill")
                .font(.system(size: 16))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: Self.accountMenuHitSize, height: Self.accountMenuHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(Text("profile.extras.title"))
        .accessibilityLabel(Text("profile.extras.title"))
    }

    /// 探针填满整行，让拖动侧栏触发布局更新。最右侧的按钮是箭头和二次点击的锚点。
    private func accountPopover(user: GitHubUserDTO) -> some View {
        ProfileAccountPopoverHost(
            content: ProfileAccountPopover(
                user: user,
                authSession: authSession,
                service: dependencies.profileExtrasService,
                lastRefreshed: userProfileService.lastFetchedAt.map(lastRefreshedText),
                switchingAccountID: switchingAccountID,
                accountSwitchError: accountSwitchError,
                onSelectAccount: selectSavedAccount,
                onRefresh: {
                    dependencies.profileExtrasService.load(user: user, force: true)
                    userProfileService.load(login: user.login, force: true)
                    contributionService.load(login: user.login, force: true)
                    developerLanguageService.load(login: user.login, force: true)
                    Task { await refreshGitHubStarLists(login: user.login) }
                },
                onManageAccounts: openAccountSettings,
                onSignOut: {
                    accountPopoverUserID = nil
                    Task { await authSession.signOut() }
                }
            ),
            sidebarInset: Self.horizontalInset,
            triggerWidth: Self.accountMenuHitSize,
            onDismiss: { accountPopoverUserID = nil }
        )
        // 浮层由 AppKit 宿主管理退场，主窗口切号动画不应延迟拆除探针。
        .transition(.identity)
    }

    private func selectSavedAccount(_ account: SavedGitHubAccount) {
        guard let sourceID = authSession.state.user?.id, sourceID != account.id,
              switchingAccountID == nil, !authSession.isAccountOperationInProgress,
              !authSession.isPresentingAccountLogin else { return }

        accountSwitchError = nil
        if authSession.needsReauthorization(account) {
            authSession.requestAccountLogin(expectedID: account.id)
            openAccountSettings()
            return
        }

        // 切号跨过浮层生命周期。关掉再打开时，仍能显示同一目标的真实进度。
        switchingAccountID = account.id
        Task {
            await authSession.switchAccount(to: account.id)
            if authSession.state.user?.id == sourceID {
                accountSwitchError = authSession.lastError?.errorDescription
            }
            switchingAccountID = nil
        }
    }

    private func openAccountSettings() {
        accountPopoverUserID = nil
        AppDelegate.openSettingsWindow(target: "account")
    }

    // MARK: - 显示名 + login

    /// 显示用户身份信息：有 name 时显示 name，无 name 时显示 login
    /// 避免 name 与 login 相同时显示两个重复项
    @ViewBuilder
    private func identity(user: GitHubUserDTO) -> some View {
        VStack(spacing: 2) {
            if let name = user.name, !name.isEmpty {
                identityNameText(name)
            } else {
                identityNameText(user.login)
            }
        }
    }

    @ViewBuilder
    private func identityNameText(_ value: String) -> some View {
        let text = Text(value)
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)

        if appSettings.isProUser {
            // Pro 用户名渐变分主题：浅色走冷色可读谱，深色走暖色头像环谱。
            text.foregroundStyle(proIdentityNameGradient)
        } else {
            text
        }
    }

    /// 侧栏 Pro 用户名渐变（随 `colorScheme` 切换）。
    ///
    /// - **深色**：对齐 `UserAvatar.proAvatarRing` 暗色暖环（粉 → 橙 → 金），短 login 不去冷蓝起手。
    /// - **浅色**：对齐浅色头像环的冷色家族（紫 → 靛 → 蓝），但全部用更深一档的色值；
    ///   环上的 `#B8D7FF` / 暖金 `#FDE68A` 在浅底上对比度不够，不能直接当文字色。
    private var proIdentityNameGradient: LinearGradient {
        let stops: [Gradient.Stop] = if colorScheme == .dark {
            [
                .init(color: Color.fromHex6(0xE879F9), location: 0.0),
                .init(color: Color.fromHex6(0xF472B6), location: 0.38),
                .init(color: Color.fromHex6(0xFB923C), location: 0.70),
                .init(color: Color.fromHex6(0xFDE68A), location: 1.0),
            ]
        } else {
            [
                .init(color: Color.fromHex6(0x7C3AED), location: 0.0),  // deep violet
                .init(color: Color.fromHex6(0x6366F1), location: 0.40), // indigo
                .init(color: Color.fromHex6(0x2563EB), location: 0.72), // blue
                .init(color: Color.fromHex6(0x0284C7), location: 1.0),  // sky，仍深于浅底
            ]
        }

        return LinearGradient(
            stops: stops,
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    // MARK: - 三栏统计

    /// 三栏主数字独立居中；三个入口都由主窗口承载对应图谱。
    private func statsRow(user: GitHubUserDTO) -> some View {
        HStack(spacing: 0) {
            StatCell(
                value: viewModel.totalCount,
                label: "sidebar.stats.starred",
                helpText: String.l10n("starHistory.window.title"),
                action: onOpenStarHistory,
                todayCount: viewModel.todayStarCount
            )
            Divider().frame(height: 26)
            StatCell(
                value: user.followers ?? 0,
                label: "sidebar.stats.followers",
                helpText: String.l10n("sidebar.stats.openFollowGraph"),
                action: {
                    newFeatureBadgeStore.markVisited(.followersGraph)
                    onOpenFollowGraph(.followers)
                },
                showsNewFeatureBadge: newFeatureBadgeStore.shouldShowBadge(for: .followersGraph)
            )
            Divider().frame(height: 26)
            StatCell(
                value: user.following ?? 0,
                label: "sidebar.stats.following",
                helpText: String.l10n("sidebar.stats.openFollowGraph"),
                action: {
                    newFeatureBadgeStore.markVisited(.followingGraph)
                    onOpenFollowGraph(.following)
                },
                showsNewFeatureBadge: newFeatureBadgeStore.shouldShowBadge(for: .followingGraph)
            )
        }
        .padding(.top, 4)
        .task(id: StarCountsRefreshIdentity(
            userID: user.id,
            databaseRevision: dependencies.databaseScopeRevision,
            starredIDs: dependencies.starredRegistry.ids
        )) {
            // 所有 Star 入口均在持久化后更新 registry；观察集合而非只观察 count，
            // 也覆盖一次取消、一次新增被 SwiftUI 合批后总数刚好不变的情况。
            await refreshStarCounts()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
                .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange))
        ) { _ in
            // 自然日变化只重读本地计数；从休眠恢复时也不能沿用昨天的角标。
            Task { await refreshStarCounts() }
        }
    }

    /// 等数据库真正切到当前账号再查询，防止缓存登录信息先于用户库恢复。
    private func refreshStarCounts() async {
        guard let userID = authSession.state.user?.id,
              dependencies.database.currentUserId == userID else { return }
        await viewModel.refreshStarCounts()
    }

    private func openGitHubProfile(login: String) {
        NSWorkspace.shared.open(GitHubURLs.userProfile(login: login))
    }

    private func refreshGitHubStarLists(login: String) async {
        await dependencies.githubStarListSyncService.sync(login: login)
        await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
    }

    /// 仅展示相对时间；`.named` 让“1 天前”自然显示为“昨天”，并显式跟随 App 语言。
    private func lastRefreshedText(_ date: Date) -> String {
        let relativeTime = RelativeTimeText.pastEvent(
            date,
            relativeTo: max(date, accountMenuReferenceDate),
            locale: locale,
            dateTimeStyle: .named
        )
        return String(
            format: String.l10n("sidebar.account.refreshedRelativeFormat"),
            relativeTime
        )
    }
}

// MARK: - 子组件

/// 账号、数据库和 Star 集合共同标识一次统计任务，变化时由 SwiftUI 取消旧任务。
private struct StarCountsRefreshIdentity: Equatable {
    let userID: Int64
    let databaseRevision: UInt64
    let starredIDs: Set<Int64>
}

/// 单个统计列（数字 + 标签）。
///
/// - Parameters:
///   - value: 要显示的数字
///   - label: 统计标签（Starred / Followers / Following）
///   - url: 可选链接；没有原生 action 时打开对应 GitHub 页面
///   - action: 原生工作区入口，优先于 URL，保留现有统计字号和 hover
private struct StatCell: View {
    let value: Int
    let label: LocalizedStringKey
    let helpText: String
    let action: () -> Void
    var todayCount: Int = 0
    var showsNewFeatureBadge = false

    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    var body: some View {
        // 整列作为同一个入口，今日标记与标签都能点击。
        Button(action: action) {
            content
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .help(helpText)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityHint(Text(verbatim: helpText))
    }

    private var content: some View {
        // 2026-06-05 dong4j 反馈：数字与 label 字号差太小，视觉上几乎一样大。
        // 改为数字 19pt/.bold（约为 caption2 的 ~1.7x），形成明显的"主-辅"层级。
        // 间距 2 → 3：字号放大后保持 baseline 视觉呼吸。
        VStack(spacing: 3) {
            Text(value, format: .number.locale(locale))
                .font(.system(size: 19, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(Color.accentColor)
            HStack(spacing: 4) {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                todayBadge
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: todayCount)
                NewFeatureBadge(isVisible: showsNewFeatureBadge)
            }
            // 三列共用同样的标签行高度，今日标记出现或消失时主数字仍然对齐。
            .frame(height: 16)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    /// 今日新增只在 Starred 标签旁显示；关注相关两列保持纯文字入口。
    @ViewBuilder
    private var todayBadge: some View {
        if todayCount > 0 {
            Text(verbatim: "+" + todayCount.formatted(.number.locale(locale)))
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.green)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.green.opacity(0.14), in: Capsule())
                .fixedSize()
                // 与智能集合卡片一致；数值没变时不会重复播放，减少动态效果时静态更新。
                .contentTransition(reduceMotion ? .identity : .numericText())
                .transition(.opacity)
                .help(todayHelp)
                .accessibilityHidden(true)
        }
    }

    private var todayHelp: String {
        String(
            format: String.l10n("sidebar.stats.todayStarred.help"),
            locale: locale,
            todayCount.formatted(.number.locale(locale))
        )
    }

    private var accessibilityValue: String {
        let count = value.formatted(.number.locale(locale))
        return todayCount > 0 ? "\(count), \(todayHelp)" : count
    }
}
