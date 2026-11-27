//
//  SkillContentView.swift
//  Starcat
//
//  本机 Skill 的按需只读阅读区。视图任务随选择／刷新取消，磁盘读取由后台读取器完成；
//  阅读器阻止图片与附件加载，避免读取不受信任正文时自动请求远端或本机资源。
//

import SwiftUI

/// 阅读器保持原位；磁盘快照和异步任务分别核对条目身份，避免快速切换时串页。
struct SkillContentView: View {
    let item: SkillLibraryItem
    let tab: SkillDetailTab
    let refreshID: UUID
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Namespace private var selectionSpace
    @State private var snapshot: SkillContentSnapshot?
    @State private var loadedEntryID: UUID?
    @State private var failure: String?
    @Binding var selectedFile: String?
    @State private var preview = PreviewPresentation()
    @State private var previewLoading = false
    @State private var contentID = UUID()
    @State private var loadID = UUID()
    @State private var previewID = UUID()

    private struct LoadRequest: Hashable {
        let entryID: UUID
        let refreshID: UUID
    }

    private struct PreviewRequest: Hashable {
        let entryID: UUID
        let contentID: UUID
        let file: String?
    }

    /// 文件、正文与可见性是同一份展示快照；回切时可以恢复被中断退场的当前文件。
    struct PreviewPresentation {
        var file: String?
        var content: SkillContentPreview?
        var failure: String?
        var isVisible = false

        /// 同文件重新读取前先恢复已有正文，后续失败也不依赖成功回调才能看见内容。
        mutating func begin(file: String) -> Bool {
            failure = nil
            let retainsContent = self.file == file && content != nil
            if retainsContent {
                isVisible = true
            }
            return retainsContent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let failure {
                Label { Text(verbatim: failure) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let snapshot, item.markdown == nil {
                VStack(alignment: .leading, spacing: 12) {
                    if snapshot.isPartial {
                        Label("skills.detail.content.incomplete", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    if tab == .overview { markdown(snapshot.markdown) }
                    else { files(snapshot) }
                }
                .opacity(loadedEntryID == item.id ? 1 : 0)
                .allowsHitTesting(loadedEntryID == item.id)
                .accessibilityHidden(loadedEntryID != item.id)
                .overlay(alignment: .topLeading) {
                    if loadedEntryID != item.id && failure == nil {
                        RepoSkillSkeletonView(layout: tab == .files ? .files : .manifest)
                    }
                }
            } else if let text = item.markdown {
                if tab == .overview { markdown(text) }
                else {
                    ForEach(item.files, id: \.self) { Label($0, systemImage: "doc.text") }
                }
            } else if failure == nil {
                // 首帧 task 尚未启动时也显示占位，不能先闪一次“内容不可用”。
                RepoSkillSkeletonView(layout: tab == .files ? .files : .manifest)
                    .frame(minHeight: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 加载快照与文件选择留在稳定的外层，只交接不同页签的展示内容。
        // 条目与文件预览已有独立交接，页签不再复制并模糊整段 Markdown / 文件列表。
        .stableDetailTransition(value: tab)
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.18), value: snapshot == nil)
        .task(id: LoadRequest(entryID: item.id, refreshID: refreshID)) { await load() }
        .task(id: PreviewRequest(entryID: item.id, contentID: contentID, file: selectedFile)) { await loadPreview() }
    }

    /// 复用仓库 Skills 的阅读工具；来源策略继续阻止图片、附件和非 http/https 链接。
    private func markdown(_ text: String) -> some View {
        MarkdownDocumentWebView(
            markdown: SkillFrontmatter.stripFrontmatter(text),
            resourcePolicy: .localTextOnly
        )
    }

    private func files(_ snapshot: SkillContentSnapshot) -> some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("skills.detail.tab.files").font(interfaceScale.font(.bodyEmphasis))
                    Spacer()
                    Text(snapshot.files.count, format: .number)
                        .font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
                }
                if snapshot.files.isEmpty {
                    Text("skills.detail.files.empty").font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(snapshot.files.enumerated()), id: \.element.id) { index, file in
                                Button { selectedFile = file.path } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: icon(file.kind)).frame(width: 16)
                                        Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .font(interfaceScale.font(.captionStrong))
                                    .padding(.horizontal, 8).frame(height: 34)
                                    .listRowSurface(index: index, isSelected: selectedFile == file.path,
                                                    selectionNamespace: selectionSpace)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).focusEffectDisabled()
                                .accessibilityAddTraits(selectedFile == file.path ? .isSelected : [])
                                .disabled(file.kind != .file)
                                .help(file.path)
                            }
                        }
                    }
                }
            }
            .frame(width: 190, alignment: .topLeading).padding(.trailing, 14)
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                if let path = preview.file ?? selectedFile {
                    HStack {
                        Text(verbatim: path).font(interfaceScale.font(.bodyEmphasis))
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Text(verbatim: (path as NSString).pathExtension.uppercased())
                            .font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
                    }
                }
                ZStack(alignment: .topLeading) {
                    if previewLoading && preview.content == nil {
                        RepoSkillSkeletonView(layout: .manifest).frame(minHeight: 320)
                            .transition(.opacity)
                    } else if let content = preview.content {
                        VStack(alignment: .leading, spacing: 8) {
                            if let previewFailure = preview.failure {
                                Text(verbatim: previewFailure).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            switch content {
                            case .text(let text):
                                if (preview.file ?? selectedFile ?? "").lowercased().hasSuffix(".md") {
                                    markdown(text)
                                } else {
                                    RepoFileSourcePreview(text: text).frame(minHeight: 320)
                                }
                            case .binary:
                                Text("repo.files.preview.binary").foregroundStyle(.secondary)
                            case .tooLarge:
                                Text("skills.detail.files.tooLarge").foregroundStyle(.secondary)
                            }
                        }
                        .opacity(preview.isVisible ? 1 : 0)
                        .blur(radius: reduceMotion || preview.isVisible ? 0 : 10)
                        .detailContentTransition()
                        .allowsHitTesting(preview.isVisible)
                        .accessibilityHidden(!preview.isVisible)
                    } else if let previewFailure = preview.failure {
                        Text(verbatim: previewFailure).foregroundStyle(.secondary).textSelection(.enabled)
                            .detailContentTransition()
                    } else {
                        Text("skills.detail.files.select").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.24), value: previewLoading)
                .clipped()
            }
            .padding(.leading, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Preview 样例使用内存正文；真实条目只读取当前可用位置，不尝试遍历整个来源。
    private func load() async {
        guard item.markdown == nil else { return }
        let run = UUID()
        loadID = run
        failure = nil
        do {
            let available = item.locations.filter { $0.state == .present }
            guard let location = available.first(where: \.isManagedRoot) ?? available.first,
                  let path = location.resolvedPath else { throw SkillContentReadError.unavailable }
            let content = try await SkillContentReader().load(rootPath: path)
            try Task.checkCancellation()
            guard loadID == run else { return }
            snapshot = content
            loadedEntryID = item.id
            contentID = UUID()
            if let selectedFile, !content.files.contains(where: { $0.path == selectedFile && $0.kind == .file }) {
                self.selectedFile = nil
            }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, loadID == run else { return }
            failure = error.localizedDescription
        }
    }

    /// 选择或刷新后重新读取；取消的结果不写回当前预览。
    private func loadPreview() async {
        let run = UUID()
        previewID = run
        guard loadedEntryID == item.id, let selectedFile, let snapshot else {
            preview = PreviewPresentation()
            previewLoading = false
            return
        }
        let isRefresh = withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.24)) {
            preview.begin(file: selectedFile)
        }
        previewLoading = true
        defer { if previewID == run { previewLoading = false } }
        do {
            // 读取与退场并行，复用现有请求身份；刷新同一文件时继续显示旧内容。
            async let preparation = SkillContentReader().preview(
                rootPath: snapshot.rootPath, relativePath: selectedFile
            )
            if !isRefresh {
                await fadeOutPreview()
                try Task.checkCancellation()
                guard previewID == run else { return }
                preview = PreviewPresentation()
            }
            let value = try await preparation
            try Task.checkCancellation()
            guard previewID == run, self.selectedFile == selectedFile else { return }
            withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.24)) {
                preview = PreviewPresentation(file: selectedFile, content: value, isVisible: true)
                previewLoading = false
            }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, previewID == run, self.selectedFile == selectedFile else { return }
            preview.failure = error.localizedDescription
        }
    }

    /// 等实际退场完成后才替换正文，不用固定等待猜测 Markdown 或源码的渲染耗时。
    private func fadeOutPreview() async {
        guard preview.content != nil else {
            preview.isVisible = false
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            withAnimation(.easeOut(duration: reduceMotion ? 0.06 : 0.12), completionCriteria: .removed) {
                preview.isVisible = false
            } completion: {
                continuation.resume()
            }
        }
    }

    private func icon(_ kind: SkillContentFile.Kind) -> String {
        switch kind {
        case .directory: "folder"
        case .file: "doc.text"
        case .symbolicLink: "link"
        case .unsupported: "questionmark.square"
        }
    }
}
