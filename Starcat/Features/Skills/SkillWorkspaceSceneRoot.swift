//
//  SkillWorkspaceSceneRoot.swift
//  Starcat
//
//  Skill 独立窗口的原生 chrome、字号与尺寸边界。复用 Agent/RAG 的
//  Window Scene 和分栏实现，仅使用本功能自己的宽度键。
//

import AppKit
import SwiftUI

/// 三栏都有独立拖动范围。中栏默认比旧目录更宽，右栏仍是主要阅读区。
enum SkillWorkspaceWindowMetrics {
    /// 初次打开与主窗口同一内容尺寸。主窗口默认尺寸改了，这里跟着走。
    static let defaultContentSize = MainWindowFrameDefaults.defaultSize
    static let minimumContentSize = CGSize(width: 1040, height: 640)
    /// 目录宽度由左右分隔条共同决定，这里只约束它自己的可拖范围。
    /// 不另存一份目录宽度，避免和右栏恢复值互相覆盖。
    static let list = WorkspaceColumnLayout.Column(
        minimum: 320, ideal: 520, maximum: 960,
        defaultsKey: "skillWorkspace.catalogWidth"
    )
    static let columnLayout = WorkspaceColumnLayout(
        left: .init(
            minimum: 180, ideal: 240, maximum: 420,
            defaultsKey: "skillWorkspace.sidebarWidth"
        ),
        right: .init(
            // 换键后不再沿用旧 ideal 864。已保存的窄目录会把新的默认中栏宽度盖掉。
            minimum: 480, ideal: 678, maximum: 1100,
            defaultsKey: "skillWorkspace.detailWidth.v2"
        )
    )
}

/// 窗口级 chrome 随窗口释放，内容会话由应用级协调器保留。
struct SkillWorkspaceSceneRoot: View {
    @Bindable var viewModel: SkillWorkspaceViewModel

    @State private var chromeState = WorkspaceChromeState()
    @State private var windowReference = WorkspaceSceneWindowReference()
    @State private var localeStore = LocaleStore.shared
    @Environment(\.scenePhase) private var scenePhase

    /// Scene 标题不自动跟随应用语言，沿用现有工作台的显式观察方式。
    private var windowTitle: String {
        _ = localeStore.selection
        return String.l10n("skills.workspace.title")
    }

    var body: some View {
        SkillWorkspaceView(viewModel: viewModel, chromeState: chromeState)
            .modifier(WorkspaceWindowSizing(
                reference: windowReference,
                minimumContentSize: SkillWorkspaceWindowMetrics.minimumContentSize
            ))
            .onChange(of: chromeState.isPinned) { _, pinned in
                windowReference.window?.level = pinned ? .floating : .normal
            }
            .onChange(of: windowReference.window, initial: true) { _, window in
                guard let window else { return }
                window.styleMask.insert(.fullSizeContentView)
                window.toolbar = nil
                window.title = windowTitle
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
            }
            .onChange(of: windowTitle) { _, title in windowReference.window?.title = title }
            .onGeometryChange(for: Bool.self) { geometry in
                geometry.size.width <= SkillWorkspaceWindowMetrics.minimumContentSize.width + 40
            } action: { compact in
                if compact {
                    WorkspaceColumnVisibility.leftBinding(for: chromeState).wrappedValue = .detailOnly
                }
            }
            .sheet(item: $viewModel.importPresentation) { presentation in
                SkillImportSheet(viewModel: viewModel, presentation: presentation).appLocaleEnvironment()
            }
            .sheet(item: $viewModel.assignmentPreview) { plan in
                SkillAssignmentReviewSheet(plan: plan, viewModel: viewModel, isBusy: viewModel.isAssignmentBusy, cancel: {
                    viewModel.assignmentPreview = nil
                }, confirm: {
                    Task { await viewModel.executeAssignment(plan) }
                })
                .appLocaleEnvironment()
            }
            .onAppear { viewModel.startLibrary() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { viewModel.refreshLibrary() }
            }
            // macOS 可保留已关闭 Window 的 SwiftUI 树；显式窗口通知负责资源生命周期，
            // onAppear／onDisappear 仍覆盖内容树实际创建与销毁，两条路径都幂等。
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
                if let window = event.object as? NSWindow, window === windowReference.window {
                    viewModel.startLibrary()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                if let window = event.object as? NSWindow, window === windowReference.window {
                    viewModel.stopLibrary()
                }
            }
            .onDisappear {
                viewModel.stopLibrary()
                windowReference.window?.level = .normal
            }
            .ignoresSafeArea(.container, edges: .top)
    }
}
