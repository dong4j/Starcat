//
//  RepoDetailWindowController.swift
//  Starcat
//
//  仓库详情完整独立窗。
//
//  ─────────────────────────────────────────────────────────
//  与 ReadmeWindowController 的视觉差异
//  ─────────────────────────────────────────────────────────
//
//  RepoDetailWindowController：
//  - 完整仓库详情页：hero（头像 + 全名 + badges）+ 元信息卡片
//    + README + AI 助手入口 + 翻译 + 分享 + Pro Health 入口
//  - 窗口标题 = 仓库全名（owner/repo）
//  - 同 repo 点击复用窗口（singleton），不同 repo 可同时开多个
//
//  ReadmeWindowController：
//  - 只有 README 正文 + 右下角浮动工具栏（字号调节 / 回到顶部）
//  - 无 hero、无元信息卡片、无 AI、无翻译、无分享
//  - 每次点击都开新窗口（不复用），方便对照阅读
//
//  一句话：RepoDetailWindow 是"围绕这个仓库做一切操作"的工作台；
//         ReadmeWindow 是"只看 README"的阅读器。
//
//  ─────────────────────────────────────────────────────────
//  设计要点
//  ─────────────────────────────────────────────────────────
//
//  - 跟 `RepoAIWindowController` 同款 singleton map 模式（`repo.id → controller`）。
//    同 repo 重复点击不重开，把已有窗带到前台；不同 repo 可同时开多个做对比。
//  - NSWindow（非 NSPanel）—— detail 窗是「主内容载体」，需要 traffic light +
//    title bar，跟主窗一样是 normal-level 窗口。
//  - 内容用 `RepoDetailScaffold` + `ManageDetailContent`，构造与主窗 Manage 详情
//    一致的 viewData（已 star 本地 repo 的标准形态：含 .share + .ai 两个 trailing
//    actions + Pro Health 入口）。
//  - 关窗时从 singleton map 清掉自己（`isReleasedWhenClosed = false` 让
//    NSWindow 不在关闭时自动 dealloc）。
//  - `appHostEnvironment` 注入 AppDependencies + HomeViewModel（标准独立窗口
//    environment 链，与 AI 浮窗一致）。
//
//  与 in-place 导航的对比：
//  - in-place：复用主窗 detail panel，跨 selection 切换会触发 reload +
//    selectedRepoID 清理，存在「卡加载」体感问题。
//  - 新窗口：独立状态，singleton 复用窗口壳；新窗口自己的 selectedRepo 直接
//    来自 `repo` 入参，不需要再回 `homeViewModel.filteredSorted` 查找。
//

import AppKit
import SwiftUI

/// 知识画像等入口打开的详情窗尺寸。
///
/// 只写在 `NSWindow(contentRect:)` 里不够：挂上 `NSHostingController` 后 AppKit
/// 会按内容视图的拟合尺寸重排，窗口实际落在 `contentMinSize`（600×500）。
/// 500 高时 README 首屏 hero（logo、副标题、标语、badges）被裁出视口；
/// 600 宽时 stats 行日期被 `lineLimit(1)` 截成省略号，贡献者 facepile 被 `.fixedSize()` 顶出窗口。
/// 720 接近「首屏看完典型 README hero」；880 让 Stars…贡献者一整行在默认字号下落下。
/// 下限仍是 600×500，小屏还能把窗口拖回去。
private enum RepoDetailWindowMetrics {
    static let defaultContentSize = NSSize(width: 880, height: 720)
    static let minContentSize = NSSize(width: 600, height: 500)
}

/// 推荐卡片点击后开的「详情独立窗」控制器。
final class RepoDetailWindowController: NSWindowController, NSWindowDelegate {

    /// repo.id → controller 单例 map。
    ///
    /// 与 `RepoAIWindowController.instances` 同模式：字典 + repo.id key，
    /// 支持「多 repo 同时各开一个窗」+「同 repo 重复点击不重开」。
    private static var instances: [Repo.ID: RepoDetailWindowController] = [:]

    private let repoId: Repo.ID
    /// `contentViewController` 持有 hosting controller，确保 SwiftUI 生命周期与
    /// AppKit 窗口一致；`isReleasedWhenClosed = false` 保证关闭时 controller 不被
    /// 立刻 dealloc，让我们能在 `windowWillClose` 里清 singleton。
    private let hostedContentController: NSViewController

    /// 显示给定 repo 的详情独立窗；已开则把窗口带到前台。
    ///
    /// - Parameters:
    ///   - repo: 已缓存的完整仓库，允许尚未 Star 的公开来源；浏览不创建用户归属。
    ///   - dependencies: 应用级依赖，注入到 SwiftUI 子树的 `@Environment` 里。
    ///   - homeViewModel: 主窗的 HomeViewModel，让新窗口能共享 StarredRegistry 等
    ///     全局状态（star/unstar 后两窗同步刷新）。
    @MainActor
    static func show(
        repo: Repo,
        dependencies: AppDependencies,
        homeViewModel: HomeViewModel
    ) {
        if let existing = instances[repo.id] {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let controller = RepoDetailWindowController(
            repo: repo,
            dependencies: dependencies,
            homeViewModel: homeViewModel
        )
        instances[repo.id] = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 第一次开窗：居中。之后开不同 repo：从主窗右上角 cascade 偏移，
    /// 与 macOS 多文档 App（如 Pages / Numbers）开多窗行为对齐。
    @MainActor
    private static func cascadePosition(_ window: NSWindow) {
        if let mainWindow = NSApp.windows.first(where: { windowCandidate in
            windowCandidate !== window
                && windowCandidate.isVisible
                && !windowCandidate.title.isEmpty
        }) {
            // 主窗右上角往内偏 20pt，避免遮住主窗的 traffic light
            let origin = NSPoint(
                x: mainWindow.frame.maxX - window.frame.width - 20,
                y: mainWindow.frame.maxY - window.frame.height - 20
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
    }

    private init(
        repo: Repo,
        dependencies: AppDependencies,
        homeViewModel: HomeViewModel
    ) {
        self.repoId = repo.id

        // 标准有标题窗口：traffic light + close + miniaturize + resize。
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: RepoDetailWindowMetrics.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = repo.fullName
        window.isReleasedWhenClosed = false

        let content = RepoDetailHostedContent(
            repo: repo,
            dependencies: dependencies,
            homeViewModel: homeViewModel
        )

        let hostingController = NSHostingController(rootView: content)
        // 不要打开 `.preferredContentSize`：SwiftUI 理想尺寸会把窗口拉回很小，
        // 再被 contentMinSize 夹成 600×500。这里自己钉住打开尺寸。
        hostingController.sizingOptions = []
        hostingController.preferredContentSize = RepoDetailWindowMetrics.defaultContentSize
        self.hostedContentController = hostingController
        window.contentViewController = hostingController
        // 必须在宿主挂上之后再写一次。contentRect 会被这次赋值冲掉。
        window.setContentSize(RepoDetailWindowMetrics.defaultContentSize)
        window.contentMinSize = RepoDetailWindowMetrics.minContentSize
        window.minSize = RepoDetailWindowMetrics.minContentSize
        Self.cascadePosition(window)

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("RepoDetailWindowController does not support storyboard initialization")
    }

    /// 窗口关闭：从单例 map 中移除自己，下次 `show(repo:)` 会重建一个全新窗口。
    /// 新窗走全新 `RepoDetailScaffold` 链路，selectedRepo / readmeVM 等都重新
    /// 从 `repo` 派生。
    func windowWillClose(_ notification: Notification) {
        Self.instances.removeValue(forKey: repoId)
    }
}

// MARK: - RepoDetailHostedContent

/// 详情独立窗和星标图谱抽屉共用正文。各宿主持有自己的 README 状态，与主详情隔离。
struct RepoDetailHostedContent: View {
    let repo: Repo
    let dependencies: AppDependencies
    let homeViewModel: HomeViewModel

    /// 正文从 Environment 读取这两个模型，由每个详情宿主注入。
    @State private var readmeVM: ReadmeViewModel
    @State private var translationVM: ReadmeTranslationViewModel

    init(
        repo: Repo,
        dependencies: AppDependencies,
        homeViewModel: HomeViewModel
    ) {
        self.repo = repo
        self.dependencies = dependencies
        self.homeViewModel = homeViewModel
        _readmeVM = State(initialValue: ReadmeViewModel(
            api: dependencies.readmeAPI,
            privateAPI: dependencies.projectReadmeAPI,
            availability: dependencies.readmeAvailability
        ))
        _translationVM = State(initialValue: ReadmeTranslationViewModel(
            service: dependencies.readmeTranslationService
        ))
    }

    var body: some View {
        // 推荐来源可以尚未 Star。收藏状态由 registry 提供，阅读状态由宿主持有。
        let displayRepo = dependencies.starredRegistry.applyingDisplayState(to: repo)
        let displayData = RepoDetailViewData(
            hero: RepoDetailHero(repo: displayRepo),
            trailingActions: displayRepo.isStarred ? [.share, .ai] : [.share],
            translation: ReadmeTranslationContext(fullName: repo.fullName),
            backendHint: nil
        )
        RepoDetailScaffold(
            repo: displayRepo,
            viewData: displayData,
            starHelpKey: displayRepo.isStarred ? "repo.unstar" : "repo.star",
            showsRepoHealthEntry: true,
            // Issues 入口（2026-11-01）：独立详情窗与主窗 Manage 详情同构开放；
            // 私有仓库在 Scaffold 内再隐藏。
            showsIssuesEntry: true,
            onStarTapped: { cleanupScope in
                guard dependencies.authSession.state.isAuthenticated else {
                    dependencies.authSession.requestLoginSheet()
                    return
                }
                if let cleanupScope, displayRepo.isStarred {
                    try await dependencies.starActionService.unstar(repo: displayRepo, cleanupScope: cleanupScope)
                } else {
                    try await dependencies.starActionService.toggle(repo: displayRepo)
                }
                await homeViewModel.refreshAfterExternalStarChange()
            },
            heroExtension: { EmptyView() },
            body: { onScrollReport in
                ManageDetailContent(repo: displayRepo, onScrollReport: onScrollReport)
            }
        )
        // 先把单 repo VM 注入 environment（`appHostEnvironment` 链不覆盖它们），
        // 再叠加标准 service 链（authSession / settings / subscriptionManager / 等）。
        // 顺序很关键：先 readmeVM / translationVM，再 appHostEnvironment，否则
        // `appHostEnvironment` 内部多次重写环境链时可能覆盖掉前面的注入。
        .environment(readmeVM)
        .environment(translationVM)
        .modifier(RepoShareHost())
        .appHostEnvironment(dependencies, homeViewModel: homeViewModel)
        // 独立的 hosting tree 也能翻译。Broker 为当前会话选择唯一宿主。
        .background {
            SystemTranslationSessionHost(broker: SystemTranslationSessionBroker.shared)
        }
        // 切仓沿用同一个阅读器，README 的文档身份负责挡住迟到的正文和就绪信号。
        .task(id: repo.id) {
            readmeVM.load(
                repo: repo,
                isLoggedIn: dependencies.authSession.state.isAuthenticated
            )
            translationVM.prepare(
                repo: repo,
                sourceHtml: nil,
                targetLanguage: dependencies.settings.effectiveReadmeTranslationLanguage,
                mode: dependencies.settings.readmeTranslationMode,
                engine: dependencies.settings.readmeTranslationEngine
            )
        }
        .onDisappear { readmeVM.reset() }
    }
}
