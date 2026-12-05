//
//  HomeViewModel.swift
//  Starcat
//
//  三栏主界面状态模型。
//
//  职责：
//  - 维护 Sidebar 当前选中项 + Languages 聚合
//  - 维护中栏当前的仓库列表（按 sidebar selection 或 search query 派发查询）
//  - 维护详情栏当前选中的 repo
//  - 维护搜索关键词，提供防抖触发（防抖逻辑在 View 层用 task(id:) 实现）
//
//  设计约束：
//  - @MainActor + @Observable，所有状态变更在主线程
//  - 不直接持有 GRDB writer，依赖 RepoRepositoryProtocol（D-01）
//  - 不感知 SidebarView 的渲染细节；只暴露数据与 action
//  - 列表查询是"全量加载"模式，1801 条以内性能完全够；超过 10k 再考虑游标
//

import Foundation
import Observation

/// Manage 列表重载来源。
///
/// 只记录固定枚举，不记录搜索词、repo 名称等用户数据；用于把 Instruments 区间和本地日志
/// 对齐到真实交互入口，排查一次点击是否派发了多次查询。
enum ManageReloadReason: String, Sendable {
    case selection
    case search
    case sync
    case firstPage
    case filterOrSort
    case externalMutation
    case bootstrap
    case unspecified
}

@MainActor
@Observable
final class HomeViewModel {

    // MARK: - 数据状态

    /// 当前侧边栏选中项；默认 All Stars。
    var selection: SidebarItem = .allStars {
        didSet {
            // 分类切换时清除 repo 选中状态，避免详情页显示残留数据。
            // 这覆盖了所有 selection 变化路径：
            // - 用户点击 Sidebar 行（language / tag / allStars / untagged）
            // - 代码调用 selectSidebar()
            // - Manage ↔ Trending 页面切换
            guard oldValue != selection else { return }
            #if DEBUG
            // ⏱️ 切分类性能诊断：标记 T0，后续步骤用 elapsed 测量。
            // 注意：用 .notice 而非 .info —— macOS os.Logger.info 默认只进 in-memory ring buffer，
            // Xcode console 实时输出会丢；.notice 是 always-on 级别，保证实时可见。
            Self.selectionChangeStartedAt = Date()
            AppLog.ui.notice("[switch-cat] T0 selection changed old=\(String(describing: oldValue), privacy: .private(mask: .hash)) new=\(String(describing: self.selection), privacy: .private(mask: .hash))")
            #endif
            // selection 已经变化，旧 generation 从这一刻起就失去发布资格；不能等新的 `.task(id:)`
            // 真正进入 reloadItems 后才取消，否则 SwiftUI 调度间隙仍可能让旧分类结果上屏。
            // 必须先取消旧任务，再对调知识库默认排序：sortOption.didSet 会立即创建新分类查询，
            // 如果顺序相反，这里的 cancelAll() 会误杀刚创建的新任务，列表就会停在空值或旧快照。
            reloadCoordinator.cancelAll()
            // 知识库与 All Stars 共用 sortOption：进出知识库时在「默认/最近星标」与
            // 「最近加入知识库」之间对调，避免污染用户在知识库里主动选的其它排序。
            reconcileSortOptionForKnowledgeLibraryTransition(from: oldValue, to: selection)
            if case .userSmartCollection = selection {
                // 规则会在 reloadItems 里随 collection 重新读取。
            } else {
                activeUserSmartCollectionRule = nil
                smartCollectionFilterContext = nil
            }

            // ⚡ HOM-46 性能补丁 #2（2026-06-02）：急切缓存加载（eager cache load）
            //
            // 问题：原来 `reloadItems()` 由 `.task(id: vm.selection)` 异步派发，意味着
            //   click → SwiftUI 立即用「新 selection + 旧 items」渲染一次 contentBody（耗时 100~150ms 的 List View tree
            //   构建）→ .task body 才跑到 reloadItems → 又 applyView → items 改成新值 → 再渲一次。
            //   两次 List 重建 + 两次外层 transition，是用户感受到"卡卡"的核心来源。
            //
            // 修复：在 didSet 里**同步**完成 cache 命中路径。SwiftUI 看到的下一次 body 重算就直接拿到新 items，
            //   无需"先渲一遍旧数据再修正"。普通分类切换不再立刻做后台 DB 重查；
            //   同步完成 / 标签状态变更等真实数据变动路径会用 reloadItems(forceRefresh: true) 强制刷新。
            //
            // 顺序要求：
            //   1) 先 cache 加载（applyView 设置 items / itemsRev），让数据先就位
            //   2) 再 selectedRepoID / searchQuery 清理（避免 onChange 副作用先于 items 更新跑）
            //
            // 关键约束：
            //   - didSet 内的所有 @Observable 写入会被 SwiftUI 合批到下一次 body 重算，
            //     所以多次写也只触发一次 render。
            //   - `reloadItems` 仍会被 .task 拉起，里面的 `loadFromCache` 会再调一次 applyView，
            //     此时数据完全相同，要靠 `applyView` 的 no-op 检测短路掉（见 applyView 实现）。
            if selection.isGitHubStarListContext {
                skipListRowReveal = true
                DispatchQueue.main.async { [weak self] in
                    self?.skipListRowReveal = false
                }
            }
            if effectiveGlobalFilterState.wikiAvailabilityFilter == .unknown,
               !effectiveGlobalFilterState.hasInsightsDrillDownFilters,
               let cached = listCache[selection] {
                self.rawItems = cached.rawItems
                self.statusMap = cached.statusMap
                self.libraryStateMap = cached.libraryStateMap
                self.applyView()             // items / itemsRevision 同步就位
                if self.isLoading { self.isLoading = false }
                isRefreshing = cached.isExpired
                if self.loadError != nil { self.loadError = nil }
                #if DEBUG
                AppLog.ui.notice("[switch-cat] T0' eager cache load done (items=\(self.items.count)) +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
                #endif
            } else if let databaseSnapshot = databaseSnapshotForCurrentQuery() {
                publishDatabaseSnapshot(databaseSnapshot)
                if self.isLoading { self.isLoading = false }
                isRefreshing = databaseSnapshot.isExpired
                if self.loadError != nil { self.loadError = nil }
                #if DEBUG
                AppLog.ui.notice("[switch-cat] T0' eager DB snapshot load done (items=\(self.items.count)) +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
                #endif
            } else if isKnownEmptyGitHubStarListSelection {
                // Sidebar 计数已经确认目标分组为空时，立即进入空态，避免先渲染上一组 repo。
                reloadCoordinator.cancelAll()
                clearCategoryItems()
                if self.isLoading { self.isLoading = false }
                if self.isRefreshing { self.isRefreshing = false }
                if self.loadError != nil { self.loadError = nil }
            } else {
                // 旧分类的行不能充当新分类的刷新快照。同步撤掉旧行，冷加载失败也能进入错误态。
                clearCategoryItems()
                if !self.isLoading { self.isLoading = true }
                if self.isRefreshing { self.isRefreshing = false }
                if self.loadError != nil { self.loadError = nil }
            }

            if selectedRepoID != nil { selectedRepoID = nil }
            if !searchQuery.isEmpty { searchQuery = "" }
            // 切换分类时清除临时置顶卡片：置顶语义只对「定位时所在分类」的列表有意义。
            temporaryPinnedRepo = nil
        }
    }

    /// 分类缺少可展示快照时使行、总量与分页游标同时失效，同分类刷新不走这里。
    private func clearCategoryItems() {
        rawItems = []
        filteredSorted = []
        visibleRepoTotalCount = 0
        currentPage = 1
        hasMore = false
        publishedListQuery = nil
        appendFailed = false
        statusMap = [:]
        libraryStateMap = [:]
        if !items.isEmpty {
            items = []
            itemsRevision &+= 1
        }
    }

    #if DEBUG
    /// ⏱️ 性能诊断：切分类起点时间戳。所有 [switch-cat] 日志的 elapsed 都以它为基准。
    nonisolated(unsafe) static var selectionChangeStartedAt: Date?

    /// 与 T0 的毫秒差；T0 未记录时返回 -1（理论上不该出现）。
    /// `internal`（默认访问级）让 `RepoListView.body` 也能读这个值打 elapsed。
    static var msSinceT0: Double {
        guard let t0 = selectionChangeStartedAt else { return -1 }
        return Date().timeIntervalSince(t0) * 1000
    }
    #endif

    /// 当前 UI 实际渲染的"当前页切片"。
    ///
    /// **R-07（2026-06-15）语义变化**：从"filter + sort 后的全集"改为
    /// "filteredSorted 的前 `currentPage * pageSize` 条切片"。原因是 1800+ 全量
    /// 渲染会让 SwiftUI List view-tree 构建主线程时间数百 ms，与 Weekly 同款
    /// 20 条/页客户端分页对齐后滚动 / 切详情都不再卡。
    ///
    /// 数据流向：`rawItems` →（applyView 内 filter + sort）→ `filteredSorted` →
    /// （sliceToCurrentPage）→ `items` → UI。
    ///
    /// D-04：`private(set)` 收敛——只有 ViewModel 内部 `sliceToCurrentPage()`
    /// 能改，避免外部 View 直接覆写引发状态漂移。
    private(set) var items: [Repo] = [] {
        didSet {
            rebuildLoadedRepoIndexIfNeeded(from: oldValue)
        }
    }

    /// 已加载行的 ID → 位置索引。
    ///
    /// 深分页后同一个 `ensureRepoVisible` / `selectedRepo` 查询若继续线性扫全前缀，
    /// 点击第 2,000 行仍要付出 O(loaded) 成本。这里只在纯追加时增量更新；
    /// 排序 / 过滤 / 快照替换是低频操作，重建一次即可。
    /// 注意：它只服务“当前已加载 UI 前缀”，不能当作全集索引。
    @ObservationIgnored private var loadedRepoIndexByID: [Int64: Int] = [:]

    /// R-07（2026-06-15）：当前 filter + sort 后的"全集"。
    ///
    /// 两个关键消费者：
    /// - `sliceToCurrentPage()` 从这里取 prefix 填 `items`
    /// - `RepoListView` 的 **Cmd+A / multi-select retain** 必须读这个集合
    ///   而不是 `items`（避免"只能多选当前页"的反直觉），见 `RepoListView.swift`
    ///
    /// 不暴露给真正的 UI 渲染（不用于 ForEach），只作"理论可见集合"语义。
    private(set) var filteredSorted: [Repo] = []

    /// 当前查询条件下的真实 repo 总数。
    ///
    /// 普通 Manage 列表进入 DB 分页模式后，`items` / `filteredSorted` 只代表已加载前缀。
    /// 标题、副标题这类总量展示必须读这里，由 Repository 的轻量 `COUNT(*)` 填充。
    private(set) var visibleRepoTotalCount: Int = 0

    /// 当前列表快照版本。
    ///
    /// 为什么需要它：排序切换时 `items` 里是同一批 repo，只是顺序大幅变化。
    /// 如果直接让 SwiftUI `List` 用旧 identity 做 diff，macOS 会尝试把几千行逐个 move，
    /// 这部分差分 / 隐式动画发生在主线程，表现就是排序菜单点完后 UI 卡住数秒。
    ///
    /// `RepoListView` 把这个版本号挂到 `List.id(...)` 上；每次 sliceToCurrentPage
    /// 产出新切片时版本递增，List 会按"新快照"重建，而不是做大规模 row move diff。
    ///
    /// **R-07 例外**：`loadMoreIfNeeded()` 追加下一页时**故意不 bump** revision，
    /// 让 SwiftUI 走"增量插入新行"路径保持滚动位置，与切分类 / 切排序的"整栏重建"
    /// 路径区分开（详见 `sliceToCurrentPage()` 内注释）。
    private(set) var itemsRevision: Int = 0

    /// GitHub Stars List 分组切换时让行直接显示，跳过 `listRowReveal` 的 stagger 淡入。
    ///
    /// DB 分页通常几十毫秒内返回；如果此时整页 row 随 `itemsRevision` 重播 opacity reveal，
    /// 用户会看到明显闪烁。这个旁路只覆盖仓库分组切换，排序 / 过滤仍保留原快照动画。
    private(set) var skipListRowReveal = false

    /// R-07（2026-06-15）：客户端分页 —— 当前已展示到第几页（1-based）。
    /// `items.count` ≈ `currentPage * pageSize`（最后一页可能不足）。
    private(set) var currentPage: Int = 1

    /// R-07：是否还有更多页可追加。
    /// `RepoListView` 按当前尾部可见位置决定是否请求下一页。
    private(set) var hasMore: Bool = false

    /// 自动分页统一观察的 busy 状态；数据库 append 也必须暴露，否则尾部 row 在该阶段出现后
    /// 看不到 loading 的 false 边沿，SwiftUI 就没有机会重新评估被 guard 掉的分页需求。
    var isAutomaticPaginationLoading: Bool {
        isLoading || isRefreshing || isDatabasePageAppendInFlight
    }

    var listQuery: String {
        "manage:\(activeUserID ?? 0):\(makeReloadIdentity(forceRefresh: false).hashValue)"
    }
    private(set) var publishedListQuery: String?
    private(set) var appendFailed = false
    var isAppendingListPage: Bool { isDatabasePageAppendInFlight }
    var loadedListOffset: Int { isDatabasePagingActive ? databasePageOffset : items.count }
    private var databasePageOffset = 0
    private var databasePageIDs: Set<Int64> = []
    private var pageWindows = RepoCardPageWindows<String>()

    /// 数据库 OFFSET 和内存切片使用同一中栏页大小。
    static let pageSize = ListPaginationPolicy.repoCardPageSize

    /// 中栏首屏专用数量；页大小继续保留 20，用于兼容既有页码/定位语义。
    static let initialPageSize = ListPaginationPolicy.repoCardInitialCount

    /// Manage 普通分类的数据库分页模式。
    ///
    /// 旧路径会保留 `rawItems -> filteredSorted -> items` 的全量数组派生；这对智能集合/
    /// 语义搜索仍有价值，但普通 Manage 切页不应该再为 10k+ stars 构造全集。进入本模式后：
    /// - `items` 是数据库按当前查询返回的累计页；
    /// - `filteredSorted` 仅镜像已加载 rows，避免现有详情/行渲染读到旧全集；
    /// - Cmd+A 这类全集语义改走轻量 projection（见 `selectionSnapshotsForCurrentQuery`）。
    private var isDatabasePagingActive = false

    /// DB 分页追加中的轻量互斥。
    ///
    /// 列表尾部 row 的 `.onAppear` 在快速滚动/布局回收时可能连续触发；这里避免同一个
    /// offset 被重复查询并追加两次。它不参与 UI 渲染，只保护加载管线。
    private var databaseAppendGeneration: UInt64?
    private var isDatabasePageAppendInFlight: Bool { databaseAppendGeneration != nil }

    /// W4-4 D2：原始 fetch 结果（未经 filter / sort）。
    /// `items` 是 rawItems 的派生 — sort / filter 改变时只需重跑 `applyView()` 而不必重 fetch。
    /// 私有：不暴露给 UI，保持单向流: rawItems → applyView → items → UI。
    ///
    /// 分面 revision 只在 **ID 序列真变** 时递增：SWR 后台拉到相同批次时仍会
    /// `rawItems = fetched`，若无条件 +1，内存路径（智能集合等）的
    /// `sidebarTagCounts` 会立刻变成 nil，标签墙长期停在「—」。
    private var rawItems: [Repo] = [] {
        didSet {
            let unchanged = oldValue.count == rawItems.count
                && zip(oldValue, rawItems).allSatisfy { $0.id == $1.id }
            if !unchanged {
                sidebarFacetDerivedRevision &+= 1
            }
        }
    }

    /// 当前详情选中的 repo **ID**（不是 Repo 值）。
    ///
    /// 设计：用 `Int64` 作为 SwiftUI `List(selection:)` 的 selection 类型，
    /// 而不是 `Repo` 本身。理由：
    /// - `Repo` 同时是 Identifiable + Hashable，hash 用 id；如果 Equatable 用全字段
    ///   会违反 Hashable 契约 → `List(selection:)` 写不进 binding（行点击没选中）；
    /// - 即便 == 也只用 id，用 `Int64` selection 仍然更直接：
    ///   ForEach 默认 id 即 `Repo.id`，selection 类型与 ForEach.id 完全匹配，
    ///   SwiftUI 不需要再做 tag 匹配，是最稳的写法。
    /// - selectedRepo（值）通过 computed property 从 items 派生即可。
    var selectedRepoID: Int64? {
        didSet {
            guard selectedRepoID != oldValue else { return }
            consumedRepoListScrollRequestRevision = repoListScrollRequestRevision
            requestedRepoListScrollID = nil
            guard selectedRepoID != nil else { return }
            PerformanceTracer.shared.mark(.repoDetailSelectionRequested)
        }
    }

    /// 外部传入的 Repo 对象（如 Undo Star 选中行），不在当前 Manage 列表中。
    /// 设置后 `selectedRepo` 优先返回此值。
    var externalSelectedRepo: Repo?

    /// 从外部入口（SearchCenter / Universal Link / Spotlight / 侧栏摘要任务等）跳转到
    /// 某个「当前列表尚未加载」的本地 repo 时，临时置顶在列表最顶部的卡片。
    ///
    /// 只用于「定位」：不参与分页计数、排序或数据库查询；置顶的 repo 一定不在 `items`
    /// 里（调用方先判 `items.contains`），避免与分页行重复渲染同一 id。
    /// 切换分类或开始搜索时清除；再次外部定位时直接覆盖。
    private(set) var temporaryPinnedRepo: Repo?

    /// 外部导航要求中栏定位到当前 repo 时递增。
    ///
    /// 不能只监听 `selectedRepoID`：重复打开同一个 repo 时 ID 不变，SwiftUI 不会触发
    /// `onChange`；目标页加载又可能重建 List，使一次性布尔值在行挂载前被消费。
    /// 独立 revision 让每次导航都有稳定事件，同时不影响用户手动点击列表行。
    private(set) var repoListScrollRequestRevision: UInt64 = 0
    private var consumedRepoListScrollRequestRevision: UInt64 = 0
    private var requestedRepoListScrollID: Int64?
    var hasPendingRepoListScrollRequest: Bool {
        repoListScrollRequestRevision != consumedRepoListScrollRequestRevision && requestedRepoListScrollID == selectedRepoID
    }

    /// 侧栏后台摘要等外部入口请求「展开当前详情页 AI 面板」。
    ///
    /// 用状态而不是纯 Notification：详情 overlay 随 `repo.id` 重建时，
    /// 通知可能落在旧实例上被丢掉；overlay 在 `onAppear` / onChange 消费此字段更稳。
    var pendingInlineAIPresentationRepoID: Int64?

    /// 派生：当前详情选中的 Repo 值。
    /// 找不到（filteredSorted 已变，旧 selection 还在）时返回 nil；调用方可据此显示空态。
    ///
    /// **R-07 修订**：从 `items` 切到 `filteredSorted` 查找——`items` 现在只是
    /// 当前页切片，外部跳转 / SearchCenter 选中 page 5 的 repo 时它不在 items 内
    /// 但确实在用户可见集合（filteredSorted）里。详情页能正确渲染，列表那一边
    /// 由 `ensureRepoVisible(repoId:)` 负责把 currentPage 推到对应页。
    var selectedRepo: Repo? {
        if let external = externalSelectedRepo { return external }
        if let pinned = temporaryPinnedRepo {
            // 列表已有同一仓时改用列表真源。搜索打开未 Star 仓再 Star 后，
            // 置顶快照仍是旧的 isStarred=false，但 All Stars 已含新行；
            // 列表会隐藏置顶卡改画列表行，详情必须跟着切过去，否则星星空心。
            // 仓还不在列表里时继续用置顶快照，挡住抢选第一条。
            if let live = loadedRepo(for: pinned.id) ?? filteredSorted.first(where: { $0.id == pinned.id }) {
                return live
            }
            return pinned
        }
        guard let id = selectedRepoID else { return nil }
        if let loaded = loadedRepo(for: id) { return loaded }
        return filteredSorted.first { $0.id == id }
    }

    /// O(1) 查询已加载前缀；找不到返回 nil，不隐式扩大到全集。
    private func loadedRepo(for repoId: Int64) -> Repo? {
        loadedRepoIndexByID[repoId].map { items[$0] }
    }

    /// 增量维护索引；检测到非追加变化时一次性重建。
    private func rebuildLoadedRepoIndexIfNeeded(from previous: [Repo]) {
        let current = items
        let isPureAppend = current.count > previous.count && current.starts(with: previous)
        if isPureAppend {
            for index in previous.count..<current.count {
                loadedRepoIndexByID[current[index].id] = index
            }
            return
        }
        loadedRepoIndexByID = Dictionary(
            uniqueKeysWithValues: current.enumerated().map { ($0.element.id, $0.offset) }
        )
    }

    /// 供测试与诊断核对新旧行位置；生产路径请优先使用 `loadedRepo(for:)`。
    func loadedRepoPosition(for repoId: Int64) -> Int? {
        loadedRepoIndexByID[repoId]
    }

    /// 中栏列表加载中（首次加载，无缓存可用）。
    /// D-04：`private(set)` 收敛，UI 只读不写。
    private(set) var isLoading: Bool = false

    /// 列表加载错误信息（短文案）。D-04：`private(set)` 收敛，UI 只读不写。
    private(set) var loadError: String?

    /// 是否正在后台刷新（stale-while-revalidate 模式：缓存已展示，正在拉新数据）。
    /// 用于 UI 显示"刷新中"指示（如列表顶部 mini 进度条）。
    private(set) var isRefreshing: Bool = false

    // MARK: - 列表缓存（HOM-46 优化）

    /// 列表缓存条目：包含原始 repos + 用户私有状态映射 + 缓存时间。
    /// 用于 stale-while-revalidate：切换到已访问分类时先展示缓存，后台刷新新数据。
    private struct CacheEntry {
        let rawItems: [Repo]
        let statusMap: [Int64: RepoStatus]
        let libraryStateMap: [Int64: LibraryState]
        let cachedAt: Date

        /// 缓存是否过期（5 分钟 TTL）。
        var isExpired: Bool {
            Date().timeIntervalSince(cachedAt) > 300
        }
    }

    /// 分类列表缓存字典。key = SidebarItem（enum 本身 Hashable）。
    /// 缓存搜索结果（isSearching=true）单独处理，不进此缓存。
    private var listCache: [SidebarItem: CacheEntry] = [:]

    /// 全局 Repo Pin 快照。DB 分页列表直接由 SQL 排序；这份轻量映射负责右键菜单状态，
    /// 并让 Smart Collections 等无法下推 SQLite 的列表使用同一套置顶语义。
    private var pinnedRepoTimestamps: [Int64: TimeInterval] = [:]
    private var hasLoadedRepoPins = false

    /// 数据库分页分类的查询级首屏快照。
    ///
    /// 旧 `listCache` 只按 SidebarItem 保存全量内存路径，数据库分页完成后又会主动移除它；
    /// 所以 All Stars / Untagged / Language 等高频分类 A → B → A 仍会重查 SQLite。这里缓存
    /// 已经可以直接发布给 List 的最多 40 条与 metadata，不缓存任何 SwiftUI View。
    private struct DatabaseSnapshotKey: Hashable {
        let selection: SidebarItem
        let starredHistoryWindow: ExploreHistoryWindow?
        let hideArchived: Bool
        let hideForks: Bool
        let status: String?
        let star: String
        let library: String
        let language: String
        let selectedLanguages: Set<String>
        let license: RepoLicenseFilter
        let skill: RepoSkillFilter
        let excludedLanguages: Set<String>
        let healthAvailability: String
        let openSSFAvailability: String
        let tagAvailability: String
        let readmeAvailability: String
        let indexableSourceAvailability: String
        let ragIndexState: String
        let insightsRisk: String
        let selectedTagIDs: Set<String>
        let projectAffiliation: String?
        let projectOrganization: String?
        let projectVisibility: String?
        let projectPermission: String?
        let sort: String
    }

    private struct DatabasePageSnapshot {
        let items: [Repo]
        let statusMap: [Int64: RepoStatus]
        let libraryStateMap: [Int64: LibraryState]
        let total: Int
        let hasMore: Bool
        let cachedAt: Date

        var isExpired: Bool {
            Date().timeIntervalSince(cachedAt) > 300
        }
    }

    private static let databaseSnapshotCapacity = 24
    private var databaseSnapshots: [DatabaseSnapshotKey: DatabasePageSnapshot] = [:]
    private var databaseSnapshotLRU: [DatabaseSnapshotKey] = []

    /// 派生：给定 selection 是否有可用（未过期）缓存。
    var hasCachedItems: Bool {
        guard !isSearching else { return false }
        guard effectiveGlobalFilterState.wikiAvailabilityFilter == .unknown,
              !effectiveGlobalFilterState.hasInsightsDrillDownFilters else { return false }
        if let cached = listCache[selection], !cached.isExpired {
            return true
        }
        guard let snapshot = databaseSnapshotForCurrentQuery() else { return false }
        return !snapshot.isExpired
    }

    /// 当前选中的 GitHub Stars List 是否已由 Sidebar 计数确认为空。
    ///
    /// 这里要求 Sidebar 元数据已经加载，避免启动恢复早期把“计数还没回来”误判成空。
    var isKnownEmptyGitHubStarListSelection: Bool {
        switch selection {
        case .githubStarList(let id):
            return githubStarLists.contains { $0.id == id } && (githubStarListCounts[id] ?? 0) == 0
        case .githubStarListUngrouped:
            return totalCount > 0 && githubStarListUngroupedCount == 0
        default:
            return false
        }
    }

    // MARK: - 搜索

    /// 已提交的搜索词。
    ///
    /// 该状态继续服务保存的智能集合和历史列表过滤；主窗口的新搜索入口已经统一到
    /// Search Center，不再由 toolbar 输入框逐字符写入这里。
    var searchQuery: String = ""

    /// 搜索提交序号。
    ///
    /// 即便用户用同一个 query 切换搜索模式后再次按 Return，`searchQuery` 字符串本身可能没变。
    /// 用单调递增 id 作为 HomeView `.task(id:)` 的触发源，确保“提交动作”才是搜索的真实边界。
    var searchSubmissionID: Int = 0

    /// 是否当前正在搜索（非空 + 非全空白）。
    var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 搜索模式由 AppSettings 持久化，HomeView 启动时同步进来。
    ///
    /// 放在 ViewModel 内部的原因：reloadItems 需要根据模式选择 FTS5 或 semantic 分支；
    /// Settings 仍是持久化事实源，ViewModel 只保存当前渲染会话的查询模式。
    var smartSearchMode: SmartSearchMode = .keyword

    /// 语义搜索范围。关键词搜索仍跟随当前列表上下文，避免改变既有 Manage 搜索习惯。
    var semanticSearchScope: SemanticIndexScope = .starred

    /// 是否正在构建 / 刷新语义索引。
    private(set) var isSemanticIndexing: Bool = false
    /// 刷新任务进度：已处理仓数 / 本轮总仓数。空闲时为 nil。
    private(set) var semanticIndexProgress: (processed: Int, total: Int)?
    /// 当前模型在候选仓里的向量覆盖率。Search Center 打开或刷新结束后更新。
    private(set) var semanticIndexCoverage: SemanticIndexCoverage?

    /// Search Center 底栏向量 chip：刷新中看进度，空闲看覆盖率。
    var semanticIndexFooterPhase: SemanticIndexFooterPhase {
        SemanticIndexFooterPhase.resolve(
            isIndexing: isSemanticIndexing,
            progress: semanticIndexProgress,
            coverage: semanticIndexCoverage
        )
    }

    /// 最近一次语义搜索结果的 repo id → 命中信息。
    /// UI 行只通过 `semanticHit(for:)` 读取，不直接操作字典，避免把语义搜索状态扩散到 View。
    private var semanticHitMap: [Int64: SemanticSearchHit] = [:]

    var isSemanticSearching: Bool {
        isSearching && smartSearchMode == .semantic
    }

    /// 语义搜索 query 正在跑（补齐向量 + query embedding + 算分）。
    ///
    /// 不复用 `isSemanticIndexing`：那是工具栏「刷新语义索引」的确定进度。
    /// 这里跟 `isLoading` 对齐，是因为 `reloadItems` 在搜索路径上会立刻把 loading 打开，
    /// 直到 `SemanticSearchService.search()` 返回才关掉；UI 用它驱动胶囊右侧忙态环。
    var isSemanticQueryInFlight: Bool {
        isSemanticSearching && isLoading
    }

    // MARK: - Sidebar 数据

    /// 全部 stars 数（Sidebar "全部 Stars" 行计数）。D-04：`private(set)` 收敛。
    private(set) var totalCount: Int = 0

    /// 当前账号在本机自然日内新增、且仍保留 Star 的仓库数；不跟随中栏筛选。
    private(set) var todayStarCount: Int = 0

    /// Star 操作、同步与切账号可能交错，只允许最后一次统计发布结果。
    @ObservationIgnored private var starCountsGeneration: UInt64 = 0

    /// 当前登录用户可访问的个人 / 组织项目数量。
    private(set) var myProjectsCount: Int = 0

    /// 项目筛选菜单使用的可选值，不包含 Repo 内容。
    private(set) var projectFilterOptions: ProjectFilterOptions = .empty

    /// “我的项目”查询必须显式携带当前 GitHub 用户 ID，不能只依赖当前数据库路径。
    private(set) var activeUserID: Int64?

    /// 未打标签数（Sidebar "未分类" 行计数）。D-04：`private(set)` 收敛。
    private(set) var untaggedCount: Int = 0

    /// Starcat 私有知识库数量（Sidebar "知识库" 行计数）。
    ///
    /// 口径固定为当前账号下 `libraryState == .inLibrary` 的 repo 总数，不叠加中栏
    /// 搜索、标签、语言或状态过滤；这样它和 "全部仓库 / 未分类" 一样表达基础分类规模。
    private(set) var libraryCount: Int = 0

    /// Languages 聚合（Sidebar Languages 组）。D-04：`private(set)` 收敛。
    private(set) var languageStats: [LanguageStat] = []

    /// 查询身份随分类、筛选和数据刷新变化；分页追加不改变分面统计。
    struct SidebarFacetQuery: Equatable {
        let selection: SidebarItem
        let scope: RepoListScope?
        var filters: RepoListFilters
        let searchQuery: String
        let interestedLanguages: [String]
        let dataRevision: Int
        let derivedRevision: Int
        let isLoading: Bool

        /// 标签计数忽略自身勾选；只改标签时旧数字仍有效。
        var tagCountQuery: Self {
            var query = self
            query.filters.selectedTagIDs = []
            return query
        }

        /// 语言计数忽略左侧单选语言；切换语言时复用仍有效的数字，避免闪回占位符。
        ///
        /// 全局多选语言保存在 `selectedLanguages`，这里故意只清空 `language`，
        /// 因为全局语言、标签和其他筛选仍会真实改变这组计数。
        var languageCountQuery: Self {
            var query = self
            query.filters.language = .all
            return query
        }
    }

    private(set) var sidebarFacetDataRevision = 0
    private var sidebarFacetDerivedRevision = 0
    private var sidebarFacetSnapshot: (query: SidebarFacetQuery, counts: RepoListFacetCounts)?

    var sidebarFacetQuery: SidebarFacetQuery {
        let scope = currentRepoListScopeForDatabasePaging()
        let usesMemory = scope == nil || (isSearching && selection != .myProjects)
        return SidebarFacetQuery(
            selection: selection, scope: scope,
            filters: currentRepoListFiltersForDatabasePaging(), searchQuery: searchQuery,
            interestedLanguages: interestedLanguages, dataRevision: sidebarFacetDataRevision,
            derivedRevision: usesMemory ? sidebarFacetDerivedRevision : 0,
            isLoading: usesMemory && (isLoading || isDatabasePagingActive)
        )
    }

    /// 等待当前查询时不展示上一分类的数字；视图用占位符区分「待加载」和真实的 0。
    var sidebarFacetCounts: RepoListFacetCounts? {
        guard sidebarFacetSnapshot?.query == sidebarFacetQuery else { return nil }
        return sidebarFacetSnapshot?.counts
    }

    /// 许可证候选来自完整来源，不依赖当前筛选后的计数。
    /// 计数必须在条件改变时立即失效，但不能因此把仍有效的标签清空再异步补回，
    /// 否则标签墙会收缩、重排并丢失滚动位置。这里只放宽候选项的展示有效性，
    /// 不复用旧计数；切换分类、搜索或真实数据版本后仍拒绝旧来源。
    var sidebarLicenseOptions: [String] {
        let query = sidebarFacetQuery
        guard let snapshot = sidebarFacetSnapshot,
              snapshot.query.selection == query.selection,
              snapshot.query.scope == query.scope,
              snapshot.query.searchQuery == query.searchQuery,
              snapshot.query.dataRevision == query.dataRevision else { return [] }
        return snapshot.counts.licenses
    }

    /// 复用仍有效的标签计数，避免每次勾选都经历「数字 → 占位 → 同一个数字」。
    /// 无标签范围只禁用交互，数字仍展示全账号 Star 标签总量，避免置灰时误显示为 0。
    var sidebarTagCounts: [String: Int]? {
        guard canFilterByTags else { return tagCounts }
        guard let snapshot = sidebarFacetSnapshot,
              snapshot.query.tagCountQuery == sidebarFacetQuery.tagCountQuery else { return nil }
        return snapshot.counts.tags
    }

    /// 复用仍有效的语言计数，避免每次切换左侧语言都经历「数字 → 横杠 → 同一个数字」。
    var sidebarLanguageStats: [LanguageStat]? {
        guard let snapshot = sidebarFacetSnapshot,
              snapshot.query.languageCountQuery == sidebarFacetQuery.languageCountQuery else { return nil }
        return snapshot.counts.languages
    }

    /// “全部语言”与逐语言行共用同一份有效性判断，避免一处保留数字、另一处仍闪横杠。
    var sidebarLanguageTotal: Int? {
        sidebarLanguageStats.map { $0.reduce(0) { $0 + $1.count } }
    }

    /// 仅用于数字区域的宽度上界，不作为当前筛选计数展示。
    private(set) var sidebarTagCountUpperBounds: [String: Int] = [:]

    /// 当前范围不允许用标签筛选时禁用交互，但仍展示全账号 Star 标签总量（置灰），
    /// 避免「智能集合首页 / 未分类」误显示成空墙或全 0。
    var canFilterByTags: Bool {
        switch selection {
        case .untagged, .smartCollectionsHome, .smartCollection(.noTags):
            return false
        default:
            return true
        }
    }

    /// SwiftUI task(id:) 会取消上一请求；返回时再核对身份，拦住不响应取消的数据库读取。
    func refreshSidebarFacetCounts() async {
        let query = sidebarFacetQuery
        guard !query.isLoading else { return }
        do {
            let counts: RepoListFacetCounts
            if let scope = query.scope, !isSearching || selection == .myProjects {
                counts = try await repository.fetchListFacetCounts(scope: scope, filters: query.filters)
            } else {
                // Wiki、搜索和智能集合已有完整候选集；复用列表过滤，绝不能拿分页 items 计数。
                let languageRepos = computeFilteredSorted(ignoringSidebarLanguage: true, sortResults: false)
                let tagRepos = computeFilteredSorted(ignoringSelectedTags: true, sortResults: false)
                let languages = Dictionary(grouping: languageRepos, by: { $0.language ?? "" })
                    .map { LanguageStat(language: $0.key, count: $0.value.count) }
                    .sorted { $0.language < $1.language }
                var tags: [String: Int] = [:]
                for repo in tagRepos {
                    for tagID in repoTagsMap[repo.id] ?? [] { tags[tagID, default: 0] += 1 }
                }
                counts = RepoListFacetCounts(languages: languages, tags: tags, licenses: RepoLicenseFilter.options(rawItems.map(\.license)))
            }
            guard !Task.isCancelled, sidebarFacetQuery == query else { return }
            sidebarFacetSnapshot = (query, counts)
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.database.error("Sidebar facet counts failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 知识库集合专用语言聚合。
    ///
    /// Sidebar 的 `languageStats` 必须继续保持 GitHub starred 口径；这里单独维护
    /// `library_state = in_library` 范围，避免未 star 但已入库的 repo 语言在筛选菜单里消失。
    private(set) var knowledgeLanguageStats: [LanguageStat] = []

    /// 左侧语言分类的一行（不含「全部」，全部走独立 allLanguagesRow）。
    /// 固定顺序：未分类 → 其他 → 感兴趣语言；每行映射一个 `RepoLanguageFilter` 单选目标。
    enum SidebarLanguageRow: Identifiable, Equatable {
        case uncategorized(count: Int)
        case other(count: Int)
        case language(name: String, count: Int)

        var id: String {
            switch self {
            case .uncategorized: return "__uncategorized__"
            case .other: return "__other__"
            case .language(let name, _): return name
            }
        }

        /// 点击该行要写入的左侧单选语言筛选。
        var filter: RepoLanguageFilter {
            switch self {
            case .uncategorized: return .uncategorized
            case .other: return .other
            case .language(let name, _): return .language(name)
            }
        }

        var count: Int {
            switch self {
            case .uncategorized(let count), .other(let count), .language(_, let count):
                return count
            }
        }

        /// 渲染标题：未分类沿用英文原词（与 LanguageStat 一致），其他走 i18n，语言走短名。
        var title: String {
            switch self {
            case .uncategorized: return "Uncategorized"
            case .other: return String.l10n("sidebar.languages.other")
            case .language(let name, _): return LanguageDisplayName.shortened(for: name)
            }
        }
    }

    /// 左侧语言分类行（不含「全部」）。将当前范围的计数按设置中的候选语言重分组。
    /// count = 0 的感兴趣语言也保留，避免用户误以为设置被丢。
    var sidebarLanguageRows: [SidebarLanguageRow] {
        let interestedSet = Set(interestedLanguages.map { $0.lowercased() })
        var uncategorizedCount = 0
        var otherCount = 0
        var interestedCountByLowercased: [String: Int] = [:]

        for stat in sidebarLanguageStats ?? [] {
            let name = stat.language
            if name.isEmpty {
                uncategorizedCount = stat.count
            } else if interestedSet.contains(name.lowercased()) {
                interestedCountByLowercased[name.lowercased()] = stat.count
            } else {
                otherCount += stat.count
            }
        }

        var rows: [SidebarLanguageRow] = []
        rows.append(.uncategorized(count: uncategorizedCount))
        for language in interestedLanguages {
            let count = interestedCountByLowercased[language.lowercased()] ?? 0
            rows.append(.language(name: language, count: count))
        }
        rows.append(.other(count: otherCount))
        return rows
    }

    /// W4 A6：用户自定义标签列表（Sidebar Tags 组）。
    private(set) var tags: [Tag] = []
    /// W4 A6：tagId → starred repo count（Sidebar Tags 行右侧计数）。
    private(set) var tagCounts: [String: Int] = [:]
    /// GitHub Stars List 列表（Sidebar「仓库分组」）。
    private(set) var githubStarLists: [GitHubStarList] = []
    /// GitHub list id → starred repo count。
    private(set) var githubStarListCounts: [String: Int] = [:]
    /// 虚拟「未分组」计数。
    private(set) var githubStarListUngroupedCount: Int = 0
    private(set) var githubStarListAccessibleUngroupedCount: Int = 0
    /// 确定性 GitHub 限制导致的跨轮次跳过集合；预检和多选入口只读这份 Sidebar 快照。
    private(set) var githubStarListAIAutoIgnoredRepoIDs: Set<Int64> = []
    /// repo id → GitHub List ids。右键菜单只读这份随 Sidebar 一起刷新的快照，
    /// 避免 View 构建期间逐行访问数据库，也避免把多对多关系误判成唯一归属。
    private(set) var githubStarListIDsByRepo: [Int64: Set<String>] = [:]
    /// list id → Starcat 私有 AI 规则。只缓存是否存在有效规则等 Sidebar 展示所需状态，
    /// 真正运行时仍由 Sheet 重新读取并冻结快照，避免编辑期间使用过期上下文。
    private(set) var githubStarListAIRulesByListID: [String: GitHubStarListAIRule] = [:]
    /// 用户自定义智能集合。内置集合由 `SmartCollectionKind` 提供，不入库。
    private(set) var userSmartCollections: [UserSmartCollection] = []
    /// Release 时间线入口右侧计数：只统计当前激活订阅，已取消订阅的保留行不计入。
    private(set) var releaseSubscriptionCount: Int = 0

    // MARK: - HOM-179：标签墙多选过滤

    /// HOM-179：标签墙多选过滤（OR 逻辑）。
    ///
    /// 与 `selection` 的关系（用户口径，2026-06-07）：
    /// - **selectedTagIds 内部多个标签**：OR —— 命中任意一个即保留
    ///   （示例：选 tag1 + tag2 → 显示 tag1 或 tag2 的 repo）
    /// - **selectedTagIds 与 selection（Languages / All Stars / Untagged）**：AND
    ///   （示例：Java + tag1 + tag2 → 必须是 Java 且至少有 tag1 或 tag2）
    ///
    /// 实现方式：
    /// - 不入 `selection`，独立成 filter；selection 仍然只决定 base set
    /// - `applyView()` 在 base set 上做 OR 过滤（用 `repoTagsMap` 查 repo→tagIds）
    /// - 这样切 Languages 也保持已选 tags（AND 组合自然成立）
    /// - didSet 触发 `applyView()` 而非 `reloadItems()`，因为 base set 没变，只是过滤结果变了
    var selectedTagIds: Set<String> = [] {
        didSet {
            guard oldValue != selectedTagIds else { return }
            guard !isHydratingManageFilters else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// HOM-179：repo → 它拥有的 tagIds。
    /// `applyView()` 用这张表做 OR 过滤；`refreshSidebar()` 一次拉全量并刷新。
    /// 之所以走"全量内存映射 + 客户端过滤"而非"为每次切换查 IN/OR SQL"：
    /// - 总量 1801 repos × 平均 ~3 tags = 几千条映射，内存占用可忽略（<100KB）
    /// - 切 Languages / 勾 / 取消标签时不发起 DB 查询，UI 即时响应
    /// - 与现有 `statusMap` 走的"全表加载到字典 + applyView 过滤"路径完全一致
    private var repoTagsMap: [Int64: Set<String>] = [:] {
        didSet {
            // 全部本地关联包含未 Star 的知识库 / 项目；在数据刷新时一次计算，点击不重算。
            var counts: [String: Int] = [:]
            for tagIDs in repoTagsMap.values {
                for tagID in tagIDs { counts[tagID, default: 0] += 1 }
            }
            sidebarTagCountUpperBounds = counts
        }
    }

    /// Wiki availability 的批量只读快照。缺失 key 明确表示“尚未探测”，不能当成 missing。
    /// 文件 IO / JSON decode 由 `WikiAvailabilitySnapshotLoader` 在主线程外完成。
    private var wikiAvailabilityMap: [Int64: Bool] = [:]

    /// 当前项目页已加载行的关系与本机历史派生值；列表分页时按可见页批量查询。
    private var projectRelations: [Int64: UserProject] = [:]
    private var projectStarGrowth30Days: [Int64: Int] = [:]

    /// Health 排序 / 筛选用的本地快照缓存，只在用户启用相关控制时读取。
    /// 普通列表仍走既有路径，避免每次切分类都额外查 repo_health_snapshots。
    private var healthSortSnapshots: [Int64: RepoHealthSnapshot] = [:]

    /// OpenSSF 排序 / 筛选用的本地分数缓存，只在用户启用相关控制时读取。
    /// 与 Health 一样延迟加载，避免普通列表切换时额外查 open_ssf_scores。
    private var openSSFSortScores: [Int64: Double] = [:]

    // MARK: - 多选模式
    //
    // W12 toolbar PR-5（2026-06-12）：原 W4 A5 的 `isMultiSelectMode` / `multiSelectedRepoIDs`
    // / `enterMultiSelectMode` / `exitMultiSelectMode` / `toggleMultiSelectMode` 已全部迁移到
    // `AppDependencies.manageMultiSelectionStore`（与 trending/weekly/activity 同款 MultiSelectionStore）。
    //
    // 迁移动因：4 个分类多选交互完全统一（点击 toggle / Cmd+A 全选 / 退出 / 视觉），由 dong4j
    // grill-me 拍板 A 路线。原来在 viewModel 内的 `formIntersection(visibleIDs)` 清理逻辑也下移到
    // RepoListView 的 `.onChange(of: itemsRevision)` 调 `store.retain(visibleIDs:)`，view 层主导
    // store 生命周期（A2 路线），避免 viewModel 重新持 store 引用造成耦合。

    // MARK: - 排序（W4-4 D1）

    /// 列表排序选项。
    /// 由 RepoListView 通过 onChange 与 AppSettings.repoSortOption 双向同步,
    /// 持久化在 settings 层；ViewModel 这边只关心"用户选了 → items 立刻按新顺序展示"。
    /// didSet 触发 in-memory transformation，避免重复访问数据库。
    var sortOption: RepoSortOption = .starredAtDesc {
        didSet {
            guard oldValue != sortOption else { return }
            guard !isHydratingManageFilters else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    // MARK: - 过滤（W4-4 D2）

    /// 是否隐藏 Archived 仓库。与 AppSettings.hideArchived 双向同步。
    var hideArchived: Bool = false {
        didSet {
            guard oldValue != hideArchived else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// 是否隐藏 Fork 仓库。与 AppSettings.hideForks 双向同步。
    var hideForks: Bool = false {
        didSet {
            guard oldValue != hideForks else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    // MARK: - 状态过滤（W4-4 D3）

    /// 按状态过滤。`nil` 表示"全部"。
    /// 与 AppSettings.statusFilter 双向同步，持久化到 UserDefaults。
    var statusFilter: RepoStatus? = nil {
        didSet {
            guard oldValue != statusFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// toolbar 全局 Star 状态筛选。`.all` 表示不收窄范围。
    var starFilter: RepoStarFilter = .all {
        didSet {
            guard oldValue != starFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// 按 Starcat 私有知识库状态过滤。`.all` 表示不收窄范围。
    ///
    /// 这是 Manage/list 级别过滤器，不改变当前 Sidebar 选择；例如 All Stars + 已入库
    /// 只看已 star 且已入库的交集，Smart Collections -> 知识库 + 未入库自然为空。
    var libraryFilter: RepoLibraryFilter = .all {
        didSet {
            guard oldValue != libraryFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// Manage/Smart Collections 列表语言过滤。`.all` 表示不按语言收窄。
    var repoLanguageFilter: RepoLanguageFilter = .all {
        didSet {
            guard oldValue != repoLanguageFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView(preservingSidebarLanguageCounts: true)
        }
    }

    /// “我的项目”专属维度。离开该 scope 后保留会话内选择，但查询层完全忽略，
    /// 所以不会污染 Stars、知识库或 Smart Collections。
    var projectAffiliationFilter: ProjectAffiliation? {
        didSet {
            guard oldValue != projectAffiliationFilter, !isHydratingManageFilters else { return }
            guard selection == .myProjects else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    var projectOrganizationFilter: String? {
        didSet {
            guard oldValue != projectOrganizationFilter, !isHydratingManageFilters else { return }
            guard selection == .myProjects else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    var projectVisibilityFilter: ProjectVisibility? {
        didSet {
            guard oldValue != projectVisibilityFilter, !isHydratingManageFilters else { return }
            guard selection == .myProjects else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    var projectPermissionFilter: ProjectPermission? {
        didSet {
            guard oldValue != projectPermissionFilter, !isHydratingManageFilters else { return }
            guard selection == .myProjects else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// toolbar 全局语言筛选，多选为空表示不过滤。
    var globalFilterLanguages: [String] = [] {
        didSet {
            guard oldValue != globalFilterLanguages else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// 许可证在 SQL 分页和完整候选集派生中都生效；修改时按新身份重查。
    var licenseFilter: RepoLicenseFilter = .all {
        didSet {
            guard oldValue != licenseFilter, !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    var skillFilter: RepoSkillFilter = .any {
        didSet {
            guard oldValue != skillFilter, !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }
    /// 由主窗口注入共享索引，搜索与非 SQL 集合也消费相同识别事实。
    @ObservationIgnored var repoSkillStore: RepoSkillStore?

    /// 设置页「感兴趣的语言」镜像。左侧语言分类与 `.other` 过滤都依赖它；
    /// 由 HomeView 从 AppSettings 单向同步（启动 + onChange），ViewModel 本身不持有 settings。
    /// 变化时只有左侧语言筛选是 `.other` 才 refilter——排除集合变了，列表结果才可能变。
    var interestedLanguages: [String] = [] {
        didSet {
            guard oldValue != interestedLanguages else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            guard repoLanguageFilter == .other else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// toolbar 全局 Wiki 状态筛选。
    var wikiAvailabilityFilter: RepoSignalAvailabilityFilter = .unknown {
        didSet {
            guard oldValue != wikiAvailabilityFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// toolbar 全局 Health 分数状态筛选。
    var healthAvailabilityFilter: RepoSignalAvailabilityFilter = .unknown {
        didSet {
            guard oldValue != healthAvailabilityFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    /// toolbar 全局 OpenSSF 分数状态筛选。
    var openSSFAvailabilityFilter: RepoSignalAvailabilityFilter = .unknown {
        didSet {
            guard oldValue != openSSFAvailabilityFilter else { return }
            guard !isHydratingManageFilters, !isApplyingGlobalFilterState else { return }
            reloadOrApplyCurrentManageView()
        }
    }

    // MARK: - 语义搜索阈值（HOM-197，2026-06-13 dong4j）

    /// AI 语义搜索结果过滤阈值（cosine similarity 分数，0.0 - 1.0）。
    ///
    /// 与 `AppSettings.aiSemanticSearchScoreThreshold` 单向同步（settings → vm）：
    /// `HomeView` 在 `.task` 内初始化 + `.onChange(of: settings.…)` 监听更新，
    /// 与 `sortOption` / `hideArchived` / `hideForks` / `statusFilter` 同款机制。
    ///
    /// `nil` = 不启用过滤（兜底语义，理论上 HomeView 必然注入 settings 值，
    /// 留 nil 是为单测 / Preview 场景能直接 new HomeViewModel 而不依赖 AppSettings）。
    ///
    /// didSet 触发 applyView()：用户拖滑杆 → settings 写盘 → HomeView .onChange
    /// → 写入这里 → didSet → applyView → items 即时按新阈值重过滤。
    /// 整条路径**不调 embedding API**，详见 applyView() 内 HOM-197 分支注释。
    var semanticScoreThreshold: Double? = nil {
        didSet {
            guard oldValue != semanticScoreThreshold else { return }
            applyView()
        }
    }

    /// reloadItems 时一并拉的 repo→status 映射。
    /// 用 dict 而非每行查询避免 N+1;applyView 直接读取做过滤。
    ///
    /// **可见性策略**（v2，2026-06-12）：从 `private` 升为 `private(set)`，
    /// 让 `RepoListView` 在构造 `RepoCardViewData.readStatus` 时能读取本字段。
    /// `@Observable` 在 view body 里读 dict 会订阅整个 dict 的变更，详情页
    /// 改 status 后通过 `applyStatusChange(...)` 局部更新 dict → SwiftUI
    /// 触发 List 重渲染 → row 角标即时刷新。
    private(set) var statusMap: [Int64: RepoStatus] = [:]

    /// repoId -> 私有知识库状态。
    ///
    /// 列表筛选需要把“没有 repo_notes 行”视为未入库；因此字典只保存显式状态，
    /// 读取时统一用 `.outsideLibrary` 兜底，和数据库 `NOT EXISTS in_library` 语义一致。
    private(set) var libraryStateMap: [Int64: LibraryState] = [:]

    /// `RepoListView` 渲染 row 时读取本方法填充 `RepoCardViewData.readStatus`。
    ///
    /// 没在 statusMap 里的 repoId 返回 `.unread`（implicit unread）——
    /// 这与 `applyView()` 状态过滤的 `statusMap[id] ?? .unread` 默认行为一致：
    /// `repo_notes` 表没行 == 用户从没打开过详情页 == 未读。
    ///
    /// 该方法只在 Manage 列表 row 渲染时调用，4 场景中只有 Manage 在用，
    /// 因此可以安全返回非 nil（trending/weekly/activity 不走本路径）。
    func readStatus(for repoId: Int64) -> RepoStatus {
        statusMap[repoId] ?? .unread
    }

    func libraryState(for repoId: Int64) -> LibraryState {
        libraryStateMap[repoId] ?? .outsideLibrary
    }

    /// Repo Pin 是全局用户状态：同一个仓库在任意 Manage 分类里都显示相同菜单状态。
    func isRepoPinned(_ repoId: Int64) -> Bool {
        pinnedRepoTimestamps[repoId] != nil
    }

    /// 数据库切换后丢弃旧库的 Repo Pin 快照。
    ///
    /// 冷启动恢复登录时，AuthSession 可能先用缓存用户资料展示 HomeView，再把数据库从
    /// `_anonymous` 切到真实用户目录。若不在 `databaseScopeRevision` 变化时失效这份快照，
    /// 首次匿名库查询会把 `hasLoadedRepoPins` 永久置为 true，后续就不会读取用户库。
    func invalidateRepoPinsForDatabaseChange() {
        pinnedRepoTimestamps = [:]
        hasLoadedRepoPins = false
    }

    /// 更新 Repo Pin，并立即刷新当前 Manage 列表的顺序。
    ///
    /// 搜索期间只更新菜单状态，不改变当前搜索结果顺序；退出搜索后的常规列表会使用新顺序。
    func setRepoPinned(repoId: Int64, pinned: Bool) async throws {
        let pinnedAt = pinned ? Date() : nil
        try await repository.setPinned(repoId: repoId, pinnedAt: pinnedAt)

        if let pinnedAt {
            pinnedRepoTimestamps[repoId] = pinnedAt.timeIntervalSince1970
        } else {
            pinnedRepoTimestamps.removeValue(forKey: repoId)
        }
        hasLoadedRepoPins = true

        // Pin 会影响所有 Manage 分类的顺序，旧快照即使成员相同也不能继续复用。
        listCache.removeAll()
        clearDatabaseSnapshots()

        guard !isSearching else { return }
        if currentRepoListScopeForDatabasePaging() != nil {
            await reloadItems(forceRefresh: true, reason: .externalMutation)
        } else {
            // Smart Collections 走内存派生路径。直接 applyView，避免 reloadItems 的
            // “repo IDs 未变化”优化跳过这次纯顺序更新。
            applyView(resetPage: false)
        }
    }

    /// 首次列表加载时读取一次全局 Pin 快照；失败不阻断 repo list，后续 reload 会重试。
    private func loadRepoPinsIfNeeded() async {
        guard !hasLoadedRepoPins else { return }
        do {
            pinnedRepoTimestamps = try await repository.fetchPinnedRepoTimestamps()
            hasLoadedRepoPins = true
        } catch {
            AppLog.database.warning("Repo Pin snapshot load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 知识库状态写入成功后的本地同步入口。
    ///
    /// Repository 成功后才调用这里，避免乐观更新。知识库列表有 SWR 缓存，任何
    /// libraryState **真实变化**都必须先失效相关缓存；否则用户从其它页面加入知识库后再点
    /// Sidebar「知识库」，会命中旧缓存，必须手动刷新才看到新卡片。
    ///
    /// 状态未变时必须 no-op：详情页打开时曾误把「只读 libraryState」也打进这条路径，
    /// 在 `.library` 分类下会无条件整页重查列表（见 RepoDetailScaffold.loadLibraryState）。
    func applyLibraryStateChange(repoId: Int64, state: LibraryState) {
        guard libraryStateMap[repoId] != state else { return }
        invalidateLibraryDerivedCaches()
        libraryStateMap[repoId] = state
        patchDatabaseSnapshotMetadata(repoId: repoId, libraryState: state)
        guard selectionNeedsReloadAfterLibraryStateChange else { return }
        reloadOrApplyCurrentManageView()
    }

    /// 清理所有直接依赖 `libraryState == .inLibrary` 的列表缓存。
    ///
    /// `.library` 是 Sidebar 基础分类；`.smartCollection(.library)` 是原系统集合入口；
    /// `.smartCollection(.outsideLibraryStars)` 的结果与入库状态相反，也必须同步失效。
    private func invalidateLibraryDerivedCaches() {
        sidebarFacetDataRevision &+= 1
        listCache.removeValue(forKey: .library)
        listCache.removeValue(forKey: .smartCollection(.library))
        listCache.removeValue(forKey: .smartCollection(.outsideLibraryStars))
        removeDatabaseSnapshots { key in
            if key.library != RepoLibraryFilter.all.rawValue { return true }
            switch key.selection {
            case .library, .smartCollection(.library), .smartCollection(.outsideLibraryStars):
                return true
            default:
                return false
            }
        }
    }

    private var selectionNeedsReloadAfterLibraryStateChange: Bool {
        if effectiveGlobalFilterState.libraryFilter != .all { return true }
        switch selection {
        case .library, .smartCollection(.library), .smartCollection(.outsideLibraryStars):
            return true
        default:
            return false
        }
    }

    /// 详情页修改 status 后由 `NotificationCenter.repoStatusDidChange` 触发，
    /// 局部更新 statusMap 让 row 角标即时刷新。
    ///
    /// 单条 dict 写入是 O(1) 的；不调 `applyView()` 因为状态过滤未生效时（statusFilter == nil）
    /// 仅角标可见性变，List 的 items 序列不变；若 statusFilter == status，需要 applyView
    /// 让该 row 进入 / 退出过滤集合 —— 这里统一调 applyView，让逻辑更直观。
    fileprivate func applyStatusChange(repoId: Int64, status: RepoStatus) {
        guard statusMap[repoId] != status else { return }
        statusMap[repoId] = status
        removeDatabaseSnapshots { $0.status != nil }
        patchDatabaseSnapshotMetadata(repoId: repoId, status: status)
        // 未启用状态过滤时，只需要让 row 角标刷新；重查分页列表反而可能把尚未落库的
        // 通知状态覆盖回旧值。只有状态过滤生效时，才需要重新计算该 repo 是否仍可见。
        guard effectiveGlobalFilterState.statusFilter != nil else { return }
        // R-07：详情页改 status 不应抢用户滚动位置，传 resetPage: false。
        if isDatabasePagingActive {
            Task { [weak self] in
                await self?.reloadItems(forceRefresh: true)
            }
        } else {
            applyView(resetPage: false)
        }
    }

    /// 订阅 `.repoStatusDidChange` 通知，让详情页改 status 后主列表角标即时刷新（v2，2026-06-12）。
    ///
    /// **调用方**：`RepoListView` 在 `.task` 里调用，与 view lifetime 绑定（view 退出 task cancel）。
    /// **关键约束**：
    /// - for-await-in 是 AsyncSequence 标准模式（与 `RepoNotesSection` 监听 `.readmeDidLoad` 同源）
    /// - Task.isCancelled 保证 view 退出后立即跳出循环
    /// - userInfo 解析失败（payload 不全）则忽略；不抛错（避免一次坏 post 中断整个 observer）
    /// - 用 `RepoStatus.parse(_:)` 保证 v1 旧值兼容（理论上发射方都用 v2 值，但守一手）
    func observeRepoStatusChanges() async {
        let stream = NotificationCenter.default.notifications(named: .repoStatusDidChange)
        for await note in stream {
            guard !Task.isCancelled else { break }
            guard let repoId = note.userInfo?["repoId"] as? Int64,
                  let statusRaw = note.userInfo?["status"] as? String else { continue }
            let status = RepoStatus.parse(statusRaw)
            applyStatusChange(repoId: repoId, status: status)
        }
    }

    /// 订阅 `.repoLibraryStateDidChange`，把所有入口的知识库状态变化收口到同一条刷新链。
    ///
    /// 事件由 Repository 在写库成功后发出；这里负责更新本地 map、失效知识库相关缓存、
    /// 刷新 Sidebar 计数，并在当前列表受影响时重查当前页。
    ///
    /// **必须**在 `HomeView` 生命周期订阅，不能挂在中栏 `List` 上——空库时空态没有 List，
    /// RAG / Search Center 入库后 Sidebar「知识库」数量就永远停在 0。
    func observeRepoLibraryStateChanges() async {
        let stream = NotificationCenter.default.notifications(named: .repoLibraryStateDidChange)
        for await note in stream {
            guard !Task.isCancelled else { break }
            guard let repoId = note.userInfo?["repoId"] as? Int64,
                  let raw = note.userInfo?["libraryState"] as? String else { continue }
            applyLibraryStateChange(repoId: repoId, state: LibraryState.parse(raw))
            await refreshSidebar()
        }
    }

    /// 持久化层统一发布变更，外部保存/删除与窗口内操作共享原有列表重载路径。
    func observeSmartCollectionChanges() async {
        let stream = NotificationCenter.default.notifications(named: .smartCollectionsDidChange)
        for await note in stream {
            guard !Task.isCancelled else { break }
            guard let collectionID = note.userInfo?["collectionID"] as? String else { continue }
            await refreshSidebar()
            guard case .userSmartCollection(let selectedID) = selection, selectedID == collectionID else { continue }
            if !userSmartCollections.contains(where: { $0.id == selectedID }) {
                selection = .allStars
            }
            await reloadItems(forceRefresh: true)
        }
    }

    /// 一次跨窗口跳转对应一份临时筛选；anchor 约束它只能活在发起跳转的 Sidebar 分类。
    struct TemporaryGlobalFilterSession: Equatable {
        let requestID: UUID
        let anchorSelection: SidebarItem
        let filters: GlobalRepoFilterState
        let returnPage: SidebarRootPage?
    }

    private(set) var temporaryGlobalFilterSession: TemporaryGlobalFilterSession?

    /// 用户持久筛选的内存镜像。临时会话永远不改这里，因此既有 `.onChange` 不会误写设置。
    var persistentGlobalFilterState: GlobalRepoFilterState {
        GlobalRepoFilterState(
            hideArchived: hideArchived,
            hideForks: hideForks,
            statusFilter: statusFilter,
            starFilter: starFilter,
            libraryFilter: libraryFilter,
            repoLanguageFilter: repoLanguageFilter,
            globalFilterLanguages: globalFilterLanguages,
            wikiAvailabilityFilter: wikiAvailabilityFilter,
            healthAvailabilityFilter: healthAvailabilityFilter,
            openSSFAvailabilityFilter: openSSFAvailabilityFilter,
            tagAvailabilityFilter: .unknown,
            readmeAvailabilityFilter: .unknown,
            indexableSourceAvailabilityFilter: .unknown,
            ragIndexStateFilter: .unknown,
            insightsRiskFilter: .unknown,
            licenseFilter: licenseFilter,
            skillFilter: skillFilter
        )
    }

    /// 列表查询和 Toolbar 统一读取本值，保证“临时筛选已生效”在数据与 UI 上没有双轨。
    var effectiveGlobalFilterState: GlobalRepoFilterState {
        temporaryGlobalFilterSession?.filters ?? persistentGlobalFilterState
    }

    /// 派生：当前是否有任何过滤器生效（toolbar 显示徽标用）。
    var hasActiveFilter: Bool {
        let filters = effectiveGlobalFilterState
        return hasActiveProjectFilter
            || filters.hideArchived
            || filters.hideForks
            || filters.statusFilter != nil
            || filters.starFilter != .all
            || filters.libraryFilter != .all
            || filters.repoLanguageFilter != .all
            || !filters.globalFilterLanguages.isEmpty
            || filters.licenseFilter.isActive
            || filters.skillFilter != .any
            || filters.wikiAvailabilityFilter != .unknown
            || filters.healthAvailabilityFilter != .unknown
            || filters.openSSFAvailabilityFilter != .unknown
            || filters.tagAvailabilityFilter != .unknown
            || filters.readmeAvailabilityFilter != .unknown
            || filters.indexableSourceAvailabilityFilter != .unknown
            || filters.ragIndexStateFilter != .unknown
            || filters.insightsRiskFilter != .unknown
    }

    var hasActiveProjectFilter: Bool {
        guard selection == .myProjects else { return false }
        return projectAffiliationFilter != nil
            || projectOrganizationFilter != nil
            || projectVisibilityFilter != nil
            || projectPermissionFilter != nil
    }

    /// 跨窗口钻取只替换“当前有效筛选”，不写持久字段；重复点击同一数字也用 requestID 更新会话身份。
    func applyTemporaryGlobalFilters(
        _ filters: GlobalRepoFilterState,
        requestID: UUID,
        anchorSelection: SidebarItem,
        returnPage: SidebarRootPage? = nil
    ) {
        let previous = effectiveGlobalFilterState
        temporaryGlobalFilterSession = TemporaryGlobalFilterSession(
            requestID: requestID,
            anchorSelection: anchorSelection,
            filters: filters,
            returnPage: returnPage
        )
        if effectiveGlobalFilterState != previous {
            reloadOrApplyCurrentManageView()
        }
    }

    /// Sidebar 离开临时会话的锚点后恢复用户持久筛选。
    func clearTemporaryGlobalFiltersIfNeeded(for selection: SidebarItem) {
        guard let session = temporaryGlobalFilterSession,
              session.anchorSelection != selection else { return }
        clearTemporaryGlobalFilters()
    }

    func clearTemporaryGlobalFilters() {
        guard temporaryGlobalFilterSession != nil else { return }
        let previous = effectiveGlobalFilterState
        temporaryGlobalFilterSession = nil
        if effectiveGlobalFilterState != previous {
            reloadOrApplyCurrentManageView()
        }
    }

    /// 详情 Hero 点击语言后，在当前 Sidebar 分类上叠加一次临时主语言筛选。
    ///
    /// 这条入口不改用户持久偏好；重复点击同一语言只撤销本次临时条件，离开当前分类时
    /// 仍由 `clearTemporaryGlobalFiltersIfNeeded(for:)` 自动恢复原筛选。
    func toggleTemporaryLanguageFilterFromDetail(_ language: String) {
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        var filters = effectiveGlobalFilterState
        let target = RepoLanguageFilter.language(normalized)
        filters.repoLanguageFilter = filters.repoLanguageFilter == target ? .all : target

        if filters == persistentGlobalFilterState {
            clearTemporaryGlobalFilters()
        } else {
            applyTemporaryGlobalFilters(
                filters,
                requestID: UUID(),
                anchorSelection: selection,
                returnPage: temporaryGlobalFilterSession?.returnPage
            )
        }
    }

    /// Toolbar 的任何主动选择都代表用户接管：先结束临时会话，再修改并持久化真实筛选。
    func setGlobalFilterFromUser<Value>(
        _ keyPath: WritableKeyPath<GlobalRepoFilterState, Value>,
        to value: Value
    ) {
        var filters = persistentGlobalFilterState
        filters[keyPath: keyPath] = value
        applyPersistentGlobalFilterState(filters)
    }

    /// 左侧语言分类单选 toggle。只操作 `repoLanguageFilter`（单选），
    /// 与全局筛选的多选 `globalFilterLanguages` 完全解耦；再点一次已选中项 = 取消回「全部」。
    func toggleLanguageFilterFromUser(_ filter: RepoLanguageFilter) {
        var filters = persistentGlobalFilterState
        if filters.repoLanguageFilter == filter {
            filters.repoLanguageFilter = .all
        } else {
            filters.repoLanguageFilter = filter
        }
        applyPersistentGlobalFilterState(filters, preservingSidebarLanguageCounts: true)
    }

    /// 旧版 `.language(...)` 导航恢复：直接落到左侧单选语言筛选，不碰全局多选。
    func selectSingleLanguageFilterFromUser(_ language: String?) {
        var filters = persistentGlobalFilterState
        let normalizedLanguage = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let normalizedLanguage, !normalizedLanguage.isEmpty {
            filters.repoLanguageFilter = .language(normalizedLanguage)
        } else {
            filters.repoLanguageFilter = .uncategorized
        }

        applyPersistentGlobalFilterState(filters, preservingSidebarLanguageCounts: true)
    }

    /// 全局语言仍跨分类保留；只有新集合与局部语言互斥时，才将局部选择恢复为「全部」。
    func setCategorizedLanguageFiltersFromUser(_ languages: [String]) {
        var filters = persistentGlobalFilterState
        filters.globalFilterLanguages = AppSettings.normalizedLanguageList(languages)
        if !filters.globalFilterLanguages.isEmpty,
           !filters.globalFilterLanguages.contains(where: {
               filters.repoLanguageFilter.matches($0, excluding: Set(interestedLanguages))
           }) {
            filters.repoLanguageFilter = .all
        }
        applyPersistentGlobalFilterState(filters)
    }

    /// 全局筛选「清除语言选择」：只清多选，不动左侧单选。
    func clearLanguageFiltersFromUser() {
        var filters = persistentGlobalFilterState
        filters.globalFilterLanguages = []
        applyPersistentGlobalFilterState(filters)
    }

    /// 左侧「全部语言」：只清左侧单选，不动全局筛选语言。
    func clearSidebarLanguageFilter() {
        var filters = persistentGlobalFilterState
        filters.repoLanguageFilter = .all
        applyPersistentGlobalFilterState(filters, preservingSidebarLanguageCounts: true)
    }

    /// 两层条件分别命名，避免全局多选覆盖局部单选的可见提示。
    var languageFilterTitles: [String] {
        let filters = effectiveGlobalFilterState
        var titles: [String] = []
        if !filters.globalFilterLanguages.isEmpty {
            let languages = filters.globalFilterLanguages.map { LanguageDisplayName.shortened(for: $0) }
            titles.append(String(format: String.l10n("list.filter.language.globalFormat"), languages.joined(separator: ", ")))
        }
        let localTitle: String?
        switch filters.repoLanguageFilter {
        case .all: localTitle = nil
        case .uncategorized: localTitle = "Uncategorized"
        case .other: localTitle = String.l10n("sidebar.languages.other")
        case .language(let language): localTitle = LanguageDisplayName.shortened(for: language)
        }
        if let localTitle {
            titles.append(String(format: String.l10n("list.filter.language.localFormat"), localTitle))
        }
        return titles
    }

    /// 只有用户点击主导航 / GitHub 分组才重置局部条件。程序化定位和恢复仍可携带筛选。
    /// 先批量清理再写 selection，保证急切缓存加载也使用目标分类的干净条件。
    func selectSidebarFromUser(_ item: SidebarItem) {
        let hadLocalFilters = !selectedTagIds.isEmpty || repoLanguageFilter != .all
            || temporaryGlobalFilterSession != nil
        isHydratingManageFilters = true
        selectedTagIds = []
        repoLanguageFilter = .all
        temporaryGlobalFilterSession = nil
        isHydratingManageFilters = false
        if selection != item {
            selection = item
        } else if hadLocalFilters {
            reloadOrApplyCurrentManageView()
        }
    }

    /// 重置所有全局筛选条件到默认值。
    ///
    /// 全局筛选工具栏「重置」按钮走这里。设置侧也同步清对应偏好。
    func resetAllFilters() {
        let hadProjectFilter = hasActiveProjectFilter
        let hadGlobalFilter = effectiveGlobalFilterState != .neutral
        isHydratingManageFilters = true
        projectAffiliationFilter = nil
        projectOrganizationFilter = nil
        projectVisibilityFilter = nil
        projectPermissionFilter = nil
        isHydratingManageFilters = false
        applyPersistentGlobalFilterState(.neutral)
        if hadProjectFilter && !hadGlobalFilter {
            reloadOrApplyCurrentManageView()
        }
    }

    /// 批量写入真实筛选时只触发一次重查，避免十个 didSet 依次启动十份分页任务。
    private func applyPersistentGlobalFilterState(
        _ filters: GlobalRepoFilterState,
        preservingSidebarLanguageCounts: Bool = false
    ) {
        let previous = effectiveGlobalFilterState
        let wasTemporaryFilterActive = temporaryGlobalFilterSession != nil
        isApplyingGlobalFilterState = true
        temporaryGlobalFilterSession = nil
        hideArchived = filters.hideArchived
        hideForks = filters.hideForks
        statusFilter = filters.statusFilter
        starFilter = filters.starFilter
        libraryFilter = filters.libraryFilter
        repoLanguageFilter = filters.repoLanguageFilter
        globalFilterLanguages = filters.globalFilterLanguages
        licenseFilter = filters.licenseFilter
        skillFilter = filters.skillFilter
        wikiAvailabilityFilter = filters.wikiAvailabilityFilter
        healthAvailabilityFilter = filters.healthAvailabilityFilter
        openSSFAvailabilityFilter = filters.openSSFAvailabilityFilter
        isApplyingGlobalFilterState = false

        if effectiveGlobalFilterState != previous {
            // 结束临时筛选会话可能同时改变其它条件，此时旧语言计数不再保证有效。
            reloadOrApplyCurrentManageView(
                preservingSidebarLanguageCounts:
                    preservingSidebarLanguageCounts && !wasTemporaryFilterActive
            )
        }
    }

    // MARK: - 依赖

    /// D-01：依赖协议而非具体 struct，便于单测注入 Mock。
    private let repository: any RepoRepositoryProtocol

    /// Wiki 分面测试使用独立缓存目录，不能依赖或污染用户真实的探测记录。
    private let wikiAvailabilityRootForTesting: URL?

    /// W4 A6：Sidebar Tags 段 + 按 tag 过滤需要这两个 repo。
    private let tagRepository: any TagRepositoryProtocol
    private let repoTagRepository: any RepoTagRepositoryProtocol
    private let githubStarListRepository: (any GitHubStarListRepositoryProtocol)?

    /// W4-4 D3：按状态过滤需要 repoNoteRepository.fetchStatusMap。
    private let repoNoteRepository: any RepoNoteRepositoryProtocol

    /// Repo Health 快照用于 Smart Collections 的 Needs Review / High Value 等集合。
    /// 可选是为了不破坏既有单测构造；缺失时集合按 repo 元数据保守降级。
    private let repoHealthRepository: (any RepoHealthRepositoryProtocol)?
    private let releaseRepository: (any ReleaseRepositoryProtocol)?
    private let releaseSubscriptionRepository: (any ReleaseSubscriptionRepositoryProtocol)?
    private let openSSFScoreRepository: (any OpenSSFScoreRepositoryProtocol)?
    private let smartCollectionRepository: (any SmartCollectionRepositoryProtocol)?

    /// 仅用于并发回归测试，在 DB query 真正启动前制造可控挂起点。
    /// 生产构造始终使用默认 nil，不改变运行时路径。
    private let beforeDatabasePageFetchForTesting: (@Sendable () async -> Void)?
    /// 仅用于验证分页追加不会重复执行总数查询；生产构造始终为 nil。
    private let beforeDatabaseListCountFetchForTesting: (@Sendable () async -> Void)?

    /// 当前用户智能集合的规则快照。进入非用户集合时清空，避免旧规则污染普通列表。
    private var activeUserSmartCollectionRule: SmartCollectionRule?

    /// hydrate 批量写入 toolbar 字段时抑制 filter didSet 触发的 applyView。
    private var isHydratingManageFilters = false

    /// 用户接管临时筛选时需要一次性回写完整持久快照；批处理期间抑制各字段重复重查。
    private var isApplyingGlobalFilterState = false

    /// 用户智能集合 filter 所需的 Health / 笔记上下文；进入集合时构建，离开时清空。
    private var smartCollectionFilterContext: SmartCollectionRuleFilterContext?

    /// W6 AI：语义搜索服务。测试可传 nil，生产由 AppDependencies 注入。
    private let semanticSearchService: SemanticSearchService?

    /// 一次 Manage 查询的稳定身份。
    ///
    /// 搜索词参与等值判断，但不会写入日志；日志只输出无用户数据的 selection kind、generation
    /// 和固定 ReloadReason。这样既能准确合并同一查询，也不会把用户输入泄露到诊断日志。
    private struct ReloadIdentity: Hashable {
        let selection: SidebarItem
        let filters: RepoListFilters
        let sortOption: RepoSortOption
        let forceRefresh: Bool
        let searchQuery: String
        let searchMode: SmartSearchMode
        let pageIntent: PageIntent

        enum PageIntent: Hashable {
            case initial
            case append
            case jump(Int)
        }

        var safeSelectionKind: String {
            switch selection {
            case .allStars: return "all-stars"
            case .myProjects: return "my-projects"
            case .allLanguages: return "all-languages"
            case .untagged: return "untagged"
            case .library: return "library"
            case .trending: return "trending"
            case .smartCollectionsHome: return "smart-collections-home"
            case .smartCollection: return "smart-collection"
            case .userSmartCollection: return "user-smart-collection"
            case .language: return "language"
            case .tag: return "tag"
            case .githubStarList: return "github-star-list"
            case .githubStarListUngrouped: return "github-star-list-ungrouped"
            }
        }
    }

    /// Manage 列表所有异步动作的单一协调器。
    ///
    /// queryTask 负责真正的数据查询，actionTask 负责同步 didSet / 滚动事件派发。二者共享同一
    /// generation；新动作会同时取消旧 query 与旧 action，发布点只接受当前 generation。
    /// 这取代散落字段互相覆盖的隐式约定，把取消、合并和发布资格收敛到一个地方。
    @MainActor
    private final class ReloadCoordinator {
        private(set) var generation: UInt64 = 0
        private(set) var activeIdentity: ReloadIdentity?
        var queryTask: Task<Void, Never>?
        var actionTask: Task<Void, Never>?

        func coalescedTask(for identity: ReloadIdentity) -> Task<Void, Never>? {
            guard activeIdentity == identity else { return nil }
            return queryTask
        }

        func beginQuery(identity: ReloadIdentity) -> UInt64 {
            queryTask?.cancel()
            generation &+= 1
            activeIdentity = identity
            return generation
        }

        func beginAction() -> UInt64 {
            actionTask?.cancel()
            queryTask?.cancel()
            generation &+= 1
            activeIdentity = nil
            return generation
        }

        func installQueryTask(_ task: Task<Void, Never>, generation expectedGeneration: UInt64) {
            guard generation == expectedGeneration else {
                task.cancel()
                return
            }
            queryTask = task
        }

        func installActionTask(_ task: Task<Void, Never>, generation expectedGeneration: UInt64) {
            guard generation == expectedGeneration else {
                task.cancel()
                return
            }
            actionTask = task
        }

        func isCurrent(generation expectedGeneration: UInt64, identity: ReloadIdentity? = nil) -> Bool {
            guard generation == expectedGeneration else { return false }
            guard let identity else { return true }
            return activeIdentity == identity
        }

        func finishQuery(generation expectedGeneration: UInt64, identity: ReloadIdentity) {
            guard isCurrent(generation: expectedGeneration, identity: identity) else { return }
            queryTask = nil
            activeIdentity = nil
        }

        func cancelAll() {
            actionTask?.cancel()
            queryTask?.cancel()
            actionTask = nil
            queryTask = nil
            activeIdentity = nil
            generation &+= 1
        }
    }

    private let reloadCoordinator = ReloadCoordinator()

    /// 预取任务：hover 触发，提前加载相邻分类数据。
    private var prefetchTask: Task<Void, Never>?

    init(
        repository: any RepoRepositoryProtocol,
        tagRepository: any TagRepositoryProtocol,
        repoTagRepository: any RepoTagRepositoryProtocol,
        githubStarListRepository: (any GitHubStarListRepositoryProtocol)? = nil,
        repoNoteRepository: any RepoNoteRepositoryProtocol,
        repoHealthRepository: (any RepoHealthRepositoryProtocol)? = nil,
        releaseRepository: (any ReleaseRepositoryProtocol)? = nil,
        releaseSubscriptionRepository: (any ReleaseSubscriptionRepositoryProtocol)? = nil,
        openSSFScoreRepository: (any OpenSSFScoreRepositoryProtocol)? = nil,
        smartCollectionRepository: (any SmartCollectionRepositoryProtocol)? = nil,
        semanticSearchService: SemanticSearchService? = nil,
        wikiAvailabilityRootForTesting: URL? = nil,
        beforeDatabasePageFetchForTesting: (@Sendable () async -> Void)? = nil,
        beforeDatabaseListCountFetchForTesting: (@Sendable () async -> Void)? = nil
    ) {
        self.repository = repository
        self.wikiAvailabilityRootForTesting = wikiAvailabilityRootForTesting
        self.tagRepository = tagRepository
        self.repoTagRepository = repoTagRepository
        self.githubStarListRepository = githubStarListRepository
        self.repoNoteRepository = repoNoteRepository
        self.repoHealthRepository = repoHealthRepository
        self.releaseRepository = releaseRepository
        self.releaseSubscriptionRepository = releaseSubscriptionRepository
        self.openSSFScoreRepository = openSSFScoreRepository
        self.smartCollectionRepository = smartCollectionRepository
        self.semanticSearchService = semanticSearchService
        self.beforeDatabasePageFetchForTesting = beforeDatabasePageFetchForTesting
        self.beforeDatabaseListCountFetchForTesting = beforeDatabaseListCountFetchForTesting
    }

    // MARK: - 公开 action

    /// 绑定当前登录用户，供项目关系查询和 Sidebar 计数使用。
    ///
    /// HomeView 会在任何 refresh / reload 之前调用；登出和换账号则由
    /// `resetAllStateForUserSwitch()` 清空，避免旧账号关系进入新账号查询。
    func setActiveUserID(_ userID: Int64) {
        activeUserID = userID
    }

    /// D-30 配套（2026-06-13）：账号切换时清空所有与登录身份强绑定的 in-memory 状态。
    ///
    /// **为什么需要这个方法**：
    /// D-30 在 `AppDependencies.switchUserDatabase(to:)` 里把 `DatabaseManager.currentPool`
    /// 切到了新用户的 `users/<newId>/starcat.sqlite`，**DB 层物理隔离已经完成**。
    /// 但 `HomeViewModel` 是个 `@Observable` 长生命周期对象（由 `HomeView` 用 `@State`
    /// 持有，跨账号切换不重建），它持有的 in-memory 状态 —— `listCache` /
    /// `items` / Sidebar 计数 / `statusMap` / `libraryStateMap` / `tags` / `repoTagsMap` —— 仍然是
    /// **旧账号的快照**。
    ///
    /// 不主动清这些缓存 → 表现为「退出 A 用 B 登录，看到的还是 A 的列表」：
    /// 1. `listCache[.allStars]` 5min TTL 内 → `HomeView.task(id: viewModel.selection)`
    ///    内 `guard !viewModel.hasCachedItems else { return }` 直接 short-circuit；
    /// 2. 即便 selection 不在 listCache 里，`statusMap` / `repoTagsMap` 等映射
    ///    在 `applyView()` 时仍按旧账号数据染色；
    /// 3. Sidebar 行数（`totalCount` / `untaggedCount` / `languageStats` / `tags`）
    ///    全是旧账号的，新账号看到的导航全错。
    ///
    /// **调用时机**：`HomeView.handleAuthenticatedEntry` 在**真换账号**路径调用。
    /// 会话恢复（`oldUserID == nil`）不调用——进程内无旧账号内存快照。
    ///
    /// **清空的字段（与账号强绑定）**：列表与 Sidebar 全套数据 + 选择/搜索状态。
    ///
    /// **保留的字段（用户级偏好，跨账号共享）**：
    /// - `sortOption` / `hideArchived` / `hideForks` / `statusFilter` / `libraryFilter` / `smartSearchMode`
    ///   —— 这些 4 个偏好从 `AppSettings` 同步进来，**`AppSettings` 是跨账号全局的**
    ///   （NSUbiquitousKeyValueStore / UserDefaults），所以在 viewModel 这一层
    ///   也保留这些值，不需要重置。
    /// - `selection` —— 由 `HomeView` 在 onChange 内单独处理（登入恢复 saved
    ///   manage selection / 登出切到 trending），本方法**不动 selection**，
    ///   避免和 HomeView 的赋值打架。
    ///
    /// **关键约束**（已踩过的坑）：
    /// 1. 必须在 `HomeView` 切 `viewModel.selection` **之前**调，否则 selection 的
    ///    didSet 会先用旧 listCache 做 eager cache load（见上方 selection 字段
    ///    didSet line 66-75）→ 旧数据先闪一帧再被覆盖。
    /// 2. reload coordinator / `prefetchTask` 必须 `.cancel()` —— 旧账号 DB pool
    ///    虽然已被 D-30 切走，但旧 task 内的 `try await database.writer.read` 在
    ///    切换瞬间可能正持有旧 pool 的 read transaction（GRDB 内部读连接池）。
    ///    cancel 后旧 task 的 `Repo` 结果即便回来也由 `applyView()` 的 race 防护
    ///    路径丢弃（reloadItems 实现内的 task 身份对比）。
    /// 3. `selectedTagIds = []` 必须放在 `repoTagsMap.removeAll()` **之后**，
    ///    避免 didSet 触发的 `applyView()` 用空 `repoTagsMap` 配旧 `rawItems` 渲一帧。
    ///    实际上整段 reset 跑完 SwiftUI 才会触发一次 body 重算（`@Observable` 合批），
    ///    但顺序仍按 "DB 上游 → UI 下游" 写，便于读代码的人理解。
    /// 4. `isLoading = true` 强制开骨架屏 —— 防止"selection 不变 + listCache 清空"
    ///    的 corner case 下 UI 闪现一帧空列表（详见 HomeView 那边的注释）。
    func resetAllStateForUserSwitch() {
        reloadCoordinator.cancelAll()
        prefetchTask?.cancel()
        prefetchTask = nil

        listCache.removeAll()
        clearDatabaseSnapshots()
        rawItems = []
        statusMap = [:]
        libraryStateMap = [:]
        repoTagsMap = [:]
        wikiAvailabilityMap = [:]
        projectRelations = [:]
        projectStarGrowth30Days = [:]
        semanticHitMap = [:]
        invalidateRepoPinsForDatabaseChange()
        temporaryGlobalFilterSession = nil
        selectedTagIds = []
        repoLanguageFilter = .all

        items = []
        // R-07：客户端分页全套字段也要复位，避免新账号沿用旧账号的页位置 / hasMore
        filteredSorted = []
        visibleRepoTotalCount = 0
        currentPage = 1
        hasMore = false
        publishedListQuery = nil
        pageWindows = RepoCardPageWindows()
        appendFailed = false
        databaseAppendGeneration = nil
        itemsRevision &+= 1

        totalCount = 0
        todayStarCount = 0
        starCountsGeneration &+= 1
        myProjectsCount = 0
        projectFilterOptions = .empty
        activeUserID = nil
        isHydratingManageFilters = true
        projectAffiliationFilter = nil
        projectOrganizationFilter = nil
        projectVisibilityFilter = nil
        projectPermissionFilter = nil
        isHydratingManageFilters = false
        untaggedCount = 0
        libraryCount = 0
        languageStats = []
        sidebarFacetSnapshot = nil
        sidebarFacetDataRevision &+= 1
        tags = []
        tagCounts = [:]
        githubStarLists = []
        githubStarListCounts = [:]
        githubStarListUngroupedCount = 0
        githubStarListAccessibleUngroupedCount = 0
        githubStarListAIAutoIgnoredRepoIDs = []
        githubStarListIDsByRepo = [:]
        githubStarListAIRulesByListID = [:]
        userSmartCollections = []
        releaseSubscriptionCount = 0

        selectedRepoID = nil
        searchQuery = ""
        searchSubmissionID &+= 1
        semanticSearchScope = .starred

        loadError = nil
        isRefreshing = false
        isSemanticIndexing = false
        semanticIndexProgress = nil
        semanticIndexCoverage = nil
        isLoading = true
    }

    func submitSearch(_ query: String) {
        searchQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        semanticHitMap = [:]
        searchSubmissionID += 1
        // 用户主动输入搜索词时，列表进入搜索结果视图，临时置顶卡片不再有意义；清空搜索词则保留。
        if !searchQuery.isEmpty {
            temporaryPinnedRepo = nil
        }
    }

    /// 测试专用：等待当前列表查询完成。
    ///
    /// 普通 Manage 分类的筛选/排序会异步走数据库分页；测试需要一个明确同步点，
    /// 避免在 didSet 刚派发 Task 后立即断言旧 items。
    func awaitPendingListReloadForTesting() async {
        await reloadCoordinator.actionTask?.value
        await reloadCoordinator.queryTask?.value
    }

    /// 测试专用：核对相同 identity 是否复用了同一 generation。
    var reloadGenerationForTesting: UInt64 {
        reloadCoordinator.generation
    }

    /// Manage 筛选/排序状态变化后的刷新入口。
    ///
    /// 普通列表走数据库分页后，继续调用 `applyView()` 只会重排当前已加载页，
    /// 不能得到“全量排序后的第一页”。因此这里按模式分流：普通列表重查第一页，
    /// 智能集合/语义搜索等复杂路径仍走旧的内存派生。
    private func reloadOrApplyCurrentManageView(preservingSidebarLanguageCounts: Bool = false) {
        let actionGeneration = reloadCoordinator.beginAction()
        guard currentRepoListScopeForDatabasePaging() != nil else {
            let task = Task { [weak self] in
                guard let self else { return }
                if self.effectiveGlobalFilterState.wikiAvailabilityFilter != .unknown {
                    await self.reloadItems(forceRefresh: true, reason: .filterOrSort)
                    return
                }
                async let health: Void = self.refreshHealthSortSnapshotsIfNeeded(for: self.rawItems)
                async let openSSF: Void = self.refreshOpenSSFSortScoresIfNeeded(for: self.rawItems)
                _ = await (health, openSSF)
                guard !Task.isCancelled,
                      self.reloadCoordinator.isCurrent(generation: actionGeneration)
                else { return }
                PerformanceTracer.shared.trace(.manageDerive) {
                    self.applyView(preservingSidebarLanguageCounts: preservingSidebarLanguageCounts)
                }
            }
            reloadCoordinator.installActionTask(task, generation: actionGeneration)
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            // filter / sort 本身已经进入 DatabaseSnapshotKey。A → B → A 回切时允许命中
            // prepared snapshot；只有同步、外部事实变更和手动刷新才应 force bypass。
            await self.reloadItems(forceRefresh: false, reason: .filterOrSort)
        }
        reloadCoordinator.installActionTask(task, generation: actionGeneration)
    }

    /// Star 入库、同步完成和自然日变化共用这条窄查询，不新增网络轮询。
    ///
    /// 日界线用 Calendar 而非固定 24 小时，兼容夏令时。异步读库可能在切账号或
    /// 新一轮刷新后才返回，generation 和取消检查防止旧快照覆盖新账号/新日期。
    func refreshStarCounts(now: Date = Date(), calendar: Calendar = .current) async {
        starCountsGeneration &+= 1
        let generation = starCountsGeneration
        guard let interval = calendar.dateInterval(of: .day, for: now) else { return }
        do {
            let counts = try await repository.starredCounts(in: interval)
            guard !Task.isCancelled, generation == starCountsGeneration else { return }
            totalCount = counts.total
            todayStarCount = counts.withinInterval
        } catch {
            AppLog.database.error("refreshStarCounts failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 刷新 Sidebar 数据（counts + language stats）。
    /// 通常在 onAppear 或 sync 完成后调用。
    func refreshSidebar() async {
        defer { sidebarFacetDataRevision &+= 1 }
        await refreshStarCounts()
        let previousRepoTagsMap = repoTagsMap
        let previousGitHubListCounts = githubStarListCounts
        let previousUngroupedCount = githubStarListUngroupedCount
        do {
            async let myProjects = fetchMyProjectsCount()
            async let projectOptions = fetchProjectFilterOptions()
            async let untagged = repository.fetchListCount(scope: .untagged, filters: .empty)
            async let library = repository.fetchListCount(scope: .library, filters: .empty)
            async let langs = repository.languageStats()
            async let knowledgeLangs = repository.knowledgeLanguageStats()
            async let tagsResult = tagRepository.fetchAll()
            async let tagCountsResult = repoTagRepository.repoCountsByTag()
            async let githubListsResult = fetchGitHubStarLists()
            async let githubListCountsResult = fetchGitHubStarListCounts()
            async let githubUngroupedCountResult = fetchGitHubStarListUngroupedCount()
            async let accessibleUngrouped = fetchGitHubStarListUngroupedCount(accessibleOnly: true)
            async let githubAssignmentsResult = fetchGitHubStarListAssignments()
            async let githubAIRulesResult = fetchGitHubStarListAIRules()
            async let githubAutoIgnoredResult = fetchGitHubStarListAIAutoIgnoredRepos()
            async let smartCollectionsResult = fetchUserSmartCollections()
            async let releaseSubscriptionCountResult = fetchReleaseSubscriptionCount()
            // HOM-179：一并刷新 repo→tagIds 映射，让 selectedTagIds 多选过滤实时生效。
            // 与 sidebar 其他统计同步刷新，避免新增/删除 tag 后 wall 多选还按旧映射过滤。
            async let tagAssignmentsResult = repoTagRepository.fetchAllTagIDsByRepo()

            self.myProjectsCount = try await myProjects
            self.projectFilterOptions = try await projectOptions
            self.untaggedCount = try await untagged
            self.libraryCount = try await library
            self.languageStats = try await langs
            self.knowledgeLanguageStats = try await knowledgeLangs
            self.tags = try await tagsResult
            self.tagCounts = try await tagCountsResult
            self.githubStarLists = try await githubListsResult
            self.githubStarListCounts = try await githubListCountsResult
            self.githubStarListUngroupedCount = try await githubUngroupedCountResult
            self.githubStarListAccessibleUngroupedCount = try await accessibleUngrouped
            let githubAssignments = try await githubAssignmentsResult
            self.githubStarListIDsByRepo = githubAssignments.mapValues { Set($0.map(\.id)) }
            self.githubStarListAIRulesByListID = Dictionary(
                uniqueKeysWithValues: try await githubAIRulesResult.map { ($0.listId, $0) }
            )
            self.githubStarListAIAutoIgnoredRepoIDs = Set(
                try await githubAutoIgnoredResult.map(\.repoId)
            )
            self.userSmartCollections = try await smartCollectionsResult
            self.releaseSubscriptionCount = try await releaseSubscriptionCountResult
            self.repoTagsMap = try await tagAssignmentsResult
            if previousRepoTagsMap != self.repoTagsMap {
                removeDatabaseSnapshots { key in
                    if !key.selectedTagIDs.isEmpty { return true }
                    switch key.selection {
                    case .untagged, .tag:
                        return true
                    default:
                        return false
                    }
                }
            }
            if previousGitHubListCounts != self.githubStarListCounts ||
                previousUngroupedCount != self.githubStarListUngroupedCount {
                removeDatabaseSnapshots { key in
                    switch key.selection {
                    case .githubStarList, .githubStarListUngrouped:
                        return true
                    default:
                        return false
                    }
                }
            }

            // 标签被删除后，如果还在 selectedTagIds 里，过滤会变空集；这里主动收敛。
            let validTagIds = Set(self.tags.map(\.id))
            let stale = self.selectedTagIds.subtracting(validTagIds)
            if !stale.isEmpty {
                self.selectedTagIds.subtract(stale) // didSet 会触发 applyView
            } else if !self.selectedTagIds.isEmpty && previousRepoTagsMap != self.repoTagsMap {
                // 数据库分页只缓存已加载页，标签关系变化必须重查全集条件；内存路径保留滚动位置。
                if self.isDatabasePagingActive {
                    self.reloadOrApplyCurrentManageView()
                } else {
                    self.applyView(resetPage: false)
                }
            }
        } catch {
            AppLog.database.error("refreshSidebar failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// GitHub Lists 写入后的窄刷新入口。
    ///
    /// membership mutation 不会改变标签、语言、项目或 Release 等侧栏数据；如果仍走
    /// `refreshSidebar()`，批量应用期间会反复触发十余个无关查询。这里仅更新 Lists 相关投影，
    /// 并只在当前正查看 GitHub Lists 时重查中栏。
    func refreshGitHubStarListData(reloadCurrentList: Bool) async {
        defer { sidebarFacetDataRevision &+= 1 }
        let previousListCounts = githubStarListCounts
        let previousUngroupedCount = githubStarListUngroupedCount
        let previousAssignments = githubStarListIDsByRepo

        do {
            async let listsResult = fetchGitHubStarLists()
            async let countsResult = fetchGitHubStarListCounts()
            async let ungroupedCountResult = fetchGitHubStarListUngroupedCount()
            async let accessibleUngrouped = fetchGitHubStarListUngroupedCount(accessibleOnly: true)
            async let assignmentsResult = fetchGitHubStarListAssignments()
            async let rulesResult = fetchGitHubStarListAIRules()
            async let autoIgnoredResult = fetchGitHubStarListAIAutoIgnoredRepos()

            githubStarLists = try await listsResult
            githubStarListCounts = try await countsResult
            githubStarListUngroupedCount = try await ungroupedCountResult
            githubStarListAccessibleUngroupedCount = try await accessibleUngrouped
            let assignments = try await assignmentsResult
            githubStarListIDsByRepo = assignments.mapValues { Set($0.map(\.id)) }
            githubStarListAIRulesByListID = Dictionary(
                uniqueKeysWithValues: try await rulesResult.map { ($0.listId, $0) }
            )
            githubStarListAIAutoIgnoredRepoIDs = Set(
                try await autoIgnoredResult.map(\.repoId)
            )

            if previousListCounts != githubStarListCounts ||
                previousUngroupedCount != githubStarListUngroupedCount ||
                previousAssignments != githubStarListIDsByRepo {
                removeDatabaseSnapshots { key in
                    switch key.selection {
                    case .githubStarList, .githubStarListUngrouped:
                        return true
                    default:
                        return false
                    }
                }
            }

            if reloadCurrentList, selection.isGitHubStarListContext {
                await reloadItems(forceRefresh: true)
            }
        } catch {
            AppLog.database.error("refreshGitHubStarListData failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Manage 详情与外部场景（Search / Explore / Activity）完成 Star/Unstar 后的统一刷新入口。
    ///
    /// Explore 会把 `selection` 切到 `.trending`，这时直接调用 `reloadItems()` 只会刷新
    /// Trending 占位列表，切回 Starred 时仍可能命中旧的 Manage 缓存。这里先清掉所有
    /// Star 派生列表缓存；如果当前 selection 仍是 Manage 范畴，再立即重拉当前列表。
    func refreshAfterExternalStarChange() async {
        // 用户操作使在途结果也失效：不能合并进旧查询，也不能让旧预取在清缓存后重新填回。
        reloadCoordinator.cancelAll()
        prefetchTask?.cancel()
        prefetchTask = nil
        listCache.removeAll()
        clearDatabaseSnapshots()
        await refreshSidebar()

        guard !selection.isTrending else { return }
        await reloadItems(forceRefresh: true)
    }

    /// Apply access changes in place so the selected row and local-reading pane stay mounted.
    func refreshRepositoryAccess(repoID: Int64) async {
        guard let current = try? await repository.findById(repoID) else { return }
        listCache.removeAll()
        clearDatabaseSnapshots()
        if let index = items.firstIndex(where: { $0.id == repoID }) { items[index] = current }
        if let index = filteredSorted.firstIndex(where: { $0.id == repoID }) { filteredSorted[index] = current }
        if let index = rawItems.firstIndex(where: { $0.id == repoID }) { rawItems[index] = current }
        if let count = try? await fetchGitHubStarListUngroupedCount(accessibleOnly: true) {
            githubStarListAccessibleUngroupedCount = count
        }
        if let ignored = try? await fetchGitHubStarListAIAutoIgnoredRepos() {
            githubStarListAIAutoIgnoredRepoIDs = Set(ignored.map(\.repoId))
        }
    }

    /// Health / OpenSSF 的后台写入可能改变“有数据 / 无数据”筛选成员关系或分数排序。
    ///
    /// 通知通常会在预热期间逐仓库到达；这里只精准淘汰受影响的 prepared snapshot，
    /// 不为每条通知立即重查当前列表，避免把后台预热重新变成主窗口的查询风暴。
    func invalidateDatabaseSnapshotsForHealthSignalChange() {
        removeDatabaseSnapshots { key in
            key.healthAvailability != RepoSignalAvailabilityFilter.unknown.rawValue ||
                key.sort == RepoSortOption.healthScoreDesc.rawValue
        }
    }

    func invalidateDatabaseSnapshotsForOpenSSFSignalChange() {
        removeDatabaseSnapshots { key in
            key.openSSFAvailability != RepoSignalAvailabilityFilter.unknown.rawValue ||
                key.sort == RepoSortOption.openSSFScoreDesc.rawValue
        }
    }

    /// 项目授权 / 同步会写入 Private / Internal 关系；淘汰「我的项目」分页快照，
    /// 避免授权前的公开列表在 5 分钟 TTL 内继续挡住新私有仓库。
    func invalidateDatabaseSnapshotsForMyProjectsChange() {
        removeDatabaseSnapshots { key in
            key.selection == .myProjects
        }
    }

    func userSmartCollection(id: String) -> UserSmartCollection? {
        userSmartCollections.first { $0.id == id }
    }

    /// 返回某个 repo 已绑定的用户标签，供 Smart Collections 右栏卡片做只读展示。
    ///
    /// 这里故意不暴露 `repoTagsMap` 本体：右栏只需要显示名称 / 颜色 / 图标，
    /// 不应该获得可变映射或依赖内部 tagId 集合结构，避免浏览面板反向污染筛选状态。
    func tags(for repoId: Int64) -> [Tag] {
        let ids = repoTagsMap[repoId] ?? []
        guard !ids.isEmpty else { return [] }
        return tags
            .filter { ids.contains($0.id) }
            .sorted { $0.sortOrder == $1.sortOrder ? $0.name < $1.name : $0.sortOrder < $1.sortOrder }
    }

    /// 规则摘要格式化上下文（tag id → 显示名）。
    func smartCollectionSummaryContext() -> SmartCollectionRuleSummary.Context {
        SmartCollectionRuleSummary.Context.from(tags: tags)
    }

    /// 用户智能集合的完整生效规则：Manage toolbar 快照 + DB 存盘的高阶 predicate。
    ///
    /// **为什么必须 merge**：
    /// - toolbar 只覆盖 scope / 搜索 / Manage 基础筛选；
    /// - Health / OpenSSF / Release 等 advanced 字段只存在 DB `ruleJSON` 里。
    /// - `buildSmartCollectionFilterContext` 与 `SmartCollectionRuleFilter` 必须共用同一份
    ///   merged rule，否则会出现「总览 countRepos=60、列表 filter 后=0」：
    ///   context 按 toolbar（无 healthScoreMin）跳过 Health 加载，filter 却按 merged 规则
    ///   要求 health 分 → 空 snapshots 把全部 repo 滤掉。
    private func effectiveUserSmartCollectionRule() -> SmartCollectionRule? {
        guard let stored = activeUserSmartCollectionRule else { return nil }
        if let toolbar = makeRuleFromCurrentManageFilters() {
            return toolbar.mergingAdvanced(from: stored)
        }
        return stored
    }

    /// 进入用户智能集合后，把 DB 规则灌进 Manage toolbar，让列表与控件一致。
    ///
    /// 刻意不同步 AppSettings：离开集合时不应把 draft 写进全局默认筛选。
    func hydrateManageFilters(from rule: SmartCollectionRule) {
        isHydratingManageFilters = true
        defer { isHydratingManageFilters = false }

        hideArchived = rule.hideArchived
        hideForks = rule.hideForks
        statusFilter = rule.status
        repoLanguageFilter = .all
        selectedTagIds = Set(rule.selectedTagIDs)
        sortOption = rule.sortOption
        smartSearchMode = rule.searchMode
        searchQuery = rule.query ?? ""
    }

    /// 统计规则命中仓库数（scope 查询 + 完整 rule filter）。
    ///
    /// 单规则入口每次新建共享缓存；总览页多条规则的批量入口见数组版
    /// `countRepos(matching:)`，同一批内共享重复取数。
    func countRepos(matching rule: SmartCollectionRule) async throws -> Int {
        try await countRepos(matching: rule, sharing: SmartCollectionCountBatch())
    }

    /// 批量统计多条规则命中数，按输入顺序返回。
    ///
    /// **为什么共享**：逐条调单规则版会为每条规则重复执行规则无关查询（状态表 /
    /// 非空笔记 ID 表）、同 scope 候选取数与 FTS / 语义搜索；共享后收敛为
    /// 「每类数据一批一次」。完全相同的规则只求值一次，首现计数的 `now` 快照
    /// 被复用，避免同批内时间窗 predicate 因求值时刻不同产生临界差异。
    /// 缓存生命周期 = 本次数组调用，不做跨调用缓存。
    /// 单条失败记 0（如语义索引缺 API key），与旧版逐条 `try?` 的兜底语义对等，
    /// 其余规则继续。用 Equatable 线性查重而非字典键：刻意不给 Scope / Rule 补
    /// Hashable，用户集合数量级（两位数内）下比较开销可忽略。
    func countRepos(matching rules: [SmartCollectionRule]) async -> [Int] {
        let batch = SmartCollectionCountBatch()
        var counts = Array(repeating: 0, count: rules.count)
        var evaluated: [(rule: SmartCollectionRule, count: Int)] = []
        for (index, rule) in rules.enumerated() {
            if let hit = evaluated.first(where: { $0.rule == rule }) {
                counts[index] = hit.count
                continue
            }
            let count = (try? await countRepos(matching: rule, sharing: batch)) ?? 0
            evaluated.append((rule: rule, count: count))
            counts[index] = count
        }
        return counts
    }

    /// 共享取数缓存的计数实现；单规则调用传新建缓存，批量调用传同一实例。
    private func countRepos(
        matching rule: SmartCollectionRule,
        sharing batch: SmartCollectionCountBatch
    ) async throws -> Int {
        let (repos, semanticHitMap) = try await fetchRepos(matching: rule, sharing: batch)
        let context = try await buildSmartCollectionFilterContext(
            for: repos,
            rule: rule,
            semanticHitMap: semanticHitMap,
            sharing: batch
        )
        // 规则求值是逐 repo 的纯 CPU 循环（topics JSON 解码 + ISO8601 日期解析），
        // 大库时留在 MainActor 会卡住侧栏 / 贡献草坪；Sendable 快照交给并发执行器。
        return await Self.evaluateRuleCountOnConcurrentExecutor(
            repos: repos,
            rule: rule,
            context: context
        )
    }

    /// 一次批量计数内的共享取数缓存（生命周期 = 单次数组版 `countRepos` 调用）。
    ///
    /// 三层共享，消除总览页逐规则重复取数：
    /// - 规则无关查询：状态表 / 非空笔记 ID 表，一批只取一次；
    /// - scope 候选与 FTS 命中：候选由 scope 决定、FTS 由 query 决定（全局搜索
    ///   不带 scope），各自去重共享；
    /// - 取数键 (scope, query, searchMode)：候选过滤结果与 health / OpenSSF /
    ///   release 上下文，同键规则只取一次。
    @MainActor
    private final class SmartCollectionCountBatch {
        /// 取数键：候选过滤与上下文部件完全由这三个字段决定。
        private struct FetchKey: Equatable {
            let scope: SmartCollectionRule.Scope
            let query: String?
            let searchMode: SmartSearchMode
        }

        /// 同一取数键的共享结果；health 等上下文部件按需填充。
        private final class FetchRecord {
            let repos: [Repo]
            let semanticHitMap: [Int64: SemanticSearchHit]
            var healthSnapshots: [Int64: RepoHealthSnapshot]?
            var openSSFScores: [Int64: Double]?
            var latestReleasePublishedAt: [Int64: String]?

            init(repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit]) {
                self.repos = repos
                self.semanticHitMap = semanticHitMap
            }
        }

        private var records: [(key: FetchKey, record: FetchRecord)] = []
        private var bases: [(scope: SmartCollectionRule.Scope, repos: [Repo])] = []
        private var ftsCache: [(query: String, hits: [Repo])] = []
        private var statusMapCache: [Int64: RepoStatus]?
        private var noteIDsCache: Set<Int64>?

        private func key(for rule: SmartCollectionRule) -> FetchKey {
            FetchKey(
                scope: rule.scope,
                query: rule.query?.trimmingCharacters(in: .whitespacesAndNewlines),
                searchMode: rule.searchMode
            )
        }

        /// 已缓存的取数键结果；未命中返回 nil（调用方取数后 store）。
        func fetchResult(
            for rule: SmartCollectionRule
        ) -> (repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit])? {
            guard let record = records.first(where: { $0.key == key(for: rule) })?.record else { return nil }
            return (repos: record.repos, semanticHitMap: record.semanticHitMap)
        }

        func storeResult(
            _ result: (repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit]),
            for rule: SmartCollectionRule
        ) {
            let fetchKey = key(for: rule)
            guard !records.contains(where: { $0.key == fetchKey }) else { return }
            records.append(
                (key: fetchKey, record: FetchRecord(repos: result.repos, semanticHitMap: result.semanticHitMap))
            )
        }

        /// 按 rule 找共享 record；计数路径总是先 fetchRepos 再取部件，理论上必存在，
        /// 未命中时取数但不缓存属于防御分支。
        private func record(for rule: SmartCollectionRule) -> FetchRecord? {
            records.first(where: { $0.key == key(for: rule) })?.record
        }

        // MARK: 上下文部件（按取数键缓存，首个需要的规则取数，其余复用）

        func healthSnapshots(
            for rule: SmartCollectionRule,
            orFetch fetch: @MainActor () async throws -> [Int64: RepoHealthSnapshot]
        ) async throws -> [Int64: RepoHealthSnapshot] {
            if let cached = record(for: rule)?.healthSnapshots { return cached }
            let value = try await fetch()
            record(for: rule)?.healthSnapshots = value
            return value
        }

        func openSSFScores(
            for rule: SmartCollectionRule,
            orFetch fetch: @MainActor () async throws -> [Int64: Double]
        ) async throws -> [Int64: Double] {
            if let cached = record(for: rule)?.openSSFScores { return cached }
            let value = try await fetch()
            record(for: rule)?.openSSFScores = value
            return value
        }

        func latestReleasePublishedAt(
            for rule: SmartCollectionRule,
            orFetch fetch: @MainActor () async throws -> [Int64: String]
        ) async throws -> [Int64: String] {
            if let cached = record(for: rule)?.latestReleasePublishedAt { return cached }
            let value = try await fetch()
            record(for: rule)?.latestReleasePublishedAt = value
            return value
        }

        // MARK: scope 候选与 FTS 命中

        func baseRepos(for scope: SmartCollectionRule.Scope) -> [Repo]? {
            bases.first(where: { $0.scope == scope })?.repos
        }

        func storeBaseRepos(_ repos: [Repo], for scope: SmartCollectionRule.Scope) {
            guard !bases.contains(where: { $0.scope == scope }) else { return }
            bases.append((scope: scope, repos: repos))
        }

        func ftsHits(for query: String) -> [Repo]? {
            ftsCache.first(where: { $0.query == query })?.hits
        }

        func storeFTSHits(_ hits: [Repo], for query: String) {
            guard !ftsCache.contains(where: { $0.query == query }) else { return }
            ftsCache.append((query: query, hits: hits))
        }

        // MARK: 规则无关查询（一批一次）

        func statusMap(
            orFetch fetch: @MainActor () async throws -> [Int64: RepoStatus]
        ) async throws -> [Int64: RepoStatus] {
            if let statusMapCache { return statusMapCache }
            let value = try await fetch()
            statusMapCache = value
            return value
        }

        func repoIdsWithNonEmptyNotes(
            orFetch fetch: @MainActor () async throws -> Set<Int64>
        ) async throws -> Set<Int64> {
            if let noteIDsCache { return noteIDsCache }
            let value = try await fetch()
            noteIDsCache = value
            return value
        }
    }

    /// 并发执行器上的纯 CPU 规则求值；输入输出均为 Sendable 值，不触碰任何 actor 状态。
    @concurrent
    private nonisolated static func evaluateRuleCountOnConcurrentExecutor(
        repos: [Repo],
        rule: SmartCollectionRule,
        context: SmartCollectionRuleFilterContext
    ) async -> Int {
        SmartCollectionRuleFilter.apply(repos: repos, rule: rule, context: context).count
    }

    private func buildSmartCollectionFilterContext(
        for repos: [Repo],
        rule: SmartCollectionRule? = nil,
        semanticHitMap: [Int64: SemanticSearchHit] = [:],
        sharing batch: SmartCollectionCountBatch? = nil
    ) async throws -> SmartCollectionRuleFilterContext {
        let statusMap: [Int64: RepoStatus]
        let noteIDs: Set<Int64>
        if let batch {
            // 批量计数：状态表 / 非空笔记 ID 表与规则无关，一批只取一次。
            statusMap = try await batch.statusMap(orFetch: { [repoNoteRepository] in
                try await repoNoteRepository.fetchAllStatusMap()
            })
            noteIDs = try await batch.repoIdsWithNonEmptyNotes(orFetch: { [repoNoteRepository] in
                try await repoNoteRepository.fetchRepoIdsWithNonEmptyContent()
            })
        } else {
            // 列表加载路径保持两查并行。
            async let statusMapQuery = repoNoteRepository.fetchAllStatusMap()
            async let noteIDsQuery = repoNoteRepository.fetchRepoIdsWithNonEmptyContent()
            statusMap = try await statusMapQuery
            noteIDs = try await noteIDsQuery
        }
        let repoIds = repos.map(\.id)

        let shouldLoadHealth = rule == nil || rule?.needsHealthSnapshots == true
        let health: [Int64: RepoHealthSnapshot]
        if let rule, rule.needsHealthSnapshots, let batch {
            // 批量计数：同取数键规则共享一份 health 快照，首个需要的规则取数。
            health = try await batch.healthSnapshots(for: rule, orFetch: { [repoHealthRepository, repoIds] in
                guard let repoHealthRepository, !repoIds.isEmpty else { return [:] }
                return try await repoHealthRepository.snapshots(for: repoIds)
            })
        } else if shouldLoadHealth {
            if let repoHealthRepository, !repos.isEmpty {
                health = try await repoHealthRepository.snapshots(for: repoIds)
            } else {
                health = [:]
            }
        } else {
            health = [:]
        }

        let openSSFScores: [Int64: Double]
        if let rule, rule.needsOpenSSFContext, let batch {
            openSSFScores = try await batch.openSSFScores(for: rule, orFetch: { [openSSFScoreRepository, repoIds] in
                guard let openSSFScoreRepository, !repoIds.isEmpty else { return [:] }
                let records = try await openSSFScoreRepository.records(for: repoIds)
                return records.compactMapValues { record in
                    guard record.fetchStatus == .success, let score = record.aggregateScore else { return nil }
                    return score
                }
            })
        } else if rule?.needsOpenSSFContext == true, let openSSFScoreRepository, !repoIds.isEmpty {
            let records = try await openSSFScoreRepository.records(for: repoIds)
            openSSFScores = records.compactMapValues { record in
                guard record.fetchStatus == .success, let score = record.aggregateScore else { return nil }
                return score
            }
        } else {
            openSSFScores = [:]
        }

        let latestReleasePublishedAt: [Int64: String]
        if let rule, rule.needsReleaseContext, let batch {
            latestReleasePublishedAt = try await batch.latestReleasePublishedAt(
                for: rule,
                orFetch: { [releaseRepository, repoIds] in
                    guard let releaseRepository, !repoIds.isEmpty else { return [:] }
                    return try await releaseRepository.latestPublishedAtByRepoIds(repoIds)
                }
            )
        } else if rule?.needsReleaseContext == true, let releaseRepository, !repoIds.isEmpty {
            latestReleasePublishedAt = try await releaseRepository.latestPublishedAtByRepoIds(repoIds)
        } else {
            latestReleasePublishedAt = [:]
        }

        return SmartCollectionRuleFilterContext(
            statusMap: statusMap,
            repoTagsMap: repoTagsMap,
            healthSnapshots: health,
            repoIdsWithNotes: noteIDs,
            openSSFScores: openSSFScores,
            latestReleasePublishedAt: latestReleasePublishedAt,
            semanticHitMap: semanticHitMap,
            now: Date()
        )
    }

    func renameUserSmartCollection(id: String, name: String) async throws {
        guard let smartCollectionRepository,
              var collection = try await smartCollectionRepository.find(id: id) else {
            throw DatabaseError.openFailed(underlying: NSError(
                domain: "SmartCollection",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String.l10n("smartCollections.error.missingRule")]
            ))
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        collection.name = trimmed
        collection.updatedAt = ISO8601DateFormatter.shared.string(from: Date())
        try await smartCollectionRepository.update(collection)
        await refreshSidebar()
    }

    func updateUserSmartCollectionRule(id: String, rule: SmartCollectionRule) async throws {
        guard let smartCollectionRepository,
              var collection = try await smartCollectionRepository.find(id: id) else {
            throw DatabaseError.openFailed(underlying: NSError(
                domain: "SmartCollection",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String.l10n("smartCollections.error.missingRule")]
            ))
        }
        collection.ruleJSON = try SmartCollectionRule.encode(rule)
        collection.updatedAt = ISO8601DateFormatter.shared.string(from: Date())
        try await smartCollectionRepository.update(collection)
        activeUserSmartCollectionRule = rule
        await refreshSidebar()
        await reloadItems(forceRefresh: true)
    }

    /// 把当前 Manage 筛选快照转换成可保存的用户智能集合规则。
    ///
    /// 在用户智能集合内 scope 固定为已保存规则，toolbar 其余字段可编辑后更新。
    func makeRuleFromCurrentManageFilters() -> SmartCollectionRule? {
        let scope: SmartCollectionRule.Scope
        switch selection {
        case .allStars, .allLanguages:
            scope = .allStars
        case .untagged:
            scope = .untagged
        case .language(let language):
            scope = .language(language)
        case .tag(let id):
            scope = .tag(id)
        case .userSmartCollection:
            guard let activeScope = activeUserSmartCollectionRule?.scope else { return nil }
            scope = activeScope
        case .myProjects, .library, .trending, .smartCollectionsHome, .smartCollection,
             .githubStarList, .githubStarListUngrouped:
            return nil
        }

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filters = effectiveGlobalFilterState
        return SmartCollectionRule(
            scope: scope,
            query: trimmedQuery.isEmpty ? nil : trimmedQuery,
            searchModeRaw: smartSearchMode.rawValue,
            statusRaw: filters.statusFilter?.rawValue,
            selectedTagIDs: selectedTagIds.sorted(),
            hideArchived: filters.hideArchived,
            hideForks: filters.hideForks,
            sortRaw: sortOption.rawValue
        )
    }

    private func fetchUserSmartCollections() async throws -> [UserSmartCollection] {
        guard let smartCollectionRepository else { return [] }
        return try await smartCollectionRepository.fetchAll()
    }

    private func fetchGitHubStarLists() async throws -> [GitHubStarList] {
        guard let githubStarListRepository else { return [] }
        return try await githubStarListRepository.fetchAllLists()
    }

    private func fetchGitHubStarListCounts() async throws -> [String: Int] {
        guard let githubStarListRepository else { return [:] }
        return try await githubStarListRepository.repoCountsByList()
    }

    private func fetchGitHubStarListUngroupedCount(accessibleOnly: Bool = false) async throws -> Int {
        guard let githubStarListRepository else { return 0 }
        return try await githubStarListRepository.ungroupedRepoCount(accessibleOnly: accessibleOnly)
    }

    private func fetchGitHubStarListAssignments() async throws -> [Int64: [GitHubStarList]] {
        guard let githubStarListRepository else { return [:] }
        return try await githubStarListRepository.fetchAllListAssignments()
    }

    private func fetchGitHubStarListAIRules() async throws -> [GitHubStarListAIRule] {
        guard let githubStarListRepository else { return [] }
        return try await githubStarListRepository.fetchAllAIRules()
    }

    private func fetchGitHubStarListAIAutoIgnoredRepos() async throws -> [GitHubStarListAIAutoIgnoredRepo] {
        guard let githubStarListRepository else { return [] }
        return try await githubStarListRepository.fetchAIAutoIgnoredRepos()
    }

    /// 一个仓库可以同时属于多个 GitHub Lists；菜单通过这个查询展示每一项的独立状态。
    func isRepo(_ repoID: Int64, inGitHubStarList listID: String) -> Bool {
        githubStarListIDsByRepo[repoID]?.contains(listID) == true
    }

    private func fetchReleaseSubscriptionCount() async throws -> Int {
        guard let releaseSubscriptionRepository else { return 0 }
        return try await releaseSubscriptionRepository.fetchActive().count
    }

    private func fetchUserSmartCollectionRule(id: String) async throws -> SmartCollectionRule {
        guard let smartCollectionRepository,
              let collection = try await smartCollectionRepository.find(id: id),
              let rule = collection.rule else {
            throw DatabaseError.openFailed(underlying: NSError(
                domain: "SmartCollection",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: String.l10n("smartCollections.error.missingRule")]
            ))
        }
        return rule
    }

    /// 内置集合「未入库 Stars」：GitHub 已 star，但尚未加入 Starcat 知识库。
    ///
    /// `repo_notes` 没有行时按 `.outsideLibrary` 处理，和全局 library filter 的语义一致。
    private func fetchOutsideLibraryStars() async throws -> [Repo] {
        let repos = try await repository.fetchAllStarred()
        let libraryStateMap = try await repoNoteRepository.fetchAllLibraryStateMap()
        return repos.filter { repo in
            (libraryStateMap[repo.id] ?? .outsideLibrary) != .inLibrary
        }
    }

    /// 当前 selection 是否可走数据库分页主路径。
    ///
    /// 第一阶段只覆盖最常用且语义直接映射到 SQL 的 Manage 分类。用户智能集合、内置
    /// High Value/Needs Review 等仍依赖额外上下文，继续走旧的全量派生路径。
    private func currentRepoListScopeForDatabasePaging() -> RepoListScope? {
        // Wiki 状态目前来自磁盘 JSON 缓存，不在 SQLite repos 查询里。启用该筛选时先走
        // 内存路径，保证“有/无 Wiki”语义正确；后续若落库索引再恢复分页下推。
        guard effectiveGlobalFilterState.wikiAvailabilityFilter == .unknown else { return nil }
        // 「我的项目」的搜索词能下推 SQL，首屏、追加与全选都必须使用同一查询。
        guard !isSearching || selection == .myProjects else { return nil }

        switch selection {
        case .allStars, .allLanguages:
            return .allStars
        case .myProjects:
            guard let activeUserID else { return nil }
            return .myProjects(userID: activeUserID)
        case .untagged:
            return .untagged
        case .library:
            return .library
        case .language(let language):
            return .language(language)
        case .tag(let tagID):
            return .tag(tagID)
        case .githubStarList(let listID):
            return .githubStarList(listID)
        case .githubStarListUngrouped:
            return .githubStarListUngrouped
        case .smartCollection(.library):
            return .library
        case .trending, .smartCollectionsHome, .smartCollection, .userSmartCollection:
            return nil
        }
    }

    /// 未完成登录态绑定时项目计数必须为 0，不能猜测或复用上一个账号。
    private func fetchMyProjectsCount() async throws -> Int {
        guard let activeUserID else { return 0 }
        return try await repository.fetchListCount(
            scope: .myProjects(userID: activeUserID),
            filters: .empty
        )
    }

    private func fetchProjectFilterOptions() async throws -> ProjectFilterOptions {
        guard let activeUserID else { return .empty }
        return try await repository.fetchProjectFilterOptions(userID: activeUserID)
    }

    /// 仅供无法下推 SQLite 的兼容路径和 hover 预取使用；正常列表仍按页读取。
    private func fetchAllMyProjects() async throws -> [Repo] {
        guard let activeUserID else { return [] }
        var filters = currentRepoListFiltersForDatabasePaging()
        // Wiki 走内存派生，侧栏分面也需要尚未被局部语言 / 标签裁剪的候选集。
        filters.language = .all
        filters.selectedTagIDs = []
        return try await repository.fetchListPage(
            scope: .myProjects(userID: activeUserID),
            filters: filters,
            sort: .starredAtDesc,
            limit: Int.max,
            offset: 0
        )
    }

    private(set) var starredHistoryWindow: ExploreHistoryWindow?

    /// 窗口传入设置快照，现有列表协调器负责取消旧 SQL 与内存查询。
    func applyStarredHistoryWindow(_ window: ExploreHistoryWindow?) async {
        guard starredHistoryWindow != window, !Task.isCancelled else { return }
        starredHistoryWindow = window
        if selection == .allStars { await reloadItems(reason: .filterOrSort) }
    }

    private func currentRepoListFiltersForDatabasePaging() -> RepoListFilters {
        var filters = effectiveGlobalFilterState.repoListFilters(selectedTagIDs: selectedTagIds)
        if selection == .allStars { filters.starredHistoryWindow = starredHistoryWindow }
        if selection == .myProjects {
            if let projectAffiliationFilter {
                filters.project.affiliations = [projectAffiliationFilter]
            }
            if let projectOrganizationFilter {
                filters.project.organizationLogins = [projectOrganizationFilter]
            }
            if let projectVisibilityFilter {
                filters.project.visibilities = [projectVisibilityFilter]
            }
            if let projectPermissionFilter {
                filters.project.permissions = [projectPermissionFilter]
            }
            filters.projectSearchText = searchQuery
        }
        // `.other` 的排除集合来自设置页「感兴趣的语言」；SQL 层需要它才能下推 NOT IN。
        if filters.language == .other {
            filters.excludedLanguages = Set(interestedLanguages)
        }
        return filters
    }

    private func makeDatabaseSnapshotKey() -> DatabaseSnapshotKey? {
        guard !isSearching, currentRepoListScopeForDatabasePaging() != nil else { return nil }
        let filters = currentRepoListFiltersForDatabasePaging()
        return DatabaseSnapshotKey(
            selection: selection,
            starredHistoryWindow: filters.starredHistoryWindow,
            hideArchived: filters.hideArchived,
            hideForks: filters.hideForks,
            status: filters.status?.rawValue,
            star: filters.star.rawValue,
            library: filters.library.rawValue,
            language: filters.language.persistedRawValue,
            selectedLanguages: filters.selectedLanguages,
            license: filters.license,
            skill: filters.skill,
            excludedLanguages: filters.excludedLanguages,
            healthAvailability: filters.healthAvailability.rawValue,
            openSSFAvailability: filters.openSSFAvailability.rawValue,
            tagAvailability: filters.tagAvailability.rawValue,
            readmeAvailability: filters.readmeAvailability.rawValue,
            indexableSourceAvailability: filters.indexableSourceAvailability.rawValue,
            ragIndexState: filters.ragIndexState.cacheKey,
            insightsRisk: filters.insightsRisk.rawValue,
            selectedTagIDs: filters.selectedTagIDs,
            projectAffiliation: filters.project.affiliations.first?.rawValue,
            projectOrganization: filters.project.organizationLogins.first,
            projectVisibility: filters.project.visibilities.first?.rawValue,
            projectPermission: filters.project.permissions.first?.rawValue,
            sort: sortOption.rawValue
        )
    }

    /// 读取时也推进 LRU；expired 快照仍可用于 SWR 首帧，但 `hasCachedItems` 不会阻止后台刷新。
    private func databaseSnapshotForCurrentQuery() -> DatabasePageSnapshot? {
        guard let key = makeDatabaseSnapshotKey(), let snapshot = databaseSnapshots[key],
              !snapshot.hasMore || snapshot.items.count >= pageWindows[listQuery] else {
            return nil
        }
        databaseSnapshotLRU.removeAll { $0 == key }
        databaseSnapshotLRU.append(key)
        return snapshot
    }

    private func storeDatabaseSnapshot(
        items: [Repo],
        statusMap: [Int64: RepoStatus],
        libraryStateMap: [Int64: LibraryState],
        total: Int,
        hasMore: Bool,
        key: DatabaseSnapshotKey
    ) {
        let firstScreen = Array(items.prefix(Self.pageSize))
        let visibleIDs = Set(firstScreen.map(\.id))
        let firstScreenStatus = statusMap.filter { visibleIDs.contains($0.key) }
        let firstScreenLibrary = libraryStateMap.filter { visibleIDs.contains($0.key) }
        databaseSnapshots[key] = DatabasePageSnapshot(
            items: firstScreen,
            statusMap: firstScreenStatus,
            libraryStateMap: firstScreenLibrary,
            total: total,
            hasMore: hasMore || total > firstScreen.count,
            cachedAt: Date()
        )
        databaseSnapshotLRU.removeAll { $0 == key }
        databaseSnapshotLRU.append(key)
        while databaseSnapshotLRU.count > Self.databaseSnapshotCapacity {
            let evicted = databaseSnapshotLRU.removeFirst()
            databaseSnapshots.removeValue(forKey: evicted)
        }
    }

    /// 同步发布已准备好的首屏值，确保 selection 的下一帧不会先渲染上一分类。
    private func publishDatabaseSnapshot(_ snapshot: DatabasePageSnapshot) {
        isDatabasePagingActive = true
        publishedListQuery = listQuery
        appendFailed = false
        let idsIdentical = snapshot.items.count == items.count &&
            zip(snapshot.items, items).allSatisfy { $0.id == $1.id }
        rawItems = snapshot.items
        filteredSorted = snapshot.items
        visibleRepoTotalCount = snapshot.total
        items = snapshot.items
        databasePageIDs = Set(snapshot.items.map(\.id))
        databasePageOffset = snapshot.items.count
        currentPage = max(1, (databasePageOffset + Self.pageSize - 1) / Self.pageSize)
        hasMore = snapshot.hasMore
        statusMap = snapshot.statusMap
        libraryStateMap = snapshot.libraryStateMap
        if !idsIdentical {
            itemsRevision &+= 1
        }
        if let id = selectedRepoID, !snapshot.items.contains(where: { $0.id == id }) {
            selectedRepoID = nil
        }
    }

    private func removeDatabaseSnapshots(
        where shouldRemove: (DatabaseSnapshotKey) -> Bool
    ) {
        let staleKeys = databaseSnapshotLRU.filter(shouldRemove)
        staleKeys.forEach { databaseSnapshots.removeValue(forKey: $0) }
        databaseSnapshotLRU.removeAll(where: shouldRemove)
    }

    private func clearDatabaseSnapshots() {
        databaseSnapshots.removeAll(keepingCapacity: true)
        databaseSnapshotLRU.removeAll(keepingCapacity: true)
    }

    /// 不参与成员关系的 metadata 变化直接 patch 快照；参与筛选 / scope 的快照由调用方先失效。
    private func patchDatabaseSnapshotMetadata(
        repoId: Int64,
        status: RepoStatus? = nil,
        libraryState: LibraryState? = nil
    ) {
        for key in databaseSnapshotLRU {
            guard var snapshot = databaseSnapshots[key],
                  snapshot.items.contains(where: { $0.id == repoId }) else { continue }
            var nextStatusMap = snapshot.statusMap
            var nextLibraryStateMap = snapshot.libraryStateMap
            if let status { nextStatusMap[repoId] = status }
            if let libraryState { nextLibraryStateMap[repoId] = libraryState }
            snapshot = DatabasePageSnapshot(
                items: snapshot.items,
                statusMap: nextStatusMap,
                libraryStateMap: nextLibraryStateMap,
                total: snapshot.total,
                hasMore: snapshot.hasMore,
                cachedAt: snapshot.cachedAt
            )
            databaseSnapshots[key] = snapshot
        }
    }

    /// Cmd+A 使用的全集快照。
    ///
    /// 数据库分页模式下不再持有 `filteredSorted` 全集，所以全选需要单独查轻量投影；
    /// 旧路径仍从 `filteredSorted` 构造，保持智能集合/语义搜索行为不变。
    func selectionSnapshotsForCurrentQuery() async -> [SelectionSnapshot] {
        guard let scope = currentRepoListScopeForDatabasePaging() else {
            return filteredSorted.map {
                SelectionSnapshot(ghRepoId: $0.id, owner: $0.owner, name: $0.name)
            }
        }
        let filters = currentRepoListFiltersForDatabasePaging()
        return (try? await repository.fetchListSelectionSnapshots(
            scope: scope,
            filters: filters,
            sort: sortOption
        )) ?? []
    }

    private func fetchRepos(
        matching rule: SmartCollectionRule,
        sharing batch: SmartCollectionCountBatch? = nil
    ) async throws -> (repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit]) {
        if let cached = batch?.fetchResult(for: rule) { return cached }

        let base: [Repo]
        if let cachedBase = batch?.baseRepos(for: rule.scope) {
            base = cachedBase
        } else {
            switch rule.scope {
            case .allStars:
                base = try await repository.fetchAllStarred()
            case .untagged:
                base = try await repository.fetchUntagged()
            case .language(let language):
                base = try await repository.fetchByLanguage(language)
            case .tag(let tagID):
                base = try await repoTagRepository.fetchRepos(forTag: tagID)
            }
            batch?.storeBaseRepos(base, for: rule.scope)
        }

        guard let query = rule.query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            let result = (repos: base, semanticHitMap: [:] as [Int64: SemanticSearchHit])
            batch?.storeResult(result, for: rule)
            return result
        }

        if rule.searchMode == .semantic {
            guard let semanticSearchService else {
                throw SemanticSearchError.missingAPIKey
            }
            let ftsHitIDs = Set(try await ftsHits(for: query, sharing: batch).map(\.id))
            let hits = try await semanticSearchService.search(query: query, candidates: base, ftsHitIDs: ftsHitIDs)
            let result = (
                repos: hits.map(\.repo),
                semanticHitMap: Dictionary(uniqueKeysWithValues: hits.map { ($0.repo.id, $0) })
            )
            batch?.storeResult(result, for: rule)
            return result
        } else {
            let hitIDs = Set(try await ftsHits(for: query, sharing: batch).map(\.id))
            let result = (repos: base.filter { hitIDs.contains($0.id) }, semanticHitMap: [:] as [Int64: SemanticSearchHit])
            batch?.storeResult(result, for: rule)
            return result
        }
    }

    /// FTS 命中按 query 缓存；`sharing` 为 nil 时现场查询（单规则原行为）。
    private func ftsHits(for query: String, sharing batch: SmartCollectionCountBatch?) async throws -> [Repo] {
        if let cached = batch?.ftsHits(for: query) { return cached }
        let hits = try await repository.searchFTS(query: query)
        batch?.storeFTSHits(hits, for: query)
        return hits
    }

    private func currentSemanticIndexScopeForSearch() -> SemanticIndexScope {
        if smartSearchMode == .semantic {
            return semanticSearchScope
        }
        if case .smartCollection(let kind) = selection, kind == .library {
            return .knowledge
        }
        if selection == .smartCollectionsHome {
            return .all
        }
        return .starred
    }

    private func fetchSearchCandidates(scope: SemanticIndexScope) async throws -> [Repo] {
        switch scope {
        case .starred:
            let starred = try await repository.fetchAllStarred()
            return SemanticIndexScope.selectCandidates(scope: scope, starred: starred, knowledge: [])
        case .knowledge:
            let knowledge = try await repository.fetchKnowledgeRepos()
            return SemanticIndexScope.selectCandidates(scope: scope, starred: [], knowledge: knowledge)
        case .all:
            let starred = try await repository.fetchAllStarred()
            let knowledge = try await repository.fetchKnowledgeRepos()
            return SemanticIndexScope.selectCandidates(scope: scope, starred: starred, knowledge: knowledge)
        }
    }

    /// FTS/语义排序仍走已有入口；只裁剪明确属于 All Stars 的候选，不改全局搜索。
    private nonisolated static func starHistoryCandidates(_ repos: [Repo], window: ExploreHistoryWindow?) async -> [Repo] {
        guard let window else { return repos }
        let task = Task.detached(priority: .userInitiated) {
            repos.filter { !Task.isCancelled && $0.isStarred && window.containsStar($0.starredAt) }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func searchFTS(query: String, scope: SemanticIndexScope) async throws -> [Repo] {
        switch scope {
        case .starred:
            return try await repository.searchFTS(query: query)
        case .knowledge:
            return try await repository.searchKnowledgeFTS(query: query)
        case .all:
            let starred = try await repository.searchFTS(query: query)
            let knowledge = try await repository.searchKnowledgeFTS(query: query)
            return SemanticIndexScope.selectCandidates(scope: scope, starred: starred, knowledge: knowledge)
        }
    }

    // MARK: - HOM-179：标签墙多选 actions

    /// 切换某个 tag 在多选集合中的勾选状态。
    ///
    /// 标签始终收窄当前基础范围，多标签之间保持 OR。
    /// 关键约束：`Set.insert/remove` 走值语义；写回 `selectedTagIds` 时整个 Set
    /// 被替换，didSet 一定触发。
    func toggleSelectedTag(_ tagId: String) {
        guard canFilterByTags else { return }
        var next = selectedTagIds
        if next.contains(tagId) {
            next.remove(tagId)
        } else {
            next.insert(tagId)
        }

        selectedTagIds = next
    }

    /// 一键清空所有已选 tag。
    /// `Set` 已为空时 didSet 会被自身 guard 阻断，不会触发不必要的 applyView。
    func clearSelectedTags() {
        guard !selectedTagIds.isEmpty else { return }
        selectedTagIds = []
    }

    /// 重新加载中栏列表。
    ///
    /// 派发逻辑：
    /// - 若有非空 searchQuery → FTS5 搜索（忽略 selection，因为搜索是全局的）
    /// - 否则按 selection 派发到对应查询
    ///
    /// HOM-46 优化（stale-while-revalidate）：
    /// - 切换到已有缓存的分类时，先立即展示缓存（isRefreshing=true 展示后台刷新指示）
    /// - 后台发起新请求，新数据到达后更新缓存并刷新视图
    /// - 无缓存时 isLoading=true 显示骨架屏，直到首次数据到达
    ///
    /// D-05：race 防护策略 ——
    /// 1. 入口先 `cancel()` 旧 task（旧 task 内部的 await 会被标记 isCancelled）
    /// 2. 启动新 Task 真正发起查询
    /// 3. 查询返回后 `guard !Task.isCancelled` → 旧 task 直接 return，**完全不动 state**
    ///    （否则 defer 形式的 `isLoading = false` 会覆盖新 task 刚写的 true，引发 UI 闪烁）
    /// 4. 用 `Result<[Repo], Error>` 局部变量延迟 throw 处理，让 cancel 检查在 catch 之前发生
    ///
    /// 为什么不靠 SwiftUI `.task(id:)` 自动取消？
    /// SwiftUI 的 task cancel 只能终止外层 await `reloadItems()`，无法穿透到 reloadItems
    /// 内部 await `repository.fetch...()`。已进入 GRDB 查询的旧调用仍会跑完；统一 coordinator
    /// 用 cancel + generation / identity 双校验阻止旧结果发布，根治"A → B → A 覆盖 B"闪烁。
    private func makeReloadIdentity(
        forceRefresh: Bool,
        pageIntent: ReloadIdentity.PageIntent = .initial
    ) -> ReloadIdentity {
        ReloadIdentity(
            selection: selection,
            filters: currentRepoListFiltersForDatabasePaging(),
            sortOption: sortOption,
            forceRefresh: forceRefresh,
            searchQuery: searchQuery,
            searchMode: smartSearchMode,
            pageIntent: pageIntent
        )
    }

    /// 为完整列表刷新建立稳定、互相独立的性能基线。
    ///
    /// 基线包住数据库分页和内存查询两条路径，而不是只记录某个 fetch；用户 Smart Collection
    /// 叠加搜索时允许嵌套区间，便于 Instruments 分别回答“集合切换”和“搜索模式”各自耗时。
    /// signpost 名称保持静态，绝不写入搜索词或集合名称等用户数据。
    private func repoListPerformanceBaselineSpans() -> [PerformanceSpan] {
        var spans: [PerformanceSpan] = []

        switch selection {
        case .smartCollection:
            spans.append(.systemSmartCollectionBaseline)
        case .userSmartCollection:
            spans.append(.userSmartCollectionBaseline)
        default:
            break
        }

        if isSearching {
            spans.append(smartSearchMode == .semantic ? .semanticSearchBaseline : .keywordSearchBaseline)
        }
        return spans
    }

    func reloadItems(
        forceRefresh: Bool = false,
        reason reloadReason: ManageReloadReason = .unspecified
    ) async {
        defer {
            if forceRefresh { sidebarFacetDataRevision &+= 1 }
        }
        let identity = makeReloadIdentity(forceRefresh: forceRefresh)
        #if DEBUG
        AppLog.ui.notice("[switch-cat] T1 reloadItems entered reason=\(reloadReason.rawValue, privacy: .public) +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
        #endif

        if let coalescedTask = reloadCoordinator.coalescedTask(for: identity) {
            #if DEBUG
            AppLog.ui.notice("[switch-cat] coalesced duplicate reload generation=\(self.reloadCoordinator.generation) reason=\(reloadReason.rawValue, privacy: .public) scope=\(identity.safeSelectionKind, privacy: .public)")
            #endif
            await coalescedTask.value
            return
        }

        let generation = reloadCoordinator.beginQuery(identity: identity)
        defer { reloadCoordinator.finishQuery(generation: generation, identity: identity) }
        let baselineTokens = repoListPerformanceBaselineSpans().map {
            PerformanceTracer.shared.begin($0)
        }
        defer {
            for token in baselineTokens.reversed() {
                PerformanceTracer.shared.end(token)
            }
        }
        #if DEBUG
        AppLog.ui.notice("[switch-cat] reload begin generation=\(generation) reason=\(reloadReason.rawValue, privacy: .public) scope=\(identity.safeSelectionKind, privacy: .public)")
        #endif

        await loadRepoPinsIfNeeded()
        guard reloadCoordinator.isCurrent(generation: generation, identity: identity) else { return }

        let databaseScope = PerformanceTracer.shared.trace(.manageRoute) {
            currentRepoListScopeForDatabasePaging()
        }
        // 项目关键字搜索必须留在 `.myProjects` 数据库 scope 内，不能落到全局 Stars FTS。
        // 其它分类继续沿用现有 FTS / 语义搜索路径。
        if let scope = databaseScope {
            let reason: DatabasePageReloadReason = (isDatabasePagingActive && publishedListQuery == listQuery && (forceRefresh || items.count > Self.pageSize))
                ? .refreshPreservingPage
                : .reset
            await reloadDatabasePagedItems(
                scope: scope,
                reason: reason,
                generation: generation,
                identity: identity
            )
            return
        }

        isDatabasePagingActive = false

        if selection == .smartCollectionsHome, !isSearching {
            rawItems = []
            filteredSorted = []
            visibleRepoTotalCount = 0
            items = []
            hasMore = false
            isLoading = false
            isRefreshing = false
            loadError = nil
            return
        }

        // HOM-46：stale-while-revalidate 优化。
        // 先检查缓存：若有且未过期，立即展示缓存，后台刷新。
        // 若无缓存，先显示 isLoading=true 直到首次数据到达。
        let isUserSmartCollectionSelection: Bool = {
            if case .userSmartCollection = selection { return true }
            return false
        }()
        let shouldUseListCache = identity.filters.starredHistoryWindow == nil && !isSearching &&
            !isUserSmartCollectionSelection &&
            effectiveGlobalFilterState.wikiAvailabilityFilter == .unknown &&
            !effectiveGlobalFilterState.hasInsightsDrillDownFilters
        let cached = shouldUseListCache ? listCache[selection] : nil
        let hasStaleCache = cached != nil

        if hasStaleCache {
            #if DEBUG
            AppLog.ui.notice("[switch-cat] T2 cache HIT, items=\(cached!.rawItems.count) +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
            #endif
            // 有缓存：立即用缓存数据填充 UI，同时后台刷新
            if sortOption == .healthScoreDesc {
                await refreshHealthSortSnapshotsIfNeeded(for: cached!.rawItems)
            } else if sortOption == .openSSFScoreDesc {
                await refreshOpenSSFSortScoresIfNeeded(for: cached!.rawItems)
            }
            guard reloadCoordinator.isCurrent(generation: generation, identity: identity) else { return }
            PerformanceTracer.shared.trace(.manageCache) {
                loadFromCache(cached!)
            }
            if !forceRefresh && !cached!.isExpired {
                // 普通 Manage 分类切换的事实源就是内存缓存。这里直接返回，避免马上再跑一次
                // 700ms 级别的 DB 重查，并在结束时因为 isRefreshing=false 触发第二次整栏 body 重算。
                // 过期缓存不走这个分支，仍按 SWR 继续后台刷新，保证 5 分钟 TTL 有效。
                // 数据真实变化路径（同步完成、标签/状态修改、取消 Star）统一传 forceRefresh=true。
                if isRefreshing { isRefreshing = false }
                if loadError != nil { loadError = nil }
                #if DEBUG
                AppLog.ui.notice("[switch-cat] T3 cache fresh, skip bg fetch +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
                #endif
                return
            }
            isRefreshing = true
        } else {
            #if DEBUG
            AppLog.ui.notice("[switch-cat] T2 cache MISS, will show skeleton +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
            #endif
            // 无缓存：显示加载状态
            isLoading = true
            isRefreshing = false
        }
        loadError = nil

        #if DEBUG
        AppLog.ui.notice("[switch-cat] T3 state updated (items=\(self.items.count), itemsRev=\(self.itemsRevision), isLoading=\(self.isLoading), isRefreshing=\(self.isRefreshing)) +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
        #endif

        let task = Task { [weak self] in
            guard let self else { return }

            let outcome: Result<(repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit]), Error>
            let fetchedStatusMap: [Int64: RepoStatus]
            let fetchedLibraryStateMap: [Int64: LibraryState]
            let fetchedWikiAvailabilityMap: [Int64: Bool]

            do {
                // HOM-46 性能优化（2026-06-02）：把 repo fetch 和 status map fetch 真正并行。
                //
                // 改造前：fetched = await fetchAllStarred() ⇒ ids = fetched.map(\.id) ⇒ await fetchStatusMap(ids)
                //   两次 await 串行，且 fetchStatusMap 还要传 1810 个参数走 IN(...) SQL 解析。
                //   实测合计 ~600ms。
                //
                // 改造后：repo fetch 与 fetchAllStatusMap()（全表，无参数）用 async let 并行启动。
                //   理论上耗时取较慢者，最优情况能省掉 ~150ms。
                //
                // status map 使用 `async let` 而非 `Task { }`：
                //   - async let 是结构化并发，作用域结束自动等待 / 传播取消
                //   - 与现有 race 防护（外层 Task.isCancelled 检查）天然兼容
                //   - 不需要额外 cancel 管理
                let fetchedTask: () async throws -> (repos: [Repo], semanticHitMap: [Int64: SemanticSearchHit]) = {
                    if self.isSearching {
                        if case .userSmartCollection = self.selection,
                           let scopedRule = self.makeRuleFromCurrentManageFilters() {
                            return try await self.fetchRepos(matching: scopedRule)
                        }
                        if self.smartSearchMode == .semantic {
                            guard let semanticSearchService = self.semanticSearchService else {
                                throw SemanticSearchError.missingAPIKey
                            }
                            let searchScope = self.currentSemanticIndexScopeForSearch()
                            // 2026-06-14 dong4j：先 FTS 拿命中 ID 集合，再调语义搜索（思路 1，C 加权）。
                            // FTS5 是本地 SQLite 查询，毫秒级零成本；ftsHitIDs 仅作排序加权信号
                            // 不做硬过滤，保住"语义同义但字面没匹"的纯向量召回能力。
                            let rawCandidates = try await self.fetchSearchCandidates(scope: searchScope)
                            let candidates = await Self.starHistoryCandidates(rawCandidates, window: identity.filters.starredHistoryWindow)
                            let ftsHits = try await self.searchFTS(query: self.searchQuery, scope: searchScope)
                            let ftsHitIDs = Set(ftsHits.map(\.id))
                            let hits = try await semanticSearchService.search(
                                query: self.searchQuery,
                                candidates: candidates,
                                ftsHitIDs: ftsHitIDs
                            )
                            return (
                                repos: hits.map(\.repo),
                                semanticHitMap: Dictionary(uniqueKeysWithValues: hits.map { ($0.repo.id, $0) })
                            )
                        } else {
                            let searchScope = self.currentSemanticIndexScopeForSearch()
                            let hits = try await self.searchFTS(query: self.searchQuery, scope: searchScope)
                            return (repos: await Self.starHistoryCandidates(hits, window: identity.filters.starredHistoryWindow), semanticHitMap: [:])
                        }
                    } else {
                        var repos: [Repo]
                        switch self.selection {
                        case .trending:
                            repos = [] // Placeholder for W7 Trending
                        case .allStars, .allLanguages:
                            if let window = identity.filters.starredHistoryWindow {
                                var filters = RepoListFilters.empty
                                filters.starredHistoryWindow = window
                                repos = try await self.repository.fetchListPage(scope: .allStars, filters: filters,
                                                                               sort: .starredAtDesc, limit: Int.max, offset: 0)
                            } else {
                                repos = try await self.repository.fetchAllStarred()
                            }
                        case .myProjects:
                            repos = try await self.fetchAllMyProjects()
                        case .untagged:
                            repos = try await self.repository.fetchUntagged()
                        case .library:
                            repos = try await self.repository.fetchKnowledgeRepos()
                        case .smartCollectionsHome:
                            repos = []
                        case .smartCollection(let kind):
                            if kind == .library {
                                repos = try await self.repository.fetchKnowledgeRepos()
                            } else if kind == .outsideLibraryStars {
                                repos = try await self.fetchOutsideLibraryStars()
                            } else if kind == .noTags {
                                repos = try await self.repository.fetchUntagged()
                            } else if kind == .using {
                                repos = try await self.repoNoteRepository.fetchRepos(byStatus: .using)
                            } else {
                                let all = try await self.repository.fetchAllStarred()
                                let snapshots = try await self.repoHealthRepository?.snapshots(for: all.map(\.id)) ?? [:]
                                repos = all.filter { repo in
                                    Self.matchesSmartCollection(
                                        repo: repo,
                                        health: snapshots[repo.id],
                                        status: nil,
                                        kind: kind
                                    )
                                }
                            }
                        case .userSmartCollection(let id):
                            let storedRule = try await self.fetchUserSmartCollectionRule(id: id)
                            self.activeUserSmartCollectionRule = storedRule
                            self.hydrateManageFilters(from: storedRule)
                            let fullRule = self.effectiveUserSmartCollectionRule() ?? storedRule
                            let result = try await self.fetchRepos(matching: fullRule)
                            self.smartCollectionFilterContext = try await self.buildSmartCollectionFilterContext(
                                for: result.repos,
                                rule: fullRule,
                                semanticHitMap: result.semanticHitMap
                            )
                            return result
                        case .language(let lang):
                            repos = try await self.repository.fetchByLanguage(lang)
                        case .tag(let tagId):
                            repos = try await self.repoTagRepository.fetchRepos(forTag: tagId)
                        case .githubStarList(let listId):
                            repos = try await self.repository.fetchListPage(
                                scope: .githubStarList(listId),
                                filters: .empty,
                                sort: self.sortOption,
                                limit: 100_000,
                                offset: 0
                            )
                        case .githubStarListUngrouped:
                            repos = try await self.repository.fetchListPage(
                                scope: .githubStarListUngrouped,
                                filters: .empty,
                                sort: self.sortOption,
                                limit: 100_000,
                                offset: 0
                            )
                        }

                        return (repos: repos, semanticHitMap: [:])
                    }
                }

                async let statusMapAsync: [Int64: RepoStatus] = self.repoNoteRepository.fetchAllStatusMap()
                async let libraryStateMapAsync: [Int64: LibraryState] = self.repoNoteRepository.fetchAllLibraryStateMap()

                let fetched = try await fetchedTask()
                async let wikiAvailabilityAsync = self.loadWikiAvailabilityIfNeeded(for: fetched.repos)
                fetchedStatusMap = (try? await statusMapAsync) ?? [:]
                fetchedLibraryStateMap = (try? await libraryStateMapAsync) ?? [:]
                fetchedWikiAvailabilityMap = await wikiAvailabilityAsync

                outcome = .success(fetched)
            } catch {
                fetchedStatusMap = [:]
                fetchedLibraryStateMap = [:]
                fetchedWikiAvailabilityMap = [:]
                outcome = .failure(error)
            }

            // race 防护：被新一轮 reloadItems 取消的旧 task 直接丢弃结果
            guard !Task.isCancelled,
                  self.reloadCoordinator.isCurrent(generation: generation, identity: identity)
            else { return }

            #if DEBUG
            AppLog.ui.notice("[switch-cat] T5 bg fetch done +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
            #endif

            switch outcome {
            case .success(let result):
                let fetched = result.repos
                self.semanticHitMap = result.semanticHitMap
                async let health: Void = self.refreshHealthSortSnapshotsIfNeeded(for: fetched)
                async let openSSF: Void = self.refreshOpenSSFSortScoresIfNeeded(for: fetched)
                _ = await (health, openSSF)
                guard !Task.isCancelled,
                      self.reloadCoordinator.isCurrent(generation: generation, identity: identity)
                else { return }
                // 更新缓存（无论 UI 是否需要重渲染，都用最新数据替换 cache entry，
                // 让下次切回这个分类时拿到 freshest 数据）
                if shouldUseListCache {
                    self.listCache[self.selection] = CacheEntry(
                        rawItems: fetched,
                        statusMap: fetchedStatusMap,
                        libraryStateMap: fetchedLibraryStateMap,
                        cachedAt: Date()
                    )
                }

                // ⚡ HOM-46 性能补丁（2026-06-02）：
                // SWR 后台 fetch 完成后，如果拉到的数据与已显示数据**完全一致**（同一批 ID + 同一份
                // statusMap），则**只更新底层 rawItems / statusMap 引用，不调用 applyView**。
                //
                // 为什么这样做：
                // - 保留快照和 revision 能让内存分页列表维持身份，避免相同结果重建列表或重读行徽标。
                //
                // 比较策略（fail-fast）：先比 ID 序列长度，再 zip 比每个 ID。statusMap 字典等值用 ==。
                // 这两步对 1800+ 条数据测下来 < 5ms，远低于一次 applyView + UI 重建的代价。
                //
                // 严格遵循"任一字段差异都重建"——只跳过完全相同的情况。Repo.== 用 id 不是全字段，
                // 所以这里手动比 id 序列，未来如果 sync 真的拉到了"id 相同但 stars 变了"的更新，
                // 我们暂时会漏渲染——但这种情况下一次切回当前分类（cache 已经被这里更新了）就会
                // 触发完整 applyView 修正回来。可接受。
                let idsIdentical = fetched.count == self.rawItems.count &&
                                   zip(fetched, self.rawItems).allSatisfy { $0.id == $1.id }
                let statusIdentical = fetchedStatusMap == self.statusMap
                let libraryIdentical = fetchedLibraryStateMap == self.libraryStateMap
                let wikiIdentical = fetchedWikiAvailabilityMap == self.wikiAvailabilityMap
                // 用户智能集合：rawItems ID 序列可能与 All Stars 相同，但 filter context / 规则不同，
                // 不能走静默跳过，否则 items 仍停留在上一分类的 filteredSorted（常见表现：空列表）。
                let mustReapplyView = isUserSmartCollectionSelection || self.publishedListQuery != self.listQuery

                if idsIdentical && statusIdentical && libraryIdentical && wikiIdentical && !mustReapplyView {
                    // 静默更新底层引用（rawItems / statusMap 是 private 属性，不参与视图重建）。
                    // 不动 items / itemsRevision → 不触发 SwiftUI re-render，避免第二波动画。
                    // ID 序列未变时 rawItems.didSet 不再抬高分面 revision，侧栏数字可保留。
                    self.rawItems = fetched
                    self.statusMap = fetchedStatusMap
                    self.libraryStateMap = fetchedLibraryStateMap
                    self.wikiAvailabilityMap = fetchedWikiAvailabilityMap
                    #if DEBUG
                    AppLog.ui.notice("[switch-cat] T6' bg fetch identical, skipped applyView +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
                    #endif
                } else {
                    // 数据真的变了（同步刚结束 / 用户操作改了 status / R-07 firstPageWrittenAt 触发等）
                    // → 走完整 applyView，但 resetPage: false 保留用户滚动位置
                    // （preserveScrollPosition：A 收尾的"100 → 1800"切换对用户透明的关键）。
                    self.rawItems = fetched
                    self.statusMap = fetchedStatusMap
                    self.libraryStateMap = fetchedLibraryStateMap
                    self.wikiAvailabilityMap = fetchedWikiAvailabilityMap
                    PerformanceTracer.shared.trace(.manageDerive) {
                        self.applyView(resetPage: false)
                    }
                    #if DEBUG
                    AppLog.ui.notice("[switch-cat] T6 applyView done after bg fetch +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
                    #endif
                }
                // 等 rawItems / applyView 落定后再关 loading，避免分面任务对着旧候选集算完又被冲掉。
                self.isLoading = false
                self.isRefreshing = false
            case .failure(let error):
                self.semanticHitMap = [:]
                self.isLoading = false
                self.isRefreshing = false
                let friendly = UserFacingError.map(
                    error,
                    operation: String.l10n("diagnostics.operation.loadStars"),
                    service: "Starcat",
                    impact: self.rawItems.isEmpty ? .blocked : .none, summary: .databaseUnavailable
                )
                self.loadError = friendly.message
                // 缓存加载已展示过的数据，失败不清理
                if self.rawItems.isEmpty {
                    self.items = []
                }
                AppLog.database.error("reloadItems failed: \(error.localizedDescription, privacy: .public)")
                friendly.record(category: "home", operation: "reloadItems", service: "local-database")
            }
        }

        reloadCoordinator.installQueryTask(task, generation: generation)
        #if DEBUG
        AppLog.ui.info("[switch-cat] T4 bg task started, await begins +\(Self.msSinceT0, format: .fixed(precision: 1))ms")
        #endif
        await PerformanceTracer.shared.trace(.manageInitialLoad, task: task)
    }

    /// 数据库分页加载意图。
    ///
    /// 分开建模是为了避免“滚动追加”和“整栏刷新”共用同一套状态写入：
    /// - `.append` 只追加下一页，不 bump `itemsRevision`，让 List 保持滚动上下文；
    /// - `.reset` 用于筛选/排序/首次进入，允许重建快照；
    /// - `.refreshPreservingPage` 用于同步完成后的后台刷新，保留已加载页数；
    /// - `.jump` 仅用于外部导航，一次加载到目标页，避免逐页请求和逐页发布 UI。
    private enum DatabasePageReloadReason: Equatable {
        case reset
        case append
        case refreshPreservingPage
        case jump(Int)
    }

    /// 普通 Manage 分类的数据库分页加载。
    ///
    /// 核心约束：触底追加必须是真正的 `OFFSET + LIMIT`，不能重新查询并替换
    /// “已加载累计前缀”。否则数据量越大，SwiftUI 每次滚到底要 diff 的数组越长，
    /// 1800+ 条时就会出现滚动不顺滑甚至跳回顶部。
    private func reloadDatabasePagedItems(
        scope: RepoListScope,
        reason: DatabasePageReloadReason,
        generation: UInt64,
        identity: ReloadIdentity
    ) async {
        isDatabasePagingActive = true

        let snapshotKey = makeDatabaseSnapshotKey()
        if reason == .reset,
           !identity.forceRefresh,
           let cached = databaseSnapshotForCurrentQuery() {
            publishDatabaseSnapshot(cached)
            isLoading = false
            loadError = nil
            if !cached.isExpired {
                isRefreshing = false
                return
            }
            // TTL 过期只代表需要后台更新，不代表旧首屏不可用。
            isRefreshing = true
        }

        if reason == .reset {
            currentPage = 1
        }

        let isAppend = reason == .append
        let requestedLimit: Int
        let queryLimit: Int
        let queryOffset: Int
        if isAppend {
            // OFFSET 已经是上一批的真实边界；新批大小只依据当前已加载行数决定。
            // 这样浅层保持 40 行跟手，深层切换到 120 行，减少主线程发布次数。
            requestedLimit = ListPaginationPolicy.repoCardAppendCount(
                afterLoadedCount: databasePageOffset
            )
            queryLimit = requestedLimit + 1
            queryOffset = databasePageOffset
        } else {
            switch reason {
            case .refreshPreservingPage:
                requestedLimit = max(
                    ListPaginationPolicy.repoCardInitialCount,
                    pageWindows[listQuery],
                    items.count
                )
            case .jump(let targetCount):
                requestedLimit = max(
                    ListPaginationPolicy.repoCardInitialCount,
                    pageWindows[listQuery],
                    targetCount
                )
            case .reset, .append:
                requestedLimit = max(
                    ListPaginationPolicy.repoCardInitialCount,
                    pageWindows[listQuery]
                )
            }
            queryLimit = requestedLimit + 1
            queryOffset = 0
        }
        let filters = currentRepoListFiltersForDatabasePaging()
        let requestedListQuery = listQuery

        if items.isEmpty {
            isLoading = true
        } else if !isAppend {
            isRefreshing = true
        }
        loadError = nil
        appendFailed = false

        let task = Task { [weak self] in
            guard let self else { return }
            let result: Result<(
                [Repo],
                [Int64: RepoStatus],
                [Int64: LibraryState],
                [Int64: UserProject],
                [Int64: Int]
            ), Error>
            let countResult: Result<Int, Error>
            do {
                if let beforeDatabasePageFetchForTesting = self.beforeDatabasePageFetchForTesting {
                    await beforeDatabasePageFetchForTesting()
                    guard !Task.isCancelled,
                          self.reloadCoordinator.isCurrent(generation: generation, identity: identity)
                    else { return }
                }
                async let reposTask = self.repository.fetchListPage(
                    scope: scope,
                    filters: filters,
                    sort: identity.sortOption,
                    limit: queryLimit,
                    offset: queryOffset
                )
                async let countTask = self.fetchDatabaseListCount(
                    scope: scope,
                    filters: filters,
                    shouldFetch: !isAppend
                )
                let databaseInterval = PerformanceTracer.shared.begin(.manageDatabaseQuery)
                let rowsWithSentinel: [Repo]
                do {
                    rowsWithSentinel = try await reposTask
                    PerformanceTracer.shared.end(databaseInterval)
                } catch {
                    PerformanceTracer.shared.end(databaseInterval)
                    throw error
                }
                let pageRows = Array(rowsWithSentinel.prefix(requestedLimit))
                // R-07.4：DB 分页路径只读取当前落到 UI 的 rows 的状态。
                // `fetchAllStatusMap()` 曾适合“全量 repos 已在内存”的旧路径；真实分页后每次 append
                // 都全表扫 repo_notes 会把滚动成本重新绑回用户数据总量。
                let visibleStatusIDs = pageRows.map(\.id)
                async let statusMapTask = self.repoNoteRepository.fetchStatusMap(repoIds: visibleStatusIDs)
                async let libraryStateMapTask = self.repoNoteRepository.fetchLibraryStateMap(repoIds: visibleStatusIDs)
                let projectUserID: Int64? = {
                    if case .myProjects(let userID) = scope { return userID }
                    return nil
                }()
                async let projectRelationsTask: [Int64: UserProject] = {
                    guard let projectUserID else { return [:] }
                    return try await self.repository.fetchProjectRelations(
                        userID: projectUserID,
                        repoIDs: visibleStatusIDs
                    )
                }()
                async let projectGrowthTask: [Int64: Int] = {
                    guard projectUserID != nil else { return [:] }
                    return try await self.repository.fetchLocalStarGrowth30Days(
                        repoIDs: visibleStatusIDs,
                        now: Date()
                    )
                }()
                let pageStatusMap = (try? await statusMapTask) ?? [:]
                let pageLibraryStateMap = (try? await libraryStateMapTask) ?? [:]
                let pageProjectRelations = (try? await projectRelationsTask) ?? [:]
                let pageProjectGrowth = (try? await projectGrowthTask) ?? [:]
                result = .success((
                    rowsWithSentinel,
                    pageStatusMap,
                    pageLibraryStateMap,
                    pageProjectRelations,
                    pageProjectGrowth
                ))
                countResult = .success(await countTask)
            } catch {
                result = .failure(error)
                countResult = .success(self.visibleRepoTotalCount)
            }

            guard !Task.isCancelled,
                  self.reloadCoordinator.isCurrent(generation: generation, identity: identity),
                  self.listQuery == requestedListQuery
            else { return }
            self.isLoading = false
            self.isRefreshing = false
            switch result {
            case .success(let (
                rowsWithSentinel,
                pageStatusMap,
                pageLibraryStateMap,
                pageProjectRelations,
                pageProjectGrowth
            )):
                let pageRows = Array(rowsWithSentinel.prefix(requestedLimit))
                let nextHasMore = rowsWithSentinel.count > requestedLimit
                let queryTotalCount = (try? countResult.get()) ?? self.visibleRepoTotalCount

                PerformanceTracer.shared.trace(.managePublish) {
                    if isAppend {
                        guard !pageRows.isEmpty else {
                            self.hasMore = false
                            self.visibleRepoTotalCount = queryTotalCount
                            return
                        }
                        // OFFSET 按实际扫描的位置推进，避免同步插入导致重复行和重复 ID。
                        let newRows = pageRows.filter { self.databasePageIDs.insert($0.id).inserted }
                        self.databasePageOffset += pageRows.count
                        self.items.append(contentsOf: newRows)
                        // 记录真实加载边界，而不是“计划请求的数量”。尾批不足 40/120 时，
                        // 后台刷新只能恢复实际已读前缀，否则数据增长后会意外多发布几十行。
                        self.pageWindows.remember(queryOffset + pageRows.count, for: requestedListQuery)
                        self.rawItems = self.items
                        self.filteredSorted = self.items
                        self.visibleRepoTotalCount = queryTotalCount
                        self.hasMore = nextHasMore
                        self.currentPage = max(1, Int(ceil(Double(self.items.count) / Double(Self.pageSize))))
                        self.statusMap.merge(pageStatusMap) { _, new in new }
                        self.libraryStateMap.merge(pageLibraryStateMap) { _, new in new }
                        self.projectRelations.merge(pageProjectRelations) { _, new in new }
                        self.projectStarGrowth30Days.merge(pageProjectGrowth) { _, new in new }
                    } else {
                        let visibleRows = pageRows
                        let idsIdentical = visibleRows.count == self.items.count &&
                                           zip(visibleRows, self.items).allSatisfy { $0.id == $1.id }
                        self.rawItems = visibleRows
                        self.filteredSorted = visibleRows
                        self.visibleRepoTotalCount = queryTotalCount
                        self.items = visibleRows
                        self.databasePageOffset = visibleRows.count
                        self.databasePageIDs = Set(visibleRows.map(\.id))
                        self.publishedListQuery = requestedListQuery
                        if case .jump = reason { self.pageWindows.remember(requestedLimit, for: requestedListQuery) }
                        self.hasMore = nextHasMore
                        self.currentPage = max(1, Int(ceil(Double(visibleRows.count) / Double(Self.pageSize))))
                        if !idsIdentical {
                            self.itemsRevision &+= 1
                        }
                        self.statusMap = pageStatusMap
                        self.libraryStateMap = pageLibraryStateMap
                        self.projectRelations = pageProjectRelations
                        self.projectStarGrowth30Days = pageProjectGrowth
                        if let snapshotKey {
                            self.storeDatabaseSnapshot(
                                items: visibleRows,
                                statusMap: pageStatusMap,
                                libraryStateMap: pageLibraryStateMap,
                                total: queryTotalCount,
                                hasMore: nextHasMore,
                                key: snapshotKey
                            )
                        }
                    }
                    self.listCache.removeValue(forKey: identity.selection)

                    if let id = self.selectedRepoID,
                       self.temporaryPinnedRepo?.id != id,
                       self.loadedRepo(for: id) == nil {
                        self.selectedRepoID = nil
                    }
                }
            case .failure(let error):
                let friendly = UserFacingError.map(
                    error,
                    operation: String.l10n("diagnostics.operation.loadStars"),
                    service: "Starcat",
                    impact: self.items.isEmpty ? .blocked : .none, summary: .databaseUnavailable
                )
                self.loadError = friendly.message
                self.appendFailed = isAppend
                if self.items.isEmpty {
                    self.rawItems = []
                    self.filteredSorted = []
                    self.visibleRepoTotalCount = 0
                    self.hasMore = false
                }
                AppLog.database.error("reloadDatabasePagedItems failed: \(error.localizedDescription, privacy: .public)")
                friendly.record(category: "home", operation: "reloadDatabasePagedItems", service: "local-database")
            }
        }

        reloadCoordinator.installQueryTask(task, generation: generation)
        let span: PerformanceSpan = isAppend ? .manageLoadMore : .manageInitialLoad
        await PerformanceTracer.shared.trace(span, task: task)
    }

    /// 读取当前查询总数；滚动追加沿用首屏/刷新已经发布的总数。
    ///
    /// 追加页的 `LIMIT + 1` sentinel 已足够判断 `hasMore`，再次执行相同条件的
    /// `COUNT(*)` 只会增加 SQLite 工作量。同步完成或显式刷新仍走非 append 路径，
    /// 因此数据库总数变化会在正确的刷新边沿重新发布。
    private func fetchDatabaseListCount(
        scope: RepoListScope,
        filters: RepoListFilters,
        shouldFetch: Bool
    ) async -> Int {
        guard shouldFetch else { return visibleRepoTotalCount }
        if let beforeDatabaseListCountFetchForTesting {
            await beforeDatabaseListCountFetchForTesting()
        }
        return (try? await repository.fetchListCount(scope: scope, filters: filters))
            ?? visibleRepoTotalCount
    }

    func semanticHit(for repoID: Int64) -> SemanticSearchHit? {
        semanticHitMap[repoID]
    }

    func projectRelation(for repoID: Int64) -> UserProject? {
        guard selection == .myProjects else { return nil }
        return projectRelations[repoID]
    }

    func localStarGrowth30Days(for repoID: Int64) -> Int? {
        guard selection == .myProjects else { return nil }
        return projectStarGrowth30Days[repoID]
    }

    /// 手动补齐语义索引：只处理尚未有当前模型向量、或正文/笔记/摘要 diff 超阈值的仓。
    /// 不强制全量重打。换模型后旧模型行对不上，会按「未处理」补齐。
    ///
    /// 入口放在列表 toolbar。active scope 固定为 starred 与知识库并集，
    /// 避免未 star 但已入库的 repo 永远没有 embedding。
    func refreshSemanticIndex() async {
        guard let semanticSearchService else {
            loadError = SemanticSearchError.missingAPIKey.localizedDescription
            return
        }
        isSemanticIndexing = true
        // 拉候选库之前先给 0/0，搜索框立刻切到忙碌环，避免空等几秒仍显示静止刷新图标。
        semanticIndexProgress = (processed: 0, total: 0)
        await Task.yield()
        defer {
            isSemanticIndexing = false
            semanticIndexProgress = nil
        }
        var requestedIDs: [Int64] = []
        do {
            let repos = try await fetchSearchCandidates(scope: .all)
            requestedIDs = repos.map(\.id)
            semanticIndexProgress = (processed: 0, total: repos.count)
            try await semanticSearchService.refreshIndex(for: repos, force: false) { [weak self] processed, total in
                self?.semanticIndexProgress = (processed: processed, total: total)
            }
            if isSemanticSearching {
                await reloadItems(forceRefresh: true)
            }
        } catch {
            let friendly = UserFacingError.map(
                error,
                operation: String.l10n("diagnostics.operation.refreshSemanticIndex"),
                service: "Starcat",
                impact: (try? await semanticSearchService.indexedCount(repoIDs: requestedIDs)) == 0 ? .blocked : .none,
                summary: .searchUnavailable
            )
            loadError = friendly.message
            AppLog.database.error("refreshSemanticIndex failed: \(error.localizedDescription, privacy: .public)")
            friendly.record(category: "home", operation: "refreshSemanticIndex", service: "semantic-search")
        }
        await reloadSemanticIndexCoverage()
    }

    /// 刷新 Search Center 底栏用的向量覆盖率。
    ///
    /// 候选范围与补缺刷新一致（Star + 知识库）。打开搜索浮层和刷新结束时调用，
    /// 不跟输入框走，避免每个字符打 COUNT。
    func reloadSemanticIndexCoverage() async {
        do {
            let repos = try await fetchSearchCandidates(scope: .all)
            let ids = repos.map(\.id)
            let indexed: Int
            if let semanticSearchService {
                indexed = (try? await semanticSearchService.indexedCount(repoIDs: ids)) ?? 0
            } else {
                indexed = 0
            }
            semanticIndexCoverage = SemanticIndexCoverage(indexed: indexed, total: repos.count)
        } catch {
            AppLog.database.error("reloadSemanticIndexCoverage failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 从缓存条目加载数据到 UI（立即展示，无加载指示）。
    private func loadFromCache(_ entry: CacheEntry) {
        self.rawItems = entry.rawItems
        self.statusMap = entry.statusMap
        self.libraryStateMap = entry.libraryStateMap
        #if DEBUG
        let beforeApply = Date()
        self.applyView()
        let applyMs = Date().timeIntervalSince(beforeApply) * 1000
        AppLog.ui.notice("[switch-cat] loadFromCache applyView took \(applyMs, format: .fixed(precision: 1))ms (items=\(self.items.count))")
        #endif
        #if !DEBUG
        self.applyView()
        #endif
    }

    /// 预取指定分类的列表数据（hover 触发）。
    /// 仅在有缓存且缓存过期时真正发起请求；未过期直接忽略。
    func prefetch(selection: SidebarItem) {
        guard !selection.isTrending else { return } // Trending 无需预取

        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            guard let self else { return }

            // 检查缓存是否已存在且未过期
            if let cached = self.listCache[selection], !cached.isExpired {
                return // 已缓存且未过期，无需预取
            }

            // 缓存不存在或已过期，发起预取（静默更新缓存）。
            // HOM-46：repo fetch 与 fetchAllStatusMap 并行，节省一次串行 round-trip。
            do {
                let fetchedTask: () async throws -> [Repo]? = {
                    switch selection {
                    case .trending:
                        return nil
                    case .allStars, .allLanguages:
                        return try await self.repository.fetchAllStarred()
                    case .myProjects:
                        return try await self.fetchAllMyProjects()
                    case .untagged:
                        return try await self.repository.fetchUntagged()
                    case .library:
                        return try await self.repository.fetchKnowledgeRepos()
                    case .smartCollectionsHome:
                        return nil
                    case .smartCollection(let kind):
                        if kind == .library {
                            return try await self.repository.fetchKnowledgeRepos()
                        } else if kind == .outsideLibraryStars {
                            return try await self.fetchOutsideLibraryStars()
                        } else if kind == .noTags {
                            return try await self.repository.fetchUntagged()
                        } else if kind == .using {
                            return try await self.repoNoteRepository.fetchRepos(byStatus: .using)
                        }
                        let all = try await self.repository.fetchAllStarred()
                        let snapshots = try await self.repoHealthRepository?.snapshots(for: all.map(\.id)) ?? [:]
                        return all.filter { repo in
                            Self.matchesSmartCollection(repo: repo, health: snapshots[repo.id], status: nil, kind: kind)
                        }
                    case .userSmartCollection:
                        return nil
                    case .language(let lang):
                        return try await self.repository.fetchByLanguage(lang)
                    case .tag(let tagId):
                        return try await self.repoTagRepository.fetchRepos(forTag: tagId)
                    case .githubStarList(let listId):
                        return try await self.repository.fetchListPage(
                            scope: .githubStarList(listId),
                            filters: .empty,
                            sort: self.sortOption,
                            limit: 100_000,
                            offset: 0
                        )
                    case .githubStarListUngrouped:
                        return try await self.repository.fetchListPage(
                            scope: .githubStarListUngrouped,
                            filters: .empty,
                            sort: self.sortOption,
                            limit: 100_000,
                            offset: 0
                        )
                    }
                }

                async let statusMapAsync = self.repoNoteRepository.fetchAllStatusMap()
                async let libraryStateMapAsync = self.repoNoteRepository.fetchAllLibraryStateMap()

                guard let fetched = try await fetchedTask() else { return }

                guard !Task.isCancelled else { return }
                let statusMap = (try? await statusMapAsync) ?? [:]
                let libraryStateMap = (try? await libraryStateMapAsync) ?? [:]

                guard !Task.isCancelled else { return }
                self.listCache[selection] = CacheEntry(
                    rawItems: fetched,
                    statusMap: statusMap,
                    libraryStateMap: libraryStateMap,
                    cachedAt: Date()
                )
            } catch {
                // 预取失败静默忽略，不影响 UI
            }
        }
    }

    /// 切换 Sidebar 选中项。
    /// 默认会清空搜索（"切到 Untagged 但保留搜索"语义混乱，干脆清掉）。
    func selectSidebar(_ item: SidebarItem) {
        guard selection != item else { return }
        selection = item  // didSet 会处理 selectedRepoID = nil 和 searchQuery = ""
    }

    /// 主窗口知识库入口：侧栏「知识库」与系统集合 `.library`。
    private func isKnowledgeLibrarySelection(_ item: SidebarItem) -> Bool {
        switch item {
        case .library, .smartCollection(.library):
            return true
        default:
            return false
        }
    }

    /// 进出知识库时对调默认排序；用户在知识库里选的 stars/name 等保持不动。
    private func reconcileSortOptionForKnowledgeLibraryTransition(
        from oldSelection: SidebarItem,
        to newSelection: SidebarItem
    ) {
        let wasLibrary = isKnowledgeLibrarySelection(oldSelection)
        let isLibrary = isKnowledgeLibrarySelection(newSelection)
        guard wasLibrary != isLibrary else { return }
        if isLibrary, sortOption == .starredAtDesc {
            sortOption = .libraryUpdatedAtDesc
        } else if !isLibrary, sortOption == .libraryUpdatedAtDesc {
            sortOption = .starredAtDesc
        }
    }

    // MARK: - W4-4 D2：filter + sort 透视层

    /// 把 rawItems 经 filter + sort 后写入 items。
    ///
    /// 调用时机：
    /// - reloadItems 拿到 fetched 数据后
    /// - sortOption / hideArchived / hideForks didSet 触发
    /// - selection didSet 急切缓存加载
    /// - reloadItems 内 loadFromCache（与急切加载重复，靠下面 no-op 检测短路）
    ///
    /// 顺序：先 filter 后 sort，避免 sort 在被过滤掉的元素上浪费比较；
    /// 1801 条规模下任意顺序都是几 ms，主要是逻辑清晰。
    /// 也负责"选中行被过滤掉了 → 清空 selectedRepoID"，避免详情页显示残影。
    ///
    /// HOM-46 性能补丁 #2（2026-06-02）：no-op 短路
    /// - 算出的 view 与当前 items 的 id 序列完全一致 → 不写 items / 不动 itemsRevision，
    ///   避免触发 SwiftUI 的列表 diff + `listRowReveal` 入场动画。
    /// - 典型受益场景：selection didSet 已经急切加载过缓存，紧跟着 reloadItems 又调了一遍
    ///   loadFromCache → applyView，数据完全相同，本来是一次浪费的 list rebuild。
    /// - 仍然执行 selectedRepoID 清理（不依赖 items 是否变化）。
    /// - W12 toolbar PR-5：多选状态清理（formIntersection）已下移到 RepoListView
    ///   `.onChange(of: itemsRevision)` 调 `manageMultiSelectionStore.retain(visibleIDs:)`，
    ///   viewModel 不再持 store 引用（A2 路线 / 解耦保持）。
    /// **R-07（2026-06-15）**：算出 filteredSorted 后切片到 items；resetPage = true
    /// 把 currentPage 重置回 1（典型场景：切分类 / 排序 / 过滤），false 时保留
    /// （典型场景：SWR / forceRefresh 数据变化，preserveScrollPosition）。
    private func applyView(
        resetPage: Bool = true,
        preservingSidebarLanguageCounts: Bool = false
    ) {
        let nextQuery = listQuery
        let queryChanged = publishedListQuery != nextQuery
        publishedListQuery = nextQuery
        appendFailed = false
        let newFilteredSorted = computeFilteredSorted()
        visibleRepoTotalCount = newFilteredSorted.count

        // no-op 短路：filteredSorted 完全一致 → 数据无任何变化
        let filteredIdentical = newFilteredSorted.count == filteredSorted.count &&
                                zip(newFilteredSorted, filteredSorted).allSatisfy { $0.id == $1.id }

        if filteredIdentical && !queryChanged {
            // 同序仓库的字段也可能被同步更新。
            filteredSorted = newFilteredSorted
            sliceToCurrentPage(reason: .recompute)
            // selection 清理仍要做：即使数据未变，selectedRepoID 可能已不在过滤集合内
            if let id = selectedRepoID, !newFilteredSorted.contains(where: { $0.id == id }) {
                selectedRepoID = nil
            }
            // 不要在 no-op 时抬高 derivedRevision：loadFromCache / 重复 applyView
            // 否则会冲掉智能集合等内存路径刚算好的标签数字，侧栏停在「—」。
            return
        }

        // 语言分面本来就排除左侧单选语言；仅这一个条件变化时，旧语言数字仍然有效。
        // 真正改了可见列表才递增，避免无意义失效。
        if !preservingSidebarLanguageCounts {
            sidebarFacetDerivedRevision &+= 1
        }

        filteredSorted = newFilteredSorted

        if resetPage && queryChanged {
            currentPage = max(1, pageWindows[nextQuery] / Self.pageSize)
        } else {
            // preserveScrollPosition：但要保证 currentPage 不超出新的最大页
            // 例：用户停在 page 5（100 行），unstar 后 filteredSorted 变 80 条 → 最大 page 4
            let maxPage = max(1, Int(ceil(Double(newFilteredSorted.count) / Double(Self.pageSize))))
            if currentPage > maxPage { currentPage = maxPage }
        }

        sliceToCurrentPage(reason: .recompute)

        // selection 清理始终要做：即便 items 没换，statusFilter / hideArchived 改了也可能让选中行隐身
        if let id = selectedRepoID, !filteredSorted.contains(where: { $0.id == id }) {
            selectedRepoID = nil
        }
        // 多选模式的 prune 已迁到 RepoListView.onChange(of: itemsRevision)（W12 toolbar PR-5）
    }

    /// R-07：把 filter + sort 计算从 applyView 拆出。
    /// 纯函数：只读 rawItems / statusMap / repoTagsMap / 各 filter 字段。
    private func computeFilteredSorted(
        ignoringSidebarLanguage: Bool = false,
        ignoringSelectedTags: Bool = false,
        ignoringSkill: Bool = false,
        sortResults: Bool = true
    ) -> [Repo] {
        var view = rawItems
        let filters = effectiveGlobalFilterState
        let tagIDs = ignoringSelectedTags ? [] : selectedTagIds

        if var effective = effectiveUserSmartCollectionRule() {
            if ignoringSelectedTags { effective.selectedTagIDs = [] }
            view = SmartCollectionRuleFilter.apply(
                repos: view,
                rule: effective,
                context: smartCollectionFilterContext ?? .empty
            )
        } else {
            if filters.hideArchived { view.removeAll { $0.isArchived } }
            if filters.hideForks    { view.removeAll { $0.isFork } }
            if let status = filters.statusFilter {
                view.removeAll { repo in
                    let actual = statusMap[repo.id] ?? .unread
                    return actual != status
                }
            }
            switch filters.libraryFilter {
            case .all:
                break
            case .inLibrary:
                view.removeAll { repo in
                    (libraryStateMap[repo.id] ?? .outsideLibrary) != .inLibrary
                }
            case .outsideLibrary:
                view.removeAll { repo in
                    (libraryStateMap[repo.id] ?? .outsideLibrary) == .inLibrary
                }
            }
            if !tagIDs.isEmpty {
                view.removeAll { repo in
                    let tagsOfRepo = repoTagsMap[repo.id] ?? []
                    return tagsOfRepo.isDisjoint(with: tagIDs)
                }
            }
        }
        if !ignoringSidebarLanguage {
            let excluded = Set(interestedLanguages)
            view.removeAll { !filters.repoLanguageFilter.matches($0.language, excluding: excluded) }
        }
        applyGlobalRepoFilters(to: &view, ignoringSkill: ignoringSkill)
        // HOM-197（2026-06-13 dong4j）：AI 语义搜索结果按相似度阈值过滤。
        //
        // 仅 isSemanticSearching 时启用：FTS / 普通分类列表的 semanticHitMap 始终为空，
        // 不进这条分支（避免误把非搜索列表全部过滤掉）。
        //
        // 阈值即时生效：Settings 拖滑杆改阈值后，HomeView 监听该字段触发 refilter()
        // → 走到这里 → 重新过滤当前已缓存的 hits，**不调 embedding API**。
        // 这是把过滤放 view 层而非 service 层的核心收益（详见 AppSettings 文档）。
        //
        // **2026-06-14 阈值单位迁移**：dong4j 决策——过滤判定字段从原始 cosine `score`
        // 改成 A 重标定后的 `displayScore`，让"滑杆 75% = 列表 75%"单位一致。
        // 配合 SemanticSearchService 的 B 字面 boost / C FTS 加权，过滤命中相关性显著提升。
        if isSemanticSearching, let threshold = semanticScoreThreshold {
            view.removeAll { repo in
                let score = semanticHitMap[repo.id]?.displayScore ?? 0
                return score < threshold
            }
        }
        // 用户智能集合内嵌搜索 + 语义模式：排序保留 API 返回顺序。
        let userCollectionSemanticSearch = activeUserSmartCollectionRule != nil
            && smartSearchMode == .semantic
            && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if sortResults && !isSemanticSearching && !userCollectionSemanticSearch {
            let selectedSort: (Repo, Repo) -> Bool
            if sortOption == .healthScoreDesc {
                selectedSort = healthScoreComparator
            } else if sortOption == .openSSFScoreDesc {
                selectedSort = openSSFScoreComparator
            } else {
                selectedSort = sortOption.comparator
            }

            if isSearching {
                // 搜索结果的相关性 / 用户显式排序优先，Pin 不参与搜索结果重排。
                view.sort(by: selectedSort)
            } else {
                view.sort { lhs, rhs in
                    pinnedRepoComparator(lhs, rhs, fallback: selectedSort)
                }
            }
        }
        return view
    }

    /// Pin 只建立顶层分组；同为 Pin 或同为未 Pin 时继续使用用户选中的原排序。
    private func pinnedRepoComparator(
        _ lhs: Repo,
        _ rhs: Repo,
        fallback: (Repo, Repo) -> Bool
    ) -> Bool {
        let lhsPinnedAt = pinnedRepoTimestamps[lhs.id]
        let rhsPinnedAt = pinnedRepoTimestamps[rhs.id]
        switch (lhsPinnedAt, rhsPinnedAt) {
        case let (lhs?, rhs?) where lhs != rhs:
            return lhs > rhs
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return fallback(lhs, rhs)
        }
    }

    private func applyGlobalRepoFilters(to repos: inout [Repo], ignoringSkill: Bool = false) {
        let filters = effectiveGlobalFilterState
        if !ignoringSkill, filters.skillFilter != .any {
            repos.removeAll { !filters.skillFilter.matches(repoSkillStore?.presence(for: $0) ?? .unknown) }
        }
        if filters.licenseFilter.isActive {
            repos.removeAll { !filters.licenseFilter.matches($0.license) }
        }
        if filters.starFilter != .all {
            repos.removeAll { repo in
                !filters.starFilter.matches(isStarred: repo.isStarred)
            }
        }
        let selectedLanguages = Set(filters.globalFilterLanguages)
        if !selectedLanguages.isEmpty {
            repos.removeAll { repo in
                guard let language = repo.language else { return true }
                return !selectedLanguages.contains(language)
            }
        }
        applySignalAvailabilityFilters(to: &repos)
    }

    /// 后台扫描更新时淘汰依赖证据的旧分页与计数，再用同一 SQL 查询恢复当前列表。
    func skillEvidenceDidChange() {
        removeDatabaseSnapshots { $0.skill != .any }
        guard effectiveGlobalFilterState.skillFilter != .any else { return }
        listCache.removeAll()
        reloadOrApplyCurrentManageView()
    }

    /// 补查候选取其余条件之后的全集，不能从已被 Skill 条件筛空的当前页生成。
    func skillScanCandidates() async throws -> [Repo] {
        if let scope = currentRepoListScopeForDatabasePaging() {
            var filters = currentRepoListFiltersForDatabasePaging()
            filters.skill = .any
            let page = try await repository.fetchListPage(
                scope: scope, filters: filters, sort: sortOption, limit: Int.max, offset: 0
            )
            return page
        }
        // 搜索 / 智能集合已经在 rawItems 完成其范围查询；这里只补查该范围，不修改用户条件。
        return computeFilteredSorted(ignoringSkill: true, sortResults: false)
    }

    private func applySignalAvailabilityFilters(to repos: inout [Repo]) {
        let filters = effectiveGlobalFilterState
        if filters.wikiAvailabilityFilter != .unknown {
            repos.removeAll { repo in
                !matchesWikiAvailability(repo, filter: filters.wikiAvailabilityFilter)
            }
        }
        if filters.healthAvailabilityFilter != .unknown {
            repos.removeAll { repo in
                !matchesAvailability(
                    healthSortSnapshots[repo.id] != nil,
                    filter: filters.healthAvailabilityFilter
                )
            }
        }
        if filters.openSSFAvailabilityFilter != .unknown {
            repos.removeAll { repo in
                !matchesAvailability(
                    openSSFSortScores[repo.id] != nil,
                    filter: filters.openSSFAvailabilityFilter
                )
            }
        }
    }

    private func matchesWikiAvailability(_ repo: Repo, filter: RepoSignalAvailabilityFilter) -> Bool {
        guard filter != .unknown else { return true }
        guard let available = wikiAvailabilityMap[repo.id] else { return false }
        return matchesAvailability(available, filter: filter)
    }

    /// Wiki 筛选关闭时不触盘；开启时把 repo identity 转成 Sendable 请求，批量移到后台读盘。
    private func loadWikiAvailabilityIfNeeded(for repos: [Repo]) async -> [Int64: Bool] {
        guard effectiveGlobalFilterState.wikiAvailabilityFilter != .unknown else { return [:] }
        let requests = repos.map {
            WikiAvailabilityRequest(id: $0.id, owner: $0.owner, repo: $0.name)
        }
        return await WikiAvailabilitySnapshotLoader.load(requests: requests, rootOverride: wikiAvailabilityRootForTesting)
    }

    private func matchesAvailability(_ available: Bool, filter: RepoSignalAvailabilityFilter) -> Bool {
        switch filter {
        case .unknown:
            return true
        case .available:
            return available
        case .missing:
            return !available
        }
    }

    private func refreshHealthSortSnapshotsIfNeeded(for repos: [Repo]) async {
        let filters = effectiveGlobalFilterState
        guard sortOption == .healthScoreDesc || filters.healthAvailabilityFilter != .unknown else { return }
        guard let repoHealthRepository else {
            healthSortSnapshots = [:]
            return
        }
        let ids = repos.map(\.id)
        guard !ids.isEmpty else {
            healthSortSnapshots = [:]
            return
        }
        do {
            healthSortSnapshots = try await repoHealthRepository.snapshots(for: ids)
        } catch {
            AppLog.database.warning("Health sort snapshot load failed: \(error.localizedDescription, privacy: .public)")
            healthSortSnapshots = [:]
        }
    }

    private func refreshOpenSSFSortScoresIfNeeded(for repos: [Repo]) async {
        let filters = effectiveGlobalFilterState
        guard sortOption == .openSSFScoreDesc || filters.openSSFAvailabilityFilter != .unknown else { return }
        guard let openSSFScoreRepository else {
            openSSFSortScores = [:]
            return
        }
        let ids = repos.map(\.id)
        guard !ids.isEmpty else {
            openSSFSortScores = [:]
            return
        }
        do {
            let records = try await openSSFScoreRepository.records(for: ids)
            openSSFSortScores = records.compactMapValues { record in
                guard record.fetchStatus == .success else { return nil }
                return record.aggregateScore
            }
        } catch {
            AppLog.database.warning("OpenSSF sort score load failed: \(error.localizedDescription, privacy: .public)")
            openSSFSortScores = [:]
        }
    }

    private func healthScoreComparator(_ a: Repo, _ b: Repo) -> Bool {
        let av = healthSortSnapshots[a.id]?.overallScore
        let bv = healthSortSnapshots[b.id]?.overallScore
        switch (av, bv) {
        case let (aScore?, bScore?):
            if aScore != bScore { return aScore > bScore }
            return RepoSortOption.starredAtDesc.comparator(a, b)
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return RepoSortOption.starredAtDesc.comparator(a, b)
        }
    }

    private func openSSFScoreComparator(_ a: Repo, _ b: Repo) -> Bool {
        let av = openSSFSortScores[a.id]
        let bv = openSSFSortScores[b.id]
        switch (av, bv) {
        case let (aScore?, bScore?):
            if aScore != bScore { return aScore > bScore }
            return RepoSortOption.starredAtDesc.comparator(a, b)
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return RepoSortOption.starredAtDesc.comparator(a, b)
        }
    }

    /// R-07：切片调用方意图，决定是否 bump itemsRevision。
    /// - `.recompute`：filter / sort / data 变化触发整栏重算 → bump（List 整栏重建）
    /// - `.append`：loadMoreIfNeeded 追加下一页 → 不 bump（SwiftUI 走增量插入路径保滚动位置）
    /// - `.jump`：ensureRepoVisible 外部跳转推进 currentPage → bump（视觉上需要立刻能看到目标行）
    private enum SliceReason { case recompute, append, jump }

    /// R-07：根据 currentPage 把 filteredSorted 切片到 items；hasMore 同步更新。
    ///
    /// **itemsRevision 策略**（决定流畅度的关键）：
    /// - `.recompute` / `.jump`：bump → List 重建（切分类 / 排序时整栏入场动画，符合直觉）
    /// - `.append`：不 bump → SwiftUI 看到 items.count 增加但 .id 不变，走增量插入路径
    ///   不重建已有行，新行追加不打断当前滚动；如果 bump 反而会触发 listRowReveal
    ///   stagger 动画把已经看了的 20 行重新淡入，体感极糟。
    private func sliceToCurrentPage(reason: SliceReason) {
        let endIndex = min(currentPage * Self.pageSize, filteredSorted.count)

        if case .append = reason {
            // 筛选事实源没有变化时，滚动翻页只追加一页。旧实现每次都复制从第 1 页
            // 到当前页的完整 prefix，深度滚动越往后成本越高，还会让 SwiftUI 比对整段数组。
            let startIndex = min(items.count, endIndex)
            if startIndex < endIndex {
                items.append(contentsOf: filteredSorted[startIndex..<endIndex])
            }
            hasMore = filteredSorted.count > items.count
            return
        }

        let newItems = Array(filteredSorted.prefix(endIndex))

        let itemsIdentical = newItems.count == items.count &&
                             zip(newItems, items).allSatisfy { $0.id == $1.id }

        if !itemsIdentical {
            items = newItems
            itemsRevision += 1
        } else if newItems != items {
            items = newItems
        }
        hasMore = filteredSorted.count > items.count
    }

    /// R-07：列表滚到底部附近 row `.onAppear` 触发。
    /// DB 分页路径会异步加载下一页；内存分页路径只做本地切片增长。
    /// 内存分页只复制下一页固定数量，完整滚动时不会反复重建累计前缀。
    func loadMoreIfNeeded() {
        guard hasMore, publishedListQuery == listQuery else { return }
        guard !isLoading, !isRefreshing else { return }
        if let scope = currentRepoListScopeForDatabasePaging(), isDatabasePagingActive {
            guard !isDatabasePageAppendInFlight else { return }
            let identity = makeReloadIdentity(forceRefresh: false, pageIntent: .append)
            let actionGeneration = reloadCoordinator.beginAction()
            databaseAppendGeneration = actionGeneration
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.databaseAppendGeneration == actionGeneration { self.databaseAppendGeneration = nil }
                }
                guard self.reloadCoordinator.isCurrent(generation: actionGeneration) else { return }
                let generation = self.reloadCoordinator.beginQuery(identity: identity)
                defer {
                    self.reloadCoordinator.finishQuery(generation: generation, identity: identity)
                }
                await self.reloadDatabasePagedItems(
                    scope: scope,
                    reason: .append,
                    generation: generation,
                    identity: identity
                )
            }
            reloadCoordinator.installActionTask(task, generation: actionGeneration)
        } else {
            // 内存路径与 DB 路径使用同一增长曲线。40/120 都是旧页大小 20 的整数倍，
            // 因此 currentPage 仍表达“20 行页数”，既有排序/定位逻辑不需要重写。
            currentPage += ListPaginationPolicy.repoCardAppendCount(
                afterLoadedCount: items.count
            ) / Self.pageSize
            pageWindows.remember(currentPage * Self.pageSize, for: listQuery)
            sliceToCurrentPage(reason: .append)
        }
    }

    /// 为 Search Center / Companion 等外部入口准备目标 repo 对应的中栏行。
    ///
    /// 数据库分页模式下 `filteredSorted` 只镜像已加载页，旧的 `ensureRepoVisible`
    /// 无法从中找到深页目标。这里先用轻量 selection projection 定位页码，再一次性
    /// 拉取目标页之前的前缀，确保 `ScrollViewReader` 拿得到真实 row anchor。
    /// 若用户在查询期间切换了分类或筛选，则放弃旧请求，避免覆盖新列表。
    func ensureRepoLoadedForExternalNavigation(repoId: Int64) async {
        guard loadedRepo(for: repoId) == nil else { return }

        guard let scope = currentRepoListScopeForDatabasePaging(),
              isDatabasePagingActive
        else {
            ensureRepoVisible(repoId: repoId)
            return
        }

        let initialIdentity = makeReloadIdentity(forceRefresh: false)
        let snapshots = await selectionSnapshotsForCurrentQuery()
        guard makeReloadIdentity(forceRefresh: false) == initialIdentity else { return }
        guard let index = snapshots.firstIndex(where: { $0.ghRepoId == repoId }) else { return }

        let pageNeeded = (index / Self.pageSize) + 1
        let targetCount = min(snapshots.count, pageNeeded * Self.pageSize)
        let identity = makeReloadIdentity(forceRefresh: false, pageIntent: .jump(targetCount))
        let generation = reloadCoordinator.beginQuery(identity: identity)
        defer { reloadCoordinator.finishQuery(generation: generation, identity: identity) }
        await reloadDatabasePagedItems(
            scope: scope,
            reason: .jump(targetCount),
            generation: generation,
            identity: identity
        )
    }

    /// 发出一次独立于 selection 值的滚动请求。
    /// 相同 repo 被连续打开时也必须递增，否则中栏不会再次定位。
    func requestSelectedRepoScroll() {
        guard let selectedRepoID else { return }
        requestedRepoListScrollID = selectedRepoID
        repoListScrollRequestRevision &+= 1
    }

    /// 由列表挂载后消费，回切时不会把已经处理过的外部导航重新滚一遍。
    func consumeSelectedRepoScroll(revision: UInt64) -> Int64? {
        guard revision == repoListScrollRequestRevision, revision != consumedRepoListScrollRequestRevision else { return nil }
        consumedRepoListScrollRequestRevision = revision
        guard requestedRepoListScrollID == selectedRepoID else { return nil }
        return requestedRepoListScrollID
    }

    /// 把目标 repo 临时置顶到 Manage 列表顶部（外部定位入口用）。
    ///
    /// 仅当 repo 不在当前已加载 `items` 里时才调用；若已在 items 内，调用方应走
    /// `requestSelectedRepoScroll()` 滚动定位。置顶会直接覆盖上一次置顶。
    func pinTemporaryRepo(_ repo: Repo) {
        temporaryPinnedRepo = repo
    }

    /// 清除临时置顶卡片。用户点选普通列表卡片时调用，表示「离开置顶定位状态」；
    /// 切换分类 / 开始搜索已由各自路径（selection.didSet / submitSearch）直接清。
    func clearTemporaryPinnedRepo() {
        temporaryPinnedRepo = nil
    }

    /// R-07：外部跳转（SearchCenter / 详情页"上一篇/下一篇" / unhandled 跳转）
    /// 要求某个 repo 出现在 items 切片内时调用。
    ///
    /// 行为：
    /// - 已在 items 内 → no-op
    /// - 不在 items 内但在 filteredSorted 内 → 把 currentPage 推到能包含目标 index 的页
    /// - 不在 filteredSorted 内（被 filter 过滤掉 / 不属于当前分类）→ no-op，不强行切
    ///   （强行切到该 repo 等于偷偷改 filter，违反用户预期；调用方应自己处理）
    func ensureRepoVisible(repoId: Int64) {
        guard loadedRepo(for: repoId) == nil else { return }
        // DB 分页的 filteredSorted 只镜像已加载前缀；索引未命中时再扫一遍也不会找到。
        // 内存路径仍需要扫全集，因为外部选中行可能在尚未切片的数据中。
        if currentRepoListScopeForDatabasePaging() != nil, isDatabasePagingActive {
            return
        }
        guard let index = filteredSorted.firstIndex(where: { $0.id == repoId }) else { return }
        let pageNeeded = (index / Self.pageSize) + 1
        if pageNeeded > currentPage {
            currentPage = pageNeeded
            pageWindows.remember(currentPage * Self.pageSize, for: listQuery)
            sliceToCurrentPage(reason: .jump)
        }
    }

    // MARK: - Smart Collections

    /// Smart Collections 第一版的系统集合筛选规则。
    ///
    /// 规则刻意保持确定性和可解释：
    /// - 只使用本地 repo metadata + Repo Health 快照，不发网络。
    /// - Health 缺失时保守降级：不会把 repo 算进 High Value，但 archived / 元数据缺失
    ///   仍能进入 Needs Review。
    /// - 日期窗口使用固定天数，后续如需用户可调再提升到设置项。
    ///
    /// `nonisolated`：纯函数谓词，除主线程视图外，也被智能集合计数的
    /// `@concurrent` 求值（`SmartCollectionSystemCountsLoader.counts`）在并发执行器调用；
    /// 只访问 Sendable 值字段与每次调用都返回新实例的 `ISO8601DateFormatter.shared`。
    nonisolated
    static func matchesSmartCollection(
        repo: Repo,
        health: RepoHealthSnapshot?,
        status: RepoStatus? = nil,
        kind: SmartCollectionKind,
        now: Date = Date()
    ) -> Bool {
        switch kind {
        case .library:
            return false
        case .outsideLibraryStars:
            return false
        case .needsReview:
            return repo.isArchived
                || health.map { $0.overallScore < 60 } == true
                || repo.license?.isEmpty != false
                || repo.topicsArray.isEmpty
        case .unmaintained:
            if repo.isArchived { return true }
            guard let pushedAt = repo.pushedAt.flatMap(ISO8601DateFormatter.shared.date(from:)) else {
                return false
            }
            return now.timeIntervalSince(pushedAt) > 365 * 24 * 60 * 60
        case .highValue:
            guard !repo.isArchived else { return false }
            if let health {
                return repo.starsCount >= 1_000 && health.overallScore >= 75
            }
            return repo.starsCount >= 5_000
        case .noTags:
            return false
        case .using:
            // `.using` 是用户显式标记的私有状态，不属于 repo metadata；
            // 调用方必须传入从 repo_notes 派生的 status，缺失时保守不命中。
            return status == .using
        case .recentlyActive:
            guard let pushedAt = repo.pushedAt.flatMap(ISO8601DateFormatter.shared.date(from:)) else {
                return false
            }
            return now.timeIntervalSince(pushedAt) <= 30 * 24 * 60 * 60
        }
    }
}

// MARK: - SidebarItem 扩展

extension SidebarItem {
    /// 是否为 Trending（预取时跳过）。
    var isTrending: Bool {
        if case .trending = self { return true }
        return false
    }

    /// 返回"相邻"分类列表，用于 hover 预取建议。
    /// 不包含当前 item 自身。
    var prefetchCandidates: [SidebarItem] {
        switch self {
        case .trending:
            return [.allStars, .untagged]
        case .allStars:
            return [.myProjects, .untagged, .library]
        case .myProjects:
            return [.allStars, .untagged, .library]
        case .allLanguages:
            return [.allStars, .untagged, .library]
        case .untagged:
            return [.allStars, .library]
        case .library:
            return [.allStars, .untagged]
        case .smartCollectionsHome:
            return [.allStars, .untagged, .library]
        case .smartCollection:
            return [.smartCollectionsHome, .allStars, .library]
        case .userSmartCollection:
            return [.smartCollectionsHome, .allStars, .library]
        case .language:
            return [.allStars, .untagged, .library]
        case .tag:
            return [.allStars, .untagged, .library]
        case .githubStarList, .githubStarListUngrouped:
            return [.allStars, .untagged, .library]
        }
    }
}
