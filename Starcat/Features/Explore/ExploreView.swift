//
//  ExploreView.swift
//  Starcat
//
//  探索页中栏容器。
//
//  设计意图：
//  - 「发现 / 趋势 / 热门 / 新发布 / 周刊 / Awesome」是左侧探索入口下的子分类；
//  - 趋势继续复用现有 TrendingView，保证 GitHub Trending 缓存、README 和批量操作不回归；
//  - 发现 / 热门 / 新发布共用 Discovery 列表，筛选栏和分页逻辑保持一致。
//

import SwiftUI

struct ExploreView: View {
    var trendingRepository: (any TrendingRepositoryProtocol)?
    var githubAPIClient: (any GitHubAPIClientProtocol)?
    /// 由 Repo List 窗口会话持有，跨 Manage / Explore / Activity 切换不销毁。
    let discoveryViewModel: ExploreDiscoveryViewModel
    let linuxDoListModel: LinuxDoListModel
    var linuxDoHistoryWindow: ExploreHistoryWindow?
    var xProjectsHistoryWindow: ExploreHistoryWindow?
    let xProjectsListModel: XProjectsListModel
    let recommendationHistoryModel: RecommendationHistoryListModel
    let onShowDailyRecommendations: () -> Void
    var isHistoryScopeTemporarilyUnrestricted = false
    var onToggleHistoryScope: (() -> Void)?
    @Binding var trendingViewModel: TrendingViewModel?
    @Binding var weeklyViewModel: WeeklyContentViewModel?

    @Binding var selectedMode: ExploreMode
    @Binding var selectedTrendingLanguage: TrendingLanguage
    @Binding var selectedTrendingRepoID: String?
    @Binding var selectedTrendingRepo: TrendingRepo?
    @Binding var selectedDiscoveryLanguage: String?
    @Binding var selectedDiscoveryTopic: String?
    @Binding var selectedDiscoveryPlatform: String?
    @Binding var selectedDiscoveryRepoID: Int64?
    @Binding var selectedDiscoveryRepo: DiscoveryRepoDTO?
    @Binding var selectedWeeklyLanguage: String?

    let onRepoCountChange: (Int) -> Void
    /// Linux.do 使用独立数量槽，避免视图切换期间的迟到回调覆盖普通 Discover 数量。
    let onLinuxDoRepoCountChange: (Int) -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Group {
            // 同一时刻只让一个 List 进入 AppKit 布局树。用 opacity 隐藏的 List 仍会参与
            // layout / display-list 提交，三个常驻列表会把一次分类切换放大成整窗重排。
            // ViewModel 继续由 ExploreView 的 @State 持有，因此切换分类不会丢缓存。
            switch selectedMode {
            case .recommendations:
                RecommendationHistoryListView(
                    model: recommendationHistoryModel,
                    onShowDailyRecommendations: onShowDailyRecommendations,
                    isHistoryScopeTemporarilyUnrestricted: isHistoryScopeTemporarilyUnrestricted,
                    onToggleHistoryScope: onToggleHistoryScope
                )
            case .trending:
                trendingContent
            case .weekly:
                weeklyContent
            case .xProjects:
                XProjectsView(model: xProjectsListModel, historyWindow: xProjectsHistoryWindow,
                              onToggleHistoryScope: onToggleHistoryScope)
            case .awesome:
                awesomeContent
            case .discover, .popular, .newReleases:
                if selectedMode == .discover && dependencies.linuxDoStore.selectedSource == .linuxDo {
                    LinuxDoView(
                        store: dependencies.linuxDoStore,
                        model: linuxDoListModel,
                        selectedRepoID: $selectedDiscoveryRepoID,
                        selectedRepo: $selectedDiscoveryRepo,
                        onRepoCountChange: onLinuxDoRepoCountChange,
                        historyWindow: linuxDoHistoryWindow,
                        onToggleHistoryScope: onToggleHistoryScope
                    )
                } else {
                    discoveryContent
                }
            }
        }
        .task {
            ensurePersistentChildViewModels()
        }
        .onChange(of: selectedDiscoveryTopic) { _, _ in dependencies.linuxDoStore.selectedSource = .catalog }
        .onChange(of: selectedDiscoveryPlatform) { _, _ in dependencies.linuxDoStore.selectedSource = .catalog }
        .onChange(of: selectedMode) { _, mode in
            switch mode {
            case .trending:
                clearDiscoverySelection()
            case .recommendations, .xProjects, .weekly:
                clearTrendingSelection()
                clearDiscoverySelection()
            case .awesome:
                clearTrendingSelection()
                clearDiscoverySelection()
            case .discover, .popular, .newReleases:
                clearTrendingSelection()
            }
        }
        // `selectedMode` 来自 Sidebar 的 List(selection:)；系统选中事务可能携带动画。
        // 若不在 Explore 边界截断，Discovery / Trending / Weekly 根视图替换会继承该
        // transaction，AppKit 在动画周期内反复 layout 整个中栏。这里只拦分类变化，
        // Skeleton 的 TimelineView、列表内独立交互动画仍使用各自事务。
        .transaction(value: selectedMode) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var discoveryContent: some View {
        ExploreDiscoveryListView(
            viewModel: discoveryViewModel,
            mode: selectedMode,
            selectedLanguage: $selectedDiscoveryLanguage,
            selectedTopic: $selectedDiscoveryTopic,
            selectedPlatform: $selectedDiscoveryPlatform,
            selectedRepoID: $selectedDiscoveryRepoID,
            selectedRepo: $selectedDiscoveryRepo,
            onRepoCountChange: onRepoCountChange
        )
    }

    private var awesomeContent: some View {
        AwesomeView(
            store: dependencies.awesomeStore,
            onRepoCountChange: onRepoCountChange
        )
    }

    @ViewBuilder
    private var weeklyContent: some View {
        if let weeklyViewModel {
            WeeklyContentView(
                viewModel: weeklyViewModel,
                selectedLanguage: $selectedWeeklyLanguage,
                onRepoCountChange: onRepoCountChange,
                isHistoryScopeTemporarilyUnrestricted: isHistoryScopeTemporarilyUnrestricted,
                onToggleHistoryScope: onToggleHistoryScope
            )
        } else {
            RepoSkeletonListView(rowCount: 10)
        }
    }

    @ViewBuilder
    private var trendingContent: some View {
        if let trendingViewModel {
            TrendingView(
                viewModel: trendingViewModel,
                selectedLanguage: $selectedTrendingLanguage,
                selectedRepoID: $selectedTrendingRepoID,
                selectedTrendingRepo: $selectedTrendingRepo,
                onRepoCountChange: onRepoCountChange
            )
        } else {
            ExploreEmptyState(
                systemImage: "chart.line.uptrend.xyaxis",
                titleKey: "empty.trendingUnavailable",
                subtitleKey: "empty.trendingComingSoon"
            )
        }
    }

    /// Explore 子分类用条件分支渲染，但数据模型应由父容器持有；否则每次切回 Trending / Weekly
    /// 都会重新构造 ViewModel、重新读缓存并启动任务，形成可见的二次等待。
    private func ensurePersistentChildViewModels() {
        if trendingViewModel == nil,
           let trendingRepository,
           let githubAPIClient {
            trendingViewModel = TrendingViewModel(
                repository: trendingRepository,
                githubAPIClient: githubAPIClient
            )
        }
        if weeklyViewModel == nil {
            weeklyViewModel = WeeklyContentViewModel(
                api: dependencies.weeklyAPI,
                selectionService: dependencies.weeklySelectionService,
                languageStore: dependencies.weeklyLanguageStore,
                bulkRepository: dependencies.weeklyBulkRepository,
                hiddenSources: settings.exploreCatalogPreferences.hiddenWeeklySources
            )
        }
    }

    private func clearTrendingSelection() {
        selectedTrendingRepoID = nil
        selectedTrendingRepo = nil
    }

    private func clearDiscoverySelection() {
        selectedDiscoveryRepoID = nil
        selectedDiscoveryRepo = nil
    }
}

private struct ExploreDiscoveryListView: View {
    @Namespace private var selectionSpace
    @State private var skillPageBudget = RepoSkillPageBudget()

    let viewModel: ExploreDiscoveryViewModel
    let mode: ExploreMode
    @Binding var selectedLanguage: String?
    @Binding var selectedTopic: String?
    @Binding var selectedPlatform: String?
    @Binding var selectedRepoID: Int64?
    @Binding var selectedRepo: DiscoveryRepoDTO?
    let onRepoCountChange: (Int) -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession
    @Environment(\.locale) private var locale
    @State private var libraryStateMap: [Int64: LibraryState] = [:]
    @State private var wikiAvailabilityMap: [Int64: Bool] = [:]
    @State private var isQuickSearchExpanded = false
    @State private var quickSearchDraft = ""
    @State private var quickSearchQuery = ""

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            content
        }
        .preference(key: RepoLicenseOptionsPreferenceKey.self, value: viewModel.licenseOptions)
        .task(id: queryIdentity) {
            restoreSortPreferenceIfNeeded()
            // 恢复偏好可能改变 task identity；先让 SwiftUI 取消旧代际，旧 task 不能继续
            // 用恢复前 identity 再发一次 reload，避免首次进入出现双发布。
            await Task.yield()
            guard !Task.isCancelled else { return }
            let requestedIdentity = queryIdentity
            if viewModel.publishedQueryIdentity != requestedIdentity {
                selectedRepoID = nil
                selectedRepo = nil
            }
            async let libraryLoad: Void = reloadLibraryStateMap()
            if settings.libraryFilter != .all {
                await libraryLoad
            }
            viewModel.sortOption = currentSort
            viewModel.interestedLanguages = settings.interestedLanguages
            await viewModel.reload(
                repository: dependencies.discoveryRepository,
                mode: mode,
                language: mode == .discover ? nil : selectedLanguage,
                topic: mode == .discover ? selectedTopic : nil,
                platform: mode == .discover ? selectedPlatform : nil,
                sort: currentSort,
                searchQuery: quickSearchQuery,
                licenseFilter: settings.licenseFilter
            )
            guard !Task.isCancelled,
                  viewModel.publishedQueryIdentity == requestedIdentity
            else { return }
            if settings.libraryFilter == .all {
                await libraryLoad
            }
            guard !Task.isCancelled,
                  viewModel.publishedQueryIdentity == requestedIdentity
            else { return }
            publishLatestSummary()
            await Task.yield()
            applySelectionPolicy()
            reportRepoCount()
        }
        .task {
            await observeLibraryStateChanges()
        }
        // 技能筛选关闭时候选构造（逐 repo 过滤）没有消费方；
        // 任务身份在此场景取常量，状态变化不再白算 skillCandidates，任务体 guard 天然 no-op。
        .task(id: settings.skillFilter == .any ? "skills-off" : "\(skillScanScope):\(viewModel.reposRevision):\(skillCandidates.map(\.id)):\(dependencies.repoSkillStore.paginationRevision)") {
            guard settings.skillFilter != .any else { return }
            dependencies.repoSkillStore.enqueue(skillCandidates, scope: skillScanScope)
            await fillSkillResults()
        }
        .onChange(of: dependencies.repoSkillStore.revision) { _, _ in
            reportRepoCount()
            if settings.skillFilter != .any { applySelectionPolicy() }
        }
        .onChange(of: viewModel.reposRevision) { _, _ in
            guard hasPublishedCurrentQuery else { return }
            applySelectionPolicy()
            reportRepoCount()
        }
        .onChange(of: settings.skillScanFilterIdentity) { _, _ in
            applySelectionPolicy()
            reportRepoCount()
        }
        .onChange(of: settings.openFirstDetailOnCategoryChange) { _, enabled in
            guard enabled else { return }
            applySelectionPolicy()
        }
        .onChange(of: settings.interestedLanguages) { _, languages in
            viewModel.interestedLanguages = languages
        }
        .onChange(of: mode) { _, _ in
            resetQuickSearch()
        }
        .starcatRefreshCommand(
            pane: .list,
            identity: "explore-\(queryIdentity)-\(viewModel.isRefreshing)-\(viewModel.isLoading)",
            title: String.l10n("commands.actions.refreshCurrentList"),
            isEnabled: !viewModel.isRefreshing && !viewModel.isLoading
        ) {
            refreshCurrentDiscoveryList()
        }
    }

    private var filterBar: some View {
        QuickSearchToolbarContent(
            isExpanded: $isQuickSearchExpanded,
            draft: $quickSearchDraft,
            committedQuery: quickSearchQuery,
            placeholder: "list.quickSearch.placeholder",
            onSubmit: { query in
                quickSearchQuery = QuickSearchTextMatcher.normalized(query)
                quickSearchDraft = quickSearchQuery
            },
            onClear: { quickSearchQuery = "" }
        ) {
            UnifiedSortMenu(
                selection: sortBinding,
                options: ExploreSortOption.options(for: mode),
                displayName: { $0.titleKey },
                iconSource: { $0.iconSource },
                dividerBefore: { option in
                    option == ExploreSortOption.options(for: mode).first(where: \.isModeSpecificSort)
                }
            )

            Spacer()
                .layoutPriority(AdaptiveToolbarStatusText.spacerPriority)

            if let text = formattedFreshness {
                AdaptiveToolbarStatusText(text: text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SyncIconButton(
                isRefreshing: viewModel.isRefreshing,
                disabled: viewModel.isRefreshing || viewModel.isLoading,
                tooltip: AdaptiveToolbarStatusText.refreshTooltip(action: String.l10n("explore.refresh.tooltip"), status: formattedFreshness)
            ) {
                refreshCurrentDiscoveryList()
            }
            MultiSelectButton(
                isActive: dependencies.exploreMultiSelectionStore.isActive,
                action: { dependencies.exploreMultiSelectionStore.toggle() },
                isDisabled: !authSession.state.isAuthenticated
            )
        }
        .padding(.horizontal, ManageListFilterBarMetrics.horizontalPadding)
        .padding(.top, ManageListFilterBarMetrics.topPadding)
        .padding(.bottom, ManageListFilterBarMetrics.bottomPadding)
    }

    /// Toolbar 与 `⌘R` 共用同一刷新路径，只请求当前 Explore 模式及其筛选身份。
    private func refreshCurrentDiscoveryList() {
        let requestedIdentity = queryIdentity
        Task {
            await viewModel.reload(
                repository: dependencies.discoveryRepository,
                mode: mode,
                language: mode == .discover ? nil : selectedLanguage,
                topic: mode == .discover ? selectedTopic : nil,
                platform: mode == .discover ? selectedPlatform : nil,
                sort: currentSort,
                searchQuery: quickSearchQuery,
                licenseFilter: settings.licenseFilter,
                showsRefreshIndicator: true
            )
            guard viewModel.publishedQueryIdentity == requestedIdentity else { return }
            publishLatestSummary()
            applySelectionPolicy()
            reportRepoCount()
        }
    }

    private var sortBinding: Binding<ExploreSortOption> {
        Binding(
            get: { currentSort },
            set: {
                let normalized = $0.normalized(for: mode)
                viewModel.sortOption = normalized
                persistSortPreference(normalized)
            }
        )
    }

    private var currentSort: ExploreSortOption {
        viewModel.sortOption.normalized(for: mode)
    }

    private var sortPreferenceKey: String {
        "explore.\(mode.rawValue).sort"
    }

    private var currentLogin: String? {
        authSession.state.user?.login
    }

    private func restoreSortPreferenceIfNeeded() {
        guard let raw = settings.listPreferenceValue(for: sortPreferenceKey, login: currentLogin),
              let saved = ExploreSortOption(rawValue: raw)
        else { return }
        let normalized = saved.normalized(for: mode)
        if viewModel.sortOption != normalized {
            viewModel.sortOption = normalized
        }
    }

    private func persistSortPreference(_ sort: ExploreSortOption) {
        settings.setListPreferenceValue(sort.rawValue, for: sortPreferenceKey, login: currentLogin)
    }

    private var content: some View {
        let repos = viewModel.presentationRepos(for: queryIdentity)
        return VStack(spacing: 0) {
            if hasPublishedCurrentQuery { cacheWarningBanner }

            MiddleListPresentation(showsSkeleton: repos == nil, rowCount: 10) {
                if hasPublishedCurrentQuery, let error = viewModel.loadError, repos?.isEmpty == true {
                    ExploreEmptyState(
                        systemImage: "exclamationmark.triangle",
                        titleKey: "error.loadFailed",
                        subtitleText: error
                    )
                } else if let repos, !repos.isEmpty {
                    repoList(repos)
                } else {
                    ExploreEmptyState(
                        businessIcon: mode.businessIcon,
                        titleKey: "explore.empty.title",
                        subtitleKey: "explore.empty.subtitle"
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var cacheWarningBanner: some View {
        if let warning = viewModel.cacheWarning {
            Label(warning, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, ManageListFilterBarMetrics.horizontalPadding)
                .padding(.vertical, 6)
                .background(.bar)
        }
    }

    /// 探索模块全局多选 store（5 个子模式共享）。
    private var exploreStore: MultiSelectionStore {
        dependencies.exploreMultiSelectionStore
    }

    private func repoList(_ repos: [DiscoveryRepoDTO]) -> some View {
        let store = exploreStore
        let indexedRepos = indexedRepos(for: repos)
        let presentation = "discovery:\(queryIdentity):\(settings.skillScanFilterIdentity)"
        return List {
            ForEach(indexedRepos) { item in
                let repo = item.repo
                Button {
                    if store.isActive {
                        store.toggle(SelectionSnapshot(
                            ghRepoId: repo.repoID,
                            owner: repo.owner,
                            name: repo.name
                        ))
                    } else {
                        selectedRepoID = repo.repoID
                        selectedRepo = repo
                    }
                } label: {
                    UnifiedRepoRow(
                        card: repo.asCardData(
                            registry: dependencies.starredRegistry,
                            isInLibrary: isInLibrary(repo.repoID),
                            footerMetadata: footerMetadata(for: repo),
                            openSSFScore: dependencies.openSSFScoreStore.badge(for: repo.repoID)
                        ),
                        isSelected: store.isActive
                            ? store.contains(ghRepoId: repo.repoID)
                            : (selectedRepoID == repo.repoID),
                        selectionNamespace: store.isActive ? nil : selectionSpace
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .repoCardListRow(id: repo.repoID, index: item.index)
            }
        }
        .listStyle(.inset)
        .repoCardListViewport(query: presentation, ids: indexedRepos.map { $0.repo.repoID })
        .alternatingRowBackgrounds()
        .linuxDoSourceBadges(for: indexedRepos.map { $0.repo.repoID })
        .automaticListPagination(
            visibleItemCount: indexedRepos.count,
            loadedItemCount: viewModel.repos.count,
            hasMore: hasPublishedCurrentQuery && viewModel.nextPage != nil,
            // SWR 刷新保留可浏览的本地快照，只有首次加载占用分页入口。
            isLoading: viewModel.isLoading,
            identity: presentation,
            fillsFilteredWindow: settings.skillFilter == .any,
            sourceRevision: viewModel.reposRevision
        ) {
            await viewModel.loadMoreIfNeeded(
                repository: dependencies.discoveryRepository,
                currentRepo: nil,
                mode: mode,
                language: mode == .discover ? nil : selectedLanguage,
                topic: mode == .discover ? selectedTopic : nil,
                platform: mode == .discover ? selectedPlatform : nil,
                sort: currentSort,
                searchQuery: quickSearchQuery,
                licenseFilter: settings.licenseFilter
            )
        }
        .scrollContentBackground(.hidden)
        .onChange(of: indexedRepos.map(\.id)) {
            guard settings.repoCardNeedsLocalFiltering else { return }
            applySelectionPolicy()
            reportRepoCount()
        }
        .refreshable {
            let requestedIdentity = queryIdentity
            await viewModel.reload(
                repository: dependencies.discoveryRepository,
                mode: mode,
                language: mode == .discover ? nil : selectedLanguage,
                topic: mode == .discover ? selectedTopic : nil,
                platform: mode == .discover ? selectedPlatform : nil,
                sort: currentSort,
                searchQuery: quickSearchQuery,
                licenseFilter: settings.licenseFilter,
                showsRefreshIndicator: true
            )
            guard viewModel.publishedQueryIdentity == requestedIdentity else { return }
            publishLatestSummary()
            applySelectionPolicy()
            reportRepoCount()
        }
        .background {
            let store = exploreStore
            Button {
                let visibleRepos = globalFilteredRepos(repos)
                let snapshots = visibleRepos.map {
                    SelectionSnapshot(ghRepoId: $0.repoID, owner: $0.owner, name: $0.name)
                }
                store.selectAll(snapshots)
            } label: {
                EmptyView()
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(!store.isActive)
            .hidden()
        }
        .repoCardPageSignals(for: repos, revision: "\(presentation):\(viewModel.reposRevision)") { newRepos in
            let repoIDs = newRepos.map(\.repoID)
            async let openSSF: Void = dependencies.openSSFScoreStore.loadCachedScores(for: repoIDs)
            async let health: Void = dependencies.repoHealthStore.loadCachedSnapshots(for: repoIDs)
            async let wiki: Void = reloadWikiAvailabilityMap(for: newRepos)
            _ = await (openSSF, health, wiki)
            guard !Task.isCancelled else { return }
            applySelectionPolicy()
            reportRepoCount()
        }
    }

    /// 新发布列表才展示 release 时间；发现 / 热门不展示，避免把仓库名右侧挤满。
    ///
    /// 后端给的是 ISO-8601 `latest_release_at`，列表里只保留短日期（如 `Jul 4` / `7月4日`）。
    /// 解析失败时直接隐藏，不能把原始时间戳重新暴露到卡片上。
    private func releaseFooterMetadata(for repo: DiscoveryRepoDTO) -> RepoCardInlineMetadata? {
        guard let date = ISO8601DateFormatter.githubDate(from: repo.latestReleaseAt)
        else { return nil }
        let text = date.formatted(
            .dateTime
                .month(.abbreviated)
                .day()
                .locale(LocaleStore.shared.selection.effectiveLocale)
        )
        return RepoCardInlineMetadata(systemImage: "shippingbox", text: text)
    }

    private func footerMetadata(for repo: DiscoveryRepoDTO) -> RepoCardInlineMetadata? {
        switch mode {
        case .popular:
            guard repo.releaseDownloadCount > 0 else { return nil }
            return RepoCardInlineMetadata(
                systemImage: "arrow.down.circle",
                text: repo.releaseDownloadCount.formattedShort,
                tint: .green
            )
        case .discover:
            return discoverySignalMetadata(for: repo)
        case .newReleases:
            return releaseFooterMetadata(for: repo)
        case .recommendations, .trending, .xProjects, .weekly, .awesome:
            return nil
        }
    }

    private func discoverySignalMetadata(for repo: DiscoveryRepoDTO) -> RepoCardInlineMetadata? {
        let reasonCodes = repo.reasons.map { $0.lowercased() }
        if reasonCodes.contains("recent_release") {
            return RepoCardInlineMetadata(systemImage: "shippingbox", text: .l10n("explore.discoverySignal.recentRelease"))
        }
        if reasonCodes.contains("release_downloads") {
            return RepoCardInlineMetadata(systemImage: "arrow.down.circle", text: .l10n("explore.discoverySignal.downloads"))
        }
        if reasonCodes.contains("popular") {
            return RepoCardInlineMetadata(systemImage: "star", text: .l10n("explore.discoverySignal.popular"))
        }

        let signalCodes = repo.signals.map { $0.code.lowercased() }
        if signalCodes.contains("release") {
            return RepoCardInlineMetadata(systemImage: "shippingbox", text: .l10n("explore.discoverySignal.recentRelease"))
        }
        if signalCodes.contains("downloads") {
            return RepoCardInlineMetadata(systemImage: "arrow.down.circle", text: .l10n("explore.discoverySignal.downloads"))
        }
        if signalCodes.contains("stars") {
            return RepoCardInlineMetadata(systemImage: "star", text: .l10n("explore.discoverySignal.popular"))
        }
        return nil
    }

    private func indexedRepos(for repos: [DiscoveryRepoDTO]) -> [IndexedDiscoveryRepo] {
        globalFilteredRepos(repos)
            .enumerated()
            .map { IndexedDiscoveryRepo(index: $0.offset, repo: $0.element) }
    }

    private func globalFilteredRepos(_ repos: [DiscoveryRepoDTO]) -> [DiscoveryRepoDTO] {
        repos.filter { repo in
            matchesGlobalFilters(
                repoId: repo.repoID,
                language: repo.language,
                isArchived: repo.isArchived,
                isFork: repo.isFork
            )
        }
    }

    private func matchesGlobalFilters(
        repoId: Int64,
        language: String?,
        isArchived: Bool,
        isFork: Bool,
        includingSkill: Bool = true
    ) -> Bool {
        if includingSkill, !settings.skillFilter.matches(dependencies.repoSkillStore.presence(repositoryID: repoId)) { return false }
        guard settings.starFilter.matches(
            isStarred: dependencies.starredRegistry.contains(ghRepoId: repoId)
        ) else { return false }
        if settings.hideArchived, isArchived { return false }
        if settings.hideForks, isFork { return false }
        if !settings.globalFilterLanguages.isEmpty {
            guard let language else { return false }
            let selected = settings.globalFilterLanguages.contains {
                $0.caseInsensitiveCompare(language) == .orderedSame
            }
            guard selected else { return false }
        }
        switch settings.libraryFilter {
        case .all:
            break
        case .inLibrary:
            guard libraryStateMap[repoId] == .inLibrary else { return false }
        case .outsideLibrary:
            guard libraryStateMap[repoId] != .inLibrary else { return false }
        }
        if !matchesWikiFilter(repoId: repoId) { return false }
        if !matchesAvailability(dependencies.repoHealthStore.snapshot(for: repoId) != nil, filter: settings.healthAvailabilityFilter) {
            return false
        }
        if !matchesAvailability(dependencies.openSSFScoreStore.record(for: repoId)?.badgeData != nil, filter: settings.openSSFAvailabilityFilter) {
            return false
        }
        return true
    }

    private func matchesWikiFilter(repoId: Int64) -> Bool {
        guard settings.wikiAvailabilityFilter != .unknown else { return true }
        guard let available = wikiAvailabilityMap[repoId] else { return false }
        return matchesAvailability(available, filter: settings.wikiAvailabilityFilter)
    }

    private func matchesAvailability(_ available: Bool, filter: RepoSignalAvailabilityFilter) -> Bool {
        switch filter {
        case .unknown: return true
        case .available: return available
        case .missing: return !available
        }
    }

    private func isInLibrary(_ repoId: Int64) -> Bool {
        libraryStateMap[repoId] == .inLibrary
    }

    private func reloadLibraryStateMap() async {
        libraryStateMap = (try? await dependencies.repoNoteRepository.fetchAllLibraryStateMap()) ?? [:]
    }

    private func reloadWikiAvailabilityMap(for repos: some Collection<DiscoveryRepoDTO>) async {
        guard settings.wikiAvailabilityFilter != .unknown else {
            wikiAvailabilityMap = [:]
            return
        }
        let requests = repos.map {
            WikiAvailabilityRequest(id: $0.repoID, owner: $0.owner, repo: $0.name)
        }
        let snapshot = await WikiAvailabilitySnapshotLoader.load(requests: requests)
        guard !Task.isCancelled else { return }
        wikiAvailabilityMap.merge(snapshot) { _, latest in latest }
    }

    private func observeLibraryStateChanges() async {
        let stream = NotificationCenter.default.notifications(named: .repoLibraryStateDidChange)
        for await note in stream {
            guard !Task.isCancelled else { break }
            guard let repoId = note.userInfo?["repoId"] as? Int64,
                  let raw = note.userInfo?["libraryState"] as? String else { continue }
            libraryStateMap[repoId] = LibraryState.parse(raw)
        }
    }

    private var queryIdentity: String {
        ExploreDiscoveryViewModel.queryIdentity(
            mode: mode,
            language: mode == .discover ? nil : selectedLanguage,
            topic: mode == .discover ? selectedTopic : nil,
            platform: mode == .discover ? selectedPlatform : nil,
            sort: currentSort,
            searchQuery: quickSearchQuery,
            licenseFilter: settings.licenseFilter,
            interestedLanguages: Set(settings.interestedLanguages.map { $0.lowercased() })
        )
    }

    private func resetQuickSearch() {
        isQuickSearchExpanded = false
        quickSearchDraft = ""
        quickSearchQuery = ""
    }

    private var hasPublishedCurrentQuery: Bool {
        viewModel.publishedQueryIdentity == queryIdentity
    }

    private var formattedFreshness: String? {
        guard let lastRefreshedAt = viewModel.lastRefreshedAt else { return nil }
        return RelativeTimeText.pastEvent(lastRefreshedAt, locale: locale)
    }

    private func applySelectionPolicy() {
        guard hasPublishedCurrentQuery else { return }
        let repos = globalFilteredRepos(viewModel.repos)
        guard !repos.isEmpty else {
            selectedRepoID = nil
            selectedRepo = nil
            return
        }
        if let id = selectedRepoID,
           let repo = repos.first(where: { $0.repoID == id }) {
            selectedRepo = repo
            return
        }
        guard settings.openFirstDetailOnCategoryChange else {
            selectedRepoID = nil
            selectedRepo = nil
            return
        }
        guard let first = repos.first else { return }
        selectedRepoID = first.repoID
        selectedRepo = first
    }

    private func reportRepoCount() {
        guard hasPublishedCurrentQuery else { return }
        onRepoCountChange(settings.repoCardNeedsLocalFiltering ? globalFilteredRepos(viewModel.repos).count : viewModel.total)
    }

    private var skillScanScope: String {
        "explore:\(queryIdentity):\(settings.skillScanFilterIdentity)"
    }

    private var skillCandidates: [Repo] {
        viewModel.repos.filter {
            matchesGlobalFilters(repoId: $0.repoID, language: $0.language,
                                 isArchived: $0.isArchived, isFork: $0.isFork, includingSkill: false)
        }.map { $0.toEphemeralRepo(isStarred: dependencies.starredRegistry.contains(ghRepoId: $0.repoID)) }
    }

    /// 来源页没有命中时仍向后消费；每次最多补 20 页，并始终显示已核实数量。
    private func fillSkillResults() async {
        for _ in 0..<20 {
            guard !Task.isCancelled, settings.skillFilter != .any, !viewModel.isLoading,
                  ListPaginationPolicy.shouldFillVisibleWindow(
                    visibleItemCount: indexedRepos(for: viewModel.repos).count,
                    hasMore: viewModel.nextPage != nil
                  ) else { return }
            guard skillPageBudget.claim(scope: "\(skillScanScope):\(dependencies.repoSkillStore.paginationRevision)") else { return }
            let count = viewModel.repos.count
            await viewModel.loadMoreIfNeeded(
                repository: dependencies.discoveryRepository, currentRepo: nil,
                mode: mode, language: mode == .discover ? nil : selectedLanguage,
                topic: mode == .discover ? selectedTopic : nil,
                platform: mode == .discover ? selectedPlatform : nil, sort: currentSort,
                searchQuery: quickSearchQuery, licenseFilter: settings.licenseFilter
            )
            if viewModel.repos.count == count { return }
        }
    }

    /// bulk 与 Sidebar 必须发布同一份 summary，避免应用长时间运行后根分类计数停在启动值。
    private func publishLatestSummary() {
        guard let summary = viewModel.latestSummary else { return }
        dependencies.exploreCatalogStore.apply(summary)
    }
}

private struct IndexedDiscoveryRepo: Identifiable {
    let index: Int
    let repo: DiscoveryRepoDTO

    var id: Int64 { repo.repoID }
}

private struct ExploreEmptyState: View {
    let systemImage: String
    let businessIcon: BusinessIcon.Symbol?
    let titleKey: LocalizedStringKey
    let subtitleKey: LocalizedStringKey?
    let subtitleText: String?

    init(
        systemImage: String = "",
        businessIcon: BusinessIcon.Symbol? = nil,
        titleKey: LocalizedStringKey,
        subtitleKey: LocalizedStringKey? = nil,
        subtitleText: String? = nil
    ) {
        self.systemImage = systemImage
        self.businessIcon = businessIcon
        self.titleKey = titleKey
        self.subtitleKey = subtitleKey
        self.subtitleText = subtitleText
    }

    var body: some View {
        VStack(spacing: 14) {
            Group {
                if let businessIcon {
                    BusinessIcon(businessIcon, pointSize: NSFont.preferredFont(forTextStyle: .largeTitle).pointSize)
                } else {
                    Image(systemName: systemImage)
                        .font(.largeTitle)
                }
            }
            .foregroundStyle(.secondary)

            Text(titleKey)
                .font(.headline)

            if let subtitleKey {
                Text(subtitleKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if let subtitleText {
                Text(verbatim: subtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
