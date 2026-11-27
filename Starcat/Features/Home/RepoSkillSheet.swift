//
//  RepoSkillSheet.swift
//  Starcat
//
//  真实 Skill 阅读与浮动安装工作区，窗口尺寸由 AppKit 持有，内容只消费共享会话。
//

import SwiftUI

/// 窗口持有固定画布；安装配置按需覆盖阅读区，主操作根据批次阶段切换。
struct RepoSkillSheet: View {
    let session: RepoSkillSession
    let onClose: () -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.openWindow) private var openWindow
    @State private var previewID = ""
    @State private var tab = RepoSkillDetailPane.Tab.manifest
    @State private var isPreviewExpanded = false
    @State private var isInspectorPresented = false
    @State private var previewedFile: RepoSkillFile?
    /// 评估与工作区共用一个窗口，宿主需要知道它何时接管 Esc。
    @State private var evaluationItem: SkillEvaluationPanelItem?

    private var preview: RepoSkill? {
        session.skills.first { $0.id == previewID } ?? session.skills.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    if !isPreviewExpanded {
                        RepoSkillSelectionPane(session: session, previewID: $previewID)
                            .frame(width: min(280, geometry.size.width * 0.25))
                        Divider()
                    }
                    // 阅读器始终留在同一个结构位置；安装面板不参与分栏，避免正文随开关重新排版。
                    VStack(alignment: .leading, spacing: 8) {
                        if let error = session.error {
                            Text(verbatim: error).foregroundStyle(.secondary).padding(16)
                        }
                        if preview == nil, session.isLoading || (session.scan == nil && session.error == nil) {
                            RepoSkillSkeletonView(layout: .manifest)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .background(RepoSkillPanelStyle.panelColor(colorScheme), in: RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(Color.primary.opacity(0.09))
                                }
                                // 预留与详情工具栏一致的高度，首个 Skill 到达时正文起点保持稳定。
                                .padding(.top, 44)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 8)
                        } else if let preview {
                            RepoSkillDetailPane(
                                skill: preview, session: session,
                                translationService: dependencies.readmeTranslationService,
                                tab: $tab,
                                isPreviewExpanded: $isPreviewExpanded,
                                isInspectorPresented: $isInspectorPresented,
                                previewedFile: $previewedFile,
                                evaluationItem: $evaluationItem
                            )
                        } else {
                            ContentUnavailableView(
                                "repo.skills.list.empty", systemImage: "shippingbox",
                                description: Text(session.scan?.complete == true ? "repo.skills.scan.absent" : "repo.skills.scan.incomplete")
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipped()
            }
            if !isPreviewExpanded {
                Divider()
                footer(inReview: false)
            }
        }
        .disabled(isInspectorPresented)
        .accessibilityHidden(isInspectorPresented)
        .overlay {
            if isInspectorPresented && tab == .manifest {
                GeometryReader { geometry in
                    ZStack {
                        Color.black.opacity(0.25).ignoresSafeArea()
                        installationPanel
                            .frame(width: min(870, max(1, geometry.size.width - 32)),
                                   height: min(680, max(1, geometry.size.height - 32)))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
                            .accessibilityAddTraits(.isModal)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isInspectorPresented)
        .foregroundStyle(.primary)
        .background(SkillWorkspaceSurface.reading)
        .task { await session.load() }
        .onChange(of: preview?.id, initial: true) { _, id in
            previewedFile = nil
            session.focusSkill(id)
        }
        // 语言切换会重建视图；会话由窗口 onDismiss 关闭，不能随 SwiftUI 子树退场失效。
        .onChange(of: tab) { _, tab in
            if tab != .manifest { isInspectorPresented = false }
        }
        .onChange(of: isInspectorPresented) { _, presented in
            if presented { session.selectPreviewIfNeeded() }
        }
        .onChange(of: appearsActive) { _, active in
            if active { Task { await session.refreshDestination() } }
        }
        .onChange(of: session.skills.map(\.id)) { _, ids in
            if !ids.contains(previewID) { previewID = ids.first ?? "" }
            if ids.isEmpty {
                isPreviewExpanded = false
                evaluationItem = nil
            }
        }
        .onExitCommand {
            if isInspectorPresented {
                isInspectorPresented = false
            } else if evaluationItem != nil {
                return
            } else if previewedFile != nil {
                previewedFile = nil
            } else if isPreviewExpanded {
                isPreviewExpanded = false
            } else {
                onClose()
            }
        }
        .onChange(of: dependencies.databaseScopeRevision) { _, _ in
            session.close()
            onClose()
        }
    }

    /// 预检居中覆盖仓库阅读区；目录与事务仍由同一会话持有，收起不会丢失进度。
    private var installationPanel: some View {
        VStack(spacing: 0) {
            SkillReviewHeading(title: "repo.skills.install.title", subtitle: reviewSource) { isInspectorPresented = false }
            Divider()
            RepoSkillInspector(session: session)
            Divider()
            footer(inReview: true)
        }
        .background(SkillWorkspaceSurface.reading)
    }

    /// 阅读对象与安装勾选可以不同，确认框描述本批真正选择的来源。
    private var reviewSource: String {
        guard session.activeSkillIDs.count == 1,
              let skill = session.skills.first(where: { session.activeSkillIDs.contains($0.id) }) else {
            return session.repo.fullName
        }
        let directory = skill.directory.isEmpty ? skill.name : skill.directory
        return "\(session.repo.fullName) · \(directory) · \(skill.commitSHA.prefix(8))"
    }

    private var header: some View {
        RepoWorkspaceHeader(target: RepoFileBrowserTarget(repo: session.repo)) {
            if DistributionChannel.current.isDirect, let preview {
                if let entryID = session.libraryEntries[preview.id] {
                    Button("skills.detail.tab.assignments") {
                        try? SkillWorkspaceSceneCoordinator.shared.openPlacement(entryID) { sceneID in
                            onClose()
                            openWindow(id: sceneID)
                        }
                    }
                } else {
                    Button {
                        try? SkillWorkspaceSceneCoordinator.shared.openRepositoryImport(.init(repo: session.repo, skill: preview)) { sceneID in
                            openWindow(id: sceneID)
                        }
                    } label: {
                        Label("skills.import.addToLibrary", systemImage: "plus")
                    }
                    .disabled(session.isInstalling || preview.installationIssue != nil)
                    .buttonStyle(.bordered)
                }
            }
            RepoSkillScanNotice(session: session)
            SyncIconButton(isRefreshing: session.isLoading, disabled: session.isInstalling,
                           tooltip: String.l10n("repo.skills.scan.refresh")) {
                Task { await session.load(force: true) }
            }
            SheetCloseButton(action: onClose)
        }
    }

    private func footer(inReview: Bool) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Label {
                    Text(verbatim: footerText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(footerText)
                } icon: {
                    Image(systemName: footerStatus.symbol)
                        .foregroundStyle(footerStatus.color)
                        .help("repo.skills.install.safety")
                        .accessibilityHidden(true)
                }
                if let progress = session.scanProgressText {
                    Text(verbatim: progress)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: interfaceScale.scaled(180), alignment: .leading)
                        .help(progress)
                        .accessibilityLabel(Text(verbatim: progress))
                }
            }
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(LocalizedStringKey(session.isInstalling ? "common.close" : "common.cancel")) {
                if inReview { isInspectorPresented = false }
                else { onClose() }
            }
                .lineLimit(1)
                .help(LocalizedStringKey(session.isInstalling ? "common.close" : "common.cancel"))
                // Esc 优先由当前浮层处理，底栏只在没有浮层时注册关闭快捷键。
                .keyboardShortcut(inReview || (!isInspectorPresented && previewedFile == nil && evaluationItem == nil) ? .cancelAction : nil)

            Button(LocalizedStringKey(primaryKey), action: primaryAction)
                .lineLimit(1)
                .help(LocalizedStringKey(primaryKey))
                .keyboardShortcut(inReview || !isInspectorPresented ? .defaultAction : nil)
                .disabled(primaryDisabled)
        }
        .buttonStyle(.automatic)
        // 进度只更新固定底栏内的单行内容，不挤动顶栏或改变正文高度；按钮仍使用原生尺寸。
        .frame(height: max(32, interfaceScale.scaled(28)))
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
    }

    /// 图标同时使用形状与状态色区分结果，品牌图标和正文不随此状态染色。
    private var footerStatus: (symbol: String, color: Color) {
        if session.isInstalling {
            return (session.isUninstalling ? "trash.circle" : "arrow.down.circle", .accentColor)
        }
        if session.hasFailures { return ("exclamationmark.circle.fill", .red) }
        if session.phase == .cancelled { return ("stop.circle.fill", .orange) }
        if session.phase == .finished, session.hasUnwrittenResults { return ("exclamationmark.circle.fill", .orange) }
        if session.phase == .finished { return ("checkmark.circle.fill", .green) }
        if session.hasDuplicateNames || session.scan?.complete == false {
            return ("exclamationmark.triangle.fill", .orange)
        }
        return ("info.circle.fill", .accentColor)
    }

    private var footerText: String {
        if session.isInstalling {
            return String.l10n(session.isUninstalling ? "repo.skills.uninstall.running" : "repo.skills.install.running")
        }
        if session.hasFailures {
            return String.l10n(session.isUninstalling ? "repo.skills.uninstall.failed" : "repo.skills.install.failed")
        }
        if session.phase == .cancelled { return String.l10n("repo.skills.install.cancelled") }
        if session.phase == .finished {
            if session.hasUnwrittenResults { return String.l10n("repo.skills.install.partialResult") }
            let status = session.isUninstalling ? "repo.skills.uninstall.succeeded"
                : session.isExport ? "repo.skills.install.exported" : "repo.skills.install.installed"
            let notice = session.isExport ? "repo.skills.install.exportNotice" : "repo.skills.install.reloadHint"
            return [String.l10n(status), String.l10n(notice)].joined(separator: " · ")
        }
        let items = session.displayedQueue
        if session.hasDuplicateNames { return String.l10n("repo.skills.selection.duplicate") }
        if session.scan?.complete == false { return String.l10n("repo.skills.scan.incomplete") }
        return String(format: String.l10n("repo.skills.install.multiSummary"),
                      session.selectedIDs.count, session.selectedDestinations.count, items.reduce(0) { $0 + $1.skill.sizeKB })
    }

    private var primaryKey: String {
        if !isInspectorPresented { return "repo.skills.install.preflight" }
        if session.isInstalling { return "repo.skills.install.cancel" }
        if canFinish { return "repo.skills.install.done" }
        if session.isUninstalling && session.hasFailures { return "repo.skills.install.retry" }
        if session.isUninstalling && session.phase == .cancelled { return "repo.skills.install.resume" }
        if session.phase == .ready && !session.conflicts.isEmpty && session.readyItems.isEmpty { return "repo.skills.install.resolve" }
        if session.phase == .finished {
            if session.hasFailures { return "repo.skills.install.retry" }
        }
        if session.isExport { return "repo.skills.install.export" }
        return session.phase == .cancelled ? "repo.skills.install.resume" : "repo.skills.install.start"
    }

    private var primaryDisabled: Bool {
        if !isInspectorPresented { return !session.canReview }
        if session.isInstalling || canFinish { return false }
        return !session.canStart
    }

    private var canFinish: Bool {
        if session.phase == .finished { return !session.hasFailures && !session.canStart }
        return session.phase == .ready && !session.isCheckingDestination && !session.reviewItems.isEmpty
            && session.reviewItems.allSatisfy { $0.status == .covered }
    }

    /// 主按钮按阶段分派，不能在正在运行或存在冲突时再创建一个安装批次。
    private func primaryAction() {
        if !isInspectorPresented {
            session.selectPreviewIfNeeded()
            tab = .manifest
            isInspectorPresented = true
        } else if session.isInstalling {
            session.cancel()
        } else if canFinish {
            onClose()
        } else {
            session.start()
        }
    }
}
