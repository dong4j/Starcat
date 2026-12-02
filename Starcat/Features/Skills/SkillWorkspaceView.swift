//
//  SkillWorkspaceView.swift
//  Starcat
//
//  独立窗口与主窗内嵌 Skill 管理共用的三栏外壳。导航、目录与阅读区分别承担稳定职责，
//  不复用项目详情安装 sheet 的会话状态，也不在视图求值时初始化本机存储。
//

import AppKit
import SwiftUI

private enum SkillWorkspacePage { case library, comparison, scan, market }

/// 两条原生分隔条用于导航、目录与阅读区，复用 Starcat 的窗口与栏宽偏好。
struct SkillWorkspaceView: View {
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var viewModel: SkillWorkspaceViewModel
    @Bindable var chromeState: WorkspaceChromeState
    private let isEmbedded: Bool
    @State private var columnWidths: WorkspaceColumnWidthPersistence
    @State private var page = SkillWorkspacePage.library

    /// 测试注入独立栏宽缓存，避免原生布局回归覆盖用户真实偏好。
    init(
        viewModel: SkillWorkspaceViewModel,
        chromeState: WorkspaceChromeState,
        isEmbedded: Bool = false,
        columnWidths: WorkspaceColumnWidthPersistence? = nil
    ) {
        self.viewModel = viewModel
        self.chromeState = chromeState
        self.isEmbedded = isEmbedded
        _columnWidths = State(initialValue: columnWidths ?? WorkspaceColumnWidthPersistence(
            layout: SkillWorkspaceWindowMetrics.columnLayout, isEmbedded: isEmbedded
        ))
    }

    // 批处理仍借用阅读栏；宽度必须跟随实际插入的分栏，而不只看顶栏按钮状态。
    private var showsReadingColumn: Bool { chromeState.isRightColumnPresented || viewModel.batch != nil }
    private var avoidsWindowButtons: Bool { !isEmbedded && chromeState.isLeftColumnCollapsed }

    var body: some View {
        // NavigationSplitView 在 macOS 26 自动附加工具栏；这里用原生分隔条保留拖拽和宽度记忆。
        HSplitView {
            if !chromeState.isLeftColumnCollapsed { sidebarColumn }
            libraryColumns
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.skillWorkspaceIsEmbedded, isEmbedded)
        .defaultCursorShield()
        .onChange(of: chromeState.leftColumnVisibility) { _, _ in
            columnWidths.cancelPendingPersistence()
        }
        .onChange(of: chromeState.isRightColumnPresented) { _, _ in
            columnWidths.cancelPendingPersistence()
        }
        .onChange(of: viewModel.navigation) { _, _ in
            if viewModel.batch == nil { page = .library }
        }
        .onChange(of: viewModel.placementRequestID) { _, _ in
            if viewModel.batch == nil {
                page = .library
                chromeState.isRightColumnPresented = true
            }
        }
        .onAppear { viewModel.startLibrary() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { viewModel.refreshLibrary() }
        }
        .onDisappear {
            columnWidths.persistLastMeasuredWidths()
            columnWidths.cancelPendingPersistence()
        }
    }

    private var sidebarColumn: some View {
        let toggle: (() -> Void)? = isEmbedded ? nil : { toggleSidebar() }
        return GeometryReader { proxy in
            SkillLibrarySidebar(viewModel: viewModel, page: $page, toggleSidebar: toggle)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                .clipped()
                .onChange(of: proxy.size.width, initial: true) { _, width in
                    columnWidths.scheduleLeftWidthPersistence(width, isCollapsed: chromeState.isLeftColumnCollapsed)
                }
        }
        .frame(
            minWidth: columnWidths.layout.left.minimum,
            idealWidth: columnWidths.leftColumnWidthForPresentation,
            maxWidth: columnWidths.layout.left.maximum,
            minHeight: 0,
            maxHeight: .infinity
        )
        .background(SkillColumnWidthRestorer(preferredWidth: columnWidths.leftColumnWidthForPresentation, isSidebar: true))
        .ignoresSafeArea(.container, edges: .top)
    }

    private var libraryColumns: some View {
        let fillsRemainingWidth = isEmbedded && !showsReadingColumn
        return HSplitView {
            GeometryReader { proxy in
                SkillLibraryList(viewModel: viewModel, chrome: chromeState, isEmbedded: isEmbedded,
                                 showComparison: { page = .comparison }, showScan: { page = .scan }, toggleSidebar: toggleSidebar)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    .clipped()
            }
            // 右栏移除后，目录分配剩余空间；展开时仍遵守原分隔条的拖拽范围。
            .frame(
                minWidth: SkillWorkspaceWindowMetrics.list.minimum,
                idealWidth: SkillWorkspaceWindowMetrics.list.ideal,
                maxWidth: fillsRemainingWidth ? .infinity : SkillWorkspaceWindowMetrics.list.maximum,
                minHeight: 0,
                maxHeight: .infinity
            )
            .ignoresSafeArea(.container, edges: .top)

            if showsReadingColumn {
                GeometryReader { proxy in
                    SkillDetailView(viewModel: viewModel, chrome: chromeState, presentsBatch: page == .library,
                                    showsColumnControl: !isEmbedded, showComparison: { page = .comparison })
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                        .clipped()
                }
                .frame(
                    minWidth: columnWidths.layout.right.minimum,
                    idealWidth: columnWidths.rightColumnWidthForPresentation,
                    maxWidth: columnWidths.layout.right.maximum,
                    minHeight: 0,
                    maxHeight: .infinity
                )
                .background {
                    GeometryReader { proxy in
                        Color.clear.onChange(of: proxy.size.width, initial: true) { _, width in
                            columnWidths.scheduleRightWidthPersistence(width, isCollapsed: chromeState.isRightColumnCollapsed)
                        }
                    }
                }
                .background(SkillColumnWidthRestorer(
                    preferredWidth: columnWidths.rightColumnWidthForPresentation, isSidebar: false
                ))
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .frame(maxWidth: fillsRemainingWidth ? CGFloat.infinity : nil)
        .background(WorkspaceSplitCollapsePolicy(transition: chromeState.columnTransition))
        .opacity(page == .library ? 1 : 0)
        .accessibilityHidden(page != .library)
        .allowsHitTesting(page == .library)
        .overlay {
            switch page {
            case .comparison:
                SkillAssignmentMatrix(viewModel: viewModel, sidebarHidden: avoidsWindowButtons) { page = .library }
            case .scan, .market:
                SkillWorkspaceDirectoryPage(viewModel: viewModel, isMarket: page == .market,
                                           sidebarHidden: avoidsWindowButtons) { page = .library }
            case .library: EmptyView()
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.18), value: page)
        // AppKit 给每个分栏单独创建 hosting view，窗口级设置无法消除这一层的标题栏避让。
        .ignoresSafeArea(.container, edges: .top)
    }

    private func toggleSidebar() {
        WorkspaceColumnVisibility.leftBinding(for: chromeState, reduceMotion: reduceMotion).wrappedValue =
            chromeState.isLeftColumnCollapsed ? .all : .detailOnly
    }
}

/// HSplitView 重新插入阅读栏时可能只采用最小宽度；每次创建只恢复一次有效宽度。
/// 后续拖动与缩窗交回原生分栏，不把测量结果持续反向绑定到分隔条。
private struct SkillColumnWidthRestorer: NSViewRepresentable {
    let preferredWidth: CGFloat
    let isSidebar: Bool

    func makeNSView(context: Context) -> ProbeView {
        ProbeView(preferredWidth: preferredWidth, isSidebar: isSidebar)
    }

    func updateNSView(_ view: ProbeView, context: Context) {}

    /// 只沿阅读栏自己的祖先查找内容分栏，不访问其他窗口或替换系统 delegate。
    final class ProbeView: NSView {
        private let preferredWidth: CGFloat
        private let isSidebar: Bool
        private var didRestoreWidth = false

        init(preferredWidth: CGFloat, isSidebar: Bool) {
            self.preferredWidth = preferredWidth
            self.isSidebar = isSidebar
            super.init(frame: .zero)
            identifier = NSUserInterfaceItemIdentifier(isSidebar ? "skills.sidebarContent" : "skills.readingContent")
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        /// 等原生分栏分配出有效尺寸后再恢复，且先置位，避免祖先重布局时再次执行。
        override func layout() {
            super.layout()
            guard !didRestoreWidth, window != nil, bounds.width > 0 else { return }
            var ancestor = superview
            while let current = ancestor {
                if let split = current as? NSSplitView,
                   split.isVertical, split.arrangedSubviews.count == 2 {
                    didRestoreWidth = true
                    split.identifier = NSUserInterfaceItemIdentifier(isSidebar ? "skills.sidebarSplit" : "skills.readingSplit")
                    // 嵌套分栏先分配外侧，再恢复阅读栏。在 SwiftUI 的首轮 layout 内同步
                    // 写分隔条，会被稍后同一轮的初始宽度覆盖；之后拖动完全交回 AppKit。
                    DispatchQueue.main.async { [weak self, weak split] in
                        guard let self, let split, self.window != nil, split.arrangedSubviews.count == 2 else { return }
                        split.setPosition(self.isSidebar ? self.preferredWidth :
                                            split.bounds.width - self.preferredWidth - split.dividerThickness,
                                          ofDividerAt: 0)
                    }
                    return
                }
                ancestor = current.superview
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Agent 和来源从快照派生，避免显示尚未检测到的工具或来源。
private struct SkillLibrarySidebar: View {
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Bindable var viewModel: SkillWorkspaceViewModel
    @Binding var page: SkillWorkspacePage
    let toggleSidebar: (() -> Void)?
    @Namespace private var selectionSpace
    @State private var showsMoreAgents = false

    private var sortedAgents: [String] {
        let preferred = ["Claude Code", "Codex", "Cursor"]
        return preferred.filter { viewModel.agentNames.contains($0) }
            + viewModel.agentNames.filter { !preferred.contains($0) }
    }

    private var primaryAgents: [String] {
        let base = Array(sortedAgents.prefix(3))
        if let current = viewModel.currentAgent, !base.contains(current), !showsMoreAgents {
            return base + [current]
        }
        return base
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let toggleSidebar {
                HStack {
                    Spacer()
                    SkillBarButton(title: "workspace.chrome.hideLeft", symbol: "sidebar.left", action: toggleSidebar)
                }
                .padding(.trailing, 12)
                .frame(height: 58)

                Text("skills.workspace.title")
                    .font(interfaceScale.font(.workspaceTitle))
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 25)
            } else {
                embeddedHeader
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // 内嵌标题已标出「Skill 库」，避免紧邻的分组标题再重复一次。
                    if toggleSidebar != nil { sectionTitle("skills.workspace.library") }
                    scopeRow(.all, index: 0)
                    scopeRow(.attention, index: 1)
                    scopeRow(.updates, index: 2)
                    if !sortedAgents.isEmpty {
                        sectionTitle("skills.workspace.agents").padding(.top, 26)
                        ForEach(Array(primaryAgents.enumerated()), id: \.element) { index, name in
                            agentRow(name, index: index)
                        }
                        if sortedAgents.count > 3 {
                            Button {
                                withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78)) {
                                    showsMoreAgents.toggle()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: showsMoreAgents ? "chevron.down" : "chevron.right")
                                        .frame(width: 18)
                                    Text(showsMoreAgents ? "githubStarLists.aiGrouping.showLess" : "repo.skills.agents.more")
                                    Spacer()
                                }
                                .font(interfaceScale.font(.body)).foregroundStyle(.secondary)
                                .padding(.horizontal, 11).frame(height: 34).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).focusEffectDisabled()
                            if showsMoreAgents {
                                ForEach(Array(sortedAgents.dropFirst(3).enumerated()), id: \.element) { index, name in
                                    agentRow(name, index: index + 3)
                                }
                            }
                        }
                    }
                    sectionTitle("agent.workspace.section.discovery").padding(.top, 26)
                    Button {
                        page = .market
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "storefront").frame(width: 18)
                            Text("skills.workspace.market.title")
                            Spacer()
                        }
                        .font(interfaceScale.font(.bodyEmphasis))
                        .padding(.horizontal, 11).frame(height: 34)
                        .listRowSurface(index: 0, isSelected: page == .market, selectionNamespace: selectionSpace)
                    }
                    .buttonStyle(.plain).focusEffectDisabled()
                    .accessibilityAddTraits(page == .market ? .isSelected : [])
                }
                .padding(.horizontal, 10)
            }
            .onMoveCommand { direction in
                guard direction == .up || direction == .down else { return }
                let scopes: [SkillWorkspaceNavigation] = [.library(.all), .library(.attention), .library(.updates)]
                let agents = (showsMoreAgents ? sortedAgents : primaryAgents).map(SkillWorkspaceNavigation.agent)
                let choices = scopes + agents
                guard !choices.isEmpty else { return }
                let current = choices.firstIndex(of: viewModel.navigation ?? .library(.all)) ?? 0
                let next = direction == .down ? min(current + 1, choices.count - 1)
                    : direction == .up ? max(current - 1, 0) : current
                page = .library
                viewModel.navigation = choices[next]
            }
            Divider()
            Button { page = .scan } label: {
                HStack(spacing: 10) {
                    Image(systemName: "viewfinder").frame(width: 18).foregroundStyle(.secondary)
                    Text("skills.workspace.scan.title")
                        .font(interfaceScale.font(.bodyEmphasis))
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    scanStatus
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: SkillWorkspaceBarMetrics.statusHeight, alignment: .leading)
                .contentShape(Rectangle())
                .listRowSurface(isSelected: page == .scan, selectionNamespace: selectionSpace)
            }
            .buttonStyle(.plain).focusEffectDisabled()
            .accessibilityAddTraits(page == .scan ? .isSelected : [])
            .disabled(viewModel.scanRoots.isEmpty)
        }
        .background {
            if toggleSidebar == nil {
                SkillEmbeddedSidebarMaterial()
                    .background(SkillEmbeddedWorkspaceSurface.catalog)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            } else {
                SkillWorkspaceSurface.sidebar
            }
        }
    }

    /// 沿用 Agent/RAG 左栏的两行密度；最窄栏只截断文案，不增列宽或挤出图标。
    private var embeddedHeader: some View {
        WorkspaceRailHeader(title: "skills.workspace.title", subtitle: "skills.workspace.library") {
            WorkspaceRailSymbol(name: "square.stack.3d.up")
        } badge: {
            EmptyView()
        }
        .padding(14)
    }

    /// 和「本机扫描」同一行，宽度让给标题；栏变窄时截断，不换到下一行。
    private var scanStatus: some View {
        HStack(spacing: 4) {
            if viewModel.loadState.message != nil {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                Text("skills.workspace.filter.attention")
            } else {
                Text(viewModel.scanRoots.count, format: .number.locale(locale))
                Text("repo.files.tab.folders")
            }
        }
        .font(interfaceScale.font(.bodyEmphasis))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(interfaceScale.font(.captionStrong)).foregroundStyle(.secondary)
            .padding(.horizontal, 11).padding(.bottom, 7)
    }

    private func scopeRow(_ filter: SkillWorkspaceFilter, index: Int) -> some View {
        Button { page = .library; viewModel.navigation = .library(filter) } label: {
            HStack(spacing: 10) {
                Image(systemName: filter.systemImage).frame(width: 18)
                Text(LocalizedStringKey(filter == .all ? "skills.workspace.all" : filter.titleKey))
                Spacer(minLength: 4)
                Text(viewModel.filterCounts[filter, default: 0], format: .number.locale(locale))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .font(interfaceScale.font(.bodyEmphasis))
            .padding(.horizontal, 11).frame(height: 34)
            .listRowSurface(index: index, isSelected: page == .library && viewModel.navigation == .library(filter),
                            selectionNamespace: selectionSpace)
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .accessibilityAddTraits(page == .library && viewModel.navigation == .library(filter) ? .isSelected : [])
    }

    private func agentRow(_ name: String, index: Int) -> some View {
        Button { page = .library; viewModel.navigation = .agent(name) } label: {
            HStack(spacing: 10) {
                SkillWorkspaceAgentIcon(name: name).frame(width: 18)
                Text(verbatim: name).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(interfaceScale.font(.bodyEmphasis))
            .padding(.horizontal, 11).frame(height: 34)
            .listRowSurface(index: index, isSelected: page == .library && viewModel.navigation == .agent(name),
                            selectionNamespace: selectionSpace)
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .accessibilityAddTraits(page == .library && viewModel.navigation == .agent(name) ? .isSelected : [])
    }
}

/// 搜索和筛选只消费快照；刷新失败时保留列表，不将错误根伪装成空库。
private struct SkillLibraryList: View {
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.locale) private var locale
    @Environment(AppDependencies.self) private var dependencies: AppDependencies?
    @Bindable var viewModel: SkillWorkspaceViewModel
    @Bindable var chrome: WorkspaceChromeState
    let isEmbedded: Bool
    let showComparison: () -> Void
    let showScan: () -> Void
    let toggleSidebar: () -> Void
    @State private var isCheckingUpdates = false
    @State private var updateMessage: String?
    @State private var evaluationTask: SkillEvaluationPanelTaskLink?
    @State private var hasNarrowHeader = false
    @State private var isCatalogSearchExpanded = false
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Namespace private var selectionSpace

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkillWorkspaceBar(compact: hasNarrowHeader && chrome.isLeftColumnCollapsed) {
                if !isEmbedded && chrome.isLeftColumnCollapsed {
                    SkillBarButton(title: "workspace.chrome.showLeft", symbol: "sidebar.left", action: toggleSidebar)
                        .padding(.leading, 70)
                }
                title.font(interfaceScale.font(.panelTitle))
                    .lineLimit(1).truncationMode(.tail).layoutPriority(1)
                Spacer(minLength: 8)
                if !isEmbedded && chrome.isRightColumnCollapsed {
                    SkillBarButton(title: "workspace.chrome.showRight", symbol: "sidebar.right") {
                        WorkspaceColumnVisibility.toggleRight(in: chrome, reduceMotion: reduceMotion)
                    }
                }
                SkillBarButton(title: "skills.workspace.compare", symbol: "tablecells", action: showComparison)
                    .disabled(viewModel.placementTargets.isEmpty)
                if !hasNarrowHeader || !chrome.isLeftColumnCollapsed { importButton }
            }
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                // 与主窗口中栏相同：默认只留搜索图标，展开后本行其它控件让位。
                QuickSearchToolbarContent(
                    isExpanded: $isCatalogSearchExpanded,
                    draft: $viewModel.searchText,
                    committedQuery: viewModel.searchText,
                    placeholder: "repo.skills.search",
                    onSubmit: { _ in },
                    onClear: { viewModel.searchText = "" }
                ) {
                    if viewModel.currentAgent != nil {
                        Picker("skills.assignment.title", selection: $viewModel.agentCoverage) {
                            ForEach([SkillAgentCoverage.covered, .available, .attention]) { status in
                                Text(LocalizedStringKey(status.titleKey)).tag(status)
                            }
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        .frame(maxWidth: .infinity)
                    } else {
                        filters
                        Spacer(minLength: 8)
                        Text("awesome.sort.name")
                            .font(interfaceScale.font(.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if viewModel.navigation == .library(.updates), !isCatalogSearchExpanded {
                    HStack {
                        Button("skills.update.check") {
                            guard let service = viewModel.libraryEnvironment?.updates else { return }
                            isCheckingUpdates = true
                            Task {
                                defer { isCheckingUpdates = false }
                                do { try await service.check() } catch { updateMessage = error.localizedDescription }
                                viewModel.refreshLibrary()
                            }
                        }
                        .disabled(isCheckingUpdates || viewModel.libraryEnvironment == nil)
                        if isCheckingUpdates { ProgressView().controlSize(.small) }
                        if let updateMessage { Text(verbatim: updateMessage).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 12)

            if let message = viewModel.loadState.message, !viewModel.items.isEmpty, viewModel.scanRoots.isEmpty {
                DisclosureGroup {
                    Text(verbatim: message).font(interfaceScale.font(.caption))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("repo.skills.scan.incomplete", systemImage: "exclamationmark.triangle")
                        .font(interfaceScale.font(.caption)).lineLimit(1)
                }
                .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text("repo.skills.scan.incomplete")))
                .foregroundStyle(.secondary).padding(.horizontal, 14).padding(.bottom, 8)
            }
            if viewModel.loadState == .loading && viewModel.items.isEmpty {
                ListLoadingSkeleton(rowHeight: 64, showsIcon: true)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else if case .failed(let message) = viewModel.loadState, viewModel.items.isEmpty {
                ContentUnavailableView {
                    Label("repo.skills.status.failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: message)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.visibleItems.isEmpty {
                ContentUnavailableView {
                    Label("repo.skills.list.empty", systemImage: "square.stack.3d.up")
                } description: {
                    Text(LocalizedStringKey(viewModel.searchText.isEmpty
                        ? "skills.workspace.empty.description" : "skills.workspace.search.empty"))
                } actions: {
                    if viewModel.currentAgent != nil, viewModel.agentCoverage == .covered,
                       !viewModel.currentTargetIDs.isEmpty {
                        Button("skills.workspace.coverage.available") { viewModel.agentCoverage = .available }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $viewModel.selectedIDs) {
                    ForEach(Array(viewModel.visibleItems.enumerated()), id: \.element.id) { index, item in
                        SkillLibraryRow(
                            item: item, members: viewModel.members(of: item),
                            hasOtherVariants: !viewModel.otherVariants(of: item).isEmpty,
                            coverage: viewModel.currentAgent.map { viewModel.coverage(of: item, for: $0) }
                        )
                            .listRowSurface(index: index, isSelected: viewModel.selectedIDs.contains(item.id),
                                            selectionNamespace: viewModel.selectedIDs.count == 1 ? selectionSpace : nil)
                            .background(SkillListSelectionAppearance())
                            .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .tag(item.id)
                    }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .stableDetailTransition(value: viewModel.navigation)
            }
            Divider()
            SkillWorkspaceBar(status: true) {
                HStack(spacing: 4) {
                    Text(viewModel.visibleItems.count, format: .number.locale(locale))
                    Text(verbatim: "Skill")
                }
                .font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
                Spacer()
                if hasNarrowHeader && chrome.isLeftColumnCollapsed { importButton }
                if chrome.isLeftColumnCollapsed && viewModel.loadState.message != nil && !viewModel.scanRoots.isEmpty {
                    SkillBarButton(title: "repo.skills.scan.incomplete", symbol: "exclamationmark.triangle", action: showScan)
                }
                if let dependencies, dependencies.distributionGate.isAvailable(.externalToolBridge) {
                    SkillBarButton(title: "skills.evaluation.action", symbol: "checklist") {
                        presentEvaluation(dependencies)
                    }
                    .disabled(viewModel.selectedIDs.isEmpty || viewModel.libraryEnvironment == nil)
                }
                SyncIconButton(isRefreshing: viewModel.loadState == .loading,
                               tooltip: String.l10n("repo.skills.scan.refresh"), action: viewModel.refreshLibrary)
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.18), value: viewModel.items.isEmpty)
        .background(isEmbedded ? SkillEmbeddedWorkspaceSurface.catalog : SkillWorkspaceSurface.catalog)
        .onGeometryChange(for: Bool.self) { $0.size.width < 340 } action: { hasNarrowHeader = $0 }
    }

    private var importButton: some View {
        SkillBarButton(title: "skills.import.title", symbol: "plus") { viewModel.importPresentation = .manual }
            .disabled(viewModel.libraryEnvironment == nil)
    }

    private var filters: some View {
        Menu {
            Picker("skills.workspace.library", selection: $viewModel.ownershipFilter) {
                Text("repo.skills.list.all").tag(SkillLibraryManagementKind?.none)
                Text("skills.workspace.filter.managed").tag(SkillLibraryManagementKind?.some(.managed))
                Text("skills.workspace.filter.external").tag(SkillLibraryManagementKind?.some(.external))
            }
            Picker("skills.workspace.sources", selection: $viewModel.sourceFilter) {
                Text("repo.skills.list.all").tag(String?.none)
                ForEach(viewModel.sources, id: \.self) { source in
                    Text(verbatim: source).tag(Optional(source))
                }
            }
        } label: {
            Label(viewModel.ownershipFilter != nil || viewModel.sourceFilter != nil
                  ? "skills.workspace.sources" : "weekly.filter.source.all", systemImage: "slider.horizontal.3")
                .font(interfaceScale.font(.captionStrong))
        }
        .menuStyle(.borderedButton)
    }

    /// 与现有批量入口一样冻结选中的可见条目，多选顺序沿用目录列表。
    private func presentEvaluation(_ dependencies: AppDependencies) {
        let items = viewModel.visibleItems.filter { viewModel.selectedIDs.contains($0.id) }.map {
            SkillEvaluationPanelItem(target: .library($0.id), name: $0.name, source: $0.source)
        }
        guard !items.isEmpty else { return }
        SkillReviewWindowController.present(
            titleKey: "skills.evaluation.title", size: SkillReviewWindowController.evaluationSize,
            compactSize: SkillReviewWindowController.compactEvaluationSize
        ) { close in
            SkillEvaluationPanel(items: items, service: dependencies.skillEvaluation, rememberedTask: $evaluationTask, close: close)
                .onChange(of: dependencies.databaseScopeRevision) { close() }
                .appHostEnvironment(dependencies)
        }
    }

    private var title: Text {
        switch viewModel.navigation ?? .library(.all) {
        case .library(.all): Text("skills.workspace.all")
        case .library(let filter): Text(LocalizedStringKey(filter.titleKey))
        case .agent(let name), .source(let name): Text(verbatim: name)
        }
    }
}

/// 行内只展示可扫描的信息；完整路径和共享影响留给详情，避免列表膨胀成卡片。
private struct SkillLibraryRow: View {
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    let item: SkillLibraryItem
    let members: [SkillLibraryItem]
    let hasOtherVariants: Bool
    let coverage: SkillAgentCoverage?

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            SkillWorkspaceIcon(name: item.name, size: 38)
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        name.fixedSize()
                        Spacer(minLength: 6)
                        badge.fixedSize()
                    }
                    source
                }
                VStack(alignment: .leading, spacing: 5) {
                    name
                    HStack {
                        source
                        Spacer(minLength: 4)
                        badge
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).frame(minHeight: 64)
        .contentShape(Rectangle())
        .help(item.summary)
    }

    /// 徽章在窄栏让到第二行，名称始终占据第一行的可用宽度。
    private var name: some View {
        Text(verbatim: item.name).font(interfaceScale.font(.rowTitle)).lineLimit(1)
    }

    private var source: some View {
        Text(verbatim: origin).font(interfaceScale.font(.caption))
            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(origin)
    }

    @ViewBuilder private var badge: some View {
        if item.diagnostic != nil || coverage == .attention {
            SkillWorkspaceBadge(title: "skills.workspace.filter.attention", tint: .orange)
        } else if item.hasUpdate {
            SkillWorkspaceBadge(title: "skills.workspace.filter.updates", tint: .accentColor)
        } else if hasOtherVariants {
            SkillWorkspaceBadge(title: "skills.workspace.sameName")
        } else if members.count > 1 {
            HStack(spacing: 3) {
                Text(members.count, format: .number)
                Text("skills.workspace.contentRoots")
            }
            .font(interfaceScale.font(.captionSmall)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var origin: String {
        let origins = Set(members.map(\.workspaceOrigin)).sorted()
        return origins.joined(separator: " · ")
    }
}
