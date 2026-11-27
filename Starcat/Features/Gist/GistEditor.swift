//
//  新建和编辑共用 Skills 尺寸的 Gist 工作区。稳定的文件身份负责草稿、焦点和 GitHub 差量。
//

import AppKit
import SwiftUI

/// 工作区草稿独立于显示和缓存。失败、收起文件栏或换文件不会重新初始化正文。
@MainActor
@Observable
final class GistEditorSession {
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

        var displayLanguage: String? {
            if originalName == name, let language { return language }
            let suffix = (name as NSString).pathExtension
            return suffix.isEmpty ? nil : (RepoFileTypeIcon.technologyAssets[suffix.lowercased()]?.capitalized
                                            ?? suffix.uppercased())
        }
    }

    let original: GistDocument?
    var description: String
    var isPublic: Bool
    var files: [File]
    var selection: UUID
    var isConfirmingDiscard = false
    private(set) var error: GistError?
    private(set) var invalidFile: UUID?
    private(set) var isSaving = false
    private(set) var nameFocusRevision = 0
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private let workspace: GistWorkspace
    private let scope: UInt64

    init(document: GistDocument?, workspace: GistWorkspace) {
        self.original = document
        self.workspace = workspace
        self.scope = workspace.service.scopeRevision
        description = document?.description ?? ""
        isPublic = document?.public ?? false
        let originals = document?.fileNames.map { name in
            File(originalName: name, language: document?.files[name]?.language, name: name)
        } ?? []
        let initial = originals.isEmpty ? [File(originalName: nil, language: nil, name: "", text: "")] : originals
        files = initial
        selection = initial[0].id
    }

    var isNew: Bool { original == nil }
    var hasChanges: Bool {
        if let original {
            return description != (original.description ?? "") || files.count != original.files.count
                || files.contains { $0.name != $0.originalName || $0.text != $0.originalText }
        }
        return !description.isEmpty || isPublic || files.count != 1 || files.contains { !$0.name.isEmpty || $0.text != "" }
    }

    func addFile() {
        let file = File(originalName: nil, language: nil, name: "", text: "")
        files.append(file)
        selection = file.id
        nameFocusRevision &+= 1
    }

    func removeSelected() {
        guard files.count > 1, let index = index(of: selection) else { return }
        files.remove(at: index)
        selection = files[min(index, files.count - 1)].id
        invalidFile = nil
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = index(of: id) else { return }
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
            nameFocusRevision &+= 1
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
    static func present(document: GistDocument?, parent: NSWindow?, dependencies: AppDependencies) {
        guard let parent else { return }
        if let document, !dependencies.gistWorkspace.canEdit(document) { return }
        let editor = GistEditorSession(document: document, workspace: dependencies.gistWorkspace)
        let title = String.l10n(document == nil ? "gist.editor.new" : "gist.editor.edit")
        let controller = RepoWorkspaceWindowController.present(
            identifier: "gist-editor", title: title, parent: parent, dependencies: dependencies,
            onDismiss: editor.cancelForDismissal, onRequestClose: editor.requestClose
        ) { close in
            GistEditorView(editor: editor, close: close)
        }
        editor.onClose = { [weak controller] in controller?.dismissWorkspace() }
    }
}

/// 1180 × 720 基准画布，正文默认 867 × 558。文件栏移除后同一文本控件扩至 1148 点。
private struct GistEditorView: View {
    @Bindable var editor: GistEditorSession
    let close: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.starcatInterfaceScale) private var scale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @FocusState private var fileNameFocused: Bool
    @Namespace private var selection
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(height: 64)
                .overlay(alignment: .bottom) { Divider() }
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    if !expanded {
                        fileRail
                            .frame(width: min(280, geometry.size.width * 0.27))
                        Divider()
                    }
                    if let file = editor.files.first(where: { $0.id == editor.selection }) {
                        content(file)
                    }
                }
                .clipped()
            }
            footer
                .frame(height: 44)
                .overlay(alignment: .top) { Divider() }
        }
        .foregroundStyle(.primary)
        .background(SkillWorkspaceSurface.reading)
        .alert("gist.editor.discardTitle", isPresented: $editor.isConfirmingDiscard) {
            Button("gist.editor.discard", role: .destructive, action: close)
            Button("common.cancel", role: .cancel) {}
        }
        .onExitCommand(perform: editor.requestClose)
        .onChange(of: dependencies.gistService.scopeRevision) { _, _ in close() }
        .onChange(of: editor.nameFocusRevision) { _, _ in fileNameFocused = true }
        .task(id: editor.selection) { await editor.load(editor.selection) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(scale.font(.iconLarge))
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 14) {
                    Text(editor.isNew ? "gist.editor.new" : "gist.editor.edit").font(scale.font(.rowTitle))
                    if editor.isNew {
                        Picker("gist.editor.visibility", selection: $editor.isPublic) {
                            GistVisibilityLabel(isPublic: false).tag(false)
                            GistVisibilityLabel(isPublic: true).tag(true)
                        }
                        .labelsHidden().fixedSize()
                    } else {
                        GistVisibilityLabel(isPublic: editor.isPublic)
                            .font(scale.font(.captionSmall)).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Text("githubStarLists.editor.description").font(scale.font(.caption))
                    TextField("githubStarLists.editor.description", text: $editor.description)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 305)
                }
            }
            .disabled(editor.isSaving)
            Spacer()
            SheetCloseButton(action: editor.requestClose).disabled(editor.isSaving)
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
    }

    private var fileRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(fileCount).font(scale.font(.captionStrong)).lineLimit(1)
                Spacer(minLength: 4)
                Button(action: editor.addFile) { Label("gist.editor.addFile", systemImage: "plus") }
                    .lineLimit(1)
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(editor.files.enumerated()), id: \.element.id) { index, file in
                        Button { editor.selection = file.id } label: {
                            HStack {
                                BusinessIcon(source: RepoFileTypeIcon.iconSource(forFileName: file.name),
                                             pointSize: scale.scaled(14), weight: .regular)
                                    .foregroundStyle(.secondary)
                                if file.name.isEmpty { Text("gist.editor.fileName").foregroundStyle(.secondary) }
                                else { Text(verbatim: file.name) }
                            }
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .listRowSurface(index: index, isSelected: editor.selection == file.id,
                                            selectionNamespace: selection)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .accessibilityAddTraits(editor.selection == file.id ? .isSelected : [])
                    }
                }
            }
            HStack {
                Button("gist.editor.removeFile", action: editor.removeSelected)
                    .buttonStyle(.borderless)
                    .disabled(editor.files.count <= 1)
                Spacer(minLength: 4)
                if editor.files.count == 1 {
                    Text("gist.editor.keepFile").lineLimit(1).foregroundStyle(.secondary)
                }
            }
            .font(scale.font(.captionSmall))
        }
        .controlSize(.small)
        .disabled(editor.isSaving)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RepoSkillPanelStyle.panelColor(colorScheme))
    }

    private func content(_ file: GistEditorSession.File) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text("gist.editor.fileName").font(scale.font(.caption))
                TextField("gist.editor.fileName", text: Binding(
                    get: { editor.files.first(where: { $0.id == file.id })?.name ?? "" },
                    set: { editor.rename(file.id, to: $0) }
                ))
                .focused($fileNameFocused)
                .textFieldStyle(.roundedBorder)
                .overlay {
                    if editor.invalidFile == file.id {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(.red, lineWidth: 1).allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: 260)
                .disabled(editor.isSaving)
                if let language = file.displayLanguage {
                    Text(verbatim: language).font(scale.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    Label(expanded ? "gist.editor.restoreFiles" : "gist.editor.expand",
                          systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly)
                }
                .help(Text(expanded ? "gist.editor.restoreFiles" : "gist.editor.expand"))
                .buttonStyle(.borderless)
            }
            .controlSize(.small)
            .frame(height: 26)
            bodyEditor(file)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .background(RepoSkillPanelStyle.panelColor(colorScheme), in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func bodyEditor(_ file: GistEditorSession.File) -> some View {
        if let text = file.text {
            let size = MarkdownTypography.bodyFontSize(scale: scale, adjustment: dependencies.settings.readmeFontSizeAdjustment)
            RepoFileSourcePreview(
                text: text, editingFont: .monospacedSystemFont(ofSize: size, weight: .regular),
                syntax: SourceCodeSyntax(fileName: file.name, language: file.displayLanguage), viewport: file.viewport,
                onEdit: editor.isSaving ? nil : { editor.editText(file.id, text: $0) }, onExit: editor.requestClose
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
            } else if editor.isNew && !editor.isPublic {
                Label("gist.visibility.hint", systemImage: "info.circle").lineLimit(2)
                if editor.hasChanges { Text("gist.editor.unsaved").lineLimit(1) }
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
    }

    private var fileCount: String {
        String(format: String.l10n("gist.file.count"), locale: locale, editor.files.count)
    }
}
