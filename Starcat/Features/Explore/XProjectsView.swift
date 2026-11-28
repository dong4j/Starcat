//
// X Projects reuses the main window repo-card, toolbar and scrolling primitives.
//

import SwiftUI

struct XProjectsView: View {
    let model: XProjectsListModel
    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Namespace private var selectionSpace
    @State private var showsFilters = false
    @State private var showsAccounts = false
    @State private var searchExpanded = false
    @State private var searchDraft = ""
    @State private var library: [Int64: LibraryState] = [:]
    @State private var libraryRevision = 0

    private var store: XProjectsStore { dependencies.xProjectsStore }
    private var personal: Bool { store.mode == .following }
    private var canRefresh: Bool {
        !store.refreshing && !store.followingBusy && (!personal || (store.canReadFollowing && !store.followingHandles.isEmpty))
    }
    private var hasFilters: Bool { model.query.authorID != nil || model.query.language != nil }
    private var request: XProjectsListRequest? {
        store.summary.map { XProjectsListRequest(key: $0.metadata.key, query: model.query) }
    }
    private var showsCurrentQuery: Bool {
        if let request, let displayed = model.request {
            return request.key.providerID == displayed.key.providerID && request.query == displayed.query
        }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            MiddleListPresentation(showsSkeleton: showsSkeleton, rowCount: 10) { result }
        }
        .task(id: store.providerGeneration) {
            if personal {
                if !TestEnvironment.isRunning { store.authorization?.restore() }
                await store.restore()
            } else {
                _ = try? await store.refresh(force: false)
            }
        }
        .task(id: request) {
            guard let request else { return }
            await loadFirst(request)
        }
        .task(id: LibraryRequest(ids: model.rows.map(\.id), database: dependencies.databaseScopeRevision, revision: libraryRevision)) {
            await loadCardSignals()
        }
        .onChange(of: dependencies.databaseScopeRevision) { library.removeAll() }
        .onChange(of: store.summary?.accounts) {
            if let author = model.query.authorID, store.summary?.accounts.contains(where: { $0.id == author }) != true {
                model.query.authorID = nil
            }
        }
        .onChange(of: store.summary?.languages) {
            if let language = model.query.language, store.summary?.languages.contains(language) != true {
                model.query.language = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .repoLibraryStateDidChange)) { _ in
            library.removeAll()
            libraryRevision &+= 1
        }
        .onDisappear { model.query.search = "" }
        .starcatRefreshCommand(pane: .list, identity: "x-projects", title: String.l10n("commands.actions.refreshCurrentList"),
                               isEnabled: canRefresh) {
            Task { await refresh() }
        }
    }

    private var showsSkeleton: Bool {
        if personal, store.summary == nil {
            return store.refreshing || (!store.followingHandles.isEmpty && !store.restored)
        }
        if store.summary == nil { return !store.failed || store.refreshing }
        return !showsCurrentQuery && model.failedRequest != request
    }

    private var toolbar: some View {
        QuickSearchToolbarContent(
            isExpanded: $searchExpanded, draft: $searchDraft, committedQuery: model.query.search,
            placeholder: "list.quickSearch.placeholder",
            onSubmit: { query in model.query.search = QuickSearchTextMatcher.normalized(query) },
            onClear: { model.query.search = "" }
        ) {
            Button { showsAccounts.toggle() } label: {
                Label("xProjects.following.title", systemImage: "person.2")
                    .lineLimit(1)
            }
            .help(Text("xProjects.following.title"))
            .popover(isPresented: $showsAccounts, arrowEdge: .bottom) {
                XProjectsAccountsPopover(store: store, selectedAuthor: model.query.authorID) { account in
                    model.query.authorID = account
                    showsAccounts = false
                }
                .appLocaleEnvironment()
            }
            filterButton
            Spacer().layoutPriority(AdaptiveToolbarStatusText.spacerPriority)
            if let stamp = dataTime {
                AdaptiveToolbarStatusText(text: stamp).font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
            }
            SyncIconButton(isRefreshing: store.refreshing, disabled: !canRefresh,
                           tooltip: AdaptiveToolbarStatusText.refreshTooltip(action: String.l10n("explore.refresh.tooltip"), status: dataTime)) {
                Task { await refresh() }
            }
            MultiSelectButton(isActive: dependencies.exploreMultiSelectionStore.isActive,
                              action: { dependencies.exploreMultiSelectionStore.toggle() },
                              isDisabled: !authSession.state.isAuthenticated)
        }
        .padding(.horizontal, ManageListFilterBarMetrics.horizontalPadding)
        .padding(.top, ManageListFilterBarMetrics.topPadding)
        .padding(.bottom, ManageListFilterBarMetrics.bottomPadding)
    }

    private var dataTime: String? {
        guard let date = LinuxDoTimestampParser().parse(store.summary?.metadata.generatedAt) else { return nil }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(locale))
    }

    private var filterButton: some View {
        Button { showsFilters.toggle() } label: {
            ToolbarIcon(hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(hasFilters ? Color.blue : Color.primary)
                .frame(width: ToolbarIconMetrics.frameSize, height: ToolbarIconMetrics.frameSize)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .fixedSize()
        .help(Text("xProjects.filter.title"))
        .accessibilityLabel(Text("xProjects.filter.title"))
        .accessibilityValue(Text(verbatim: filterSummary))
        .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
            filters
                .appLocaleEnvironment()
                .onExitCommand { showsFilters = false }
        }
    }

    private var filterSummary: String {
        let handle = store.summary?.accounts.first(where: { $0.id == model.query.authorID })?.handle
        let selections = [handle.map { "@\($0)" }, model.query.language].compactMap { $0 }
        return selections.isEmpty ? String.l10n("general.all") : selections.joined(separator: " · ")
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("xProjects.filter.title")
                    .font(interfaceScale.font(.caption, weight: .semibold))
                    .fixedSize()
                Spacer(minLength: 8)
                Text(verbatim: filterSummary)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(Text(verbatim: filterSummary))
            }
            .padding(12)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    filterSection("xProjects.filter.account") {
                        filterChip(String.l10n("general.all"), symbol: "person.2", selected: model.query.authorID == nil) {
                            model.query.authorID = nil
                        }
                        ForEach(store.summary?.accounts ?? []) { account in
                            filterChip("@\(account.handle)", symbol: "person", selected: model.query.authorID == account.id) {
                                model.query.authorID = account.id
                            }
                        }
                    }
                    Divider()
                    filterSection("list.filter.language") {
                        filterChip(String.l10n("general.all"), symbol: "square.grid.2x2", selected: model.query.language == nil) {
                            model.query.language = nil
                        }
                        ForEach(store.summary?.languages ?? [], id: \.self) { language in
                            filterChip(language, symbol: "chevron.left.forwardslash.chevron.right", selected: model.query.language == language) {
                                model.query.language = language
                            }
                        }
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 430 * interfaceScale.multiplier)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            Button {
                model.query = XProjectsQuery(search: model.query.search)
            } label: {
                Label("list.filter.reset", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(!hasFilters)
        }
        .frame(width: 320 * interfaceScale.multiplier, alignment: .leading)
    }

    private func filterSection<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(interfaceScale.font(.caption, weight: .semibold))
                .foregroundStyle(.secondary)
            TagChipFlowLayout(spacing: 6, constrainsItemWidth: true) {
                content()
            }
        }
    }

    private func filterChip(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        let dark = colorScheme == .dark
        let opacity = selected ? (dark ? 0.32 : 0.20) : (dark ? 0.16 : 0.08)
        return Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: selected ? "checkmark" : symbol)
                    .frame(width: 12, height: 12)
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(interfaceScale.font(.captionSmall))
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(opacity), in: Capsule())
            .overlay {
                Capsule().strokeBorder(Color.accentColor.opacity(selected ? 0.9 : 0.35), lineWidth: 1)
            }
            .contentShape(Capsule())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: selected)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(Text(verbatim: title))
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .pressableHover(scale: 1)
    }

    @ViewBuilder private var result: some View {
        if personal && store.followingHandles.isEmpty {
            ContentUnavailableView {
                Label("xProjects.following.empty", systemImage: "person.crop.circle.badge.plus")
            } description: {
                Text("xProjects.following.hint")
            } actions: {
                Button("xProjects.following.add") { showsAccounts = true }
            }
        } else if store.summary == nil || (!showsCurrentQuery && model.failedRequest == request) {
            ContentUnavailableView {
                Label(personal && store.followingFailures.isEmpty ? "xProjects.following.pending" : "error.loadFailed",
                      systemImage: "exclamationmark.triangle")
            } description: {
                if personal {
                    if let error = store.followingHandles.lazy.compactMap({ store.followingFailures[$0] }).first {
                        XProjectsFollowingMessage(error: error)
                    } else if let authorization = store.authorization, !store.canReadFollowing {
                        Text(authorization.status.labelKey)
                    } else {
                        Text("xProjects.following.refreshHint")
                    }
                } else {
                    Text("xProjects.catalog.unavailable")
                }
            } actions: {
                if personal {
                    if store.canReadFollowing {
                        Button("xProjects.following.title") { showsAccounts = true }
                    } else {
                        Button("settings.services.xPlatform.manage") {
                            AppDelegate.openSettingsWindow(target: ServicesSettingsTab.xPlatformTarget)
                        }
                    }
                }
                if canRefresh {
                    Button("explore.refresh.tooltip") { Task { await refresh() } }
                }
            }
        } else if showsCurrentQuery {
            // MiddleListPresentation 使用 ZStack 交接骨架，提示和列表需共同占据一个内容层。
            VStack(spacing: 0) {
                if personal, !store.followingFailures.isEmpty {
                    HStack {
                        Label("xProjects.following.partial", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("xProjects.following.title") { showsAccounts = true }
                    }
                    .font(interfaceScale.font(.caption))
                    .padding(.horizontal, ManageListFilterBarMetrics.horizontalPadding)
                    .padding(.vertical, 6)
                }
                if store.failed || model.failedRequest == request {
                    Text("explore.cacheFallback.warning")
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                if model.rows.isEmpty {
                    emptyList
                } else {
                    list
                    retryFooter
                }
            }
        }
    }

    @ViewBuilder private var emptyList: some View {
        if model.request?.key == store.summary?.metadata.key && store.summary?.metadata.total == 0 {
            ContentUnavailableView {
                Label("xProjects.catalog.empty", systemImage: "tray")
            } description: {
                if personal { Text("xProjects.following.batchEmpty") }
            }
        } else {
            ContentUnavailableView {
                Label("empty.noResults", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("list.filter.reset") {
                    model.query = XProjectsQuery()
                    searchDraft = ""
                }
            }
        }
    }

    private var list: some View {
        let selection = dependencies.exploreMultiSelectionStore
        let expected = request
        return List {
            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                let repo = row.repository
                Button {
                    if selection.isActive {
                        selection.toggle(SelectionSnapshot(ghRepoId: row.id, owner: repo.owner, name: repo.name))
                    } else {
                        model.select(row)
                    }
                } label: {
                    UnifiedRepoRow(
                        card: repo.asCardData(
                            registry: dependencies.starredRegistry, isInLibrary: library[row.id] == .inLibrary,
                            openSSFScore: dependencies.openSSFScoreStore.badge(for: row.id),
                            healthBadge: dependencies.repoHealthStore.badge(for: row.id)
                        ),
                        isSelected: selection.isActive ? selection.contains(ghRepoId: row.id) : model.selected?.id == row.id,
                        selectionNamespace: selection.isActive ? nil : selectionSpace,
                        xProjectsEvidence: row
                    )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .listRowReveal(index: index, snapshotID: model.presentationID, replayAfterSnapshotCommit: true)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .automaticListPagination(appearingIndex: index)
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds()
        .scrollContentBackground(.hidden)
        .automaticListPagination(visibleItemCount: model.rows.count, loadedItemCount: model.rows.count,
                                 hasMore: expected == model.request && model.nextOffset != nil && !model.appendFailed,
                                 isLoading: model.loading, identity: "x-projects-\(expected?.hashValue ?? 0)") {
            guard let expected, expected == request else { return }
            await append(expected)
        }
        .refreshable { await refresh() }
    }

    @ViewBuilder private var retryFooter: some View {
        if let request {
            let retryAppend = model.appendFailed && request == model.request
            if retryAppend || model.failedRequest == request {
                Divider()
                Button("action.retry") {
                    Task {
                        if retryAppend {
                            await append(request)
                        } else {
                            await loadFirst(request)
                        }
                    }
                }
                .disabled(model.loading)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, ManageListFilterBarMetrics.horizontalPadding)
                .padding(.vertical, 6)
            }
        }
    }

    private func loadFirst(_ request: XProjectsListRequest) async {
        await model.update(request, openFirst: settings.openFirstDetailOnCategoryChange) { offset, repoID in
            try await store.repository.page(key: request.key, query: request.query, offset: offset, repoID: repoID)
        }
    }

    private func append(_ request: XProjectsListRequest) async {
        await model.append(request) { offset in
            try await store.repository.page(key: request.key, query: request.query, offset: offset)
        }
    }

    private func refresh() async {
        guard canRefresh else { return }
        _ = try? await store.refresh(force: true)
        if let request, model.request != request || model.failedRequest == request { await loadFirst(request) }
    }

    private struct LibraryRequest: Hashable {
        let ids: [Int64]
        let database: UInt64
        let revision: Int
    }

    private func loadCardSignals() async {
        let scope = dependencies.databaseScopeRevision
        let revision = libraryRevision
        let ids = model.rows.map(\.id)
        let missing = ids.filter { library[$0] == nil }
        guard !missing.isEmpty else { return }
        async let states = try? dependencies.repoNoteRepository.fetchLibraryStateMap(repoIds: missing)
        async let scores: Void = dependencies.openSSFScoreStore.loadCachedScores(for: missing)
        async let health: Void = dependencies.repoHealthStore.loadCachedSnapshots(for: missing)
        let current = await states
        guard !Task.isCancelled, scope == dependencies.databaseScopeRevision, revision == libraryRevision else { return }
        for id in missing { library[id] = current?[id] ?? .outsideLibrary }
        _ = await (scores, health)
    }
}
