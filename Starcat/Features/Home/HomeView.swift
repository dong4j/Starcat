//
//  HomeView.swift
//  Starcat
//
//  登录后的主界面：原生三栏承载仓库浏览，洞察与每日热点合用中右两栏。
//
//  布局（2026-06-23 调整 v11，默认外框约 1440×900，运行期硬下限仍为 content 1440×763）：
//  Sidebar（240-320pt, ideal 260）│ RepoList（420-520pt, ideal 420）│ RepoDetail（自适应）
//  - HomeView 首次进入默认 content 1440×878，换算外层窗口约 1440×900，方便直接截
//    Mac App Store 2880×1800 图
//  - 运行期 `NSWindow.contentMinSize` / `window.minSize` 固定为 1440×763
//    （见 `MainWindowFrameModifier.swift`，AppKit 层卡死，用户不能继续压缩中栏/右栏）
//  - **关键经验**：SwiftUI 的 `.navigationSplitViewColumnWidth(min:)` 和
//    `.frame(minWidth:)` 只是子视图布局提示，**不会反向约束 NSWindow 拖动下限**。
//    要真正卡死窗口最小尺寸必须走 `NSWindow.contentMinSize`（AppKit 层）。
//    2026-06-02 之前 v2 错误地以为 SwiftUI minWidth 能反向约束，dong4j 拖窗口拖到
//    ~920pt 后 sidebar 被压成不可见、列表行被裁掉，截图反馈后才发现此事。
//  - **启动宽度 == 硬下限**：1190 折叠态下限在重新展开 sidebar 时会让右上角
//    短暂出现 `>>` toolbar overflow；dong4j 手动拉到 1440 后问题消失，所以
//    直接把 AppKit 硬下限提升到 1440，不再做展开时扩窗或动态 minSize。
//  - RepoList 的 min == ideal == 420：默认贴 min 启动，往大可拖到 520，往小拖不动
//  - 最小高度 763pt：刚好够 Sidebar 完整渲染（头像+统计+主导航+Tags+Languages 前 ~10 项）
//  - 小屏限制：MacBook 13" 1280×800 仍低于 1440pt 最小宽度，需主屏横放或外接显示器
//
//  顶部操作按三栏职责拆分：
//  - Sidebar：同步、标签管理
//  - RepoList：搜索、状态筛选、排序、多选
//  - RepoDetail：打开外链、复制 clone URL
//
//  数据生命周期：
//  - onAppear：刷新 Sidebar + 列表
//  - 当 selection 变化或搜索框显式提交时 → 自动 reload
//  - 当 SyncManager.state 变为 completed → 刷新 Sidebar + 列表
//

import AppKit
import SwiftUI

extension View {
    /// 图谱沿用原来的禁用策略。工作区由同窗 cover 拦截鼠标，此处只隔离辅助功能：
    /// 在 NavigationSplitView 根切换 allowsHitTesting 会让三栏内容上移一个原生工具栏高度。
    func mainWindowNavigationInteraction(graphPresented: Bool, workspaceBlocksInput: Bool) -> some View {
        disabled(graphPresented)
            .accessibilityHidden(graphPresented || workspaceBlocksInput)
    }
}

struct HomeView: View {

    private enum ListPreferenceKey {
        static let exploreMode = "explore.mode"
        static let trendingLanguage = "explore.trending.language"
        static let weeklyLanguage = "explore.weekly.language"

        static func discoveryLanguage(_ mode: ExploreMode) -> String {
            "explore.\(mode.rawValue).language"
        }
    }

    @Environment(AuthSession.self) private var authSession
    @Environment(SyncManager.self) private var syncManager
    @Environment(AppSettings.self) private var settings
    @Environment(\.locale) private var locale
    /// 2026-06-15:搜索浮层弹出/收起的 .snappy 动画在关动画时跳过。
    /// 与系统「减少动态效果」OR 合并(`AnimationOverrideModifier`)。
    @Environment(\.starcatReduceMotion) private var reduceMotion
    /// HOM-47：拿到 ReleasePoller 启动后台调度。
    @Environment(AppDependencies.self) private var dependencies
    /// 主窗口向菜单和 Settings Scene 发布当前可执行的快捷键动作。
    @Environment(StarcatCommandRouter.self) private var commandRouter
    @Environment(MainWindowWorkspaceSession.self) private var mainWorkspaceSession

    /// HOM-47：Release 时间线 sheet 显示状态。
    @State private var showReleaseTimeline: Bool = false
    /// 子窗口必须挂到主窗口，不能误用状态 popover 或其它 Scene 的焦点窗口。
    @State private var mainWindowReference = WorkspaceSceneWindowReference()
    @State private var hasRestoredInitialNavigation = false
    /// Widget Release Deep Link 的一次性定位目标；普通 Sidebar 入口保持为 nil。
    @State private var releaseTimelineTargetID: Int64?
    @State private var releaseWorkspace: ReleaseTimelineViewModel?

    /// HomeViewModel 在 HomeView 内部持有；用 @State 让生命周期与该视图绑定。
    /// AppDependencies 不构造它，因为 ViewModel 是 view-scoped，没必要塞进全局容器。
    @State private var viewModel: HomeViewModel

    /// README 子视图模型；与 HomeViewModel 同级在 HomeView 持有，
    /// 通过 .environment(readmeVM) 注入到 RepoDetailView。
    ///
    /// 为何提到这一层：早期 RepoDetailView 用 .task 内部赋值 @State 创建 readmeVM，
    /// 但 @State 写入是异步的，下一行立刻调用 readmeVM?.load(...) 时仍为 nil，
    /// 导致首次点击 repo 后 README 无法加载。
    @State private var readmeVM: ReadmeViewModel

    /// HOM-68：README 翻译子视图模型。
    /// 持有理由与 `readmeVM` 一致——同步 init 注入 + 通过 environment 透传到详情页，
    /// 避免在 RepoDetailView 内部用 .task 异步 @State 赋值引发的"首次点击没初始化"问题。
    @State private var translationVM: ReadmeTranslationViewModel

    /// 搜索中心是主窗口级 overlay，生命周期与 HomeView 一致，跨 Manage / Trending /
    /// Activity 切换时不丢查询状态。
    @State private var searchCenterViewModel: SearchCenterViewModel

    /// W4 A2：标签管理 sheet 显示状态。
    @State private var showTagManagement: Bool = false
    /// 开始使用清单的“添加标签”应直接打开 Tags 管理里的新建标签 sheet。
    @State private var showNewTagSheetOnTagManagementOpen: Bool = false

    /// HOM-52：批量 AI 整理固定工作区的一次性启动载荷。
    @State private var batchAIOptionsPresentation: BatchAIOptionsPresentation?
    /// 全部选中项均已有标签时给出轻量提示，避免点击按钮后毫无反馈。
    @State private var batchAISelectionNotice: String?
    /// HOM-52：当前正在编辑的 Options。
    /// 手动入口固定生成标签，自动应用与摘要默认关闭；不能改全局 Options 默认值，
    /// 因为自动整理仍依赖其“摘要 + 标签”的既有组合。摘要的两个上下文选项会在每次打开
    /// Sheet 时重新读取全局设置，但 Sheet 内修改不会回写全局。
    @State private var batchAIOptions: BatchAIQueueOptions = {
        var options = BatchAIQueueOptions()
        options.actions = [.tags]
        options.autoApplyTags = false
        return options
    }()
    /// GitHub Lists AI 分组审核 sheet。中栏「未分组」横幅与侧栏后台任务 popover 共用。
    @State private var showGitHubStarListAIGroupingSheet = false
    /// 当前需要展示的 Pro 付费墙上下文。由批量 AI 等主窗口入口触发。
    @State private var paywallContext: ProPaywallContext?
    /// 工作台入口缺少有效对话模型时，由主窗口展示可操作提示，而不是静默失败。
    @State private var showsChatModelRequiredAlert = false
    /// 记录触发模型门禁的工作台，确保 Agent 与 RAG 展示各自准确的产品文案。
    @State private var chatModelRequiredWorkspace: AIWorkspaceKind = .knowledgeRAG
    /// 主界面首次操作清单。它是本机 UI 教程状态，不进入 AppDependencies，避免变成业务数据。
    @State private var gettingStartedStore = GettingStartedProgressStore()
    /// 详情页教学锚点可能受 README 滚动折叠影响；显示胶囊前先回顶恢复稳定布局。
    @State private var isPreparingDetailCoachMark = false
    @State private var preparedDetailCoachMarkStepID: GettingStartedProgressStore.StepID?
    @State private var preparedDetailCoachMarkRepoID: Repo.ID?
    /// 系统入口发来的重置动作必须先二次确认，避免用户误清语言 / 排序 / 筛选偏好。
    @State private var showsResetListPreferencesConfirmation: Bool = false
    /// 系统入口确认期间若账号切换，必须废弃旧确认，不能重置另一个账号。
    @State private var listPreferencesResetLogin: String?
    /// 重置成功只给轻量 toast，不写诊断日志，也不影响用户业务数据。
    @State private var listPreferenceResetToast: String?
    /// Universal Link 定位失败时保留可读错误。它只描述本次打开动作，不写入仓库数据。
    @State private var repositoryDeepLinkErrorMessage: String?
    /// 用 owner ID 保护主窗口动作注销，避免窗口重建期间旧 HomeView 清掉新实例动作。
    @State private var commandRouterOwnerID = UUID()

    @Environment(\.firstRunOnboardingActive) private var firstRunOnboardingActive

    /// 三栏显示状态。
    ///
    /// 为什么显式持有：
    /// `NavigationSplitView` 在窗口缩窄时会自动折叠 sidebar，并把可见性状态改成
    /// detail/content 优先。如果 AppKit autosave 曾保存过窄窗口，下次启动即使我们
    /// 立即把窗口放大回默认三栏尺寸，SplitView 也可能停留在折叠可见性，导致左栏以
    /// 抽屉/半截形态出现。启动时把它重置为 `.all`，让默认状态始终是三栏展开。
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    /// Sidebar 顶部三入口的当前页。
    ///
    /// 这层状态只描述“左栏正在展示哪组导航结构”，和 `HomeViewModel.selection`
    /// 分开维护，避免 Trending / Search 后续扩展时污染 repo 管理筛选模型。
    @State private var selectedSidebarPage: SidebarRootPage = .manage

    /// Trending 页从左侧语言列表驱动的语言筛选。
    @State private var selectedTrendingLanguage: TrendingLanguage = .all

    /// Explore 页二级模块。内部仍挂在 SidebarRootPage.trending 下，用户可见文案已升级为「探索」。
    @State private var selectedExploreMode: ExploreMode = .discover

    /// 每日热点独立于仓库 ExploreMode，避免把仓库筛选应用到文章目录。
    @State private var showsDailyRadarPreview = false
    /// 抽卡以独立透明子窗口覆盖整窗，关闭后保留批次与翻牌进度。
    @State private var showsDailyRecommendations = false
    /// 准备反馈由中栏承载，与知识库操作复用同一个 Toast 组件。
    @State private var dailyRecommendationPreparationMessage: String?
    /// 历史查询与选择由窗口持有，打开卡片或切换分类不重建。
    @State private var recommendationHistoryModel = RecommendationHistoryListModel()
    @State private var recommendationCalendarRevision = 0
    @State private var historyReferenceDate = Date()
    /// 只有探索侧栏需要投影，即使推荐中栏没有挂载也能显示与同一范围相符的摘要。
    private var recommendationProjectionIdentity: String? {
        let store = dependencies.dailyRecommendationStore
        guard selectedSidebarPage == .trending, store.hasLoadedState,
              let accountID = authSession.state.user?.id,
              accountID == store.accountID, accountID == dependencies.database.currentUserId else { return nil }
        let model = recommendationHistoryModel
        let range = recommendationHistoryPreference?.dateRange.rawValue ?? "off"
        return "\(accountID)|\(dependencies.databaseScopeRevision)|\(store.historyRevision)|\(dependencies.starredRegistry.idsRevision)|\(recommendationCalendarRevision)|\(range)|\(model.dateScope.identity)|\(model.filter.rawValue)|\(model.search)"
    }

    private var recommendationHistoryPreference: ExploreHistoryPreference? {
        return ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .recommendations)
    }

    private var dailyRadarHistoryBounds: DailyRadarHistoryBounds? {
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .dailyRadar)?.dateRange
        return ExploreHistoryWindow(range: range, now: historyReferenceDate).map { DailyRadarHistoryBounds(window: $0) }
    }

    private struct AwesomeHistoryRequest: Equatable {
        let database: UInt64
        let window: ExploreHistoryWindow?
    }

    private var awesomeHistoryWindow: ExploreHistoryWindow? {
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .awesome)?.dateRange
        return ExploreHistoryWindow(range: range, now: historyReferenceDate)
    }

    private var starredHistoryWindow: ExploreHistoryWindow? {
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .allStars)?.dateRange
        return ExploreHistoryWindow(range: range, now: historyReferenceDate)
    }

    private var xProjectsHistoryWindow: ExploreHistoryWindow? {
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .xProjects)?.dateRange
        return ExploreHistoryWindow(range: range, now: historyReferenceDate)
    }

    private var linuxDoHistoryWindow: ExploreHistoryWindow? {
        let range = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .linuxDo)?.dateRange
        return ExploreHistoryWindow(range: range, now: historyReferenceDate)
    }

    /// 每日热点目录与分类状态由主窗口持有，左栏二级分类和右侧覆盖层共享同一数据源。
    @State private var dailyRadarModel = DailyRadarWorkspaceViewModel()
    /// 新功能圆点由主窗口持有一份，让顶部统计入口和 Explore 侧栏共享同一次“首次点击”记录。
    @State private var newFeatureBadgeStore = NewFeatureBadgeStore()
    /// 图谱模型跨关闭保留；原页面选择不随遮盖层变化。
    @State private var showsTagGraph = false
    @State private var tagGraphEscape = 0
    @State private var showsFollowGraph = false
    @State private var showsStarHistory = false
    @State private var starHistoryEscape = 0
    @State private var starHistoryFind = 0
    @State private var followGraphModel = FollowGraphViewModel()
    @State private var followGraphRelation: FollowGraphRelation = .following

    /// Trending 当前选中的 repo ID（用于驱动 README 加载）。
    @State private var selectedTrendingRepoID: String?

    /// Trending 当前选中的 repo 完整数据（用于右侧详情页展示元信息）。
    @State private var selectedTrendingRepo: TrendingRepo?

    /// Discovery API 三个模块（发现 / 热门 / 新发布）的左栏语言筛选。
    @State private var selectedDiscoveryLanguage: String?
    /// Discovery API 发现模块的主题筛选。
    @State private var selectedDiscoveryTopic: String?
    /// Discovery API 发现模块的平台筛选。
    @State private var selectedDiscoveryPlatform: String?
    /// Discovery API 当前选中的 repo ID。
    @State private var selectedDiscoveryRepoID: Int64?
    /// Discovery API 当前选中的完整 repo 数据，驱动右侧详情。
    @State private var selectedDiscoveryRepo: DiscoveryRepoDTO?
    @State private var xProjectsListModel = XProjectsListModel()

    /// Explore Weekly 左侧语言筛选。nil 表示 `All Languages`,传入 WeeklyContentView 时转为空字符串。
    @State private var selectedWeeklyLanguage: String?

    /// Manage 页面记住上次选择的分类（language / tag / allStars / untagged）。
    /// 切换到 Trending 再回来时恢复，避免用户丢失浏览上下文。
    @State private var savedManageSelection: SidebarItem = .allStars

    /// 跨窗口“查看标签”需要在进入星标后展开标签分组。
    @State private var tagsExpanded = false

    /// 去重「会话恢复 / 登录」激活路径：`handleAuthenticatedEntry` 在 onChange 与
    /// `.task` 都可能被调到，用 user.id 记一次避免双份 refreshSidebar + reloadItems。
    @State private var lastActivatedUserID: Int64?

    /// Trending 页面记住上次选择的语言。
    /// 切换到 Manage 再回来时恢复，避免用户丢失浏览上下文。
    @State private var savedTrendingLanguage: TrendingLanguage = .all

    /// Activity 页面当前分类。
    @State private var selectedActivityCategory: ActivityCategory = .notification
    /// Getting Started 的 Unstar 步骤跳转到 Undo Star 后，需要打开第一条详情。
    /// 用递增 token 表示一次性请求，避免修改 Activity 的全局默认选中偏好。
    @State private var undoStarAutoSelectRequestID = 0

    /// Activity 页面记住上次选择的分类。
    /// 与 Manage / Trending 的恢复策略一致：切走保存，切回恢复。
    @State private var savedActivityCategory: ActivityCategory = .notification

    /// Activity 中栏当前选中的活动项，用于右侧详情页按类型分发。
    @State private var selectedActivityItem: ActivityItem?

    /// 洞察下钻会切换到 Manage；主题与统计范围留在主窗口，返回时恢复原页。
    @State private var selectedInsightsTopic: InsightsTopic = .overview
    @State private var selectedInsightsScope: InsightsScope = .starred
    @State private var myInsightsViewModel: MyInsightsViewModel

    /// W4 A2：TagManagementViewModel 实例，sheet 关掉再开时复用，
    /// 避免每次 sheet 都 new 导致选择/加载态被打断。
    @State private var tagMgmtVM: TagManagementViewModel

    /// HOM-54：TrendingRepository 实例，传给 RepoListView 用于渲染 Trending 页面。
    @State private var trendingRepository: any TrendingRepositoryProtocol
    /// HOM-54：Trending 一键订阅需要调用 GitHub Star API。
    @State private var githubAPIClient: any GitHubAPIClientProtocol

    /// D-01：repository 类型从具体 struct 改为协议，便于 Preview / 测试注入 Mock。
    /// W4 A6：HomeViewModel 也接收 tagRepository / repoTagRepository（Sidebar Tags 段 + 按 tag 过滤）。
    /// W4-4 D3：新增 repoNoteRepository（按状态过滤需要拉 status map）。
    init(
        repository: any RepoRepositoryProtocol,
        readmeAPI: ReadmeAPI,
        projectReadmeAPI: ReadmeAPI,
        readmeAvailability: ReadmeAvailability,
        readmeOnHTMLLoaded: @escaping @MainActor (Repo) -> Void,
        tagRepository: any TagRepositoryProtocol,
        repoTagRepository: any RepoTagRepositoryProtocol,
        githubStarListRepository: any GitHubStarListRepositoryProtocol,
        repoNoteRepository: any RepoNoteRepositoryProtocol,
        repoHealthRepository: (any RepoHealthRepositoryProtocol)? = nil,
        releaseRepository: (any ReleaseRepositoryProtocol)? = nil,
        releaseSubscriptionRepository: (any ReleaseSubscriptionRepositoryProtocol)? = nil,
        openSSFScoreRepository: (any OpenSSFScoreRepositoryProtocol)? = nil,
        smartCollectionRepository: (any SmartCollectionRepositoryProtocol)? = nil,
        searchHistoryRepository: any SearchHistoryRepositoryProtocol,
        semanticSearchService: SemanticSearchService? = nil,
        myInsightsSnapshotProvider: any MyInsightsSnapshotProviding,
        trendingRepository: any TrendingRepositoryProtocol,
        githubAPIClient: any GitHubAPIClientProtocol,
        readmeTranslationService: ReadmeTranslationService,
        entitlementGate: EntitlementGate,
        telemetryManager: TelemetryManager? = nil,
        searchIntentRouter: SearchIntentRouter,
        repositoryDiscoveryService: RepositoryDiscoveryService
    ) {
        _viewModel = State(initialValue: HomeViewModel(
            repository: repository,
            tagRepository: tagRepository,
            repoTagRepository: repoTagRepository,
            githubStarListRepository: githubStarListRepository,
            repoNoteRepository: repoNoteRepository,
            repoHealthRepository: repoHealthRepository,
            releaseRepository: releaseRepository,
            releaseSubscriptionRepository: releaseSubscriptionRepository,
            openSSFScoreRepository: openSSFScoreRepository,
            smartCollectionRepository: smartCollectionRepository,
            semanticSearchService: semanticSearchService
        ))
        // HOM-201 P0-4（2026-06-14）：原 manage 路径 README 拉到后的 backfill closure
        // 由 ContentView 透过 `readmeOnHTMLLoaded` 注入；factory 由
        // `AppDependencies.makeReadmeOnHTMLLoadedHandler()` 统一构造,让 manage / active
        // 两个走 `loadInternal` 的路径行为一致（active 详情页之前漏接,导致已 star
        // 的 active 详情不会触发 markdown backfill / 向量重建——见 26-向量搜索改进.md §6）。
        _readmeVM = State(initialValue: ReadmeViewModel(
            api: readmeAPI,
            privateAPI: projectReadmeAPI,
            availability: readmeAvailability,
            onHTMLLoaded: readmeOnHTMLLoaded,
            telemetryManager: telemetryManager
        ))
        _translationVM = State(initialValue: ReadmeTranslationViewModel(service: readmeTranslationService))
        var searchProviders: [any SearchProvider] = [
            LocalKeywordSearchProvider(repository: repository, noteRepository: repoNoteRepository)
        ]
        if let semanticSearchService {
            searchProviders.append(LocalSemanticSearchProvider(
                repository: repository,
                noteRepository: repoNoteRepository,
                semanticSearchService: semanticSearchService
            ))
        }
        searchProviders.append(GitHubRepositorySearchProvider(
            client: githubAPIClient,
            noteRepository: repoNoteRepository
        ))
        searchProviders.append(ExternalSearchWebProvider())
        _searchCenterViewModel = State(initialValue: SearchCenterViewModel(
            coordinator: SearchCoordinator(providers: searchProviders),
            historyRepository: searchHistoryRepository,
            includeWebInAll: {
                AppSettings.shared.externalSearchIncludeInAll
            },
            entitlementGate: entitlementGate,
            telemetryManager: telemetryManager,
            intentRouter: searchIntentRouter,
            discoveryService: repositoryDiscoveryService,
            discoveryCacheIdentity: {
                SearchDiscoveryCacheIdentity.live(
                    settings: AppSettings.shared,
                    keychain: KeychainManager.shared
                )
            }
        ))
        _myInsightsViewModel = State(initialValue: MyInsightsViewModel(
            provider: myInsightsSnapshotProvider
        ))
        _tagMgmtVM = State(initialValue: TagManagementViewModel(
            tagRepository: tagRepository,
            repoTagRepository: repoTagRepository
        ))
        _trendingRepository = State(initialValue: trendingRepository)
        _githubAPIClient = State(initialValue: githubAPIClient)
    }

    var body: some View {
        navigationWithLifecycle
            .background {
                MainWindowWorkspaceOverlay(
                    isPresented: mainWorkspaceSession.isPresented,
                    blocksInteraction: mainWorkspaceSession.blocksMainWindowInteraction,
                    reduceMotion: reduceMotion,
                    onReveal: mainWorkspaceSession.didBeginReveal,
                    onCollapse: { mainWorkspaceSession.didFinishCollapse(in: mainWindowReference.window) }
                ) { nativeControls in
                    MainWindowWorkspaceView(
                        session: mainWorkspaceSession,
                        dependencies: dependencies,
                        homeViewModel: viewModel,
                        nativeWindowControls: nativeControls,
                        onSelect: { openMainWorkspace($0) },
                        onClose: collapseMainWorkspace
                    )
                }
                .frame(width: 0, height: 0)
            }
            .modifier(DailyRecommendationHost(
                isPresented: $showsDailyRecommendations,
                preparationMessage: $dailyRecommendationPreparationMessage
            ))
            .background {
                WorkspaceSceneWindowReader(reference: mainWindowReference, minimumContentSize: nil)
                    .frame(width: 0, height: 0)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notice in
                guard let window = notice.object as? NSWindow, window === mainWindowReference.window else { return }
                mainWorkspaceSession.close(dependencies: dependencies)
            }
    }

    private var baseNavigation: AnyView {
        // 所有板块保留同一个分栏宿主。双栏页面只覆盖中右两栏，避免切换时重建侧栏和系统工具栏。
        AnyView(
            NavigationSplitView(columnVisibility: $columnVisibility) {
                sidebarColumn
            } content: {
                anchoredContentColumn
            } detail: {
                anchoredDetailColumn
            }
            .environment(viewModel)
            .environment(readmeVM)
            .environment(translationVM)
        )
    }

    private var navigationWithOverlays: AnyView {
        AnyView(navigationWithContentWorkspace
        // 调试用：右上角浮动 W×H 胶囊，仅 DEBUG 包 + 设了 launch arg `-DebugLayoutOverlay YES` 时显示。
        // 详见 `Shared/Utilities/DebugFlags.swift` 的类型文档（含 Xcode Scheme / LLDB / defaults 三种切换方式）。
        .overlay(alignment: .topTrailing) {
            if DebugFlags.layoutOverlay {
                LayoutDebugOverlay()
            }
        }
        .overlayPreferenceValue(GettingStartedAnchorPreferenceKey.self) { anchors in
            if !isContentWorkspacePresented {
                gettingStartedOverlay(anchors: anchors)
                    .accessibilityHidden(mainWorkspaceSession.blocksMainWindowInteraction)
            }
        }
        .onChange(of: searchCenterViewModel.isPresented) { _, isPresented in
            if isPresented {
                Task { await viewModel.reloadSemanticIndexCoverage() }
                presentSearchCenterWindow()
            } else {
                SearchCenterWindowController.dismiss()
            }
        }
        )
    }

    /// 按当前板块判断覆盖层，切走探索时同步交接，不等待 `onChange` 清除日报标记。
    private var isContentWorkspacePresented: Bool {
        selectedSidebarPage == .insights || (selectedSidebarPage == .trending && showsDailyRadarPreview)
    }

    private var dailyRadarPreviewPresentation: Binding<Bool> {
        $showsDailyRadarPreview
    }

    /// 用户关闭 Toast 同时取消准备；宿主直接清空消息时不会误关已准备好的推荐窗口。
    private var dailyRecommendationPreparationToast: Binding<String?> {
        Binding(
            get: { dailyRecommendationPreparationMessage },
            set: { message in
                dailyRecommendationPreparationMessage = message
                if message == nil { showsDailyRecommendations = false }
            }
        )
    }

    @ViewBuilder
    private var anchoredContentColumn: some View {
        contentColumn
            .toast(
                message: dailyRecommendationPreparationToast,
                icon: "hourglass",
                autoDismiss: false,
                actionLabel: "common.cancel",
                onAction: { showsDailyRecommendations = false }
            )
            .anchorPreference(key: MainWindowContentColumnAnchors.self, value: .bounds) {
                [.content: $0]
            }
    }

    @ViewBuilder
    private var anchoredDetailColumn: some View {
        detailColumn
            .anchorPreference(key: MainWindowContentColumnAnchors.self, value: .bounds) {
                [.detail: $0]
            }
    }

    /// 两栏跨越不同 NavigationSplitView 宿主，必须在共同父层解析锚点后合并。
    /// 锚点只决定中右区域；窗口内的独立宿主将面板延伸至顶部并盖住该区域的 toolbar，
    /// 不改整窗 chrome / safe area，也不使用固定侧栏宽度或 toolbar 高度。
    private var navigationWithContentWorkspace: AnyView {
        AnyView(baseNavigation
            .mainWindowNavigationInteraction(graphPresented: isGraphOverlayPresented,
                                             workspaceBlocksInput: mainWorkspaceSession.blocksMainWindowInteraction)
            .background {
                FollowGraphWindowOverlay(isPresented: showsFollowGraph, onEscape: {
                    if !followGraphModel.search.isEmpty { followGraphModel.search = "" }
                    else if followGraphModel.selectedID != nil { followGraphModel.select(nil) }
                    else { showsFollowGraph = false }
                }) {
                    if let user = authSession.state.user,
                       let client = dependencies.apiClient as? GitHubAPIClient {
                        FollowGraphOverlayView(model: followGraphModel, user: user, client: client, relation: followGraphRelation) {
                            showsFollowGraph = false
                        }
                        // 原页面 disabled，但独立宿主里的图谱必须保持可操作。
                        .disabled(false)
                        .accessibilityHidden(false)
                    }
                }
            }
            .background {
                FollowGraphWindowOverlay(isPresented: showsTagGraph, onEscape: { tagGraphEscape += 1 }) {
                    if let userID = authSession.state.user?.id, dependencies.database.currentUserId == userID {
                        let revision = dependencies.databaseScopeRevision
                        TagGraphWorkspace(reader: dependencies.database.writer, isCurrent: {
                            authSession.state.user?.id == userID && dependencies.database.currentUserId == userID
                                && dependencies.databaseScopeRevision == revision
                        }, escape: tagGraphEscape, onClose: { showsTagGraph = false }, onOpenDetail: { repo in
                            // 复用主窗口同款详情独立窗；同仓库重复打开只会激活原窗口。
                            RepoDetailWindowController.show(repo: repo, dependencies: dependencies, homeViewModel: viewModel)
                        })
                        .id(revision)
                        .disabled(false)
                        .accessibilityHidden(false)
                    }
                }
            }
            .background { starHistoryOverlay }
            .overlayPreferenceValue(MainWindowContentColumnAnchors.self) { anchors in
                GeometryReader { proxy in
                    if let content = anchors[.content],
                       let detail = anchors[.detail] {
                        let bounds = proxy[content].union(proxy[detail])
                        MainWindowContentOverlay(
                            isPresented: isContentWorkspacePresented,
                            reduceMotion: reduceMotion,
                            blocksInteraction: mainWorkspaceSession.blocksMainWindowInteraction
                        ) {
                            contentWorkspace
                        }
                        .frame(width: bounds.width, height: bounds.height)
                        .position(x: bounds.midX, y: bounds.midY)
                    }
                }
            }
            .onChange(of: selectedSidebarPage) { _, page in
                if page != .trending {
                    showsDailyRadarPreview = false
                }
            }
        )
    }

    private var isGraphOverlayPresented: Bool {
        showsFollowGraph || showsTagGraph || showsStarHistory
    }

    /// 窗口接收 Esc，星标历史按当前显示层级关闭。账户或数据库变化会废弃当前回放与它的读任务。
    private var starHistoryOverlay: some View {
        FollowGraphWindowOverlay(
            isPresented: showsStarHistory,
            onEscape: { starHistoryEscape += 1 },
            onFind: { starHistoryFind += 1 }
        ) {
            if let user = authSession.state.user, dependencies.database.currentUserId == user.id {
                let revision = dependencies.databaseScopeRevision
                PersonalStarHistoryView(
                    repository: dependencies.repoRepository,
                    user: user,
                    isCurrent: {
                        showsStarHistory && authSession.state.user?.id == user.id
                            && dependencies.database.currentUserId == user.id
                            && dependencies.databaseScopeRevision == revision
                    },
                    escape: starHistoryEscape,
                    find: starHistoryFind,
                    onClose: { showsStarHistory = false }
                )
                .id(revision)
                .environment(viewModel)
                .disabled(false)
                .accessibilityHidden(false)
            }
        }
    }

    @ViewBuilder
    private var contentWorkspace: some View {
        if selectedSidebarPage == .insights {
            MyInsightsView(
                topic: selectedInsightsTopic,
                scope: $selectedInsightsScope,
                viewModel: myInsightsViewModel,
                openProfileRepository: openKnowledgeProfileRepository
            )
            .toast(
                message: dailyRecommendationPreparationToast,
                icon: "hourglass",
                autoDismiss: false,
                actionLabel: "common.cancel",
                onAction: { showsDailyRecommendations = false }
            )
            .disabled(isGraphOverlayPresented)
            .accessibilityHidden(isGraphOverlayPresented)
        } else {
            DailyRadarPreviewWorkspace(
                readmeTranslationService: dependencies.readmeTranslationService,
                model: dailyRadarModel,
                historyBounds: dailyRadarHistoryBounds,
                onExit: { showsDailyRadarPreview = false }
            )
            .environment(viewModel)
        }
    }

    /// 把全局搜索放进覆盖主窗口内容区的 child window，避免它和详情 README 共用 cursor rect。
    ///
    /// 搜索 ViewModel 仍由 HomeView 持有；窗口控制器只保留 hosting tree 和几何关系，
    /// 这样点击遮罩、Esc、打开详情等现有路径仍然只通过 `isPresented` 驱动。
    private func presentSearchCenterWindow() {
        guard let window = mainWindowReference.window else { return }
        SearchCenterWindowController.present(
            content: SearchCenterView(
                viewModel: searchCenterViewModel,
                languages: viewModel.languageStats,
                onOpenCandidate: openSearchCandidate,
                onOpenURL: openSearchRepositoryURL,
                onCopyURL: copySearchRepositoryURL,
                onOpenAI: openSearchRepositoryAI,
                onToggleStar: toggleSearchRepositoryStar,
                isStarred: { dependencies.starredRegistry.contains(ghRepoId: $0) },
                isGitHubAuthenticated: authSession.state.isAuthenticated
            )
            // AppKit child window 不会自动继承 WindowGroup 的 environment；必须复用主窗口
            // 同一套注入链，否则搜索结果的详情、收藏和命令路由会在运行时丢失依赖。
            .appHostEnvironment(dependencies, homeViewModel: viewModel),
            from: window,
            reduceMotion: reduceMotion,
            onParentClose: { [searchCenterViewModel] in searchCenterViewModel.dismiss() }
        )
    }

    private func gettingStartedOverlay(anchors: [GettingStartedAnchorID: Anchor<CGRect>]) -> some View {
        GeometryReader { proxy in
            GettingStartedChecklistView(
                store: gettingStartedStore,
                isSignedIn: authSession.state.isAuthenticated,
                hasSyncedStars: gettingStartedStore.isCompleted(.syncStars),
                hasSelectedRepo: viewModel.selectedRepoID != nil,
                canSelectRepo: selectedSidebarPage == .manage && !viewModel.items.isEmpty,
                canUnstarRepo: canUnstarSelectedRepoForGettingStarted,
                canOpenRAGWorkspace: true,
                targetFrame: gettingStartedActiveAnchor(in: anchors, proxy: proxy),
                onSignIn: {
                    authSession.requestLoginSheet()
                },
                onSyncStars: {
                    guard let user = authSession.state.user else {
                        authSession.requestLoginSheet()
                        return
                    }
                    requestGettingStartedSync()
                    syncManager.performFullSync(userID: user.id, force: true, trigger: .manual)
                },
                onSelectRepo: {
                    selectFirstRepoForGettingStarted()
                },
                onAddTag: {
                    openNewTagSheetForGettingStarted()
                },
                onOpenSearch: {
                    presentSearchCenterForGettingStarted()
                },
                onOpenAI: {
                    openSelectedRepoAIForGettingStarted()
                },
                onOpenRAGWorkspace: {
                    openKnowledgeRAGWorkspaceForGettingStarted()
                },
                onOpenRepoHomepage: {
                    openRepoHomepageForGettingStarted()
                },
                onAddRepoToLibrary: {
                    addRepoToLibraryForGettingStarted()
                },
                onShareProfile: {
                    NotificationCenter.default.post(name: .gettingStartedOpenShareCardRequested, object: nil)
                },
                onUnstarRepo: {
                    unstarRepoForGettingStarted()
                }
            )
            .zIndex(80)
        }
    }

    /// 聚焦式开始使用指引只在真实主窗口可交互后运行。
    /// 当前步骤必须拿到真实控件锚点才画胶囊指引；拿不到锚点时直接不画，
    /// 避免 splash / 首启 welcome 背后的隐藏控件出现空目标高亮。
    private func gettingStartedActiveAnchor(
        in anchors: [GettingStartedAnchorID: Anchor<CGRect>],
        proxy: GeometryProxy
    ) -> CGRect? {
        guard !firstRunOnboardingActive,
              !gettingStartedStore.isDismissed,
              !gettingStartedStore.isComplete
        else {
            return nil
        }

        guard let stepID = gettingStartedActiveStepID,
              !(isDetailCoachMarkStep(stepID) && isPreparingDetailCoachMark),
              let anchorID = gettingStartedAnchorID(for: stepID),
              let anchor = anchors[anchorID]
        else {
            return nil
        }
        return proxy[anchor]
    }

    private var gettingStartedActiveStepID: GettingStartedProgressStore.StepID? {
        GettingStartedProgressStore.StepID.guideCases.first {
            !gettingStartedStore.isCompleted($0)
        }
    }

    private func gettingStartedAnchorID(for stepID: GettingStartedProgressStore.StepID) -> GettingStartedAnchorID? {
        switch stepID {
        case .signIn:
            return .signIn
        case .syncStars:
            return .syncStars
        case .selectRepo:
            return .selectRepo
        case .openRepoHomepage:
            return .repoHomepage
        case .addRepoToLibrary:
            return .addToLibrary
        case .organizeRepo:
            return .organizeRepo
        case .useSearch:
            return .search
        case .useAI:
            return .ai
        case .useRAGWorkspace:
            return .ragWorkspace
        case .shareProfile:
            return .shareProfile
        case .unstarRepo:
            return .unstarRepo
        }
    }

    /// 单独承载重置确认，避免继续增加主窗口超长 modifier 链的类型推导负担。
    private var navigationWithListPreferencesReset: some View {
        navigationWithOverlays
            .onReceive(NotificationCenter.default.publisher(for: .starcatResetListPreferencesRequested)) { _ in
                presentResetListPreferencesConfirmation()
            }
            .onChange(of: currentListPreferenceLogin) { _, _ in
                showsResetListPreferencesConfirmation = false
                listPreferencesResetLogin = nil
            }
            .onReceive(NotificationCenter.default.publisher(for: .starcatListPreferencesDidReset)) { notification in
                handleListPreferencesDidReset(notification)
            }
            .sheet(isPresented: $showsResetListPreferencesConfirmation) {
                ListPreferencesResetSheet(onConfirm: resetListPreferencesForCurrentAccount)
                    .appLocaleEnvironment()
            }
    }

    private var navigationWithSheets: AnyView {
        AnyView(navigationWithListPreferencesReset
        .sheet(isPresented: $showTagManagement, onDismiss: handleTagManagementDismissed) {
            TagManagementView(
                viewModel: tagMgmtVM,
                opensNewTagSheetOnAppear: showNewTagSheetOnTagManagementOpen
            )
                .appSheetRootEnvironment(dependencies)
        }
        .onChange(of: showReleaseTimeline) { _, isPresented in
            if isPresented { presentReleaseWorkspace() }
        }
        .sheet(item: homePaywallBinding) { context in
            ProPaywallSheet.hosted(context: context, dependencies: dependencies)
        }
        )
    }

    /// 父窗持有会话以接收打开后的深链；sheet 与仓库 Skills 使用同一套屏幕尺寸预算。
    private func presentReleaseWorkspace() {
        let workspace = ReleaseTimelineViewModel(repository: dependencies.releaseRepository) {
            _ = await dependencies.releasePoller.runNow()
        }
        workspace.locate(releaseTimelineTargetID)
        releaseTimelineTargetID = nil
        releaseWorkspace = workspace
        let controller = RepoWorkspaceWindowController.present(
            identifier: "releases", title: String.l10n("releases.timeline.title"),
            parent: mainWindowReference.window, dependencies: dependencies,
            onDismiss: {
                releaseWorkspace = nil
                showReleaseTimeline = false
            }
        ) { close in
            ReleaseTimelineView(model: workspace, onClose: close)
        }
        if controller == nil {
            releaseWorkspace = nil
            showReleaseTimeline = false
        }
    }

    private var navigationWithLifecycle: AnyView {
        navigationWithResetPresentation
    }

    /// 主菜单、状态栏及页面入口共用门禁；旧窗仍有焦点时也将动作落到主窗。
    @discardableResult
    private func openMainWorkspace(_ pane: MainWindowWorkspacePane) -> Bool {
        guard mainWorkspaceSession.open(pane, dependencies: dependencies, window: mainWindowReference.window) else {
            return false
        }
        searchCenterViewModel.dismiss()
        showsFollowGraph = false
        showsTagGraph = false
        showsStarHistory = false
        if pane == .rag { gettingStartedStore.markCompleted(.useRAGWorkspace) }
        return true
    }

    private func collapseMainWorkspace() {
        mainWorkspaceSession.collapse()
    }

    private var navigationWithStartupLifecycle: AnyView {
        AnyView(navigationWithSheets
        // HOM-47：登录后启动后台 Release 轮询；登出时停。
        // 与 SyncManager 不同：Release Poller 自调度（NSBackgroundActivityScheduler），
        // 启动一次后由系统在后台触发；这里只负责启停门控。
        //
        // 2026-06-13 dong4j 补救 A：同一时机门控「启动时自动后台预拉」(`SemanticIndexBuilder`)。
        // - 登录恢复完成（首启异步路径）/ 重新登录 → 若 `aiIndexAutoPrefetchEnabled` 开启则
        //   调 `start()` 启动顺序补 README markdown + diff 判定向量重建。
        // - 登出 / 失效 → `cancel()` 重置 builder 状态，避免给下一个用户带进度残值。
        // - 测试 host 跳过（避免 `xcodebuild test` 触发后台任务 hang testmanagerd）。
        // - `start()` 内部对 `.running` 状态幂等，多次触发不会重启已在跑的任务。
        .onChange(of: dependencies.isChangingWorkspaceAccount) { _, isChanging in
            if !isChanging { handleSettledAccountChange() }
        }
        // README 预拉是独立于 AI 向量索引的后台任务：默认开启，但用户可以在设置页关闭。
        // 开关只影响后台调度；详情页手动打开 repo 时仍走正常 SWR 加载链路。
        .onChange(of: settings.readmePrefetchEnabled) { _, newValue in
            applyReadmePrefetchSetting(newValue)
        }
        // 2026-06-13 dong4j 补救 A 配套：用户运行期切换「自动预拉」Toggle 即时生效。
        // 已登录态下勾选 Toggle → 立刻启动 Builder；取消勾选 → 立刻暂停。
        // 未登录态不动（避免误烧未来登录 user 的配额预期）。
        .onChange(of: settings.aiIndexAutoPrefetchEnabled) { _, newValue in
            guard !TestEnvironment.isRunning, authSession.state.isAuthenticated,
                  !dependencies.isChangingWorkspaceAccount else { return }
            if newValue {
                dependencies.semanticIndexBuilder.start()
            } else {
                dependencies.semanticIndexBuilder.pause()
            }
        }
        .onAppear {
            // 首帧即拉回三栏展开，避免 autosave 折叠态与后续 `.task` 纠正之间
            // 出现中栏顶区（navigationTitle + 列表顶栏）错层跳动。
            columnVisibility = .all
        }
        .task {
            await bootstrapHome()
        }
        // 冷启动恢复登录时，缓存 profile 可能先让 HomeView 查询匿名库，随后才完成
        // `_anonymous` → 用户库切换。数据库 revision 是切库完成后的确定边沿；在这里
        // 失效 Repo Pin 快照并重载，避免匿名库的空结果屏蔽用户库中的持久化 Pin。
        .task(id: dependencies.databaseScopeRevision) {
            viewModel.repoSkillStore = dependencies.repoSkillStore
            await dependencies.repoSkillStore.prepare()
            await handleDatabaseScopeChange(dependencies.databaseScopeRevision)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange))
        ) { _ in
            // 日期分组改为缓存投影后，不能再靠视图重绘偶然刷新自然日边界。
            recommendationCalendarRevision &+= 1
            historyReferenceDate = Date()
        }
        .task(id: AwesomeHistoryRequest(database: dependencies.databaseScopeRevision, window: awesomeHistoryWindow)) {
            await dependencies.awesomeStore.applyHistoryWindow(awesomeHistoryWindow)
        }
        .task(id: starredHistoryWindow) {
            await viewModel.applyStarredHistoryWindow(starredHistoryWindow)
        }
        .task(id: recommendationProjectionIdentity) {
            guard let identity = recommendationProjectionIdentity, !Task.isCancelled else { return }
            let store = dependencies.dailyRecommendationStore
            let scope = "\(store.accountID.map(String.init) ?? "anonymous")|\(dependencies.databaseScopeRevision)"
            recommendationHistoryModel.activate(scope: scope)
            guard identity == recommendationProjectionIdentity else { return }
            await recommendationHistoryModel.rebuild(
                entries: store.historyEntries,
                starredIDs: dependencies.starredRegistry.ids,
                historyPreference: recommendationHistoryPreference,
                isCurrent: { identity == recommendationProjectionIdentity }
            )
        }
        .onChange(of: dependencies.repoSkillStore.revision) { _, _ in viewModel.skillEvidenceDidChange() }
        .onChange(of: viewModel.effectiveGlobalFilterState.skillFilter) { _, filter in
            if filter == .any { dependencies.repoSkillStore.stopBackgroundScan() }
        }
        .task(id: "\(dependencies.databaseScopeRevision)-\(selectedSidebarPage)-\(viewModel.selection)-\(viewModel.effectiveGlobalFilterState)-\(viewModel.searchSubmissionID)-\(viewModel.itemsRevision)") {
            guard selectedSidebarPage == .manage, viewModel.effectiveGlobalFilterState.skillFilter != .any else { return }
            do {
                let candidates = try await viewModel.skillScanCandidates()
                try Task.checkCancellation()
                dependencies.repoSkillStore.enqueue(
                    candidates,
                    scope: "manage-\(viewModel.selection)-\(viewModel.effectiveGlobalFilterState)-\(viewModel.searchSubmissionID)"
                )
            } catch {
                if !Task.isCancelled {
                    AppLog.network.warning("Skill candidate query failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        // 知识库入库/移出事件必须挂在 HomeView：空库时空态没有 List，原先挂在
        // RepoListView.List 上会导致 Sidebar「知识库」计数与列表都不能实时刷新。
        .task {
            await viewModel.observeRepoLibraryStateChanges()
        }
        .task {
            await viewModel.observeSmartCollectionChanges()
        }
        .task {
            await observeReleaseSubscriptionChanges()
        }
        // selection 变化 → 重新加载列表
        .task(id: viewModel.selection) {
            await reloadManageSelectionIfNeeded()
        }
        // 搜索框按 Return / 清空后才提交搜索；普通 FTS5 与 AI 语义搜索都不再逐字符实时查询。
        .task(id: viewModel.searchSubmissionID) {
            await reloadManageSearchIfNeeded()
        }
        // 搜索模式变化只更新持久化偏好，不立刻发起查询；用户按 Return 后才用新模式搜索。
        .task(id: viewModel.smartSearchMode) {
            syncSmartSearchModeToSettings()
        }
        // 同步完成 → 仅当本轮真的写入了 repo 行时才 forceRefresh 列表。
        // 304 早退 / performFullSyncIfStale 跳过等路径 lastRunWroteRepos=false，避免无谓 DB 重查。
        .task(id: syncManager.state) {
            await reloadAfterSyncIfNeeded()
        }
        // 后台分组快照/授权回写落盘后只读本地，不能再次触发远端 Lists 同步形成反馈环。
        .onChange(of: dependencies.githubStarListSyncService.snapshotRevision) { _, _ in
            Task { @MainActor in
                guard authSession.state.user?.id == dependencies.database.currentUserId else { return }
                await viewModel.refreshGitHubStarListData(reloadCurrentList: true)
            }
        }
        // R-07（2026-06-15）：SyncManager 写完第一页后立即刷一次列表，让首次登录 1~2s 内看到前 20 条。
        //
        // 与上方 `.task(id: syncManager.state)` 的 `.completed` 分支协作：
        // - 此处 = 边沿"首页就绪" → 第一页 ~100 条立即上屏（HomeViewModel 客户端分页只渲染前 20 条）
        // - state == .completed = 收尾"全集就绪" → reloadItems(forceRefresh: true) 走 SWR 数据变化
        //   路径，applyView(resetPage: false) 保用户滚动位置，1800 全集对 items 切片影响通常为 0
        //
        // 304 早退 / 失败 / page 1 dtos 空都不会让 firstPageWrittenAt 翻边沿（详见 SyncManager.swift）。
        // guard isAuthenticated 防御：理论上 SyncManager 不会在未登录态跑，但加一手避免账号切换瞬间误触。
        .onChange(of: syncManager.firstPageWrittenAt) { _, newValue in
            handleFirstPageWrittenChange(newValue)
        }
        // HOM-126：把同步状态变化转发给 AutoTidyScheduler，让它做"同步完成 → 自动整理"
        // 边沿触发判定。scheduler 内部会先 guard `autoTidySettings.triggerOnSync`，
        // 用户关掉同步触发后这里仍调用但 scheduler no-op，避免 view 端再加 guard。
        // 用 .onChange 而非 .task(id:)：.task 会在 view 重建时也跑一次 if-completed
        // 分支，造成"切窗口/重进 HomeView 触发 N 次自动整理"。.onChange 只在
        // syncManager.state 真正变化的边沿触发。
        .onChange(of: syncManager.state) { _, newState in
            if case .syncing = newState {
                dependencies.externalStarInbox.handleSyncStarted()
            }
            dependencies.autoTidyScheduler.notifySyncStateChanged(newState)
        }
        // HOM-126：用户在 Settings 切换「定时」/触发开关后，让 scheduler 重新装载
        // 定时器与监听。settings.autoTidySettings 是结构体，赋值替换即触发 .onChange。
        .onChange(of: settings.autoTidySettings) { _, _ in
            dependencies.autoTidyScheduler.reconfigure()
        }
        .onChange(of: settings.githubStarListAutoGroupingSettings.scheduleConfiguration) { _, _ in
            dependencies.autoTidyScheduler.reconfigure()
        }
        )
    }

    private var navigationWithReadmeLifecycle: AnyView {
        AnyView(navigationWithStartupLifecycle
        // 选中 repo 变化（含 nil）→ 驱动 README 加载 / 重置
        // 监听 selectedRepoID（Int64?）而非 selectedRepo（Repo? 派生）：
        // - Int64 是 value type，equality 100% 确定
        // - readmeVM 在 HomeView 已构造完成，不存在"@State 异步赋值"竞态
        // - 即便 RepoDetailView 因 nil 走 emptyState 被销毁，本 onChange 仍稳定触发
        .onChange(of: viewModel.selectedRepoID) { _, newID in
            if newID != nil {
                gettingStartedStore.markCompleted(.selectRepo)
            }
            handleSelectedRepoIDChange(newID)
        }
        // Trending repo 选中变化 → 驱动 Trending README 加载
        .onChange(of: selectedTrendingRepoID) { _, newID in
            handleTrendingRepoIDChange(newID)
        }
        // README 与翻译状态由当前 `ReadmeStateView` 单点绑定。不要在 HomeView 再监听
        // 同一份状态，否则每次切卡片都会重复 prepare 和磁盘缓存查询。
        )
    }

    private var navigationWithRoutingLifecycle: AnyView {
        AnyView(navigationWithReadmeLifecycle
        // 数值身份可以直接从 A 变成 B。登录流程的中间态与头像刷新不触发路由。
        .onChange(of: authSession.state.user?.id) { _, newID in
            if newID != nil {
                gettingStartedStore.markCompleted(.signIn)
            }
            handleSettledAccountChange()
        }
        .onAppear {
            syncGettingStartedProgressFromCurrentState()
            prepareDetailCoachMarkIfNeeded(for: gettingStartedActiveStepID)
            registerMainWindowCommandActions()
        }
        .onDisappear {
            hasRestoredInitialNavigation = false
            commandRouter.unregisterMainWindowActions(ownerID: commandRouterOwnerID)
        }
        .onChange(of: settings.globalSearchShortcut) { _, _ in
            registerMainWindowCommandActions()
        }
        .onChange(of: dependencies.mainWindowNavigationDispatcher.pendingRequest) { _, _ in
            consumePendingMainWindowNavigation()
        }
        .onChange(of: dependencies.databaseScopeRevision) { _, _ in
            consumePendingMainWindowNavigation()
        }
        .onChange(of: mainWindowReference.window != nil) { _, _ in
            consumePendingMainWindowNavigation()
        }
        .onChange(of: gettingStartedActiveStepID) { _, newStepID in
            prepareDetailCoachMarkIfNeeded(for: newStepID)
        }
        .onChange(of: viewModel.selectedRepoID) { _, _ in
            prepareDetailCoachMarkIfNeeded(for: gettingStartedActiveStepID)
        }
        .onChange(of: showTagManagement) { _, isPresented in
            guard isPresented else { return }
            gettingStartedStore.markCompleted(.organizeRepo)
        }
        // Manage 页分类变化 → 持久化为"上次分类"，供下次启动恢复。
        // 仅在 Manage 页且非 Trending 时记录，避免把 Trending 写成 Manage 分类。
        .onChange(of: viewModel.selection) { _, newSelection in
            handleManageSelectionChange(newSelection)
        }
        .onChange(of: viewModel.totalCount) { _, _ in
            syncGettingStartedProgressFromCurrentState()
        }
        .onChange(of: settings.smartSearchMode) { _, newMode in
            if viewModel.smartSearchMode != newMode {
                viewModel.smartSearchMode = newMode
            }
        }
        // HOM-197（2026-06-13 dong4j）：用户在 Settings 拖「搜索结果过滤阈值」滑杆时
        // 即时 re-filter 当前语义搜索结果。
        //
        // 设计取舍：监听 settings 的字段而非把 viewModel 直接绑 settings——
        // 与现有 sortOption / hideArchived / hideForks / statusFilter 同款"settings ↔ vm
        // 单向 mirror"模式，让 viewModel 在单测 / Preview 场景里能完全独立于 AppSettings。
        // viewModel 的 didSet 自动触发 applyView()，纯本地 filter 不调 embedding API。
        .onChange(of: settings.aiSemanticSearchScoreThreshold) { _, newValue in
            if viewModel.semanticScoreThreshold != newValue {
                viewModel.semanticScoreThreshold = newValue
            }
        }
        // 感兴趣语言变化 → 左侧语言分类重分组 + `.other` 过滤结果刷新（viewModel.didSet 处理）。
        .onChange(of: settings.interestedLanguages) { _, newValue in
            if viewModel.interestedLanguages != newValue {
                viewModel.interestedLanguages = newValue
            }
        }
        // Manage ↔ Trending 切换时，记住各自的上次选择，切换回来时恢复
        .onChange(of: selectedSidebarPage) { oldPage, newPage in
            commandRouter.activate(.list)
            handleSidebarPageChange(oldPage: oldPage, newPage: newPage)
        }
        )
    }

    private var navigationWithNotificationLifecycle: AnyView {
        AnyView(navigationWithRoutingLifecycle
        .onReceive(NotificationCenter.default.publisher(for: FirstRunOnboardingPreferences.browseTrendingNotification)) { _ in
            openTrendingFromFirstRunOnboarding()
        }
        .onReceive(NotificationCenter.default.publisher(for: FirstRunOnboardingPreferences.debugReplayNotification)) { _ in
            gettingStartedStore.reset()
            syncGettingStartedProgressFromCurrentState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidOrganizeRepo)) { _ in
            gettingStartedStore.markCompleted(.organizeRepo)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidRequestSync)) { _ in
            requestGettingStartedSync()
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidUseSearch)) { _ in
            gettingStartedStore.markCompleted(.useSearch)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidOpenAI)) { _ in
            gettingStartedStore.markCompleted(.useAI)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidOpenRAGWorkspace)) { _ in
            gettingStartedStore.markCompleted(.useRAGWorkspace)
        }
        .onReceive(NotificationCenter.default.publisher(for: .starcatWorkspaceRequiresProPaywall)) { note in
            // Smart Collections 等子视图通过 AppKit 窗口入口请求付费墙；只有主窗口持有
            // `ProPaywallSheet` 的 presentation state，故在这里统一接住并展示。
            guard let feature = note.object as? ProFeature else { return }
            paywallContext = ProPaywallContext(feature: feature)
        }
        .onReceive(NotificationCenter.default.publisher(for: .starcatWorkspaceRequiresChatModel)) { note in
            // AppKit 工作台控制器不持有 SwiftUI presentation state；所有入口统一回到
            // 主窗口展示提示，确保 toolbar、智能集合和 Getting Started 行为一致。
            guard let workspace = note.object as? AIWorkspaceKind else { return }
            chatModelRequiredWorkspace = workspace
            showsChatModelRequiredAlert = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidOpenRepoHomepage)) { _ in
            gettingStartedStore.markCompleted(.openRepoHomepage)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidAddRepoToLibrary)) { _ in
            gettingStartedStore.markCompleted(.addRepoToLibrary)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidShareProfile)) { _ in
            gettingStartedStore.markCompleted(.shareProfile)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gettingStartedDidUnstarRepo)) { _ in
            gettingStartedStore.markCompleted(.unstarRepo)
        }
        .onReceive(NotificationCenter.default.publisher(for: .starcatOpenGitHubNotification)) { note in
            guard let threadId = note.userInfo?["threadId"] as? String else { return }
            openGitHubNotification(threadId: threadId)
        }
        .onReceive(NotificationCenter.default.publisher(for: .repoAccessDidChange)) { note in
            guard let repoID = note.userInfo?["repoId"] as? Int64 else { return }
            Task {
                let wasUnavailable = viewModel.selectedRepo?.id == repoID && viewModel.selectedRepo?.accessState == .unavailable
                await viewModel.refreshRepositoryAccess(repoID: repoID)
                if wasUnavailable, selectedSidebarPage == .manage, let current = viewModel.selectedRepo,
                   current.id == repoID, current.accessState == .accessible {
                    readmeVM.reload(repo: current, isLoggedIn: authSession.state.isAuthenticated)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .starcatRevealRepoInManage)) { note in
            guard let repoId = note.userInfo?["repoId"] as? Int64 else { return }
            Task { await revealRepoInManage(repoId: repoId) }
        }
        )
    }

    private var navigationWithPreferenceLifecycle: AnyView {
        AnyView(navigationWithNotificationLifecycle
        .onChange(of: selectedActivityCategory) { _, newCategory in
            commandRouter.activate(.list)
            handleActivityCategoryChange(newCategory)
        }
        .onChange(of: selectedExploreMode) { _, mode in
            reconcileExploreCatalogPreferences()
            commandRouter.activate(.list)
            persistListPreference(mode.rawValue, key: ListPreferenceKey.exploreMode)
            restoreExploreLanguagePreference(for: mode)
        }
        .onChange(of: settings.exploreCatalogPreferences, initial: true) { _, _ in
            reconcileExploreCatalogPreferences()
            reconcileDailyRadarPreferences()
        }
        .onChange(of: dependencies.linuxDoStore.selectedSource) { _, _ in
            reconcileExploreCatalogPreferences()
        }
        .onChange(of: selectedTrendingLanguage) { _, language in
            persistListPreference(language.rawValue, key: ListPreferenceKey.trendingLanguage)
        }
        .onChange(of: selectedDiscoveryLanguage) { _, language in
            guard selectedExploreMode == .popular || selectedExploreMode == .newReleases else { return }
            persistListPreference(language, key: ListPreferenceKey.discoveryLanguage(selectedExploreMode))
        }
        .onChange(of: selectedWeeklyLanguage) { _, language in
            persistListPreference(language, key: ListPreferenceKey.weeklyLanguage)
        }
        )
    }

    private var navigationWithResetPresentation: AnyView {
        AnyView(navigationWithPreferenceLifecycle
        .alert("workspace.chatModelRequired.title", isPresented: $showsChatModelRequiredAlert) {
            Button("workspace.chatModelRequired.openSettings") {
                openChatModelSettings()
            }
            Button("general.cancel", role: .cancel) {}
        } message: {
            Text(String.l10n(chatModelRequiredWorkspace.chatModelRequiredMessageKey))
        }
        .alert(
            "repo.share.open.error.title",
            isPresented: Binding(
                get: { repositoryDeepLinkErrorMessage != nil },
                set: { if !$0 { repositoryDeepLinkErrorMessage = nil } }
            )
        ) {
            Button("general.ok", role: .cancel) {}
        } message: {
            Text(repositoryDeepLinkErrorMessage ?? "")
        }
        .toast(
            message: $listPreferenceResetToast,
            icon: "arrow.counterclockwise",
            bottomPadding: 24
        )
        .toast(
            message: $batchAISelectionNotice,
            icon: "tag",
            bottomPadding: 24
        )
        )
    }

    /// 打开唯一的设置窗口并精确定位到「模型配置 → 对话」。
    private func openChatModelSettings() {
        AppDelegate.openSettingsWindow(target: "ai.chat")
    }

    /// 开始使用清单既要响应用户动作，也要吸收当前 App 状态。
    /// 否则用户已登录 / 已同步 / 已选仓库后再显示面板时，`onChange` 不会回放历史状态。
    private func syncGettingStartedProgressFromCurrentState() {
        if authSession.state.isAuthenticated {
            gettingStartedStore.markCompleted(.signIn)
        }
        if viewModel.selectedRepoID != nil {
            gettingStartedStore.markCompleted(.selectRepo)
        }
    }

    /// 只记录「用户主动点了同步入口」本身，后台自动同步不能替用户把第二步勾掉。
    private func requestGettingStartedSync() {
        gettingStartedStore.markCompleted(.syncStars)
    }

    /// 搜索指引以“用户打开搜索入口”为通过条件；真实搜索提交路径仍会发同一完成事件。
    private func presentSearchCenterForGettingStarted(scope: SearchScope? = nil) {
        searchCenterViewModel.present(scope: scope)
        NotificationCenter.default.post(name: .gettingStartedDidUseSearch, object: nil)
    }

    /// 详情页指引依赖顶部 Hero / 本地信息区的稳定位置。进入这些步骤时先请求 README 回顶，
    /// 等 WebView 平滑滚动带动 Hero 展开后再绘制胶囊，避免锚点落在折叠态旧位置。
    private func prepareDetailCoachMarkIfNeeded(for stepID: GettingStartedProgressStore.StepID?) {
        guard let stepID, isDetailCoachMarkStep(stepID) else {
            isPreparingDetailCoachMark = false
            preparedDetailCoachMarkStepID = nil
            preparedDetailCoachMarkRepoID = nil
            return
        }
        guard let repoID = viewModel.selectedRepoID else {
            isPreparingDetailCoachMark = false
            preparedDetailCoachMarkStepID = nil
            preparedDetailCoachMarkRepoID = nil
            return
        }
        guard preparedDetailCoachMarkStepID != stepID || preparedDetailCoachMarkRepoID != repoID else { return }

        preparedDetailCoachMarkStepID = stepID
        preparedDetailCoachMarkRepoID = repoID
        isPreparingDetailCoachMark = true
        NotificationCenter.default.post(name: .repoDetailScrollToTopRequested, object: nil)

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard preparedDetailCoachMarkStepID == stepID,
                  preparedDetailCoachMarkRepoID == repoID
            else { return }
            isPreparingDetailCoachMark = false
        }
    }

    private func isDetailCoachMarkStep(_ stepID: GettingStartedProgressStore.StepID) -> Bool {
        switch stepID {
        case .selectRepo, .openRepoHomepage, .addRepoToLibrary, .organizeRepo, .useAI, .unstarRepo:
            return true
        case .signIn, .syncStars, .useSearch, .useRAGWorkspace, .shareProfile:
            return false
        }
    }

    private var canUnstarSelectedRepoForGettingStarted: Bool {
        guard let repo = viewModel.selectedRepo else { return false }
        return repo.isStarred || dependencies.starredRegistry.contains(ghRepoId: repo.id)
    }

    /// 本地结果回到 Manage 并复用现有列表加载流程，确保列表与详情状态仍由
    /// HomeViewModel 单一维护；网页资料直接交给系统浏览器。
    ///
    /// 语义（dong4j 2026-06-13 选定方案 B "导航到 repo"）：
    /// - **不**回填工具栏搜索框（避免 `owner/name` 被 FTS5 短语搜索 → 命中 0 的 bug；
    ///   见 `RepoRepository.searchFTS` / `DatabaseMigrationsV1.createReposFTS`，
    ///   `repos_fts` 只索引 `name/description/language/topics`，没 owner / full_name，
    ///   且 `unicode61` tokenizer 默认把 `/` 当分隔符）；
    /// - 主动**清空**当前搜索词，让列表回到 "全部 Stars" 全量视图；
    /// - 切到 `allStars` 让目标 repo 必在列表中；
    /// - 强制 reload 后写 `selectedRepoID`，由 RepoListView 的 ScrollViewReader 滚到目标行。
    ///
    /// 关键约束：`submitSearch("")` 必须**先于** `reloadItems` 调用，否则 reloadItems
    /// 会先用旧 searchQuery（即用户上次输入的关键词）拉一遍数据，再被清空触发第二次
    /// 拉取，列表会闪烁。
    private func openSearchCandidate(_ candidate: SearchCandidate) {
        switch candidate {
        case .repository(let candidate):
            guard let repo = candidate.localRepo else {
                openSearchRepositoryURL(candidate)
                return
            }
            searchCenterViewModel.dismiss()
            // Search Center 与 Companion 必须共用同一条外部仓库导航链路：先钉住详情，
            // 再刷新和翻页，避免自动首选或当前筛选让目标仓库在点击后消失。
            openCompanionRepository(repo)
        case .reference(let reference):
            NSWorkspace.shared.open(reference.originalURL)
        }
    }

    private func openSearchRepositoryURL(_ candidate: RepositoryCandidate) {
        guard let url = URL(string: "https://github.com/\(candidate.identity.owner)/\(candidate.identity.name)") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Search Center、Browser Plugin 和侧栏后台任务共用的本地仓库跳转入口。
    /// Browser Plugin 的 “Open in Starcat” 只对本地已 starred repo 开放。
    /// 这里统一切到 Manage / All Stars，清空搜索，强制 reload 后选中目标 repo，
    /// 让中栏定位和右栏详情都由 HomeViewModel 单一维护：
    /// - 目标已在已加载列表内 → 滚动定位到对应行；
    /// - 目标尚未加载（数据量大时）→ 不加载前缀，临时置顶到列表顶部；
    /// - `pinInList == false` 的非本地项目（transient repo）→ 只选中，不进列表。
    ///
    /// 侧栏后台摘要任务也会走这里。关键点：
    /// 1. 立刻写 `externalSelectedRepo`，避免切到 All Stars 后「自动打开第一条」
    ///    抢选中，导致详情停在别的仓、开面板通知被丢弃。
    /// 2. reload + 定位完成后再发开面板通知，并略微延迟，等
    ///    `RepoAIFloatingOverlay` 按新 `repo.id` 挂载完成。
    private func openCompanionRepository(
        _ repo: Repo,
        generateSummary: Bool = false,
        openSummaryPanel: Bool = false,
        aiPanelSource: String? = nil,
        pinInList: Bool = true
    ) {
        selectedSidebarPage = .manage
        viewModel.selection = .allStars
        viewModel.submitSearch("")
        // 先钉住目标仓详情，挡住 applyManageDetailSelectionPolicy 选中第一条。
        viewModel.externalSelectedRepo = repo
        viewModel.selectedRepoID = repo.id
        // 尽早挂起展开请求：目标 overlay 一挂载就能在 onAppear 消费，不必等 reload。
        if openSummaryPanel {
            viewModel.pendingInlineAIPresentationRepoID = repo.id
        }

        Task {
            await viewModel.reloadItems(forceRefresh: true, reason: .externalMutation)
            if pinInList, viewModel.items.contains(where: { $0.id == repo.id }) {
                // 目标已在已加载列表内：滚动定位到对应行（数据量小，scrollTo 可靠）。
                viewModel.selectedRepoID = repo.id
                viewModel.requestSelectedRepoScroll()
            } else if pinInList {
                // 目标尚未加载（数据量大时常见）：不再把目标页之前的前缀全量加载，
                // 直接把该 repo 临时置顶到列表顶部定位。
                viewModel.pinTemporaryRepo(repo)
                viewModel.selectedRepoID = repo.id
                // 置顶后详情数据源改由 temporaryPinnedRepo 提供；清掉 external 避免它
                // 长期霸占 selectedRepo（否则用户再点列表其他卡片，详情仍停留在置顶仓）。
                viewModel.externalSelectedRepo = nil
                // 置顶卡片位于列表最顶部：发出滚动请求，让列表滚回顶部显示它。
                viewModel.requestSelectedRepoScroll()
            } else {
                // 非本地项目（如 Universal Link 未命中的 transient repo）：只选中，不进列表。
                viewModel.selectedRepoID = repo.id
            }
            // 列表已能解析该 id 时，交还给 filteredSorted 真源，避免外部选中残留。
            if viewModel.filteredSorted.contains(where: { $0.id == repo.id }) {
                viewModel.externalSelectedRepo = nil
            }

            guard generateSummary || openSummaryPanel else { return }
            NotificationCenter.default.post(name: .gettingStartedDidOpenAI, object: nil)
            dependencies.telemetryManager.track(.aiPanelOpened, properties: [
                .source: .string(
                    generateSummary ? "browser-plugin" : (aiPanelSource ?? "sidebar-background-task")
                )
            ])
            let repoID = repo.id
            if generateSummary {
                // 生成路径仍走通知：需携带 autoGenerate 意图给现有 handleExternalSummaryRequest。
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                NotificationCenter.default.post(
                    name: .repoAIInlineGenerateSummaryRequested,
                    object: nil,
                    userInfo: ["repoId": repoID]
                )
            } else if viewModel.pendingInlineAIPresentationRepoID != repoID {
                // 若 onAppear 已消费过则不必再写；否则 reload 后补一次，覆盖换仓竞态。
                viewModel.pendingInlineAIPresentationRepoID = repoID
            }
        }
    }

    /// 首次引导的「先逛 Trending」选择只负责路由，不触发登录 / 同步副作用。
    ///
    /// 未登录首启时底层本来就停在 Trending；这个入口主要覆盖 Debug 重看引导、
    /// 或已登录用户首次看到新版引导后明确选择先浏览热门项目的场景。
    private func openTrendingFromFirstRunOnboarding() {
        guard selectedSidebarPage != .trending else { return }
        selectedSidebarPage = .trending
    }

    private func copySearchRepositoryURL(_ candidate: RepositoryCandidate) {
        let value = "https://github.com/\(candidate.identity.owner)/\(candidate.identity.name)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func openSearchRepositoryAI(_ repo: Repo) {
        searchCenterViewModel.dismiss()
        // Search Center 可能指向尚未渲染的 repo，必须先走统一详情导航；目标 overlay
        // 挂载后再消费 pending 请求，不能直接打开附属独立窗口。
        openCompanionRepository(
            repo,
            openSummaryPanel: true,
            aiPanelSource: "search"
        )
    }

    /// 把主窗口级动作登记到应用路由。Settings 独立 Scene 会复用这些动作，
    /// 因此用户在设置页查看快捷键时可直接验证，不会因 key window 切换而失效。
    private func registerMainWindowCommandActions() {
        commandRouter.registerMainWindowActions(
            ownerID: commandRouterOwnerID,
            globalSearchShortcut: settings.globalSearchShortcut,
            openGlobalSearch: { presentSearchCenterForGettingStarted() },
            openKnowledgeRAGWorkspace: { openKnowledgeRAGWorkspaceForGettingStarted() },
            showDailyRecommendations: { showsDailyRecommendations = true }
        )
    }

    /// 开始使用清单里的「选择仓库」只做最小导航：切回 Manage，并选中当前页第一条。
    /// 不强制刷新列表，避免用户已经在某个过滤条件下浏览时被突兀打断。
    private func selectFirstRepoForGettingStarted() {
        if selectedSidebarPage != .manage {
            selectedSidebarPage = .manage
        }
        if viewModel.selection.isTrending {
            viewModel.selection = savedManageSelection
        }
        guard viewModel.selectedRepoID == nil, let first = viewModel.items.first else { return }
        viewModel.selectedRepoID = first.id
        viewModel.requestSelectedRepoScroll()
    }

    /// 开始使用清单里的“添加标签”复用左侧 Tags 的管理入口，并直接弹出新建标签 sheet。
    private func openNewTagSheetForGettingStarted() {
        if selectedSidebarPage != .manage {
            selectedSidebarPage = .manage
        }
        showNewTagSheetOnTagManagementOpen = true
        showTagManagement = true
    }

    /// 开始使用清单里的 AI 入口必须走详情页底部横条。
    /// 与搜索、快捷键入口一致，先落到详情页底部面板；只有用户随后主动点击
    /// “在独立窗口中打开”时，才切换到附属独立窗口。
    private func openSelectedRepoAIForGettingStarted() {
        guard let repo = viewModel.selectedRepo else {
            selectFirstRepoForGettingStarted()
            return
        }
        NotificationCenter.default.post(name: .gettingStartedDidOpenAI, object: nil)
        dependencies.telemetryManager.track(
            .aiPanelOpened,
            properties: [.source: .string("getting-started")]
        )
        NotificationCenter.default.post(
            name: .repoAIInlineGenerateSummaryRequested,
            object: nil,
            userInfo: ["repoId": repo.id]
        )
    }

    private func openKnowledgeRAGWorkspaceForGettingStarted() {
        if openMainWorkspace(.rag) {
            NotificationCenter.default.post(name: .gettingStartedDidOpenRAGWorkspace, object: nil)
        }
    }

    private func openRepoHomepageForGettingStarted() {
        guard let repo = viewModel.selectedRepo else {
            selectFirstRepoForGettingStarted()
            return
        }
        if let url = RepoExternalLinks.repo(repo) {
            NotificationCenter.default.post(name: .gettingStartedDidOpenRepoHomepage, object: nil)
            NSWorkspace.shared.open(url)
        }
    }

    private func addRepoToLibraryForGettingStarted() {
        guard authSession.state.isAuthenticated else {
            authSession.requestLoginSheet()
            return
        }
        guard let repo = viewModel.selectedRepo else {
            selectFirstRepoForGettingStarted()
            return
        }
        guard repo.id > 0 else { return }
        Task { @MainActor in
            do {
                _ = try await dependencies.repoRepository.upsertRepoMetadataForLibrary(repo: repo, syncedAt: Date())
                try await dependencies.repoNoteRepository.updateLibraryState(repoId: repo.id, state: .inLibrary)
                viewModel.applyLibraryStateChange(repoId: repo.id, state: .inLibrary)
                await viewModel.refreshSidebar()
                await viewModel.reloadItems(forceRefresh: true)
                NotificationCenter.default.post(name: .gettingStartedDidAddRepoToLibrary, object: nil)
            } catch {
                AppLog.database.error("Getting Started add library failed repo=\(repo.fullName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func unstarRepoForGettingStarted() {
        guard authSession.state.isAuthenticated else {
            authSession.requestLoginSheet()
            return
        }
        guard let repo = viewModel.selectedRepo else {
            selectFirstRepoForGettingStarted()
            return
        }
        guard repo.isStarred || dependencies.starredRegistry.contains(ghRepoId: repo.id) else { return }
        Task { @MainActor in
            do {
                try await dependencies.starActionService.toggle(repo: repo)
                await viewModel.refreshAfterExternalStarChange()
                NotificationCenter.default.post(name: .gettingStartedDidUnstarRepo, object: nil)
                routeToUndoStarForGettingStarted()
            } catch {
                AppLog.sync.error("Getting Started unstar failed repo=\(repo.fullName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 仅用于 Getting Started 的教学闭环：用户通过指引取消 Star 后，马上带到可恢复入口。
    /// 普通详情页 Star 按钮仍保持原地操作，不强制跳转。
    private func routeToUndoStarForGettingStarted() {
        undoStarAutoSelectRequestID += 1
        savedActivityCategory = .undoStar
        if selectedSidebarPage == .activity {
            selectedActivityCategory = .undoStar
        } else {
            selectedSidebarPage = .activity
        }
    }

    private func openGitHubNotification(threadId: String? = nil) {
        if let threadId {
            dependencies.githubNotificationInboxService.pendingOpenThreadId = threadId
        }
        savedActivityCategory = .notification
        if selectedSidebarPage == .activity {
            selectedActivityCategory = .notification
        } else {
            selectedSidebarPage = .activity
        }
        AppDelegate.activateMainWindowIfPossible()
    }

    private func revealRepoInManage(repoId: Int64) async {
        guard let repo = try? await dependencies.repoRepository.findById(repoId) else { return }
        openCompanionRepository(repo)
    }

    private func toggleSearchRepositoryStar(_ repo: Repo) async throws -> Bool {
        try await dependencies.starActionService.toggle(repo: repo)
        await viewModel.refreshAfterExternalStarChange()
        applyManageDetailSelectionPolicy()
        return dependencies.starredRegistry.contains(ghRepoId: repo.id)
    }

    private var sidebarColumn: some View {
        SidebarView(
            tagsExpanded: $tagsExpanded,
            selectedPage: $selectedSidebarPage,
            selectedExploreMode: $selectedExploreMode,
            selectedTrendingLanguage: $selectedTrendingLanguage,
            selectedDiscoveryLanguage: $selectedDiscoveryLanguage,
            selectedDiscoveryTopic: $selectedDiscoveryTopic,
            selectedDiscoveryPlatform: $selectedDiscoveryPlatform,
            selectedWeeklyLanguage: $selectedWeeklyLanguage,
            selectedActivityCategory: $selectedActivityCategory,
            selectedInsightsTopic: $selectedInsightsTopic,
            showTagManagement: $showTagManagement,
            showReleaseTimeline: $showReleaseTimeline,
            showGitHubStarListAIGroupingSheet: $showGitHubStarListAIGroupingSheet,
            onSelectRootPage: selectSidebarRootPage,
            onShowBatchAIPanel: {
                presentBatchAIProgress()
            },
            onOpenSummaryTask: { repo in
                openCompanionRepository(repo, openSummaryPanel: true)
            },
            // 2026-06-02 21:38：透传给 SidebarHeaderView 让头像背景的语言色在 Trending 页也能联动
            currentTrendingRepo: selectedTrendingRepo,
            // 2026-06-05：Activity 页没有统一 Repo 模型，直接透传 ActivityItem 收口后的 accent 色。
            // 2026-06-11 D-29：weekly 分类没有 selectedActivityItem，单独走 weekly project 语言色派生路径,
            // 让 sidebar 头像背景在 weekly 内切换 project 时也能跟着 GitHub 语言色联动,
            // 与 manage / trending / activity-repo-backed 三家行为同构(详见 derivedActivityTintColor doc)。
            currentActivityTintColor: derivedActivityTintColor,
            dailyRadarPreviewPresentation: dailyRadarPreviewPresentation,
            dailyRadarModel: dailyRadarModel,
            dailyRadarHistoryBounds: dailyRadarHistoryBounds,
            starredHistoryWindow: starredHistoryWindow,
            xProjectsHistoryWindow: xProjectsHistoryWindow,
            linuxDoHistoryWindow: linuxDoHistoryWindow,
            recommendationHistoryModel: recommendationHistoryModel,
            xProjectsListModel: xProjectsListModel,
            newFeatureBadgeStore: newFeatureBadgeStore,
            onOpenTagGraph: {
                showsDailyRadarPreview = false
                showsTagGraph = true
            },
            onOpenFollowGraph: { relation in
                followGraphRelation = relation
                showsDailyRadarPreview = false
                showsFollowGraph = true
            },
            onOpenStarHistory: {
                guard let user = authSession.state.user, dependencies.database.currentUserId == user.id else { return }
                showsDailyRadarPreview = false
                showsStarHistory = true
            }
        )
        .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 320)
    }

    @ViewBuilder
    private var contentColumn: some View {
        ZStack(alignment: .topLeading) {
            // 保留 toolbar contributions 与原内容，避免标题栏收缩，也为面板淡入淡出
            // 提供视觉承接；覆盖期间隔离鼠标、快捷键和辅助功能焦点。
            contentColumnBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .disabled(isContentWorkspacePresented)
                .allowsHitTesting(!isContentWorkspacePresented)
                .accessibilityHidden(isContentWorkspacePresented)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: selectedSidebarPage)
        .navigationSplitViewColumnWidth(min: 420, ideal: 420, max: 520)
    }

    private var contentColumnBody: some View {
        RepoListView(
            trendingRepository: trendingRepository,
            githubAPIClient: githubAPIClient,
            selectedPage: selectedSidebarPage,
            recommendationHistoryModel: recommendationHistoryModel,
            onShowDailyRecommendations: { showsDailyRecommendations = true },
            starredHistoryWindow: starredHistoryWindow,
            xProjectsHistoryWindow: xProjectsHistoryWindow,
            linuxDoHistoryWindow: linuxDoHistoryWindow,
            selectedExploreMode: $selectedExploreMode,
            selectedTrendingLanguage: $selectedTrendingLanguage,
            selectedTrendingRepoID: $selectedTrendingRepoID,
            selectedTrendingRepo: $selectedTrendingRepo,
            selectedDiscoveryLanguage: $selectedDiscoveryLanguage,
            selectedDiscoveryTopic: $selectedDiscoveryTopic,
            selectedDiscoveryPlatform: $selectedDiscoveryPlatform,
            selectedDiscoveryRepoID: $selectedDiscoveryRepoID,
            selectedDiscoveryRepo: $selectedDiscoveryRepo,
            xProjectsListModel: xProjectsListModel,
            selectedWeeklyLanguage: $selectedWeeklyLanguage,
            selectedActivityCategory: $selectedActivityCategory,
            selectedActivityItem: $selectedActivityItem,
            undoStarAutoSelectRequestID: undoStarAutoSelectRequestID,
            onStartBatchAI: {
                requestBatchAIOptions(scope: .allUntagged)
            },
            onStartSelectedBatchAI: { repositories in
                Task {
                    await requestSelectedBatchAIOptions(repositories: repositories)
                }
            },
            onStartSelectedGitHubStarListAIGrouping: { repositories in
                startSelectedGitHubStarListAIGrouping(repositories: repositories)
            },
            onShowBatchAIPanel: {
                presentBatchAIProgress()
            },
            onStartGitHubStarListAIGrouping: {
                startGitHubStarListAIGrouping()
            },
            onOpenSearchCenter: { scope in
                presentSearchCenterForGettingStarted(scope: scope)
            },
            onOpenKnowledgeRAGWorkspace: {
                openKnowledgeRAGWorkspaceForGettingStarted()
            },
            onOpenCompanionRepo: { repo in
                openCompanionRepository(repo)
            },
            onGenerateCompanionSummary: { repo in
                openCompanionRepository(repo, generateSummary: true)
            },
            onReturnToInsights: {
                selectSidebarRootPage(.insights)
            }
        )
    }

    @ViewBuilder
    private var detailColumn: some View {
        ZStack(alignment: .topLeading) {
            detailColumnBody
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .disabled(isContentWorkspacePresented)
                .allowsHitTesting(!isContentWorkspacePresented)
                .accessibilityHidden(isContentWorkspacePresented)
        }
        .modifier(RepoShareHost())
        .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: selectedSidebarPage)
    }

    @ViewBuilder
    private var detailColumnBody: some View {
        if selectedSidebarPage == .insights {
            // 整列只提供覆盖区的布局锚点，洞察期间不挂载仓库详情与 README WebView。
            Color.clear
        } else if selectedSidebarPage == .activity, selectedActivityCategory == .undoStar {
            RepoDetailView(selectedTrendingRepo: nil)
        } else if selectedSidebarPage == .activity, selectedActivityCategory == .gist {
            GistDetailView(model: dependencies.gistWorkspace)
        } else if selectedSidebarPage == .activity, selectedActivityCategory == .notification {
            if selectedActivityItem?.kind == .userRepoActivity {
                ActivityDetailView(item: selectedActivityItem)
            } else {
                GitHubNotificationDetailView(selectedItem: $selectedActivityItem)
            }
        } else if selectedSidebarPage == .activity {
            ActivityDetailView(item: selectedActivityItem)
        } else if selectedSidebarPage == .trending, selectedExploreMode == .recommendations {
            RecommendationHistoryDetailView(entry: recommendationHistoryModel.selectedEntry)
        } else if selectedSidebarPage == .trending, selectedExploreMode == .weekly {
            // Weekly 已迁移到 Explore,右栏仍复用原 WeeklyDetailView；详情选择继续由
            // WeeklySelectionService 管理,不引入 ActivityItem 中间模型。
            WeeklyDetailView(item: dependencies.weeklySelectionService.selectedItem)
        } else if selectedSidebarPage == .trending, selectedExploreMode == .awesome {
            AwesomeDetailView(store: dependencies.awesomeStore)
        } else if selectedSidebarPage == .trending, selectedExploreMode != .trending {
            let isXProjects = selectedExploreMode == .xProjects
            let xContext = xProjectsListModel.detailContext
            let currentXContext = xContext.flatMap {
                $0.key.providerID == dependencies.xProjectsStore.providerID ? $0 : nil
            }
            DiscoveryDetailView(
                item: isXProjects ? (currentXContext == nil ? nil : xProjectsListModel.selected?.repository) : selectedDiscoveryRepo,
                xProjectsSource: isXProjects ? currentXContext : nil
            )
                .environment(\.linuxDoDetailBadgeSource,
                             selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .linuxDo
                                ? .catalog : .verifiedMembership)
        } else {
            RepoDetailView(
                selectedTrendingRepo: selectedTrendingRepo
            )
        }
    }

    private func handleBackgroundPollersAuthChange(_ newState: AuthState) {
        if newState.isAuthenticated {
            dependencies.releasePoller.start()
            dependencies.openSSFScorePoller.start()
            dependencies.repoHealthPoller.start()
            dependencies.githubNotificationPoller.start()
            dependencies.externalStarInbox.start()
            startReadmePrefetchIfNeeded()
            startInitialWarmupIfNeeded()
            if !TestEnvironment.isRunning, settings.aiIndexAutoPrefetchEnabled {
                dependencies.semanticIndexBuilder.start()
            }
        } else {
            dependencies.releasePoller.stop()
            dependencies.openSSFScorePoller.stop()
            dependencies.repoHealthPoller.stop()
            dependencies.githubNotificationPoller.stop()
            dependencies.externalStarInbox.stop()
            dependencies.externalStarInbox.resetForAccountChange()
            dependencies.userProjectSyncService.stopBackgroundRefresh()
            stopReadmePrefetch()
            dependencies.initialWarmupCoordinator.cancel()
            dependencies.semanticIndexBuilder.cancel()
        }
    }

    private func handleFirstPageWrittenChange(_ newValue: Date?) {
        guard newValue != nil, authSession.state.isAuthenticated else { return }
        Task { @MainActor in
            await viewModel.refreshSidebar()
            await viewModel.reloadItems(forceRefresh: true, reason: .firstPage)
            applyManageDetailSelectionPolicy()
        }
    }

    /// 在数据库真正完成切换后刷新所有依赖 Repo Pin 快照的 Manage 表现。
    ///
    /// revision 0 是 AppDependencies 初始化时的匿名库，不主动重载；后续 revision
    /// 同时覆盖冷启动恢复、首次登录、换号和登出。即使此刻登录态尚未发布，也要先失效
    /// Pin 快照，让紧随其后的认证入口从新数据库读取。
    private func handleDatabaseScopeChange(_ revision: UInt64) async {
        recommendationHistoryModel.activate(
            scope: "\(dependencies.database.currentUserId.map(String.init) ?? "anonymous")|\(revision)"
        )
        guard revision > 0 else { return }
        viewModel.invalidateRepoPinsForDatabaseChange()
        dependencies.awesomeStore.resetForAccountChange()

        guard authSession.state.isAuthenticated else { return }

        if selectedSidebarPage == .trending,
           selectedExploreMode == .awesome {
            await dependencies.awesomeStore.loadAwesome()
            return
        }

        // 账号切换时认证状态可能已经先于 View 生命周期稳定；数据库 revision 才是
        // 新账户 SQLite 可读的确定边沿，因此这里也补一次轻量来源摘要恢复。
        await dependencies.awesomeStore.restoreCachedSidebarSources()

        guard selectedSidebarPage == .manage else { return }

        await viewModel.reloadItems(forceRefresh: true, reason: .externalMutation)
        applyManageDetailSelectionPolicy()
    }

    private func handleSelectedRepoIDChange(_ newID: Int64?) {
        // R-07：外部赋值（SearchCenter / 详情页"上一篇下一篇"）可能选中 page > 1 的 repo。
        // 这里集中调一次 ensureRepoVisible，让列表把 currentPage 推到含 repo 的位置 → 后续
        // RepoListView 的 ScrollViewReader 才能 scrollTo（target row 已在 items 切片内）。
        // 已在 items 内（用户点行触发的常态）时 no-op，无副作用。
        if let id = newID {
            dependencies.telemetryManager.track(
                .repoDetailOpened,
                properties: [.source: .string("manage")]
            )
            viewModel.ensureRepoVisible(repoId: id)
        }
        if let repo = viewModel.selectedRepo {
            readmeVM.load(repo: repo, isLoggedIn: authSession.state.isAuthenticated)
        } else {
            readmeVM.reset()
            translationVM.prepare(
                repo: nil,
                sourceHtml: nil,
                targetLanguage: settings.effectiveReadmeTranslationLanguage,
                mode: settings.readmeTranslationMode,
                engine: settings.readmeTranslationEngine
            )
        }
    }

    private func handleTrendingRepoIDChange(_ newID: String?) {
        if let id = newID {
            dependencies.telemetryManager.track(
                .repoDetailOpened,
                properties: [.source: .string("trending")]
            )
            // id 格式是 "owner/repo"，需要拆分成 owner 和 repo
            let parts = id.split(separator: "/", maxSplits: 1)
            if parts.count == 2 {
                readmeVM.loadTrending(owner: String(parts[0]), repo: String(parts[1]), isLoggedIn: authSession.state.isAuthenticated)
            }
        } else {
            readmeVM.reset()
        }
        // 有详情页时由 ReadmeStateView 按当前仓 bind。这里只在取消选中时清掉共享 VM，
        // 避免切到空态后上一仓翻译还在跑。
        if newID == nil {
            translationVM.prepare(
                repo: nil,
                sourceHtml: nil,
                targetLanguage: settings.effectiveReadmeTranslationLanguage,
                mode: settings.readmeTranslationMode,
                engine: settings.readmeTranslationEngine
            )
        }
    }

    /// 登录身份与数据库同时发布，首页等星标快照和切号屏障就绪后再装载账号内容。
    private func handleSettledAccountChange() {
        guard !dependencies.isChangingWorkspaceAccount else { return }
        let newState = authSession.state
        handleBackgroundPollersAuthChange(newState)
        let oldUserID = lastActivatedUserID
        let newUserID = newState.user?.id

        // user id 没变（如 unauthenticated ↔ awaitingUserCode 中间态、authenticated(A) 内部刷新）
        // → 不动任何业务状态，避免误清缓存导致 UI 无谓重渲。
        guard oldUserID != newUserID else { return }
        showsTagGraph = false
        showsFollowGraph = false
        showsStarHistory = false
        selectedActivityItem = nil
        followGraphModel.clearAccount()

        if let newUser = newState.user {
            // 登录态变化统一走 `handleAuthenticatedEntry`（区分会话恢复 vs 真换账号）。
            handleAuthenticatedEntry(oldUserID: oldUserID, user: newUser)
        } else if oldUserID != nil {
            lastActivatedUserID = nil
            // 登出（newUserID == nil 且 oldUserID != nil）：保存当前 Manage selection（排除
            // trending）, 强制切回 Trending 并清除选择 + 清缓存。
            //
            // 为什么登出也要 reset：D-30 把 DB 切到了 `_anonymous`，新 DB 是空的；
            // 但 viewModel 内的 items / sidebar 计数还是 A 的，trending 视图不看这些字段,
            // 看起来无害 —— 但如果用户登出后立即又点 sidebar 上的 "全部仓库" 之类的
            // 入口（虽然该入口在未登录态下被隐藏，但防御性编程），残留数据会闪现。
            if !viewModel.selection.isTrending {
                savedManageSelection = viewModel.selection
            }
            viewModel.resetAllStateForUserSwitch()
            selectedSidebarPage = .trending
            viewModel.selection = .trending
            viewModel.selectedRepoID = nil
        }
    }

    private func handleManageSelectionChange(_ newSelection: SidebarItem) {
        guard selectedSidebarPage == .manage, !newSelection.isTrending else { return }

        // 旧版本把 Languages 行建模成独立 Sidebar selection。恢复旧偏好或消费旧深链时，
        // 立即归一化为“全部仓库 + 语言筛选”，避免再次覆盖真实基础范围。
        switch newSelection {
        case .language(let language):
            viewModel.selection = .allStars
            viewModel.selectSingleLanguageFilterFromUser(language)
            return
        case .allLanguages:
            viewModel.selection = .allStars
            viewModel.clearSidebarLanguageFilter()
            return
        default:
            break
        }

        // 用户在 Sidebar 里切到另一个分类后，跨窗口注入的筛选立即失效。
        viewModel.clearTemporaryGlobalFiltersIfNeeded(for: newSelection)
        savedManageSelection = newSelection
        settings.lastManageSelectionRaw = newSelection.persistedRawValue
        resetSmartCollectionRepoSelectionIfNeeded(for: newSelection)
        applyManageDetailSelectionPolicy()
    }

    private func handleSidebarPageChange(oldPage: SidebarRootPage, newPage: SidebarRootPage) {
        trackSidebarPageOpened(newPage)

        if newPage != .manage {
            viewModel.clearTemporaryGlobalFilters()
        }

        // 保存旧页面的状态
        switch oldPage {
        case .manage:
            // 只记录真实的 Manage 分类。启动期 default(.manage) → .task 改成 .trending
            // 会让这里读到 .trending，必须排除，否则污染"上次分类"导致登录后恢复成 trending。
            if !viewModel.selection.isTrending {
                savedManageSelection = viewModel.selection
            }
        case .trending:
            savedTrendingLanguage = selectedTrendingLanguage
        case .activity:
            savedActivityCategory = selectedActivityCategory
        case .insights:
            break
        }

        // 清除所有 repo 选中状态，避免详情页显示残留
        viewModel.selectedRepoID = nil
        selectedTrendingRepoID = nil
        selectedTrendingRepo = nil
        selectedDiscoveryRepoID = nil
        selectedDiscoveryRepo = nil
        dependencies.awesomeStore.selectedRepositoryID = nil
        selectedActivityItem = nil
        // MUL-176 followup：切走 Activity 时一并清掉周刊选中，避免下次回 Activity
        // 时右侧详情停留在上次的周刊项目上。
        dependencies.weeklySelectionService.clearSelection()

        // 恢复新页面的状态
        switch newPage {
        case .manage:
            // 如果当前 selection 是 .trending（从 Trending 页切过来时设置的），
            // 恢复 Manage 上次的分类选择
            if viewModel.selection.isTrending {
                viewModel.selection = savedManageSelection
            }
        case .trending:
            // 确保 selection 标记为 trending，并恢复上次的语言选择
            viewModel.selection = .trending
            restoreExploreLanguagePreference(for: selectedExploreMode)
        case .activity:
            selectedActivityCategory = savedActivityCategory == .all ? .notification : savedActivityCategory
        case .insights:
            break
        }
    }

    private func trackSidebarPageOpened(_ page: SidebarRootPage) {
        switch page {
        case .manage:
            dependencies.telemetryManager.track(.manageOpened)
        case .trending:
            // 探索页沿用历史 `trending` root page，遥测事件使用用户可见的新语义。
            dependencies.telemetryManager.track(.exploreOpened)
        case .activity:
            dependencies.telemetryManager.track(.activityOpened)
        case .insights:
            // Mock 前端阶段不提前发正式遥测事件，避免把内部预览访问混入产品数据。
            break
        }
    }

    private func handleActivityCategoryChange(_ newCategory: ActivityCategory) {
        guard selectedSidebarPage == .activity else { return }
        savedActivityCategory = newCategory
        settings.lastActivityCategoryRaw = newCategory.persistedRawValue
        // Activity 分类切换先清空旧详情；是否在新列表稳定后自动选第一条由
        // settings.openFirstDetailOnCategoryChange 统一决定。
        selectedActivityItem = nil
        dependencies.weeklySelectionService.clearSelection()
        // 过渡期间仅抑制头像 tint 补间；草坪蛇不参与（见 SidebarAnimationCoordinator）。
        dependencies.sidebarAnimationCoordinator.beginActivityCategoryTransition()
    }

    /// Sidebar 顶部 root page 切换入口。
    ///
    /// 为什么不让 Sidebar 直接写 `selectedSidebarPage`：
    /// 从 Trending / Activity 回 Manage 时，Manage 中栏马上会重新挂载。如果先切
    /// `selectedSidebarPage`，再在 `.onChange` 里恢复 `viewModel.selection`，SwiftUI
    /// 可能经历一帧“Manage 页面 + 旧 selection”的中间态，随后又按真实 selection
    /// 重建列表。这里在进入 Manage 前先把 selection 准备好，让首帧就是目标分类。
    ///
    /// 只提前处理 `.manage`：切到 Trending 时仍由既有 `.onChange` 写 `.trending`，
    /// 避免当前 Manage 列表在离场前先被 `.trending` selection 清空。
    private func selectSidebarRootPage(_ page: SidebarRootPage) {
        guard selectedSidebarPage != page else { return }
        if page == .manage, viewModel.selection.isTrending {
            viewModel.selection = savedManageSelection
        }
        selectedSidebarPage = page
    }

    /// 消费独立窗口发布的一次性主窗口路由。
    ///
    /// 先准备 root/selection，再安装临时筛选，避免请求直接修改持久字段；后续 Sidebar
    /// 变化由上面的两个 handler 统一终止会话。等待窗口挂载和初始页恢复，关窗重开也能正确落地。
    private func consumePendingMainWindowNavigation() {
        let isReady = hasRestoredInitialNavigation && mainWindowReference.window != nil
        guard let request = dependencies.mainWindowNavigationDispatcher.takePendingRequest(whenHomeIsReady: isReady) else {
            return
        }
        NSApp.activate(ignoringOtherApps: true)

        switch request.destination {
        case .globalSearch:
            if searchCenterViewModel.isPresented {
                presentSearchCenterWindow()
            } else {
                presentSearchCenterForGettingStarted()
            }

        case .knowledgeRAGWorkspace:
            openMainWorkspace(.rag)

        case .agentWorkspace:
            openMainWorkspace(.agent)

        case .skillWorkspace:
            openMainWorkspace(.skills)

        case .explore(let mode):
            selectSidebarRootPage(.trending)
            showsDailyRadarPreview = false
            dependencies.linuxDoStore.selectedSource = .catalog
            selectedExploreMode = mode
            if mode == .recommendations { recommendationHistoryModel.dateScope = .all }

        case .dailyRadar(let category):
            selectSidebarRootPage(.trending)
            newFeatureBadgeStore.markVisited(.dailyRadar)
            dailyRadarModel.selectCategory(category)
            showsDailyRadarPreview = true

        case .resetListPreferences:
            presentResetListPreferencesConfirmation()

        case .manage(let selection):
            selectedSidebarPage = .manage
            viewModel.selection = selection
            savedManageSelection = selection
            if let filters = request.temporaryFilters {
                viewModel.applyTemporaryGlobalFilters(
                    filters,
                    requestID: request.id,
                    anchorSelection: selection,
                    returnPage: request.returnPage
                )
            } else {
                viewModel.clearTemporaryGlobalFilters()
            }

        case .revealTags:
            viewModel.clearTemporaryGlobalFilters()
            if viewModel.selection.isTrending {
                viewModel.selection = savedManageSelection
            }
            selectedSidebarPage = .manage
            columnVisibility = .all
            tagsExpanded = true

        case .releaseTimeline:
            viewModel.clearTemporaryGlobalFilters()
            releaseTimelineTargetID = nil
            showReleaseTimeline = true

        case .insights:
            viewModel.clearTemporaryGlobalFilters()
            selectSidebarRootPage(.insights)

        case .githubNotifications:
            openGitHubNotification()

        case .statusTask(let id, let accountID):
            if accountID == dependencies.authSession.state.user?.id,
               let task = AppBackgroundTaskSnapshot.current(dependencies).task(id),
               task.opensWindow {
                switch task.kind {
                case .grouping: startGitHubStarListAIGrouping()
                case .tags: presentBatchAIProgress()
                case .indexing: openKnowledgeRAGWorkspaceForGettingStarted()
                default: break
                }
            }

        case .repository(let repository):
            Task { await openRepositoryDeepLink(repository) }

        case .spotlightRepository(let repositoryID):
            // Spotlight 已由用户授权索引本机 private repo；必须走 local-only 路由，
            // 不能借公开 Universal Link 绕过 ProjectPrivacyPolicy。
            Task { await openSpotlightRepository(repositoryID: repositoryID) }

        case .repositoryRelease(let release):
            viewModel.clearTemporaryGlobalFilters()
            if let releaseWorkspace {
                releaseWorkspace.locate(release.releaseID)
            } else {
                releaseTimelineTargetID = release.releaseID
                showReleaseTimeline = true
            }
        }
    }

    /// 打开分享仓库：本地命中直接定位；未命中只创建会话内 Repo，不自动 Star、
    /// 不写 tags/notes，也不污染本地仓库表。详情页现有 Star 入口仍由用户主动决定。
    @MainActor
    private func openRepositoryDeepLink(_ target: RepositoryDeepLink) async {
        do {
            if let localRepo = try await findLocalRepository(for: target) {
                guard ProjectPrivacyPolicy.allowsUniversalLink(for: localRepo) else {
                    repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
                    return
                }
                openCompanionRepository(localRepo)
                return
            }

            guard let transientRepo = try await fetchTransientPublicRepository(for: target) else {
                repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
                return
            }
            openCompanionRepository(transientRepo, pinInList: false)
        } catch {
            AppLog.ui.error(
                "Repository deep link failed for \(target.owner, privacy: .public)/\(target.name, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
        }
    }

    /// 画像点击只呈现详情窗口，范围和主题仍由当前画像持有。
    @MainActor
    private func openKnowledgeProfileRepository(_ target: RepositoryDeepLink) {
        guard let repositoryID = target.repositoryID else { return }
        let scopeRevision = dependencies.databaseScopeRevision
        Task {
            do {
                let cachedRepo = try await dependencies.repoRepository.findById(repositoryID)
                guard scopeRevision == dependencies.databaseScopeRevision else { return }
                let resolvedRepo: Repo?
                if let cachedRepo {
                    resolvedRepo = cachedRepo
                } else {
                    resolvedRepo = try await fetchTransientPublicRepository(for: target)
                }
                guard scopeRevision == dependencies.databaseScopeRevision else { return }
                guard let repo = resolvedRepo, repo.id == repositoryID else {
                    repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
                    return
                }
                RepoDetailWindowController.show(repo: repo, dependencies: dependencies, homeViewModel: viewModel)
            } catch {
                guard scopeRevision == dependencies.databaseScopeRevision else { return }
                repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
            }
        }
    }

    /// 缓存缺失时只补齐本次浏览所需的公开资料，不创建仓库归属。
    private func fetchTransientPublicRepository(for target: RepositoryDeepLink) async throws -> Repo? {
        let dto = try await dependencies.apiClient.repo(owner: target.owner, repo: target.name)
        guard !dto.isPrivate else { return nil }
        return GRDBRepoRepository.repoFromDTO(
            dto,
            starredAt: nil,
            cachedAt: ISO8601DateFormatter.shared.string(from: Date()),
            isStarred: false
        )
    }

    /// Spotlight 条目来自当前用户数据库，只允许本地命中；这样既能打开 private repo，
    /// 又不会把 private 身份转成可公开传播的 URL，也不会因过期索引触发 GitHub 网络拉取。
    @MainActor
    private func openSpotlightRepository(repositoryID: Int64) async {
        do {
            guard let localRepo = try await dependencies.repoRepository.findById(repositoryID) else {
                repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
                return
            }
            openCompanionRepository(localRepo)
        } catch {
            AppLog.ui.error(
                "Spotlight repository navigation failed: \(error.localizedDescription, privacy: .public)"
            )
            repositoryDeepLinkErrorMessage = String.l10n("repo.share.open.error.unavailable")
        }
    }

    /// stable GitHub ID 优先，owner/name 只作为 rename 前链接或旧索引的兼容回退。
    private func findLocalRepository(for target: RepositoryDeepLink) async throws -> Repo? {
        if let repositoryID = target.repositoryID,
           let repository = try await dependencies.repoRepository.findById(repositoryID) {
            return repository
        }
        return try await dependencies.repoRepository.findByOwnerName(
            owner: target.owner,
            name: target.name
        )
    }

    // MARK: - 辅助

    /// HomeView 首次挂载时的启动编排。
    ///
    /// 这段逻辑原本直接写在 `.task {}` modifier 内；随着主界面状态监听增加，
    /// SwiftUI 的整条 body modifier 链开始触发 type-check 超时。抽成普通 async 方法后，
    /// 业务顺序不变，但编译器不需要在巨型 View 表达式里推断整段启动流程。
    private func bootstrapHome() async {
        PerformanceTracer.shared.startMainThreadStallMonitoringIfNeeded()

        // 启动 / 重新进入 HomeView 时默认回三栏展开。运行期用户手动缩窗时，
        // 系统仍可按窗口宽度自动折叠 sidebar；这里只负责启动态保真。
        columnVisibility = .all

        // HOM-52：批量整理服务挂接 Sidebar 刷新回调。
        // BatchAIQueueService 会把本轮标签写入合并成一次回调；Sidebar 在整轮退出时
        // 刷新一次，避免自动整理每完成一个 repo 都发起十余条查询并重绘整棵侧栏。
        // 不在 viewModel.reloadItems()——当前列表由数据库观察与既有筛选路径各自收敛。
        dependencies.batchAIQueueService.onTagsChanged = {
            Task { @MainActor in
                await viewModel.refreshSidebar()
            }
        }
        // HOM-126：启动自动后台 AI 整理调度器。
        // - `start()` 内部幂等，HomeView 多次进入只装一次。
        // - 启动后分别按标签整理和仓库分组设置挂启动延迟、定时器与结果回调。
        // - 同步完成事件由下方 `.onChange(of: syncManager.state)` 转发给调度器
        //   （理由见 AutoTidyScheduler.notifySyncStateChanged 文档）。
        dependencies.autoTidyScheduler.start()

        // 2026-06-13 dong4j 补救 A：「启动时自动后台预拉」首启即时门控。
        // 多数首启场景下登录态恢复未完成，这里走不到 isAuthenticated 分支；
        // 实际启动由上方 `.onChange(of: authSession.state)` 在恢复完成后触发。
        // 当用户重进 HomeView 时（已登录态稳定）则在这里直接启动。
        // `start()` 对 `.running` 幂等，与 onChange 路径不会双启。
        // 首次 README / Health 预热不在这里直接安排：新用户首次登录后 stars 仍可能在分页同步，
        // 必须等 SyncManager 完整完成后交给 InitialRepoWarmupCoordinator 恢复/启动。
        if authSession.state.isAuthenticated, !dependencies.isChangingWorkspaceAccount {
            dependencies.releasePoller.start()
            dependencies.openSSFScorePoller.start()
            dependencies.repoHealthPoller.start()
            dependencies.githubNotificationPoller.start()
            dependencies.externalStarInbox.start()
        }
        startReadmePrefetchIfNeeded()
        startInitialWarmupIfNeeded()

        if !TestEnvironment.isRunning,
           !dependencies.isChangingWorkspaceAccount,
           authSession.state.isAuthenticated,
           settings.aiIndexAutoPrefetchEnabled {
            dependencies.semanticIndexBuilder.start()
        }

        syncViewModelSettingsFromAppSettings()

        // 恢复上次保存的 Manage 分类（跨启动）。无记录时 persistedRawValue 解码回落 allStars。
        savedManageSelection = SidebarItem(persistedRawValue: settings.lastManageSelectionRaw)
        savedActivityCategory = ActivityCategory(persistedRawValue: settings.lastActivityCategoryRaw)

        // 决定初始页面：
        // - 已登录 → Manage + 上次分类（同步策略见 `handleAuthenticatedEntry`）
        // - 未登录 → Trending
        //
        // 注意：启动期 Keychain 恢复登录是异步的（见 AuthSession.restoreSessionIfAvailable），
        // 多数情况下这里跑到时 state 还是 .unauthenticated（恢复未完成）→ 先进 Trending，
        // 待恢复完成由下方 onChange(of: authSession.state) 纠正到 Manage。
        if !dependencies.isChangingWorkspaceAccount, case .authenticated(let user) = authSession.state {
            handleAuthenticatedEntry(oldUserID: nil, user: user)
        } else {
            selectedSidebarPage = .trending
            viewModel.selection = .trending
        }

        // 先恢复默认页，再消费外部导航。路由不必等侧栏查询完成。
        hasRestoredInitialNavigation = true
        consumePendingMainWindowNavigation()
        if !authSession.state.isAuthenticated {
            await viewModel.refreshSidebar()
        }

        // Explore 各分类的数量事实源彼此独立，启动时不能串行等待网络：例如 Trending
        // 服务不可达时，Discovery / Weekly 的 SQLite 缓存仍应立即恢复到 sidebar。
        // 不放在 if isAuthenticated 分支：这些公开目录不依赖 GitHub OAuth。
        Task {
            await dependencies.trendingLanguageStore.reload()
        }
        Task {
            await dependencies.exploreCatalogStore.reload()
        }
        // 周刊缓存计数由侧栏在非周刊页恢复；进入周刊后只接收列表快照的摘要。
    }

    /// README 预拉与 AI 语义索引是两条后台链路。这里单独封装预拉门控，
    /// 避免把登录态、测试 host、用户开关散落在 SwiftUI modifier 链里。
    ///
    /// 本方法只启动系统调度器，不安排首次 warmup；首次作业由
    /// `startInitialWarmupIfNeeded()` 在 stars 同步完成后触发。
    private func startReadmePrefetchIfNeeded() {
        guard !TestEnvironment.isRunning,
              !dependencies.isChangingWorkspaceAccount,
              authSession.state.isAuthenticated,
              settings.readmePrefetchEnabled else { return }
        dependencies.readmePrefetchPoller.start()
    }

    /// 登出或关闭设置时停止调度器。已完成的本地 README 缓存保留；
    /// 停止只表示不再继续后台消耗网络与 GitHub API 配额。
    private func stopReadmePrefetch() {
        dependencies.readmePrefetchPoller.stop()
    }

    /// 设置页 Toggle 的即时生效入口。未登录时只保存偏好，不提前启动后台任务；
    /// 等登录态恢复后再由 `startReadmePrefetchIfNeeded()` 统一判断。
    private func applyReadmePrefetchSetting(_ enabled: Bool) {
        guard !TestEnvironment.isRunning,
              !dependencies.isChangingWorkspaceAccount,
              authSession.state.isAuthenticated else { return }

        if enabled {
            dependencies.readmePrefetchPoller.start()
            startInitialWarmupIfNeeded()
        } else {
            dependencies.readmePrefetchPoller.stop()
            if let userID = authSession.state.user?.id {
                Task { @MainActor in
                    await dependencies.initialWarmupCoordinator.disable(userID: userID)
                }
            }
        }
    }

    /// stars 同步完成后，启动或恢复首次 README / Repo Health 预热作业。
    ///
    /// AuthSession 登录态只代表 token 可用，不代表用户的 stars 已经全部分页写入本地库。新用户首次
    /// 登录时 SyncManager 可能仍在同步后续页；如果 warmup 提前查候选项，会只覆盖部分 stars。
    /// 因此首次作业统一挂在 `.completed` 之后，并由 coordinator 持久化恢复点。
    private func startInitialWarmupIfNeeded() {
        guard !TestEnvironment.isRunning,
              !dependencies.isChangingWorkspaceAccount,
              let userID = authSession.state.user?.id,
              settings.readmePrefetchEnabled,
              case .completed = syncManager.state else { return }

        Task { @MainActor in
            guard !dependencies.isChangingWorkspaceAccount,
                  authSession.state.user?.id == userID else { return }
            await dependencies.initialWarmupCoordinator.startAfterStarsSyncIfNeeded(
                userID: userID,
                isEnabled: settings.readmePrefetchEnabled
            )
        }
    }

    /// 标签管理 sheet 关闭后刷新 Sidebar 与当前列表。放在独立方法里能减少
    /// `HomeView.body` 的闭包推断压力；行为仍保持 W4 A6 的原始约束。
    private func handleTagManagementDismissed() {
        showNewTagSheetOnTagManagementOpen = false
        Task {
            await viewModel.refreshSidebar()
            await viewModel.reloadItems(forceRefresh: true)
        }
    }

    private func syncViewModelSettingsFromAppSettings() {
        // W4-4 D1/D2:把持久化的视图偏好同步到 viewModel,避免首次 reloadItems 用默认值
        // 然后 onAppear 才纠正导致列表抖动一次。
        if viewModel.sortOption != settings.repoSortOption {
            viewModel.sortOption = settings.repoSortOption
        }
        if viewModel.hideArchived != settings.hideArchived {
            viewModel.hideArchived = settings.hideArchived
        }
        if viewModel.hideForks != settings.hideForks {
            viewModel.hideForks = settings.hideForks
        }
        if viewModel.statusFilter != settings.statusFilter {
            viewModel.statusFilter = settings.statusFilter
        }
        if viewModel.starFilter != settings.starFilter {
            viewModel.starFilter = settings.starFilter
        }
        if viewModel.libraryFilter != settings.libraryFilter {
            viewModel.libraryFilter = settings.libraryFilter
        }
        if viewModel.repoLanguageFilter != settings.repoLanguageFilter {
            viewModel.repoLanguageFilter = settings.repoLanguageFilter
        }
        if viewModel.globalFilterLanguages != settings.globalFilterLanguages {
            viewModel.globalFilterLanguages = settings.globalFilterLanguages
        }
        if viewModel.licenseFilter != settings.licenseFilter {
            viewModel.licenseFilter = settings.licenseFilter
        }
        if viewModel.skillFilter != settings.skillFilter { viewModel.skillFilter = settings.skillFilter }
        if viewModel.interestedLanguages != settings.interestedLanguages {
            viewModel.interestedLanguages = settings.interestedLanguages
        }
        if viewModel.wikiAvailabilityFilter != settings.wikiAvailabilityFilter {
            viewModel.wikiAvailabilityFilter = settings.wikiAvailabilityFilter
        }
        if viewModel.healthAvailabilityFilter != settings.healthAvailabilityFilter {
            viewModel.healthAvailabilityFilter = settings.healthAvailabilityFilter
        }
        if viewModel.openSSFAvailabilityFilter != settings.openSSFAvailabilityFilter {
            viewModel.openSSFAvailabilityFilter = settings.openSSFAvailabilityFilter
        }
        if viewModel.smartSearchMode != settings.smartSearchMode {
            viewModel.smartSearchMode = settings.smartSearchMode
        }
        // HOM-197（2026-06-13 dong4j）：把语义搜索过滤阈值从 settings 注入 viewModel。
        // 与 sortOption / hideArchived / hideForks / statusFilter 同款"View 启动期单向同步"。
        // viewModel 内 didSet 会自动调 applyView()，但首启时 items 还没填充，applyView
        // 是 no-op；真正生效在第一次 reloadItems 完成 + applyView 后。
        if viewModel.semanticScoreThreshold != settings.aiSemanticSearchScoreThreshold {
            viewModel.semanticScoreThreshold = settings.aiSemanticSearchScoreThreshold
        }
    }

    private func reloadManageSelectionIfNeeded() async {
        // HOM-46：selection.didSet 已经把未过期缓存同步上屏。
        // 这里如果再进 reloadItems()，即便最终命中 cache early-return，也会创建一次
        // 无意义的异步任务并触发若干同值状态写入；这条路径在 1 条 repo 的分类上也会被用户感知为顿挫。
        // 过期缓存 / 无缓存仍继续 reload，保留首次加载和 SWR 刷新语义。
        guard selectedSidebarPage == .manage,
              !viewModel.hasCachedItems,
              !viewModel.isKnownEmptyGitHubStarListSelection else { return }
        await viewModel.reloadItems(reason: .selection)
        await Task.yield()
        applyManageDetailSelectionPolicy()
    }

    private func reloadManageSearchIfNeeded() async {
        // Trending / Activity 有自己的数据模型；这里不应触发 Manage reload。
        guard selectedSidebarPage == .manage else { return }
        await viewModel.reloadItems(reason: .search)
        await Task.yield()
        applyManageDetailSelectionPolicy()
        // 搜索会重排并缩小中栏数据源；即使 selectedRepoID 没变，旧滚动位置也可能仍停在
        // 搜索前的深页。重新发出独立滚动请求，让当前详情对应的仓库行定位到可视区域。
        if let selectedRepoID = viewModel.selectedRepoID,
           viewModel.items.contains(where: { $0.id == selectedRepoID }) {
            viewModel.requestSelectedRepoScroll()
        }
    }

    private func syncSmartSearchModeToSettings() {
        settings.smartSearchMode = viewModel.smartSearchMode
    }

    /// 监听详情页 Release 订阅状态变化，只刷新 Sidebar 统计。
    ///
    /// 订阅入口在详情页组件内，和 Sidebar 没有直接 binding；用轻量通知可以避免把
    /// HomeViewModel 传进 Release 组件，同时不触发中栏列表重载。
    private func observeReleaseSubscriptionChanges() async {
        let stream = NotificationCenter.default.notifications(named: .releaseSubscriptionDidChange)
        for await _ in stream {
            guard !Task.isCancelled else { break }
            await viewModel.refreshSidebar()
        }
    }

    private func reloadAfterSyncIfNeeded() async {
        guard case .completed = syncManager.state else { return }
        startInitialWarmupIfNeeded()
        await viewModel.refreshSidebar()
        guard syncManager.lastRunWroteRepos else { return }
        // 分组由后台快照的 revision 单独刷新；这里不等网络，只把新写入的 Stars 显示出来。
        await viewModel.reloadItems(forceRefresh: true, reason: .sync)
        await Task.yield()
        applyManageDetailSelectionPolicy()
    }

    private func applyManageDetailSelectionPolicy() {
        guard selectedSidebarPage == .manage else { return }
        guard settings.openFirstDetailOnCategoryChange else { return }
        // Smart Collections 的 nil selection 是右栏集合浏览入口，不能被“选第一条”覆盖。
        guard !viewModel.selection.isSmartCollectionsSurface else { return }
        guard !viewModel.isLoading, viewModel.loadError == nil else { return }
        guard viewModel.selectedRepo == nil, let first = viewModel.items.first else { return }
        viewModel.selectedRepoID = first.id
    }

    private func resetSmartCollectionRepoSelectionIfNeeded(for selection: SidebarItem) {
        guard selection.isSmartCollectionsSurface, viewModel.selectedRepoID != nil else { return }
        // Smart Collections 用 nil 表达两种产品态：
        // - 首页：右栏显示未选中占位示意图
        // - 具体集合：右栏显示集合浏览面板
        // 切入这个 surface 时必须退出上一分类/上一集合的 repo 详情，且不受“自动打开第一条”偏好影响。
        viewModel.selectedRepoID = nil
    }

    /// Activity 页面顶部头像卡的 tint 色派生（**D-29 修订**, 2026-06-11）。
    ///
    /// 取色优先级（与 `SidebarHeaderView.sidebarTintColor` 第 3 档对齐 — Activity 页面 5 类详情）：
    /// 1. **Explore Weekly + 已选中 weekly project**：
    ///    - 有语言 → `LanguageColor.color(for:)` 走 GitHub 语言色映射;
    ///    - 无语言 → `WeeklyVisualStyle.accentColor` 兜底分类色。
    /// 2. **其它分类**（公告 / 发布 / 关注 / 星标 / 仓库 / 建议）→ `selectedActivityItem?.accentColor`
    ///    （`ActivityItem.accentColor` 已在源头收口"语言色优先 / 分类色兜底"语义,详见
    ///    `ActivityModels.swift`）。
    ///
    /// **D-29 修复点**：weekly 下没有 `selectedActivityItem`（weekly 选中走
    /// `dependencies.weeklySelectionService.selectedProject` 真源,与 ActivityItem 模型解耦）,
    /// 此前 `currentActivityTintColor` 只透传 `selectedActivityItem?.accentColor` 永远 nil,
    /// 导致 sidebar 头像背景在 weekly 内切换 project 时不变(走系统 .accentColor 兜底)。
    /// 修法把 weekly project 的语言色派生收口到本 computed property,与 manage / trending /
    /// activity-repo-backed 三家行为同构 — 切 repo / project 时头像背景跟着 GitHub 语言色变化。
    ///
    /// 注:`WeeklySelectionService` 是 `@MainActor @Observable`,本 computed property 在 view body
    /// 内被读取时 SwiftUI Observation 框架自动订阅 `selectedProject` 变化 → 重新计算 →
    /// SidebarHeaderView 收到新 tint → 头像背景平滑过渡。
    private var derivedActivityTintColor: Color? {
        if selectedSidebarPage == .activity, selectedActivityCategory == .gist {
            return dependencies.gistWorkspace.heroAccent
        }
        if selectedSidebarPage == .trending, selectedExploreMode == .weekly,
           let project = dependencies.weeklySelectionService.selectedItem {
            if let language = project.language, !language.isEmpty {
                return LanguageColor.color(for: language)
            }
            return WeeklyVisualStyle.accentColor
        }
        return selectedActivityItem?.accentColor
    }

    /// 未分组中栏横幅「开始整理」：先过 Pro 门控，再打开现有 GitHub Lists 审核 sheet。
    private func startGitHubStarListAIGrouping() {
        do {
            try dependencies.entitlementGate.requirePro(.batchAI, usesLocalOnly: dependencies.settings.isGenerationTasksResolvedToLocalAI)
            PerformanceTracer.shared.mark(.gitHubStarListAIGroupingRequested)
            showGitHubStarListAIGroupingSheet = true
        } catch {
            paywallContext = ProPaywallContext(feature: .batchAI, message: error.localizedDescription)
        }
    }

    /// Manage 多选入口复用现有审核窗口，只把本次点击时冻结的仓库作为整理范围。
    private func startSelectedGitHubStarListAIGrouping(repositories: [Repo]) {
        let repositories = repositories.filter { $0.accessState == .accessible }
        guard !repositories.isEmpty else { return }
        do {
            try dependencies.entitlementGate.requirePro(.batchAI, usesLocalOnly: dependencies.settings.isGenerationTasksResolvedToLocalAI)
        } catch {
            paywallContext = ProPaywallContext(feature: .batchAI, message: error.localizedDescription)
            return
        }

        let existingMemberships = Dictionary(uniqueKeysWithValues: repositories.map { repo in
            (repo.id, viewModel.githubStarListIDsByRepo[repo.id] ?? [])
        })
        let membershipCounts = Dictionary(uniqueKeysWithValues: viewModel.githubStarLists.map { list in
            let count = existingMemberships.values.count(where: { $0.contains(list.id) })
            return (list.id, count)
        })
        let preflightContext = GitHubStarListAIGroupingPreflightContext(
            repositoryCount: repositories.count,
            ungroupedRepositoryCount: existingMemberships.values.count(where: \.isEmpty),
            analysisRepositoryCount: max(
                0,
                repositories.count - viewModel.githubStarListAIAutoIgnoredRepoIDs
                    .intersection(Set(repositories.map(\.id))).count
            ),
            automaticallyIgnoredRepoIDs: viewModel.githubStarListAIAutoIgnoredRepoIDs
                .intersection(Set(repositories.map(\.id))),
            availableLists: viewModel.githubStarLists,
            membershipCountByListID: membershipCounts,
            rulesByListID: viewModel.githubStarListAIRulesByListID
        )

        PerformanceTracer.shared.mark(.gitHubStarListAIGroupingRequested)
        GitHubStarListAIGroupingWindowController.present(
            dependencies: dependencies,
            preflightContext: preflightContext,
            selectedRepositories: repositories,
            existingMemberships: existingMemberships,
            onDismiss: {
                showGitHubStarListAIGroupingSheet = false
            }
        )
        // Sidebar 仍用这份状态暂停装饰动画并统一处理窗口关闭；它再次请求 present 时，
        // WindowController 会命中已存在窗口，不会用全库预检覆盖本次选中范围。
        showGitHubStarListAIGroupingSheet = true
    }

    /// HOM-52：用户确认配置后的真正启动入口。
    ///
    /// 流程：
    /// 1. 顶部横幅延迟拉取最新未分类全集；多选入口使用点击时固定的 Repo 值快照。
    /// 2. 调 BatchAIQueueService.start 启动队列。
    /// 3. 立刻打开进度面板让用户看到第一帧。
    ///
    /// 错误处理：fetchUntagged 失败仅记日志，不弹错——这是用户主动触发的场景，
    /// 失败时按钮仍可继续点（dependencies 状态未变，第二次点击会重试）。
    private func startBatchAIIntegration(
        context: BatchAIWorkspacePreflightContext,
        onTaxonomyProgress: @escaping TagTaxonomyBootstrapProgressHandler
    ) async -> BatchAIWorkspaceStartOutcome {
        do {
            try dependencies.entitlementGate.requirePro(
                .batchAI,
                usesLocalOnly: context.requiresTaxonomyBootstrap
                    || dependencies.settings.isGenerationTasksResolvedToLocalAI
            )
        } catch {
            paywallContext = ProPaywallContext(feature: .batchAI, message: error.localizedDescription)
            return .failed(error.localizedDescription)
        }
        batchAIOptions.actions.insert(.tags)
        guard context.requiresTaxonomyBootstrap
            || dependencies.batchAIQueueService.configurationIssue(for: batchAIOptions) == nil
        else {
            // Sheet 会用同一预检结果展示具体原因并保持打开；这里防止设置在点击瞬间变化后
            // 仍去拉仓库或抢占正在运行的自动整理。
            return .failed(nil)
        }
        let repositories: [Repo]
        do {
            repositories = try await context.scope.resolveRepositories {
                try await dependencies.repoRepository.fetchUntagged()
            }
        } catch {
            AppLog.ai.error("[batch-ai] resolve repositories failed: \(error.localizedDescription, privacy: .public)")
            return .failed(String.l10n("batchAI.taxonomy.error.loadRepositories"))
        }
        guard !repositories.isEmpty else { return .failed(nil) }

        if context.requiresTaxonomyBootstrap {
            do {
                onTaxonomyProgress(.loadingLocalData)
                async let corpusTask = dependencies.repoRepository.fetchAllStarred()
                async let readmesTask = dependencies.readmeRepository.fetchAllContents()
                let (corpus, readmes) = try await (corpusTask, readmesTask)
                try Task.checkCancellation()
                let analyzer = TagTaxonomyBootstrapAnalyzer()
                let session = try await analyzer.analyze(
                    corpusRepositories: corpus,
                    targetRepositories: repositories,
                    cachedReadmesByRepositoryID: readmes,
                    onProgress: { progress in
                        await onTaxonomyProgress(progress)
                    }
                )
                guard !session.candidates.isEmpty else {
                    return .failed(String.l10n("batchAI.taxonomy.error.noCandidates"))
                }
                return .taxonomy(session)
            } catch is CancellationError {
                return .cancelled
            } catch {
                AppLog.ai.error(
                    "[batch-ai] local taxonomy analysis failed: \(error.localizedDescription, privacy: .public)"
                )
                return .failed(String.l10n("batchAI.taxonomy.error.analysis"))
            }
        }

        let wasSelectionScoped = context.scope.isSelectionScoped
        // 用户主动整理优先于静默自动轮次。必须等待旧 runLoop 完全退出后再复用
        // BatchAIQueueService，避免两轮同时改写 jobs / options 和标签数据。
        await dependencies.batchAIQueueService.preemptAutomaticRunForManualStart()
        guard dependencies.batchAIQueueService.start(repos: repositories, options: batchAIOptions) else {
            return .failed(nil)
        }
        if wasSelectionScoped {
            dependencies.manageMultiSelectionStore.exit()
        }
        batchAIOptionsPresentation = nil
        return .reviewStarted
    }

    /// 用户确认首次词表后创建标签实体，并把本地闭集匹配结果交给既有逐仓审核。
    /// repo_tags 仍不会在这里写入；只有审核页的“应用”出口可以建立仓库关联。
    private func confirmTagTaxonomyBootstrap(
        session: TagTaxonomyBootstrapSession,
        selectedCandidates: [TagTaxonomyCandidate]
    ) async -> String? {
        guard session.kind == .bootstrap, !selectedCandidates.isEmpty else {
            return String.l10n("batchAI.taxonomy.validation")
        }

        let normalizedCandidates = selectedCandidates.map { candidate -> TagTaxonomyCandidate in
            var copy = candidate
            copy.name = AITagSuggestionPolicy.normalizedDisplayName(candidate.name)
            return copy
        }
        let canonicalNames = normalizedCandidates.map { AITagSuggestionPolicy.canonicalKey($0.name) }
        guard canonicalNames.allSatisfy({ !$0.isEmpty }),
              Set(canonicalNames).count == canonicalNames.count
        else {
            return String.l10n("batchAI.taxonomy.validation")
        }

        let suggestionLimit = dependencies.settings.clampedAITagSuggestionCounts.maximum
        let suggestionReason = String.l10n("batchAI.taxonomy.suggestionReason")
        let preliminarySuggestions = session.suggestions(
            candidates: normalizedCandidates,
            maximumPerRepository: suggestionLimit,
            reason: suggestionReason
        )
        // 先验证本轮目标确实有命中，再创建标签实体；否则用户会看到错误，但词表已经被部分写入。
        guard preliminarySuggestions.values.contains(where: { !$0.isEmpty }) else {
            return String.l10n("batchAI.taxonomy.error.noTargetMatches")
        }

        // 用户主动确认优先于后台自动轮次；等待旧 Worker 完全退出后再创建本轮词表和草稿。
        await dependencies.batchAIQueueService.preemptAutomaticRunForManualStart()

        do {
            let existingTags = try await dependencies.tagRepository.fetchAll()
            var resolvedNamesByCanonicalKey: [String: String] = [:]
            for tag in existingTags {
                let key = AITagSuggestionPolicy.canonicalKey(tag.name)
                guard !key.isEmpty, resolvedNamesByCanonicalKey[key] == nil else { continue }
                resolvedNamesByCanonicalKey[key] = tag.name
            }

            for candidate in normalizedCandidates {
                let key = AITagSuggestionPolicy.canonicalKey(candidate.name)
                guard resolvedNamesByCanonicalKey[key] == nil else { continue }
                let tag = makeTaxonomyTag(named: candidate.name)
                try await dependencies.tagRepository.create(tag)
                resolvedNamesByCanonicalKey[key] = tag.name
            }

            let resolvedCandidates = normalizedCandidates.map { candidate -> TagTaxonomyCandidate in
                var copy = candidate
                let key = AITagSuggestionPolicy.canonicalKey(candidate.name)
                copy.name = resolvedNamesByCanonicalKey[key] ?? candidate.name
                return copy
            }
            let suggestions = session.suggestions(
                candidates: resolvedCandidates,
                maximumPerRepository: suggestionLimit,
                reason: suggestionReason
            )

            guard await dependencies.batchAIQueueService.startLocalTagReview(
                repos: session.targetRepositories,
                suggestionsByRepoID: suggestions,
                options: batchAIOptions
            ) else {
                return String.l10n("batchAI.taxonomy.error.startReview")
            }

            if batchAIOptionsPresentation?.usesSelectedRepositories == true {
                dependencies.manageMultiSelectionStore.exit()
            }
            batchAIOptionsPresentation = nil
            return nil
        } catch {
            AppLog.ai.error(
                "[batch-ai] commit local taxonomy failed: \(error.localizedDescription, privacy: .public)"
            )
            return String.l10n("batchAI.taxonomy.error.createTags")
        }
    }

    private func makeTaxonomyTag(named name: String) -> Tag {
        let now = ISO8601DateFormatter.shared.string(from: .now)
        let visual = TagAutoVisual.pick(for: name)
        return Tag(
            id: UUID().uuidString,
            name: name,
            color: visual.colorHex,
            icon: visual.iconName,
            sortOrder: 0,
            isPreset: false,
            parentId: nil,
            createdAt: now,
            updatedAt: now
        )
    }

    /// 根据入口固定本次仓库范围，并重置本轮可选操作。
    ///
    /// 生成标签是固定主任务；摘要及其上下文每轮默认关闭，避免上一轮选择或全局摘要设置
    /// 意外影响新的批量整理任务。
    private func presentBatchAIOptions(
        scope: BatchAIRepositoryScope,
        skippedTaggedCount: Int = 0
    ) async {
        AppLog.ui.info("[batch-ai-window] Requested mode=preflight")
        batchAIOptions.actions = [.tags]
        batchAIOptions.codeContextEnabledOverride = false
        batchAIOptions.externalContextEnabledOverride = false
        // 先固化本轮范围和数量，再创建 AppKit hosting tree，首帧不会读到上一轮全量状态。
        let presentation = BatchAIOptionsPresentation(
            scope: scope,
            skippedTaggedCount: skippedTaggedCount
        )
        batchAIOptionsPresentation = presentation
        let hasReusableCanonicalTag: Bool
        do {
            hasReusableCanonicalTag = try await dependencies.tagRepository.fetchAll().contains { tag in
                !AITagSuggestionPolicy.canonicalKey(tag.name).isEmpty
            }
        } catch {
            // 读取失败时不要误判为空库并进入创建流程；点击启动后会由原预检继续阻止异常路径。
            hasReusableCanonicalTag = true
            AppLog.database.error(
                "[batch-ai] inspect canonical tag library failed: \(error.localizedDescription, privacy: .public)"
            )
        }
        let context = BatchAIWorkspacePreflightContext(
            scope: presentation.scope,
            pendingCount: presentation.pendingCount(untaggedCount: viewModel.untaggedCount),
            skippedTaggedCount: presentation.skippedTaggedCount,
            requiresTaxonomyBootstrap: !hasReusableCanonicalTag
        )
        BatchAIWorkspaceWindowController.present(
            dependencies: dependencies,
            parentWindow: mainWindowReference.window,
            initialMode: .preflight(context),
            options: $batchAIOptions,
            hasUsableExternalSearchProvider: hasUsableExternalSearchProvider,
            onStart: startBatchAIIntegration,
            onConfirmTaxonomy: confirmTagTaxonomyBootstrap,
            onDismiss: dismissBatchAIOptions
        )
    }

    /// 新任务不能覆盖尚未确认的标签；两个入口共用同一条守门逻辑。
    private func requestBatchAIOptions(scope: BatchAIRepositoryScope) {
        guard scope.pendingCount(untaggedCount: viewModel.untaggedCount) > 0 else { return }
        if dependencies.batchAIQueueService.hasUnresolvedManualWork {
            presentBatchAIProgress()
        } else {
            Task { await presentBatchAIOptions(scope: scope) }
        }
    }

    /// 多选列表可能来自全部仓库、语言或其它分类；开始前必须以数据库标签关系过滤，
    /// 不能依赖列表缓存，否则用户刚添加标签后仍可能重复触发 AI 生成。
    private func requestSelectedBatchAIOptions(repositories: [Repo]) async {
        guard !repositories.isEmpty else { return }
        if dependencies.batchAIQueueService.hasUnresolvedManualWork {
            presentBatchAIProgress()
            return
        }

        let assignments: [Int64: [Tag]]
        do {
            assignments = try await dependencies.repoTagRepository.fetchAllTagAssignments()
        } catch {
            AppLog.ai.error(
                "[batch-ai] load tag assignments failed: \(error.localizedDescription, privacy: .public)"
            )
            batchAISelectionNotice = String.l10n("batch.loadTagsFailed")
            return
        }

        let eligible = BatchAIRepositoryScope.filterUntaggedRepositories(
            repositories,
            tagAssignments: assignments
        )
        let skippedTaggedCount = repositories.count - eligible.count
        guard !eligible.isEmpty else {
            batchAISelectionNotice = String.l10n("batchAI.selection.allTagged")
            return
        }
        await presentBatchAIOptions(
            scope: .selected(eligible),
            skippedTaggedCount: skippedTaggedCount
        )
    }

    /// 取消配置只清理临时任务范围，不退出多选，让用户可以继续调整勾选结果。
    private func dismissBatchAIOptions() {
        batchAIOptionsPresentation = nil
    }

    /// 队列在窗口关闭后继续运行；状态入口只重新挂载审核工作区，不创建或覆盖任务。
    private func presentBatchAIProgress() {
        AppLog.ui.info("[batch-ai-window] Requested mode=review")
        BatchAIWorkspaceWindowController.present(
            dependencies: dependencies,
            parentWindow: mainWindowReference.window,
            initialMode: .review,
            options: $batchAIOptions,
            hasUsableExternalSearchProvider: hasUsableExternalSearchProvider,
            onStart: startBatchAIIntegration,
            onConfirmTaxonomy: confirmTagTaxonomyBootstrap,
            onDismiss: dismissBatchAIOptions
        )
    }

    private var hasUsableExternalSearchProvider: Bool {
        !ExternalSearchRegistry(settings: dependencies.settings).usableProviderIDs().isEmpty
    }

    private var homePaywallBinding: Binding<ProPaywallContext?> {
        Binding(
            get: {
                paywallContext ?? translationVM.paywallContext
            },
            set: { newValue in
                if newValue == nil {
                    paywallContext = nil
                    translationVM.dismissPaywall()
                } else {
                    paywallContext = newValue
                }
            }
        )
    }

    /// 登录态变为已认证时的统一入口（冷启动恢复 / Device Flow / 账号切换）。
    ///
    /// **关键分支**（2026-06-17 dong4j 回归修复）：
    /// - `oldUserID == nil` → 会话恢复或首次登录：进程内无旧账号内存快照，**不** reset；
    ///   走本地 DB 上屏 + `performFullSyncIfStale`（5min TTL）。
    /// - `oldUserID != nil && oldUserID != user.id` → 真换账号：reset + forceRefresh + 全量 sync。
    ///
    /// `lastActivatedUserID` 去重 onChange 与 `.task` 双路径重复激活。
    private func handleAuthenticatedEntry(oldUserID: Int64?, user: GitHubUserDTO) {
        guard lastActivatedUserID != user.id else { return }
        lastActivatedUserID = user.id

        let isAccountSwitch = oldUserID != nil && oldUserID != user.id
        if isAccountSwitch {
            viewModel.resetAllStateForUserSwitch()
        }
        viewModel.setActiveUserID(user.id)
        restoreListPreferences(login: user.login)

        // Awesome 的来源选择属于账户数据库，不能混进公开 Explore 目录的启动任务。
        // 登录态发布时数据库已经完成切换；这里只恢复 SQLite 来源摘要，让侧栏数量
        // 无需等用户首次进入 Awesome 才出现，也不触发远端目录或 README 条目刷新。
        Task { @MainActor in
            await dependencies.awesomeStore.restoreCachedSidebarSources()
        }

        let wasAlreadyOnManage = selectedSidebarPage == .manage
        selectedSidebarPage = .manage
        if wasAlreadyOnManage {
            dependencies.telemetryManager.track(.manageOpened)
        }
        viewModel.selection = savedManageSelection

        if !TestEnvironment.isRunning {
            // 项目授权独立于主 OAuth 登录：先恢复 GitHub App 凭据，再启动 4h 系统后台刷新。
            // 即使未配置或未连接 GitHub App，后续刷新仍会由凭据路由安全回退到 OAuth Public。
            dependencies.userProjectSyncService.restoreAccess(userID: user.id)
            dependencies.userProjectSyncService.startBackgroundRefresh(userID: user.id)
        }

        Task { @MainActor in
            // 先显示本地数据并启动 Stars；分组网络快照不能挡住首页和主同步的启动。
            await viewModel.refreshSidebar()
            guard authSession.state.user?.id == user.id,
                  !dependencies.isChangingWorkspaceAccount,
                  dependencies.database.currentUserId == user.id else { return }

            if !isManageSelectionValid(viewModel.selection) {
                viewModel.selection = .allStars
            }

            if selectedSidebarPage == .manage {
                await viewModel.reloadItems(forceRefresh: isAccountSwitch)
                applyManageDetailSelectionPolicy()
            }

            // 本地读取期间用户仍可能切号；旧入口不得给新账号启动 Stars 或分组网络任务。
            guard authSession.state.user?.id == user.id,
                  !dependencies.isChangingWorkspaceAccount,
                  dependencies.database.currentUserId == user.id else { return }
            if isAccountSwitch {
                syncManager.performFullSync(userID: user.id)
            } else {
                syncManager.performFullSyncIfStale(userID: user.id)
            }
            await syncGitHubStarListsAndRefreshSidebar(login: user.login)
        }

        // 项目同步不阻塞 Stars 首屏。完成后只刷新项目计数；用户当前正在浏览“我的项目”
        // 时才重查中栏，并沿用 HomeViewModel 的 resetPage=false 刷新语义保留 selection/分页。
        if !TestEnvironment.isRunning {
            Task { @MainActor in
                _ = try? await dependencies.userProjectSyncService.refresh(userID: user.id)
                guard !dependencies.isChangingWorkspaceAccount,
                      authSession.state.user?.id == user.id else { return }
                viewModel.invalidateDatabaseSnapshotsForMyProjectsChange()
                await viewModel.refreshSidebar()
                if viewModel.selection == .myProjects {
                    await viewModel.reloadItems(forceRefresh: true, reason: .sync)
                    applyManageDetailSelectionPolicy()
                }
            }
        }
    }

    private var currentListPreferenceLogin: String? {
        authSession.state.user?.login
    }

    private func presentResetListPreferencesConfirmation() {
        guard let login = currentListPreferenceLogin else { return }
        listPreferencesResetLogin = login
        showsResetListPreferencesConfirmation = true
    }

    private func persistListPreference(_ value: String?, key: String) {
        settings.setListPreferenceValue(value, for: key, login: currentListPreferenceLogin)
    }

    private func restoreListPreferences(login: String) {
        if let raw = settings.listPreferenceValue(for: ListPreferenceKey.exploreMode, login: login),
           let mode = ExploreMode(rawValue: raw) {
            selectedExploreMode = mode
        } else {
            selectedExploreMode = .discover
        }
        reconcileExploreCatalogPreferences()
        restoreExploreLanguagePreference(for: selectedExploreMode, login: login)
    }

    /// 隐藏当前入口或恢复历史导航时，立即回退到第一个可见分组；Linux.do 虽复用
    /// discover 内部路由，但其显隐必须独立判断，不能跟着“发现”一起被关闭。
    private func reconcileExploreCatalogPreferences() {
        let preferences = settings.exploreCatalogPreferences
        let groupID = selectedExploreMode == .discover && dependencies.linuxDoStore.selectedSource == .linuxDo
            ? "linuxDo" : selectedExploreMode.rawValue
        if !preferences.isGroupEnabled(groupID), let first = preferences.visibleGroupIDs.first {
            dependencies.linuxDoStore.selectedSource = first == "linuxDo" ? .linuxDo : .catalog
            selectedExploreMode = ExploreMode(rawValue: first) ?? .discover
        }
        if let topic = selectedDiscoveryTopic, preferences.hiddenDiscoverTopics.contains(topic) {
            selectedDiscoveryTopic = nil
        }
        if let platform = selectedDiscoveryPlatform, preferences.hiddenDiscoverPlatforms.contains(platform) {
            selectedDiscoveryPlatform = nil
        }
    }

    /// 一级入口被隐藏时退出文章覆盖层；当前二级分类被隐藏时回到“全部主题”。
    private func reconcileDailyRadarPreferences() {
        let preferences = settings.exploreCatalogPreferences
        guard preferences.isGroupEnabled("dailyRadar") else {
            if showsDailyRadarPreview { showsDailyRadarPreview = false }
            return
        }
        if let category = dailyRadarModel.category,
           !preferences.visibleDailyRadarCategories(dailyRadarModel.availableCategories)
            .contains(where: { $0.id == category }) {
            dailyRadarModel.selectCategory(nil)
        }
    }

    private func restoreExploreLanguagePreference(for mode: ExploreMode, login explicitLogin: String? = nil) {
        let login = explicitLogin ?? currentListPreferenceLogin
        switch mode {
        case .trending:
            let raw = settings.listPreferenceValue(for: ListPreferenceKey.trendingLanguage, login: login) ?? ""
            selectedTrendingLanguage = TrendingLanguage(raw)
        case .popular, .newReleases:
            selectedDiscoveryLanguage = settings.listPreferenceValue(
                for: ListPreferenceKey.discoveryLanguage(mode),
                login: login
            )
        case .weekly:
            selectedWeeklyLanguage = settings.listPreferenceValue(for: ListPreferenceKey.weeklyLanguage, login: login)
        case .recommendations, .discover, .xProjects, .awesome:
            break
        }
    }

    /// 设置窗口已完成持久化，这里只刷新当前账号列表，不能再次弹窗或执行重置。
    private func handleListPreferencesDidReset(_ notification: Notification) {
        guard let source = notification.object as? AppSettings, source === settings,
              let login = notification.userInfo?["login"] as? String else { return }
        let currentLogin = currentListPreferenceLogin?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard login == currentLogin else { return }
        resetVisibleListPreferencesToDefault()
        Task { @MainActor in
            await viewModel.reloadItems(forceRefresh: true)
        }
    }

    private func resetListPreferencesForCurrentAccount() {
        showsResetListPreferencesConfirmation = false
        guard let login = listPreferencesResetLogin, login == currentListPreferenceLogin,
              settings.resetListViewPreferences(login: login) else { return }
        listPreferencesResetLogin = nil
        listPreferenceResetToast = String.l10n("settings.listPreferences.reset.toast")
        dependencies.telemetryManager.track(.listPreferencesReset)
    }

    private func resetVisibleListPreferencesToDefault() {
        selectedExploreMode = .discover
        selectedTrendingLanguage = .all
        selectedDiscoveryLanguage = nil
        selectedDiscoveryTopic = nil
        selectedDiscoveryPlatform = nil
        selectedWeeklyLanguage = nil

        selectedActivityCategory = .notification
        savedActivityCategory = .notification

        savedManageSelection = .allStars
        if selectedSidebarPage == .manage {
            viewModel.selection = .allStars
        }
        syncViewModelSettingsFromAppSettings()
    }

    private func syncGitHubStarListsAndRefreshSidebar(login: String) async {
        await dependencies.githubStarListSyncService.sync(login: login)
        await viewModel.refreshSidebar()
    }

    /// 校验一个 Manage 分类当前是否仍然有效（用于跨启动恢复时兜底）。
    ///
    /// - `.allStars` / `.untagged` / `.trending` 恒有效（不依赖具体数据）。
    /// - `.language` / `.tag` 依赖本地库现状：tag 被删、或某语言已无 repo（如缓存被清）时视为无效。
    ///   调用方应在 `refreshSidebar()` 之后调用，确保 `viewModel.tags` / `languageStats` 已加载。
    /// 无效时调用方回落到 `.allStars`，对应需求"获取不到之前的分类 → allStars"。
    private func isManageSelectionValid(_ item: SidebarItem) -> Bool {
        switch item {
        case .trending:
            // .trending 不是合法的 Manage 分类（属于 Trending 页），恢复时应回落 allStars
            return false
        case .allStars, .myProjects, .untagged, .library, .allLanguages,
             .smartCollectionsHome, .smartCollection:
            return true
        case .userSmartCollection(let id):
            return viewModel.userSmartCollections.contains { $0.id == id }
        case .language(let lang):
            // SidebarItem.language(nil) 对应 LanguageStat.language == ""（GitHub 无主语言）
            return viewModel.languageStats.contains { $0.language == (lang ?? "") }
        case .tag(let tagId):
            return viewModel.tags.contains { $0.id == tagId }
        case .githubStarListUngrouped:
            return true
        case .githubStarList(let id):
            return viewModel.githubStarLists.contains { $0.id == id }
        }
    }

}
