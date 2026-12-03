//
//  WeeklyContentView.swift
//  Starcat
//
//  Explore 页 `weekly` 分类的中栏视图 + ViewModel。
//
//  数据源：Weekly 固定目录中的多来源项目通过独立 Go 后端服务聚合
//  暴露的 REST API。
//  契约见 `WeeklyAPI.swift` / 后端仓库 README。
//
//  设计约束：
//  - 不复用 ActivityViewModel 的本地聚合逻辑：weekly 是远端分页 + 筛选 + 排序，
//    塞进 ActivityViewModel 会污染其"本地缓存聚合"语义。
//  - 列表点击 → 写入 `WeeklySelectionService.selectedProject`，由 HomeView 详情区
//    路由到 `WeeklyDetailView`（不再直接外链）。详情页内才提供"在 GitHub 打开"按钮。
//    这次改动前是 `NSWorkspace.open(project.url)` 直接跳浏览器，被反馈无法预览所以
//    重新接回 detail pane；新建 `WeeklyDetailView` 而非复用 `ActivityDetailView`，
//    因为 weekly 还要展示期号 / 周刊原文等专属字段。
//  - 分页是"无限滚动"：到达列表底部时自动加载下一页；不放手动"加载更多"按钮，
//    与 macOS 上 List 的自然滚动体验一致。
//  - 列表顶部 toolbar 保留"筛选 + 排序 + 刷新"；计数由 Explore sidebar 与中栏 subtitle
//    读取 `WeeklySelectionService.total`，避免 Activity 再承担 Weekly total 合并职责。
//
//  R-06.4（2026-06-15）渐进式 SWR 双轨制：
//  - **dataSource 双轨**：`.local`（缓存命中走本地 sort/filter/page）/ `.remote`
//    （缓存未命中走分页 API fallback）。两种模式 UI 完全无感知，只在 ViewModel 内做
//    分支调度。
//  - **入场策略**：① 先读 `WeeklyBulkRepository.cachedBulk()`；② 命中 → 立即上屏 +
//    切到 `.local`；命中且 6h TTL 内 → 不再发请求；命中但 TTL 过期 → 后台触发
//    bulkSync 静默刷新（不阻塞 UI）；③ 未命中 → fallback 老分页 `fetchRepos(page=1)`
//    立刻出图（200ms 级体感），同时后台启动 bulkSync 把 4000 条落盘；下次入场切 `.local`。
//  - **切 source / sort / lang / 高级筛选**：`.local` 模式纯本地 filter + sort +
//    客户端分页（瞬时无网络）；`.remote` 模式下高级筛选会先拉 bulk，再本地过滤，
//    避免对远端分页第一页做不完整过滤导致 total 不准。
//  - **主动刷新**：toolbar 刷新按钮 / pull-to-refresh 永远调 bulkSync（不论 dataSource），
//    完成后强制切到 `.local`，让 6h TTL 重新计时。
//  - **客户端 6h TTL**：判断在 ViewModel 层，Repository 不掺和；与后端 bulk 快照的
//    6h 新鲜度窗口保持一致，避免客户端跨过一轮服务端刷新后仍继续展示旧快照。
//

import SwiftUI
import AppKit

// MARK: - View

/// Explore Weekly 分类的内容视图。
struct WeeklyContentView: View {
    @Namespace private var selectionSpace
    @State private var skillPageBudget = RepoSkillPageBudget()

    /// 固定面板宽度，让胶囊换行与分段控件在切换筛选时保持同一布局。
    private static let filterPopoverWidth: CGFloat = 320

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AuthSession.self) private var authSession
    @Environment(AppSettings.self) private var settings
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    @Binding var selectedLanguage: String?

    @State private var viewModel: WeeklyContentViewModel?
    @State private var libraryStateMap: [Int64: LibraryState] = [:]
    @State private var wikiAvailabilityMap: [Int64: Bool] = [:]
    @State private var isFilterPopoverPresented = false
    private let onRepoCountChange: (Int) -> Void
    @State private var isQuickSearchExpanded = false
    @State private var quickSearchDraft = ""
    var isHistoryScopeTemporarilyUnrestricted = false
    var onToggleHistoryScope: (() -> Void)?

    init(
        viewModel: WeeklyContentViewModel? = nil,
        selectedLanguage: Binding<String?>,
        onRepoCountChange: @escaping (Int) -> Void = { _ in },
        isHistoryScopeTemporarilyUnrestricted: Bool = false,
        onToggleHistoryScope: (() -> Void)? = nil
    ) {
        _viewModel = State(initialValue: viewModel)
        _selectedLanguage = selectedLanguage
        self.onRepoCountChange = onRepoCountChange
        self.isHistoryScopeTemporarilyUnrestricted = isHistoryScopeTemporarilyUnrestricted
        self.onToggleHistoryScope = onToggleHistoryScope
    }

    // R-01 §3.1.4 Step 7.3：refreshAngle / reduceMotion 已无外层用途，统一由 SyncIconButton 内部处理。
    // WeeklyProjectRow 内部仍保留自己的 reduceMotion env 处理 isSelected 动画。

    var body: some View {
        Group {
            if let viewModel {
                content(viewModel)
            } else {
                RepoSkeletonListView(rowCount: 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let model = ensureViewModel()
            restoreSortPreferenceIfNeeded(model)
            syncExternalLanguage(to: model)
            model.changeLicenseFilter(to: settings.licenseFilter)
            async let libraryLoad: Void = reloadLibraryStateMap()
            if model.hiddenSources != settings.exploreCatalogPreferences.hiddenWeeklySources {
                clearWeeklyDetailSelection()
            }
            await model.loadForPresentation(
                hiddenSources: settings.exploreCatalogPreferences.hiddenWeeklySources,
                historyPreference: effectiveHistoryPreference
            )
            await libraryLoad
            guard !Task.isCancelled else { return }
            await Task.yield()
            applyWeeklyDetailSelectionPolicy(from: model.items)
        }
        .task {
            await observeLibraryStateChanges()
        }
        .task(id: selectedLanguage ?? "") {
            guard let viewModel else { return }
            resetQuickSearch(viewModel)
            syncExternalLanguage(to: viewModel)
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
        }
        .onDisappear {
            if let viewModel {
                resetQuickSearch(viewModel)
            }
        }
    }

    @ViewBuilder
    private func content(_ viewModel: WeeklyContentViewModel) -> some View {
        VStack(spacing: 0) {
            filterBar(viewModel)
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 6)

            Divider()

            // 与探索发现一致：横条挂在筛选栏下方、列表上方，避免埋进 List 滚动区。
            weeklyCacheWarningBanner(viewModel)

            MiddleListPresentation(
                showsSkeleton: viewModel.showsPresentationSkeleton,
                rowCount: 10
            ) {
                weeklyContentBody(viewModel)
            }
        }
        .task {
            viewModel.interestedLanguages = settings.interestedLanguages
            await viewModel.loadLanguagesIfNeeded()
            syncBindingLanguage(from: viewModel)
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
        }
        .preference(key: RepoLicenseOptionsPreferenceKey.self, value: viewModel.licenseOptions)
        .onChange(of: viewModel.total, initial: true) { _, total in
            onRepoCountChange(settings.repoCardNeedsLocalFiltering ? globalFilteredItems(viewModel.items).count : total)
        }
        .onChange(of: settings.skillScanFilterIdentity) { _, _ in
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
            onRepoCountChange(settings.repoCardNeedsLocalFiltering ? globalFilteredItems(viewModel.items).count : viewModel.total)
        }
        .task(id: settings.skillFilter == .any ? "" : "\(viewModel.itemsRevision):\(skillCandidates(viewModel.items).map(\.id)):\(settings.skillScanFilterIdentity):\(selectedLanguage ?? ""):\(dependencies.repoSkillStore.paginationRevision)") {
            guard settings.skillFilter != .any else { return }
            let candidates = skillCandidates(viewModel.items)
            let scope = "weekly:\(selectedLanguage ?? ""):\(viewModel.quickSearchQuery):\(settings.skillScanFilterIdentity):\(settings.exploreCatalogPreferences.hiddenWeeklySources)"
            dependencies.repoSkillStore.enqueue(candidates, scope: scope)
            for _ in 0..<20 {
                guard !Task.isCancelled, !viewModel.appendFailed, ListPaginationPolicy.shouldFillVisibleWindow(
                    visibleItemCount: globalFilteredItems(viewModel.items).count,
                    hasMore: viewModel.hasMore
                ) else { break }
                guard skillPageBudget.claim(scope: "\(scope):\(dependencies.repoSkillStore.paginationRevision)") else { break }
                let count = viewModel.items.count
                await viewModel.loadMoreIfNeeded()
                if viewModel.items.count == count { break }
            }
            onRepoCountChange(globalFilteredItems(viewModel.items).count)
        }
        .onChange(of: dependencies.repoSkillStore.revision) { _, _ in
            if settings.skillFilter != .any {
                onRepoCountChange(globalFilteredItems(viewModel.items).count)
                applyWeeklyDetailSelectionPolicy(from: viewModel.items)
            }
        }
        .onChange(of: settings.licenseFilter) { _, filter in
            viewModel.changeLicenseFilter(to: filter)
        }
        .onChange(of: effectiveHistoryPreference) { _, preference in
            viewModel.changeHistoryPreference(to: preference)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange))
                .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange))
        ) { _ in
            Task { await viewModel.refreshHistoryBoundaries() }
        }
        .onChange(of: settings.exploreCatalogPreferences.hiddenWeeklySources) { _, sources in
            clearWeeklyDetailSelection()
            viewModel.changeHiddenSources(to: sources)
        }
        .onChange(of: viewModel.itemsRevision) { _, _ in
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
        }
        .onChange(of: settings.openFirstDetailOnCategoryChange) { _, enabled in
            guard enabled else { return }
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
        }
        .onChange(of: settings.interestedLanguages) { _, languages in
            viewModel.interestedLanguages = languages
        }
        .task(id: settings.wikiAvailabilityFilter.rawValue) {
            await reloadWikiAvailabilityMap(for: viewModel.items)
        }
        .starcatRefreshCommand(
            pane: .list,
            identity: "weekly-\(selectedLanguage ?? "")-\(viewModel.selectedSort.rawValue)-\(viewModel.filterSummaryTitle)-\(settings.licenseFilter.cacheKey)-\(viewModel.isLoading)",
            title: String.l10n("commands.actions.refreshCurrentList"),
            isEnabled: !viewModel.isLoading
        ) {
            refreshCurrentWeeklyList(viewModel)
        }
    }

    @ViewBuilder
    private func weeklyContentBody(_ viewModel: WeeklyContentViewModel) -> some View {
        if let error = viewModel.loadError, viewModel.items.isEmpty {
            emptyState(systemImage: "exclamationmark.triangle", title: "activity.error.title", subtitleText: error) {
                Task { await viewModel.reload() }
            }
        } else if viewModel.items.isEmpty {
            emptyState(systemImage: "newspaper", title: "weekly.empty.title", subtitle: "weekly.empty.subtitle") {
                Task { await viewModel.reload() }
            }
        } else {
            projectList(viewModel)
        }
    }

    @ViewBuilder
    private func weeklyCacheWarningBanner(_ viewModel: WeeklyContentViewModel) -> some View {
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

    // MARK: - Filter Bar

    /// 顶部筛选栏：来源 / 收录强度 / 状态 / 热度 / 推送时间 / 排序。
    ///
    /// 期号筛选目前没有用 picker 暴露——后端 `/issues` 还在补，列表也不强需要；
    /// 后续要做时增加一个 Menu 即可，结构上已经在 ViewModel 留了 `selectedIssue`。
    private func filterBar(_ viewModel: WeeklyContentViewModel) -> some View {
        QuickSearchToolbarContent(
            isExpanded: $isQuickSearchExpanded,
            draft: $quickSearchDraft,
            committedQuery: viewModel.quickSearchQuery,
            placeholder: "list.quickSearch.placeholder",
            onSubmit: { query in
                viewModel.changeQuickSearchQuery(to: query)
                quickSearchDraft = viewModel.quickSearchQuery
            },
            onClear: { viewModel.changeQuickSearchQuery(to: "") }
        ) {
            filterPopoverButton(viewModel)

            UnifiedSortMenu(
                selection: weeklySortBinding(viewModel),
                options: Array(WeeklyFeedSort.allCases),
                displayName: weeklySortTitle,
                iconSource: weeklySortIconSource
            )
            .controlSize(.regular)

            if ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .weekly) != nil {
                Button(
                    isHistoryScopeTemporarilyUnrestricted
                        ? "recommendations.history.restoreScope"
                        : "recommendations.history.viewEarlier"
                ) {
                    onToggleHistoryScope?()
                }
            }

            Spacer()

            refreshButton(viewModel)
            MultiSelectButton(
                isActive: dependencies.weeklyMultiSelectionStore.isActive,
                action: { dependencies.weeklyMultiSelectionStore.toggle() },
                isDisabled: !authSession.state.isAuthenticated
            )
        }
    }

    private func resetQuickSearch(_ viewModel: WeeklyContentViewModel) {
        isQuickSearchExpanded = false
        quickSearchDraft = ""
        viewModel.changeQuickSearchQuery(to: "")
    }

    /// Weekly 筛选是多条件组合选择，不能用原生 Menu。
    ///
    /// `Menu` 在点击任意 `Button` 后会自动关闭，用户连续选择多个条件时会被迫反复打开。
    /// 这里改为 Popover：内部按钮只更新筛选状态，点击外部 / Esc / 失焦再交给系统关闭。
    private func filterPopoverButton(_ viewModel: WeeklyContentViewModel) -> some View {
        Button {
            isFilterPopoverPresented.toggle()
        } label: {
            ToolbarIcon(viewModel.hasActiveFilters
                ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(viewModel.hasActiveFilters ? Color.blue : Color.primary)
                .frame(width: ToolbarIconMetrics.frameSize, height: ToolbarIconMetrics.frameSize)
        }
        .buttonStyle(.bordered)
        // 与相邻排序菜单使用同一标准尺寸，避免 small 控件的高度和上下留白更小。
        .controlSize(.regular)
        .fixedSize()
        .help("weekly.filter.title")
        .accessibilityLabel("weekly.filter.title")
        .accessibilityValue(Text(verbatim: viewModel.filterSummaryTitle))
        .popover(isPresented: $isFilterPopoverPresented, arrowEdge: .bottom) {
            weeklyFilterPopover(viewModel)
                .appLocaleEnvironment()
        }
    }

    /// 摘要与重置区始终占位；仅中间条件滚动，避免筛选计数改变弹层锚点。
    private func weeklyFilterPopover(_ viewModel: WeeklyContentViewModel) -> some View {
        UnifiedFilterPopoverContent(
            isAnyFilterActive: viewModel.hasActiveFilters,
            onReset: {
                clearWeeklyDetailSelection()
                viewModel.resetFilters()
            },
            width: Self.filterPopoverWidth * interfaceScale.multiplier
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    weeklyFilterSection("weekly.filter.source", symbol: "newspaper") {
                        TagChipFlowLayout(spacing: 6, constrainsItemWidth: true) {
                            ForEach(viewModel.availableSourceFilters) { source in
                                let style = weeklySourceStyle(source)
                                RepoLanguageFilterChip(
                                    title: source.localizedTitle,
                                    isSelected: viewModel.isSourceSelected(source),
                                    action: {
                                        clearWeeklyDetailSelectionIfChanging(source.source != nil || !viewModel.isSourceSelected(source))
                                        viewModel.toggleSource(source)
                                    },
                                    color: style.color,
                                    // 来源描述符是服务端全量统计；有限范围内不把它显示成范围命中数。
                                    trailingCount: effectiveHistoryPreference == nil ? source.count : nil
                                ) {
                                    Image(systemName: style.symbol)
                                }
                            }
                        }
                    }

                    Divider()

                    weeklyFilterSection("weekly.filter.coverage", symbol: "square.stack.3d.up") {
                        weeklyCoverageTabs(viewModel)
                    }

                    Divider()

                    weeklyFilterSection("weekly.filter.repoState", symbol: "archivebox") {
                        HStack(spacing: 8) {
                            weeklyRepoStateToggle(
                                title: "weekly.filter.repoState.hideArchived",
                                symbol: "archivebox",
                                color: .orange,
                                isOn: Binding(
                                    get: { viewModel.hideArchivedRepos },
                                    set: { hidden in
                                        clearWeeklyDetailSelection()
                                        viewModel.changeHideArchivedRepos(to: hidden)
                                    }
                                )
                            )
                            weeklyRepoStateToggle(
                                title: "weekly.filter.repoState.hideForks",
                                symbol: "arrow.triangle.branch",
                                color: .purple,
                                isOn: Binding(
                                    get: { viewModel.hideForkRepos },
                                    set: { hidden in
                                        clearWeeklyDetailSelection()
                                        viewModel.changeHideForkRepos(to: hidden)
                                    }
                                )
                            )
                        }
                    }

                    Divider()

                    weeklyFilterSection("weekly.filter.stars", symbol: "star") {
                        TagChipFlowLayout(spacing: 6, constrainsItemWidth: true) {
                            ForEach(WeeklyStarsFilter.allCases) { starsFilter in
                                RepoLanguageFilterChip(
                                    title: starsFilter.localizedTitle,
                                    isSelected: starsFilter == viewModel.selectedStarsFilter,
                                    action: {
                                        let nextFilter: WeeklyStarsFilter = viewModel.selectedStarsFilter == starsFilter
                                            ? .all : starsFilter
                                        clearWeeklyDetailSelectionIfChanging(nextFilter != viewModel.selectedStarsFilter)
                                        viewModel.changeStarsFilter(to: nextFilter)
                                    },
                                    color: weeklyStarsColor(starsFilter)
                                ) {
                                    Image(systemName: "star")
                                }
                            }
                        }
                    }

                    Divider()

                    weeklyFilterSection("weekly.filter.activity", symbol: "clock") {
                        weeklyPushedRecencyTabs(viewModel)
                    }
                }
                .padding(3)
            }
            .contentMargins(.trailing, 10, for: .scrollContent)
            .frame(maxHeight: 430 * interfaceScale.multiplier)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func weeklyFilterSection<Content: View>(
        _ title: LocalizedStringKey,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(interfaceScale.font(.body))
                .foregroundStyle(.secondary)
            content()
        }
    }

    /// 分段使用短文案，完整来源含义继续供 tooltip 和读屏使用。
    private func weeklyCoverageTabs(_ viewModel: WeeklyContentViewModel) -> some View {
        RepoFilterTabs(
            label: "weekly.filter.coverage",
            options: Array(WeeklySourceCoverageFilter.allCases),
            selection: Binding(
                get: { viewModel.selectedCoverage },
                set: { coverage in
                    clearWeeklyDetailSelectionIfChanging(coverage != viewModel.selectedCoverage)
                    viewModel.changeCoverage(to: coverage)
                }
            ),
            title: { LocalizedStringKey($0.localizedTitle) },
            shortTitle: { coverage in
                switch coverage {
                case .all: "general.all"
                case .multipleSources: "weekly.filter.coverage.short.multiple"
                case .singleSource: "weekly.filter.coverage.short.single"
                }
            },
            symbol: { coverage in
                switch coverage {
                case .all: "square.grid.2x2"
                case .multipleSources: "square.stack.3d.up.fill"
                case .singleSource: "square.fill"
                }
            },
            color: { coverage in
                switch coverage {
                case .all: .blue
                case .multipleSources: .purple
                case .singleSource: .teal
                }
            }
        )
    }

    /// 时间档位用短文案保持单行，完整推送时间说明继续供 tooltip 和读屏使用。
    private func weeklyPushedRecencyTabs(_ viewModel: WeeklyContentViewModel) -> some View {
        RepoFilterTabs(
            label: "weekly.filter.activity",
            options: Array(WeeklyPushedRecencyFilter.allCases),
            selection: Binding(
                get: { viewModel.selectedPushedRecency },
                set: { pushedFilter in
                    clearWeeklyDetailSelectionIfChanging(pushedFilter != viewModel.selectedPushedRecency)
                    viewModel.changePushedRecency(to: pushedFilter)
                }
            ),
            title: { LocalizedStringKey($0.localizedTitle) },
            shortTitle: { pushedFilter in
                switch pushedFilter {
                case .all: "general.all"
                case .days30: "weekly.filter.activity.short.days30"
                case .days90: "weekly.filter.activity.short.days90"
                case .days365: "weekly.filter.activity.short.year"
                }
            },
            symbol: { pushedFilter in
                switch pushedFilter {
                case .all: "infinity"
                case .days30: "clock"
                case .days90: "calendar"
                case .days365: "calendar.badge.clock"
                }
            },
            color: { pushedFilter in
                switch pushedFilter {
                case .all: .blue
                case .days30: .green
                case .days90: .orange
                case .days365: .purple
                }
            }
        )
    }

    /// 两个独立复选框均分一行；标签放不下时只替换标签，不缩小点击区或隐藏勾选状态。
    private func weeklyRepoStateToggle(
        title: LocalizedStringKey,
        symbol: String,
        color: Color,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            ViewThatFits(in: .horizontal) {
                Text(title)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: symbol)
                    // 与分段回退一致，用语义色辅助区分隐藏归档与隐藏 fork。
                    .foregroundStyle(color)
            }
            .lineLimit(1)
        }
        .toggleStyle(.checkbox)
        .font(interfaceScale.font(.captionSmall))
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .help(Text(title))
        .accessibilityLabel(Text(title))
    }

    /// 来源颜色按稳定代码确定，后台排序或新增来源不会改变已有来源的颜色。
    private func weeklySourceStyle(_ source: WeeklySourceFilter) -> (symbol: String, color: Color) {
        switch source.source {
        case nil: ("square.grid.2x2", .accentColor)
        case .weekly: ("newspaper", .indigo)
        case .zread: ("book.closed", .green)
        case .discovery: ("flame", .orange)
        case .helloGitHub: ("shippingbox", .pink)
        case .aiIntelligence: ("sparkles", .purple)
        default: ("link", .teal)
        }
    }

    private func weeklyStarsColor(_ filter: WeeklyStarsFilter) -> Color {
        switch filter {
        case .all: .accentColor
        case .min100: .green
        case .min1000: .orange
        case .min10000: .pink
        }
    }

    private func weeklySortBinding(_ viewModel: WeeklyContentViewModel) -> Binding<WeeklyFeedSort> {
        Binding(
            get: { viewModel.selectedSort },
            set: { sort in
                clearWeeklyDetailSelectionIfChanging(sort != viewModel.selectedSort)
                viewModel.changeSort(to: sort)
                settings.setListPreferenceValue(
                    sort.rawValue,
                    for: "explore.weekly.sort",
                    login: authSession.state.user?.login
                )
            }
        )
    }

    private func weeklySortTitle(_ sort: WeeklyFeedSort) -> LocalizedStringKey {
        switch sort {
        case .defaultOrder: return "weekly.sort.default"
        case .starsDesc: return "weekly.sort.starsDesc"
        case .starsAsc: return "weekly.sort.starsAsc"
        case .updatedDesc: return "weekly.sort.updatedDesc"
        case .updatedAsc: return "weekly.sort.updatedAsc"
        case .createdDesc: return "weekly.sort.createdDesc"
        case .createdAsc: return "weekly.sort.createdAsc"
        case .nameAsc: return "weekly.sort.nameAsc"
        case .nameDesc: return "weekly.sort.nameDesc"
        }
    }

    /// 排序图标走 Lucide 业务资产；默认排序（智能序）用 thumbs-up，与 AI sparkles 区分。
    private func weeklySortIconSource(_ sort: WeeklyFeedSort) -> BusinessIcon.Source {
        switch sort {
        case .defaultOrder: return .business(.thumbsUp)
        case .starsDesc: return .business(.stars)
        case .starsAsc: return .business(.stars)
        case .updatedDesc, .updatedAsc: return .business(.recentUpdate)
        case .createdDesc: return .business(.calendarPlus)
        case .createdAsc: return .business(.calendarDays)
        case .nameAsc: return .business(.sortAZ)
        case .nameDesc: return .business(.sortZA)
        }
    }

    private func restoreSortPreferenceIfNeeded(_ viewModel: WeeklyContentViewModel) {
        guard let raw = settings.listPreferenceValue(
            for: "explore.weekly.sort",
            login: authSession.state.user?.login
        ),
              let sort = WeeklyFeedSort(rawValue: raw),
              sort != viewModel.selectedSort
        else { return }
        viewModel.changeSort(to: sort)
    }

    /// 顶部刷新按钮。
    ///
    /// R-01 §3.1.4 Step 7.3：自写 rotationEffect + 0.9s repeatForever 改用统一的
    /// SyncIconButton（图标 / 旋转动画 / hover / disabled / reduceMotion 全套统一）。
    /// 节奏从 0.9s 改为 1.0s（与 SidebarSyncButton / TrendingView toolbar / cacheFooter 对齐）。
    @ViewBuilder
    private func refreshButton(_ viewModel: WeeklyContentViewModel) -> some View {
        SyncIconButton(
            isRefreshing: viewModel.isLoading,
            disabled: viewModel.isLoading,
            tooltip: String.l10n("weekly.refresh")
        ) {
            refreshCurrentWeeklyList(viewModel)
        }
    }

    /// Weekly 底层会更新 bulk 快照，但发布到 UI 的始终是当前筛选结果。
    private func refreshCurrentWeeklyList(_ viewModel: WeeklyContentViewModel) {
        Task { await viewModel.reload() }
    }

    // MARK: - Project List

    private func projectList(_ viewModel: WeeklyContentViewModel) -> some View {
        let selection = dependencies.weeklySelectionService
        let registry = dependencies.starredRegistry
        // W12 PR-4：weekly 多选 store。多选模式下点击行 toggle 选中，否则进入详情。
        let multiStore = dependencies.weeklyMultiSelectionStore
        let visibleItems = globalFilteredItems(viewModel.items)
        let presentation = "weekly:\(viewModel.publishedPresentationQuery ?? ""):\(settings.skillScanFilterIdentity)"
        return List {
            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, project in
                Button {
                    if multiStore.isActive {
                        multiStore.toggle(SelectionSnapshot(
                            ghRepoId: project.ghRepoId,
                            owner: project.owner,
                            name: project.name
                        ))
                    } else {
                        selection.select(project)
                    }
                } label: {
                    // R-01 v1.2 Phase B4（2026-06-10）：weekly row 切到 UnifiedRepoRow，
                    // 与 manage / trending 视觉同款；周刊期号通过 `CardBadge.weeklyIssue`
                    // 在 chip 行显示，星标 ✓ 由 `StarredRegistry` 驱动联动。
                    UnifiedRepoRow(
                        card: project.asCardData(
                            registry: registry,
                            isInLibrary: isInLibrary(project.ghRepoId),
                            openSSFScore: dependencies.openSSFScoreStore.badge(for: project.ghRepoId)
                        ),
                        isSelected: multiStore.isActive
                            ? multiStore.contains(ghRepoId: project.ghRepoId)
                            : (selection.selectedItem?.id == project.id),
                        selectionNamespace: multiStore.isActive ? nil : selectionSpace
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                // HOM-201 P1-1（2026-06-14）：weekly 行 hover 500ms 后预拉 trending README，
                // 与 trending 列表同款（weekly 详情走 loadTrending 命中 trending_readmes 表）。
                .readmePrefetch { [readmeAPI = dependencies.readmeAPI, owner = project.owner, name = project.name] in
                    await readmeAPI.prefetchTrending(owner: owner, repo: name)
                }
                .contextMenu {
                    Button(action: { open(project.url) }) {
                        Text("weekly.action.openRepo")
                    }
                    if let issueURL = project.weekly?.issueURL {
                        Button(action: { open(issueURL) }) {
                            Text("weekly.action.openIssue")
                        }
                    }
                    Button(action: { copy(project.url.absoluteString) }) {
                        Text("weekly.action.copyURL")
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .repoCardListRow(id: project.id, index: index)
            }
        }
        .repoCardListViewport(query: presentation, ids: visibleItems.map(\.id))
        .listStyle(.inset)
        .alternatingRowBackgrounds()
        .linuxDoSourceBadges(for: visibleItems.map(\.ghRepoId))
        .automaticListPagination(
            visibleItemCount: visibleItems.count,
            loadedItemCount: viewModel.items.count,
            hasMore: viewModel.hasPublishedCurrentQuery && viewModel.hasMore,
            isLoading: viewModel.isLoading || viewModel.isLoadingMore,
            identity: presentation,
            fillsFilteredWindow: settings.skillFilter == .any,
            position: viewModel.page,
            sourceRevision: viewModel.pageSourceRevision,
            appendStatus: viewModel.appendFailed ? .failed : viewModel.isLoadingMore ? .loading : .idle
        ) {
            await viewModel.loadMoreIfNeeded()
        }
        // W12 PR-5：Cmd+A 全选当前可见 weekly project（仅 multi-select active 时生效）。
        // 4 场景同款机制：隐藏按钮 + keyboardShortcut。
        .background {
            Button {
                let snapshots = visibleItems.map {
                    SelectionSnapshot(ghRepoId: $0.ghRepoId, owner: $0.owner, name: $0.name)
                }
                multiStore.selectAll(snapshots)
            } label: {
                EmptyView()
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(!multiStore.isActive)
            .hidden()
        }
        .onChange(of: visibleItems.map(\.id)) { _, ids in
            guard viewModel.hasPublishedCurrentQuery else { return }
            applyWeeklyDetailSelectionPolicy(from: viewModel.items)
            if settings.repoCardNeedsLocalFiltering { onRepoCountChange(ids.count) }
        }
        .repoCardPageSignals(for: viewModel.items, revision: "\(presentation):\(viewModel.itemsRevision)") { newItems in
            let repoIDs = newItems.map(\.ghRepoId)
            async let wiki: Void = reloadWikiAvailabilityMap(for: newItems)
            async let openSSF: Void = dependencies.openSSFScoreStore.loadCachedScores(for: repoIDs)
            async let health: Void = dependencies.repoHealthStore.loadCachedSnapshots(for: repoIDs)
            _ = await (wiki, openSSF, health)
        }
    }

    // MARK: - Helpers

    private func ensureViewModel() -> WeeklyContentViewModel {
        if let viewModel { return viewModel }
        let model = WeeklyContentViewModel(
            api: dependencies.weeklyAPI,
            selectionService: dependencies.weeklySelectionService,
            languageStore: dependencies.weeklyLanguageStore,
            bulkRepository: dependencies.weeklyBulkRepository,
            hiddenSources: settings.exploreCatalogPreferences.hiddenWeeklySources,
            historyPreference: effectiveHistoryPreference
        )
        viewModel = model
        return model
    }

    private var effectiveHistoryPreference: ExploreHistoryPreference? {
        guard !isHistoryScopeTemporarilyUnrestricted,
              let preference = ExploreHistoryScope.preference(settings.exploreHistoryPreference, for: .weekly) else { return nil }
        return ExploreHistoryPreference(categories: [.weekly], dateRange: preference.dateRange)
    }

    private func syncExternalLanguage(to viewModel: WeeklyContentViewModel) {
        let language = selectedLanguage ?? ""
        guard language != viewModel.selectedLanguage else { return }
        clearWeeklyDetailSelection()
        viewModel.changeLanguage(to: language)
    }

    private func syncBindingLanguage(from viewModel: WeeklyContentViewModel) {
        let normalized = viewModel.selectedLanguage.isEmpty ? nil : viewModel.selectedLanguage
        if selectedLanguage != normalized {
            selectedLanguage = normalized
        }
    }

    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func clearWeeklyDetailSelection() {
        dependencies.weeklySelectionService.clearSelection()
    }

    private func clearWeeklyDetailSelectionIfChanging(_ isChanging: Bool) {
        guard isChanging else { return }
        clearWeeklyDetailSelection()
    }

    private func isInLibrary(_ repoId: Int64) -> Bool {
        libraryStateMap[repoId] == .inLibrary
    }

    private func globalFilteredItems(_ items: [WeeklyFeedItem]) -> [WeeklyFeedItem] {
        items.filter { item in
            matchesGlobalFilters(
                repoId: item.ghRepoId,
                owner: item.owner,
                name: item.name,
                language: item.language,
                isArchived: item.card.isArchived,
                isFork: item.card.isFork
            )
        }
    }

    private func skillCandidates(_ items: [WeeklyFeedItem]) -> [Repo] {
        items.filter {
            matchesGlobalFilters(repoId: $0.ghRepoId, owner: $0.owner, name: $0.name,
                                 language: $0.language, isArchived: $0.card.isArchived,
                                 isFork: $0.card.isFork, includingSkill: false)
        }.map { $0.card.toEphemeralRepo() }
    }

    private func matchesGlobalFilters(
        repoId: Int64,
        owner: String,
        name: String,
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

    private func reloadLibraryStateMap() async {
        libraryStateMap = (try? await dependencies.repoNoteRepository.fetchAllLibraryStateMap()) ?? [:]
    }

    private func reloadWikiAvailabilityMap(for items: some Collection<WeeklyFeedItem>) async {
        guard settings.wikiAvailabilityFilter != .unknown else {
            wikiAvailabilityMap = [:]
            return
        }
        let requests = items.map {
            WikiAvailabilityRequest(id: $0.ghRepoId, owner: $0.owner, repo: $0.name)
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

    private func applyWeeklyDetailSelectionPolicy(from items: [WeeklyFeedItem]) {
        let items = globalFilteredItems(items)
        let selection = dependencies.weeklySelectionService
        guard !items.isEmpty else {
            selection.clearSelection()
            return
        }
        guard settings.openFirstDetailOnCategoryChange else {
            if let selected = selection.selectedItem,
               !items.contains(where: { $0.id == selected.id }) {
                selection.clearSelection()
            }
            return
        }
        if let selected = selection.selectedItem,
           items.contains(where: { $0.id == selected.id }) {
            return
        }
        selection.select(items.first)
    }

    /// 空 / 错误状态视图。
    /// retry 闭包给 Button 直接调用，错误态需要"重试"，空态默认只是再刷一次。
    @ViewBuilder
    private func emptyState(
        systemImage: String,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        subtitleText: String? = nil,
        retry: (() -> Void)? = nil
    ) -> some View {
        // 注：因为 EmptyStateView 是 generic on Accessory，retry 有无两种分支
        // 不能共用一个 if-else（generic 参数不一致编译期就分裂为两个类型），
        // 所以这里拆成两条独立的 EmptyStateView 调用。
        if let retry {
            EmptyStateView(
                systemImage: systemImage,
                title: title,
                subtitle: subtitle,
                subtitleText: subtitleText,
                spacing: 12
            ) {
                Button(action: retry) {
                    Text("weekly.action.retry")
                }
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            EmptyStateView(
                systemImage: systemImage,
                title: title,
                subtitle: subtitle,
                subtitleText: subtitleText,
                spacing: 12
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }

}

// R-01 v1.2 Phase B4（2026-06-10）：原 `WeeklyProjectRow` 已删除，
// row 视觉统一由 `UnifiedRepoRow + project.asCardData(registry:)` 承接。
// 周刊期号徽章通过 `CardBadge.weeklyIssue` 在 chip 行展示，accent 颜色由
// `RepoCardViewData.accentColor` 计算（语言色优先 → 系统强调色，与列表统一）。

// MARK: - ViewModel

/// 当前数据源标识。
///
/// R-06.4 双轨制：UI 不关心走哪条路径，但 ViewModel 内部要靠这个 flag 决定
/// changeSource / changeSort / changeLanguage / loadMoreIfNeeded 走"本地纯计算"还是"远端分页"。
enum WeeklyDataSource: Sendable, Equatable {
    /// 本地缓存模式：所有筛选 / 排序 / 分页都在已经落盘的 4000 条上做。
    case local
    /// 远端分页模式：缓存未命中或首次入场 fallback;与 R-06.4 前的旧路径完全一致。
    case remote
}

/// Weekly 分类专用 ViewModel。
///
/// R-06.4 渐进式 SWR 双轨制（详见文件头 §渐进式 SWR 双轨制 注释）：
/// - `.local` 模式：source + coverage + repo state + stars + pushed + sort + lang
///   在本地全量集合上做，客户端分页只是切到当前 page * pageSize
/// - `.remote` 模式：保持旧分页 API 行为完全等同。
/// - `itemsRevision` 仍保持原语义：筛选切换 / 重新加载时 bump，分页追加 / 内部切片不 bump。
@MainActor
@Observable
final class WeeklyContentViewModel {

    // MARK: - Constants

    /// 客户端 bulk 缓存 TTL，与后端 bulk 快照的 6h TTL 保持一致。
    /// 两端采用相同新鲜度窗口，避免客户端继续展示已经跨过服务端刷新周期的旧快照。
    static let bulkTTL: TimeInterval = 6 * 60 * 60

    /// `.local` 模式下客户端分页 page size（与后端 default page=20 对齐，让"切到 local
    /// 后滚动"与"remote 模式滚动"视觉体验一致）。
    private static let localPageSize = ListPaginationPolicy.repoCardPageSize
    /// 常用 source / language / sort 组合只保留近期工作集，避免会话内无限增长。
    private static let preparedSnapshotCapacity: Int = 12

    // MARK: - State

    /// UI 当前展示的 items（可能是 `.local` 全量本地分页切片，也可能是 `.remote` 累积分页结果）。
    private(set) var items: [WeeklyFeedItem] = []
    private(set) var total: Int = 0
    private(set) var page: Int = 1
    private(set) var hasMore: Bool = false
    private(set) var historyKnownCount: Int?
    private(set) var historyUnknownCount: Int?

    private(set) var isLoading: Bool = false
    private(set) var isLoadingMore: Bool = false
    private(set) var loadError: String?
    private(set) var appendFailed = false
    private var hasResolvedFirstPage = false
    /// 同条件的已知空快照也可直接展示，回切重读缓存时无需再盖一次骨架。
    var showsPresentationSkeleton: Bool {
        guard items.isEmpty, publishedPresentationQuery != presentationQuery else { return false }
        return isLoading || !hasResolvedFirstPage
    }

    private(set) var publishedPresentationQuery: String?
    var hasPublishedCurrentQuery: Bool { publishedPresentationQuery == presentationQuery }
    private(set) var pageSourceRevision = 0

    private var presentationQuery: String {
        let excludedLanguages = selectedLanguage == TrendingLanguage.otherRawValue ? interestedLanguages.sorted() : []
        let historyScope = effectiveHistoryPreference?.identity ?? "off"
        return "\(selectedSourceCodes.sorted()):\(selectedCoverage.rawValue):\(selectedLanguage):\(selectedSort.rawValue):\(hideArchivedRepos):\(hideForkRepos):\(selectedStarsFilter.rawValue):\(selectedPushedRecency.rawValue):\(quickSearchQuery):\(licenseFilter.cacheKey):\(hiddenSources.sorted()):\(excludedLanguages):\(historyScope)"
    }
    /// 有可用列表时网络刷新失败的横条提示（与探索发现 / 趋势同语义）。
    private(set) var cacheWarning: String?
    /// 首屏快照版本，供分页、徽标加载和详情选中策略使用。
    private(set) var itemsRevision: Int = 0

    /// 当前数据源；UI 可读以便将来展示"本地"徽章（暂未做）。
    private(set) var dataSource: WeeklyDataSource = .remote

    /// 按来源代码记录临时筛选，空集合表示设置允许的全部来源。
    private(set) var selectedSourceCodes: Set<String> = []
    /// 收录强度筛选当前值。
    private(set) var selectedCoverage: WeeklySourceCoverageFilter = .all
    /// 是否隐藏 GitHub archived 仓库。默认不隐藏，保证初始列表和后端 feed 一致。
    private(set) var hideArchivedRepos = false
    /// 是否隐藏 fork 仓库。默认不隐藏，避免误伤优秀 fork 项目。
    private(set) var hideForkRepos = false
    /// Stars 阈值筛选当前值。
    private(set) var selectedStarsFilter: WeeklyStarsFilter = .all
    /// 最近 push 时间窗筛选当前值。
    private(set) var selectedPushedRecency: WeeklyPushedRecencyFilter = .all
    /// 排序当前值；setter 由 `changeSort(to:)` 控制以保证副作用统一。
    private(set) var selectedSort: WeeklyFeedSort = .defaultOrder
    private(set) var selectedLanguage: String = ""
    /// 已提交的快速搜索词；输入草稿留在 View，避免每次击键都重跑全量派生。
    private(set) var quickSearchQuery = ""
    /// 与分页查询、派生缓存共用的不可变许可证条件。
    var licenseFilter: RepoLicenseFilter = .all
    private(set) var licenseOptions: [String] = []
    /// 设置页「感兴趣语言」镜像。「其他」分类的本地过滤依赖它，由 View onChange 同步。
    var interestedLanguages: [String] = [] {
        didSet {
            guard oldValue != interestedLanguages else { return }
            // 只有「其他」分类的过滤结果依赖感兴趣语言，变化时才重新筛选。
            guard selectedLanguage == TrendingLanguage.otherRawValue else { return }
            reapplyFilters()
        }
    }
    /// bulk v2 返回并持久化的固定来源目录；UI 筛选不再枚举硬编码渠道。
    private(set) var sourceDescriptors: [WeeklySourceDescriptor] = []
    private(set) var hiddenSources: Set<String>
    private(set) var historyPreference: ExploreHistoryPreference?

    private var effectiveHistoryPreference: ExploreHistoryPreference? {
        ExploreHistoryScope.preference(historyPreference ?? ExploreHistoryPreference(), for: .weekly)
    }

    private var sourcePreferences: ExploreCatalogPreferences {
        ExploreCatalogPreferences(hiddenWeeklySources: hiddenSources)
    }

    var availableSourceFilters: [WeeklySourceFilter] {
        let filters = sourceDescriptors.isEmpty ? WeeklySourceFilter.defaultFilters :
            [.all] + sourceDescriptors.sorted { $0.sortOrder < $1.sortOrder }.map(WeeklySourceFilter.init(descriptor:))
        return filters.filter { !hiddenSources.contains($0.rawValue) }
    }

    private var allowedQuerySources: [String]? {
        if !selectedSourceCodes.isEmpty { return selectedSourceCodes.sorted() }
        let codes = sourceDescriptors.isEmpty
            ? WeeklySourceFilter.defaultFilters.compactMap(\.queryValue)
            : sourceDescriptors.map(\.code)
        return sourcePreferences.weeklyQuerySources(availableCodes: codes)
    }

    var filterSummaryTitle: String {
        guard activeFilterCount > 0 else {
            return String.l10n("general.all")
        }
        let filters = String(format: String.l10n("weekly.filter.summary.activeFormat"), activeFilterCount)
        let resultCount = String(format: String.l10n("weekly.filter.summary.resultCountFormat"), total)
        return "\(filters) · \(resultCount)"
    }

    private var activeFilterCount: Int {
        var count = 0
        if !selectedSourceCodes.isEmpty { count += 1 }
        if selectedCoverage != .all { count += 1 }
        if hideArchivedRepos { count += 1 }
        if hideForkRepos { count += 1 }
        if selectedStarsFilter != .all { count += 1 }
        if selectedPushedRecency != .all { count += 1 }
        return count
    }

    var hasActiveFilters: Bool {
        activeFilterCount > 0
    }

    /// 这些筛选后端分页接口暂不支持，必须基于 bulk 全量数据过滤。
    private var usesLocalOnlyFilters: Bool {
        effectiveHistoryPreference != nil ||
        selectedCoverage != .all ||
        hideArchivedRepos ||
        hideForkRepos ||
        selectedStarsFilter != .all ||
        selectedPushedRecency != .all ||
        !quickSearchQuery.isEmpty || licenseFilter.isActive
    }

    /// 语言下拉数据源（含 count，供 `LanguagePickerMenu` 渲染图标 + 名称 + 数量）。
    ///
    /// 不在这里 prepend「全部」哨兵——`LanguagePickerMenu` 内部会自动加在最前，
    /// ViewModel 只关心后端聚合数据本身。
    var languageAggregates: [TrendingLanguageAggregateDTO] {
        languageStore.displayList
    }

    /// 仅用于 `loadLanguagesIfNeeded` 校验当前 selection 是否还在合法集合内。
    /// 避免后端语言列表刷新后落到一个已不存在的 key。
    private var validLanguageKeys: Set<String> {
        // 验证语言是否存在于来源，而不是判断它当前是否有范围内结果。
        var set = Set<String>(languageStore.baseDisplayList.map(\.key))
        set.insert("")  // 「全部」哨兵
        set.insert(TrendingLanguage.otherRawValue)  // 「其他」哨兵（本地过滤，非后端语言）
        return set
    }

    // MARK: - Local cache state

    /// `.local` 模式下持有的当前 source + sort + lang 筛选结果**全量**（未分页切片前）。
    /// 切 source / sort / lang 时只需重排重过滤这个数组再切片，零网络。
    private var filteredLocalItems: [WeeklyFeedItem] = []
    private struct WeeklyLocalFilterResult: Sendable {
        let items: [WeeklyFeedItem]
        let knownDateCount: Int
        let unknownDateCount: Int
        let catalogCount: Int
        let languages: [TrendingLanguageAggregateDTO]?
        let licenseOptions: [String]
    }
    private var pageWindows = RepoCardPageWindows<String>()
    /// 当前可见列表的 repo ID 索引。远端/SQLite 分页只对新页做 O(pageSize) 去重，
    /// 避免每次触底都从累计 items 重建 Set；这是有界内存换滚动时间。
    private var visibleItemIDs: Set<Int64> = []
    /// bulk 缓存的"原始全量"——`filteredLocalItems` 是它的过滤+排序产物。
    private var bulkAllItems: [WeeklyFeedItem] = []
    /// bulk 事实源每次整体替换都会推进；旧派生结果不能跨 revision 命中。
    private var bulkSourceRevision: Int = 0
    private var preparedSnapshots: [WeeklyPreparedSnapshotKey: WeeklyLocalFilterResult] = [:]
    private var preparedSnapshotLRU: [WeeklyPreparedSnapshotKey] = []
    private let localDerivation = ExploreHistoryRequest()
    private var scopeReloadTask: Task<Void, Never>?
    /// 定向测试确认 A-B-A 命中 prepared snapshot 时不重复进入全量筛选。
    private(set) var localDerivationCountForTesting: Int = 0
    /// true 表示当前 `.local` 来自 SQLite 分页查询，而不是内存全量切片。
    private var usesPagedCache = false
    private var nextRemotePage: Int?
    private var pagedCacheVersion: PagedCacheVersion?

    private struct PagedCacheVersion: Equatable {
        let etag: String?
        let generatedAt: String?
        let fetchedAtWithoutServerVersion: Date?

        init(_ snapshot: WeeklyBulkPageSnapshot) {
            etag = snapshot.etag
            generatedAt = snapshot.generatedAt
            fetchedAtWithoutServerVersion = etag == nil && generatedAt == nil ? snapshot.lastFetchedAt : nil
        }
    }
    /// 上次 bulk 拉取的客户端时间戳（用于判 6h TTL）。
    private(set) var lastBulkFetchedAt: Date?

    // MARK: - Dependencies

    private let api: any WeeklyFeedPageLoading
    /// 把 total 推到外部 sidebar 计数徽章 / detail pane 路由的共享状态。
    /// 解耦 sidebar 与列表 ViewModel：sidebar 不直接持有 ViewModel，避免双向依赖。
    private let selectionService: WeeklySelectionService?
    private let languageStore: WeeklyLanguageStore
    private let bulkRepository: any WeeklyBulkRepositoryProtocol

    /// 标记当前 in-flight 请求的代次；切换筛选 / reload 时 bump，
    /// 旧请求即便回来也会因为代次不匹配而被丢弃,避免顺序错乱。
    private var generation: Int = 0

    /// Weekly 本地派生的完整查询身份。recencyDay 防止“最近 N 天”的快照跨日期复用。
    private struct WeeklyPreparedSnapshotKey: Hashable, Sendable {
        let sourceCodes: Set<String>
        let coverage: String
        let hideArchived: Bool
        let hideForks: Bool
        let stars: Int
        let pushedRecency: Int
        let recencyDay: Int
        let language: String
        let sort: String
        let sourceRevision: Int
        /// 「其他」分类的排除集合（排序拼接）；非「其他」时为空串。
        let interestedLanguages: String
        let searchQuery: String
        let licenseFilter: RepoLicenseFilter
        let hiddenSources: Set<String>
        let historyScope: String
        let historyDay: Date?
        let historyTimeZone: String?
    }

    init(
        api: any WeeklyFeedPageLoading,
        selectionService: WeeklySelectionService? = nil,
        languageStore: WeeklyLanguageStore,
        bulkRepository: any WeeklyBulkRepositoryProtocol,
        hiddenSources: Set<String> = [],
        historyPreference: ExploreHistoryPreference? = nil
    ) {
        self.api = api
        self.selectionService = selectionService
        self.languageStore = languageStore
        self.bulkRepository = bulkRepository
        self.hiddenSources = hiddenSources
        self.historyPreference = historyPreference
    }

    // MARK: - Public

    /// 父容器复用模型时也要在入场加载前同步偏好；离开周刊期间的设置变化没有 onChange 接收者。
    func loadForPresentation(
        hiddenSources: Set<String>,
        historyPreference: ExploreHistoryPreference? = nil
    ) async {
        let historyChanged = updateHistoryPreference(to: historyPreference)
        let sourcesChanged = updateHiddenSources(to: hiddenSources)
        if historyChanged || sourcesChanged {
            if usesPagedCache {
                await reloadCachedPage(bumpRevision: true, reportUnavailable: historyChanged)
                return
            }
            if bulkSourceRevision != 0 {
                await applyFiltersLocally(bumpRevision: true, showSkeletonOnMiss: true)
                return
            }
            if historyChanged, publishedPresentationQuery != nil || hasResolvedFirstPage {
                // 离开页面期间改范围，回到已经使用过的目录也只尝试本机数据。
                await reloadCachedPage(bumpRevision: true, reportUnavailable: true)
                return
            }
        }
        // 首次挂载只走一条 cache-first 路径；不能额外发一个 scope 导致的 bulk 请求。
        await loadInitialIfNeeded()
    }

    /// 本机范围变化必须整体重建查询；旧 SQLite 页与内存派生快照不能冒充新条件。
    func changeHistoryPreference(to preference: ExploreHistoryPreference?) {
        guard updateHistoryPreference(to: preference) else { return }
        let requestedGeneration = generation
        isLoading = true
        // 已排队但尚未启动的旧范围不能启动另一次读库或篡改 loading。
        scopeReloadTask = Task { [weak self] in
            guard let self, !Task.isCancelled, requestedGeneration == generation else { return }
            if !usesPagedCache, bulkSourceRevision != 0 {
                await applyFiltersLocally(bumpRevision: true, showSkeletonOnMiss: true)
            } else {
                // 只改显示范围不能隐式触发联网；无完整本地快照时可显式刷新。
                await reloadCachedPage(bumpRevision: true, reportUnavailable: true)
            }
        }
    }

    /// 跨日、改时区或系统时钟变化时只重建受历史范围约束的查询，不影响不限模式。
    func refreshHistoryBoundaries() async {
        guard effectiveHistoryPreference != nil else { return }
        if !usesPagedCache, bulkSourceRevision != 0 {
            await applyFiltersLocally(bumpRevision: true, showSkeletonOnMiss: true)
        } else {
            await reloadCachedPage(bumpRevision: true, reportUnavailable: true)
        }
    }

    private func updateHistoryPreference(to preference: ExploreHistoryPreference?) -> Bool {
        guard preference != historyPreference else { return false }
        historyPreference = preference
        _ = bumpGeneration()
        scopeReloadTask?.cancel()
        localDerivation.begin()
        // 保留已发布的列表和摘要直到新快照就绪；失效旧页，不把加载伪装成 0。
        cacheWarning = nil
        loadError = nil
        isLoading = false
        isLoadingMore = false
        return true
    }

    /// 首次进入页面调用；如果已有数据就跳过，避免重新进入时把缓存丢掉。
    ///
    /// R-06.4 SWR 入场流程：
    /// 1. 先读 SQLite 缓存；命中 → 立即上屏切到 `.local`；
    /// 2. 命中 + TTL 内 → 不发任何请求；命中 + TTL 过期 → 后台静默 bulkSync；
    /// 3. 未命中 → fallback 走老分页 fetchRepos(page=1) 200ms 出图，并在后台 bulkSync 落盘。
    func loadInitialIfNeeded() async {
        guard (items.isEmpty || !hasPublishedCurrentQuery), !isLoading else { return }
        // 创建 ViewModel 后首帧就会渲染 content；先进入 loading，避免远端周刊未返回前闪出空态。
        let myGen = generation
        let requestedQuery = presentationQuery
        let limit = pageWindows[requestedQuery]
        isLoading = true
        // 旧首屏查询不得清掉切换许可证后新一轮查询的 loading 状态。
        defer {
            if myGen == generation {
                isLoading = false
                if !Task.isCancelled { hasResolvedFirstPage = true }
            }
        }

        // Step 1: 尝试从本地缓存读
        if let cached = await bulkRepository.cachedPage(query: makeCacheQuery(page: 1, pageSize: limit)) {
            guard myGen == generation, requestedQuery == presentationQuery, !Task.isCancelled else { return }
            applyPagedCacheSnapshot(cached, page: limit / Self.localPageSize, appending: false, bumpRevision: false)
            // Step 2: TTL 判断
            if isCacheFresh(at: cached.lastFetchedAt) {
                return  // 6h 内，零网络上屏
            }
            // 缓存过期 → 后台静默刷新（不阻塞）
            Task { await self.silentBulkSync() }
            return
        }

        guard myGen == generation, requestedQuery == presentationQuery, !Task.isCancelled else { return }
        if effectiveHistoryPreference != nil {
            await reload()
            return
        }
        // 远端老分页不支持 license；不能把未过滤第一页当作筛选结果。
        if licenseFilter.isActive {
            await reload()
            return
        }
        // Step 3: 缓存未命中 → 老分页拉第一页立刻上屏 + 后台 bulkSync 落盘
        await loadRemotePage()
        Task { await self.silentBulkSync() }
    }

    func loadLanguagesIfNeeded() async {
        await languageStore.reloadIfNeeded()
        if !selectedLanguage.isEmpty, !validLanguageKeys.contains(selectedLanguage) {
            selectedLanguage = ""
            await reload()
        }
    }

    /// 主动刷新：toolbar 刷新按钮 / pull-to-refresh 走这里。
    ///
    /// R-06.4：永远走 bulkSync（forceNetwork 语义），完成后切到 `.local`；网络失败时
    /// fallback 到原分页 API（与旧版本保持一致的"刷新失败也能用"语义）。
    func reload() async {
        let myGen = bumpGeneration()
        isLoading = true
        isLoadingMore = false
        loadError = nil
        cacheWarning = nil
        defer {
            if myGen == generation {
                isLoading = false
                if !Task.isCancelled { hasResolvedFirstPage = true }
            }
        }

        do {
            let fetchResult = try await bulkRepository.fetchBulk()
            guard myGen == generation else { return }
            let bulk = fetchResult.bulk
            let lastFetchedAt: Date
            if case .cachedFallback = fetchResult.source {
                // 缓存回退不能把刷新时间推成「现在」，否则 TTL 会假新鲜。
                lastFetchedAt = await bulkRepository.lastRefreshedAt()
                    ?? lastBulkFetchedAt
                    ?? Date()
            } else {
                lastFetchedAt = Date()
            }
            let snapshot = WeeklyBulkCachedSnapshot(
                sources: bulk.sources,
                items: bulk.items,
                languages: bulk.languages,
                etag: bulk.etag,
                lastFetchedAt: lastFetchedAt,
                generatedAt: bulk.generatedAt,
                total: bulk.total
            )
            guard myGen == generation, !Task.isCancelled else { return }
            await applyLocalSnapshot(snapshot, bumpRevision: true)
            guard myGen == generation, !Task.isCancelled else { return }
            if case .cachedFallback = fetchResult.source {
                // applyLocalSnapshot 会清 cacheWarning；成功应用缓存后再挂横条。
                cacheWarning = Self.cacheFallbackWarning(fetchResult.fallbackErrorDescription)
            }
        } catch {
            guard myGen == generation else { return }
            let friendly = UserFacingError.map(
                error,
                operation: String.l10n("diagnostics.operation.loadWeekly"),
                service: "Weekly"
            )
            if publishedPresentationQuery == presentationQuery, !items.isEmpty {
                cacheWarning = Self.cacheFallbackWarning(friendly.message)
                return
            }
            if usesLocalOnlyFilters {
                if items.isEmpty {
                    UserFacingError.map(error, operation: "weekly.reloadBulkForFilters", service: "Weekly",
                        impact: .blocked, summary: .contentUnavailable)
                        .record(category: "network", operation: "weekly.reloadBulkForFilters", service: "weekly")
                }
                if items.isEmpty {
                    loadError = friendly.message
                    total = 0
                    hasMore = false
                } else {
                    // 本地筛选依赖 bulk；失败时保留缓存列表并提示横条。
                    loadError = nil
                    cacheWarning = Self.cacheFallbackWarning(friendly.message)
                }
                friendly.record(category: "network", operation: "weekly.reloadBulkForFilters", service: "weekly")
                return
            }
            // bulk 彻底失败（无缓存可回退）→ 退到分页 API；若分页也失败且仍有列表，横条提示。
            AppLog.network.warning("Weekly reload bulkSync failed, falling back to paginated API: \(error.localizedDescription, privacy: .public)")
            await loadRemotePage()
            guard myGen == generation else { return }
            if !items.isEmpty, loadError != nil {
                cacheWarning = Self.cacheFallbackWarning(loadError)
                loadError = nil
            } else if items.isEmpty {
                loadError = loadError ?? friendly.message
            }
        }
    }

    /// 滚到底部触发的"加载下一页"。
    ///
    /// `.local`：纯本地切片增长（瞬时）；`.remote`：保持旧分页行为。
    func loadMoreIfNeeded() async {
        guard hasMore, !isLoading, !isLoadingMore,
              publishedPresentationQuery == presentationQuery else { return }
        appendFailed = false

        if dataSource == .local {
            if usesPagedCache {
                await loadNextCachedPage()
            } else {
                advanceLocalPage()
            }
            return
        }

        guard let nextPage = nextRemotePage else { return }
        let myGen = generation
        let sourceRevision = pageSourceRevision
        isLoadingMore = true
        defer {
            if myGen == generation, sourceRevision == pageSourceRevision {
                isLoadingMore = false
            }
        }

        do {
            let result = try await api.fetchRepos(
                query: WeeklyFeedQuery(
                    language: selectedLanguage.isEmpty ? nil : selectedLanguage,
                    sort: selectedSort,
                    page: nextPage,
                    pageSize: Self.localPageSize,
                    allowedSources: allowedQuerySources
                )
            )
            guard isCurrentAppend(generation: myGen, sourceRevision: sourceRevision) else { return }
            // 同 id 项目可能因为后端排序变动并发出现重复；复用增量索引去重，
            // 不为每个远端页重新扫描完整历史前缀。
            appendUniqueVisibleItems(result.items)
            page = result.page
            nextRemotePage = result.nextPage
            pageWindows.remember(page * Self.localPageSize, for: presentationQuery)
            total = result.total
            hasMore = result.hasMore
            if selectedSourceCodes.isEmpty, selectedLanguage.isEmpty {
                selectionService?.applyTotal(result.total)
            }
        } catch {
            guard isCurrentAppend(generation: myGen, sourceRevision: sourceRevision) else { return }
            let friendly = UserFacingError.map(
                error,
                operation: String.l10n("diagnostics.operation.loadWeekly"),
                service: "Weekly"
            )
            appendFailed = true
            friendly.record(category: "network", operation: "weekly.loadMore", service: "weekly")
            // 当前页仍可用，重试从同一个 page 开始。
        }
    }

    private func isCurrentAppend(generation: Int, sourceRevision: Int) -> Bool {
        !Task.isCancelled && generation == self.generation && sourceRevision == pageSourceRevision
            && publishedPresentationQuery == presentationQuery
    }

    func isSourceSelected(_ option: WeeklySourceFilter) -> Bool {
        option.queryValue.map { selectedSourceCodes.contains($0) } ?? selectedSourceCodes.isEmpty
    }

    func toggleSource(_ option: WeeklySourceFilter) {
        if let code = option.queryValue {
            guard !hiddenSources.contains(code) else { return }
            if selectedSourceCodes.remove(code) == nil {
                selectedSourceCodes.insert(code)
            }
        } else {
            guard !selectedSourceCodes.isEmpty else { return }
            selectedSourceCodes.removeAll()
        }
        reapplyFilters()
    }

    /// 偏好变化立即废弃在途页与旧派生身份；菜单重置不能绕过这层长期约束。
    func changeHiddenSources(to sources: Set<String>) {
        guard updateHiddenSources(to: sources) else { return }
        reapplyFilters()
    }

    /// 只失效旧结果，由调用者选择等待入场加载或响应实时变更，避免同时启动两条加载链路。
    private func updateHiddenSources(to sources: Set<String>) -> Bool {
        guard sources != hiddenSources else { return false }
        hiddenSources = sources
        selectedSourceCodes.subtract(sources)
        _ = bumpGeneration()
        localDerivation.begin()
        replaceVisibleItems(with: [])
        total = 0
        hasMore = false
        // 旧派生任务可能正在显示骨架；回切到已准备的快照不会再走 miss 的收尾，
        // 因此要同步结束旧 loading，避免新列表已发布却仍禁用刷新和分页。
        isLoading = false
        isLoadingMore = false
        return true
    }

    func changeCoverage(to newValue: WeeklySourceCoverageFilter) {
        guard newValue != selectedCoverage else { return }
        selectedCoverage = newValue
        reapplyFilters()
    }

    func changeHideArchivedRepos(to newValue: Bool) {
        guard newValue != hideArchivedRepos else { return }
        hideArchivedRepos = newValue
        reapplyFilters()
    }

    func changeHideForkRepos(to newValue: Bool) {
        guard newValue != hideForkRepos else { return }
        hideForkRepos = newValue
        reapplyFilters()
    }

    func changeStarsFilter(to newValue: WeeklyStarsFilter) {
        guard newValue != selectedStarsFilter else { return }
        selectedStarsFilter = newValue
        reapplyFilters()
    }

    func changePushedRecency(to newValue: WeeklyPushedRecencyFilter) {
        guard newValue != selectedPushedRecency else { return }
        selectedPushedRecency = newValue
        reapplyFilters()
    }

    /// 把 Weekly 筛选菜单内的条件恢复到默认值。
    ///
    /// 只重置当前菜单暴露的筛选项，不动排序和语言偏好：排序是相邻的独立控件，
    /// 语言来自 Sidebar/全局列表偏好，混在这里重置会让用户难以预期。
    func resetFilters() {
        guard hasActiveFilters else { return }
        selectedSourceCodes.removeAll()
        selectedCoverage = .all
        hideArchivedRepos = false
        hideForkRepos = false
        selectedStarsFilter = .all
        selectedPushedRecency = .all
        reapplyFilters()
    }

    func changeSort(to newValue: WeeklyFeedSort) {
        guard newValue != selectedSort else { return }
        selectedSort = newValue
        reapplyFilters()
    }

    func changeLanguage(to newValue: String) {
        guard newValue != selectedLanguage else { return }
        selectedLanguage = newValue
        reapplyFilters()
    }

    func changeQuickSearchQuery(to newValue: String) {
        let normalized = QuickSearchTextMatcher.normalized(newValue)
        guard normalized != quickSearchQuery else { return }
        quickSearchQuery = normalized
        reapplyFilters()
    }

    /// 立即废弃旧身份；无完整缓存时只走 bulk，不扫描远端分页寻找匹配项。
    func changeLicenseFilter(to filter: RepoLicenseFilter) {
        guard filter != licenseFilter else { return }
        licenseFilter = filter
        _ = bumpGeneration()
        if lastBulkFetchedAt == nil && bulkAllItems.isEmpty {
            // 已显示的远端页未按许可证过滤，不能在 bulk 获取失败后冒充新条件的缓存。
            replaceVisibleItems(with: [])
            total = 0
            hasMore = false
            // 重新进入首屏路径先查 SQLite；命中有效缓存时不因许可证变化强制联网。
            isLoading = false
            Task { await loadInitialIfNeeded() }
        } else {
            reapplyFilters()
        }
    }

    private func reapplyFilters() {
        if dataSource == .local {
            if usesPagedCache {
                Task { await reloadCachedPage(bumpRevision: true) }
            } else {
                Task {
                    await applyFiltersLocally(
                        bumpRevision: true,
                        showSkeletonOnMiss: true
                    )
                }
            }
        } else {
            Task { await reload() }
        }
    }

    /// 给非 SwiftUI 调用方保留的统一预取判断；列表本身使用 `automaticListPagination`。
    func shouldTriggerLoadMore(at index: Int) -> Bool {
        !isLoading && !isLoadingMore && ListPaginationPolicy.shouldPrefetch(
            appearingIndex: index,
            itemCount: items.count,
            hasMore: hasMore
        )
    }

    // MARK: - Private: SWR

    /// 静默刷新：bulk 拉新 + 整批替换 + 切到 .local。失败时只记日志不打扰 UI。
    private func silentBulkSync() async {
        let myGen = generation
        do {
            let fetchResult = try await bulkRepository.fetchBulk()
            guard myGen == generation else { return }
            // 静默路径：缓存回退只记日志，不弹横条（用户没点刷新）。
            if case .cachedFallback = fetchResult.source {
                AppLog.network.warning(
                    "Weekly silent bulkSync cachedFallback: \(fetchResult.fallbackErrorDescription ?? "", privacy: .public)"
                )
                return
            }
            let bulk = fetchResult.bulk
            let snapshot = WeeklyBulkCachedSnapshot(
                sources: bulk.sources,
                items: bulk.items,
                languages: bulk.languages,
                etag: bulk.etag,
                lastFetchedAt: Date(),
                generatedAt: bulk.generatedAt,
                total: bulk.total
            )
            await applyLocalSnapshot(snapshot, bumpRevision: true)
        } catch {
            AppLog.network.warning("Weekly silent bulkSync failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 远端分页 fallback：用于缓存未命中入场 / bulk 失败 fallback。
    /// 远端首页发布后切回 `.remote`，供后续游标分页使用。
    private func loadRemotePage() async {
        let myGen = generation  // 由调用方先 bumpGeneration（loadInitialIfNeeded 不需 bump）
        let requestedQuery = presentationQuery
        loadError = nil

        // 空白名单不能发送空 source：后端会将其解释为全量，导致关闭的来源重新出现。
        if allowedQuerySources?.isEmpty == true {
            replaceVisibleItems(with: [])
            total = 0
            hasMore = false
            selectionService?.applyTotal(0)
            publishedPresentationQuery = presentationQuery
            return
        }
        do {
            let result = try await api.fetchRepos(
                query: WeeklyFeedQuery(
                    language: selectedLanguage.isEmpty ? nil : selectedLanguage,
                    sort: selectedSort,
                    page: 1,
                    pageSize: Self.localPageSize,
                    allowedSources: allowedQuerySources
                )
            )
            guard myGen == generation, requestedQuery == presentationQuery, !Task.isCancelled else { return }
            dataSource = .remote
            pageSourceRevision &+= 1
            appendFailed = false
            isLoadingMore = false
            replaceVisibleItems(with: result.items)
            total = result.total
            page = result.page
            nextRemotePage = result.nextPage
            hasMore = result.hasMore
            itemsRevision += 1
            publishedPresentationQuery = presentationQuery
            loadError = nil
            cacheWarning = nil
            if selectedSourceCodes.isEmpty, selectedLanguage.isEmpty {
                selectionService?.applyTotal(result.total)
            }
        } catch {
            guard myGen == generation, requestedQuery == presentationQuery, !Task.isCancelled else { return }
            let friendly = UserFacingError.map(
                error,
                operation: String.l10n("diagnostics.operation.loadWeekly"),
                service: "Weekly"
            )
            loadError = friendly.message
            if items.isEmpty {
                total = 0
                hasMore = false
            }
            UserFacingError.map(error, operation: "weekly.loadRemotePage", service: "Weekly",
                impact: items.isEmpty ? .blocked : .none, summary: .contentUnavailable)
                .record(category: "network", operation: "weekly.loadRemotePage", service: "weekly")
        }
    }

    /// 把 bulk 缓存 snapshot 应用到当前状态，切到 `.local` 并应用全部筛选。
    /// `bumpRevision` 让已挂载列表在刷新后补载当前首屏的辅助信息。
    private func applyLocalSnapshot(
        _ snapshot: WeeklyBulkCachedSnapshot,
        bumpRevision: Bool
    ) async {
        bulkAllItems = snapshot.items
        bulkSourceRevision &+= 1
        clearPreparedSnapshots()
        sourceDescriptors = snapshot.sources
        lastBulkFetchedAt = snapshot.lastFetchedAt
        // 手动 / 静默刷新保留当前卡片，等新快照准备好后静默替换；首次进入本来就是空列表。
        await applyFiltersLocally(
            bumpRevision: bumpRevision,
            showSkeletonOnMiss: false
        )
        recordDiagnosticSnapshot(phase: "bulkCacheApplied", cachedCount: snapshot.items.count)
    }

    private func applyPagedCacheSnapshot(
        _ snapshot: WeeklyBulkPageSnapshot,
        page: Int,
        appending: Bool,
        bumpRevision: Bool
    ) {
        lastBulkFetchedAt = snapshot.lastFetchedAt
        licenseOptions = snapshot.licenseOptions
        sourceDescriptors = snapshot.sources
        dataSource = .local
        usesPagedCache = true
        loadError = nil
        self.page = page
        total = snapshot.filteredTotal
        hasMore = page * Self.localPageSize < snapshot.filteredTotal
        historyKnownCount = snapshot.knownDateCount
        historyUnknownCount = snapshot.unknownDateCount
        languageStore.applyHistoryScope(snapshot.scopedLanguageAggregates)
        if appending {
            appendUniqueVisibleItems(snapshot.items)
            pageWindows.remember(page * Self.localPageSize, for: presentationQuery)
        } else {
            pagedCacheVersion = PagedCacheVersion(snapshot)
            cacheWarning = nil
            pageSourceRevision &+= 1
            isLoadingMore = false
            appendFailed = false
            replaceVisibleItems(with: snapshot.items)
            publishedPresentationQuery = presentationQuery
        }
        if bumpRevision {
            itemsRevision += 1
        }
        selectionService?.applyTotal(snapshot.catalogTotal)
        recordDiagnosticSnapshot(phase: "pagedCacheApplied", cachedCount: snapshot.catalogTotal)
    }

    /// 导出筛选前后数量与缓存年龄，不保存来源名称、查询词或仓库正文。
    private func recordDiagnosticSnapshot(phase: String, cachedCount: Int) {
        var fields: [String: DiagnosticValue] = [
            "cachedCount": .integer(cachedCount), "totalCount": .integer(total),
            "displayedCount": .integer(items.count), "hasNextPage": .boolean(hasMore),
            "hideArchived": .boolean(hideArchivedRepos), "hideForks": .boolean(hideForkRepos)
        ]
        if let lastBulkFetchedAt {
            fields["cacheAgeSeconds"] = .decimal(max(0, Date().timeIntervalSince(lastBulkFetchedAt)))
        }
        if let historyKnownCount {
            fields["historyKnownCount"] = .integer(historyKnownCount)
        }
        if let historyUnknownCount {
            fields["historyUnknownCount"] = .integer(historyUnknownCount)
        }
        DiagnosticContext.current?.capture(DiagnosticEvent(
            level: .info, category: "weekly", operation: "presentation", message: "Weekly list state",
            phase: phase, fields: fields))
    }

    private func reloadCachedPage(bumpRevision: Bool, reportUnavailable: Bool = false) async {
        let myGen = bumpGeneration()
        let requestedQuery = presentationQuery
        let limit = pageWindows[requestedQuery]
        isLoading = true
        isLoadingMore = false
        defer {
            if myGen == generation {
                isLoading = false
            }
        }
        let snapshot = await bulkRepository.cachedPage(query: makeCacheQuery(page: 1, pageSize: limit))
        guard myGen == generation, requestedQuery == presentationQuery, !Task.isCancelled else { return }
        guard let snapshot else {
            if reportUnavailable {
                hasResolvedFirstPage = true
                let message = String.l10n("error.loadFailed")
                if items.isEmpty { loadError = message } else { cacheWarning = Self.cacheFallbackWarning(message) }
            }
            return
        }
        applyPagedCacheSnapshot(snapshot, page: limit / Self.localPageSize, appending: false, bumpRevision: bumpRevision)
    }

    private func loadNextCachedPage() async {
        let myGen = generation
        let sourceRevision = pageSourceRevision
        isLoadingMore = true
        defer {
            if myGen == generation, sourceRevision == pageSourceRevision {
                isLoadingMore = false
            }
        }
        let nextPage = page + 1
        let cached = await bulkRepository.cachedPage(query: makeCacheQuery(page: nextPage))
        guard isCurrentAppend(generation: myGen, sourceRevision: sourceRevision) else { return }
        guard let snapshot = cached else {
            appendFailed = true
            return
        }
        if pagedCacheVersion != PagedCacheVersion(snapshot) {
            // SQLite 可能先于 bulk 派生更新。新版本的 OFFSET 不能与旧版本的前缀拼接。
            let query = makeCacheQuery(page: 1, pageSize: page * Self.localPageSize)
            let refreshed = await bulkRepository.cachedPage(query: query)
            guard isCurrentAppend(generation: myGen, sourceRevision: sourceRevision) else { return }
            guard let refreshed else {
                appendFailed = true
                return
            }
            applyPagedCacheSnapshot(refreshed, page: page, appending: false, bumpRevision: true)
            return
        }
        applyPagedCacheSnapshot(snapshot, page: nextPage, appending: true, bumpRevision: false)
    }

    /// 在 `bulkAllItems` 基础上后台完成全量过滤与排序；MainActor 只发布首屏切片。
    ///
    /// 命中 prepared snapshot 时同步发布；miss 时取消上一派生任务，并在 await 后复核
    /// 完整查询身份与代次，快速切换筛选不会让旧结果覆盖新选择。
    private func applyFiltersLocally(
        bumpRevision: Bool,
        showSkeletonOnMiss: Bool
    ) async {
        let token = localDerivation.begin()
        let now = Date()
        let timeZone = TimeZone.current
        let key = makePreparedSnapshotKey(now: now, timeZone: timeZone)
        if let filtered = preparedSnapshot(for: key) {
            publishPreparedLocalSnapshot(filtered, bumpRevision: bumpRevision)
            if showSkeletonOnMiss { isLoading = false }
            return
        }

        if showSkeletonOnMiss { isLoading = true }
        defer {
            if showSkeletonOnMiss, localDerivation.owns(token) { isLoading = false }
        }

        // 同一参考日与来源修订用于列表和目录摘要；主 actor 不遍历 bulk。
        let source = bulkAllItems
        let preference = effectiveHistoryPreference
        let hidden = hiddenSources
        let sourceCodes = selectedSourceCodes
        let coverageFilter = selectedCoverage
        let hideArchived = hideArchivedRepos
        let hideForks = hideForkRepos
        let starsFilter = selectedStarsFilter
        let pushedRecency = selectedPushedRecency
        let language = selectedLanguage
        let interestedLanguages = Set(self.interestedLanguages.map { $0.lowercased() })
        let searchQuery = quickSearchQuery
        let license = licenseFilter
        let preferences = sourcePreferences
        let sort = selectedSort
        let labels = languageStore.baseDisplayList
        localDerivationCountForTesting &+= 1
        guard let result = await localDerivation.derive(for: token, {
            let history = preference.map {
                ExploreHistoryScope.filterWeeklyItems(source, preference: $0, hiddenSources: hidden,
                                                      selectedSources: sourceCodes, now: now, timeZone: timeZone)
            }
            let filtered = Self.deriveLocalItems(
                source: history.map { $0.matching + $0.unknownDate } ?? source,
                sourceCodes: sourceCodes,
                coverageFilter: coverageFilter,
                hideArchived: hideArchived,
                hideForks: hideForks,
                starsFilter: starsFilter,
                pushedRecency: pushedRecency,
                language: language,
                interestedLanguages: interestedLanguages,
                searchQuery: searchQuery,
                licenseFilter: license,
                sourcePreferences: preferences,
                sort: sort,
                now: now
            )
            var items = filtered
            var knownCount = 0
            var unknownCount = 0
            var languages: [TrendingLanguageAggregateDTO]?
            let catalogCount: Int
            if let preference, let history {
                let knownIDs = Set(history.matching.map(\.id))
                let (known, unknown) = filtered.reduce(into: ([WeeklyFeedItem](), [WeeklyFeedItem]())) { groups, item in
                    if knownIDs.contains(item.id) { groups.0.append(item) } else { groups.1.append(item) }
                }
                items = known.isEmpty ? unknown : known
                knownCount = known.count
                unknownCount = unknown.count
                // 中栏来源筛选不影响侧栏；没有临时来源筛选时复用已算好的范围。
                let catalog = sourceCodes.isEmpty ? history : ExploreHistoryScope.filterWeeklyItems(
                    source, preference: preference, hiddenSources: hidden, now: now, timeZone: timeZone
                )
                catalogCount = catalog.visibleCount
                languages = Self.languageHistoryAggregates(items: catalog.visible, baseList: labels)
            } else {
                catalogCount = source.lazy.filter(preferences.includesWeeklyItem).count
            }
            return WeeklyLocalFilterResult(items: items, knownDateCount: knownCount, unknownDateCount: unknownCount,
                                           catalogCount: catalogCount, languages: languages,
                                           licenseOptions: RepoLicenseFilter.options(source.map { $0.card.licenseSpdx }))
        }), key == makePreparedSnapshotKey() else { return }
        storePreparedSnapshot(result, for: key)
        publishPreparedLocalSnapshot(result, bumpRevision: bumpRevision)
    }

    private func publishPreparedLocalSnapshot(
        _ result: WeeklyLocalFilterResult,
        bumpRevision: Bool
    ) {
        // 在提交时一起切换分页来源。已经在路上的旧远端或 SQLite 页立即失效。
        pageSourceRevision &+= 1
        dataSource = .local
        usesPagedCache = false
        isLoadingMore = false
        appendFailed = false
        loadError = nil
        cacheWarning = nil
        filteredLocalItems = result.items
        total = result.items.count
        historyKnownCount = effectiveHistoryPreference == nil ? nil : result.knownDateCount
        historyUnknownCount = effectiveHistoryPreference == nil ? nil : result.unknownDateCount
        let query = presentationQuery
        let pageCount = max(1, (total + Self.localPageSize - 1) / Self.localPageSize)
        page = min(pageWindows[query] / Self.localPageSize, pageCount)
        publishedPresentationQuery = query
        let pageSize = Self.localPageSize
        let slice = Array(result.items.prefix(page * pageSize))
        replaceVisibleItems(with: slice)
        hasMore = result.items.count > slice.count
        if bumpRevision {
            itemsRevision += 1
        }
        // 首屏、查询命中数与目录摘要从同一份完成的快照提交。
        selectionService?.applyTotal(result.catalogCount)
        languageStore.applyHistoryScope(result.languages)
        licenseOptions = result.licenseOptions
    }

    private nonisolated static func languageHistoryAggregates(
        items: [WeeklyFeedItem], baseList: [TrendingLanguageAggregateDTO]
    ) -> [TrendingLanguageAggregateDTO] {
        let counts = items.reduce(into: [String: Int]()) { $0[$1.language ?? "", default: 0] += 1 }
        let labels = Dictionary(baseList.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        return counts.map { key, count in
            TrendingLanguageAggregateDTO(
                key: key,
                label: labels[key] ?? (key.isEmpty ? "Uncategorized" : key),
                count: count
            )
        }
        .filter { $0.count > 0 }
        .sorted { lhs, rhs in
            if lhs.key.isEmpty != rhs.key.isEmpty {
                return lhs.key.isEmpty
            }
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
        }
    }

    private func makePreparedSnapshotKey(now: Date = Date(), timeZone: TimeZone = .current) -> WeeklyPreparedSnapshotKey {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let historyScope = effectiveHistoryPreference
        let recencyDay = selectedPushedRecency == .all
            ? 0
            : Int(now.timeIntervalSince1970 / 86_400)
        // 「其他」分类的过滤结果依赖感兴趣语言，快照 key 必须纳入，否则改设置后命中脏快照。
        let interestedKey = selectedLanguage == TrendingLanguage.otherRawValue
            ? interestedLanguages.map { $0.lowercased() }.sorted().joined(separator: ",")
            : ""
        return WeeklyPreparedSnapshotKey(
            sourceCodes: selectedSourceCodes,
            coverage: selectedCoverage.rawValue,
            hideArchived: hideArchivedRepos,
            hideForks: hideForkRepos,
            stars: selectedStarsFilter.rawValue,
            pushedRecency: selectedPushedRecency.rawValue,
            recencyDay: recencyDay,
            language: selectedLanguage.lowercased(),
            sort: selectedSort.rawValue,
            sourceRevision: bulkSourceRevision,
            interestedLanguages: interestedKey,
            searchQuery: quickSearchQuery,
            licenseFilter: licenseFilter,
            hiddenSources: hiddenSources,
            historyScope: historyScope?.identity ?? "off",
            historyDay: historyScope.map { _ in calendar.startOfDay(for: now) },
            historyTimeZone: historyScope.map { _ in timeZone.identifier }
        )
    }

    private func preparedSnapshot(for key: WeeklyPreparedSnapshotKey) -> WeeklyLocalFilterResult? {
        guard let snapshot = preparedSnapshots[key] else { return nil }
        preparedSnapshotLRU.removeAll { $0 == key }
        preparedSnapshotLRU.append(key)
        return snapshot
    }

    private func storePreparedSnapshot(
        _ snapshot: WeeklyLocalFilterResult,
        for key: WeeklyPreparedSnapshotKey
    ) {
        preparedSnapshots[key] = snapshot
        preparedSnapshotLRU.removeAll { $0 == key }
        preparedSnapshotLRU.append(key)
        while preparedSnapshotLRU.count > Self.preparedSnapshotCapacity {
            let evicted = preparedSnapshotLRU.removeFirst()
            preparedSnapshots.removeValue(forKey: evicted)
        }
    }

    private func clearPreparedSnapshots() {
        localDerivation.begin()
        preparedSnapshots.removeAll(keepingCapacity: true)
        preparedSnapshotLRU.removeAll(keepingCapacity: true)
    }

    private nonisolated static func deriveLocalItems(
        source: [WeeklyFeedItem],
        sourceCodes: Set<String>,
        coverageFilter: WeeklySourceCoverageFilter,
        hideArchived: Bool,
        hideForks: Bool,
        starsFilter: WeeklyStarsFilter,
        pushedRecency: WeeklyPushedRecencyFilter,
        language: String,
        interestedLanguages: Set<String>,
        searchQuery: String,
        licenseFilter: RepoLicenseFilter,
        sourcePreferences: ExploreCatalogPreferences,
        sort: WeeklyFeedSort,
        now: Date
    ) -> [WeeklyFeedItem] {
        var filtered: [WeeklyFeedItem] = []
        filtered.reserveCapacity(source.count)

        for (index, item) in source.enumerated() {
            if index.isMultiple(of: 64), Task.isCancelled { return [] }
            guard sourcePreferences.includesWeeklyItem(item),
                  sourceCodes.isEmpty || item.sourceTypes.contains(where: { sourceCodes.contains($0.rawValue) }),
                  coverageFilter.matches(item),
                  licenseFilter.matches(item.card.licenseSpdx) else { continue }
            if hideArchived, item.card.isArchived { continue }
            if hideForks, item.card.isFork { continue }
            guard starsFilter.matches(item), pushedRecency.matches(item, now: now) else { continue }
            if !language.isEmpty {
                if language == TrendingLanguage.uncategorizedKey {
                    guard (item.language ?? "").isEmpty else { continue }
                } else if language == TrendingLanguage.otherRawValue {
                    // 「其他」= 语言非空且不在「感兴趣语言」里。
                    guard let lang = item.language, !lang.isEmpty,
                          !interestedLanguages.contains(lang.lowercased()) else { continue }
                } else {
                    guard item.language?.caseInsensitiveCompare(language) == .orderedSame else { continue }
                }
            }
            guard QuickSearchTextMatcher.matches(
                searchQuery,
                candidates: [
                    item.fullName,
                    item.description,
                    item.language,
                    item.card.topics.joined(separator: " ")
                ]
            ) else { continue }
            filtered.append(item)
        }
        guard !Task.isCancelled else { return [] }
        filtered.sort(by: makeLocalSorter(sort))
        return filtered
    }

    private func advanceLocalPage() {
        let nextPage = page + 1
        let pageSize = Self.localPageSize
        let upper = min(nextPage * pageSize, filteredLocalItems.count)
        let previousCount = items.count
        if upper > previousCount {
            let nextItems = filteredLocalItems[previousCount..<upper]
            items.append(contentsOf: nextItems)
            visibleItemIDs.formUnion(nextItems.map(\.id))
        }
        page = nextPage
        pageWindows.remember(page * pageSize, for: presentationQuery)
        hasMore = upper < filteredLocalItems.count
    }

    /// 原子替换可见 rows 与 ID 索引；筛选、刷新和首屏发布统一走这里，防止索引漂移。
    private func replaceVisibleItems(with newItems: [WeeklyFeedItem]) {
        items = newItems
        visibleItemIDs = Set(newItems.map(\.id))
    }

    /// 使用常驻 ID 索引仅追加当前页的非重复 rows。
    private func appendUniqueVisibleItems(_ candidates: [WeeklyFeedItem]) {
        var appended: [WeeklyFeedItem] = []
        appended.reserveCapacity(candidates.count)
        for candidate in candidates {
            guard visibleItemIDs.insert(candidate.id).inserted else { continue }
            appended.append(candidate)
        }
        items.append(contentsOf: appended)
    }

    private func makeCacheQuery(
        page: Int,
        pageSize: Int = WeeklyContentViewModel.localPageSize,
        now: Date = Date()
    ) -> WeeklyBulkCacheQuery {
        WeeklyBulkCacheQuery(
            sourceCodes: selectedSourceCodes,
            coverage: selectedCoverage,
            hideArchived: hideArchivedRepos,
            hideForks: hideForkRepos,
            starsFilter: selectedStarsFilter,
            pushedRecency: selectedPushedRecency,
            language: selectedLanguage,
            searchQuery: quickSearchQuery,
            sort: selectedSort,
            page: page,
            pageSize: pageSize,
            now: now,
            licenseFilter: licenseFilter,
            hiddenSources: hiddenSources,
            historyPreference: effectiveHistoryPreference
        )
    }

    /// 6h TTL 判断；时间倒着算（lastFetchedAt 之后过了 < 6h 即新鲜）。
    private func isCacheFresh(at lastFetchedAt: Date) -> Bool {
        Date().timeIntervalSince(lastFetchedAt) < Self.bulkTTL
    }

    /// 与探索发现共用文案键：刷新失败但仍展示本地缓存。
    private static func cacheFallbackWarning(_ errorDescription: String?) -> String {
        // 底层 TLS / 网络细节只进日志；横条用固定用户文案。
        if let errorDescription, !errorDescription.isEmpty {
            AppLog.network.warning("Weekly cache fallback detail: \(errorDescription, privacy: .public)")
        }
        return String.l10n("explore.cacheFallback.warning")
    }

    /// 排序函数：与后端 `WeeklyFeedSort` 对齐（详见后端 `internal/store/sqlite.go`
    /// `QueryRepos` 排序分支）。本地 sort 必须与 server-side 等价，否则用户切到 .local
    /// 后切 sort 的视觉结果会与 .remote 模式不一致。
    private nonisolated static func makeLocalSorter(_ sort: WeeklyFeedSort) -> (WeeklyFeedItem, WeeklyFeedItem) -> Bool {
        switch sort {
        case .defaultOrder:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                if lhs.latestEventAt != rhs.latestEventAt {
                    return lhs.latestEventAt > rhs.latestEventAt
                }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .starsDesc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                if lhs.stars != rhs.stars {
                    return lhs.stars > rhs.stars
                }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .starsAsc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                if lhs.stars != rhs.stars {
                    return lhs.stars < rhs.stars
                }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .updatedDesc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                let l = lhs.card.updatedAt ?? ""
                let r = rhs.card.updatedAt ?? ""
                if l != r { return l > r }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .updatedAsc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                let l = lhs.card.updatedAt ?? "\u{FFFD}"
                let r = rhs.card.updatedAt ?? "\u{FFFD}"
                if l != r { return l < r }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .createdDesc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                let l = lhs.card.createdAt ?? ""
                let r = rhs.card.createdAt ?? ""
                if l != r { return l > r }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .createdAsc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                let l = lhs.card.createdAt ?? "\u{FFFD}"
                let r = rhs.card.createdAt ?? "\u{FFFD}"
                if l != r { return l < r }
                return lhs.ghRepoId > rhs.ghRepoId
            }
        case .nameAsc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                return compareNames(lhs, rhs, ascending: true)
            }
        case .nameDesc:
            return { lhs, rhs in
                if let pinned = comparePins(lhs, rhs) { return pinned }
                return compareNames(lhs, rhs, ascending: false)
            }
        }
    }

    /// 与 SQLite `lower(full_name)` 的 ASCII 大小写折叠及 UTF-8 字节顺序一致，切来源时页边界保持一致。
    private nonisolated static func compareNames(
        _ lhs: WeeklyFeedItem, _ rhs: WeeklyFeedItem, ascending: Bool
    ) -> Bool {
        let left = lhs.fullName.utf8.lazy.map(sqliteLowercase)
        let right = rhs.fullName.utf8.lazy.map(sqliteLowercase)
        if left.elementsEqual(right) { return lhs.ghRepoId > rhs.ghRepoId }
        return ascending ? left.lexicographicallyPrecedes(right) : right.lexicographicallyPrecedes(left)
    }

    private nonisolated static func sqliteLowercase(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }

    /// 返回 nil 表示两项都未置顶，应继续执行用户选择的普通排序。
    /// 多个置顶项目严格按服务端 pin_position 排列，不受 Stars / 名称排序影响。
    private nonisolated static func comparePins(_ lhs: WeeklyFeedItem, _ rhs: WeeklyFeedItem) -> Bool? {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        guard lhs.isPinned, rhs.isPinned else { return nil }
        let leftPosition = lhs.pinPosition ?? Int.max
        let rightPosition = rhs.pinPosition ?? Int.max
        if leftPosition != rightPosition { return leftPosition < rightPosition }
        return lhs.ghRepoId > rhs.ghRepoId
    }

    // MARK: - Private

    private func bumpGeneration() -> Int {
        generation += 1
        return generation
    }
}

// MARK: - WeeklyFeedSort localized

extension WeeklyFeedSort {
    var localizedTitle: String {
        switch self {
        case .defaultOrder:
            return String.l10n("weekly.sort.default")
        case .starsDesc:
            return String.l10n("weekly.sort.starsDesc")
        case .starsAsc:
            return String.l10n("weekly.sort.starsAsc")
        case .updatedDesc:
            return String.l10n("weekly.sort.updatedDesc")
        case .updatedAsc:
            return String.l10n("weekly.sort.updatedAsc")
        case .createdDesc:
            return String.l10n("weekly.sort.createdDesc")
        case .createdAsc:
            return String.l10n("weekly.sort.createdAsc")
        case .nameAsc:
            return String.l10n("weekly.sort.nameAsc")
        case .nameDesc:
            return String.l10n("weekly.sort.nameDesc")
        }
    }
}
