//
//  新建和编辑共用 Skills 尺寸的 Gist 工作区。稳定的文件身份负责草稿、焦点和 GitHub 差量。
//

import AppKit
import SwiftUI

/// 进入工作区前确认的 Gist 信息。文件正文在随后打开的编辑器里输入。
struct GistCreationDetails {
    var description = ""
    var fileName = ""
    var isPublic = false
}

/// 工作区草稿独立于显示和缓存。失败、收起文件栏或换文件不会重新初始化正文。
@MainActor
@Observable
final class GistEditorSession {
    enum Source {
        case new(GistCreationDetails)
        case existing(GistDocument)
    }

    @MainActor
    struct File: Identifiable {
        let id = UUID()
        let viewport = RepoFileSourcePreview.Viewport()
        let originalName: String?
        let language: String?
        var name: String
        var originalText: String?
        var text: String?
        var error: GistError?

        var sourceLanguage: String? { originalName == name ? language : nil }
    }

    let original: GistDocument?
    let isPublic: Bool
    var description: String
    private(set) var files: [File]
    var selection: UUID
    var isConfirmingDiscard = false
    private(set) var error: GistError?
    private(set) var invalidFile: UUID?
    private(set) var isSaving = false
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private let workspace: GistWorkspace
    private let scope: UInt64

    init(source: Source, workspace: GistWorkspace) {
        self.workspace = workspace
        self.scope = workspace.service.scopeRevision
        let initial: [File]
        switch source {
        case .new(let details):
            original = nil
            description = details.description
            isPublic = details.isPublic
            initial = [File(originalName: nil, language: nil, name: details.fileName, text: "")]
        case .existing(let document):
            original = document
            description = document.description ?? ""
            isPublic = document.public
            let originals = document.fileNames.map { name in
                File(originalName: name, language: document.files[name]?.language, name: name)
            }
            initial = originals.isEmpty ? [File(originalName: nil, language: nil, name: "", text: "")] : originals
        }
        files = initial
        selection = initial[0].id
    }

    var isNew: Bool { original == nil }
    var selectedFile: File? { files.first { $0.id == selection } }
    var hasChanges: Bool {
        if let original {
            return description != (original.description ?? "") || files.count != original.files.count
                || files.contains { $0.name != $0.originalName || $0.text != $0.originalText }
        }
        return !description.isEmpty || isPublic || files.count != 1 || files.contains { !$0.name.isEmpty || $0.text != "" }
    }

    /// 在提示框确认时校验，避免无名或重名的空行进入草稿。
    func addFile(named name: String) throws {
        try GistPatch.validateName(name)
        try GistPatch.validateNames(files.map(\.name) + [name])
        let file = File(originalName: nil, language: nil, name: name, text: "")
        files.append(file)
        selection = file.id
    }

    func removeSelected() {
        guard files.count > 1, let index = index(of: selection) else { return }
        files.remove(at: index)
        selection = files[min(index, files.count - 1)].id
        invalidFile = nil
    }

    func rename(_ id: UUID, to name: String) throws {
        guard let index = index(of: id), files[index].name != name else { return }
        try GistPatch.validateName(name)
        try GistPatch.validateNames(files.filter { $0.id != id }.map(\.name) + [name])
        files[index].name = name
        if invalidFile == id {
            invalidFile = nil
            error = nil
        }
    }

    func editText(_ id: UUID, text: String) {
        if let index = index(of: id) { files[index].text = text }
    }

    /// 对未缓存的正文按需读取。取消只影响当前加载，已修改的文件不再回填。
    func load(_ id: UUID, retry: Bool = false) async {
        guard let document = original, let index = index(of: id), let name = files[index].originalName,
              files[index].text == nil, retry || files[index].error == nil else { return }
        files[index].error = nil
        do {
            let text = try await workspace.service.file(name, in: document)
            guard !Task.isCancelled, let index = self.index(of: id), files[index].text == nil,
                  scope == workspace.service.scopeRevision else { return }
            files[index].originalText = text
            files[index].text = text
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, let index = self.index(of: id), scope == workspace.service.scopeRevision {
                files[index].error = GistWorkspace.error(error)
            }
        }
    }

    func requestClose() {
        guard !isSaving else { return }
        if hasChanges { isConfirmingDiscard = true }
        else { onClose() }
    }

    func cancelForDismissal() { saveTask?.cancel() }

    /// 用稳定文件身份区分改名、移除及增加。共享服务复核所有权与远端版本。
    func save() {
        guard !isSaving, hasChanges else { return }
        error = nil
        invalidFile = nil
        if let problem = validationIssue() {
            selection = problem.id
            invalidFile = problem.id
            error = problem.error
            return
        }
        isSaving = true
        saveTask = Task {
            defer { isSaving = false }
            do {
                let result: GistDocument
                if let original {
                    guard let revision = original.editRevision else { throw GistError.incomplete }
                    let edits = makeEdits(original)
                    let description = self.description == (original.description ?? "") ? nil : self.description
                    result = try await workspace.service.update(try GistID(original.id), version: revision,
                                                                description: description, edits: edits)
                } else {
                    let newFiles = files.map { GistNewFile(name: $0.name, content: $0.text ?? "") }
                    result = try await workspace.service.create(description: description, isPublic: isPublic, files: newFiles)
                }
                try Task.checkCancellation()
                guard scope == workspace.service.scopeRevision else { return }
                workspace.didSave(result, created: isNew)
                onClose()
            } catch is CancellationError {
            } catch {
                self.error = GistWorkspace.error(error)
            }
        }
    }

    private func index(of id: UUID) -> Int? { files.firstIndex { $0.id == id } }

    private func validationIssue() -> (id: UUID, error: GistError)? {
        var names = Set<String>()
        for file in files {
            do {
                if file.originalName != file.name { try GistPatch.validateName(file.name) }
                if let text = file.text { try GistPatch.validateText(text) }
            } catch {
                return (file.id, GistWorkspace.error(error))
            }
            guard names.insert(file.name.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                return (file.id, .duplicateName)
            }
        }
        return nil
    }

    private func makeEdits(_ original: GistDocument) -> [GistFileEdit] {
        let retained = Set(files.compactMap(\.originalName))
        var edits = original.fileNames.filter { !retained.contains($0) }.map { GistFileEdit.remove(original: $0) }
        for file in files {
            if let name = file.originalName {
                let rename = name == file.name ? nil : file.name
                let content = file.text == file.originalText ? nil : file.text
                if rename != nil || content != nil { edits.append(.change(original: name, name: rename, content: content)) }
            } else {
                edits.append(.add(GistNewFile(name: file.name, content: file.text ?? "")))
            }
        }
        return edits
    }
}

/// 固定窗口在 SwiftUI 布局前确定宽高，并统一系统关闭、Esc 与底栏取消的路径。
@MainActor
enum GistEditorWindow {
    static func present(_ source: GistEditorSession.Source, parent: NSWindow?, dependencies: AppDependencies) {
        guard let parent else { return }
        if case .existing(let document) = source, !dependencies.gistWorkspace.canEdit(document) { return }
        let editor = GistEditorSession(source: source, workspace: dependencies.gistWorkspace)
        let title = String.l10n(editor.isNew ? "gist.editor.new" : "gist.editor.edit")
        let controller = RepoWorkspaceWindowController.present(
            identifier: "gist-editor", title: title, parent: parent, dependencies: dependencies,
            onDismiss: editor.cancelForDismissal, onRequestClose: editor.requestClose
        ) { close in
            GistEditorView(editor: editor, close: close)
        }
        editor.onClose = { [weak controller] in controller?.dismissWorkspace() }
    }
}

/// 轻量元数据表单先结束，父窗口再挂载 Skills 尺寸的编辑工作区。
struct GistCreationSheet: View {
    let onContinue: (GistCreationDetails) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.starcatInterfaceScale) private var scale
    @FocusState private var fileNameFocused: Bool
    @State private var details = GistCreationDetails()
    @State private var error: GistError?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("gist.editor.new").font(scale.font(.rowTitle))
                Spacer()
                SheetCloseButton { dismiss() }
            }
            TextField("gist.editor.description", text: $details.description)
                .gistFieldChrome()
            TextField("gist.editor.fileName", text: $details.fileName)
                .gistFieldChrome()
                .focused($fileNameFocused)
                .onChange(of: details.fileName) { _, _ in error = nil }
            Picker("gist.editor.visibility", selection: $details.isPublic) {
                GistVisibilityLabel(isPublic: false).tag(false)
                GistVisibilityLabel(isPublic: true).tag(true)
            }
            .pickerStyle(.segmented)
            if let error {
                Text(error.title).foregroundStyle(.secondary)
            } else if !details.isPublic {
                Text("gist.visibility.hint").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("gist.editor.continue", action: advance)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(details.fileName.isEmpty)
            }
        }
        .font(scale.font(.body))
        .padding(18)
        .frame(width: 420)
        .background(SkillWorkspaceSurface.reading)
        .defaultFocus($fileNameFocused, true)
    }

    private func advance() {
        do {
            try GistPatch.validateName(details.fileName)
            onContinue(details)
        } catch {
            self.error = GistWorkspace.error(error)
            fileNameFocused = true
        }
    }
}

/// 两栏共用顶线与底色。缩起文件栏时保留右侧控件及其草稿身份。
private struct GistEditorView: View {
    @Bindable var editor: GistEditorSession
    let close: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.starcatInterfaceScale) private var scale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Namespace private var selection
    @State private var expanded = false
    @State private var fileQuery = ""
    @State private var isAddingFile = false
    @State private var isRenamingFile = false
    @State private var isEditingDescription = false
    @State private var formatTask: Task<Void, Never>?
    @State private var formatIssue: GistJSONFormatting.Failure?

    private var toolbarHeight: CGFloat { max(44, scale.scaled(44)) }
    private var filteredFiles: [GistEditorSession.File] {
        let query = fileQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? editor.files : editor.files.filter { $0.name.localizedStandardContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    if !expanded {
                        fileRail
                            .frame(width: min(280, geometry.size.width * 0.25))
                        Divider()
                    }
                    if let file = editor.selectedFile {
                        content(file)
                    }
                }
                .clipped()
            }
            Divider()
            footer
        }
        .foregroundStyle(.primary)
        .background(SkillWorkspaceSurface.reading)
        .alert("gist.editor.discardTitle", isPresented: $editor.isConfirmingDiscard) {
            Button("gist.editor.discard", role: .destructive, action: close)
            Button("common.cancel", role: .cancel) {}
        }
        .onExitCommand(perform: editor.requestClose)
        .onChange(of: dependencies.gistService.scopeRevision) { _, _ in close() }
        .onChange(of: editor.selection) { _, _ in
            formatTask?.cancel()
            formatIssue = nil
        }
        .onDisappear { formatTask?.cancel() }
        .task(id: editor.selection) { await editor.load(editor.selection) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            GistFileIcon(fileName: editor.selectedFile?.name ?? "", size: 19)
                .frame(width: 28)
            Text(editor.isNew ? "gist.editor.new" : "gist.editor.edit")
                .font(scale.font(.rowTitle))
            GistVisibilityLabel(isPublic: editor.isPublic, isPill: true)
            Spacer()
            SheetCloseButton(action: editor.requestClose).disabled(editor.isSaving)
        }
        .padding(.horizontal, 18)
        .frame(height: max(64, scale.scaled(64)))
    }

    private var fileRail: some View {
        let files = filteredFiles
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                RepoWorkspaceSearchField(placeholder: "gist.editor.searchFiles", text: $fileQuery, showsClearButton: true)
                SkillBarButton(title: "gist.editor.addFile", symbol: "plus") { isAddingFile = true }
                    .popover(isPresented: $isAddingFile, arrowEdge: .bottom) {
                        GistEditorFieldPrompt(title: "gist.editor.addFile", field: "gist.editor.fileName",
                                              confirm: "gist.editor.addFile", initialValue: "") { name in
                            try editor.addFile(named: name)
                            fileQuery = ""
                        }
                    }
            }
            .padding(.horizontal, 14)
            .frame(height: toolbarHeight)
            Divider()
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                        Button { editor.selection = file.id } label: {
                            HStack(spacing: 8) {
                                GistFileIcon(fileName: file.name, size: 16)
                                if file.name.isEmpty { Text("gist.editor.fileName").foregroundStyle(.secondary) }
                                else { Text(verbatim: file.name) }
                            }
                            .font(scale.font(.body))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .frame(height: max(34, scale.scaled(34)))
                            .listRowSurface(index: index, isSelected: editor.selection == file.id,
                                            selectionNamespace: selection)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .accessibilityAddTraits(editor.selection == file.id ? .isSelected : [])
                    }
                    if files.isEmpty {
                        Text("gist.editor.noMatchingFiles")
                            .font(scale.font(.caption))
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            HStack {
                Button("gist.editor.removeFile") {
                    editor.removeSelected()
                    fileQuery = ""
                }
                    .buttonStyle(.borderless)
                    .disabled(editor.files.count <= 1 || !files.contains { $0.id == editor.selection })
                Spacer(minLength: 4)
                if editor.files.count == 1 {
                    Text("gist.editor.keepFile").lineLimit(1).foregroundStyle(.secondary)
                }
            }
            .font(scale.font(.captionSmall))
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .controlSize(.small)
        .disabled(editor.isSaving)
    }

    private func content(_ file: GistEditorSession.File) -> some View {
        VStack(spacing: 0) {
            fileToolbar(file)
            Divider()
            bodyEditor(file)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileToolbar(_ file: GistEditorSession.File) -> some View {
        let canFormat = file.text.map {
            !$0.isEmpty && GistFileSyntax.canFormatJSON(fileName: file.name, language: file.sourceLanguage, text: $0)
        } ?? false
        return HStack(spacing: 8) {
            GistFileIcon(fileName: file.name, size: 16)
            Text(verbatim: file.name)
                .font(scale.font(.body, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(file.name)
            SkillBarButton(title: "gist.editor.renameFile", symbol: "pencil") { isRenamingFile = true }
                .disabled(editor.isSaving)
                .popover(isPresented: $isRenamingFile, arrowEdge: .bottom) {
                    GistEditorFieldPrompt(title: "gist.editor.renameFile", field: "gist.editor.fileName",
                                          confirm: "action.save", initialValue: file.name) { name in
                        try editor.rename(file.id, to: name)
                        if !filteredFiles.contains(where: { $0.id == file.id }) { fileQuery = "" }
                    }
                }
            Spacer(minLength: 0)
            Button {
                format(file)
            } label: {
                Label("gist.editor.format", systemImage: "text.alignleft")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help("gist.editor.format")
            .disabled(editor.isSaving || formatTask != nil || !canFormat)
            SkillBarButton(
                title: expanded ? "gist.editor.restoreFiles" : "gist.editor.expand",
                symbol: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            ) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
            }
        }
        .font(scale.font(.caption))
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: toolbarHeight)
    }

    /// 排版走当前 NSTextView 的编辑事务，只有原文仍为同一草稿时才应用结果。
    private func format(_ file: GistEditorSession.File) {
        guard let text = file.text, formatTask == nil else { return }
        formatIssue = nil
        formatTask = Task {
            defer { formatTask = nil }
            do throws(GistJSONFormatting.Failure) {
                let replacement = try await GistJSONFormatting.formatDraft(text)
                guard !Task.isCancelled, !editor.isSaving, editor.selectedFile?.id == file.id,
                      editor.selectedFile?.name == file.name else { return }
                file.viewport.replaceText(replacement, matching: text, actionName: String.l10n("gist.editor.format"))
            } catch {
                guard !Task.isCancelled, editor.selectedFile?.id == file.id,
                      editor.selectedFile?.name == file.name, editor.selectedFile?.text == text else { return }
                formatIssue = error
            }
        }
    }

    @ViewBuilder
    private func bodyEditor(_ file: GistEditorSession.File) -> some View {
        if let text = file.text {
            let size = MarkdownTypography.bodyFontSize(
                scale: scale, adjustment: dependencies.settings.readmeFontSizeAdjustment, baseline: .compact
            )
            RepoFileSourcePreview(
                text: text, editingFont: .monospacedSystemFont(ofSize: size, weight: .regular),
                syntax: GistFileSyntax.resolve(fileName: file.name, language: file.sourceLanguage, text: text),
                showsLineNumbers: false, viewport: file.viewport,
                onEdit: editor.isSaving ? nil : { value in
                    formatIssue = nil
                    editor.editText(file.id, text: value)
                },
                onExit: editor.requestClose
            )
            .id(file.id)
            .accessibilityLabel(Text(verbatim: file.name))
        } else if let error = file.error {
            ContentUnavailableView {
                Label(error.title, systemImage: "doc.text")
            } actions: {
                Button("action.retry") { Task { await editor.load(file.id, retry: true) } }
                if let url = editor.original?.url { Link("GitHub", destination: url) }
            }
        } else {
            ReadmeSkeletonView()
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("gist.editor.editDescription") { isEditingDescription = true }
                .disabled(editor.isSaving)
                .popover(isPresented: $isEditingDescription, arrowEdge: .top) {
                    GistEditorFieldPrompt(title: "gist.editor.editDescription", field: "gist.editor.description",
                                          confirm: "action.save", initialValue: editor.description) {
                        editor.description = $0
                    }
                }
            if editor.isSaving {
                ProgressView().controlSize(.small)
                Text("gist.editor.saving")
            } else if let error = editor.error {
                Label(error.title, systemImage: "exclamationmark.circle")
                    .help(Text(error.title))
                    .lineLimit(2)
                if error == .uncertainCreate || error == .uncertainChange || error == .conflict,
                   let url = editor.original?.url ?? URL(string: "https://gist.github.com/") {
                    Link("GitHub", destination: url)
                }
            } else if let formatIssue {
                Text(formatIssue == .tooLarge ? "gist.editor.formatTooLarge" : "gist.editor.formatInvalidJSON")
                    .lineLimit(2)
            } else {
                Text(fileCount)
                if editor.hasChanges { Text("gist.editor.unsaved").lineLimit(1) }
            }
            Spacer(minLength: 4)
            Button("common.cancel", action: editor.requestClose).disabled(editor.isSaving)
            Button(editor.isNew ? "action.create" : "action.save", action: editor.save)
                .buttonStyle(.borderedProminent)
                .disabled(editor.isSaving || !editor.hasChanges)
        }
        .font(scale.font(.caption))
        .foregroundStyle(.secondary)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .frame(height: max(44, scale.scaled(44)))
    }

    private var fileCount: String {
        String(format: String.l10n("gist.file.count"), locale: locale, editor.files.count)
    }
}

/// 添加、重命名与编辑描述各自只提交一个值。取消时保持当前草稿。
private struct GistEditorFieldPrompt: View {
    let title: LocalizedStringKey
    let field: LocalizedStringKey
    let confirm: LocalizedStringKey
    let apply: (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.starcatInterfaceScale) private var scale
    @FocusState private var focused: Bool
    @State private var value: String
    @State private var error: GistError?

    init(title: LocalizedStringKey, field: LocalizedStringKey, confirm: LocalizedStringKey,
         initialValue: String, apply: @escaping (String) throws -> Void) {
        self.title = title
        self.field = field
        self.confirm = confirm
        self.apply = apply
        _value = State(initialValue: initialValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(scale.font(.rowTitle))
                Spacer()
                SheetCloseButton { dismiss() }
            }
            TextField(field, text: $value)
                .gistFieldChrome()
                .focused($focused)
                .onChange(of: value) { _, _ in error = nil }
            if let error { Text(error.title).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(confirm, action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .font(scale.font(.body))
        .padding(14)
        .frame(width: 350)
        .background(SkillWorkspaceSurface.reading)
        .defaultFocus($focused, true)
    }

    private func submit() {
        do {
            try apply(value)
            dismiss()
        } catch {
            self.error = GistWorkspace.error(error)
            focused = true
        }
    }
}

private extension View {
    /// 与 Skills 文件搜索共用浅填充的输入层级，避免深色主题下出现独立黑框。
    func gistFieldChrome() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}
