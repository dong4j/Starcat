//
// X Projects reuses the main window repo-card, toolbar and scrolling primitives.
//

import SwiftUI

struct XProjectsView: View {
    let model: XProjectsListModel
    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Namespace private var selectionSpace
    @State private var draft = XProjectsQuery()
    @State private var showsFilters = false
    @State private var searchExpanded = false
    @State private var searchDraft = ""
    @State private var library: [Int64: LibraryState] = [:]
    @State private var libraryRevision = 0

    private var store: XProjectsStore { dependencies.xProjectsStore }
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
        .task(id: store.providerID) {
            guard !store.refreshing else { return }
            _ = try? await store.refresh(force: false)
        }
        .task(id: request) {
            guard let request else { return }
            await loadFirst(request)
        }
        .task(id: LibraryRequest(ids: model.rows.map(\.id), database: dependencies.databaseScopeRevision, revision: libraryRevision)) {
            await loadCardSignals()
        }
        .onChange(of: dependencies.databaseScopeRevision) { library.removeAll() }
        .onReceive(NotificationCenter.default.publisher(for: .repoLibraryStateDidChange)) { _ in
            library.removeAll()
            libraryRevision &+= 1
        }
        .onDisappear { model.query.search = "" }
        .starcatRefreshCommand(pane: .list, identity: "x-projects", title: String.l10n("commands.actions.refreshCurrentList"),
                               isEnabled: !store.refreshing) {
            Task { await refresh() }
        }
    }

    private var showsSkeleton: Bool {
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
            Text("linuxdo.catalog.recentPromotion")
                .font(interfaceScale.font(.caption))
                .lineLimit(1)
                .foregroundStyle(.secondary)
            Button {
                draft = model.query
                showsFilters = true
            } label: {
                Label("xProjects.filter.title", systemImage: model.query.authorID != nil || model.query.language != nil
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    .lineLimit(1)
            }
            .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
                filters.appLocaleEnvironment()
            }
            Spacer().layoutPriority(AdaptiveToolbarStatusText.spacerPriority)
            if let stamp = dataTime {
                AdaptiveToolbarStatusText(text: stamp).font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
            }
            SyncIconButton(isRefreshing: store.refreshing, disabled: store.refreshing,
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

    private var filters: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("xProjects.filter.title").font(interfaceScale.font(.panelTitle, weight: .semibold))
            Picker("xProjects.filter.account", selection: $draft.authorID) {
                Text("general.all").tag(nil as String?)
                ForEach(store.summary?.accounts ?? []) { account in
                    Text("@\(account.handle)").tag(Optional(account.id))
                }
            }
            Picker("list.filter.language", selection: $draft.language) {
                Text("general.all").tag(nil as String?)
                ForEach(store.summary?.languages ?? [], id: \.self) { language in
                    Text(verbatim: language).tag(Optional(language))
                }
            }
            HStack {
                Button("list.filter.reset") { applyFilters(XProjectsQuery(search: model.query.search)) }
                Spacer()
                Button("action.apply") { applyFilters(draft) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 300 * interfaceScale.multiplier)
    }

    private func applyFilters(_ query: XProjectsQuery) {
        model.query = query
        showsFilters = false
    }

    @ViewBuilder private var result: some View {
        if store.summary == nil || (!showsCurrentQuery && model.failedRequest == request) {
            ContentUnavailableView {
                Label("error.loadFailed", systemImage: "exclamationmark.triangle")
            } description: {
                Text("xProjects.catalog.unavailable")
            } actions: {
                Button("action.retry") { Task { await refresh() } }
            }
        } else if showsCurrentQuery {
            if store.failed || model.failedRequest == request {
                Text("explore.cacheFallback.warning")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            if model.rows.isEmpty {
                if model.request?.key == store.summary?.metadata.key && store.summary?.metadata.total == 0 {
                    ContentUnavailableView("xProjects.catalog.empty", systemImage: "tray")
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
            } else {
                list
                countFooter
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

    private var countFooter: some View {
        HStack {
            Text(String(format: String.l10n("xProjects.catalog.loaded"), locale: locale, model.rows.count, model.matchedTotal))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
            Spacer()
            if model.appendFailed, let request, request == model.request {
                Button("action.retry") { Task { await append(request) } }
            } else if let request, request == model.failedRequest {
                Button("action.retry") { Task { await loadFirst(request) } }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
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
