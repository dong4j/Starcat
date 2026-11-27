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
                    Button { model.select(document.id) } label: {
                        RepoRowSurface(isSelected: model.selectedID == document.id, selectionNamespace: selection,
                                       rowIndex: index) {
                            row(document)
                        }
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityAddTraits(model.selectedID == document.id ? .isSelected : [])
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
        return HStack(spacing: 12) {
            GistFileIcon(fileName: first ?? "", size: 23)
                .frame(width: scale.scaled(40), height: scale.scaled(40))
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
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
    @State private var window = WorkspaceSceneWindowReference()
    @State private var pendingDelete: GistDocument?

    var body: some View {
        let key = model.detailKey
        let file = model.fileKey
        Group {
            if let document = model.document {
                detail(document, file: file)
            } else if let error = model.detailError {
                ContentUnavailableView {
                    Label(error.title, systemImage: "exclamationmark.circle")
                } actions: {
                    if error.requiresAuthorization { GistAuthorizationActions() }
                    Button("action.retry", action: model.retryDetail)
                }
            } else if key.id != nil {
                ReadmeSkeletonView()
            } else {
                ContentUnavailableView("gist.detail.select", systemImage: "doc.text")
            }
        }
        .stableDetailTransition(value: key)
        .background(WorkspaceSceneWindowReader(reference: window, minimumContentSize: nil))
        .task(id: key) { await model.loadDetail(key) }
        .task(id: file) { await model.loadFile(file) }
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

    private func detail(_ document: GistDocument, file: GistWorkspace.FileKey) -> some View {
        VStack(spacing: 0) {
            header(document)
            Divider()
            if let error = model.mutationError ?? model.detailError {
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
            files(document, key: file)
            Divider()
            if document.truncated == true {
                Text("gist.error.incomplete").font(scale.font(.caption)).foregroundStyle(.secondary).padding(8)
            }
            reader(document, key: file)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .stableDetailTransition(value: file.name)
            if let readAt = model.lastReadAt {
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

    private func header(_ document: GistDocument) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: document.title).font(scale.font(.workspaceTitle)).lineLimit(2)
                    HStack(spacing: 10) {
                        if let author = document.owner?.login {
                            Text(verbatim: "@\(author)").lineLimit(1)
                        }
                        GistVisibilityLabel(isPublic: document.public)
                    }
                    .font(scale.font(.caption)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                actions(document)
            }
            HStack(spacing: 14) {
                if document.truncated != true {
                    Label {
                        Text(String(format: String.l10n("gist.file.count"), locale: locale, document.files.count))
                    } icon: { Image(systemName: "doc") }
                }
                if let date = document.date {
                    Label { Text(date, format: .relative(presentation: .named).locale(locale)) }
                    icon: { Image(systemName: "clock") }
                }
            }
            .font(scale.font(.caption))
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actions(_ document: GistDocument) -> some View {
        HStack(spacing: 6) {
            if model.service.owns(document) {
                Button {
                    GistEditorWindow.present(.existing(document), parent: window.window, dependencies: dependencies)
                } label: {
                    Label("gist.editor.edit", systemImage: "pencil").labelStyle(.iconOnly)
                }
                .help(Text("gist.editor.edit"))
                .disabled(!model.canEdit(document) || model.isWorking)
                Button(role: .destructive) { pendingDelete = document } label: {
                    Label("common.delete", systemImage: "trash").labelStyle(.iconOnly)
                }
                .help(Text("common.delete"))
                .disabled(!model.canWrite || model.isWorking)
            } else {
                let starred = model.isStarred == true
                Button { Task { await model.toggleStar(document) } } label: {
                    Label(starred ? "gist.star.remove" : "gist.star.add", systemImage: starred ? "star.fill" : "star")
                }
                .disabled(!model.canWrite || model.isWorking || model.isStarred == nil)
            }
            if let url = document.url {
                Link(destination: url) { Label("GitHub", systemImage: "arrow.up.right.square") }
            }
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .labelStyle(.titleAndIcon)
    }

    private func files(_ document: GistDocument, key: GistWorkspace.FileKey) -> some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(document.fileNames, id: \.self) { name in
                        Button { model.chooseFile(name) } label: {
                            HStack(spacing: 5) {
                                GistFileIcon(fileName: name, size: 13)
                                Text(verbatim: name).lineLimit(1)
                            }
                        }
                        .tint(model.selectedFileName == name ? Color.accentColor : nil)
                        .accessibilityAddTraits(model.selectedFileName == name ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.never)
            if model.resolvedFile == key, let text = model.fileText {
                CopyFeedbackButton(performCopy: {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(text, forType: .string)
                }, tooltip: "gist.file.copy") { copied in
                    Image(systemName: copied ? "checkmark.circle.fill" : "document.on.document")
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .accessibilityLabel(Text("gist.file.copy"))
                }
                .id(key.name)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: 43)
    }

    @ViewBuilder
    private func reader(_ document: GistDocument, key: GistWorkspace.FileKey) -> some View {
        if model.resolvedFile == key, let text = model.fileText, let name = key.name {
            if document.files[name]?.language == "Markdown" || ["md", "markdown"].contains((name as NSString).pathExtension.lowercased()) {
                MarkdownDocumentWebView(markdown: text, resourcePolicy: .localTextOnly)
            } else {
                let size = MarkdownTypography.bodyFontSize(scale: scale, adjustment: dependencies.settings.readmeFontSizeAdjustment)
                RepoFileSourcePreview(
                    text: text, editingFont: .monospacedSystemFont(ofSize: size, weight: .regular),
                    syntax: GistFileSyntax.resolve(fileName: name, language: document.files[name]?.language, text: text),
                    showsLineNumbers: false
                )
                    .id(name)
                    .padding(8)
            }
        } else if key.name != nil && (model.isDownloading || model.resolvedFile != key) {
            ReadmeSkeletonView()
        } else {
            ContentUnavailableView {
                Label(model.fileError?.title ?? "gist.file.unloaded", systemImage: "doc.text")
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

    var body: some View {
        let key = isPublic ? "gist.visibility.public" : "gist.visibility.secret"
        let symbol = isPublic ? "globe" : "lock"
        if isPill {
            MetaBadge(systemImage: symbol, text: String.l10n(key), tint: .secondary)
        } else {
            Label(LocalizedStringKey(key), systemImage: symbol).lineLimit(1)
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
