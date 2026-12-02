//
//  MainWindowWorkspace.swift
//  Starcat
//
//  主窗的分面选择、窗口会话与输入状态。主窗三栏独立于该覆盖层。
//

import AppKit
import QuartzCore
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
    private(set) var isPresented = false
    private(set) var canMountPane = false
    private(set) var rag: KnowledgeRAGWorkspaceViewModel?
    private(set) var agent: AgentWorkspaceViewModel?
    private(set) var skills: SkillWorkspaceViewModel?
    let ragChrome = WorkspaceChromeState()
    let agentChrome = WorkspaceChromeState()
    let skillChrome = WorkspaceChromeState()
    @ObservationIgnored private weak var priorResponder: NSResponder?
    @ObservationIgnored private var agentDraftFile: URL?

    /// 退场直到视觉结束仍隔离底层输入。独立保存，切换分面时不使主窗三栏重新求值。
    private(set) var blocksMainWindowInteraction = false
    var pendingMount: MainWindowWorkspacePane? { isPresented && canMountPane ? selectedPane : nil }

    @discardableResult
    func open(
        _ pane: MainWindowWorkspacePane,
        dependencies: AppDependencies,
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

        if !blocksMainWindowInteraction {
            priorResponder = window?.firstResponder
            blocksMainWindowInteraction = true
        }
        if selectedPane != pane { selectedPane = pane }
        if !isPresented { isPresented = true }
        return true
    }

    /// 宿主已提交壳的入场事务后才允许按需挂载真实业务视图。
    func didBeginReveal() {
        guard isPresented, !canMountPane else { return }
        canMountPane = true
    }

    func mount(_ pane: MainWindowWorkspacePane, dependencies: AppDependencies, homeViewModel: HomeViewModel) async {
        guard pendingMount == pane, !Task.isCancelled else { return }
        switch pane {
        case .rag:
            if rag == nil {
                let canApply = await dependencies.loadWorkspaceRAGDrafts { self.pendingMount == pane }
                guard canApply, pendingMount == pane, !Task.isCancelled else { return }
                rag = KnowledgeRAGWorkspaceViewModel(dependencies: dependencies, homeViewModel: homeViewModel)
            }
            rag?.updateWorkspaceHome(homeViewModel)
        case .agent:
            if agent == nil {
                agent = AgentWorkspaceViewModel()
                agentDraftFile = MainWindowWorkspaceDraftFile.agent.url(databasePath: dependencies.database.databasePath)
            }
        case .skills:
            if skills == nil { skills = try? SkillWorkspaceSceneCoordinator.shared.workspaceModel() }
        }
    }

    /// 仅在该实例首次挂载 Run Surface 时读取磁盘。
    var savedAgentDraft: AgentComposerDraft? {
        MainWindowWorkspaceDraftFile.load(AgentComposerDraft.self, from: agentDraftFile)
    }

    func collapse() {
        guard isPresented else { return }
        isPresented = false
    }

    func didFinishCollapse(in window: NSWindow?) {
        guard !isPresented, blocksMainWindowInteraction else { return }
        clearPresentation()
        guard let priorResponder else { return }
        self.priorResponder = nil
        window?.makeFirstResponder(priorResponder)
    }

    /// 停止当前账号运行并移交草稿。Skill 是设备库，账号变更只清仓库来源的导入。
    func endAccountSession(dependencies: AppDependencies) async {
        let ragTasks = finishRAG(dependencies: dependencies, persistsDraft: false)
        let agentTermination = finishAgent()
        if selectedPane != .skills { clearPresentation() }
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
        clearPresentation()
        priorResponder = nil
    }

    private func clearPresentation() {
        isPresented = false
        canMountPane = false
        selectedPane = nil
        blocksMainWindowInteraction = false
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

/// AppKit 与工作区顶栏共享的几何：水平避让已包含命中留白，纵向中心不含留白。
struct MainWindowWorkspaceControlsGeometry: Equatable {
    var leadingInset: CGFloat = 0
    var centerFromTop: CGFloat?
}

/// 和图谱一样在同一 NSWindow 的内容父层挂载，不让原工具栏避让或参与分栏尺寸协商。
/// 与图谱不同，收起不拆分面，并由 SwiftUI 取消命令维持输入法、sheet、面板的 Esc 顺序。
@MainActor
struct MainWindowWorkspaceOverlay<Content: View>: NSViewRepresentable {
    let isPresented: Bool
    let blocksInteraction: Bool
    var reduceMotion = false
    var onReveal: () -> Void = {}
    var onCollapse: () -> Void = {}
    @ViewBuilder let content: (MainWindowWorkspaceControlsGeometry) -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onLayout = { [weak coordinator = context.coordinator, weak probe] in
            if let probe { coordinator?.scheduleLayout(from: probe) }
        }
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) {
        let environment = context.environment
        let content = self.content
        context.coordinator.update(
            from: probe, isPresented: isPresented, blocksInteraction: blocksInteraction, reduceMotion: reduceMotion,
            onReveal: onReveal, onCollapse: onCollapse
        ) { geometry in
            AnyView(content(geometry).environment(\.self, environment))
        }
    }

    static func dismantleNSView(_ probe: Probe, coordinator: Coordinator) {
        probe.onLayout = nil
        coordinator.detach()
    }

    final class Probe: NSView {
        var onLayout: (() -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onLayout?() }
        override func layout() { super.layout(); onLayout?() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        let cover = MainWindowWorkspaceCoverView()
        private let trafficLightBackdrop = TrafficLightBackdrop()
        private let trafficLightFill = WindowBackgroundView()
        private var host: NSHostingView<AnyView>?
        private var content: ((MainWindowWorkspaceControlsGeometry) -> AnyView)?
        private var appliedControlsGeometry: MainWindowWorkspaceControlsGeometry?
        private var needsRootUpdate = false
        private var layoutScheduled = false
        private var desiredPresentation = false
        private var settledPresentation = false
        private var reduceMotion = true
        private var onReveal: () -> Void = {}
        private var onCollapse: () -> Void = {}
        private var motionTarget: Bool?
        private var motionHeight: CGFloat = 0
        private var motionStart: CGFloat = 0
        private var motionID = UUID()
        private let motionKey = "workspaceSlide"

        init() {
            cover.wantsLayer = true
            cover.layer?.masksToBounds = true
            cover.layer?.opacity = 0
            cover.setAccessibilityHidden(true)
            trafficLightBackdrop.wantsLayer = true
            trafficLightBackdrop.layer?.masksToBounds = true
            trafficLightBackdrop.layer?.opacity = 0
            trafficLightBackdrop.addSubview(trafficLightFill)
        }

        func update(
            from probe: Probe, isPresented: Bool, blocksInteraction: Bool = false, reduceMotion: Bool = true,
            onReveal: @escaping () -> Void = {}, onCollapse: @escaping () -> Void = {},
            content: @escaping (MainWindowWorkspaceControlsGeometry) -> AnyView
        ) {
            desiredPresentation = isPresented
            self.reduceMotion = reduceMotion
            self.onReveal = onReveal
            self.onCollapse = onCollapse
            cover.blocksInteraction = isPresented || blocksInteraction || cover.blocksInteraction
            self.content = content
            needsRootUpdate = true
            scheduleLayout(from: probe)
        }

        /// AppKit may still be laying out the toolbar when SwiftUI evaluates the probe.
        func scheduleLayout(from probe: Probe) {
            guard !layoutScheduled else { return }
            layoutScheduled = true
            DispatchQueue.main.async { [weak self, weak probe] in
                guard let self else { return }
                self.layoutScheduled = false
                if let probe { self.layout(from: probe) }
            }
        }

        private func layout(from probe: Probe) {
            // 首次打开也要从收起位置起步；先挂空工作区，实际分面仍由 session 按需创建。
            guard let window = probe.window, let container = window.contentView?.superview, let content else { return }
            if cover.superview !== container {
                cover.frame = container.bounds
                cover.autoresizingMask = [.width, .height]
                cover.onResize = { [weak self, weak probe] in
                    if let probe { self?.scheduleLayout(from: probe) }
                }
                container.addSubview(cover, positioned: .above, relativeTo: nil)
            } else if cover.frame != container.bounds {
                cover.frame = container.bounds
            }
            let controlsGeometry = updateTrafficLights(in: window)
            let hadHost = host != nil
            if hadHost { updateMotion(in: window) }
            if needsRootUpdate || appliedControlsGeometry != controlsGeometry {
                needsRootUpdate = false
                appliedControlsGeometry = controlsGeometry
                // AnyView 的实际类型不变，更新环境和边距不会重建各面板。
                if let host {
                    host.rootView = content(controlsGeometry)
                } else {
                    let host = NSHostingView(rootView: content(controlsGeometry))
                    host.sizingOptions = []
                    host.safeAreaRegions = []
                    host.frame = cover.bounds
                    host.autoresizingMask = [.width, .height]
                    cover.addSubview(host)
                    self.host = host
                }
            }
            if !hadHost { updateMotion(in: window) }
        }

        /// 在透明外层只裁剪合成边界。位移作用于宿主子层，SwiftUI 仍按整窗尺寸布局。
        private func updateMotion(in window: NSWindow) {
            guard let layer = cover.layer, let backdropLayer = trafficLightBackdrop.layer else { return }
            let height = cover.bounds.height
            let target = desiredPresentation
            let destination: CGFloat = target ? 0 : -height
            let priorMotion = motionTarget
            if priorMotion == nil && settledPresentation == target && motionHeight == height &&
                cover.blocksInteraction == target { return }
            if priorMotion == target && motionHeight == height && !reduceMotion {
                // 标题栏可能在途中重挂背景，但仍复用相同的合成动画时钟。
                if trafficLightBackdrop.superview != nil && backdropLayer.animation(forKey: motionKey) == nil,
                   let animation = layer.animation(forKey: motionKey) {
                    backdropLayer.add(animation, forKey: motionKey)
                }
                return
            }
            let start: CGFloat
            if priorMotion != nil {
                start = layer.presentation()?.sublayerTransform.m42 ?? motionStart
            } else {
                start = settledPresentation ? 0 : -height
            }
            let beginReveal = target && (priorMotion == false || (priorMotion == nil && !settledPresentation))
            let endsCollapse = !target && (priorMotion != nil || settledPresentation || cover.blocksInteraction)
            let id = UUID()
            motionID = id
            motionTarget = nil
            motionHeight = height
            cover.blocksInteraction = target || endsCollapse
            cover.acceptsPanelEvents = false
            cover.setAccessibilityHidden(true)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for motionLayer in [layer, backdropLayer] {
                motionLayer.removeAnimation(forKey: motionKey)
                motionLayer.opacity = 1
                motionLayer.sublayerTransform = CATransform3DMakeTranslation(0, destination, 0)
            }
            if !reduceMotion && abs(destination - start) > 0.5 {
                motionTarget = target
                motionStart = start
                let animation = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
                animation.fromValue = start
                animation.toValue = destination
                animation.duration = 0.25
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                CATransaction.setCompletionBlock { [weak self, weak window] in
                    Task { @MainActor in
                        guard let self, let window, self.motionID == id else { return }
                        self.finishMotion(target, notify: !target, in: window)
                    }
                }
                layer.add(animation, forKey: motionKey)
                if trafficLightBackdrop.superview != nil { backdropLayer.add(animation, forKey: motionKey) }
            }
            CATransaction.commit()
            if beginReveal {
                focusHost(in: window)
                // 先提交合成位移，下一轮主线程再允许 SwiftUI 首次挂载业务树。
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.desiredPresentation else { return }
                    self.onReveal()
                }
            }
            if motionTarget == nil { finishMotion(target, notify: endsCollapse, in: window) }
        }

        private func finishMotion(_ presented: Bool, notify: Bool, in window: NSWindow) {
            guard desiredPresentation == presented else { return }
            motionTarget = nil
            settledPresentation = presented
            cover.blocksInteraction = presented
            cover.acceptsPanelEvents = presented
            cover.setAccessibilityHidden(!presented)
            if presented {
                focusHost(in: window)
            } else {
                // 收起后尺寸可能先于布局回调变化。让原尺寸的位移在此期间也不漏出底边。
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cover.layer?.opacity = 0
                trafficLightBackdrop.layer?.opacity = 0
                CATransaction.commit()
            }
            if notify { onCollapse() }
        }

        private func focusHost(in window: NSWindow) {
            guard let host, window.isKeyWindow, window.attachedSheet == nil,
                  (window.firstResponder as? NSView)?.isDescendant(of: host) != true else { return }
            window.makeFirstResponder(host)
        }

        /// 只让原生窗口按钮透过遮罩，并用工作区同色底挡住按钮下面的旧主窗。
        /// 不移走系统按钮或关掉 toolbar：这样保留原生命中、全屏操作和底层三栏几何。
        private func updateTrafficLights(in window: NSWindow) -> MainWindowWorkspaceControlsGeometry {
            let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let buttons = types.compactMap { window.standardWindowButton($0) }
                .filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty }
            guard let button = buttons.first, let titlebar = button.superview else {
                cover.setTrafficLightFrame(.null)
                trafficLightBackdrop.removeFromSuperview()
                return .init()
            }
            let buttonBounds = buttons.reduce(CGRect.null) { $0.union($1.convert($1.bounds, to: cover)) }
            let frame = buttonBounds.insetBy(dx: -4, dy: -4).intersection(cover.bounds)
            cover.setTrafficLightFrame(frame)
            if trafficLightBackdrop.superview !== titlebar {
                titlebar.addSubview(trafficLightBackdrop, positioned: .below, relativeTo: button)
            }
            trafficLightBackdrop.frame = frame.isNull ? .zero : titlebar.convert(frame, from: cover)
            // 按钮孔只填面板扫过的部分。填充的上沿对齐面板上沿，共用同一纵向位移。
            let panelTop = trafficLightBackdrop.convert(NSPoint(x: 0, y: cover.bounds.maxY), from: cover).y
            trafficLightFill.frame = CGRect(x: 0, y: 0, width: trafficLightBackdrop.bounds.width, height: max(0, panelTop))
            guard cover.bounds.intersects(buttonBounds) else {
                return .init(leadingInset: frame.isNull ? 0 : frame.maxX)
            }
            // WindowCover 采用 AppKit 的非 flipped 坐标；SwiftUI 顶栏从上至下布局。
            return .init(leadingInset: frame.maxX, centerFromTop: cover.bounds.maxY - buttonBounds.midY)
        }

        func detach() {
            content = nil
            appliedControlsGeometry = nil
            motionID = UUID()
            motionTarget = nil
            motionHeight = 0
            desiredPresentation = false
            settledPresentation = false
            cover.blocksInteraction = false
            cover.acceptsPanelEvents = false
            cover.layer?.removeAnimation(forKey: motionKey)
            trafficLightBackdrop.layer?.removeAnimation(forKey: motionKey)
            cover.onResize = nil
            cover.removeFromSuperview()
            trafficLightBackdrop.removeFromSuperview()
            host?.removeFromSuperview()
            host = nil
        }
    }

    /// 截断底色补片，不参与按钮命中。
    private final class TrafficLightBackdrop: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private final class WindowBackgroundView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.windowBackgroundColor.setFill()
            dirtyRect.fill()
        }
    }
}

/// 透明宿主负责裁剪和隔离输入。退场期间继续阻挡输入，直到原窗口已完整露出。
final class MainWindowWorkspaceCoverView: NSView {
    var blocksInteraction = false
    var acceptsPanelEvents = false
    var onResize: (() -> Void)?
    private(set) var trafficLightFrame = CGRect.null
    private var maskBounds = CGRect.null

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?()
    }

    func setTrafficLightFrame(_ frame: CGRect) {
        guard frame != trafficLightFrame || bounds != maskBounds else { return }
        trafficLightFrame = frame
        maskBounds = bounds
        if frame.isNull || frame.isEmpty {
            layer?.mask = nil
            return
        }
        let path = CGMutablePath()
        path.addRect(bounds)
        path.addRect(frame)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = path
        mask.fillRule = .evenOdd
        layer?.mask = mask
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard blocksInteraction, bounds.contains(localPoint), !trafficLightFrame.contains(localPoint) else { return nil }
        // AppKit 命中按模型坐标计算，位移期间不能把点击交给尚未到位的 SwiftUI 控件。
        if acceptsPanelEvents, let target = super.hitTest(point) { return target }
        return self
    }
}

/// 同一排控件按实际高度布置，避免固定标题栏高度在字号或系统变化时错位。
struct MainWindowWorkspaceToolbarLayout: Layout {
    let centerFromTop: CGFloat?
    private let edgePadding: CGFloat = 8

    private func topPadding(for rowHeight: CGFloat) -> CGFloat {
        centerFromTop.map { max(0, $0 - rowHeight / 2) } ?? edgePadding
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let row = subviews.first else { return .zero }
        let size = row.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: topPadding(for: size.height) + size.height + edgePadding)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let row = subviews.first else { return }
        let rowProposal = ProposedViewSize(width: bounds.width, height: nil)
        let rowHeight = row.sizeThatFits(rowProposal).height
        row.place(at: CGPoint(x: bounds.minX, y: bounds.minY + topPadding(for: rowHeight)),
                  anchor: .topLeading, proposal: rowProposal)
    }
}

/// 共享顶栏是覆盖层的一部分，保留系统窗口控制与原主窗的分栏和滚动宿主。
struct MainWindowWorkspaceView: View {
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @FocusState private var focus: MainWindowWorkspacePane?
    let session: MainWindowWorkspaceSession
    let dependencies: AppDependencies
    let homeViewModel: HomeViewModel
    let nativeWindowControls: MainWindowWorkspaceControlsGeometry
    let onSelect: (MainWindowWorkspacePane) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            panes
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand(perform: escape)
        .onChange(of: session.selectedPane, initial: true) { _, pane in
            focus = pane
        }
        .task(id: session.pendingMount) { [pane = session.pendingMount] in
            guard let pane else { return }
            await session.mount(pane, dependencies: dependencies, homeViewModel: homeViewModel)
        }
    }

    private var bar: some View {
        MainWindowWorkspaceToolbarLayout(centerFromTop: nativeWindowControls.centerFromTop) {
            barControls
                .padding(.leading, max(16, nativeWindowControls.leadingInset + 8))
                .padding(.trailing, 16)
        }
    }

    private var barControls: some View {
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
                .frame(height: 24)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
            columnControls
            SheetCloseButton(action: onClose)
        }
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
        // 整窗开关已经有单独的位移。局部淡入淡出只用于已展开时切换分面。
        .animation(reduceMotion || !session.canMountPane ? nil : .easeOut(duration: 0.18), value: session.selectedPane)
    }

    /// 子视图和系统模态先接收取消命令。正文内的上下文选择器也可能失去输入框焦点。
    private func escape() {
        guard session.isPresented, let pane = session.selectedPane else { return }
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
            .disabled(!isActive) // 隐藏分面保留任务，但其快捷键不能抢走当前面板的 Esc。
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
