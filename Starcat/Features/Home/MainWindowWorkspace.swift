//
//  MainWindowWorkspace.swift
//  Starcat
//
//  主窗的分面选择、窗口会话与输入状态。主窗三栏独立于该覆盖层。
//

import AppKit
import SwiftUI

enum MainWindowWorkspacePane: String, CaseIterable, Identifiable {
    case rag
    case agent
    case skills

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .rag: "workspace.rag.title"
        case .agent: "agent.workspace.window.title"
        case .skills: "skills.workspace.title"
        }
    }

    var aiKind: AIWorkspaceKind? {
        switch self {
        case .rag: .knowledgeRAG
        case .agent: .agent
        case .skills: nil
        }
    }

    func isAvailable(in gate: DistributionGate) -> Bool {
        switch self {
        case .rag: true
        case .agent: gate.isAvailable(.externalAgentRuntime)
        case .skills: gate.isAvailable(.skillManagement)
        }
    }
}

/// 主窗拥有该对象。收起只清除可见分面，关闭或换库才结束窗口任务。
@MainActor
@Observable
final class MainWindowWorkspaceSession {
    private(set) var selectedPane: MainWindowWorkspacePane?
    private(set) var rag: KnowledgeRAGWorkspaceViewModel?
    private(set) var agent: AgentWorkspaceViewModel?
    private(set) var skills: SkillWorkspaceViewModel?
    let ragChrome = WorkspaceChromeState()
    let agentChrome = WorkspaceChromeState()
    let skillChrome = WorkspaceChromeState()
    @ObservationIgnored private weak var priorResponder: NSResponder?
    @ObservationIgnored private var agentDraftFile: URL?
    @ObservationIgnored private weak var dependenciesOwner: AppDependencies?

    var isPresented: Bool { selectedPane != nil }

    @discardableResult
    func open(
        _ pane: MainWindowWorkspacePane,
        dependencies: AppDependencies,
        homeViewModel: HomeViewModel,
        window: NSWindow?
    ) -> Bool {
        guard pane.isAvailable(in: dependencies.distributionGate) else { return false }
        if let kind = pane.aiKind {
            // App 启动时登录状态可能领先于数据库，不能用匿名库初始化已登录账号的会话。
            guard !dependencies.isChangingWorkspaceAccount,
                  dependencies.authSession.state.user?.id == dependencies.database.currentUserId,
                  AIWorkspaceEntryGate.authorizeOpening(dependencies: dependencies, workspace: kind)
            else { return false }
        }

        switch pane {
        case .rag:
            if rag == nil {
                dependencies.loadWorkspaceRAGDrafts()
                rag = KnowledgeRAGWorkspaceViewModel(dependencies: dependencies, homeViewModel: homeViewModel)
            }
            rag?.updateWorkspaceHome(homeViewModel)
        case .agent:
            if agent == nil {
                agent = AgentWorkspaceViewModel()
                agentDraftFile = MainWindowWorkspaceDraftFile.agent.url(databasePath: dependencies.database.databasePath)
            }
        case .skills:
            if skills == nil {
                guard let model = try? SkillWorkspaceSceneCoordinator.shared.workspaceModel() else { return false }
                skills = model
            }
        }
        dependenciesOwner = dependencies
        if selectedPane == nil { priorResponder = window?.firstResponder }
        selectedPane = pane
        return true
    }

    /// 仅在该实例首次挂载 Run Surface 时读取磁盘。
    var savedAgentDraft: AgentComposerDraft? {
        MainWindowWorkspaceDraftFile.load(AgentComposerDraft.self, from: agentDraftFile)
    }

    func collapse(in window: NSWindow?) {
        guard selectedPane != nil else { return }
        selectedPane = nil
        guard let priorResponder else { return }
        self.priorResponder = nil
        DispatchQueue.main.async { [weak self, weak window, weak priorResponder] in
            guard self?.selectedPane == nil, let priorResponder else { return }
            window?.makeFirstResponder(priorResponder)
        }
    }

    /// 停止当前账号运行并移交草稿。Skill 是设备库，账号变更只清仓库来源的导入。
    func endAccountSession(dependencies: AppDependencies) async {
        let ragTasks = finishRAG(dependencies: dependencies, persistsDraft: false)
        let agentTermination = finishAgent()
        if selectedPane != .skills { selectedPane = nil }
        if skills?.importPresentation?.repositoryRequest != nil { skills?.importPresentation = nil }
        priorResponder = nil
        for task in ragTasks { await task.value }
        await agentTermination?.value
    }

    func close(dependencies: AppDependencies) {
        _ = finishRAG(dependencies: dependencies, persistsDraft: true)
        _ = finishAgent()
        skills?.stopLibrary()
        skills = nil
        selectedPane = nil
        priorResponder = nil
    }

    private func finishRAG(dependencies: AppDependencies, persistsDraft: Bool) -> [Task<Void, Never>] {
        guard let rag else { return [] }
        rag.persistCurrentComposerDraft()
        if persistsDraft { dependencies.saveWorkspaceRAGDrafts() }
        let work = rag.endWorkspaceSession()
        if dependencies.activeKnowledgeRAGWorkspace === rag { dependencies.activeKnowledgeRAGWorkspace = nil }
        self.rag = nil
        return work
    }

    private func finishAgent() -> Task<Void, Never>? {
        guard let agent else { return nil }
        MainWindowWorkspaceDraftFile.save(agent.composerDraft(), to: agentDraftFile)
        let termination = agent.endWorkspaceSession()
        self.agent = nil
        agentDraftFile = nil
        return termination
    }
}

/// 共享顶栏是覆盖层的一部分，保留系统标题栏与原主窗的分栏和滚动宿主。
struct MainWindowWorkspaceView: View {
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @FocusState private var focus: MainWindowWorkspacePane?
    let session: MainWindowWorkspaceSession
    let dependencies: AppDependencies
    let onSelect: (MainWindowWorkspacePane) -> Void
    let onClose: () -> Void

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                bar
                Divider()
                panes
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .offset(y: session.isPresented ? 0 : geometry.size.height)
            .allowsHitTesting(session.isPresented)
            .accessibilityHidden(!session.isPresented)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: session.isPresented)
        }
        .clipped()
        .onExitCommand(perform: escape)
        .onChange(of: session.selectedPane, initial: true) { _, pane in
            focus = pane
        }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            ForEach(MainWindowWorkspacePane.allCases.filter { $0.isAvailable(in: dependencies.distributionGate) }) { pane in
                Button {
                    onSelect(pane)
                } label: {
                    Text(pane.title).lineLimit(1)
                }
                .buttonStyle(.bordered)
                .tint(pane == session.selectedPane ? Color.accentColor : Color.secondary)
                .accessibilityAddTraits(pane == session.selectedPane ? .isSelected : [])
                .focused($focus, equals: pane)
            }
            Spacer(minLength: 12)
            columnControls
            SheetCloseButton(action: onClose)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var columnControls: some View {
        if let pane = session.selectedPane {
            let chrome = switch pane {
            case .rag: session.ragChrome
            case .agent: session.agentChrome
            case .skills: session.skillChrome
            }
            Button {
                let left = WorkspaceColumnVisibility.leftBinding(for: chrome, reduceMotion: reduceMotion)
                left.wrappedValue = chrome.isLeftColumnCollapsed ? .all : .detailOnly
            } label: {
                Image(systemName: "sidebar.left")
            }
            .help(LocalizedStringKey(chrome.isLeftColumnCollapsed ? "workspace.chrome.showLeft" : "workspace.chrome.hideLeft"))

            Button {
                WorkspaceColumnVisibility.toggleRight(in: chrome, reduceMotion: reduceMotion)
            } label: {
                Image(systemName: "sidebar.right")
            }
            .help(LocalizedStringKey(chrome.isRightColumnCollapsed ? "workspace.chrome.showRight" : "workspace.chrome.hideRight"))

            if pane == .rag {
                Button {
                    AppDelegate.openSettingsWindow(target: "rag.inference")
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("rag.workspace.settings.open")
            }
        }
    }

    /// 已访问面板保持 SwiftUI 身份，避免重新执行 bootstrap 或让系统重建滚动视图。
    private var panes: some View {
        ZStack {
            if let model = session.rag {
                KnowledgeRAGWorkspaceView(chromeState: session.ragChrome, viewModel: model)
                    .environment(\.ragSettingsNavigation, RAGSettingsNavigationAction {
                        AppDelegate.openSettingsWindow(target: $0)
                    })
                    .id(ObjectIdentifier(model))
                    .modifier(WorkspacePaneVisibility(isActive: session.selectedPane == .rag))
            }
            if let model = session.agent {
                AgentWorkspaceView(
                    viewModel: model, chromeState: session.agentChrome, isEmbedded: true,
                    restoreDraft: { session.savedAgentDraft }
                )
                .id(ObjectIdentifier(model))
                .modifier(WorkspacePaneVisibility(isActive: session.selectedPane == .agent))
            }
            if let model = session.skills {
                SkillWorkspaceContentHost(viewModel: model, chromeState: session.skillChrome)
                    .modifier(WorkspacePaneVisibility(isActive: session.selectedPane == .skills))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: session.selectedPane)
    }

    /// 子视图和系统模态先接收取消命令。正文内的上下文选择器也可能失去输入框焦点。
    private func escape() {
        guard let pane = session.selectedPane else { return }
        switch pane {
        case .rag:
            if session.rag?.dismissWorkspaceTransientPresentation() == true { return }
        case .agent:
            if session.agent?.handleContextPickerEscape() == true { return }
        case .skills:
            break
        }
        onClose()
    }
}

private struct WorkspacePaneVisibility: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
    }
}

/// 只把导入 / 分配确认留给宿主层；内容内部状态仍由 `SkillWorkspaceView` 持有。
private struct SkillWorkspaceContentHost: View {
    @Bindable var viewModel: SkillWorkspaceViewModel
    @Bindable var chromeState: WorkspaceChromeState

    var body: some View {
        SkillWorkspaceView(viewModel: viewModel, chromeState: chromeState, isEmbedded: true)
            .sheet(item: $viewModel.importPresentation) { presentation in
                SkillImportSheet(viewModel: viewModel, presentation: presentation)
                    .appLocaleEnvironment()
            }
            .sheet(item: $viewModel.assignmentPreview) { plan in
                SkillAssignmentReviewSheet(
                    plan: plan,
                    viewModel: viewModel,
                    isBusy: viewModel.isAssignmentBusy,
                    cancel: { viewModel.assignmentPreview = nil },
                    confirm: { Task { await viewModel.executeAssignment(plan) } }
                )
                .appLocaleEnvironment()
            }
    }
}
