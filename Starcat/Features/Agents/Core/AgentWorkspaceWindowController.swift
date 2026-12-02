//
//  AgentWorkspaceWindowController.swift
//  Starcat
//
//  Agent 工作台的 SwiftUI Window Scene 入口与根视图。
//
//  关键约束：工作台必须与主窗口一样由 SwiftUI `Window(id:)` 承载。手工创建
//  `NSWindow + NSHostingController` 会把 NavigationSplitView 降成标题栏下方的内容卡片，
//  无法得到交通灯与 Sidebar 共用同一系统圆角表面的原生 macOS 结构。
//

import AppKit
import SwiftUI

/// Agent 工作台窗口尺寸策略。
enum AgentWorkspaceWindowMetrics {
    static let defaultContentSize = NSSize(width: 1440, height: 820)
    // 三栏展开态与主窗口面临相同的压缩边界；共用硬下限，避免 SwiftUI 在更小窗口中裁切 Sidebar。
    static let minimumContentSize = MainWindowFrameDefaults.contentMinSize
}

/// 保留既有调用面，只负责门禁和打开 SwiftUI Window Scene，不再拥有 AppKit 窗口。
enum AgentWorkspaceWindowController {

    // v2 隔离本次 Window Scene 迁移前后的 restoration 记录，避免错误尺寸继续恢复。
    static let sceneID = "agent-workspace-v2"

    /// 显示 Agent 工作台窗口。
    ///
    /// - Returns: 入口门禁通过且 SwiftUI Scene 动作已注册时返回 `true`。
    @discardableResult
    @MainActor
    static func show(dependencies: AppDependencies) -> Bool {
        guard AIWorkspaceEntryGate.authorizeOpening(
            dependencies: dependencies,
            workspace: .agent
        ) else {
            return false
        }
        guard AIWorkspaceSceneCoordinator.shared.openAgentWindow() else { return false }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}

/// Agent Scene 的窗口级状态根节点；关闭窗口后由 SwiftUI 释放，重开时得到干净状态。
struct AgentWorkspaceSceneRoot: View {

    let dependencies: AppDependencies
    let viewModel: AgentWorkspaceViewModel
    let restoreDraft: () -> AgentComposerDraft?

    @State private var chromeState = WorkspaceChromeState()
    @State private var windowReference = WorkspaceSceneWindowReference()
    /// 语言切换时刷新窗口标题；Scene 标题不跟随 App 内语言，必须手动覆盖。
    @State private var localeStore = LocaleStore.shared

    /// 读取 `localeStore.selection` 注册观察：语言切换 → body 重算 → navigationTitle 更新。
    private var windowTitle: String {
        _ = localeStore.selection
        return String.l10n("agent.workspace.window.title")
    }

    var body: some View {
        AgentWorkspaceView(viewModel: viewModel, chromeState: chromeState, restoreDraft: restoreDraft)
            .appHostEnvironment(dependencies)
            // Window Scene 声明的标题按系统 bundle 语言解析，不跟随 App 内语言设置；
            // 用 navigationTitle 在 SwiftUI 更新周期里按 LocaleStore 选择重新解析。
            .navigationTitle(windowTitle)
            .toolbar(removing: .title)
            .modifier(WorkspaceWindowSizing(
                reference: windowReference,
                minimumContentSize: AgentWorkspaceWindowMetrics.minimumContentSize
            ))
            .toolbar {
                WorkspaceToolbarContent(
                    chromeState: chromeState,
                    onPinnedChange: { isPinned in
                        windowReference.window?.level = isPinned ? .floating : .normal
                    }
                )
            }
            // 让内容表面延伸进系统 toolbar，中栏与 Inspector 顶部保持为同一条连续区域。
            .starcatWindowToolbarChrome(extendsContentTintIntoToolbar: true)
    }
}
