//
//  ActivityView.swift
//  Starcat
//
//  Activity 页中栏。
//
//  设计约束：
//  - 不复用 `RepoRowView`，因为 Activity 卡片的事实源不是单一 Repo；
//    但复用 RemoteAvatar / LanguageBadge / StarsBadge / MetaBadge / RelativeDateBadge。
//  - ViewModel 由本视图按 Environment 里的 AppDependencies 构造，避免把 Activity 专属依赖
//    继续透传进 RepoListView 的初始化参数。
//
//  ────────────────────────────────────────────────────────────────────────────
//  v1.9 修订（2026-06-10, dong4j「四场景统一 row」遗留 bug）：repo-backed kind 切 UnifiedRepoRow
//  ────────────────────────────────────────────────────────────────────────────
//
//  R-01「四个场景统一 row」原本只统一了 3 个（Manage / Trending / Weekly），Activity 全
//  走独立的 `ActivityRowView` —— Activity 的 `star` / `repository` / `suggestion` 这三
//  种**纯仓库型**卡片视觉与其它场景割裂。
//
//  v1.9 把这三种 kind 切到 `UnifiedRepoRow`，复用 `Repo.asCardData(badge: .activityKind(...))`：
//    - 头像角自带 kind icon 圆角标（UnifiedRepoRow.avatarWithKindBadge 已有逻辑）；
//    - chip 行 Lang / Stars / Forks 与 Manage / Trending / Weekly 完全对齐。
//
//  v2.0（2026-06-11 dong4j 决策）：卡片右上角 RelativeDateBadge **已整列删除**。
//  原 `.activityKind(category, createdAt)` 第二参 Date 在 kind 间语义漂移
//  （starredAt / pushedAt），`.all` 视图同框无法辨识，整列删除是承认时戳
//  维度不够强一致。Date 参数已从 enum case 删除（详见 RepoCardViewData.swift 注释）。
//
//  保留 `ActivityRowView` 渲染的两类（dong4j 决策）：
//    - `release`：title = release name(主位)+ subtitle = repo.fullName + body = release notes
//      摘录 + 未读 chip。视觉上「以 release 为主体」，与 UnifiedRepoRow「以仓库为主体」
//      语义冲突，强行切会丢 release name 视觉权重 + 未读 chip 渲染槽。
//    - `announcement`：item.repo == nil，根本无法构造 `RepoCardViewData`（必填 fullName /
//      owner / repo / ghRepoId）。视觉差异本就该有 —— 让用户一眼看出这是 GitHub 公告。
//    - `following`：当前 ActivityViewModel 未生产此 kind；预留入口，行为同 announcement。
//
//  Activity row 全部已 star（`ActivityViewModel.filter { $0.isStarred }` 过滤），
//  Stars 徽章实心即为常态，无需额外标记。
//

import SwiftUI

struct ActivityView: View {
    @Namespace private var selectionSpace
    @State private var skillPageBudget = RepoSkillPageBudget()

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession

    /// 2026-06-16:`RelativeDateTimeFormatter` 默认走系统 locale,需显式注入跟随
    /// LocaleStore 切换。这里读 SwiftUI `\.locale`,父级已挂 `appLocaleEnvironment()`。
    @Environment(\.locale) private var locale
    // R-01 §3.1.4 Step 7.3：refreshRow 改用 SyncIconButton 后顶层 reduceMotion 已不需要。
    // ActivityRowView 内部仍保留自己的 reduceMotion env 处理 isSelected 动画。

    /// 由 Repo List 窗口会话持有，离开 Activity 时保留聚合与分类快照。
    @Binding private var viewModel: ActivityViewModel?
    @Binding var selectedCategory: ActivityCategory
    @Binding var selectedItem: ActivityItem?
    /// Getting Started 的 Undo Star 教学跳转后，一次性请求打开第一条记录。
    let undoStarAutoSelectRequestID: Int

    /// 当前分类数量回传给父视图的 navigation subtitle。
    private let onItemCountChange: (Int) -> Void

    /// Undo Star → 右侧详情页
    @State private var selectedUndoStarRecord: UndoStarRecord?
    var onSelectUndoStarRepo: ((Repo?) -> Void)?

    @State private var showClearFollowingConfirmation = false
    @State private var showClearAnnouncementConfirmation = false
    @State private var libraryStateMap: [Int64: LibraryState] = [:]
    @State private var wikiAvailabilityMap: [Int64: Bool] = [:]
    @State private var isQuickSearchExpanded = false
    @State private var quickSearchDraft = ""

    init(
        viewModel: Binding<ActivityViewModel?>,
        selectedCategory: Binding<ActivityCategory>,
        selectedItem: Binding<ActivityItem?>,
        undoStarAutoSelectRequestID: Int = 0,
        onItemCountChange: @escaping (Int) -> Void = { _ in },
        onSelectUndoStarRepo: ((Repo?) -> Void)? = nil
    ) {
        _viewModel = viewModel
        _selectedCategory = selectedCategory
        _selectedItem = selectedItem
        self.undoStarAutoSelectRequestID = undoStarAutoSelectRequestID
        self.onItemCountChange = onItemCountChange
        self.onSelectUndoStarRepo = onSelectUndoStarRepo
    }

    var body: some View {
        Group {
            if selectedCategory == .undoStar {
                UndoStarContentView(
                    repository: dependencies.undoStarHistoryRepository,
                    settings: dependencies.settings,
                    selectedRecord: $selectedUndoStarRecord,
                    autoSelectFirstRecordRequestID: undoStarAutoSelectRequestID,
                    onSelectRepo: onSelectUndoStarRepo
                )
            } else if selectedCategory == .notification {
                GitHubNotificationInboxView(selectedItem: $selectedItem)
                    .onAppear {
                        reportNotificationItemCount()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .githubNotificationInboxDidChange)) { _ in
                        reportNotificationItemCount()
                    }
            } else if let viewModel {
                content(viewModel)
            } else {
                // ViewModel 尚未 ensureLoaded 的极短首帧，与分类空载同款骨架。
                activitySkeleton
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            // 时间线 / Undo Star 自己管中栏列表，但仍要灌侧栏其它分类的本地缓存数字。
            // 以前默认分类是「全部」，ensureLoaded 会顺便发布计数；现在默认时间线，
            // 若不在这里读缓存，公告 / 发行版等会一直空白，点进去才出现。
            let model = ensureViewModel()
            model.changeLicenseFilter(to: settings.licenseFilter)
            if selectedCategory == .notification || selectedCategory == .undoStar {
                await model.primeSidebarCategoryCountsIfNeeded()
                return
            }
            // 首次进入本地聚合分类：全量 ensureLoaded。Weekly 已迁移到 Explore。
            async let libraryLoad: Void = reloadLibraryStateMap()
            if settings.libraryFilter != .all {
                await libraryLoad
            }
            await model.ensureLoaded(category: selectedCategory)
            if settings.libraryFilter == .all {
                await libraryLoad
            }
            guard !Task.isCancelled else { return }
            await Task.yield()
            applySelectionPolicy(from: model.items)
            reportItemCount(model)
        }
        .task {
            await observeLibraryStateChanges()
        }
        .onChange(of: settings.licenseFilter) { _, filter in
            selectedItem = nil
            viewModel?.changeLicenseFilter(to: filter)
        }
        .onChange(of: selectedCategory) { oldCategory, newCategory in
            resetQuickSearch(viewModel)
            if newCategory == .notification || newCategory == .undoStar {
                selectedItem = nil
                return
            }
            if viewModel == nil {
                let model = ensureViewModel()
                model.changeLicenseFilter(to: settings.licenseFilter)
                Task {
                    await model.ensureLoaded(category: newCategory)
                    guard selectedCategory == newCategory else { return }
                    applySelectionPolicy(from: model.items)
                    reportItemCount(model)
                }
                return
            }
            guard let viewModel else { return }
            if !viewModel.isAggregateReady {
                Task {
                    await viewModel.ensureLoaded(category: newCategory)
                    guard selectedCategory == newCategory else { return }
                    applySelectionPolicy(from: viewModel.items)
                    reportItemCount(viewModel)
                }
                return
            }
            // 从时间线 / Undo Star 返回聚合分类：中栏列表整体重建，模型侧
            // 分类状态未变，`selectCategory` 的同分类 guard 会提前返回，必须
            // 走专用入口补一次入场触发；其余切换仍走常规分类切换路径。
            if oldCategory == .notification || oldCategory == .undoStar {
                viewModel.revealRowsAfterReturningFromStandaloneList(newCategory)
                return
            }
            viewModel.selectCategory(newCategory)
        }
        .onChange(of: settings.openFirstDetailOnCategoryChange) { _, enabled in
            guard enabled,
                  selectedCategory != .notification,
                  selectedCategory != .undoStar,
                  let viewModel
            else { return }
            applySelectionPolicy(from: viewModel.items)
        }
    }

    @ViewBuilder
    private var activitySkeleton: some View {
        if selectedCategory == .announcement || selectedCategory == .following {
            ListLoadingSkeleton(rowCount: 8, rowHeight: selectedCategory == .announcement ? 90 : 72)
                .padding(.horizontal, 12)
        } else {
            RepoSkeletonListView(rowCount: 8)
        }
    }

    @ViewBuilder
    private func content(_ viewModel: ActivityViewModel) -> some View {
        // Activity 本地分类：顶栏（排序 + 刷新）始终可见，空列表时也能刷新。
        categoryToolbarContent(viewModel)
    }

    /// 本地聚合分类：顶栏固定 + 下方内容区（列表 / 骨架 / 空态）。
    @ViewBuilder
    private func categoryToolbarContent(_ viewModel: ActivityViewModel) -> some View {
        let items = viewModel.presentationItems(for: selectedCategory)
        let isPublished = viewModel.publishedCategory == selectedCategory
        let selectedQuery = viewModel.presentationQuery(for: selectedCategory)
        let committedQuery = isPublished ? viewModel.publishedPresentationQuery ?? selectedQuery : selectedQuery
        let query = "activity:\(committedQuery):\(settings.skillScanFilterIdentity)"
        VStack(spacing: 0) {
            activityFilterBar(viewModel)
            Divider()

            MiddleListPresentation(
                showsSkeleton: items == nil || (isPublished && viewModel.isLoading && items?.isEmpty == true)
            ) {
                activitySkeleton
            } content: {
                if isPublished, let error = viewModel.loadError, items?.isEmpty == true {
                    emptyState(systemImage: "exclamationmark.triangle", title: "activity.error.title", subtitleText: error)
                } else if let items, !items.isEmpty {
                    activityItemList(viewModel, items: items, paginationIdentity: query,
                                     isPublished: isPublished && committedQuery == selectedQuery)
                } else {
                    emptyState(businessIcon: selectedCategory.symbol, title: "activity.empty.title", subtitle: emptySubtitle)
                }
            }
        }
        .starcatRefreshCommand(
            pane: .list,
            identity: "activity-\(selectedCategory.rawValue)-\(viewModel.isRefreshing)",
            title: String.l10n("commands.actions.refreshCurrentList"),
            isEnabled: !viewModel.isRefreshing
        ) {
            refreshCurrentActivityList(viewModel)
        }
        .alert(
            "activity.following.clear.confirm",
            isPresented: $showClearFollowingConfirmation
        ) {
            Button("general.cancel", role: .cancel) {}
            Button("activity.following.clear.action", role: .destructive) {
                Task {
                    await viewModel.clearFollowingFeed()
                    applySelectionPolicy(from: viewModel.items)
                    reportItemCount(viewModel)
                }
            }
        } message: {
            Text("activity.following.clear.message")
        }
        .alert(
            "activity.announcement.clear.confirm",
            isPresented: $showClearAnnouncementConfirmation
        ) {
            Button("general.cancel", role: .cancel) {}
            Button("activity.announcement.clear.action", role: .destructive) {
                Task {
                    await viewModel.clearAnnouncementFeed()
                    applySelectionPolicy(from: viewModel.items)
                    reportItemCount(viewModel)
                }
            }
        } message: {
            Text("activity.announcement.clear.message")
        }
        .preference(key: RepoLicenseOptionsPreferenceKey.self, value: viewModel.licenseOptions)
        .onAppear {
            reportItemCount(viewModel)
        }
        .onChange(of: viewModel.filteredItemTotalCount) { _, _ in
            reportItemCount(viewModel)
        }
        .onChange(of: viewModel.publishedCategory) { _, category in
            guard category == selectedCategory else { return }
            reportItemCount(viewModel)
            scheduleSelectionPolicy(for: selectedCategory, viewModel: viewModel)
        }
        .onChange(of: settings.skillScanFilterIdentity) { _, _ in
            reportItemCount(viewModel)
            applySelectionPolicy(from: viewModel.items)
        }
        .onChange(of: dependencies.repoSkillStore.revision) { _, _ in
            if settings.skillFilter != .any {
                reportItemCount(viewModel)
                applySelectionPolicy(from: viewModel.items)
            }
        }
    }

    /// 活动列表主体（刷新已挪到顶栏 `activityFilterBar`）。
    @ViewBuilder
    private func activityItemList(
        _ viewModel: ActivityViewModel,
        items: [ActivityItem],
        paginationIdentity: String,
        isPublished: Bool
    ) -> some View {
        let visibleItems = globalFilteredItems(items)
        List {
            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                Button {
                    selectedItem = item
                } label: {
                    rowContent(for: item)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .repoCardListRow(id: item.id, index: index)
            }
        }
        .listStyle(.inset)
        .repoCardListViewport(query: paginationIdentity, ids: visibleItems.map(\.id))
        .alternatingRowBackgrounds()
        .linuxDoSourceBadges(for: visibleItems.compactMap { $0.repo?.id })
        .automaticListPagination(
            visibleItemCount: visibleItems.count,
            loadedItemCount: items.count,
            hasMore: isPublished && viewModel.hasMoreItems,
            isLoading: viewModel.isLoading || viewModel.isApplyingCategoryFilter,
            identity: paginationIdentity,
            fillsFilteredWindow: settings.skillFilter == .any,
            sourceRevision: viewModel.itemsRevision
        ) {
            viewModel.loadMoreIfNeeded()
        }
        .onChange(of: visibleItems.map(\.id)) { _, _ in
            guard isPublished else { return }
            applySelectionPolicy(from: items)
            if settings.repoCardNeedsLocalFiltering { reportItemCount(viewModel) }
        }
        .repoCardPageSignals(for: items, revision: "\(paginationIdentity):\(viewModel.itemsRevision)") { newItems in
            let repos = newItems.compactMap(\.repo)
            let repoIds = repos.map(\.id)
            async let openSSF: Void = dependencies.openSSFScoreStore.loadCachedScores(for: repoIds)
            async let health: Void = dependencies.repoHealthStore.loadCachedSnapshots(for: repoIds)
            async let wiki: Void = reloadWikiAvailabilityMap(for: repos)
            _ = await (openSSF, health, wiki)
        }
        // 技能筛选关闭时候选构造（逐 item 全局过滤）没有消费方；
        // 任务身份在此场景取常量，状态变化不再白算 skillCandidates，任务体 guard 天然 no-op。
        .task(id: settings.skillFilter == .any ? "skills-off" : "\(viewModel.itemsRevision):\(skillCandidates(viewModel.items).map(\.id)):\(selectedCategory):\(settings.skillScanFilterIdentity):\(dependencies.repoSkillStore.paginationRevision)") {
            guard settings.skillFilter != .any, isPublished else { return }
            let scope = "activity:\(selectedCategory):\(viewModel.quickSearchQuery):\(settings.skillScanFilterIdentity)"
            dependencies.repoSkillStore.enqueue(
                skillCandidates(viewModel.items),
                scope: scope
            )
            for _ in 0..<20 {
                guard !Task.isCancelled, ListPaginationPolicy.shouldFillVisibleWindow(
                    visibleItemCount: globalFilteredItems(viewModel.items).count,
                    hasMore: viewModel.hasMoreItems
                ) else { break }
                guard skillPageBudget.claim(scope: "\(scope):\(dependencies.repoSkillStore.paginationRevision)") else { break }
                let count = viewModel.items.count
                viewModel.loadMoreIfNeeded()
                if count == viewModel.items.count { break }
            }
        }
    }

    private func globalFilteredItems(_ items: [ActivityItem]) -> [ActivityItem] {
        items.filter { item in
            guard let repo = item.repo else {
                return !hasActiveGlobalRepoFilter
            }
            return matchesGlobalFilters(repo: repo)
        }
    }

    private func skillCandidates(_ items: [ActivityItem]) -> [Repo] {
        items.compactMap(\.repo).filter { matchesGlobalFilters(repo: $0, includingSkill: false) }
    }

    private var hasActiveGlobalRepoFilter: Bool {
        settings.hideArchived
            || settings.hideForks
            || settings.starFilter != .all
            || settings.libraryFilter != .all
            || !settings.globalFilterLanguages.isEmpty
            || settings.wikiAvailabilityFilter != .unknown
            || settings.healthAvailabilityFilter != .unknown
            || settings.openSSFAvailabilityFilter != .unknown
    }

    private func matchesGlobalFilters(repo: Repo, includingSkill: Bool = true) -> Bool {
        if includingSkill, !settings.skillFilter.matches(dependencies.repoSkillStore.presence(for: repo)) { return false }
        guard settings.starFilter.matches(
            isStarred: dependencies.starredRegistry.contains(ghRepoId: repo.id)
        ) else { return false }
        if settings.hideArchived, repo.isArchived { return false }
        if settings.hideForks, repo.isFork { return false }
        if !settings.globalFilterLanguages.isEmpty {
            guard let language = repo.language else { return false }
            let selected = settings.globalFilterLanguages.contains {
                $0.caseInsensitiveCompare(language) == .orderedSame
            }
            guard selected else { return false }
        }
        switch settings.libraryFilter {
        case .all:
            break
        case .inLibrary:
            guard libraryStateMap[repo.id] == .inLibrary else { return false }
        case .outsideLibrary:
            guard libraryStateMap[repo.id] != .inLibrary else { return false }
        }
        if !matchesWikiFilter(repoId: repo.id) { return false }
        if !matchesAvailability(dependencies.repoHealthStore.snapshot(for: repo.id) != nil, filter: settings.healthAvailabilityFilter) {
            return false
        }
        if !matchesAvailability(dependencies.openSSFScoreStore.record(for: repo.id)?.badgeData != nil, filter: settings.openSSFAvailabilityFilter) {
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

    /// 本地聚合分类顶部栏：时间排序 + 刷新时间 + 刷新按钮（公告 / 关注额外清空）。
    private func activityFilterBar(_ viewModel: ActivityViewModel) -> some View {
        QuickSearchToolbarContent(
            isExpanded: $isQuickSearchExpanded,
            draft: $quickSearchDraft,
            committedQuery: viewModel.quickSearchQuery,
            placeholder: "list.quickSearch.activityPlaceholder",
            onSubmit: { query in
                let normalizedQuery = QuickSearchTextMatcher.normalized(query)
                viewModel.changeQuickSearchQuery(to: normalizedQuery)
                quickSearchDraft = normalizedQuery
            },
            onClear: { viewModel.changeQuickSearchQuery(to: "") }
        ) {
            UnifiedSortMenu(
                selection: activitySortBinding(viewModel),
                options: Array(ActivityTimeSort.allCases),
                displayName: { $0.titleKey },
                iconSource: { $0.iconSource }
            )

            Spacer()
                .layoutPriority(AdaptiveToolbarStatusText.spacerPriority)

            if let text = activityFreshnessDescription(viewModel) {
                AdaptiveToolbarStatusText(text: text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            activityRefreshButton(viewModel)

            if selectedCategory == .announcement || selectedCategory == .following {
                clearActivityButton(
                    help: selectedCategory == .announcement
                        ? "activity.announcement.clear.help"
                        : "activity.following.clear.help"
                ) {
                    if selectedCategory == .announcement {
                        showClearAnnouncementConfirmation = true
                    } else {
                        showClearFollowingConfirmation = true
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .onAppear {
            restoreTimeSortPreferenceIfNeeded(viewModel)
        }
        .onChange(of: selectedCategory) { _, _ in
            restoreTimeSortPreferenceIfNeeded(viewModel)
        }
    }

    /// 活动分类相互独立；切换分类时恢复完整列表，避免搜索条件静默带到新分类。
    private func resetQuickSearch(_ viewModel: ActivityViewModel?) {
        isQuickSearchExpanded = false
        quickSearchDraft = ""
        viewModel?.changeQuickSearchQuery(to: "")
    }

    private func clearActivityButton(help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        DestructiveIconButton(help: Text(help), action: action)
    }

    private var activitySortPreferenceKey: String {
        "activity.\(selectedCategory.persistedRawValue).sort"
    }

    private func activitySortBinding(_ viewModel: ActivityViewModel) -> Binding<ActivityTimeSort> {
        Binding(
            get: { viewModel.timeSort(for: selectedCategory) },
            set: { sort in
                viewModel.changeTimeSort(to: sort)
                settings.setListPreferenceValue(
                    sort.rawValue,
                    for: activitySortPreferenceKey,
                    login: authSession.state.user?.login
                )
            }
        )
    }

    private func restoreTimeSortPreferenceIfNeeded(_ viewModel: ActivityViewModel) {
        guard selectedCategory.showsActivityFilterBar,
              let raw = settings.listPreferenceValue(
                for: activitySortPreferenceKey,
                login: authSession.state.user?.login
              ),
              let sort = ActivityTimeSort(rawValue: raw),
              viewModel.timeSort(for: selectedCategory) != sort
        else { return }
        viewModel.changeTimeSort(to: sort)
    }

    /// 按 `item.kind` 派发到 `UnifiedRepoRow`（repo-backed kind）或 `ActivityRowView`
    /// （announcement / following）。
    ///
    /// **派发规则**（设计 §3.1.5 + v1.9 dong4j 拍板 / v2.0 删时戳）：
    /// - `star` / `repository` / `suggestion` → `UnifiedRepoRow` 与 Manage/Trending/Weekly
    ///   100% 视觉同构；头像角 kind 标仅在 `selectedCategory == .all` 时挂上
    ///   （单一分类下再标类型无辨识价值）；
    /// - 其它 kind（release 主体 = release name 而非 repo / announcement 无 repo）走老路径。
    ///
    /// `item.repo` 为 nil 的 corner case（announcement、未来的 following）一律退化到老视觉，
    /// 因为 `RepoCardViewData` 必填 fullName / owner / repo / ghRepoId。
    @ViewBuilder
    private func rowContent(for item: ActivityItem) -> some View {
        let isSelected = selectedItem?.id == item.id

        if let repo = item.repo, isUnifiedRowKind(item.kind) {
            // v1.9：纯仓库型 kind 走 UnifiedRepoRow。
            // 头像角 kind 标只在「全部分类」混排时有辨识意义；已切入单一分类再挂角标是冗余噪声。
            UnifiedRepoRow(
                card: repo.asCardData(
                    badge: selectedCategory == .all ? .activityKind(item.category) : .none,
                    inlineMetadata: inlineMetadata(for: item),
                    isInLibrary: isInLibrary(repo.id),
                    openSSFScore: dependencies.openSSFScoreStore.badge(for: repo.id)
                ).overlayingSessionStars(dependencies.starredRegistry),
                isSelected: isSelected,
                selectionNamespace: selectionSpace
            )
            // HOM-201 P1-1（2026-06-14）：activity 行 hover 500ms 后预拉 manage 表的 README，
            // active 详情走 loadInternal 同 manage 复用 `readmes` 表；softTtl 短路在 API 层做。
            .readmePrefetch { [readmeAPI = dependencies.readmeAPI] in
                await readmeAPI.prefetch(for: repo)
            }
        } else {
            ActivityRowView(
                item: item,
                isSelected: isSelected,
                selectionNamespace: selectionSpace
            )
        }
    }

    /// 判定一个 kind 是否能用 UnifiedRepoRow 渲染（v1.9）。
    ///
    /// 出参为 false 的两类：
    /// - `release`：v2.1 起也按 repo 聚合展示，一 repo 一卡片；release-specific 时间
    ///   放在 fullName 同行的 inline metadata，不再走老的 release row。
    /// - `announcement` / `following`：无 `item.repo`，无法构造 `RepoCardViewData`。
    private func isUnifiedRowKind(_ kind: ActivityKind) -> Bool {
        switch kind {
        case .release, .star, .repository, .suggestion:
            return true
        case .announcement, .following, .notification, .userRepoActivity:
            return false
        }
    }

    private func inlineMetadata(for item: ActivityItem) -> RepoCardInlineMetadata? {
        guard item.kind == .release, let date = item.createdAt else { return nil }
        return RepoCardInlineMetadata(systemImage: "calendar", text: Self.absoluteDate(date))
    }

    private func activityFreshnessDescription(_ viewModel: ActivityViewModel) -> String? {
        viewModel.lastRefreshedAt.map { String(format: String.l10n("activity.lastRefreshedFormat"), relativeDate($0)) }
    }

    private func activityRefreshButton(_ viewModel: ActivityViewModel) -> some View {
        SyncIconButton(
            isRefreshing: viewModel.isRefreshing,
            disabled: viewModel.isRefreshing,
            tooltip: AdaptiveToolbarStatusText.refreshTooltip(action: String.l10n("activity.refresh"), status: activityFreshnessDescription(viewModel))
        ) {
            refreshCurrentActivityList(viewModel)
        }
    }

    /// Activity 只请求当前分类所需网络，并在发布后重新应用当前详情选择策略。
    private func refreshCurrentActivityList(_ viewModel: ActivityViewModel) {
        Task {
            await viewModel.refresh(category: selectedCategory)
            applySelectionPolicy(from: viewModel.items)
            reportItemCount(viewModel)
        }
    }

    private var emptySubtitle: LocalizedStringKey {
        switch selectedCategory {
        case .following:
            return "activity.empty.following"
        case .release:
            return "activity.empty.release"
        default:
            return "activity.empty.subtitle"
        }
    }

    private func emptyState(systemImage: String, title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        EmptyStateView(
            systemImage: systemImage,
            title: title,
            subtitle: subtitle,
            spacing: 12
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    /// 分类空态使用 Lucide 业务资产，与侧栏分类图标保持同一图形。
    private func emptyState(businessIcon: BusinessIcon.Symbol, title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        EmptyStateView(
            systemImage: "",
            title: title,
            subtitle: subtitle,
            spacing: 12,
            businessIcon: businessIcon
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func emptyState(systemImage: String, title: LocalizedStringKey, subtitleText: String) -> some View {
        EmptyStateView(
            systemImage: systemImage,
            title: title,
            subtitleText: subtitleText,
            spacing: 12
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func isInLibrary(_ repoId: Int64) -> Bool {
        libraryStateMap[repoId] == .inLibrary
    }

    private func reloadLibraryStateMap() async {
        libraryStateMap = (try? await dependencies.repoNoteRepository.fetchAllLibraryStateMap()) ?? [:]
    }

    private func reloadWikiAvailabilityMap(for repos: [Repo]) async {
        guard settings.wikiAvailabilityFilter != .unknown else {
            wikiAvailabilityMap = [:]
            return
        }
        let requests = repos.map {
            WikiAvailabilityRequest(id: $0.id, owner: $0.owner, repo: $0.name)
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

    private func ensureViewModel() -> ActivityViewModel {
        if let viewModel {
            return viewModel
        }
        // PR-2（2026-06-16）：装配 4 路 SWR 所需的额外依赖。
        // `currentLoginProvider` 闭包从 AuthSession 取当前 user.login —— 与
        // `StarActionService.userIDProvider` 同款注入 pattern，让 ViewModel 不
        // 直接持 AuthSession，便于测试用 stub `{ "octocat" }` 替换。
        let session = authSession
        let poller = dependencies.releasePoller
        let model = ActivityViewModel(
            repoRepository: dependencies.repoRepository,
            releaseRepository: dependencies.releaseRepository,
            releasePollerRunner: { _ = await poller.runNow() },
            activityEventRepository: dependencies.activityEventRepository,
            activityAnnouncementRepository: dependencies.activityAnnouncementRepository,
            activitySyncStateRepository: dependencies.activitySyncStateRepository,
            apiClient: dependencies.apiClient,
            blogRSSClient: dependencies.blogRSSClient,
            currentLoginProvider: { [weak session] in session?.state.user?.login },
            categoryCountService: dependencies.activityCategoryCountService
        )
        viewModel = model
        return model
    }

    private func clearSelectionIfMissing(from items: [ActivityItem]) {
        // 分类切换、刷新、清空 feed 只维护“旧详情是否仍属于当前列表”这个约束。
        // 不再默认选中第一条，避免列表加载后又触发详情页的额外加载。
        guard let selectedItem, !items.contains(where: { $0.id == selectedItem.id }) else {
            return
        }
        self.selectedItem = nil
    }

    private func applySelectionPolicy(from items: [ActivityItem]) {
        guard let viewModel, viewModel.publishedCategory == selectedCategory,
              viewModel.publishedPresentationQuery == viewModel.presentationQuery(for: selectedCategory) else { return }
        let items = globalFilteredItems(items)
        // 默认只清掉不属于当前分类的旧详情；用户开启偏好后，才在列表稳定后选第一条。
        guard settings.openFirstDetailOnCategoryChange else {
            clearSelectionIfMissing(from: items)
            return
        }
        if let selectedItem, items.contains(where: { $0.id == selectedItem.id }) {
            return
        }
        selectedItem = items.first
    }

    private func scheduleSelectionPolicy(for category: ActivityCategory, viewModel: ActivityViewModel) {
        // HomeView 也监听 selectedActivityCategory，并会先清空右侧旧详情。
        // ActivityViewModel 的切分类快路径为了性能不 bump itemsRevision，所以这里延后一拍：
        // 让父层清空动作先完成，再按用户偏好自动打开当前分类第一条。
        Task { @MainActor in
            await Task.yield()
            guard selectedCategory == category else { return }
            applySelectionPolicy(from: viewModel.items)
        }
    }

    private func reportItemCount(_ viewModel: ActivityViewModel) {
        guard viewModel.publishedCategory == selectedCategory else { return }
        onItemCountChange(settings.repoCardNeedsLocalFiltering ? globalFilteredItems(viewModel.items).count : viewModel.filteredItemTotalCount)
    }

    /// 通知中栏副标题走 CountService；这里只回写总数，避免把未读数塞进「条活动」格式。
    private func reportNotificationItemCount() {
        onItemCountChange(dependencies.activityCategoryCountService.notificationTotalCount ?? 0)
    }

    private func relativeDate(_ date: Date) -> String {
        RelativeTimeText.pastEvent(date, locale: locale)
    }

    static func absoluteDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

}

// MARK: - Row

private struct ActivityRowView: View {
    let item: ActivityItem
    let isSelected: Bool
    let selectionNamespace: Namespace.ID
    @Environment(AppDependencies.self) private var dependencies

    var body: some View {
        // R-01 §3.1.1（2026-06-10 P1）：RepoListDensity 已删，直接渲染 card。
        RepoRowSurface(isSelected: isSelected, accentColor: item.accentColor,
                       selectionNamespace: selectionNamespace) {
            card
        }
    }

    private var card: some View {
        HStack(alignment: .top, spacing: 12) {
            leadingIcon(size: 40)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: item.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if item.kind == .release, item.isRead == false {
                        MetaBadge(systemImage: "circle.fill", text: String.l10n("activity.unread"), tint: .accentColor)
                    }
                }

                if let subtitle = item.subtitle {
                    Text(verbatim: subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let body = item.body, !body.isEmpty, item.kind != .following {
                    Text(verbatim: body)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 8) {
                    if let repo = item.repo {
                        if let language = repo.language, !language.isEmpty {
                            LanguageBadge(language: language, style: .full)
                        }
                        StarsBadge(
                            count: dependencies.starredRegistry.displayedStarsCount(
                                base: repo.starsCount,
                                ghRepoId: repo.id
                            ),
                            style: .full
                        )
                    }
                    MetaBadge(businessIcon: item.category.symbol, text: item.category.localizedTitle, tint: .secondary)
                    if let date = item.createdAt {
                        RelativeDateBadge(date: date)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func leadingIcon(size: CGFloat) -> some View {
        // following kind：优先用 actor avatar（语义 = 「关注的人在干啥」），
        // 比 repo owner avatar 更切题。PR-2 引入，2026-06-16。
        if item.kind == .following, let avatarURL = item.following?.actorAvatarURL {
            RemoteAvatar(urlString: avatarURL.absoluteString, size: size, showBorder: size > 24)
        } else if item.kind == .announcement, let announcement = item.announcement {
            announcementIcon(source: announcement.source, size: size)
        } else if let repo = item.repo {
            RemoteAvatar(
                urlString: repo.ownerAvatar ?? RepoAvatarURL.from(owner: repo.owner),
                size: size,
                showBorder: size > 24
            )
        } else {
            ZStack {
                Circle()
                    .fill(item.accentColor.opacity(0.18))
                // Lucide 资产画布带留白，SF 17/11 对应约 21/14 做光学匹配。
                BusinessIcon(
                    source: item.category.iconSource,
                    pointSize: size > 24 ? 21 : 14,
                    weight: .semibold
                )
                .foregroundStyle(item.accentColor)
            }
            .frame(width: size, height: size)
        }
    }

    /// announcement 行图标：blog = newspaper；security = shield（橙 tint）。
    @ViewBuilder
    private func announcementIcon(source: AnnouncementSource, size: CGFloat) -> some View {
        let tint: Color = source == .security ? Color.orange : item.accentColor
        let symbol = source == .security ? "shield.lefthalf.filled" : "newspaper"
        ZStack {
            Circle()
                .fill(tint.opacity(0.18))
            Image(systemName: symbol)
                .font(.system(size: size > 24 ? 17 : 11, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}
