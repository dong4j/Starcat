//
//  ReadmeWindowController.swift
//  Starcat
//
//  README 纯渲染独立窗。
//
//  ─────────────────────────────────────────────────────────
//  与 RepoDetailWindowController 的视觉差异
//  ─────────────────────────────────────────────────────────
//
//  ReadmeWindowController：
//  - 只有 README 正文 + 右下角浮动工具栏（字号调节 / 回到顶部）
//  - 无 hero 区、无仓库元信息卡片、无 AI 助手入口
//  - 窗口标题 = 仓库全名，或 `owner/repo · path`（同仓 Markdown）
//  - 每次点击都开全新窗口（不复用），方便对照阅读多份 README
//
//  RepoDetailWindowController：
//  - 完整仓库详情页：hero（头像 + 全名 + badges）+ 元信息卡片
//    + README + AI 助手入口 + 翻译 + 分享
//  - 窗口标题 = 仓库全名，含 traffic light + title bar
//  - 同 repo 点击复用窗口（singleton），不同 repo 可同时开
//
//  一句话：ReadmeWindow 是"只看 README"的阅读器；
//         RepoDetailWindow 是"围绕这个仓库做一切操作"的工作台。
//
//  ─────────────────────────────────────────────────────────
//  设计要点
//  ─────────────────────────────────────────────────────────
//
//  - 从 README 浮动工具栏「新窗口打开」或同仓 Markdown 点击触发。
//  - 快照窗：传入的 htmlFragment 已是渲染好的内容，不再调网络。
//  - 文档窗：先出窗显示 loading，Contents API 成功后再填 HTML；失败关窗并回退浏览器。
//  - 不写 `readmes` 表。
//  - 共享 AppSettings（字号偏好在主窗调过的，独立窗同步生效）。
//

import AppKit
import SwiftUI

/// README 独立窗口的尺寸策略。
private enum ReadmeWindowMetrics {
    /// 800×700：只读 README 的阅读尺寸。详情工作台另有自己的默认尺寸。
    static let defaultContentSize = NSSize(width: 800, height: 700)
    /// 最小 500×400：再小正文排版会拥挤。
    static let minContentSize = NSSize(width: 500, height: 400)
}

/// 独立窗里继续拦截同仓 Markdown 所需的仓库身份与拉取入口。
struct ReadmeWindowMarkdownContext {
    let owner: String
    let repo: String
    let readmeAPI: ReadmeAPI
}

/// README 独立窗口控制器。
///
/// 每次调用 `show(...)` 都创建新窗口，不复用——用户可能同时打开多个
/// README 做对照阅读。
final class ReadmeWindowController: NSWindowController, NSWindowDelegate {

    /// 可见窗口必须自己保住 controller：`NSWindow.delegate` 是弱引用，
    /// 异步拉 Markdown 时如果只靠局部变量，窗会在回调前被释放。
    private static var liveWindows: [ObjectIdentifier: ReadmeWindowController] = [:]

    private let dependencies: AppDependencies
    private let markdownContext: ReadmeWindowMarkdownContext?
    private let documentTarget: RepositoryMarkdownLinkTarget?
    private let model: RepositoryMarkdownWindowModel
    private let hostedContentController: NSViewController

    /// 显示已经渲染好的 README 快照。
    ///
    /// - Parameter dependencies: 应用级依赖。`ReadmeWebView` 自 85ffdb9b 起在 body 里
    ///   读取 `@Environment(AuthSession.self)`，本窗必须挂标准链，否则首帧渲染就会触发
    ///   "No Observable object of type AuthSession found" 断言崩溃（实机 2026-11-04 复现）。
    @MainActor
    static func show(
        htmlFragment: String,
        baseURL: URL?,
        title: String,
        dependencies: AppDependencies,
        markdownContext: ReadmeWindowMarkdownContext? = nil
    ) {
        let controller = ReadmeWindowController(
            htmlFragment: htmlFragment,
            baseURL: baseURL,
            title: title,
            dependencies: dependencies,
            markdownContext: markdownContext,
            documentTarget: nil
        )
        retain(controller)
        controller.showWindow(nil)
        positionWindow(controller.window)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 先开窗再拉指定 Markdown；失败关窗并回退系统浏览器。
    @MainActor
    static func showRepositoryMarkdown(
        target: RepositoryMarkdownLinkTarget,
        dependencies: AppDependencies,
        readmeAPI: ReadmeAPI
    ) {
        let context = ReadmeWindowMarkdownContext(
            owner: target.owner,
            repo: target.repo,
            readmeAPI: readmeAPI
        )
        let controller = ReadmeWindowController(
            htmlFragment: nil,
            baseURL: target.contentBaseURL,
            title: target.windowTitle,
            dependencies: dependencies,
            markdownContext: context,
            documentTarget: target
        )
        retain(controller)
        controller.showWindow(nil)
        positionWindow(controller.window)
        NSApp.activate(ignoringOtherApps: true)
        controller.startLoadingIfNeeded()
    }

    /// 将新窗口居中于主窗口；找不到主窗口时退化为屏幕居中。
    @MainActor
    private static func positionWindow(_ window: NSWindow?) {
        guard let window else { return }

        if let mainWindow = NSApp.windows.first(where: { w in
            w !== window
                && w.isVisible
                && w.frameAutosaveName == MainWindowFrameDefaults.autosaveName
        }) {
            let mainCenter = NSPoint(
                x: mainWindow.frame.midX,
                y: mainWindow.frame.midY
            )
            let newOrigin = NSPoint(
                x: mainCenter.x - window.frame.width / 2,
                y: mainCenter.y - window.frame.height / 2
            )
            window.setFrameOrigin(newOrigin)
        } else {
            window.center()
        }
    }

    @MainActor
    private static func retain(_ controller: ReadmeWindowController) {
        liveWindows[ObjectIdentifier(controller)] = controller
    }

    private init(
        htmlFragment: String?,
        baseURL: URL?,
        title: String,
        dependencies: AppDependencies,
        markdownContext: ReadmeWindowMarkdownContext?,
        documentTarget: RepositoryMarkdownLinkTarget?
    ) {
        self.dependencies = dependencies
        self.markdownContext = markdownContext
        self.documentTarget = documentTarget
        self.model = RepositoryMarkdownWindowModel(
            htmlFragment: htmlFragment,
            baseURL: baseURL
        )

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: ReadmeWindowMetrics.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        // 标准注入链（含 AuthSession / AppSettings / 命令路由 / locale / 字号倍率）。
        // 旧版只注入 settings + 命令路由，85ffdb9b 给 ReadmeWebView 增加
        // `@Environment(AuthSession.self)` 读取后，独立 README 窗首帧即断言崩溃。
        let content = RepositoryMarkdownWindowRoot(
            model: model,
            dependencies: dependencies,
            markdownContext: markdownContext
        )
        .appHostEnvironment(dependencies)

        let hostingController = NSHostingController(rootView: content)
        window.contentViewController = hostingController
        window.title = title
        window.setContentSize(ReadmeWindowMetrics.defaultContentSize)
        window.contentMinSize = ReadmeWindowMetrics.minContentSize
        window.minSize = ReadmeWindowMetrics.minContentSize
        window.isReleasedWhenClosed = false
        self.hostedContentController = hostingController

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ReadmeWindowController does not support storyboard initialization")
    }

    @MainActor
    private func startLoadingIfNeeded() {
        guard let target = documentTarget, let markdownContext else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let html = try await markdownContext.readmeAPI.fetchRenderedRepositoryMarkdown(
                    owner: target.owner,
                    repo: target.repo,
                    path: target.path,
                    ref: target.ref
                )
                self.model.htmlFragment = html
                self.model.baseURL = target.contentBaseURL
            } catch {
                AppLog.ui.error(
                    "Repository markdown window failed: \(error.localizedDescription, privacy: .public)"
                )
                NSWorkspace.shared.open(target.browserURL)
                self.window?.close()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        Self.liveWindows[ObjectIdentifier(self)] = nil
    }
}

/// 独立窗内容状态。快照窗一开始就有 HTML；文档窗先空着再填。
@MainActor
@Observable
private final class RepositoryMarkdownWindowModel {
    var htmlFragment: String?
    var baseURL: URL?

    init(htmlFragment: String?, baseURL: URL?) {
        self.htmlFragment = htmlFragment
        self.baseURL = baseURL
    }
}

private struct RepositoryMarkdownWindowRoot: View {
    let model: RepositoryMarkdownWindowModel
    let dependencies: AppDependencies
    let markdownContext: ReadmeWindowMarkdownContext?

    var body: some View {
        if let htmlFragment = model.htmlFragment {
            ReadmeWebView(
                htmlFragment: htmlFragment,
                baseURL: model.baseURL,
                markdownLinkRepositoryOwner: markdownContext?.owner,
                markdownLinkRepositoryName: markdownContext?.repo,
                onOpenRepositoryMarkdown: openRepositoryMarkdown
            )
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var openRepositoryMarkdown: ((RepositoryMarkdownLinkTarget) -> Void)? {
        guard let markdownContext else { return nil }
        return { target in
            ReadmeWindowController.showRepositoryMarkdown(
                target: target,
                dependencies: dependencies,
                readmeAPI: markdownContext.readmeAPI
            )
        }
    }
}
