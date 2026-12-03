//
//  AwesomeStore.swift
//  Starcat
//
//  探索 → Awesome 的会话级状态容器，供左栏、中栏、右栏和来源管理 Sheet 共享。
//
//  Store 只协调 cached-first 展示与刷新，不复制 Repository 的持久化规则。首次设置状态只有
//  `completeSourceSelection` 会写入；Sheet 关闭只改变展示状态，保证下次进入仍会自动弹出。
//

import Foundation
import Observation

@MainActor
@Observable
final class AwesomeStore {
    /// 与主 Repo List 共用页大小，默认浏览按页读取 SQLite。
    static let repositoryPageSize = ListPaginationPolicy.repoCardPageSize
    /// 页面销毁不等于数据失效；派生快照跟随账户会话，重入时按查询身份复用。
    let listModel = AwesomeListModel()

    private(set) var sources: [AwesomeSource] = []
    private(set) var repositories: [AwesomeRepositoryItem] = [] {
        didSet { repositoryRevision &+= 1 }
    }
    /// 任务身份只读取修订号，不能在 SwiftUI body 内为几千个仓库构造 Skills 候选。
    private(set) var repositoryRevision: UInt64 = 0
    private(set) var resources: [AwesomeResourceItem] = []
    private(set) var repositorySections: [String] = []
    private(set) var historyWindow: ExploreHistoryWindow?
    private var historySourceCounts: AwesomeHistoryCounts?
    private(set) var isPreparingHistoryRange = false
    private(set) var repositoryTotalCount = 0
    private(set) var hasMoreRepositories = false
    private(set) var isLoadingMoreRepositories = false
    private(set) var appendFailed = false
    private(set) var hasCompletedSourceSetup = false
    private(set) var isLoading = false
    private(set) var isRefreshing = false
    private(set) var isCatalogRefreshing = false
    /// 仅用户点刷新后递增，卡片据此清掉上一次真失败标记再试缓存；不当 KFImage 的 identity。
    private(set) var ogPrefetchGeneration = 0
    private(set) var errorMessage: String?
    private(set) var sourceRefreshErrors: [String: String] = [:]
    private(set) var customSourceParseStates: [String: AwesomeCustomSourceParseState] = [:]

    var selectedSourceID: String?
    var selectedRepositoryID: Int64?
    var isSourceManagerPresented = false
    /// 每次弹出 Sheet 递增；卡片用来重放入场「模糊→清晰」，避免 macOS 复用 Sheet 内容时跳过动画。
    private(set) var sourceManagerPresentationGeneration = 0

    private let repository: any AwesomeRepositoryProtocol
    private let customSourceService: AwesomeCustomSourceService
    private var loadTask: Task<Void, Never>?
    private var cachedLoadTask: Task<Void, Never>?
    private(set) var hasLoadedCachedState = false
    private var accountGeneration: UInt64 = 0
    private var selectionLoadTask: Task<Void, Never>?
    private var completeLoadTask: Task<Void, Never>?
    private var repositoryLoadGeneration: UInt64 = 0
    private var customSourceParseTasks: [String: Task<Void, Never>] = [:]

    init(
        repository: any AwesomeRepositoryProtocol,
        customSourceService: AwesomeCustomSourceService
    ) {
        self.repository = repository
        self.customSourceService = customSourceService
    }

    /// 侧栏和“全部 Awesome”只消费当前仍可用的已启用来源。
    /// 远端下架的 managed 行仍保留在数据库和设置面板中，但不能继续占据导航入口。
    var enabledSources: [AwesomeSource] {
        sources.filter { $0.isEnabled && $0.isAvailable }
    }
    var selectedRepository: AwesomeRepositoryItem? {
        guard let selectedRepositoryID else { return nil }
        return repositories.first { $0.id == selectedRepositoryID }
    }
    /// “Awesome”主分类和“全部 Awesome”表达所有已启用来源的条目总和。
    /// 产品口径不做跨来源去重，也不随当前来源选择变化。
    var allRepositoryCount: Int {
        enabledSources.reduce(0) { $0 + $1.totalEntryCount }
    }
    /// 当前来源的总数必须来自该来源自己的目录元数据，不能误用全部来源条目总和。
    /// 后者只适用于“全部 Awesome”；混用会把 awesome-react 显示成 `2 / 267`。
    var currentRepositoryCount: Int {
        guard let selectedSourceID,
              let source = enabledSources.first(where: { $0.id == selectedSourceID })
        else { return allRepositoryCount }
        return source.totalEntryCount
    }

    func displayedRepositoryCount(for source: AwesomeSource?) -> Int? {
        guard historyWindow != nil else { return source?.totalEntryCount ?? allRepositoryCount }
        guard let historySourceCounts else { return nil }
        if let source { return historySourceCounts.bySource[source.id, default: 0] }
        return historySourceCounts.total
    }

    /// 范围变化只重读本地快照，不触发远端刷新或补采。旧页先失效再加载。
    func applyHistoryWindow(_ window: ExploreHistoryWindow?) async {
        guard !Task.isCancelled, historyWindow != window || isPreparingHistoryRange else { return }
        historyWindow = window
        historySourceCounts = nil
        isPreparingHistoryRange = true
        repositories = []
        repositorySections = []
        repositoryTotalCount = 0
        hasMoreRepositories = false
        await reloadRepositories()
    }

    /// 只恢复侧边栏计数依赖的本地来源摘要，不触发目录或条目网络刷新。
    ///
    /// Awesome 来源和启用状态按账户数据库隔离；登录完成后先恢复这份轻量快照，
    /// 用户无需进入 Awesome 页面也能看到正确数量。二次判空用于避免并发的完整加载
    /// 已经写入新来源后，又被较早发起的缓存读取覆盖。
    func restoreCachedSidebarSources() async {
        guard sources.isEmpty else { return }
        let generation = accountGeneration
        let window = historyWindow
        async let cached = repository.sources()
        async let counts = readHistoryCounts(window)
        let (cachedSources, scopedCounts) = await (cached, counts)
        guard !Task.isCancelled, accountGeneration == generation, sources.isEmpty else { return }
        applySourceSnapshot(cachedSources)
        if historyWindow == window { historySourceCounts = scopedCounts }
    }

    /// 加载 Awesome 本地快照并按缓存策略刷新，不触发任何页面展示副作用。
    ///
    /// SwiftUI 的 `.task`、账户数据库切换和导航恢复都会调用这个入口；这些生命周期
    /// 事件不等同于用户点击 Awesome 分类，因此不能擅自打开来源选择 Sheet。
    func loadAwesome() async {
        if let loadTask {
            await loadTask.value
            return
        }
        let generation = accountGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            self.isLoading = !self.hasLoadedCachedState
            defer {
                if self.accountGeneration == generation {
                    self.isLoading = false
                    self.loadTask = nil
                }
            }
            await self.loadCachedState()
            guard !Task.isCancelled, self.accountGeneration == generation else { return }
            await self.refreshCatalogAndEntries()
        }
        loadTask = task
        await task.value
    }

    /// 响应用户明确点击 Awesome 分类；首次配置尚未完成时自动打开来源选择 Sheet。
    ///
    /// 首次状态判断刻意放在可取消的后台刷新任务之外。分类点击与 `AwesomeView.task`
    /// 可能同时发生，两者共享恢复任务；Sheet 不等待目录网络请求完成才展示。
    func enterAwesomeFromUserSelection() async {
        let generation = accountGeneration
        await loadCachedState()
        guard !Task.isCancelled, accountGeneration == generation else { return }
        if !hasCompletedSourceSetup {
            showSourceManager()
        }
        await loadAwesome()
    }

    func presentSourceManager() async {
        let generation = accountGeneration
        await loadCachedState()
        guard !Task.isCancelled, accountGeneration == generation else { return }
        showSourceManager()
        let previousSources = sources
        do {
            let snapshot = try await repository.refreshCatalog()
            guard !Task.isCancelled, accountGeneration == generation else { return }
            let selectionInvalidated = applySourceSnapshot(snapshot)
            if selectionInvalidated || previousSources != sources {
                await reloadRepositories()
            }
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, accountGeneration == generation else { return }
            // 已有缓存卡片继续展示；错误由 Sheet 作为非阻断提示呈现。
            errorMessage = error.localizedDescription
        }
    }

    func dismissSourceManager() {
        isSourceManagerPresented = false
    }

    func completeSourceSelection(_ enabledIDs: Set<String>) async throws {
        try await repository.completeSourceSetup(enabledSourceIDs: enabledIDs)
        hasCompletedSourceSetup = true
        isSourceManagerPresented = false
        await reloadAfterSubscriptionChange()
    }

    func updateSourceSelection(_ enabledIDs: Set<String>) async throws {
        try await repository.updateSubscriptions(enabledSourceIDs: enabledIDs)
        isSourceManagerPresented = false
        await reloadAfterSubscriptionChange()
    }

    /// 快速核验来源仓库后立即返回，让 Sheet 当场显示卡片；README 解析由独立任务继续，
    /// 不再把输入框的 loading 状态绑定到几百个 GitHub 请求。
    func addCustomSource(input: String) async throws -> AwesomeSource {
        let creation = try await customSourceService.create(input: input)
        applySourceSnapshot(await repository.sources())
        customSourceParseStates[creation.source.id] = AwesomeCustomSourceParseState(
            sourceID: creation.source.id,
            phase: .queued,
            processedCount: 0,
            totalCount: nil,
            errorMessage: nil,
            updatedAt: creation.source.updatedAt
        )
        startCustomSourceParsing(creation.source, defaultBranch: creation.defaultBranch)
        return creation.source
    }

    func retryCustomSourceParsing(sourceID: String) {
        guard let source = sources.first(where: { $0.id == sourceID && $0.kind == .custom }) else { return }
        startCustomSourceParsing(source, force: true)
    }

    func removeCustomSource(id: String) async throws {
        customSourceParseTasks[id]?.cancel()
        customSourceParseTasks[id] = nil
        try await customSourceService.remove(sourceID: id)
        customSourceParseStates[id] = nil
        if selectedSourceID == id { selectedSourceID = nil }
        applySourceSnapshot(await repository.sources())
        await reloadRepositories()
    }

    /// 选中态必须在 List binding 的 setter 中同步落地，否则 SwiftUI 下一次读取 binding 时
    /// 会看到旧 sourceID 并把高亮弹回旧行。数据读取独立异步执行，并取消上一轮选择任务。
    func selectSource(_ sourceID: String?) {
        guard selectedSourceID != sourceID else { return }
        selectionLoadTask?.cancel()
        selectedSourceID = sourceID
        selectedRepositoryID = nil
        selectionLoadTask = Task { [weak self] in
            await self?.reloadRepositories()
        }
    }

    /// List 行进入预取区时追加下一页。使用 Repo ID 而不是数组 index，避免排序后的 UI
    /// 把瞬时 index 传回 Store 后又因新页插入而失效。
    func loadMoreRepositoriesIfNeeded(currentRepositoryID: Int64) async {
        guard hasMoreRepositories,
              !isLoadingMoreRepositories,
              let index = repositories.firstIndex(where: { $0.id == currentRepositoryID }),
              ListPaginationPolicy.shouldPrefetch(
                  appearingIndex: index,
                  itemCount: repositories.count,
                  hasMore: hasMoreRepositories
              )
        else { return }
        await loadRepositoryPage(append: true)
    }

    /// 搜索、非原始排序和需要全局事实的筛选必须在完整结果集上执行，不能把当前页
    /// 当成全部数据。完整读取只查一次本地库、只发布一次，不逐页重复 COUNT / 解码 / 刷新 UI。
    func loadAllRepositoryPages() async {
        await selectionLoadTask?.value
        guard !Task.isCancelled, !isPreparingHistoryRange else { return }
        if let completeLoadTask {
            await completeLoadTask.value
            return
        }
        guard hasMoreRepositories else { return }
        // 使正在等待数据库的预取页失效，避免完整集发布后又追加旧页。
        repositoryLoadGeneration &+= 1
        let generation = repositoryLoadGeneration
        let sourceID = selectedSourceID
        isLoadingMoreRepositories = true
        let task = Task { [weak self] in
            guard let self else { return }
            let items: [AwesomeRepositoryItem]
            if let window = self.historyWindow {
                items = await self.repository.repositories(sourceID: sourceID, historyWindow: window)
            } else {
                items = await self.repository.repositories(sourceID: sourceID)
            }
            guard !Task.isCancelled, self.repositoryLoadGeneration == generation,
                  self.selectedSourceID == sourceID else { return }
            self.repositories = items
            self.repositoryTotalCount = items.count
            self.hasMoreRepositories = false
            self.isLoadingMoreRepositories = false
            self.completeLoadTask = nil
        }
        completeLoadTask = task
        await task.value
    }

    func refresh() async {
        await refreshCatalogAndEntries(policy: .force)
    }

    /// 来源管理 Sheet 打开时预拉全部 OG：Kingfisher 有缓存就跳过网络。
    /// 预拉成功不 bump generation，避免把已经显示的 KFImage 卸掉重挂。
    func prefetchOpenGraphImages() async {
        await AwesomeSourceOpenGraph.prefetch(urls: AwesomeSourceOpenGraph.imageURLs(for: sources))
    }

    /// 来源管理 Sheet 的刷新：Discovery 目录 与 OG 预拉并行。
    /// OG 仍走缓存优先，不 forceRefresh；小时键没变就不会打 GitHub CDN。
    /// 不连带刷新所有已订阅 README 条目。
    func refreshSourceCatalog() async {
        guard !isCatalogRefreshing else { return }
        let generation = accountGeneration
        isCatalogRefreshing = true
        defer {
            if accountGeneration == generation { isCatalogRefreshing = false }
        }

        let previousSources = sources
        let urlsBeforeRefresh = AwesomeSourceOpenGraph.imageURLs(for: sources)
        async let ogWarmup: Void = AwesomeSourceOpenGraph.prefetch(urls: urlsBeforeRefresh)
        do {
            let snapshot = try await repository.refreshCatalog(policy: .force)
            guard !Task.isCancelled, accountGeneration == generation else { return }
            let selectionInvalidated = applySourceSnapshot(snapshot)
            if selectionInvalidated || previousSources != sources {
                await reloadRepositories()
            }
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, accountGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
        await ogWarmup
        guard !Task.isCancelled, accountGeneration == generation else { return }
        await AwesomeSourceOpenGraph.prefetch(urls: AwesomeSourceOpenGraph.imageURLs(for: sources))
        ogPrefetchGeneration += 1
    }

    /// 当前账户数据库是 Awesome 订阅和自定义来源的隔离边界。切库时必须先清掉旧快照，
    /// 不能等下一次进入页面再覆盖，否则新账户可能短暂看到上一账户的来源名称。
    func resetForAccountChange() {
        accountGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        cachedLoadTask?.cancel()
        cachedLoadTask = nil
        hasLoadedCachedState = false
        listModel.reset()
        selectionLoadTask?.cancel()
        selectionLoadTask = nil
        completeLoadTask?.cancel()
        completeLoadTask = nil
        repositoryLoadGeneration &+= 1
        customSourceParseTasks.values.forEach { $0.cancel() }
        customSourceParseTasks = [:]
        sources = []
        repositories = []
        resources = []
        repositorySections = []
        repositoryTotalCount = 0
        historySourceCounts = nil
        isPreparingHistoryRange = false
        hasMoreRepositories = false
        isLoadingMoreRepositories = false
        hasCompletedSourceSetup = false
        isLoading = false
        isRefreshing = false
        isCatalogRefreshing = false
        ogPrefetchGeneration = 0
        sourceManagerPresentationGeneration = 0
        errorMessage = nil
        sourceRefreshErrors = [:]
        customSourceParseStates = [:]
        selectedSourceID = nil
        selectedRepositoryID = nil
        isSourceManagerPresented = false
    }

    private func loadCachedState() async {
        guard !hasLoadedCachedState else { return }
        if let cachedLoadTask {
            await cachedLoadTask.value
            return
        }
        let generation = accountGeneration
        // Sidebar 点击和 View.task 会同时进入；本地恢复只做一次，之后只响应真实数据失效。
        let task = Task { [weak self] in
            guard let self else { return }
            async let cachedSources = self.repository.sources()
            async let completed = self.repository.hasCompletedSourceSetup()
            async let cachedParseStates = self.repository.customSourceParseStates()
            let (snapshot, setupCompleted, parseStates) = await (cachedSources, completed, cachedParseStates)
            guard !Task.isCancelled, self.accountGeneration == generation else { return }
            self.applySourceSnapshot(snapshot)
            self.hasCompletedSourceSetup = setupCompleted
            self.customSourceParseStates = Dictionary(
                uniqueKeysWithValues: parseStates.map { ($0.sourceID, $0) }
            )
            if let selectionTask = self.selectionLoadTask {
                await selectionTask.value
            } else {
                await self.reloadRepositories()
            }
            guard !Task.isCancelled, self.accountGeneration == generation else { return }
            self.hasLoadedCachedState = true
            self.cachedLoadTask = nil
            self.resumeActiveCustomSourceParses()
        }
        cachedLoadTask = task
        await task.value
    }

    /// 来源快照更新时同步校正导航选择。下架、取消订阅或删除来源后，旧 sourceID
    /// 不能继续驱动中栏查询，否则侧栏虽已隐藏，列表仍会停留在一个空的失效来源上。
    @discardableResult
    private func applySourceSnapshot(_ snapshot: [AwesomeSource]) -> Bool {
        sources = snapshot
        guard let selectedSourceID,
              !enabledSources.contains(where: { $0.id == selectedSourceID })
        else { return false }

        selectionLoadTask?.cancel()
        selectionLoadTask = nil
        self.selectedSourceID = nil
        selectedRepositoryID = nil
        return true
    }

    /// 从关闭到打开才换 generation，避免 Sheet 已打开时 refreshCatalog 把入场动画重放一遍。
    private func showSourceManager() {
        if !isSourceManagerPresented {
            sourceManagerPresentationGeneration += 1
        }
        isSourceManagerPresented = true
    }

    private func refreshCatalogAndEntries(policy: AwesomeRefreshPolicy = .ifStale) async {
        let generation = accountGeneration
        let previousSources = sources
        isRefreshing = true
        defer {
            if accountGeneration == generation { isRefreshing = false }
        }
        do {
            let snapshot = try await repository.refreshCatalog(policy: policy)
            guard !Task.isCancelled, accountGeneration == generation else { return }
            applySourceSnapshot(snapshot)
            errorMessage = nil
        } catch {
            guard !Task.isCancelled, accountGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
        guard !Task.isCancelled, accountGeneration == generation else { return }
        let errors = await repository.refreshEnabledEntries(policy: policy)
        let snapshot = await repository.sources()
        guard !Task.isCancelled, accountGeneration == generation else { return }
        sourceRefreshErrors = errors
        let selectionInvalidated = applySourceSnapshot(snapshot)
        // .ifStale 的 TTL / 304 由 Repository 判断；领域快照没变就保留完整集与展示分页。
        // 用户强制刷新仍重读，以覆盖内容变化但目录计数相同的场景。
        if policy == .force || selectionInvalidated || previousSources != sources {
            await reloadRepositories()
        }
    }

    private func reloadAfterSubscriptionChange() async {
        applySourceSnapshot(await repository.sources())
        sourceRefreshErrors = await repository.refreshEnabledEntries()
        applySourceSnapshot(await repository.sources())
        await reloadRepositories()
    }

    private func reloadRepositories() async {
        completeLoadTask?.cancel()
        completeLoadTask = nil
        repositoryLoadGeneration &+= 1
        isLoadingMoreRepositories = false
        await loadRepositoryPage(append: false)
    }

    private func loadRepositoryPage(append: Bool) async {
        if append, isLoadingMoreRepositories || completeLoadTask != nil { return }
        let generation = repositoryLoadGeneration
        let requestedSourceID = selectedSourceID
        let window = historyWindow
        let offset = append ? repositories.count : 0
        appendFailed = false
        if append { isLoadingMoreRepositories = true }
        defer {
            if append, repositoryLoadGeneration == generation { isLoadingMoreRepositories = false }
        }

        let page: AwesomeRepositoryPage
        let resourceItems: [AwesomeResourceItem]
        let sections: [String]
        var counts: AwesomeHistoryCounts? = nil
        if append {
            page = await readPage(sourceID: requestedSourceID, offset: offset, window: window)
            resourceItems = resources
            sections = repositorySections
        } else {
            async let visiblePage = readPage(sourceID: requestedSourceID, offset: offset, window: window)
            async let visibleResources = repository.resources(sourceID: requestedSourceID)
            async let visibleSections = readSections(sourceID: requestedSourceID, window: window)
            async let visibleCounts = readHistoryCounts(window)
            (page, resourceItems, sections, counts) = await (visiblePage, visibleResources, visibleSections, visibleCounts)
        }
        // GRDB/测试替身不保证响应取消；旧选择即使晚返回，也不能覆盖当前来源。
        guard !Task.isCancelled, repositoryLoadGeneration == generation,
              selectedSourceID == requestedSourceID else { return }
        if !append {
            historySourceCounts = counts
            isPreparingHistoryRange = false
        }
        if page.readFailed, append {
            appendFailed = true
            return
        }
        if append {
            let existingIDs = Set(repositories.map(\.id))
            repositories.append(contentsOf: page.repositories.filter { !existingIDs.contains($0.id) })
        } else {
            repositories = page.repositories
            resources = resourceItems
            repositorySections = sections
        }
        repositoryTotalCount = page.totalCount
        hasMoreRepositories = page.hasMore
        if let selectedRepositoryID,
           !repositories.contains(where: { $0.id == selectedRepositoryID }) {
            self.selectedRepositoryID = nil
        }
    }

    private func readPage(sourceID: String?, offset: Int, window: ExploreHistoryWindow?) async -> AwesomeRepositoryPage {
        if let window {
            return await repository.repositoryPage(sourceID: sourceID, limit: Self.repositoryPageSize, offset: offset, historyWindow: window)
        }
        return await repository.repositoryPage(sourceID: sourceID, limit: Self.repositoryPageSize, offset: offset)
    }

    private func readSections(sourceID: String?, window: ExploreHistoryWindow?) async -> [String] {
        if let window { return await repository.repositorySections(sourceID: sourceID, historyWindow: window) }
        return await repository.repositorySections(sourceID: sourceID)
    }

    private func readHistoryCounts(_ window: ExploreHistoryWindow?) async -> AwesomeHistoryCounts? {
        guard let window else { return nil }
        return await repository.historyCounts(window)
    }

    private func resumeActiveCustomSourceParses() {
        for source in sources where source.kind == .custom {
            guard customSourceParseStates[source.id]?.isActive == true else { continue }
            startCustomSourceParsing(source)
        }
    }

    private func startCustomSourceParsing(
        _ source: AwesomeSource,
        defaultBranch: String? = nil,
        force: Bool = false
    ) {
        guard customSourceParseTasks[source.id] == nil else { return }
        if !force, customSourceParseStates[source.id]?.isActive != true { return }

        let sourceID = source.id
        customSourceParseTasks[sourceID] = Task { [weak self] in
            guard let self else { return }
            do {
                try await customSourceService.parse(
                    source: source,
                    defaultBranch: defaultBranch
                ) { [weak self] state in
                    await self?.applyCustomSourceParseState(state)
                }
            } catch is CancellationError {
                // 删除来源、切换账户或 Store 销毁时只停止任务；不把用户主动取消标成失败。
            } catch {
                AppLog.network.warning(
                    "Awesome custom source parsing failed for \(sourceID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
            customSourceParseTasks[sourceID] = nil
        }
    }

    private func applyCustomSourceParseState(_ state: AwesomeCustomSourceParseState) async {
        customSourceParseStates[state.sourceID] = state
        switch state.phase {
        case .enrichingRepositories, .completed:
            // Repository 每批会更新条目数；同步重读即可让卡片计数与中栏部分结果逐步增长。
            applySourceSnapshot(await repository.sources())
            await reloadRepositories()
        case .queued, .readingReadme, .failed:
            break
        }
    }
}
