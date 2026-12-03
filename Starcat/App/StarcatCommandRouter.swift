//
//  StarcatCommandRouter.swift
//  Starcat
//
//  应用级快捷键命令路由。
//
//  为什么需要独立路由：
//  - Settings 是独立 Scene，成为 key window 后拿不到主窗口的 FocusedValue；
//  - 主窗口又有列表 / 详情两个刷新目标，必须保留最后一次明确交互的列作为兜底；
//  - 各业务页面已经有成熟刷新闭包，命令层只登记和转发，不能复制网络逻辑。
//

import Observation
import SwiftUI

/// 菜单命令可执行动作。标题用于菜单语义，`perform` 始终在 MainActor 执行 UI 路由。
@MainActor
struct StarcatCommandAction {
    let title: String
    let isEnabled: Bool
    let perform: @MainActor @Sendable () -> Void
}

/// 主窗口内可被 `⌘R` 刷新的两类目标。
enum StarcatRefreshPane: String, Sendable {
    case list
    case detail
}

/// 主窗口与独立 Settings Scene 共用的命令状态。
///
/// 路由只保存短生命周期 UI 闭包；每个发布者带 owner ID，并在消失时按 owner 清理，
/// 避免旧页面的 `onDisappear` 把新页面刚登记的动作误删掉。
@MainActor
@Observable
final class StarcatCommandRouter {

    /// 应用进程内唯一的命令路由。
    ///
    /// AppKit 自建的 `NSHostingController` 不继承 `StarcatApp` Scene 的 environment，
    /// 但它们仍要把刷新与仓库 AI 动作登记到同一套菜单命令中。集中实例既避免漏注入
    /// 导致 `@Environment(StarcatCommandRouter.self)` 断言崩溃，也避免独立窗口创建
    /// 第二套路由后让快捷键操作到错误窗口。
    static let shared = StarcatCommandRouter()

    private struct RegisteredAction {
        let ownerID: UUID
        let action: StarcatCommandAction
    }

    private struct MainWindowActions {
        let ownerID: UUID
        let globalSearchShortcut: KeyboardShortcutConfiguration
        let openGlobalSearch: @MainActor @Sendable () -> Void
        let openKnowledgeRAGWorkspace: @MainActor @Sendable () -> Void
        let showDailyRecommendations: @MainActor @Sendable () -> Void
    }

    private var mainWindowActions: MainWindowActions?
    private var listRefreshAction: RegisteredAction?
    private var detailRefreshAction: RegisteredAction?
    private var repositoryAIAction: RegisteredAction?
    private var readmeFindAction: RegisteredAction?

    private(set) var activeRefreshPane: StarcatRefreshPane = .list

    var globalSearchShortcut: KeyboardShortcutConfiguration {
        mainWindowActions?.globalSearchShortcut ?? .globalSearchDefault
    }

    var canOpenGlobalSearch: Bool { mainWindowActions != nil }
    var canOpenKnowledgeRAGWorkspace: Bool { mainWindowActions != nil }
    var canShowDailyRecommendations: Bool { mainWindowActions != nil }
    var canOpenCurrentRepositoryAI: Bool {
        isRepositoryAIAvailable(preferred: nil)
    }

    /// 当前 `⌘R` 目标。详情不可刷新时必须回退列表，不能让按键静默失效。
    var currentRefreshAction: StarcatCommandAction? {
        if activeRefreshPane == .detail,
           let detail = detailRefreshAction?.action,
           detail.isEnabled {
            return detail
        }
        return listRefreshAction?.action
    }

    func registerMainWindowActions(
        ownerID: UUID,
        globalSearchShortcut: KeyboardShortcutConfiguration,
        openGlobalSearch: @escaping @MainActor @Sendable () -> Void,
        openKnowledgeRAGWorkspace: @escaping @MainActor @Sendable () -> Void,
        showDailyRecommendations: @escaping @MainActor @Sendable () -> Void
    ) {
        mainWindowActions = MainWindowActions(
            ownerID: ownerID,
            globalSearchShortcut: globalSearchShortcut,
            openGlobalSearch: openGlobalSearch,
            openKnowledgeRAGWorkspace: openKnowledgeRAGWorkspace,
            showDailyRecommendations: showDailyRecommendations
        )
    }

    func unregisterMainWindowActions(ownerID: UUID) {
        guard mainWindowActions?.ownerID == ownerID else { return }
        mainWindowActions = nil
    }

    func openGlobalSearch() {
        mainWindowActions?.openGlobalSearch()
    }

    func openKnowledgeRAGWorkspace() {
        mainWindowActions?.openKnowledgeRAGWorkspace()
    }

    /// 调试菜单复用主窗口展示入口，避免另建批次或重置已保存的翻牌进度
    func showDailyRecommendations() {
        mainWindowActions?.showDailyRecommendations()
    }

    /// 优先执行 key window 通过 FocusedValues 发布的仓库 AI 动作。
    ///
    /// 多个详情窗口会同时存在，单例路由里的 fallback 只能表示最后登记者；focused
    /// action 才能准确表示当前 key window，避免快捷键操作到后台窗口的仓库。
    func openCurrentRepositoryAI(preferred action: StarcatCommandAction? = nil) {
        guard let resolved = resolvedRepositoryAIAction(preferred: action) else { return }
        resolved.perform()
    }

    func isRepositoryAIAvailable(preferred action: StarcatCommandAction?) -> Bool {
        resolvedRepositoryAIAction(preferred: action) != nil
    }

    /// Refresh 同样优先服从 key window；router 状态只用于 first responder
    /// 暂时没有发布 focused value 时的菜单 fallback。
    func refreshCurrentContent(preferred action: StarcatCommandAction? = nil) {
        let resolved = action?.isEnabled == true ? action : currentRefreshAction
        guard let resolved, resolved.isEnabled else { return }
        resolved.perform()
    }

    func isRefreshAvailable(preferred action: StarcatCommandAction?) -> Bool {
        action?.isEnabled == true || currentRefreshAction?.isEnabled == true
    }

    /// 同一栏重复激活必须 no-op。
    ///
    /// `@Observable` 的 setter 即使新旧值相等也会 `withMutation`；README 滚动会高频调用
    /// `activate(.detail)`。若每次都通知观察者，SwiftUI 会在主线程重算 Commands / 详情树，
    /// 与 `KnowledgeRAGIndexBuilder` 的 Notification Task 叠在一起会把 Observation AccessList
    /// 打坏（PAC / SIGSEGV）。
    func activate(_ pane: StarcatRefreshPane) {
        guard activeRefreshPane != pane else { return }
        activeRefreshPane = pane
    }

    func registerRefreshAction(
        _ action: StarcatCommandAction,
        pane: StarcatRefreshPane,
        ownerID: UUID
    ) {
        let registered = RegisteredAction(ownerID: ownerID, action: action)
        switch pane {
        case .list:
            listRefreshAction = registered
        case .detail:
            detailRefreshAction = registered
        }
    }

    func unregisterRefreshAction(pane: StarcatRefreshPane, ownerID: UUID) {
        switch pane {
        case .list:
            guard listRefreshAction?.ownerID == ownerID else { return }
            listRefreshAction = nil
        case .detail:
            guard detailRefreshAction?.ownerID == ownerID else { return }
            detailRefreshAction = nil
        }
    }

    func registerRepositoryAIAction(_ action: StarcatCommandAction, ownerID: UUID) {
        repositoryAIAction = RegisteredAction(ownerID: ownerID, action: action)
    }

    func unregisterRepositoryAIAction(ownerID: UUID) {
        guard repositoryAIAction?.ownerID == ownerID else { return }
        repositoryAIAction = nil
    }

    func registerReadmeFindAction(_ action: StarcatCommandAction, ownerID: UUID) {
        readmeFindAction = RegisteredAction(ownerID: ownerID, action: action)
    }

    func unregisterReadmeFindAction(ownerID: UUID) {
        guard readmeFindAction?.ownerID == ownerID else { return }
        readmeFindAction = nil
    }

    /// README 页内查找入口。独立 README 窗必须先走本窗 FocusedValue，不能掉进主窗口残留动作。
    func performReadmeFind(preferred action: StarcatCommandAction? = nil) {
        let resolved = action?.isEnabled == true ? action : readmeFindAction?.action
        guard let resolved, resolved.isEnabled else { return }
        resolved.perform()
    }

    func isReadmeFindAvailable(preferred action: StarcatCommandAction? = nil) -> Bool {
        action?.isEnabled == true || readmeFindAction?.action.isEnabled == true
    }

    private func resolvedRepositoryAIAction(
        preferred action: StarcatCommandAction?
    ) -> StarcatCommandAction? {
        if let action, action.isEnabled {
            return action
        }
        guard repositoryAIAction?.action.isEnabled == true else { return nil }
        return repositoryAIAction?.action
    }
}

private struct StarcatRefreshActionFocusedValueKey: FocusedValueKey {
    typealias Value = StarcatCommandAction
}

private struct StarcatRepositoryAIActionFocusedValueKey: FocusedValueKey {
    typealias Value = StarcatCommandAction
}

private struct StarcatReadmeFindActionFocusedValueKey: FocusedValueKey {
    typealias Value = StarcatCommandAction
}

extension FocusedValues {
    /// key window 在主窗口时，优先遵守真实 first responder 所在列。
    var starcatRefreshAction: StarcatCommandAction? {
        get { self[StarcatRefreshActionFocusedValueKey.self] }
        set { self[StarcatRefreshActionFocusedValueKey.self] = newValue }
    }

    /// 当前 key window 的仓库 AI 动作；避免多详情窗口共用 fallback 时串仓库。
    var starcatRepositoryAIAction: StarcatCommandAction? {
        get { self[StarcatRepositoryAIActionFocusedValueKey.self] }
        set { self[StarcatRepositoryAIActionFocusedValueKey.self] = newValue }
    }

    /// key window 正在显示的 README 页内查找。独立窗靠它避免搜到主窗口那份 README。
    var starcatReadmeFindAction: StarcatCommandAction? {
        get { self[StarcatReadmeFindActionFocusedValueKey.self] }
        set { self[StarcatReadmeFindActionFocusedValueKey.self] = newValue }
    }
}

/// 把页面已有刷新闭包登记到菜单路由，并记录用户最后明确点击的列。
private struct StarcatRefreshCommandModifier: ViewModifier {
    @Environment(StarcatCommandRouter.self) private var router
    @Environment(\.isEnabled) private var isViewEnabled
    @Environment(MainWindowWorkspaceSession.self) private var workspaceSession: MainWindowWorkspaceSession?
    @State private var ownerID = UUID()

    let pane: StarcatRefreshPane
    let identity: String
    let title: String
    let isEnabled: Bool
    let action: @MainActor @Sendable () -> Void

    // 主窗仍以原样绘制，菜单从对应动作读取覆盖状态，避免重设整棵视图的 isEnabled。
    private var isCommandEnabled: Bool {
        isEnabled && isViewEnabled && workspaceSession?.blocksMainWindowInteraction != true
    }

    func body(content: Content) -> some View {
        let command = StarcatCommandAction(title: title, isEnabled: isCommandEnabled, perform: action)

        content
            .focusedValue(\.starcatRefreshAction, command)
            .simultaneousGesture(TapGesture().onEnded {
                router.activate(pane)
            })
            .onAppear {
                router.registerRefreshAction(command, pane: pane, ownerID: ownerID)
            }
            .onChange(of: identity) { _, _ in
                router.registerRefreshAction(command, pane: pane, ownerID: ownerID)
            }
            .onChange(of: isCommandEnabled) { _, _ in
                router.registerRefreshAction(command, pane: pane, ownerID: ownerID)
            }
            .onDisappear {
                router.unregisterRefreshAction(pane: pane, ownerID: ownerID)
            }
    }
}

/// 所有仓库详情共用的 AI 命令发布器。是否可用由详情现有 `.ai` action 决定，
/// 因而快捷键不会绕过登录或 Star 状态门禁。
private struct StarcatRepositoryAICommandModifier: ViewModifier {
    @Environment(StarcatCommandRouter.self) private var router
    @Environment(\.isEnabled) private var isViewEnabled
    @Environment(MainWindowWorkspaceSession.self) private var workspaceSession: MainWindowWorkspaceSession?
    @State private var ownerID = UUID()

    let identity: String
    let isEnabled: Bool
    let action: @MainActor @Sendable () -> Void

    private var isCommandEnabled: Bool {
        isEnabled && isViewEnabled && workspaceSession?.blocksMainWindowInteraction != true
    }

    func body(content: Content) -> some View {
        let command = StarcatCommandAction(
            title: String.l10n("commands.actions.openSelectedRepoAI"),
            isEnabled: isCommandEnabled,
            perform: action
        )

        content
            .focusedValue(\.starcatRepositoryAIAction, command)
            .simultaneousGesture(TapGesture().onEnded {
                router.activate(.detail)
            })
            .onAppear {
                router.registerRepositoryAIAction(command, ownerID: ownerID)
            }
            .onChange(of: identity) { _, _ in
                router.registerRepositoryAIAction(command, ownerID: ownerID)
            }
            .onChange(of: isCommandEnabled) { _, _ in
                router.registerRepositoryAIAction(command, ownerID: ownerID)
            }
            .onDisappear {
                router.unregisterRepositoryAIAction(ownerID: ownerID)
            }
    }
}

/// README 页内查找。滚动仍记为详情栏，供 `⌘R` 判断刷新目标。
private struct StarcatReadmeFindCommandModifier: ViewModifier {
    @Environment(StarcatCommandRouter.self) private var router
    @Environment(\.isEnabled) private var isViewEnabled
    @Environment(MainWindowWorkspaceSession.self) private var workspaceSession: MainWindowWorkspaceSession?
    @State private var ownerID = UUID()

    let identity: String
    let isEnabled: Bool
    let action: @MainActor @Sendable () -> Void

    private var isCommandEnabled: Bool {
        isEnabled && isViewEnabled && workspaceSession?.blocksMainWindowInteraction != true
    }

    func body(content: Content) -> some View {
        let command = StarcatCommandAction(
            title: String.l10n("commands.actions.findInReadme"),
            isEnabled: isCommandEnabled,
            perform: action
        )

        content
            .focusedValue(\.starcatReadmeFindAction, command)
            .onAppear {
                router.registerReadmeFindAction(command, ownerID: ownerID)
            }
            .onChange(of: identity) { _, _ in
                router.registerReadmeFindAction(command, ownerID: ownerID)
            }
            .onChange(of: isCommandEnabled) { _, _ in
                router.registerReadmeFindAction(command, ownerID: ownerID)
            }
            .onDisappear {
                router.unregisterReadmeFindAction(ownerID: ownerID)
            }
    }
}

private struct MainWindowSelectAllShortcut: ViewModifier {
    @Environment(MainWindowWorkspaceSession.self) private var workspaceSession: MainWindowWorkspaceSession?

    func body(content: Content) -> some View {
        // 只禁用隐藏的全选按钮，避免原窗口的可见控件在工作区滑动时变灰。
        content
            .keyboardShortcut("a", modifiers: .command)
            .disabled(workspaceSession?.blocksMainWindowInteraction == true)
    }
}

extension View {
    func mainWindowSelectAllShortcut() -> some View {
        modifier(MainWindowSelectAllShortcut())
    }
    /// 注入应用级命令路由；SwiftUI Scene 与 AppKit hosting root 必须统一走这里。
    ///
    /// 参数主要用于隔离测试；生产根视图省略参数时始终使用进程内共享实例。
    @MainActor
    func starcatCommandRouterEnvironment(
        _ commandRouter: StarcatCommandRouter = .shared
    ) -> some View {
        environment(commandRouter)
    }

    /// 发布一个列表或详情刷新动作；`identity` 必须覆盖会改变刷新目标的筛选条件。
    func starcatRefreshCommand(
        pane: StarcatRefreshPane,
        identity: String,
        title: String,
        isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        modifier(StarcatRefreshCommandModifier(
            pane: pane,
            identity: identity,
            title: title,
            isEnabled: isEnabled,
            action: action
        ))
    }

    /// 发布当前详情仓库 AI 动作。
    func starcatRepositoryAICommand(
        identity: String,
        isEnabled: Bool,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        modifier(StarcatRepositoryAICommandModifier(
            identity: identity,
            isEnabled: isEnabled,
            action: action
        ))
    }

    /// 发布 README 页内查找。
    func starcatReadmeFindCommand(
        identity: String,
        isEnabled: Bool = true,
        action: @escaping @MainActor @Sendable () -> Void
    ) -> some View {
        modifier(StarcatReadmeFindCommandModifier(
            identity: identity,
            isEnabled: isEnabled,
            action: action
        ))
    }
}
