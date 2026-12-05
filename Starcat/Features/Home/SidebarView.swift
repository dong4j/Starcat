//
//  SidebarView.swift
//  Starcat
//
//  左栏：侧边栏。
//
//  Week 3 三个分组：
//  - 主：All Stars / Untagged
//  - Languages：按语言聚合，每项带计数
//
//  设计约束：
//  - 不直接做查询，数据来自 HomeViewModel
//  - 用 NavigationSplitView 的 selection binding 与 ViewModel 联动
//  - Languages 行点击 → 设置 selection 为 .language(lang)
//

import AppKit
import SwiftUI

/// GitHub Stars List 编辑器 Sheet 载荷。
///
/// 使用 `sheet(item:)` 而不是 `sheet(isPresented:) + 另一个 @State list`：
/// SwiftUI 首次构建 sheet 内容时可能先看到 isPresented=true，但另一个 state 还没完成同帧更新，
/// 导致编辑分组第一次被当成新增分组初始化。把 list 放进 item 本身可消除这个首帧竞态。
private struct GitHubStarListEditorItem: Identifiable {
    let id = UUID()
    let list: GitHubStarList?
}

/// 探索页左侧列表的系统选中项。
///
/// 星标模块依赖 `List(selection:) + .tag(...)` 让 macOS 绘制原生 sidebar 选中条；
/// 探索页也复用同一机制，而不是在 row 内手写浅蓝背景。这个 enum 只描述“哪个探索行
/// 应被系统高亮”，真正的业务筛选状态仍保留在 `selectedExploreMode` /
/// `selectedDiscoveryTopic` / `selectedDiscoveryPlatform` / `selectedDiscoveryLanguage`
/// / `selectedWeeklyLanguage` 等现有 binding 中，避免把视觉选中态改成新的数据源。
private enum ExploreSidebarSelection: Hashable {
    case mode(ExploreMode)
    case recommendationDate(RecommendationHistoryDateScope)
    case topic(String?)
    case platform(String?)
    case language(String?)
    case trendingLanguage(TrendingLanguage)
    case weeklyLanguage(String?)
    case awesomeSource(String?)
    /// nil 表示全部关注账号，字符串是用户添加的 handle。
    case xProjectsAccount(String?)
    case linuxDo
    case linuxDoLanguage(String?)
    case dailyRadarCategory(String?)
    /// 文章工作区独立于仓库分类筛选，保留用户原仓库选择。
    case dailyRadarPreview
}

/// 子分类的展示身份包含独立来源；Linux.do 与普通发现虽然同属 discover，仍须分别过渡。
private enum ExploreSidebarContext: Equatable {
    case mode(ExploreMode)
    case linuxDo
    case dailyRadar
}

/// 探索侧栏图标色：未选中用语义色；选中蓝底时明暗主题都反成白色。
///
/// 实现已收口到共享 `SidebarSemanticIconStyle`（星标 / 活动等 SF Symbol 行共用）。
/// 语言 Devicon 不走反白，见 `LanguageIconView` 选中白底托盘。
typealias ExploreSidebarIconStyle = SidebarSemanticIconStyle

struct SidebarView: View {

    @Environment(AppSettings.self) private var settings
    @Environment(HomeViewModel.self) private var viewModel
    @Environment(AuthSession.self) private var authSession
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    /// 系统级"减少动效"开关。开启时把 spring 折叠动画退化为瞬切，避免给晕动症 / 偏好
    /// 静态界面的用户增加负担。与项目内 `ListRowRevealModifier` / `RepoLocalSections`
    /// / `BorderBeamSearchField` 等动画路径处理方式一致。
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.starcatContinuousAnimationsPaused) private var continuousAnimationsPaused
    @State private var isSidebarWindowVisible = false
    /// HOM-126：自动整理调度器。Sidebar 底部观察 `isAutoTidyRunning` 决定是否
    /// 显示「AI 自动整理中 N/M」轻量行；点击 / hover 可查看 popover 详情。
    @Environment(AutoTidyScheduler.self) private var autoTidyScheduler
    /// Activity 分类计数徽章数据源。
    /// Weekly 已迁移到 Explore,这里只读 ActivityViewModel 已发布的本地分类统计，
    /// 不在 sidebar 里主动触发任何加载。
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    /// 当前打开/收起 Languages 组的状态。
    @State private var languagesExpanded = true
    /// W4 A6：Tags 组展开/收起状态，由主窗口持有以支持跨窗口导航后展开。
    /// 默认 **折叠**（2026-06-11 dong4j 体验优化）：tag 数量多时全展开会挤掉
    /// Languages / Activity / Trending 等同级 section 的视觉权重，初始折叠让用户
    /// 一眼看到全局结构，需要时再展开。会话内不持久化，重启 App 后仍回到折叠默认值。
    @Binding var tagsExpanded: Bool
    /// GitHub Stars List（Repository groups）展开/收起状态。默认折叠，与 Tags 一致。
    @State private var githubStarListsExpanded = false
    /// Trending 语言列表展开/收起状态。和 Manage 的 Languages 分开，避免互相影响。
    @State private var trendingLanguagesExpanded = true
    /// Explore 发现模块主题分类展开/收起状态。
    @State private var exploreTopicsExpanded = true
    /// Explore 发现模块平台分类展开/收起状态。
    @State private var explorePlatformsExpanded = true
    /// 每日热点子分类展开/收起状态；「全部主题」行常驻，仅子分类折叠（2026-11-04 对齐其他分组）。
    @State private var dailyRadarCategoriesExpanded = true
    @State private var recommendationOlderDatesExpanded = false
    /// Activity 分类列表展开/收起状态。Activity 是独立 root，不能复用 Trending 的展开态。
    @State private var activityCategoriesExpanded = true
    @Binding var selectedPage: SidebarRootPage
    @Binding var selectedExploreMode: ExploreMode
    @Binding var selectedTrendingLanguage: TrendingLanguage
    @Binding var selectedDiscoveryLanguage: String?
    @Binding var selectedDiscoveryTopic: String?
    @Binding var selectedDiscoveryPlatform: String?
    @Binding var selectedWeeklyLanguage: String?
    @Binding var selectedActivityCategory: ActivityCategory
    /// 洞察中心二级主题。只负责左栏选择，不在 Sidebar 内持有统计数据。
    @Binding var selectedInsightsTopic: InsightsTopic
    @Binding var showTagManagement: Bool
    /// HOM-47：触发 Release 时间线 sheet。
    @Binding var showReleaseTimeline: Bool
    /// GitHub Lists AI 手动整理与审核 Sheet。真源在 HomeView，侧栏 popover「打开审核」与中栏横幅共用。
    @Binding var showGitHubStarListAIGroupingSheet: Bool
    /// Root page 切换允许 HomeView 在写入 `selectedPage` 前先准备跨页状态。
    ///
    /// 这里保持 Sidebar 只表达“用户想切到哪个 root page”，真正的 Manage /
    /// Trending 状态恢复仍由 HomeView 统一处理，避免 Sidebar 持有 saved selection。
    var onSelectRootPage: ((SidebarRootPage) -> Void)?
    /// HOM-126 follow-up：Sidebar 自动整理 popover 的「查看队列」入口。
    /// 由 HomeView 承载 sheet 状态，Sidebar 只发起动作，避免左栏持有批量整理面板。
    var onShowBatchAIPanel: (() -> Void)?
    /// 后台单仓摘要点击后，由 HomeView 负责切换到目标 repo 并展开摘要面板。
    var onOpenSummaryTask: ((Repo) -> Void)?

    /// 当前在 Trending 页面选中的 repo，仅用于透传给 `SidebarHeaderView` 让头像背景的
    /// 语言色在 Trending 页也能联动（2026-06-02 21:38 接入）。Manage 页面应为 nil。
    /// 真源在 `HomeView.@State selectedTrendingRepo`，通过普通参数（非 binding）透传。
    var currentTrendingRepo: TrendingRepo?
    /// 当前 Activity 选中卡片的强调色，透传给顶部头像卡背景。
    ///
    /// 只传最终颜色而不传 `ActivityItem`，避免 Sidebar 需要理解 Activity 的详情模型。
    var currentActivityTintColor: Color?
    /// 每日热点独立内容区的展示状态由主窗口持有。
    @Binding var dailyRadarPreviewPresentation: Bool

    /// 与右侧覆盖层共享的每日热点目录/分类状态；左栏不创建第二套请求。
    @Bindable var dailyRadarModel: DailyRadarWorkspaceViewModel
    var dailyRadarHistoryBounds: DailyRadarHistoryBounds?
    var starredHistoryWindow: ExploreHistoryWindow?
    var xProjectsHistoryWindow: ExploreHistoryWindow?
    var linuxDoHistoryWindow: ExploreHistoryWindow?
    let recommendationHistoryModel: RecommendationHistoryListModel

    private struct StarsHistoryCountRequest: Equatable {
        let window: ExploreHistoryWindow
        let database: UInt64
        let dataRevision: Int
    }
    @State private var starsHistoryPublished: StarsHistoryCountRequest?
    @State private var starsHistoryCount: Int?
    private var starsHistoryRequest: StarsHistoryCountRequest? {
        guard selectedPage == .manage, viewModel.activeUserID != nil, let window = starredHistoryWindow else { return nil }
        return StarsHistoryCountRequest(window: window, database: dependencies.databaseScopeRevision,
                                        dataRevision: viewModel.sidebarFacetDataRevision)
    }

    private struct LinuxDoHistorySummaryRequest: Equatable {
        let key: LinuxDoCatalogKey
        let window: ExploreHistoryWindow
    }
    private struct XHistoryRequest: Equatable {
        let key: XProjectsCatalogKey
        let window: ExploreHistoryWindow
    }
    @State private var xHistoryPublished: XHistoryRequest?
    @State private var xHistoryCounts: XProjectsHistoryCounts?
    private var xHistoryRequest: XHistoryRequest? {
        guard selectedPage == .trending, settings.exploreCatalogPreferences.isGroupEnabled("xProjects"),
              let window = xProjectsHistoryWindow, let key = dependencies.xProjectsStore.summary?.metadata.key else { return nil }
        return XHistoryRequest(key: key, window: window)
    }

    @State private var linuxDoHistorySummaryRequest: LinuxDoHistorySummaryRequest?
    @State private var linuxDoHistorySummary: LinuxDoCatalogSummary?

    private var linuxDoSummaryRequest: LinuxDoHistorySummaryRequest? {
        guard selectedPage == .trending, settings.exploreCatalogPreferences.isGroupEnabled("linuxDo"),
              let window = linuxDoHistoryWindow, let key = dependencies.linuxDoStore.catalogKey else { return nil }
        return LinuxDoHistorySummaryRequest(key: key, window: window)
    }

    private var linuxDoBrowseSummary: LinuxDoCatalogSummary? {
        guard linuxDoHistoryWindow != nil else { return dependencies.linuxDoStore.catalog }
        return linuxDoHistorySummaryRequest == linuxDoSummaryRequest ? linuxDoHistorySummary : nil
    }
    /// 本窗口的 X 项目列表。子分类直接改它的查询，不另建一套筛选状态。
    let xProjectsListModel: XProjectsListModel
    /// 新功能标识状态由主窗口持有；侧栏只读展示，并在系统 List 选中时写入首次点击记录。
    var newFeatureBadgeStore: NewFeatureBadgeStore
    var onOpenTagGraph: () -> Void = {}
    var onOpenFollowGraph: (FollowGraphRelation) -> Void = { _ in }
    var onOpenStarHistory: () -> Void = {}

    /// HOM-73：控制登录 sheet 的显示。
    @State private var showLoginSheet: Bool = false
    /// 底部状态条 popover：承载自动/手动整理详情，以及面板已关闭的单仓摘要任务列表。
    @State private var showBackgroundTaskPopover: Bool = false
    /// GitHub Stars List 创建 / 编辑 Sheet。
    @State private var gitHubStarListEditorItem: GitHubStarListEditorItem?
    /// 分组行右键删除的二次确认对象。「未分组」没有删除入口。
    @State private var gitHubStarListPendingDelete: GitHubStarList?
    /// “我的项目”独立授权和同步状态 Sheet。
    @State private var showProjectAccessSheet = false
    /// 探索页当前由系统 `List(selection:)` 高亮的行。
    ///
    /// 探索页可能同时保留“当前模式”和“当前筛选项”两类业务状态；系统 sidebar 选中条
    /// 应只有一条。因此这里记录用户最后点击的探索行，让视觉行为与星标模块一样走
    /// 系统 selection，同时不强行清空已有筛选状态。
    @State private var exploreListSelection: ExploreSidebarSelection?
    /// 顶部三入口点击反馈。用计数 token 驱动 symbolEffect，避免把动效状态混进业务 selection。
    @State private var rootNavigationBounceTokens: [SidebarRootPage: Int] = [:]

    /// row() / tagRow() 内 trailing 区域（sync icon + count）的**整体固定宽度**（pt）。
    ///
    /// 2026-06-06 抖动**三次**修复（这次彻底）：
    ///
    /// 演进史：
    /// - v1：count Text 没保护 → 数字溢出 sidebar 右沿
    /// - v2：count Text 加 `.fixedSize(horizontal: true)` + trailing HStack 整体 `.fixedSize`
    ///   → 修了溢出和同位数同步累加抖动，但**漏掉跨位数（9 → 10、999 → 1000）抖动**
    /// - v3：count Text 改 `.frame(minWidth: 40, alignment: .trailing)` 配合外层
    ///   `.fixedSize` → 跨位数不抖了，**但** List selection 切换时 SwiftUI 在
    ///   `fixedSize`+`minWidth` 的双约束下做 layout 重测，反复在 ideal 和 minimum
    ///   之间插值，引发"切到 Languages 后 All Stars 数字闪烁 / 切回 All Stars 后
    ///   数字从右往左反复移动"的新现象（dong4j 2026-06-06 21:09 反馈）
    /// - **v4（当前）**：放弃 `fixedSize` + `minWidth` 的组合，直接把 trailing 整体
    ///   用 `.frame(width:, alignment: .trailing)` 锁死。内部用 `Spacer` 把 sync icon
    ///   推到左、count 推到右；不管 count 几位、不管 sync icon 是否显示，trailing
    ///   容器对外宽度永远是这个常量值，外部 layout 完全感知不到内部变化 → 100% 不抖。
    ///
    /// 关键 lesson：`fixedSize` 在 List 内不可靠——List 会因 selection / inset / scroll
    /// 等多种原因在 row 上反复发起 layout 测量，`fixedSize` 子树的"ideal width"
    /// 每次测量都会被重新求值，如果该 ideal 不是真正常量（如依赖 Text 内容长度）
    /// 就会反复插值。**真正常量化的方式只有 `.frame(width:)` 锁死整个外层容器。**
    ///
    /// 数值 60 的取值依据：sync icon(18) + spacing(4) + count Text 预留宽度(38) ≈ 60pt。
    /// 38pt 在 `.caption` + `monospacedDigit` 下能容纳 "99,999" 等 6 字符（5 位数 + 千分位
    /// 逗号），对绝大多数 starred 数都够。超过时 Text 会被截到 60pt 容器内，但实际
    /// 用户超过 100,000 stars 概率极低，不需要为此牺牲稳定性。
    static let trailingFixedWidth: CGFloat = 60

    // MARK: - 折叠动画规格（2026-06-11 dong4j 体验优化：对齐 Xcode 文件树的丝滑感）

    /// Sidebar 折叠/展开统一动画曲线。
    ///
    /// 选用 `.spring(response: 0.28, dampingFraction: 0.86)` 的依据：
    /// - 与 `Starcat/Shared/Components/RepoLocalSections.swift` 三段
    ///   `.spring(response: 0.25, dampingFraction: 0.85)` 同族,保证全 App 的"展开/收起"
    ///   节奏一致(都是"短促 spring + 微回弹")。
    /// - response 比 RepoLocalSections 略放宽到 0.28s：sidebar 折叠的内容比详情页三段
    ///   更细粒度(单条行 ~28pt 高,每个 section 可能十几行),稍长一点能让 row 的
    ///   move transition 看得清,而不是"几乎瞬切"。
    /// - dampingFraction 0.86：相比纯 easeInOut 会有~3% 的回弹幅度,刚好让 chevron 旋转和
    ///   行滑出有一点物理感,但不会"晃动两下"。Xcode 文件树的折叠也是这种感觉。
    ///
    /// 历史：2026-06-11 之前用 `.easeInOut(duration: 0.2)`,体验偏"硬"且 chevron / 行
    /// 用同曲线但 List 内 row insertion 默认动画并未被替换 → 视觉上 chevron 转完了但行
    /// 还在缓慢淡入,节奏脱节。改 spring 后曲线统一,且与项目内其他展开/收起动画对齐。
    private static let disclosureSpring: Animation = .spring(response: 0.28, dampingFraction: 0.78)

    /// 被折叠的 row(languageRow / trendingLanguageRow / activityCategoryRow / TagWallView)
    /// 入场/出场 transition：从顶部滑入 + 淡入,出场反向。
    ///
    /// 与 `RepoLocalSections.swift` 三段的 transition 完全一致(`.move(edge: .top).combined(with: .opacity)`),
    /// 视觉语言统一。macOS 上 SwiftUI `List(.sidebar)` 对 row `.transition` 的支持自
    /// macOS 14 起趋于稳定,实测 macOS 15+ 上 row 滑入/滑出和 chevron 旋转能精准同步。
    ///
    /// 注：这个 transition 必须与 `withAnimation(disclosureSpring)` 配合才会用 spring
    /// 曲线播放;否则 SwiftUI 会用默认曲线,效果退化为单纯的 fade。
    private static let disclosureRowTransition: AnyTransition =
        .move(edge: .top).combined(with: .opacity)

    /// 根据 reduceMotion 返回应使用的动画(开启时返回 nil 让 SwiftUI 瞬切)。
    private var disclosureAnimation: Animation? {
        reduceMotion ? nil : Self.disclosureSpring
    }

    var body: some View {
        @Bindable var awesomeStore = dependencies.awesomeStore
        VStack(spacing: 0) {
            sidebarFixedHeader
            // 两个板块在同一时段交接，不先把导航淡到全透明；固定容器避免列表尺寸参与过渡。
            ZStack(alignment: .topLeading) {
                sidebarList(for: selectedPage)
                    .id(selectedPage)
                    .transition(reduceMotion ? .identity : .opacity)
                    .zIndex(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selectedPage)
            // 加载任务位于稳定容器，离场列表不会额外保留或重启同一份查询。
            .task(id: selectedPage == .manage ? viewModel.sidebarFacetQuery : nil) {
                guard selectedPage == .manage else { return }
                await viewModel.refreshSidebarFacetCounts()
            }
            .task(id: selectedPage == .trending ? dailyRadarScope + (dailyRadarHistoryBounds.map { "|\($0.from)|\($0.to)" } ?? "") : nil) {
                guard selectedPage == .trending, !Task.isCancelled else { return }
                await prepareDailyRadarSidebar()
            }
            // 后台任务区统一承载自动/手动整理与面板已关闭的单仓摘要。
            // 手动整理会抢占本轮自动整理，因此两者不会同时出现。
            backgroundTaskFooter
        }
        .background(.bar)
        .task {
            await dependencies.linuxDoStore.restoreCatalog()
        }
        .task {
            await dependencies.xProjectsStore.restore()
        }
        .task(id: "\(isShowingLinuxDoCatalog):\(dependencies.linuxDoStore.providerID)") {
            guard !isShowingLinuxDoCatalog else { return }
            // 跨分类来源标识需要低频校验。进入 Linux.do 时，中栏和侧栏只依赖目录。
            while !Task.isCancelled {
                await dependencies.linuxDoStore.refreshProvenance()
                do { try await Task.sleep(for: .seconds(30 * 60)) } catch { return }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !isShowingLinuxDoCatalog { Task { await dependencies.linuxDoStore.refreshProvenance() } }
        }
        .task(id: starsHistoryRequest) {
            guard let request = starsHistoryRequest, !Task.isCancelled else { return }
            var filters = RepoListFilters.empty
            filters.starredHistoryWindow = request.window
            let count = try? await dependencies.repoRepository.fetchListCount(scope: .allStars, filters: filters)
            guard !Task.isCancelled, request == starsHistoryRequest else { return }
            starsHistoryPublished = request
            starsHistoryCount = count
        }
        .task(id: xHistoryRequest) {
            guard let request = xHistoryRequest, !Task.isCancelled else { return }
            let counts = try? await dependencies.xProjectsStore.repository.historyCounts(key: request.key, window: request.window)
            guard !Task.isCancelled, request == xHistoryRequest else { return }
            xHistoryPublished = request
            xHistoryCounts = counts
        }
        .task(id: linuxDoSummaryRequest) {
            guard let request = linuxDoSummaryRequest, !Task.isCancelled else { return }
            let summary = await dependencies.linuxDoStore.historySummary(key: request.key, window: request.window)
            guard !Task.isCancelled, request == linuxDoSummaryRequest else { return }
            linuxDoHistorySummaryRequest = request
            linuxDoHistorySummary = summary
        }
        .task(id: weeklySidebarCacheIdentity) {
            guard let identity = weeklySidebarCacheIdentity, !Task.isCancelled else { return }
            let hidden = settings.exploreCatalogPreferences.hiddenWeeklySources
            let repository = dependencies.weeklyBulkRepository
            let total: Int?
            if let preference = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .weekly) {
                // 中栏未挂载时只读本机缓存，不触发远端补历史，也不发布不限范围的旧总数。
                let query = WeeklyBulkCacheQuery(sourceCodes: [], coverage: .all, hideArchived: false,
                                                hideForks: false, starsFilter: .all, pushedRecency: .all,
                                                language: "", searchQuery: "", sort: .defaultOrder,
                                                page: 1, pageSize: 1, now: Date(), hiddenSources: hidden,
                                                historyPreference: preference)
                total = await repository.cachedPage(query: query)?.catalogTotal
            } else {
                total = await repository.cachedTotal(excludingSources: hidden)
            }
            guard !Task.isCancelled, identity == weeklySidebarCacheIdentity else { return }
            dependencies.weeklySelectionService.applyTotal(total)
        }
        .sheet(isPresented: $showLoginSheet) {
            GithubAuthView()
                .appLocaleEnvironment()
        }
        .sheet(item: $gitHubStarListEditorItem) { item in
            GitHubStarListEditorSheet(
                list: item.list,
                service: dependencies.githubStarListSyncService,
                onSaved: {
                    await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
                }
            )
            .appLocaleEnvironment()
        }
        .onChange(of: showGitHubStarListAIGroupingSheet) { _, isPresented in
            if isPresented {
                presentGitHubStarListAIGroupingWindow()
            } else {
                GitHubStarListAIGroupingWindowController.dismissIfPresented()
                // 只释放未启动的人工会话；开始页数据仍由 HomeViewModel 的 Sidebar 内存快照持有。
                dependencies.githubStarListAIGroupingSession.releaseManualContextIfUnused()
            }
        }
        .sheet(isPresented: $showProjectAccessSheet) {
            ProjectAccessSheet {
                // 授权 / 同步后关系表可能新增 Private 仓库：先清快照，再按需重查中栏。
                viewModel.invalidateDatabaseSnapshotsForMyProjectsChange()
                await viewModel.refreshSidebar()
                if viewModel.selection == .myProjects {
                    await viewModel.reloadItems(forceRefresh: true, reason: .sync)
                }
            }
            .appLocaleEnvironment()
        }
        .onChange(of: awesomeStore.isSourceManagerPresented) { _, isPresented in
            if isPresented {
                AwesomeSourceManagerWindowController.present(dependencies: dependencies) {
                    awesomeStore.dismissSourceManager()
                }
            } else {
                AwesomeSourceManagerWindowController.dismissIfPresented()
            }
        }
        .onChange(of: hasAnyBackgroundTask) { _, hasTask in
            if !hasTask {
                showBackgroundTaskPopover = false
            }
        }
        .onAppear {
            // 后台自动分组不依赖审核 Sheet 是否打开；回调必须在 Sidebar 生命周期内常驻。
            dependencies.githubStarListAIGroupingSession.onMembershipsChanged = {
                Task { @MainActor in
                    await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
                }
            }
            dependencies.githubStarListAIGroupingSession.onAutoIgnoredReposChanged = {
                Task { @MainActor in
                    await viewModel.refreshGitHubStarListData(reloadCurrentList: false)
                }
            }
        }
        .alert(
            "githubStarLists.editor.delete.title",
            isPresented: Binding(
                get: { gitHubStarListPendingDelete != nil },
                set: { if !$0 { gitHubStarListPendingDelete = nil } }
            ),
            presenting: gitHubStarListPendingDelete
        ) { list in
            Button("action.delete", role: .destructive) {
                Task { await deleteGitHubStarListFromSidebar(list) }
            }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("githubStarLists.editor.delete.message")
        }
    }

    /// 使用固定尺寸的 AppKit sheet 承载审核工作区。
    ///
    /// SwiftUI `.sheet` 会在 AppKit 正式展示前反复询问整棵双栏视图的 fitting size；
    /// 这里先用 Sidebar 的内存快照一次性准备会话，再交给固定几何窗口，避免首帧布局参与尺寸猜测。
    private func presentGitHubStarListAIGroupingWindow() {
        let automaticallyIgnoredRepoIDs = viewModel.githubStarListAIAutoIgnoredRepoIDs.filter { repoID in
            viewModel.githubStarListIDsByRepo[repoID]?.isEmpty ?? true
        }
        GitHubStarListAIGroupingWindowController.present(
            dependencies: dependencies,
            preflightContext: GitHubStarListAIGroupingPreflightContext(
                repositoryCount: viewModel.totalCount,
                ungroupedRepositoryCount: viewModel.githubStarListUngroupedCount,
                analysisRepositoryCount: max(
                    0,
                    viewModel.githubStarListAccessibleUngroupedCount - automaticallyIgnoredRepoIDs.count
                ),
                automaticallyIgnoredRepoIDs: automaticallyIgnoredRepoIDs,
                availableLists: viewModel.githubStarLists,
                membershipCountByListID: viewModel.githubStarListCounts,
                rulesByListID: viewModel.githubStarListAIRulesByListID
            ),
            onDismiss: {
                showGitHubStarListAIGroupingSheet = false
            }
        )
    }

    // MARK: - 底部后台任务状态条

    /// 是否有需要在侧栏底栏展示的后台任务。
    ///
    /// 手动整理会抢占本轮自动整理，因此 `isManualBatchRunning` 与
    /// `isAutoTidyRunning` 不会同时为 true；摘要任务可与整理并存。
    private var isManualBatchRunning: Bool {
        let service = dependencies.batchAIQueueService
        return service.isRunning && !service.silent
    }

    private var isManualBatchReviewPending: Bool {
        let service = dependencies.batchAIQueueService
        return service.hasPendingTagReview && !service.silent
    }

    private var isManualBatchActive: Bool {
        isManualBatchRunning || isManualBatchReviewPending
    }

    private var summaryBackgroundTasks: [RepoAISummaryBackgroundTask] {
        dependencies.repoAIInsightSessionStore.backgroundTasks
    }

    private var isGitHubListGroupingActive: Bool {
        let session = dependencies.githubStarListAIGroupingSession
        return session.isRunning || session.isApplying
    }

    private var hasAnyBackgroundTask: Bool {
        isManualBatchActive
            || isGitHubListGroupingActive
            || autoTidyScheduler.isAutoTidyRunning
            || !summaryBackgroundTasks.isEmpty
    }

    /// 底栏只放一条紧凑状态行；详情（整理进度 / 摘要列表）一律进 popover。
    ///
    /// 对齐原「AI 自动整理中 N/M」：侧栏不膨胀成任务列表；
    /// **仅点击**状态行才展开详情（不做 hover 自动弹出），点击摘要行再跳回对应仓库。
    @ViewBuilder
    private var backgroundTaskFooter: some View {
        if hasAnyBackgroundTask {
            Button {
                showBackgroundTaskPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    if isManualBatchReviewPending, !isManualBatchRunning {
                        Image(systemName: "checklist")
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 12, height: 12)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 12, height: 12)
                    }
                    Text(backgroundTaskStatusText)
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    Image(systemName: "info.circle")
                        .font(interfaceScale.font(.captionSmall, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.06))
            .help(Text(backgroundTaskTooltipKey))
            .popover(isPresented: $showBackgroundTaskPopover, arrowEdge: .bottom) {
                backgroundTaskPopover
                    .appLocaleEnvironment()
            }
            .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: hasAnyBackgroundTask)
        }
    }

    private var backgroundTaskStatusText: String {
        let summaryCount = summaryBackgroundTasks.count
        if isGitHubListGroupingActive {
            let session = dependencies.githubStarListAIGroupingSession
            let grouping = String(
                format: String.l10n("sidebar.githubStarLists.aiGrouping.runningFormat"),
                session.analyzedCount,
                session.totalCount
            )
            if summaryCount > 0 {
                return String(
                    format: String.l10n("sidebar.background.combinedFormat"),
                    grouping,
                    summaryCount
                )
            }
            return grouping
        }
        if isManualBatchActive {
            let service = dependencies.batchAIQueueService
            let tidy = if isManualBatchReviewPending, !isManualBatchRunning {
                String(
                    format: String.l10n("sidebar.background.manual.pendingReviewFormat"),
                    service.pendingTagReviewCount
                )
            } else {
                String(
                    format: String.l10n("sidebar.background.manual.runningFormat"),
                    service.finishedCount,
                    service.totalCount
                )
            }
            if summaryCount > 0 {
                return String(
                    format: String.l10n("sidebar.background.combinedFormat"),
                    tidy,
                    summaryCount
                )
            }
            return tidy
        }
        if autoTidyScheduler.isAutoTidyRunning {
            let tidy = String(
                format: String.l10n("sidebar.autoTidy.runningFormat"),
                autoTidyScheduler.autoTidyProgressText
            )
            if summaryCount > 0 {
                return String(
                    format: String.l10n("sidebar.background.combinedFormat"),
                    tidy,
                    summaryCount
                )
            }
            return tidy
        }
        if summaryCount == 1, let only = summaryBackgroundTasks.first {
            return String(
                format: String.l10n("sidebar.background.summary.singleFormat"),
                only.repo.fullName
            )
        }
        return String(
            format: String.l10n("sidebar.background.summary.countFormat"),
            summaryCount
        )
    }

    private var backgroundTaskTooltipKey: LocalizedStringKey {
        if isGitHubListGroupingActive {
            return "sidebar.githubStarLists.aiGrouping.tooltip"
        }
        if isManualBatchActive {
            return "sidebar.background.manual.tooltip"
        }
        if autoTidyScheduler.isAutoTidyRunning {
            return "sidebar.autoTidy.tooltip"
        }
        return "sidebar.background.summary.tooltip"
    }

    private var backgroundTaskPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.purple)
                Text(backgroundTaskPopoverTitleKey)
                    .font(interfaceScale.font(.body))
                Spacer()
                Button {
                    showBackgroundTaskPopover = false
                } label: {
                    Image(systemName: "xmark")
                        .font(interfaceScale.font(.captionSmall, weight: .semibold))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            if isGitHubListGroupingActive {
                githubStarListGroupingPopoverSection
            } else if isManualBatchActive {
                manualBatchPopoverSection
            } else if autoTidyScheduler.isAutoTidyRunning {
                autoTidyPopoverSection
            }

            if !summaryBackgroundTasks.isEmpty {
                if isGitHubListGroupingActive || isManualBatchActive || autoTidyScheduler.isAutoTidyRunning {
                    Divider()
                }
                summaryTasksPopoverSection
            }
        }
        .padding(14)
        .frame(width: 290)
    }

    private var backgroundTaskPopoverTitleKey: LocalizedStringKey {
        if isGitHubListGroupingActive {
            "sidebar.githubStarLists.aiGrouping.popover.title"
        } else if isManualBatchActive {
            "sidebar.background.manual.popover.title"
        } else if autoTidyScheduler.isAutoTidyRunning {
            "sidebar.autoTidy.popover.title"
        } else {
            "sidebar.background.summary.popover.title"
        }
    }

    private var githubStarListGroupingPopoverSection: some View {
        let session = dependencies.githubStarListAIGroupingSession
        return VStack(alignment: .leading, spacing: 10) {
            ProgressView(
                value: Double(session.analyzedCount),
                total: Double(max(session.totalCount, 1))
            )
            Text(String(
                format: String.l10n("sidebar.autoTidy.popover.progressFormat"),
                session.analyzedCount,
                session.totalCount
            ))
            .font(interfaceScale.font(.captionSmall))
            .foregroundStyle(.secondary)
            .monospacedDigit()

            Button("sidebar.githubStarLists.aiGrouping.openReview") {
                showBackgroundTaskPopover = false
                PerformanceTracer.shared.mark(.gitHubStarListAIGroupingRequested)
                showGitHubStarListAIGroupingSheet = true
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var manualBatchPopoverSection: some View {
        let service = dependencies.batchAIQueueService
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(
                    value: Double(service.finishedCount),
                    total: Double(max(service.totalCount, 1))
                )
                Text(String(
                    format: String.l10n("sidebar.autoTidy.popover.progressFormat"),
                    service.finishedCount,
                    service.totalCount
                ))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }

            if service.pendingTagReviewCount > 0 {
                Label {
                    Text(String(
                        format: String.l10n("sidebar.background.manual.pendingReviewFormat"),
                        service.pendingTagReviewCount
                    ))
                    .monospacedDigit()
                } icon: {
                    Image(systemName: "checklist")
                }
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(Color.accentColor)
            }

            // 与自动整理同一套三卡片口径：已应用 / 已忽略 / 失败。
            HStack(spacing: 8) {
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.completed",
                    count: service.completedCount,
                    color: .green,
                    backgroundOpacity: 0.12
                )
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.ignored",
                    count: service.ignoredCount,
                    color: .secondary,
                    backgroundOpacity: 0.08
                )
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.failed",
                    count: service.failedCount,
                    color: .red,
                    backgroundOpacity: 0.12
                )
            }

            HStack(spacing: 8) {
                Button {
                    showBackgroundTaskPopover = false
                    onShowBatchAIPanel?()
                } label: {
                    Label("sidebar.autoTidy.popover.viewQueue", systemImage: "rectangle.stack")
                }

                Button {
                    showBackgroundTaskPopover = false
                    openAISettings()
                } label: {
                    Label("sidebar.autoTidy.popover.openAISettings.modelsSettings", systemImage: "gearshape")
                }
            }
            .controlSize(.small)
        }
    }

    private var autoTidyPopoverSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(
                    value: Double(autoTidyScheduler.autoTidyFinishedCount),
                    total: Double(max(autoTidyScheduler.autoTidyTotalCount, 1))
                )
                Text(String(
                    format: String.l10n("sidebar.autoTidy.popover.progressFormat"),
                    autoTidyScheduler.autoTidyFinishedCount,
                    autoTidyScheduler.autoTidyTotalCount
                ))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }

            HStack(spacing: 8) {
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.completed",
                    count: autoTidyScheduler.autoTidyCompletedCount,
                    color: .green,
                    backgroundOpacity: 0.12
                )
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.ignored",
                    count: autoTidyScheduler.autoTidyIgnoredCount,
                    color: .secondary,
                    backgroundOpacity: 0.08
                )
                autoTidyCounter(
                    title: "sidebar.autoTidy.popover.failed",
                    count: autoTidyScheduler.autoTidyFailedCount,
                    color: .red,
                    backgroundOpacity: 0.12
                )
            }

            HStack(spacing: 8) {
                Button {
                    showBackgroundTaskPopover = false
                    onShowBatchAIPanel?()
                } label: {
                    Label("sidebar.autoTidy.popover.viewQueue", systemImage: "rectangle.stack")
                }

                Button {
                    showBackgroundTaskPopover = false
                    openAISettings()
                } label: {
                    Label("sidebar.autoTidy.popover.openAISettings.modelsSettings", systemImage: "gearshape")
                }
            }
            .controlSize(.small)
        }
    }

    private var summaryTasksPopoverSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 与上方「AI 自动整理」标题行对齐：图标 + 文案，避免分组看起来像纯文字标签。
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.purple)
                Text("sidebar.background.summary.section")
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(summaryBackgroundTasks.enumerated()), id: \.element.id) { index, task in
                        summaryTaskRow(task, rowIndex: index)
                    }
                }
            }
            .frame(maxHeight: 160)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    /// 摘要任务行：斑马纹便于扫读多仓并发；hover 用 accent 浅底提示可点。
    private func summaryTaskRow(
        _ task: RepoAISummaryBackgroundTask,
        rowIndex: Int
    ) -> some View {
        LocalHoverSurface(
            normalBackground: rowIndex.isMultiple(of: 2) ? .clear : Color.primary.opacity(0.045),
            hoveredBackground: Color.accentColor.opacity(0.10),
            cornerRadius: 0
        ) {
            Button {
                showBackgroundTaskPopover = false
                onOpenSummaryTask?(task.repo)
            } label: {
                HStack(spacing: 8) {
                    summaryTaskIcon(task.state)
                        .frame(width: 14, height: 14)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: task.repo.fullName)
                            .font(interfaceScale.font(.captionSmall, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(summaryTaskStatusKey(task.state))
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(interfaceScale.font(.captionSmall, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .help(Text("sidebar.background.summary.tooltip"))
    }

    @ViewBuilder
    private func summaryTaskIcon(_ state: RepoAISummaryBackgroundTask.State) -> some View {
        switch state {
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
        }
    }

    private func summaryTaskStatusKey(
        _ state: RepoAISummaryBackgroundTask.State
    ) -> LocalizedStringKey {
        switch state {
        case .running:
            "sidebar.background.summary.running"
        case .completed:
            "sidebar.background.summary.completed"
        case .failed:
            "sidebar.background.summary.failed"
        }
    }

    private func autoTidyCounter(
        title: LocalizedStringKey,
        count: Int,
        color: Color,
        backgroundOpacity: Double
    ) -> some View {
        VStack(spacing: 2) {
            Text(verbatim: "\(count)")
                .font(interfaceScale.font(.body, weight: .semibold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(color.opacity(backgroundOpacity), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func openAISettings() {
        AppDelegate.openSettingsWindow(target: "ai")
    }

    /// Sidebar 固定顶部区：用户卡 + 贡献草坪 + 一级入口。
    ///
    /// 这里不再用 `safeAreaInset`，因为新增一级入口后列表滚动内容会进入 inset 区域下方，
    /// 视觉上和入口行重叠。固定 header 与下方 List 分开布局，可以让滚动边界由 SwiftUI
    /// 正常计算，同时统一背景材质，避免统计数据与入口行之间出现色差。
    ///
    /// HOM-PROFILE 2026-06-05：在 rootNavigationBar 上方插入贡献草坪。
    /// 仅当已登录时显示（未登录拿不到 user.login，也没必要展示）。
    private var sidebarFixedHeader: some View {
        VStack(spacing: 0) {
            SidebarHeaderView(
                onOpenFollowGraph: onOpenFollowGraph,
                onOpenStarHistory: onOpenStarHistory,
                newFeatureBadgeStore: newFeatureBadgeStore,
                trendingRepo: currentTrendingRepo,
                activityTintColor: currentActivityTintColor
            )
            // 语言提示向下浮出资料区，需要绘制在相邻贡献草坪上方。
            .zIndex(1)

            // 草坪与仓库选中态解耦。Sheet 展示时主窗仍可见，因此保留独立暂停条件。
            SidebarContributionGraphSection()
                .id("sidebar-contribution-graph")
                .environment(
                    \.starcatContinuousAnimationsPaused,
                    continuousAnimationsPaused || showGitHubStarListAIGroupingSheet || !isSidebarWindowVisible
                )
                .background {
                    SidebarWindowVisibilityProbe(isVisible: $isSidebarWindowVisible)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

            rootNavigationBar
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 8)
        }
        .background(.bar)
    }

    private var exploreSidebarSelectionBinding: Binding<ExploreSidebarSelection?> {
        Binding {
            if dailyRadarPreviewPresentation {
                return dailyRadarModel.category.map(ExploreSidebarSelection.dailyRadarCategory) ?? .dailyRadarPreview
            }
            if let exploreListSelection,
               isExploreSelectionCurrent(exploreListSelection) {
                return exploreListSelection
            }
            return defaultExploreSidebarSelection
        } set: { newSelection in
            guard let newSelection else { return }
            // 先提交来源 / 模式，再记录视觉 selection，避免 List 在同一事务中用旧业务状态
            // 判定新行“已失效”，从而把高亮回退到上一个 Explore 分类。
            applyExploreSelection(newSelection)
            exploreListSelection = newSelection
        }
    }

    private var defaultExploreSidebarSelection: ExploreSidebarSelection {
        switch selectedExploreMode {
        case .recommendations:
            return recommendationHistoryModel.dateScope == .all
                ? .mode(.recommendations) : .recommendationDate(recommendationHistoryModel.dateScope)
        case .discover:
            if dependencies.linuxDoStore.selectedSource == .linuxDo {
                if let language = dependencies.linuxDoStore.selectedLanguage { return .linuxDoLanguage(language) }
                return .linuxDo
            }
            if let selectedDiscoveryTopic {
                return .topic(selectedDiscoveryTopic)
            }
            if let selectedDiscoveryPlatform {
                return .platform(selectedDiscoveryPlatform)
            }
            return .mode(.discover)
        case .popular, .newReleases:
            if let selectedDiscoveryLanguage {
                return .language(selectedDiscoveryLanguage)
            }
            return .mode(selectedExploreMode)
        case .trending:
            return .trendingLanguage(selectedTrendingLanguage)
        case .xProjects:
            guard !dependencies.xProjectsStore.followingHandles.isEmpty else { return .mode(.xProjects) }
            switch xProjectsListModel.sidebarScope(
                accounts: dependencies.xProjectsStore.summary?.accounts ?? [],
                following: dependencies.xProjectsStore.followingHandles
            ) {
            case .all: return .xProjectsAccount(nil)
            case .handle(let handle): return .xProjectsAccount(handle)
            case .multiple: return .mode(.xProjects)
            }
        case .weekly:
            return .weeklyLanguage(selectedWeeklyLanguage)
        case .awesome:
            return .awesomeSource(dependencies.awesomeStore.selectedSourceID)
        }
    }

    private func isExploreSelectionCurrent(_ selection: ExploreSidebarSelection) -> Bool {
        switch selection {
        case .dailyRadarPreview:
            return dailyRadarPreviewPresentation
        case .dailyRadarCategory(let id):
            return dailyRadarPreviewPresentation && dailyRadarModel.category == id
        case .mode(let mode):
            return selectedExploreMode == mode
                && (mode != .recommendations || recommendationHistoryModel.dateScope == .all)
                && (mode != .discover || dependencies.linuxDoStore.selectedSource == .catalog)
        case .recommendationDate(let scope):
            return selectedExploreMode == .recommendations && recommendationHistoryModel.dateScope == scope
        case .topic(let code):
            return selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .catalog && selectedDiscoveryTopic == code
        case .platform(let code):
            return selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .catalog && selectedDiscoveryPlatform == code
        case .language(let key):
            return selectedExploreMode != .discover
                && selectedExploreMode != .trending
                && selectedExploreMode != .weekly
                && selectedDiscoveryLanguage == key
        case .trendingLanguage(let language):
            return selectedExploreMode == .trending && selectedTrendingLanguage == language
        case .weeklyLanguage(let key):
            return selectedExploreMode == .weekly && selectedWeeklyLanguage == key
        case .awesomeSource(let sourceID):
            return selectedExploreMode == .awesome
                && dependencies.awesomeStore.selectedSourceID == sourceID
        case .xProjectsAccount(let handle):
            guard selectedExploreMode == .xProjects else { return false }
            switch xProjectsListModel.sidebarScope(
                accounts: dependencies.xProjectsStore.summary?.accounts ?? [],
                following: dependencies.xProjectsStore.followingHandles
            ) {
            case .all: return handle == nil
            case .handle(let current): return handle?.caseInsensitiveCompare(current) == .orderedSame
            case .multiple: return false
            }
        case .linuxDo:
            return selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .linuxDo
        case .linuxDoLanguage(let key):
            return selectedExploreMode == .discover
                && dependencies.linuxDoStore.selectedSource == .linuxDo
                && dependencies.linuxDoStore.selectedLanguage == key
        }
    }

    private func applyExploreSelection(_ selection: ExploreSidebarSelection) {
        if selection == .dailyRadarPreview {
            newFeatureBadgeStore.markVisited(.dailyRadar)
            dailyRadarPreviewPresentation = true
            dailyRadarModel.selectCategory(nil)
            return
        }
        // 同一已选模式也要能离开预览；不依赖 selectedExploreMode 的 onChange。
        dailyRadarPreviewPresentation = false
        // 来源不是 topic；返回普通发现时恢复已有主题/平台筛选，不污染 Linux.do 目录。
        switch selection {
        case .linuxDo, .linuxDoLanguage(_):
            dependencies.linuxDoStore.selectedSource = .linuxDo
        default:
            dependencies.linuxDoStore.selectedSource = .catalog
        }
        switch selection {
        case .dailyRadarPreview:
            return
        case .dailyRadarCategory(let id):
            dailyRadarPreviewPresentation = true
            dailyRadarModel.selectCategory(id)
        case .mode(let mode):
            selectedExploreMode = mode
            if mode == .recommendations { recommendationHistoryModel.dateScope = .all }
            if mode == .awesome {
                guard authSession.state.isAuthenticated else {
                    showLoginSheet = true
                    return
                }
                Task { await dependencies.awesomeStore.enterAwesomeFromUserSelection() }
            }
            // 点「X 项目」本身回到全部账号。语言和搜索留在中栏筛选里。
            if mode == .xProjects {
                xProjectsListModel.selectSidebarAccount(nil, accounts: dependencies.xProjectsStore.summary?.accounts ?? [])
            }
        case .topic(let code):
            selectedExploreMode = .discover
            selectedDiscoveryTopic = code
        case .recommendationDate(let scope):
            recommendationHistoryModel.dateScope = scope
            selectedExploreMode = .recommendations
        case .platform(let code):
            selectedExploreMode = .discover
            selectedDiscoveryPlatform = code
        case .language(let key):
            selectedDiscoveryLanguage = key
        case .trendingLanguage(let language):
            selectedExploreMode = .trending
            selectedTrendingLanguage = language
        case .weeklyLanguage(let key):
            selectedExploreMode = .weekly
            selectedWeeklyLanguage = key
        case .awesomeSource(let sourceID):
            selectedExploreMode = .awesome
            dependencies.awesomeStore.selectSource(sourceID)
        case .xProjectsAccount(let handle):
            selectedExploreMode = .xProjects
            xProjectsListModel.selectSidebarAccount(handle, accounts: dependencies.xProjectsStore.summary?.accounts ?? [])
        case .linuxDo:
            newFeatureBadgeStore.markVisited(.linuxDo)
            // Linux.do 是 Discover 下的独立来源；先切来源再切模式，保证 Sidebar、
            // 中栏内容和标题在同一轮观察更新中都能识别为 Linux.do。
            dependencies.linuxDoStore.selectedSource = .linuxDo
            dependencies.linuxDoStore.selectedLanguage = nil
            selectedExploreMode = .discover
        case .linuxDoLanguage(let key):
            // 单选语言只改变 Linux.do 的本地投影，不回写普通发现或全局语言筛选。
            dependencies.linuxDoStore.selectedLanguage = key
            selectedExploreMode = .discover
        }
    }

    @ViewBuilder
    private func sidebarList(for page: SidebarRootPage) -> some View {
        sidebarListContent(for: page)
            .allowsHitTesting(page == selectedPage)
            .accessibilityHidden(page != selectedPage)
    }

    /// 每个板块保留原生 List 的选择语义；外层身份只用于板块之间的交叉淡化。
    @ViewBuilder
    private func sidebarListContent(for page: SidebarRootPage) -> some View {
        switch page {
        case .manage:
            List(selection: Binding(
                get: { viewModel.selection },
                set: { viewModel.selectSidebarFromUser($0) }
            )) {
                manageSidebarContent
            }
            .listStyle(.sidebar)
        case .trending:
            List(selection: exploreSidebarSelectionBinding) {
                exploreModeSidebarContent
                exploreSidebarContent
                    // 分类直接随选择更新，只有变化的内容在同一事务中过渡，避免整段淡空。
                    // 不重置 List 或分类身份，未变化的语言行与模式入口保持稳定。
                    .contentTransition(.opacity)
                    .transition(reduceMotion ? .identity : .opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: exploreSidebarContext)
            }
            .listStyle(.sidebar)
        case .activity:
            List(selection: $selectedActivityCategory) {
                activitySidebarContent
            }
            .listStyle(.sidebar)
            // 切入活动时读本地 Gist 成员数。缓存代次变化后重读，避免只在打开 Gist 页时才出现数字。
            .task(id: "\(dependencies.gistService.scopeRevision):\(dependencies.gistService.cacheRevision)") {
                await dependencies.activityCategoryCountService.refreshGistCount()
            }
        case .insights:
            List(selection: $selectedInsightsTopic) {
                insightsSidebarContent
            }
            .listStyle(.sidebar)
        }
    }

    private var exploreSidebarContext: ExploreSidebarContext {
        if dailyRadarPreviewPresentation { return .dailyRadar }
        if selectedExploreMode == .discover, dependencies.linuxDoStore.selectedSource == .linuxDo {
            return .linuxDo
        }
        return .mode(selectedExploreMode)
    }

    /// 语言段读取当前来源的模式，Linux.do 与每日热点仍沿用各自独立的数据源。
    private var exploreLanguageMode: ExploreMode {
        if case .mode(let mode) = exploreSidebarContext { return mode }
        return .discover
    }

    /// 与阅读工作区使用相同身份，预加载目录后打开文章不会再次清空计数或选中分类
    private var dailyRadarScope: String {
        "\(dependencies.databaseScopeRevision)|\(dependencies.dailyRadarConfigurationRevision)|\(locale.identifier)"
    }

    private func prepareDailyRadarSidebar() async {
        dailyRadarModel.configure(repository: dependencies.dailyRadarRepository, scope: dailyRadarScope, locale: locale,
                                  historyBounds: dailyRadarHistoryBounds)
        await dailyRadarModel.reloadSidebarCatalogs()
    }

    @ViewBuilder
    private var dailyRadarSidebarContent: some View {
        Section {
            dailyRadarCategoryRow(nil)
            if dailyRadarCategoriesExpanded {
                ForEach(visibleDailyRadarCategories) { category in
                    dailyRadarCategoryRow(category)
                        .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            dailyRadarCategorySectionHeader
        }
    }

    /// 与主题/平台/语言分组同一套折叠头：整行可点、右侧计数 + chevron（遵循折叠展开规范）。
    private var dailyRadarCategorySectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                dailyRadarCategoriesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("explore.sidebar.categories")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text(dailyRadarModel.availableCategories.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: dailyRadarCategoriesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: dailyRadarCategoriesExpanded))
    }

    /// 二级目录与设置页共用同一隐藏集合；后端新增分类默认进入列表。
    private var visibleDailyRadarCategories: [DailyRadarCatalog.Category] {
        settings.exploreCatalogPreferences.visibleDailyRadarCategories(dailyRadarModel.availableCategories)
    }

    private func dailyRadarCategoryRow(_ category: DailyRadarCatalog.Category?) -> some View {
        let id = category?.id
        // 「全部主题」与每日热点入口共用总数，避免侧栏两个入口的统计口径不一致。
        // catalog 未加载或旧后端无计数字段时为 nil，徽标自动隐藏。
        let count: Int?
        if let id {
            count = dailyRadarModel.categoryCount(id)
        } else {
            count = dailyRadarModel.totalCount
        }
        return exploreSelectableRow(selection: .dailyRadarCategory(id), count: count) {
            DailyRadarCategoryIcon(categoryID: id, size: 14, isSidebar: true)
                .font(interfaceScale.font(.iconSmall, weight: .semibold))
        } title: {
            if let category {
                Text(verbatim: category.localizedTitle)
                    .lineLimit(1)
            } else {
                Text("dailyRadar.allTopics")
                    .lineLimit(1)
            }
        }
    }

    /// 与其他侧栏菜单共用系统选中反馈和键盘导航。
    @ViewBuilder
    private var insightsSidebarContent: some View {
        Section("insights.sidebar.section") {
            ForEach(InsightsTopic.allCases) { topic in
                Label {
                    Text(topic.titleKey)
                        .lineLimit(1)
                } icon: {
                    // 与星标 / 探索 / 活动侧栏一致：未选中保留语义色，明亮选中反白。
                    BusinessIcon(
                        source: topic.iconSource,
                        pointSize: 16 * interfaceScale.multiplier,
                        weight: .semibold
                    )
                    .foregroundStyle(
                        SidebarSemanticIconStyle(semanticColor: topic.semanticIconColor)
                    )
                    .frame(width: 16, height: 16)
                }
                .tag(topic)
            }
        }
    }

    @ViewBuilder
    private var manageSidebarContent: some View {
        if authSession.state.isAuthenticated {
            Section("sidebar.mainNavigation") {
                myProjectsRow
                row(.allStars, count: starredHistoryWindow == nil ? viewModel.totalCount :
                    (starsHistoryPublished == starsHistoryRequest ? starsHistoryCount : nil))
                row(.untagged, count: viewModel.untaggedCount)
                row(.library, count: viewModel.libraryCount)
                row(.smartCollectionsHome, count: SmartCollectionKind.allCases.count + viewModel.userSmartCollections.count)
                // HOM-47：Release 时间线入口（独立 sheet 承载，避免与三栏导航 selection 冲突）
                releaseTimelineRow
            }

            Section {
                if githubStarListsExpanded {
                    githubStarListUngroupedRow
                        .transition(Self.disclosureRowTransition)
                    ForEach(viewModel.githubStarLists) { list in
                        githubStarListRow(list)
                            .transition(Self.disclosureRowTransition)
                    }
                }
            } header: {
                githubStarListSectionHeader
            }

            // W4 A6：Tags 段。
            // HOM-179：改为标签墙形式，横向排列自动换行；多选 OR 过滤。
            // HOM-43：折叠按钮始终可见，不依赖 hover；图标在右侧；点击整个区域可折叠
            // 2026-06-11：TagWallView 加 disclosureRowTransition,折叠时整块标签墙
            // 从顶部滑入 + 淡入,与 RepoLocalSections 三段的展开节奏对齐。
            Section {
                if tagsExpanded && !viewModel.tags.isEmpty {
                    TagWallView(
                        tags: viewModel.tags,
                        tagCounts: viewModel.sidebarTagCounts,
                        countUpperBounds: viewModel.sidebarTagCountUpperBounds,
                        selectedTagIds: viewModel.selectedTagIds,
                        onTagTap: { tagId in
                            viewModel.toggleSelectedTag(tagId)
                        }
                    )
                    .disabled(!viewModel.canFilterByTags)
                    .opacity(viewModel.canFilterByTags ? 1 : 0.5)
                    .contentTransition(.opacity)
                    .transition(Self.disclosureRowTransition)
                }
            } header: {
                tagSectionHeader
            }
            // 标签标题与列表保留身份，仅在基础分类切换时平滑交接局部内容。
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: viewModel.selection)

            if !viewModel.languageStats.isEmpty || viewModel.libraryCount > 0 || viewModel.myProjectsCount > 0 {
                // HOM-43：折叠按钮始终可见，不依赖 hover；图标在右侧；点击整个区域可折叠
                // 2026-06-11：每行加 disclosureRowTransition,展开时逐行从顶部滑入。
                // List 内 row .transition 在 macOS 14+ 趋于稳定,与 chevron 旋转 + spring
                // 节奏完全同步,接近 Xcode 文件树的体验。
                Section {
                    allLanguagesRow

                    if languagesExpanded {
                        ForEach(viewModel.sidebarLanguageRows) { row in
                            languageRow(row)
                                .transition(Self.disclosureRowTransition)
                        }
                    }
                } header: {
                    languageSectionHeader
                }
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: viewModel.selection)
            }
        } else {
            Section {
                Text("sidebar.loginPrompt")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    private var exploreModeSidebarContent: some View {
        Section("nav.trending") {
            exploreSelectableRow(selection: .mode(.recommendations), count: dependencies.dailyRecommendationStore.hasLoadedState ? exploreModeCount(.recommendations) : nil) {
                exploreSidebarBusinessIcon(.recommendations, color: .blue)
            } title: {
                Text("recommendations.daily.navigationTitle.short")
            }
            if settings.exploreCatalogPreferences.isGroupEnabled("dailyRadar") {
                exploreSelectableRow(selection: .dailyRadarPreview, count: dailyRadarModel.totalCount) {
                    // 每日热点与 Weekly 拆分图形：雷达 vs 报纸（2026-11-04 图标体系样板决议）。
                    exploreSidebarBusinessIcon(.dailyRadar, color: .indigo)
                } title: {
                    HStack(spacing: 4) {
                        Text("dailyRadar.title")
                        NewFeatureBadge(isVisible: newFeatureBadgeStore.shouldShowBadge(for: .dailyRadar))
                    }
                }
            }
            ForEach(settings.exploreCatalogPreferences.visibleGroupIDs, id: \.self) { id in
                if id == "linuxDo" {
                    exploreSelectableRow(
                        selection: .linuxDo,
                        count: linuxDoHistoryWindow == nil ? dependencies.linuxDoStore.total : linuxDoBrowseSummary?.total
                    ) {
                        // 官方圆形占画布的 5/6；17.6pt 画布使可见直径与相邻 16pt 业务图标一致。
                        // 外层仍用原来的 16pt 图标槽，品牌原色不参与选中态染色。
                        Image("LinuxDoOfficialLogo")
                            .resizable()
                            .renderingMode(.original)
                            .scaledToFit()
                            .frame(width: 17.6 * interfaceScale.multiplier, height: 17.6 * interfaceScale.multiplier)
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                    } title: {
                        HStack(spacing: 4) {
                            Text(verbatim: "Linux.do")
                            NewFeatureBadge(isVisible: newFeatureBadgeStore.shouldShowBadge(for: .linuxDo))
                        }
                    }
                } else if let mode = ExploreMode(rawValue: id) {
                    exploreModeRow(mode)
                }
            }
        }
    }

    private func exploreModeRow(_ mode: ExploreMode) -> some View {
        exploreSelectableRow(
            selection: .mode(mode),
            count: exploreModeCount(mode)
        ) {
            if mode == .xProjects {
                XProjectsMark(pointSize: 16 * interfaceScale.multiplier)
                    .foregroundStyle(.primary)
                    .frame(width: 16, height: 16)
            } else {
                exploreSidebarBusinessIcon(mode.businessIcon, color: mode.sidebarIconColor)
            }
        } title: {
            Text(mode.titleKey)
                .lineLimit(1)
        }
    }

    private var weeklySidebarCacheIdentity: String? {
        guard selectedPage != .trending || selectedExploreMode != .weekly else { return nil }
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .weekly)?.dateRange.rawValue
        return "\(dependencies.databaseScopeRevision)|\(range ?? "off")|\(settings.exploreCatalogPreferences.hiddenWeeklySources.sorted())"
    }

    private func exploreModeCount(_ mode: ExploreMode) -> Int? {
        switch mode {
        case .recommendations:
            return dependencies.dailyRecommendationStore.hasLoadedState ? recommendationHistoryModel.catalogCount : nil
        case .trending:
            return dependencies.trendingLanguageStore.sidebarTotalCount
        case .discover, .popular, .newReleases:
            return dependencies.exploreCatalogStore.total(for: mode)
        case .xProjects:
            return xProjectsAccountCount(nil, account: nil)
        case .weekly:
            return dependencies.weeklySelectionService.total
        case .awesome:
            return dependencies.awesomeStore.displayedRepositoryCount(for: nil)
        }
    }

    @ViewBuilder
    private var exploreSidebarContent: some View {
        switch exploreSidebarContext {
        case .dailyRadar:
            dailyRadarSidebarContent
        case .linuxDo:
            linuxDoLanguageSidebarContent
        case .mode(let mode):
            switch mode {
            case .recommendations:
                recommendationDateSidebarContent
            case .discover:
                exploreDiscoverySidebarContent
            case .popular, .newReleases:
                exploreLanguageSidebarContent
            case .trending:
                trendingSidebarContent
            case .xProjects:
                xProjectsAccountSidebarContent
            case .weekly:
                weeklyLanguageSidebarContent
            case .awesome:
                awesomeSourceSidebarContent
            }
        }
    }

    /// 最近五个自然日只占有数据的日期行，更早日期集中折叠；选择与中栏共用窗口模型。
    @ViewBuilder
    private var recommendationDateSidebarContent: some View {
        Section("recommendations.history.datesTitle") {
            recommendationDateRow(.all, count: recommendationHistoryModel.catalogCount)
            ForEach(recommendationHistoryModel.dates?.recent ?? []) { group in
                recommendationDateRow(.day(group.day), count: group.count)
            }
            if let dates = recommendationHistoryModel.dates, !dates.older.isEmpty {
                Button {
                    withAnimation(disclosureAnimation) { recommendationOlderDatesExpanded.toggle() }
                } label: {
                    HStack {
                        Text(LocalizedStringKey(recommendationOlderDatesExpanded
                            ? "recommendations.history.lessDates" : "recommendations.history.moreDates"))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(recommendationOlderDatesExpanded ? 90 : 0))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .foregroundStyle(.secondary)
                if recommendationOlderDatesExpanded {
                    ForEach(dates.older) { group in
                        recommendationDateRow(.day(group.day), count: group.count)
                    }
                }
            }
            if let unknown = recommendationHistoryModel.dates?.unknownCount, unknown > 0 {
                recommendationDateRow(.unknown, count: unknown)
            }
        }
    }

    private func recommendationDateRow(_ scope: RecommendationHistoryDateScope, count: Int?) -> some View {
        exploreSelectableRow(selection: .recommendationDate(scope), count: count) {
            exploreSidebarSystemIcon(scope == .all ? "clock" : "calendar", color: .blue)
        } title: {
            Text(verbatim: scope.title(locale: locale))
        }
    }

    /// 与 Awesome 来源相同：全部常驻，下面是用户自己添加的关注账号。没有添加时不占一段空分组。
    @ViewBuilder
    private var xProjectsAccountSidebarContent: some View {
        if !dependencies.xProjectsStore.followingHandles.isEmpty {
            Section("xProjects.following.title") {
                xProjectsAccountRow(nil)
                ForEach(dependencies.xProjectsStore.followingHandles, id: \.self) { handle in
                    xProjectsAccountRow(handle)
                }
            }
            .task(id: dependencies.xProjectsStore.followingHandles) {
                await dependencies.xProjectsStore.loadMissingProfileImages()
            }
        }
    }

    private func xProjectsAccountRow(_ handle: String?) -> some View {
        let store = dependencies.xProjectsStore
        let account = handle.flatMap { handle in
            store.summary?.accounts.first { $0.handle.caseInsensitiveCompare(handle) == .orderedSame }
        }
        return exploreSelectableRow(selection: .xProjectsAccount(handle), count: xProjectsAccountCount(handle, account: account)) {
            xProjectsAccountIcon(handle: handle, account: account)
        } title: {
            HStack(spacing: 5) {
                if let handle {
                    Text(verbatim: "@\(account?.handle ?? handle)")
                        .lineLimit(1)
                } else {
                    Text("general.all")
                        .lineLimit(1)
                }
                if let handle, store.followingFailures[handle] != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("xProjects.following.unavailable"))
                }
            }
        }
    }

    /// 「全部」与语言子分类同一 14pt 槽位。`person.2` 的字形比旁边的图标大一圈，所以改用分类自己的 X 标记。
    /// 头像可以来自还没有 GitHub 项目的资料查询，不要求目录里已经有这个账号。
    @ViewBuilder
    private func xProjectsAccountIcon(handle: String?, account: XProjectsAccount?) -> some View {
        let side: CGFloat = 14
        let imageURL = account?.profileImageURL ?? handle.flatMap { dependencies.xProjectsStore.profileImageURL(for: $0) }
        if handle == nil {
            XProjectsMark(pointSize: side)
                .foregroundStyle(ExploreSidebarIconStyle(semanticColor: .primary))
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        } else if imageURL != nil {
            RemoteAvatar(urlString: imageURL, size: side, fallbackSymbol: "person", showBorder: false)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "person")
                .resizable()
                .scaledToFit()
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ExploreSidebarIconStyle(semanticColor: .secondary))
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        }
    }

    /// 目录还没读到时不显示 0。读到之后，尚未收录的账号就是 0，全部用目录总数而不是各账号相加。
    private func xProjectsAccountCount(_ handle: String?, account: XProjectsAccount?) -> Int? {
        if xProjectsHistoryWindow != nil {
            guard xHistoryPublished == xHistoryRequest, let xHistoryCounts else { return nil }
            guard handle != nil else { return xHistoryCounts.total }
            return account.flatMap { xHistoryCounts.byAuthor[$0.id] } ?? 0
        }
        guard let summary = dependencies.xProjectsStore.summary else { return nil }
        guard handle != nil else { return summary.metadata.total }
        guard let account else { return 0 }
        return summary.repoCountByAuthorID[account.id] ?? 0
    }

    @ViewBuilder
    private var awesomeSourceSidebarContent: some View {
        Section("awesome.sidebar.sources") {
            awesomeSourceRow(nil)
            ForEach(dependencies.awesomeStore.enabledSources) { source in
                awesomeSourceRow(source)
            }
        }
    }

    private func awesomeSourceRow(_ source: AwesomeSource?) -> some View {
        exploreSelectableRow(
            selection: .awesomeSource(source?.id),
            count: dependencies.awesomeStore.displayedRepositoryCount(for: source)
        ) {
            if let source {
                AwesomeSourceLogo(source: source, size: 18)
                    .id(source.imageURL?.absoluteString ?? source.repoFullName)
            } else {
                exploreSidebarSystemIcon(
                    "sparkles.rectangle.stack",
                    color: ExploreMode.awesomeAllSourcesIconColor
                )
            }
        } title: {
            HStack(spacing: 5) {
                Text(source?.displayName ?? String.l10n("awesome.sidebar.all"))
                    .lineLimit(1)
                if source?.isAvailable == false || source.flatMap({ dependencies.awesomeStore.sourceRefreshErrors[$0.id] }) != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text(LocalizedStringKey(source?.isAvailable == false
                            ? "awesome.sources.unavailable"
                            : "awesome.sources.stale")))
                }
            }
        }
        .disabled(source?.isAvailable == false)
    }

    @ViewBuilder
    private var exploreDiscoverySidebarContent: some View {
        Section {
            exploreTopicRow(nil)

            if exploreTopicsExpanded {
                ForEach(dependencies.exploreCatalogStore.displayTopics.filter {
                    !settings.exploreCatalogPreferences.hiddenDiscoverTopics.contains($0.code)
                }) { topic in
                    exploreTopicRow(topic)
                        .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            exploreTopicSectionHeader
        }

        Section {
            explorePlatformRow(nil)

            if explorePlatformsExpanded {
                ForEach(dependencies.exploreCatalogStore.displayPlatforms.filter {
                    !settings.exploreCatalogPreferences.hiddenDiscoverPlatforms.contains($0.code)
                }) { platform in
                    explorePlatformRow(platform)
                        .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            explorePlatformSectionHeader
        }
    }

    /// 探索栏目语言分类的一行（不含「全部」）。后端语言聚合按「感兴趣语言」重分组后的结果。
    private enum ExploreLanguageRowItem: Identifiable, Equatable {
        case uncategorized(count: Int)
        case other(count: Int)
        case language(name: String, count: Int)

        var id: String { key }

        var count: Int {
            switch self {
            case .uncategorized(let c), .other(let c), .language(_, let c): return c
            }
        }

        /// Weekly / Discover 的选中 key。
        var key: String {
            switch self {
            case .uncategorized: return TrendingLanguage.uncategorizedKey
            case .other: return TrendingLanguage.otherRawValue
            case .language(let name, _): return name
            }
        }

        /// Trending 的选中值。
        var trendingLanguage: TrendingLanguage {
            switch self {
            case .uncategorized: return .uncategorized
            case .other: return .other
            case .language(let name, _): return TrendingLanguage(name)
            }
        }

        var label: String {
            switch self {
            case .uncategorized: return "Uncategorized"
            case .other: return String.l10n("sidebar.languages.other")
            case .language(let name, _): return name
            }
        }
    }

    /// 把后端语言聚合（key + count）按「感兴趣语言」重分组为：未分类 → 其他 → 感兴趣语言。
    /// count=0 的感兴趣语言也保留（与星标模块口径一致）。
    private func exploreLanguageRowItems(
        keysWithCounts: [(key: String, count: Int)],
        interestedLanguages: [String]
    ) -> [ExploreLanguageRowItem] {
        let interestedSet = Set(interestedLanguages.map { $0.lowercased() })
        var uncategorizedCount: Int?
        var otherCount = 0
        var interestedCountByLowercased: [String: Int] = [:]

        for item in keysWithCounts {
            let key = item.key
            if key == TrendingLanguage.uncategorizedKey {
                uncategorizedCount = item.count
            } else if interestedSet.contains(key.lowercased()) {
                interestedCountByLowercased[key.lowercased()] = item.count
            } else {
                otherCount += item.count
            }
        }

        var items: [ExploreLanguageRowItem] = []
        if let uncategorizedCount {
            items.append(.uncategorized(count: uncategorizedCount))
        }
        for language in interestedLanguages {
            let count = interestedCountByLowercased[language.lowercased()] ?? 0
            items.append(.language(name: language, count: count))
        }
        if otherCount > 0 {
            items.append(.other(count: otherCount))
        }
        return items
    }

    /// 本来源语言统计只读缓存；行样式、偏好分组与折叠行为复用普通探索语言区。
    private var linuxDoLanguageSidebarContent: some View {
        Section {
            exploreLanguageRow(nil, isLinuxDo: true)
            if trendingLanguagesExpanded {
                let items = exploreLanguageRowItems(
                    keysWithCounts: (linuxDoBrowseSummary?.languages ?? []).map { ($0.key, $0.count) },
                    interestedLanguages: viewModel.interestedLanguages
                )
                ForEach(items) { item in
                    exploreLanguageRow(
                        DiscoveryLanguageDTO(key: item.key, label: item.label, count: item.count),
                        isLinuxDo: true
                    )
                    .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            exploreLanguageSectionHeader
        }
    }

    @ViewBuilder
    private var exploreLanguageSidebarContent: some View {
        Section {
            exploreLanguageRow(nil)

            if trendingLanguagesExpanded {
                let items = exploreLanguageRowItems(
                    keysWithCounts: dependencies.exploreCatalogStore.displayLanguages(for: exploreLanguageMode).map { ($0.key, $0.count) },
                    interestedLanguages: viewModel.interestedLanguages
                )
                ForEach(items) { item in
                    exploreLanguageRow(
                        DiscoveryLanguageDTO(key: item.key, label: item.label, count: item.count)
                    )
                    .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            exploreLanguageSectionHeader
        }
    }

    @ViewBuilder
    private var trendingSidebarContent: some View {
        Section {
            trendingLanguageRow(.all, count: exploreModeCount(.trending))

            if trendingLanguagesExpanded {
                // 2026-09-03：语言列表按「感兴趣语言」重分组为 未分类 / 其他 / 感兴趣语言。
                let items = exploreLanguageRowItems(
                    keysWithCounts: dependencies.trendingLanguageStore.displayList.map { ($0.key, $0.count) },
                    interestedLanguages: viewModel.interestedLanguages
                )
                ForEach(items) { item in
                    trendingLanguageRow(item.trendingLanguage, count: item.count)
                        .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            trendingLanguageSectionHeader
        }
    }

    @ViewBuilder
    private var weeklyLanguageSidebarContent: some View {
        Section {
            weeklyLanguageRow(nil)

            if trendingLanguagesExpanded {
                let items = exploreLanguageRowItems(
                    keysWithCounts: dependencies.weeklyLanguageStore.displayList.map { ($0.key, $0.count) },
                    interestedLanguages: viewModel.interestedLanguages
                )
                ForEach(items) { item in
                    weeklyLanguageRow(
                        TrendingLanguageAggregateDTO(key: item.key, label: item.label, count: item.count)
                    )
                    .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            weeklyLanguageSectionHeader
        }
    }

    @ViewBuilder
    private var activitySidebarContent: some View {
        Section {
            activityCategoryRow(.notification)
            activityCategoryRow(.undoStar)
            activityCategoryRow(.gist)

            if activityCategoriesExpanded {
                ForEach(activityLeafCategories) { category in
                    activityCategoryRow(category)
                        .transition(Self.disclosureRowTransition)
                }
            }
        } header: {
            activityCategorySectionHeader
        }
    }

    private var activityCategorySectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                activityCategoriesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                // 不设显式 `.font`：继承 List `.sidebar` 的 section header 字体，
                // 与星标模块 `Section("sidebar.mainNavigation")` 的「主导航」文本一致。
                Text("activity.category.section")

                Spacer(minLength: 8)

                Text(activityLeafCategories.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: activityCategoriesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: activityCategoriesExpanded))
    }

    /// `.all` 只隐藏入口，不删除聚合逻辑；时间线作为 Activity 的默认常驻入口。
    private var activityLeafCategories: [ActivityCategory] {
        ActivityCategory.allCases.filter {
            $0 != .all && $0 != .notification && $0 != .undoStar && $0 != .gist
        }
    }

    @ViewBuilder
    private func activityCategoryRow(_ category: ActivityCategory) -> some View {
        Label {
            activityCategoryLabel(category)
        } icon: {
            // Activity 分类统一走 Lucide 业务资产，不复用 LanguageIconView，避免渲染出语言 logo。
            // 选中蓝底反白：明暗主题都走 SidebarSemanticIconStyle，和探索分类同一套。
            BusinessIcon(
                source: category.iconSource,
                pointSize: 16 * interfaceScale.multiplier,
                weight: .semibold
            )
            .foregroundStyle(SidebarSemanticIconStyle(semanticColor: category.iconColor))
            .frame(width: 16, height: 16)
        }
        .tag(category)
    }

    @ViewBuilder
    private func activityCategoryLabel(_ category: ActivityCategory) -> some View {
        if let count = activityCategoryCount(for: category) {
            HStack {
                Text(category.titleKey)
                    .lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Text(count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .frame(width: Self.trailingFixedWidth, alignment: .trailing)
            }
        } else {
            Text(category.titleKey)
                .lineLimit(1)
        }
    }

    /// Activity 行右侧数量。nil 表示对应数据源尚未加载，sidebar 保持空白。
    /// Gist 没有授权、库里没有成员或还没读到缓存时显示 0；已有数据则用账号库里的数量。
    private func activityCategoryCount(for category: ActivityCategory) -> Int? {
        if category == .gist {
            return dependencies.activityCategoryCountService.count(for: .gist) ?? 0
        }
        return dependencies.activityCategoryCountService.count(for: category)
    }

    /// 头像 / 统计数据下方的三入口切换。
    ///
    /// 使用独立按钮而不是 `Picker`，是为了匹配参考图里"图标在上、文字在下"的入口形态。
    private var rootNavigationBar: some View {
        HStack(spacing: 0) {
            ForEach(SidebarRootPage.allCases) { page in
                rootNavigationButton(page)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func rootNavigationButton(_ page: SidebarRootPage) -> some View {
        let isSelected = selectedPage == page
        // HOM-73 / HOM-163：Manage、Activity 与 Insights 都读取用户本地数据，需要登录；
        // Trending 有公开/本地空态，始终可打开。
        let needsLogin = !authSession.state.isAuthenticated
            && (page == .manage || page == .activity || page == .insights)

        return Button {
            rootNavigationBounceTokens[page, default: 0] += 1
            if needsLogin {
                showLoginSheet = true
            } else {
                selectRootPage(page)
            }
        } label: {
            VStack(spacing: 6) {
                // 根入口换 Lucide 资产后不再有 symbolEffect 弹跳反馈；如需保留可改用
                // scaleEffect 动画补齐（样板阶段先移除，验收时一并定夺）。
                BusinessIcon(source: page.iconSource, pointSize: 30 * interfaceScale.multiplier, weight: .medium)
                    .frame(height: 30)
                Text(page.titleKey)
                    // 四入口文案比 body 小一号：图标仍占主视觉，标签只做识别不抢权重。
                    .font(interfaceScale.font(.captionStrong))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? Color.accentColor : (needsLogin ? Color.primary.opacity(0.3) : Color.primary.opacity(0.75)))
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        // 2026-06-02 dong4j 要求统一 hover 反馈：sidebar 三入口（Manage / Trending / Search）
        // 加 `.pressableHover()`，与详情页 / sidebar 头像 / Stats 保持同款交互反馈。
        // 关键约束：scale 1.06 + opacity 0.7 是临时反馈，鼠标移开恢复，不影响 isSelected
        // 的 accent color 视觉表达；needsLogin 的灰态按钮（点击会触发登录 sheet）也加 hover，
        // 因为它仍然是可点击元素。
        .pressableHover()
    }

    private func selectRootPage(_ page: SidebarRootPage) {
        dailyRadarPreviewPresentation = false
        guard selectedPage != page else { return }
        if let onSelectRootPage {
            onSelectRootPage(page)
        } else {
            selectedPage = page
        }
    }

    /// HOM-43：Tags header 需要同时有折叠入口和独立的标签管理按钮。
    /// 避免把 `Button` 嵌在另一个 `Button` 里，否则 SwiftUI 事件命中会不稳定。
    ///
    /// 整行可点（对齐 `docs/5-规范/UI-折叠展开-规范.md`）：标题与「空白 + 计数 + chevron」
    /// 各用独立 expand Button 覆盖命中区；`+` / 清除保留各自点击区，不误触发展开。
    private var tagSectionHeader: some View {
        HStack(spacing: 6) {
            Button {
                toggleTags()
            } label: {
                Text("sidebar.tags")
                    .font(interfaceScale.font(.body))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(disclosureHelp(isExpanded: tagsExpanded))

            Button {
                showTagManagement = true
            } label: {
                // 2026-06-06 dong4j 反馈：原来的细线 `plus`(.small) 在 sidebar headline
                // 字号下视觉过弱，与右侧 chevron 几乎齐平，看不出是个可点击按钮。
                // 换成 `plus.circle.fill` + hierarchical + .secondary，14pt medium。
                // 与 SidebarHeaderView 的 ellipsis.circle.fill / square.and.arrow.up
                // 保持同款"填充圆形 hierarchical"语言，加强 affordance 同时不喧宾夺主。
                Image(systemName: "plus.circle.fill")
                    .font(interfaceScale.font(.iconMedium, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(Text("sidebar.tagManagement"))

            Button(action: onOpenTagGraph) {
                ZStack {
                    // 外圈与加号用同一字号，单独缩小更宽的连线符号。
                    Image(systemName: "circle.fill")
                        .font(interfaceScale.font(.iconMedium, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.2))
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(interfaceScale.font(.iconSmall, weight: .medium))
                        .scaleEffect(0.68)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("tagGraph.window.title"))
            .help(Text("tagGraph.window.title"))

            // HOM-179：仅当有 tag 被选中时显示"清除"按钮，避免空状态下噪声。
            // 与 `+` / chevron 同款 14pt hierarchical 语言，hover 反馈复用 pressableHover。
            if !viewModel.selectedTagIds.isEmpty {
                Button {
                    viewModel.clearSelectedTags()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(interfaceScale.font(.iconMedium, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(Text("sidebar.clearSelectedTags"))
            }

            // 右侧剩余行宽（空白 / 计数 / chevron）整块可点，避免只点得到小 chevron。
            Button {
                toggleTags()
            } label: {
                HStack(spacing: 6) {
                    Spacer(minLength: 8)

                    Text(viewModel.tags.count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 18, alignment: .trailing)

                    disclosureChevron(isExpanded: tagsExpanded)
                        .frame(width: 20, height: 20)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(disclosureHelp(isExpanded: tagsExpanded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 6)
    }

    /// GitHub Stars List 分组 header：折叠入口 + 独立新增 / 刷新按钮。
    /// 整行可点策略与 `tagSectionHeader` 一致：标题与右侧剩余行宽各自 expand，操作按钮独立命中。
    private var githubStarListSectionHeader: some View {
        HStack(spacing: 6) {
            Button {
                toggleGitHubStarLists()
            } label: {
                Text("sidebar.githubStarLists")
                    .font(interfaceScale.font(.body))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(disclosureHelp(isExpanded: githubStarListsExpanded))

            Button {
                gitHubStarListEditorItem = GitHubStarListEditorItem(list: nil)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(interfaceScale.font(.iconMedium, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(Text("sidebar.githubStarLists.add"))

            SyncIconButton(
                isRefreshing: dependencies.githubStarListSyncService.isSyncing,
                disabled: dependencies.githubStarListSyncService.isSyncing || authSession.state.user == nil,
                tooltip: String.l10n("sidebar.githubStarLists.refresh"),
                action: { refreshGitHubStarLists() }
            )

            // 右侧剩余行宽（空白 / 计数 / chevron）整块可点，与 Tags / Languages 手感对齐。
            Button {
                toggleGitHubStarLists()
            } label: {
                HStack(spacing: 6) {
                    Spacer(minLength: 8)

                    // 仓库分组数量包含固定的"未分组"入口，保证 header 数字与展开后的分组行一致。
                    Text((viewModel.githubStarLists.count + 1).formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(minWidth: 18, alignment: .trailing)

                    disclosureChevron(isExpanded: githubStarListsExpanded)
                        .frame(width: 20, height: 20)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(disclosureHelp(isExpanded: githubStarListsExpanded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 6)
    }

    /// HOM-43：Languages 数字是"语言类别数量"，放在右侧 accessory 区域，
    /// 与 Tags header 的 `+` 按钮占位一致，而不是紧跟标题。
    private var languageSectionHeader: some View {
        Button {
            toggleLanguages()
        } label: {
            HStack(spacing: 6) {
                Text("sidebar.languages")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text(viewModel.sidebarLanguageRows.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 18, alignment: .trailing)

                disclosureChevron(isExpanded: languagesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: languagesExpanded))
    }

    private var exploreTopicSectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                exploreTopicsExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("explore.sidebar.categories")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text(dependencies.exploreCatalogStore.displayTopics.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: exploreTopicsExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: exploreTopicsExpanded))
    }

    private var explorePlatformSectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                explorePlatformsExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("explore.sidebar.platforms")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text(dependencies.exploreCatalogStore.displayPlatforms.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: explorePlatformsExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: explorePlatformsExpanded))
    }

    private var exploreLanguageSectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                trendingLanguagesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("sidebar.languages")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text((exploreSidebarContext == .linuxDo
                    ? dependencies.linuxDoStore.languages.count
                    : dependencies.exploreCatalogStore.displayLanguages(for: exploreLanguageMode).count).formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: trendingLanguagesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: trendingLanguagesExpanded))
    }

    private var trendingLanguageSectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                trendingLanguagesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("sidebar.languages")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                // 显示「当前展示的语言条数」=（后端真实聚合时）trendingLanguageStore.aggregates.count，
                // 兜底状态下用 displayList.count（fallbackList 元素数）。两条路径都用 displayList，
                // 与下方 ForEach 渲染数完全一致，避免 header 计数与列表行数对不上的撕裂感。
                Text(dependencies.trendingLanguageStore.displayList.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: trendingLanguagesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: trendingLanguagesExpanded))
    }

    private var weeklyLanguageSectionHeader: some View {
        Button {
            withAnimation(disclosureAnimation) {
                trendingLanguagesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("sidebar.languages")
                    .font(interfaceScale.font(.body))

                Spacer(minLength: 8)

                Text(dependencies.weeklyLanguageStore.displayList.count.formatted())
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                disclosureChevron(isExpanded: trendingLanguagesExpanded)
                    .frame(width: 20, height: 20)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(disclosureHelp(isExpanded: trendingLanguagesExpanded))
    }

    private func disclosureHelp(isExpanded: Bool) -> Text {
        isExpanded ? Text("sidebar.collapse") : Text("sidebar.expand")
    }

    private func disclosureChevron(isExpanded: Bool) -> some View {
        Image(systemName: "chevron.right")
            .font(interfaceScale.font(.captionSmall))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            // 2026-06-11：chevron 旋转与行展开/收起共用 disclosureSpring,保证转动节奏
            // 与行的 move+opacity transition 完全同步。详情见 disclosureSpring 注释。
            .animation(disclosureAnimation, value: isExpanded)
    }

    private func toggleTags() {
        withAnimation(disclosureAnimation) {
            tagsExpanded.toggle()
        }
    }

    private func toggleGitHubStarLists() {
        withAnimation(disclosureAnimation) {
            githubStarListsExpanded.toggle()
        }
    }

    private func refreshGitHubStarLists() {
        guard let login = authSession.state.user?.login else { return }
        Task {
            await dependencies.githubStarListSyncService.sync(login: login)
            await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
        }
    }

    private func toggleLanguages() {
        withAnimation(disclosureAnimation) {
            languagesExpanded.toggle()
        }
    }

    // 2026-06-11 改造：`trendingLanguages` 计算属性已删除——
    // 历史实现从 `viewModel.languageStats`（用户本地 stars 聚合）取语言，但与 trending 后端
    // 实际是否有该语言的 repo 完全脱钩（Swift 开发者本周可能 0 个 Swift trending repo，
    // 列表展示 Swift 但点进去 0 条）。新实现走 `dependencies.trendingLanguageStore.displayList`，
    // 直接消费后端 `/api/v1/languages` 聚合接口的结果（含 `__uncategorized__` 项）。
    // 历史代码可在 git blame / commit `trending sidebar 切换到后端聚合接口` 之前的版本里找回。

    private func exploreTopicRow(_ topic: DiscoveryTopicDTO?) -> some View {
        let code = topic?.code
        return exploreSelectableRow(
            selection: .topic(code),
            count: dependencies.exploreCatalogStore.topicCount(for: code)
        ) {
            exploreDiscoverySidebarIcon(
                exploreTopicSystemImage(for: code),
                color: exploreTopicIconColor(for: code)
            )
        } title: {
            if let topic {
                exploreTopicTitle(topic)
            } else {
                Text("explore.allCategories")
            }
        }
    }

    @ViewBuilder
    private func exploreTopicTitle(_ topic: DiscoveryTopicDTO) -> some View {
        // Discovery topic code 是后端筛选契约；固定内置分类用本地化 key，
        // 未知动态分类继续显示后端 label，避免把服务端数据误当成 String Catalog key。
        if let key = exploreTopicLocalizationKey(topic.code) {
            Text(key)
        } else {
            Text(verbatim: topic.label)
        }
    }

    private func exploreTopicLocalizationKey(_ code: String) -> LocalizedStringKey? {
        switch code {
        case "ai": return "explore.topic.ai"
        case "privacy": return "explore.topic.privacy"
        case "networking": return "explore.topic.networking"
        case "media": return "explore.topic.media"
        case "social": return "explore.topic.social"
        case "reading": return "explore.topic.reading"
        case "tools": return "explore.topic.tools"
        default: return nil
        }
    }

    private func exploreTopicSystemImage(for code: String?) -> String {
        switch code {
        case nil: return "square.grid.2x2"
        case "ai": return "sparkles"
        case "privacy": return "lock.shield"
        case "networking": return "network"
        case "media": return "play.rectangle"
        case "social": return "person.2"
        case "reading": return "book"
        case "tools": return "wrench.and.screwdriver"
        default:
            // 后端 topic 可动态增加；未知分类保留通用圆点，避免空图标破坏侧栏行对齐。
            return "circle.fill"
        }
    }

    private func exploreTopicIconColor(for code: String?) -> Color {
        // 与活动分类、日报分类同一套系统调色板语义色（2026-11-04 决议：
        // 发现子分类此前全灰，与其他带色子分组不一致）；未知动态分类继续用蓝点提示后端扩展。
        switch code {
        case nil: return .secondary
        case "ai": return .purple
        case "privacy": return .blue
        case "networking": return .cyan
        case "media": return .pink
        case "social": return .orange
        case "reading": return .brown
        case "tools": return .teal
        default: return .accentColor.opacity(0.7)
        }
    }

    /// 平台来自后端、数量可增长，没有固定语义可逐个指定；
    /// 按 code 稳定取色板颜色，保证同一平台跨重启颜色不变、不同平台多数可区分。
    private func explorePlatformIconColor(for code: String?) -> Color {
        guard let code else { return .secondary }
        let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .brown, .cyan, .green]
        var hash = 5381
        for scalar in code.unicodeScalars {
            hash = (hash << 5) &+ hash &+ Int(scalar.value)   // djb2：简单稳定，无需加密
        }
        return palette[abs(hash) % palette.count]
    }

    private func explorePlatformRow(_ platform: DiscoveryPlatformDTO?) -> some View {
        let code = platform?.code
        return exploreSelectableRow(
            selection: .platform(code),
            count: dependencies.exploreCatalogStore.platformCount(for: code)
        ) {
            exploreDiscoverySidebarIcon(
                platform?.systemName ?? "square.stack.3d.up",
                color: explorePlatformIconColor(for: code)
            )
        } title: {
            if let platform {
                Text(verbatim: platform.label)
                    .lineLimit(1)
            } else {
                Text("explore.allPlatforms")
                    .lineLimit(1)
            }
        }
    }

    private var isShowingLinuxDoCatalog: Bool {
        selectedPage == .trending && selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .linuxDo
    }

    private func exploreLanguageRow(_ language: DiscoveryLanguageDTO?, isLinuxDo: Bool = false) -> some View {
        let key = language?.key
        // 「其他」/感兴趣语言由客户端聚合而来，count 优先用 DTO 自带值；
        // 「全部」回退到 catalog total。
        let count: Int? = language?.count ?? (isLinuxDo
            ? (linuxDoHistoryWindow == nil ? dependencies.linuxDoStore.total : linuxDoBrowseSummary?.total)
            : dependencies.exploreCatalogStore.total(for: exploreLanguageMode))
        // 语言 logo 不是 SF Symbol，不能塞进 systemImage 字符串；仍走 Label icon 槽，
        // 与趋势/周刊语言行、星标主导航同一套 sidebar 图标列对齐。
        return exploreSelectableRow(
            selection: isLinuxDo ? .linuxDoLanguage(key) : .language(key),
            count: count
        ) {
            if let language {
                exploreLanguageIcon(language)
            } else {
                AllLanguagesIcon(size: 14)
            }
        } title: {
            if let language {
                Text(verbatim: exploreLanguageTitle(language))
                    .lineLimit(1)
            } else {
                Text("explore.allLanguages")
                    .lineLimit(1)
            }
        }
    }

    /// 资产按 16pt 画布、系统图标按既有 13pt 字号绘制，共用原图标列与选中态。
    private func exploreSidebarBusinessIcon(_ symbol: BusinessIcon.Symbol, color: Color) -> some View {
        BusinessIcon(
            symbol,
            pointSize: (symbol.isAsset ? 16 : 13) * interfaceScale.multiplier,
            weight: .semibold
        )
        .foregroundStyle(ExploreSidebarIconStyle(semanticColor: color))
        .frame(width: 16, height: 16)
    }

    /// 发现的分类、平台图标与每日热点共用 14pt 尺寸；等比缩放避免侧栏字号把符号撑出画布。
    private func exploreDiscoverySidebarIcon(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .resizable()
            .scaledToFit()
            .font(interfaceScale.font(.iconSmall, weight: .semibold))
            .foregroundStyle(ExploreSidebarIconStyle(semanticColor: color))
            .frame(width: 14, height: 14)
    }

    /// 探索侧栏 SF Symbol：语义色 + 选中蓝底反白（见 `ExploreSidebarIconStyle`）。
    @ViewBuilder
    private func exploreSidebarSystemIcon(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(interfaceScale.font(.iconSmall, weight: .semibold))
            // 必须走 ShapeStyle.resolve(backgroundProminence)，不能手写 binding == selection：
            // macOS List 蓝底高亮与 selection binding 不同步（按下即高亮、抬起才写 binding；
            // 切换 mode 时下方 section 重建还会让旧行卡在「选中白」直到数据加载触发重绘）。
            .foregroundStyle(ExploreSidebarIconStyle(semanticColor: color))
            .frame(width: 16, height: 16)
    }

    /// 与星标 / 活动侧栏一致：用 `Label` 走系统 sidebar 图标列，避免手写 HStack 把整行顶到更靠左。
    private func exploreSelectableRow<Title: View, Icon: View>(
        selection: ExploreSidebarSelection,
        count: Int?,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder title: () -> Title
    ) -> some View {
        Label {
            HStack(spacing: 4) {
                title()
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let count {
                    Text(count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        } icon: {
            icon()
        }
        .tag(selection)
    }

    @ViewBuilder
    private func exploreLanguageIcon(_ language: DiscoveryLanguageDTO) -> some View {
        if language.key == TrendingLanguage.uncategorizedKey {
            UncategorizedLanguageIcon(size: 14)
        } else if language.key == TrendingLanguage.otherRawValue {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(SidebarSemanticIconStyle(semanticColor: .secondary))
                .frame(width: 14, height: 14)
        } else {
            LanguageIconView(language: language.key, size: 14)
        }
    }

    private func exploreLanguageTitle(_ language: DiscoveryLanguageDTO) -> String {
        if language.key == TrendingLanguage.uncategorizedKey {
            return String.l10n("trending.language.uncategorized")
        }
        if language.key == TrendingLanguage.otherRawValue {
            return String.l10n("sidebar.languages.other")
        }
        return LanguageDisplayName.shortened(for: language.key)
    }

    /// Trending 语言行。`count` 为 nil 时不展示行尾计数（fallbackList / All 行）。
    @ViewBuilder
    private func trendingLanguageRow(_ language: TrendingLanguage, count: Int?) -> some View {
        Label {
            HStack(spacing: 4) {
                trendingLanguageTitle(language)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let count {
                    Text(count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        } icon: {
            trendingLanguageIcon(language)
        }
        .tag(ExploreSidebarSelection.trendingLanguage(language))
    }

    /// Weekly 语言行。nil 表示 `All Languages`,具体语言来自 WeeklyLanguageStore 聚合结果。
    @ViewBuilder
    private func weeklyLanguageRow(_ aggregate: TrendingLanguageAggregateDTO?) -> some View {
        let key = aggregate?.key
        Label {
            HStack(spacing: 4) {
                if let aggregate {
                    Text(verbatim: aggregate.label)
                        .lineLimit(1)
                } else {
                    Text("trending.allLanguages")
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let aggregate {
                    Text(aggregate.count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else if aggregate == nil, let total = dependencies.weeklySelectionService.total {
                    Text(total.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        } icon: {
            weeklyLanguageIcon(aggregate)
        }
        .tag(ExploreSidebarSelection.weeklyLanguage(key))
    }

    @ViewBuilder
    private func weeklyLanguageIcon(_ aggregate: TrendingLanguageAggregateDTO?) -> some View {
        if let aggregate {
            if aggregate.key == TrendingLanguage.uncategorizedKey {
                UncategorizedLanguageIcon(size: 14)
            } else if aggregate.key == TrendingLanguage.otherRawValue {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SidebarSemanticIconStyle(semanticColor: .secondary))
                    .frame(width: 14, height: 14)
            } else {
                LanguageIconView(language: aggregate.key, size: 14)
            }
        } else {
            AllLanguagesIcon(size: 14)
        }
    }

    @ViewBuilder
    private func trendingLanguageIcon(_ language: TrendingLanguage) -> some View {
        if language == .all {
            AllLanguagesIcon(size: 14)
        } else if language.isUncategorized {
            UncategorizedLanguageIcon(size: 14)
        } else if language.isOther {
            // 「其他」没有专属语言 logo，用网格图标表示"其余杂项集合"。
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(SidebarSemanticIconStyle(semanticColor: .secondary))
                .frame(width: 14, height: 14)
        } else {
            LanguageIconView(language: language.rawValue, size: 14)
        }
    }

    @ViewBuilder
    private func trendingLanguageTitle(_ language: TrendingLanguage) -> some View {
        if language == .all {
            Text("trending.allLanguages")
        } else if language.isUncategorized {
            Text("trending.language.uncategorized")
        } else if language.isOther {
            Text("sidebar.languages.other")
        } else {
            // Trending 语言 picker label：同样走短名（详见 LanguageDisplayName）。
            Text(verbatim: LanguageDisplayName.shortened(for: language.rawValue))
        }
    }

    @ViewBuilder
    private func row(_ item: SidebarItem,
                     displayOverride: String? = nil,
                     count: Int? = nil) -> some View {
        Label {
            // Sidebar count 溢出 + 抖动 bugfix（dong4j 2026-06-06 三次修复，演进史见
            // `trailingFixedWidth` 常量上方的大注释）。
            //
            // 当前 v4 策略：trailing 整体用 `.frame(width: trailingFixedWidth, alignment: .trailing)`
            // 锁死宽度，**完全放弃** `.fixedSize` + `.minWidth` 的组合（在 List 内不可靠，
            // selection 切换时 SwiftUI 反复发起 layout 测量、在 ideal/minimum 之间插值，
            // 引发"切 Languages 后数字闪烁 + 切 All Stars 后数字从右往左反复"的新现象）。
            //
            // 新 trailing 内部结构：
            //   [sync icon(18×18, 仅 .allStars)] [Spacer(0)] [count Text 右对齐]
            //
            // - 有 sync icon：icon 贴左、count 贴右、中间 Spacer 自动撑开
            // - 无 sync icon：Spacer 占满左半部，count 仍紧贴右边
            // - count 位数变化（9 → 10 → 100）：仅在 Text intrinsic 内部伸缩，对外宽度不变
            // - sync icon SF Symbol 切换：外层 18×18 frame 锁死，对外宽度不变
            //
            // trailing 容器对外宽度永远 = trailingFixedWidth = 60pt，外层 HStack 看到的
            // layout 完全恒定 → 真正"零抖动"。
            //
            // 三个**关键**约束（已踩坑）：
            //  1. **不要**给 trailing HStack 用 `.fixedSize(horizontal: true)`——在 List 内
            //     SwiftUI 会反复测量 ideal width，若 ideal 依赖 Text 内容长度就会反复插值
            //  2. **不要**给 count Text 用 `.frame(minWidth:, alignment:)`——同上原因
            //  3. **必须**用 `.frame(width:)` 显式锁死外层容器宽度——这是 List 内**唯一**
            //     可靠的"对外宽度恒定"方式
            //
            // 副作用：60pt 对所有 row 生效，count 较小时右侧留空白；这其实让所有 sidebar row
            // 的数字纵向严格对齐，视觉反而更整齐——有意保留。
            HStack(spacing: 4) {
                if let override = displayOverride {
                    Text(verbatim: override)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(item.displayName)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Spacer(minLength: 0)

                    if let count {
                        Text(count.formatted())
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .frame(width: Self.trailingFixedWidth, alignment: .trailing)
            }
        } icon: {
            // 资产与 SF 统一经 BusinessIcon 渲染；沿用探索侧栏「16pt 素材 / 13pt SF」光学匹配规则。
            BusinessIcon(
                source: item.iconSource,
                pointSize: (item.iconSource.isAsset ? 16 : 13) * interfaceScale.multiplier,
                weight: .semibold
            )
            .foregroundStyle(
                SidebarSemanticIconStyle(semanticColor: item.semanticIconColor ?? .secondary)
            )
            .frame(width: 16, height: 16)
        }
        .tag(item)
        // HOM-46 优化：鼠标悬停时预取相邻分类数据，降低点击后的感知延迟
        .onHover { isHovering in
            if isHovering {
                for candidate in item.prefetchCandidates {
                    viewModel.prefetch(selection: candidate)
                }
            }
        }
    }

    /// “我的项目”复用系统 Sidebar selection，授权入口紧跟标题，右侧固定区域只保留计数。
    /// 刷新统一由中栏承担，避免同一个列表在 Sidebar 出现重复操作。
    private var myProjectsRow: some View {
        Label {
            HStack(spacing: 4) {
                Text(SidebarItem.myProjects.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Button {
                    showProjectAccessSheet = true
                } label: {
                    Image(systemName: projectAccessSystemImage)
                        .font(interfaceScale.font(.captionSmall))
                        // 授权成功用绿色勾表达「已可用」；其它状态沿用 statusTone（灰 / 橙 / 红）。
                        // 必须走 SidebarSemanticIconStyle：选中蓝底会把状态色吃掉，
                        // 不能手写 selection == .myProjects（按下高亮与 binding 不同步）。
                        .foregroundStyle(
                            SidebarSemanticIconStyle(semanticColor: projectAccessIconColor)
                        )
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(Text("project.access.manage"))
                .accessibilityLabel(Text("project.access.manage"))

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Spacer(minLength: 0)

                    Text(viewModel.myProjectsCount.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .frame(width: Self.trailingFixedWidth, alignment: .trailing)
            }
        } icon: {
            BusinessIcon(
                source: SidebarItem.myProjects.iconSource,
                pointSize: (SidebarItem.myProjects.iconSource.isAsset ? 16 : 13) * interfaceScale.multiplier,
                weight: .semibold
            )
            .foregroundStyle(
                SidebarSemanticIconStyle(
                    semanticColor: SidebarItem.myProjects.semanticIconColor ?? .secondary
                )
            )
            .frame(width: 16, height: 16)
        }
        .tag(SidebarItem.myProjects)
        .onHover { isHovering in
            guard isHovering else { return }
            for candidate in SidebarItem.myProjects.prefetchCandidates {
                viewModel.prefetch(selection: candidate)
            }
        }
    }

    private var projectAccessSystemImage: String {
        dependencies.projectAccessSession.state.statusSymbolName
    }

    private var projectAccessIconColor: Color {
        dependencies.projectAccessSession.state.statusTone.foregroundColor
    }

    /// HOM-47：Release 时间线入口行。
    ///
    /// 设计取舍：把入口放在 Manage 的"主导航"段而不是单独的根页（`SidebarRootPage`），
    /// 是因为 Release 时间线属于 Stars 数据的衍生视图，跟 All Stars / Untagged 同源；
    /// 用 `Button` + sheet 而不是 `selection` 行，避免插入新 case 牵动 HomeViewModel
    /// reload 路径。
    @ViewBuilder
    private var releaseTimelineRow: some View {
        Button {
            showReleaseTimeline = true
        } label: {
            Label {
                HStack(spacing: 4) {
                    Text("sidebar.releaseTimeline")
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        Spacer(minLength: 0)

                        Text(viewModel.releaseSubscriptionCount.formatted())
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(width: Self.trailingFixedWidth, alignment: .trailing)
                }
            } icon: {
                // 线框包裹与时间线标题共用素材，按主导航的 16pt 画布匹配视觉重量。
                BusinessIcon(
                    .packageAsset,
                    pointSize: 16 * interfaceScale.multiplier,
                    weight: .semibold
                )
                .foregroundStyle(SidebarSemanticIconStyle(semanticColor: .cyan))
                .frame(width: 16, height: 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    @ViewBuilder
    private var githubStarListUngroupedRow: some View {
        row(.githubStarListUngrouped, count: viewModel.githubStarListUngroupedCount)
    }

    /// GitHub Stars List 真实分组行：颜色点 + 名称 + 私有盾牌（常驻）+ 计数。
    ///
    /// 编辑入口不常驻：hover 时紧跟名称（私有盾牌之后），计数仍走右侧固定槽。
    /// 未 hover 时按钮不进视图树，避免抢走 List 选中。右键提供编辑 / 删除。「未分组」没有这些入口。
    ///
    /// 不要在 Label 上挂 `TapGesture`：macOS `List(selection:)` 会把单击交给手势，
    /// 结果变成点名称无法选中、只能点行空白。
    @ViewBuilder
    private func githubStarListRow(_ list: GitHubStarList) -> some View {
        let item = SidebarItem.githubStarList(list.id)
        GitHubStarListSidebarRow(
            list: list,
            count: viewModel.githubStarListCounts[list.id] ?? 0,
            onEdit: {
                gitHubStarListEditorItem = GitHubStarListEditorItem(list: list)
            },
            onDelete: {
                gitHubStarListPendingDelete = list
            },
            onPrefetch: {
                for candidate in item.prefetchCandidates {
                    viewModel.prefetch(selection: candidate)
                }
            }
        )
        .tag(item)
    }

    /// 侧边栏右键删除必须二次确认：这是远端 destructive mutation，失败时不能先改本地 selection。
    private func deleteGitHubStarListFromSidebar(_ list: GitHubStarList) async {
        do {
            try await dependencies.githubStarListSyncService.deleteList(id: list.id)
            if viewModel.selection == .githubStarList(list.id) {
                viewModel.selection = .githubStarListUngrouped
            }
            await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
        } catch {
            AppLog.network.error("Delete GitHub star list from sidebar failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// W4 A6：tag 专属行——
    /// 用户配色（左侧色块）+ 用户自定义图标（若有）+ 名字 + 计数
    /// 复用通用 row() 不合适，因为 tag 的图标 / 颜色都是动态的
    @ViewBuilder
    private func tagRow(tag: Tag, count: Int) -> some View {
        let item = SidebarItem.tag(tag.id)
        Label {
            // Sidebar count bugfix v4：与 row() 同款保护——trailing 容器整体用
            // `.frame(width: trailingFixedWidth)` 锁死，避免 List selection 切换时
            // SwiftUI 反复发起 layout 测量引起的"数字反复移动 / 闪烁"。
            // 详细根因 + 演进史见 `trailingFixedWidth` 常量上方的大注释。
            HStack {
                Text(verbatim: tag.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Spacer(minLength: 0)
                    Text(count.formatted())
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .frame(width: Self.trailingFixedWidth, alignment: .trailing)
            }
        } icon: {
            TagIconView(
                identifier: tag.icon ?? "tag.fill",
                size: interfaceScale.scaled(StarcatTypography.iconSmall.pointSize),
                weight: .semibold
            )
                .foregroundStyle(
                    SidebarSemanticIconStyle(
                        semanticColor: Color(hex: tag.color ?? TagColorPalette.defaultHex) ?? .accentColor
                    )
                )
                .frame(width: 16, height: 16)
        }
        .tag(item)
        // HOM-46 优化：hover 时预取相邻分类
        .onHover { isHovering in
            if isHovering {
                for candidate in item.prefetchCandidates {
                    viewModel.prefetch(selection: candidate)
                }
            }
        }
    }

    /// Languages 专属筛选行。
    ///
    /// 语言是当前基础仓库范围上的附加条件，不能再通过 `.tag(.language(...))`
    /// 写入 `List(selection:)`，否则会把“未分类 / 知识库”等主导航选择覆盖掉。
    @ViewBuilder
    private func languageRow(_ row: HomeViewModel.SidebarLanguageRow) -> some View {
        let isSelected = isManageLanguageFilterSelected(row.filter)

        Button {
            viewModel.toggleLanguageFilterFromUser(row.filter)
        } label: {
            Label {
                // Sidebar count bugfix v4：trailing 容器整体 fixed width 锁死，
                // 避免选中筛选后计数位数变化导致标题横向跳动。
                HStack {
                    Text(verbatim: row.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        Text(viewModel.sidebarLanguageTotal == nil ? "—" : row.count.formatted())
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(width: Self.trailingFixedWidth, alignment: .trailing)
                }
            } icon: {
                switch row {
                case .uncategorized:
                    UncategorizedLanguageIcon(size: 14)
                case .other:
                    // 「其他」没有专属语言 logo，用网格图标表示"其余杂项集合"，
                    // 沿用 SidebarSemanticIconStyle 以便选中时反白。
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SidebarSemanticIconStyle(semanticColor: .secondary))
                        .frame(width: 14, height: 14)
                case .language(let name, _):
                    LanguageIconView(language: name, size: 14)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        // 基础范围继续使用系统 List selection；语言只用轻量 accent 背景表达独立筛选态。
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    /// “全部语言”只清空语言条件，不改变当前基础仓库范围。
    private var allLanguagesRow: some View {
        Button {
            viewModel.clearSidebarLanguageFilter()
        } label: {
            Label {
                HStack(spacing: 4) {
                    Text("trending.allLanguages")
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        Text(viewModel.sidebarLanguageTotal?.formatted() ?? "—")
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .frame(width: Self.trailingFixedWidth, alignment: .trailing)
                }
            } icon: {
                AllLanguagesIcon(size: 14)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    /// Sidebar 的语言高亮只读左侧单选 `repoLanguageFilter`，不再与全局筛选多选联动。
    private func isManageLanguageFilterSelected(_ filter: RepoLanguageFilter) -> Bool {
        viewModel.effectiveGlobalFilterState.repoLanguageFilter == filter
    }
}

/// 只观察侧栏实际所在的窗口，不把失焦误当成被遮挡。
struct SidebarWindowVisibilityProbe: NSViewRepresentable {
    @Binding var isVisible: Bool

    func makeNSView(context: Context) -> HostView {
        let view = HostView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.onVisibilityChange = { [binding = $isVisible] visible in
            guard binding.wrappedValue != visible else { return }
            binding.wrappedValue = visible
        }
    }

    static func dismantleNSView(_ nsView: HostView, coordinator: ()) {
        nsView.onVisibilityChange = nil
        NotificationCenter.default.removeObserver(nsView)
    }

    final class HostView: NSView {
        var onVisibilityChange: ((Bool) -> Void)?
        private var isUpdateScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [
                    NSWindow.didChangeOcclusionStateNotification,
                    NSWindow.didMiniaturizeNotification,
                    NSWindow.didDeminiaturizeNotification
                ] {
                    center.addObserver(self, selector: #selector(windowVisibilityChanged), name: name, object: window)
                }
            }
            scheduleVisibilityUpdate()
        }

        @objc private func windowVisibilityChanged(_ notification: Notification) {
            scheduleVisibilityUpdate()
        }

        private func scheduleVisibilityUpdate() {
            guard !isUpdateScheduled else { return }
            isUpdateScheduled = true
            // 挂窗时可能仍在 SwiftUI 更新事务内；延后并从最终宿主读取，避免旧窗状态回填。
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isUpdateScheduled = false
                let visible = self.window.map { !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
                self.onVisibilityChange?(visible)
            }
        }
    }
}
