//
//  活动中的 Gist 集合和独立详情。导航与标题由主窗口承载，正文沿用受限的共享阅读器。
//

import AppKit
import SwiftUI

extension GistCollection {
    var title: LocalizedStringKey { self == .mine ? "gist.list.mine" : "gist.list.starred" }
    var localizedTitle: String { self == .mine ? String.l10n("gist.list.mine") : String.l10n("gist.list.starred") }
}

extension GistError {
    var title: LocalizedStringKey {
        switch self {
        case .invalidID: "gist.error.invalidLink"
        case .notSignedIn: "settings.privacy.github.account.signedOut"
        case .expired: "network.error.unauthorized"
        case .missingScope, .forbidden: "gist.error.permission"
        case .unavailable, .notOwner: "gist.error.unavailable"
        case .network: "gist.error.offline"
        case .rateLimited: "gist.error.rateLimit"
        case .fileUnavailable, .fileTooLarge: "gist.error.file"
        case .incomplete: "gist.error.incomplete"
        case .invalidName: "gist.error.fileName"
        case .duplicateName: "gist.error.duplicateName"
        case .emptyFiles: "gist.editor.keepFile"
        case .conflict: "gist.error.conflict"
        case .busy, .accountChanged: "gist.error.busy"
        case .uncertainCreate: "gist.error.uncertainCreate"
        case .uncertainChange: "gist.error.uncertainChange"
        case .invalidResponse, .localStorage, .rejected: "gist.error.generic"
        }
    }

    var requiresAuthorization: Bool {
        self == .missingScope || self == .forbidden || self == .expired
    }
}

/// 集合支持实际缓存分页与本地搜索。首屏就绪后保留滚动与选中身份。
struct GistCollectionView: View {
    @Bindable var model: GistWorkspace
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var scale
    @Namespace private var selection
    @State private var searchExpanded = false
    @State private var searchDraft = ""
    @State private var isOpeningLink = false
    @State private var isPreparingGist = false
    @State private var pendingCreation: (scope: UInt64, details: GistCreationDetails?)?
    @State private var window = WorkspaceSceneWindowReference()

    var body: some View {
        let key = model.listKey
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let issue = model.listError, issue != .notSignedIn {
                VStack(alignment: .leading, spacing: 8) {
                    Text(issue.title).font(scale.font(.caption)).foregroundStyle(.secondary)
                    if model.matchesList, let refreshedAt = model.refreshedAt {
                        Text(String(format: String.l10n("activity.lastRefreshedFormat"), locale: locale,
                                    RelativeTimeText.pastEvent(refreshedAt, locale: locale)))
                            .font(scale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                    }
                    if issue.requiresAuthorization {
                        GistAuthorizationActions()
                    } else {
                        Button("action.retry") { Task { await model.refresh() } }
                            .controlSize(.small)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            MiddleListPresentation(
                showsSkeleton: isSignedIn && model.listError == nil && !model.service.isChangingAccount
                    && (!model.loadedFirstPage || !model.matchesList || (model.rows.isEmpty && model.refreshingCollection == model.collection))
            ) {
                if model.matchesList && !model.rows.isEmpty {
                    list(key)
                } else {
                    empty
                }
            }
        }
        .background(WorkspaceSceneWindowReader(reference: window, minimumContentSize: nil))
        .task(id: key) {
            if isSignedIn && !model.service.isChangingAccount {
                await model.loadList(key, autoSelect: dependencies.settings.openFirstDetailOnCategoryChange)
            }
        }
        .task(id: activation) {
            if isSignedIn && !model.service.isChangingAccount {
                await model.activate(credentialRevision: dependencies.authSession.gistCredentialRevision)
            }
        }
        .onChange(of: model.service.scopeRevision) { _, _ in
            searchDraft = ""
            searchExpanded = false
            isOpeningLink = false
            pendingCreation = nil
            isPreparingGist = false
        }
        .sheet(isPresented: $isOpeningLink) {
            GistLinkSheet(model: model)
                .appLocaleEnvironment()
        }
        .sheet(isPresented: $isPreparingGist, onDismiss: continueCreating) {
            GistCreationSheet { details in
                pendingCreation?.details = details
                isPreparingGist = false
            }
            .appLocaleEnvironment()
        }
    }

    private var isSignedIn: Bool { dependencies.authSession.state.user != nil }
    private var activation: String {
        "\(dependencies.authSession.state.user?.id ?? 0):\(model.service.scopeRevision):\(model.service.isChangingAccount):\(model.collection.rawValue):\(dependencies.authSession.gistCredentialRevision)"
    }

    private var toolbar: some View {
        QuickSearchToolbarContent(
            isExpanded: $searchExpanded, draft: $searchDraft, committedQuery: model.query,
            placeholder: "list.quickSearch.activityPlaceholder",
            onSubmit: { model.query = $0.trimmingCharacters(in: .whitespacesAndNewlines) },
            onClear: { model.query = "" }
        ) {
            Picker("activity.category.gist", selection: Binding(get: { model.collection }, set: model.switchCollection)) {
                ForEach(GistCollection.allCases, id: \.self) { collection in Text(collection.title).tag(collection) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Picker("activity.sort.newest", selection: $model.timeSort) {
                ForEach(ActivityTimeSort.allCases) { sort in Text(sort.titleKey).tag(sort) }
            }
            .labelsHidden()
            Spacer(minLength: 0)
            SyncIconButton(isRefreshing: model.refreshingCollection == model.collection,
                           disabled: !isSignedIn || model.refreshingCollection != nil,
                           tooltip: String.l10n("action.retry")) {
                Task { await model.refresh() }
            }
            Button { isOpeningLink = true } label: {
                Label("gist.link.open", systemImage: "link").labelStyle(.iconOnly)
            }
            .help(Text("gist.link.open"))
            .disabled(!isSignedIn)
            Button(action: create) {
                Label("gist.editor.new", systemImage: "plus").labelStyle(.iconOnly)
            }
            .help(Text("gist.editor.new"))
            .disabled(!model.canWrite)
        }
        .controlSize(.small)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    private func list(_ key: GistWorkspace.ListKey) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, document in
                    Button { model.selectListItem(document.id) } label: { row(document) }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityAddTraits(model.selectedID == document.id ? .isSelected : [])
                    .listRowReveal(index: index, snapshotID: key.collection.hashValue)
                    .automaticListPagination(appearingIndex: index)
                }
                if let error = model.appendError {
                    Text(error.title).foregroundStyle(.secondary)
                    Button("action.retry") { Task { await model.append(key) } }
                }
            }
            .padding(10)
        }
        .automaticListPagination(
            visibleItemCount: model.rows.count, loadedItemCount: model.rows.count,
            hasMore: model.publishedListKey == key && model.hasMore && model.appendError == nil,
            isLoading: model.isAppending,
            identity: "\(key.scope):\(key.cache):\(key.fileCache):\(key.collection.rawValue):\(key.query):\(key.newestFirst)"
        ) { await model.append(key) }
    }

    private func row(_ document: GistDocument) -> some View {
        let first = document.fileNames.first
        let language = first.flatMap { document.files[$0]?.language }
        let accent = GistFileIcon.accent(fileName: first ?? "", language: language)
        let content = HStack(spacing: 12) {
            GistFileIconTile(fileName: first ?? "", size: 40, accent: accent)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(verbatim: document.title)
                        .font(scale.font(.body, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if let date = document.date {
                        Text(date, format: .dateTime.month().day().hour().minute().locale(locale))
                            .font(scale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                if let first, first != document.title {
                    Text(verbatim: first).font(scale.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 5) {
                    GistVisibilityLabel(isPublic: document.public, isPill: true)
                    if document.truncated != true {
                        MetaBadge(systemImage: "doc",
                                  text: String(format: String.l10n("gist.file.count"), locale: locale, document.files.count),
                                  tint: .secondary)
                    }
                    if let language {
                        LanguageBadge(language: language, style: .full, maximumWidth: scale.scaled(100))
                    }
                    Spacer(minLength: 0)
                }
                .lineLimit(1)
                .clipped()
            }
        }
        return RepoRowSurface(isSelected: model.selectedID == document.id, accentColor: accent,
                              selectionNamespace: selection) {
            content
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(emptyTitle, systemImage: "chevron.left.forwardslash.chevron.right")
        } actions: {
            if !isSignedIn {
                Button("action.login") { dependencies.authSession.requestLoginSheet() }
            } else if !model.query.isEmpty {
                Button("general.close") { model.query = ""; searchDraft = "" }
            } else if model.listError == nil, model.collection == .mine {
                Button("gist.editor.new", action: create).disabled(!model.canWrite)
            } else if model.listError == nil {
                Button("gist.link.open") { isOpeningLink = true }
            }
        }
    }

    private var emptyTitle: LocalizedStringKey {
        if !isSignedIn { return "settings.privacy.github.account.signedOut" }
        if !model.query.isEmpty { return "list.quickSearch.empty" }
        return model.collection == .mine ? "gist.list.emptyMine" : "gist.list.emptyStarred"
    }

    private func create() {
        pendingCreation = (model.service.scopeRevision, nil)
        isPreparingGist = true
    }

    /// 等轻量 sheet 退场再挂固定工作区，并用原账号作用域确认交接。
    private func continueCreating() {
        guard let pending = pendingCreation else { return }
        pendingCreation = nil
        guard let details = pending.details, model.canWrite, pending.scope == model.service.scopeRevision else { return }
        GistEditorWindow.present(.new(details), parent: window.window, dependencies: dependencies)
    }
}

/// 当前选中 Gist 和文件各有请求身份。复制使用当下完整原文，保留换行与缩进。
struct GistDetailView: View {
    @Bindable var model: GistWorkspace
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var scale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var fileSelection
    @State private var window = WorkspaceSceneWindowReference()
    @State private var pendingDelete: GistDocument?
    @State private var presented: Presentation?
    @State private var isBodyVisible = false
    @State private var isReaderVisible = true
    @State private var departure: UUID?
    @State private var readyMarkdown: String?

    /// Hero 下方的展示快照。旧文件清单、正文和状态一起保留到退场完成。
    private struct Presentation: Equatable {
        let file: GistWorkspace.FileKey
        let fileText: String?
        let fileError: GistError?
        let waitsForFile: Bool
        let detailError: GistError?
        let mutationError: GistError?
        let lastReadAt: Date?

        var document: GistDocument? { file.document }

        var waitsForBody: Bool {
            if document == nil { return detailError == nil }
            return waitsForFile && fileText == nil
        }

        var markdown: String? {
            guard let name = file.name, let fileText,
                  document?.files[name]?.language == "Markdown"
                    || ["md", "markdown"].contains((name as NSString).pathExtension.lowercased())
            else { return nil }
            return fileText
        }
    }

    private var currentPresentation: Presentation {
        let file = model.fileKey
        let fileResolved = model.resolvedFile == file
        return Presentation(
            file: file, fileText: fileResolved ? model.fileText : nil, fileError: model.fileError,
            waitsForFile: file.document != nil && file.name != nil && (!fileResolved || model.isDownloading),
            detailError: model.detailError, mutationError: model.mutationError,
            lastReadAt: model.lastReadAt
        )
    }

    private var contentAnimation: Animation {
        .easeOut(duration: reduceMotion ? 0.06 : 0.12)
    }

    var body: some View {
        let key = model.detailKey
        let incoming = currentPresentation
        let isChangingAccount = model.service.isChangingAccount
        let hero = model.heroDocument
        let heroFileName = model.selectedFileName ?? hero?.fileNames.first ?? ""
        let heroAccent = hero.map {
            GistFileIcon.accent(fileName: heroFileName, language: $0.files[heroFileName]?.language, fallback: .accentColor)
        } ?? .clear
        VStack(spacing: 0) {
            if let hero {
                header(hero, fileName: heroFileName, accent: heroAccent, isStarred: model.isStarred)
                Divider()
            }
            if key.id == nil || isChangingAccount {
                ContentUnavailableView("gist.detail.select", systemImage: "doc.text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                detailBody(key)
            }
        }
        .clipped()
        // 渐变与 Hero 共用选中行的数据，绘制在裁剪层外才能延伸到透明工具栏。
        .background(alignment: .top) {
            DetailHeroTintBackground(tint: heroAccent)
                .repositorySelectionAnimation(value: heroAccent)
        }
        .background(WorkspaceSceneWindowReader(reference: window, minimumContentSize: nil))
        .task(id: key) { await model.loadDetail(key) }
        .task(id: incoming.file) { await model.loadFile(incoming.file) }
        .onChange(of: incoming, initial: true) { _, snapshot in updatePresentation(snapshot) }
        .onChange(of: isChangingAccount) { _, _ in updatePresentation(currentPresentation) }
        .onChange(of: dependencies.authSession.gistCredentialRevision) { _, _ in model.retryDetail() }
        .onChange(of: model.service.scopeRevision) { _, _ in pendingDelete = nil }
        .alert("gist.delete.title", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { document in
            Button("common.delete", role: .destructive) { Task { await model.delete(document) } }
            Button("common.cancel", role: .cancel) {}
        } message: { document in
            let files = document.truncated == true
                ? String.l10n("gist.error.incomplete")
                : String(format: String.l10n("gist.file.count"), locale: locale, document.files.count)
            Text(verbatim: "\(document.title)\n\(files)\n\(String.l10n("gist.delete.message"))")
        }
    }

    private func detailBody(_ key: GistWorkspace.DetailKey) -> some View {
        let displayed = presented.flatMap { $0.file.detail.scope == key.scope ? $0 : nil }
        let canInteract = isBodyVisible && displayed?.file.detail.id == key.id
        return ZStack(alignment: .topLeading) {
            Group {
                if let displayed {
                    content(displayed)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(isBodyVisible ? 1 : 0)
            .blur(radius: reduceMotion || isBodyVisible ? 0 : 10)
            .disabled(!canInteract)
            .allowsHitTesting(canInteract)
            .accessibilityHidden(!canInteract)

            if departure == nil, !isBodyVisible {
                bodySkeleton
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .clipped()
    }

    /// 请求立刻随选择切换。旧正文退场后读取最后的选择，再交接阅读器的展示快照。
    private func updatePresentation(_ incoming: Presentation) {
        let hasSelection = !model.service.isChangingAccount && incoming.file.detail.id != nil
        if !hasSelection || (presented != nil && presented?.file.detail.scope != incoming.file.detail.scope) {
            departure = nil
            presented = nil
            readyMarkdown = nil
            isBodyVisible = false
            isReaderVisible = true
        }
        guard hasSelection, departure == nil else { return }

        if isBodyVisible, let previous = presented {
            let changesGist = previous.file.detail.id != incoming.file.detail.id
            let changesFile = previous.document != nil && incoming.document != nil
                && previous.file.name != incoming.file.name
            if changesGist || (isReaderVisible && changesFile) {
                fadeOut(entireBody: changesGist)
                return
            }
        }

        // 保持阅读器挂载直到目标正文可交接。同一份已渲染 Markdown 可以继续用它的就绪状态。
        let isVisible = isBodyVisible && isReaderVisible
        guard isVisible || !incoming.waitsForBody else { return }
        if incoming.waitsForFile, incoming.file.name == presented?.file.name, presented?.fileText != nil { return }
        if presented?.markdown != incoming.markdown { readyMarkdown = nil }
        presented = incoming
        if !isVisible, incoming.markdown == nil || readyMarkdown == incoming.markdown {
            withAnimation(contentAnimation) {
                isBodyVisible = true
                isReaderVisible = true
            }
        }
    }

    /// 切 Gist 交接 Hero 以下的内容，切文件只交接正文；一次切换只播放一层过渡。
    private func fadeOut(entireBody: Bool) {
        let animationID = UUID()
        departure = animationID
        withAnimation(contentAnimation, completionCriteria: .removed) {
            if entireBody {
                isBodyVisible = false
            } else {
                isReaderVisible = false
            }
        } completion: {
            guard departure == animationID else { return }
            departure = nil
            if entireBody { isReaderVisible = true }
            updatePresentation(currentPresentation)
        }
    }

    private func canUseFile(_ snapshot: Presentation) -> Bool {
        isReaderVisible && snapshot.file.detail.id == model.selectedID && snapshot.file.name == model.selectedFileName
    }

    @ViewBuilder
    private func content(_ snapshot: Presentation) -> some View {
        if let document = snapshot.document {
            detail(document, snapshot: snapshot)
        } else if let error = snapshot.detailError {
            ContentUnavailableView {
                Label(error.title, systemImage: "exclamationmark.circle")
            } actions: {
                if error.requiresAuthorization { GistAuthorizationActions() }
                Button("action.retry", action: model.retryDetail)
            }
        } else {
            bodySkeleton
        }
    }

    private var bodySkeleton: some View {
        VStack(spacing: 0) {
            ListLoadingSkeleton(rowCount: 1, rowHeight: 43)
                .padding(.horizontal, 6)
            Divider()
            ReadmeSkeletonView()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func detail(_ document: GistDocument, snapshot: Presentation) -> some View {
        VStack(spacing: 0) {
            if let error = snapshot.mutationError ?? snapshot.detailError {
                HStack {
                    Text(error.title).foregroundStyle(.secondary).lineLimit(2)
                    if error.requiresAuthorization { GistAuthorizationActions() }
                    Spacer(minLength: 0)
                    Button("action.retry", action: model.retryDetail).controlSize(.small)
                }
                .font(scale.font(.caption))
                .padding(10)
                Divider()
            }
            files(document, snapshot: snapshot)
            Divider()
            if document.truncated == true {
                Text("gist.error.incomplete").font(scale.font(.caption)).foregroundStyle(.secondary).padding(8)
            }
            reader(document, snapshot: snapshot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(isReaderVisible ? 1 : 0)
                .blur(radius: reduceMotion || isReaderVisible ? 0 : 10)
                .disabled(!canUseFile(snapshot))
                .allowsHitTesting(canUseFile(snapshot))
                .accessibilityHidden(!canUseFile(snapshot))
                .overlay {
                    if isBodyVisible, !isReaderVisible, departure == nil {
                        ReadmeSkeletonView()
                            .transition(.opacity)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .clipped()
            if let readAt = snapshot.lastReadAt {
                Divider()
                HStack {
                    Label {
                        Text(readAt, format: .relative(presentation: .named).locale(locale))
                    } icon: { Image(systemName: "clock") }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 26)
                .font(scale.font(.captionSmall))
                .foregroundStyle(.secondary)
            }
        }
    }

    private func header(_ document: GistDocument, fileName: String, accent: Color, isStarred: Bool?) -> some View {
        let title = Text(verbatim: document.title).font(scale.font(.workspaceTitle)).lineLimit(2)
        let controls = actions(document, isStarred: isStarred)
        return HStack(alignment: .top, spacing: 12) {
            GistFileIconTile(fileName: fileName, size: 44, accent: accent)
            VStack(alignment: .leading, spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        title
                        Spacer(minLength: 0)
                        controls
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        title
                        controls.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                heroMetadata(document, language: document.files[fileName]?.language)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heroMetadata(_ document: GistDocument, language: String?) -> some View {
        let typeBadges = HStack(spacing: 6) {
            GistVisibilityLabel(isPublic: document.public, isPill: true)
            if let language, !language.isEmpty {
                LanguageBadge(language: language, style: .full, maximumWidth: scale.scaled(120))
            }
        }
        let fileBadges = HStack(spacing: 6) {
            if document.truncated != true {
                MetaBadge(
                    systemImage: "doc",
                    text: String(format: String.l10n("gist.file.count"), locale: locale, document.files.count),
                    tint: .secondary
                )
            }
            if let date = document.date {
                MetaBadge(systemImage: "clock", text: RelativeTimeText.pastEvent(date, locale: locale), tint: .secondary)
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                typeBadges
                fileBadges
            }
            VStack(alignment: .leading, spacing: 4) {
                typeBadges
                fileBadges
            }
        }
    }

    private func actions(_ document: GistDocument, isStarred: Bool?) -> some View {
        let canMutate = model.document?.id == document.id && model.canWrite && !model.isWorking
        return HStack(spacing: 8) {
            if model.service.owns(document) {
                Button {
                    GistEditorWindow.present(.existing(document), parent: window.window, dependencies: dependencies)
                } label: {
                    heroActionLabel("gist.editor.edit", systemImage: "pencil", iconOnly: true)
                }
                .help("gist.editor.edit")
                .pressableHover(scale: 1)
                .disabled(!canMutate || !model.canEdit(document))
                Button(role: .destructive) {
                    pendingDelete = document
                } label: {
                    heroActionLabel("common.delete", systemImage: "trash", iconOnly: true)
                }
                .help("common.delete")
                .pressableHover(scale: 1)
                .disabled(!canMutate)
            } else {
                let starred = isStarred == true
                Button {
                    Task { await model.toggleStar(document) }
                } label: {
                    heroActionLabel(starred ? "gist.star.remove" : "gist.star.add", systemImage: starred ? "star.fill" : "star")
                }
                .pressableHover(scale: 1)
                .disabled(!canMutate || isStarred == nil)
            }
            if let url = document.url {
                Link(destination: url) {
                    heroActionLabel("GitHub", systemImage: "arrow.up.right.square")
                }
                .pressableHover(scale: 1)
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .fixedSize(horizontal: true, vertical: false)
    }

    /// 胶囊放在 label 内，让图标与整块按钮表面共享命中范围及原生无障碍名称。
    private func heroActionLabel(_ title: LocalizedStringKey, systemImage: String, iconOnly: Bool = false) -> some View {
        let label = Label(title, systemImage: systemImage)
        return Group {
            if iconOnly {
                label.labelStyle(.iconOnly).frame(minWidth: 28)
            } else {
                label.padding(.horizontal, 10)
            }
        }
        .font(scale.font(.caption, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(minHeight: 28)
        .heroActionIconSurface(colorScheme: colorScheme)
        .contentShape(Capsule())
    }

    private func files(_ document: GistDocument, snapshot: Presentation) -> some View {
        let selectedFile = model.selectedID == document.id ? model.selectedFileName : snapshot.file.name
        return HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(document.fileNames, id: \.self) { name in
                        let isSelected = selectedFile == name
                        Button { model.chooseFile(name) } label: {
                            HStack(spacing: 5) {
                                GistFileIcon(fileName: name, size: 13)
                                Text(verbatim: name).lineLimit(1)
                            }
                        }
                        .tint(isSelected ? Color.accentColor : nil)
                        .overlay {
                            Color.clear
                                .listRowSurface(isSelected: isSelected, selectionNamespace: fileSelection, cornerRadius: 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.never)
            if let text = snapshot.fileText {
                CopyFeedbackButton(performCopy: {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(text, forType: .string)
                }, tooltip: "gist.file.copy") { copied in
                    Image(systemName: copied ? "checkmark.circle.fill" : "document.on.document")
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .accessibilityLabel(Text("gist.file.copy"))
                }
                .disabled(!canUseFile(snapshot))
                .id("\(document.id)/\(snapshot.file.name ?? "")")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: 43)
    }

    @ViewBuilder
    private func reader(_ document: GistDocument, snapshot: Presentation) -> some View {
        let key = snapshot.file
        if let text = snapshot.fileText, let name = key.name {
            if let markdown = snapshot.markdown {
                MarkdownDocumentWebView(
                    markdown: markdown, resourcePolicy: .localTextOnly, bodyBaseline: .compact,
                    presentsLoadingState: isBodyVisible && isReaderVisible
                ) { readySource in
                    guard snapshot.file.detail.scope == model.service.scopeRevision,
                          presented?.file == snapshot.file, presented?.markdown == readySource else { return }
                    readyMarkdown = readySource
                    updatePresentation(currentPresentation)
                }
            } else {
                let size = MarkdownTypography.bodyFontSize(
                    scale: scale, adjustment: dependencies.settings.readmeFontSizeAdjustment, baseline: .compact
                )
                RepoFileSourcePreview(
                    text: text, editingFont: .monospacedSystemFont(ofSize: size, weight: .regular),
                    syntax: GistFileSyntax.resolve(fileName: name, language: document.files[name]?.language, text: text),
                    showsLineNumbers: false
                )
                    .id("\(document.id)/\(name)")
                    .padding(8)
            }
        } else if snapshot.waitsForFile {
            ReadmeSkeletonView()
        } else {
            ContentUnavailableView {
                Label(snapshot.fileError?.title ?? "gist.file.unloaded", systemImage: "doc.text")
            } actions: {
                if let name = key.name, document.files[name]?.supportsText == true {
                    Button("gist.file.load") { Task { await model.loadFile(key, fetch: true) } }
                }
                if let url = document.url { Link("GitHub", destination: url) }
            }
        }
    }
}

/// 用同一个可见性标签呈现创建、详情和列表。Secret 是 GitHub 的产品术语。
struct GistVisibilityLabel: View {
    let isPublic: Bool
    var isPill = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var scale

    var body: some View {
        let key = isPublic ? "gist.visibility.public" : "gist.visibility.secret"
        let symbol = isPublic ? "globe" : "lock"
        let label = Label(LocalizedStringKey(key), systemImage: symbol).lineLimit(1)
        if isPill {
            let tint = Color(nsColor: isPublic ? .systemGreen : .systemOrange)
            label
                .font(scale.font(.captionSmall))
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(tint.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(tint.opacity(colorScheme == .dark ? 0.36 : 0.24), lineWidth: 1)
                }
                .fixedSize(horizontal: true, vertical: false)
        } else {
            label
        }
    }
}

/// 链接读失败时保留用户输入；只有 GitHub 证实可访问才关闭面板。
private struct GistLinkSheet: View {
    let model: GistWorkspace
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var input = ""
    @State private var error: GistError?
    @State private var isOpening = false
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("gist.link.open").font(.headline)
                Spacer()
                SheetCloseButton { dismiss() }
            }
            TextField("gist.link.placeholder", text: $input)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(open)
            if let error {
                Text(error.title).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if error.requiresAuthorization { GistAuthorizationActions() }
            }
            HStack {
                Spacer()
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("gist.link.open", action: open)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isOpening || input.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
        .defaultFocus($focused, true)
        .onChange(of: dependencies.authSession.gistCredentialRevision) { _, _ in
            if error?.requiresAuthorization == true { open() }
        }
        .onDisappear { request?.cancel() }
    }

    private func open() {
        guard !isOpening, !input.isEmpty else { return }
        isOpening = true
        error = nil
        let value = input
        request = Task {
            defer { isOpening = false }
            do {
                try await model.open(value)
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = GistWorkspace.error(error)
            }
        }
    }
}
