//
//  ReadmeWebView.swift
//  Starcat
//
//  WKWebView 包装：渲染 GitHub 服务端返回的 README HTML 片段。
//
//  设计要点：
//  1. 输入 = GitHub `Accept: application/vnd.github.html` 返回的纯 HTML 片段
//     （已是渲染好的 GFM，含 anchor / code block / table / mermaid / 任务列表等）
//  2. 包装一层带 GFM 主题 CSS 的完整 HTML（亮/暗自适应 prefers-color-scheme）
//  3. 禁止页面自带 JavaScript：GitHub HTML 不需要页面脚本，关闭可减小攻击面。
//     例外：注入 app-owned user script，只用于 README 阅读体验增强：
//     滚动上报、图片加载态、图片点击预览、翻译 DOM 与 Mermaid 检测；不执行 README
//     自带脚本。Mermaid 运行时也来自 App Bundle，并仅在文档确实包含图表时按需加载。
//  4. 图片相对路径重写：
//     - GitHub 的 HTML render 端点对 Markdown `![]()` 会做 camo 代理重写，
//       但对原生 HTML `<img src="./xx">` 不重写，原样吐回相对路径
//     - 我们的 baseURL 是 `https://github.com/owner/repo`，浏览器把 `./logo.PNG`
//       解析成 `https://github.com/owner/logo.PNG` → 404
//     - 修复：HOM-201 P1-2（2026-06-14）把"`<img>` 相对路径 → raw URL"重写从渲染层
//       迁移到 `ReadmeAPI` upsert 前（见 `ReadmeAssetURLRewriter`）。本视图收到的
//       `htmlFragment` 已是 rewrite 过的版本，直接 wrap document 即可，不再在
//       渲染线程跑 NSRegularExpression。
//  5. 链接拦截（decidePolicyFor navigationAction）：
//     - 用户点链接（`.linkActivated`）→ NSWorkspace.open 跳系统浏览器
//     - 主框架的"非首次"导航（含右键菜单"重新加载"、reload()、meta refresh 等）
//       一律 cancel —— 否则会发起对 baseURL（repo 的 GitHub 页面）的真实请求，
//       把整个 GitHub 仓库页面拉进 WebView。"真正的刷新"应走 ReadmeViewModel.reload()
//       重新走一遍 ETag 缓存路径，由 SwiftUI 重建 view 时触发 loadHTMLString。
//
//  约束：
//  - WKWebView 在 NSViewRepresentable 里复用：updateNSView 只在 html 真正变化时 reload
//    （避免列表切换 repo 时白闪）
//  - baseURL 必须由 repositoryContentBaseURL(from:) 生成并保留末尾 `/`，否则
//    WebKit 会把 HEAD 当文件名，`docs/guide.md` 会错误解析成 `/blob/docs/guide.md`
//  - **背景透明**：`drawsBackground = false` + CSS `html, body { background: transparent }`
//    是必须成对存在的。任一缺失就会在暗色下看到色差
//    （GitHub `#0d1117` 与 SwiftUI 宿主 `NSColor.windowBackgroundColor` 不同色）。
//    亮色下虽然两者都接近 `#ffffff`，看不出差异，但同样要保留 transparent。
//  - **暗色局部表面**（代码块 / 行内 code / 表格斑马纹 / 引用条）不能再用 GitHub
//    `#161b22` / `#30363d`：那组色是给更黑的 `#0d1117` 画布准备的抬升面。页面已经
//    透出系统窗底后，它们会变成比页面更黑的坑。改为半透明白叠加，相对真实窗底抬升。
//
//  已知系统噪音（**不是 Bug，不要排查**）：
//  macOS App Sandbox 下 WKWebView 加载新内容时，WebContent 进程会向 RunningBoard /
//  IOKit / pboard / launchservicesd / networkd 等系统服务申请各种"使用状态"切换
//  或 sandbox extension，而我们的 app 没有 Apple 内部私有 entitlement
//  （如 `com.apple.runningboard.assertions.webkit` / `com.apple.multitasking.systemappassertions`），
//  这些请求会被静默拒绝并打 debug log。具体字符串包括但不限于：
//    - `Failed to change to usage state 2: (null)` — 每次切 repo（loadHTMLString 触发）都会出现
//    - `Could not create a sandbox extension for ...`
//    - `Error acquiring assertion: <Error Domain=RBSServiceErrorDomain Code=1 ...>`
//    - `WebProcessProxy::didFinishLaunching: Invalid connection identifier` 之类
//  以上**全部是无害噪音**，App Store 审核也不会卡（私有 entitlement 我们也加不上）。
//  开发期如想清净，可在 Scheme → Run → Arguments → Environment Variables 加
//  `OS_ACTIVITY_MODE=disable` 屏蔽所有系统 os_log，只看 `AppLog.*` 业务日志。
//

import SwiftUI
import WebKit
import AppKit

extension Notification.Name {
    /// 外部指引请求当前 README 回到顶部，用于在展示顶部 Hero 指引前恢复稳定锚点。
    static let repoDetailScrollToTopRequested = Notification.Name("starcat.repoDetail.scrollToTopRequested")
}

struct ReadmeWebView: View {

    /// 与 GitHub 线上 Viewscreen 当前使用的版本对齐；测试会校验对应 Bundle 资源存在。
    nonisolated static let mermaidRendererVersion = "11.16.0"
    nonisolated static let mermaidRuntimeResourceName = "mermaid-\(mermaidRendererVersion).min"

    /// README 文档结束时注入的 app-owned 脚本。保持 internal 仅用于验证真实注入内容，
    /// 页面自身脚本仍由 CSP 禁止，业务层不应直接执行或拼接该字符串。
    static var readmeEnhancementScript: String {
        ReadmeWebContentView.Coordinator.readmeEnhancementScript
    }

    /// README 媒体只允许用户主动开始播放；页面里的 autoplay 属性不能绕过这一层。
    ///
    /// 保持 internal 便于单测直接验证 WebKit 配置，不为单一策略再引入播放器对象。
    static func configureMediaPlayback(_ configuration: WKWebViewConfiguration) {
        configuration.mediaTypesRequiringUserActionForPlayback = .all
    }

    /// GitHub 返回的 HTML 片段（不含 <html>/<head>/<body>）。
    let htmlFragment: String

    /// 调用方可提供的轻量文档身份。详情页用它避免 `updateNSView` 每次重算时比较整份 HTML；
    /// 其它调用方省略后仍回退到内容本身，保持原有正确性。
    var documentID: String? = nil

    /// 用于解析 HTML 内相对 URL 的基地址（链接 `<a href>` 等）。
    /// 通常传 repo.htmlUrl（https://github.com/owner/repo）。
    /// HOM-201 P1-2（2026-06-14）起，`<img>` 相对路径已在 IO 层（`ReadmeAPI`）
    /// 通过 `ReadmeAssetURLRewriter.rewrite(...)` 预处理为 raw.githubusercontent.com
    /// 绝对 URL，**渲染层不再依赖 baseURL 解析图片**；baseURL 仅用于链接解析。
    let baseURL: URL?

    /// README 内部滚动度量变化回调。
    ///
    /// 背景：README 由 WKWebView 自己滚动，外层 SwiftUI 看不到 ScrollView offset。
    /// 详情页需要在用户阅读时收起顶部元信息面板，所以这里把 scroll offset 与可滚动
    /// 余量一并透出；不把 WKWebView / NSScrollView 暴露给业务层。
    var onScrollReportChange: (RepoDetailScrollReport) -> Void = { _ in }

    /// 「在新窗口打开 README」回调。
    ///
    /// nil 时浮动工具栏不显示该按钮（独立窗口自身不提供此操作，避免无限套娃）。
    var onOpenInNewWindow: (() -> Void)? = nil

    /// 「导出 README Markdown」回调。
    ///
    /// nil 时浮动工具栏不显示该按钮。
    var onExportMarkdown: (() -> Void)? = nil

    /// 为调用方附加的底部操作预留空间；只移动浮动工具条，不改变 WebView 的尺寸与身份。
    var floatingToolbarBottomInset: CGFloat = 0

    /// 所有 README 与 Skill 操作浮在滚动条左侧；只内收按钮，WebView 和正文始终占满阅读区。
    static let floatingToolbarTrailingInset: CGFloat = 20

    /// 调用方可按阅读区右侧留白调整两个浮动按钮的位置，正文布局不受影响。
    var floatingToolbarTrailingPadding: CGFloat = ReadmeWebView.floatingToolbarTrailingInset

    /// 当前 README 所属仓库。有值且设置选择应用内打开时，
    /// 同仓 Markdown 点击走 `onOpenRepositoryMarkdown`，不再进浏览器。
    var markdownLinkRepositoryOwner: String? = nil
    var markdownLinkRepositoryName: String? = nil

    /// 调用方按设置在当前详情页或独立窗口打开；nil 时回退浏览器。
    var onOpenRepositoryMarkdown: ((RepositoryMarkdownLinkTarget) -> Void)? = nil

    /// 当前翻译渲染状态。默认隐藏，普通 README 调用方无需感知翻译能力。
    var translationRenderState: ReadmeTranslationRenderState = .hidden

    /// WebView 完成 DOM 提取后回传两种模式的纯文本。只在本机内存流转，
    /// 用户点击翻译后才会把当前模式对应的数据发给 AI。
    var onTranslationSourceChange: (ReadmeTranslationSourceSnapshot) -> Void = { _ in }

    /// 当前文档的翻译消费者模式。nil 表示本阅读器不参与翻译：不提取源文、
    /// 不建 targets、不上桥（Activity、独立窗口等无翻译回调的入口自动走默认值）。
    var translationMode: ReadmeTranslationMode? = nil

    /// README 末尾 Star History 的受控 HTML。默认空状态让其它 README 调用方保持原行为。
    var starHistoryRenderState: ReadmeStarHistoryRenderState = .empty

    /// 文档距离底部不超过两个 viewport 时触发。Coordinator 对每份文档只回调一次。
    var onApproachingBottom: () -> Void = {}

    /// 当前正文 DOM 与布局就绪后回传文档身份，供阅读区淡入；不等待图片、视频等外部资源。
    var onDocumentReady: (String) -> Void = { _ in }
    /// 独立文件阅读器可接管错误并切回源码；默认不改变 README 和 Skills 的行为。
    var onDocumentFailed: (String) -> Void = { _ in }
    var registersFindShortcut: Bool = true
    var allowsSameDocumentAnchors: Bool = false
    var resourcePolicy: ReadmeResourcePolicy = .repository
    var bodyBaseline: MarkdownTypography.BodyBaseline = .standard

    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession
    @State private var scrollToTopRequestID = 0
    @State private var isFindBarVisible = false
    @State private var findQuery = ""
    @State private var findRequest = ReadmeFindRequest()
    @State private var findHasMatch: Bool?
    @FocusState private var isFindFieldFocused: Bool
    @State private var isFontToolbarExpanded = false
    @State private var isImagePreviewVisible = false

    var body: some View {
        ReadmeWebContentView(
            htmlFragment: htmlFragment,
            accountID: authSession.state.user?.id,
            documentID: documentID,
            baseURL: baseURL,
            onScrollReportChange: handleScrollReport,
            readmeFontSizeAdjustment: settings.readmeFontSizeAdjustment,
            scrollToTopRequestID: scrollToTopRequestID,
            findRequest: findRequest,
            onFindResult: { findHasMatch = $0 },
            translationRenderState: translationRenderState,
            onTranslationSourceChange: onTranslationSourceChange,
            starHistoryRenderState: starHistoryRenderState,
            onApproachingBottom: onApproachingBottom,
            onDocumentReady: onDocumentReady,
            onDocumentFailed: onDocumentFailed,
            onImagePreviewVisibilityChange: { isImagePreviewVisible = $0 },
            allowsSameDocumentAnchors: allowsSameDocumentAnchors,
            openRepositoryMarkdownInApp: settings.repositoryMarkdownOpenMode != .browser,
            markdownLinkRepositoryOwner: markdownLinkRepositoryOwner,
            markdownLinkRepositoryName: markdownLinkRepositoryName,
            onOpenRepositoryMarkdown: onOpenRepositoryMarkdown,
            resourcePolicy: resourcePolicy,
            bodyBaseline: bodyBaseline,
            translationMode: translationMode
        )
        .id(authSession.state.user?.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if isFindBarVisible && !isImagePreviewVisible {
                ReadmeFindBar(
                    query: $findQuery,
                    hasMatch: findHasMatch,
                    isFindFieldFocused: $isFindFieldFocused,
                    onNext: { submitFind(query: findQuery, backwards: false) },
                    onPrevious: { submitFind(query: findQuery, backwards: true) },
                    onClose: hideFindBar
                )
            }
        }
        // 工具条必须作为 overlay 贴边悬浮，不能参与 WebView 正文布局。
        .overlay(alignment: .bottomTrailing) {
            ReadmeFloatingToolbar(
                fontSizeAdjustment: settings.readmeFontSizeAdjustment,
                isExpanded: isFontToolbarExpanded,
                toggleExpanded: toggleFontToolbar,
                decreaseFontSize: decreaseFontSize,
                resetFontSize: resetFontSize,
                increaseFontSize: increaseFontSize,
                openInNewWindow: onOpenInNewWindow,
                onExportMarkdown: onExportMarkdown
            )
            .padding(.trailing, floatingToolbarTrailingPadding)
            .padding(.bottom, 54 + floatingToolbarBottomInset)
            .opacity(isImagePreviewVisible ? 0 : 1)
            .allowsHitTesting(!isImagePreviewVisible)
            .accessibilityHidden(isImagePreviewVisible)
        }
        // 回到顶部是独立常驻操作，固定贴在 README 渲染区右下角。
        .overlay(alignment: .bottomTrailing) {
            ReadmeBackToTopButton(action: scrollToTop)
                .padding(.trailing, floatingToolbarTrailingPadding)
                .padding(.bottom, 14 + floatingToolbarBottomInset)
                .opacity(isImagePreviewVisible ? 0 : 1)
                .allowsHitTesting(!isImagePreviewVisible)
                .accessibilityHidden(isImagePreviewVisible)
        }
        .onReceive(NotificationCenter.default.publisher(for: .repoDetailScrollToTopRequested)) { _ in
            scrollToTop()
        }
        .onChange(of: findQuery) { _, newValue in
            guard isFindBarVisible else { return }
            submitFind(query: newValue, backwards: false)
        }
        .onChange(of: readmeFindCommandIdentity) { _, _ in
            hideFindBar()
        }
        .starcatReadmeFindCommand(identity: readmeFindCommandIdentity, isEnabled: registersFindShortcut && !isImagePreviewVisible) {
            showFindBar()
        }
    }

    /// 只允许当前页内部锚点留在阅读器，其他仓库文件和外链继续交给浏览器。
    static func isSameDocumentAnchor(_ url: URL, currentURL: URL?) -> Bool {
        guard url.fragment != nil, let currentURL,
              var requested = URLComponents(url: url, resolvingAgainstBaseURL: true),
              var current = URLComponents(url: currentURL, resolvingAgainstBaseURL: true) else { return false }
        requested.fragment = nil
        current.fragment = nil
        return requested == current
    }

    private func decreaseFontSize() {
        settings.readmeFontSizeAdjustment = AppSettings.clampedReadmeFontSizeAdjustment(
            settings.readmeFontSizeAdjustment - 1
        )
    }

    private func resetFontSize() {
        settings.readmeFontSizeAdjustment = 0
    }

    private func increaseFontSize() {
        settings.readmeFontSizeAdjustment = AppSettings.clampedReadmeFontSizeAdjustment(
            settings.readmeFontSizeAdjustment + 1
        )
    }

    private func scrollToTop() {
        scrollToTopRequestID &+= 1
    }

    /// 唤出页内查找条。系统 `NSTextFinder` 不能在 SwiftUI `updateNSView` 里同步弹出：
    /// 那正好处于 AppKit 布局，`performTextFinderAction` 会改视图层级，macOS 26 上
    /// 变成 unrecognized selector + layout 递归崩溃。改用公开的 `WKWebView.find`。
    private func showFindBar() {
        isFindBarVisible = true
        isFindFieldFocused = true
        if !findQuery.isEmpty {
            submitFind(query: findQuery, backwards: false)
        }
    }

    private func hideFindBar() {
        guard isFindBarVisible else { return }
        isFindBarVisible = false
        isFindFieldFocused = false
        findHasMatch = nil
        submitFind(query: "", backwards: false)
    }

    private func submitFind(query: String, backwards: Bool) {
        findRequest.generation &+= 1
        findRequest.query = query
        findRequest.backwards = backwards
    }

    /// 切仓时重新登记查找动作，避免闭包还指向上一份 HTML 的 WebView。
    private var readmeFindCommandIdentity: String {
        "\(baseURL?.absoluteString ?? "")|\(htmlFragment.count)|\(htmlFragment.prefix(48))"
    }

    private func toggleFontToolbar() {
        withAnimation(.easeInOut(duration: 0.16)) {
            isFontToolbarExpanded.toggle()
        }
    }

    private func handleScrollReport(_ report: RepoDetailScrollReport) {
        // 阅读 README 时常常只滚不点；滚动仍记成详情栏，供 ⌘R 刷新详情而不是列表。
        // 走 shared、不 `@Environment` 订阅 router：否则本视图会成为 CommandRouter
        // 的观察者，滚动触发 activate 后又立刻重绘 WebView 宿主。
        StarcatCommandRouter.shared.activate(.detail)
        onScrollReportChange(report)
        collapseToolbarForScroll()
    }

    private func collapseToolbarForScroll() {
        guard isFontToolbarExpanded else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
            isFontToolbarExpanded = false
        }
    }

    // MARK: - README 链接基地址

    /// 构造 README 相对链接使用的 GitHub 仓库内容目录。
    ///
    /// GitHub HTML 渲染 API 返回的 `href="docs/guide.md"` 需要相对于
    /// `/blob/HEAD/` 解析。这里显式声明为目录 URL，关键是保留末尾 `/`；如果使用
    /// `/blob/HEAD`，Foundation / WebKit 会把 `HEAD` 当作当前文件名并在解析时丢掉它。
    static func repositoryContentBaseURL(from repositoryURL: URL) -> URL {
        repositoryURL.appendingPathComponent("blob/HEAD", isDirectory: true)
    }

    /// 将 GitHub 的 HTML 片段包装为完整文档（带 GFM 主题 CSS）。
    static func assembleDocument(
        fragment: String,
        isDark: Bool,
        interfaceScale: InterfaceScale = .standard,
        readmeFontSizeAdjustment: Int = 0,
        resourcePolicy: ReadmeResourcePolicy = .repository,
        bodyBaseline: MarkdownTypography.BodyBaseline = .standard
    ) -> String {
        ReadmeWebContentView.assembleDocument(
            fragment: fragment,
            isDark: isDark,
            interfaceScale: interfaceScale,
            readmeFontSizeAdjustment: readmeFontSizeAdjustment,
            resourcePolicy: resourcePolicy,
            bodyBaseline: bodyBaseline
        )
    }
}

/// 保持 internal，使无窗口回归测试能覆盖生产 Coordinator 的导航与就绪桥接。
struct ReadmeWebContentView: NSViewRepresentable {
    let htmlFragment: String
    let accountID: Int64?
    let documentID: String?
    let baseURL: URL?
    var onScrollReportChange: (RepoDetailScrollReport) -> Void
    let readmeFontSizeAdjustment: Int
    let scrollToTopRequestID: Int
    let findRequest: ReadmeFindRequest
    var onFindResult: (Bool?) -> Void
    let translationRenderState: ReadmeTranslationRenderState
    var onTranslationSourceChange: (ReadmeTranslationSourceSnapshot) -> Void
    let starHistoryRenderState: ReadmeStarHistoryRenderState
    var onApproachingBottom: () -> Void
    var onDocumentReady: (String) -> Void
    var onDocumentFailed: (String) -> Void
    var onImagePreviewVisibilityChange: (Bool) -> Void = { _ in }
    var allowsSameDocumentAnchors: Bool
    var openRepositoryMarkdownInApp: Bool
    var markdownLinkRepositoryOwner: String?
    var markdownLinkRepositoryName: String?
    var onOpenRepositoryMarkdown: ((RepositoryMarkdownLinkTarget) -> Void)?
    var resourcePolicy: ReadmeResourcePolicy = .repository
    var bodyBaseline: MarkdownTypography.BodyBaseline = .standard
    /// 翻译消费者模式；nil = 无消费者。置于属性列表末尾：带默认值，全标签实参的
    /// 既有测试构造点（ImageClickHost 等）无需改动。
    var translationMode: ReadmeTranslationMode? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        PerformanceTracer.shared.mark(.readmeWebViewCreated)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(
            ReadmeAttachmentImageSchemeHandler(accountID: accountID),
            forURLScheme: ReadmeAttachmentImageURL.scheme
        )
        // GitHub README HTML 已是静态结构，不需要页面脚本。这里仍允许 WebKit 执行
        // app-owned user script（见 installScrollReportingScript），页面脚本由我们注入的
        // CSP `script-src 'none'` 禁掉，兼顾滚动回调和攻击面控制。
        let prefs = WKPreferences()
        prefs.javaScriptCanOpenWindowsAutomatically = false
        config.preferences = prefs
        let pagePrefs = WKWebpagePreferences()
        pagePrefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = pagePrefs
        config.userContentController = context.coordinator.makeUserContentController()
        ReadmeWebView.configureMediaPlayback(config)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground") // 透明背景，跟随系统主题底色
        configureScrollbar(for: webView)

        context.coordinator.webView = webView
        context.coordinator.accountID = accountID
        context.coordinator.onScrollReportChange = onScrollReportChange
        context.coordinator.onTranslationSourceChange = onTranslationSourceChange
        context.coordinator.onApproachingBottom = onApproachingBottom
        context.coordinator.onDocumentReady = onDocumentReady
        context.coordinator.onDocumentFailed = onDocumentFailed
        context.coordinator.onImagePreviewVisibilityChange = onImagePreviewVisibilityChange
        context.coordinator.allowsSameDocumentAnchors = allowsSameDocumentAnchors
        context.coordinator.openRepositoryMarkdownInApp = openRepositoryMarkdownInApp
        context.coordinator.markdownLinkRepositoryOwner = markdownLinkRepositoryOwner
        context.coordinator.markdownLinkRepositoryName = markdownLinkRepositoryName
        context.coordinator.onOpenRepositoryMarkdown = onOpenRepositoryMarkdown
        context.coordinator.updateTranslationRenderState(
            translationRenderState,
            reduceMotion: reduceMotion
        )
        context.coordinator.updateTranslationConsumerMode(translationMode)
        loadIfNeeded(into: webView, context: context)
        context.coordinator.updateStarHistoryRenderState(
            starHistoryRenderState,
            reduceMotion: reduceMotion
        )
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.accountID = accountID
        context.coordinator.onScrollReportChange = onScrollReportChange
        context.coordinator.onTranslationSourceChange = onTranslationSourceChange
        context.coordinator.onApproachingBottom = onApproachingBottom
        context.coordinator.onDocumentReady = onDocumentReady
        context.coordinator.onDocumentFailed = onDocumentFailed
        context.coordinator.onImagePreviewVisibilityChange = onImagePreviewVisibilityChange
        context.coordinator.allowsSameDocumentAnchors = allowsSameDocumentAnchors
        context.coordinator.openRepositoryMarkdownInApp = openRepositoryMarkdownInApp
        context.coordinator.markdownLinkRepositoryOwner = markdownLinkRepositoryOwner
        context.coordinator.markdownLinkRepositoryName = markdownLinkRepositoryName
        context.coordinator.onOpenRepositoryMarkdown = onOpenRepositoryMarkdown
        context.coordinator.updateTranslationRenderState(
            translationRenderState,
            reduceMotion: reduceMotion
        )
        context.coordinator.updateTranslationConsumerMode(translationMode)
        loadIfNeeded(into: webView, context: context)
        context.coordinator.updateStarHistoryRenderState(
            starHistoryRenderState,
            reduceMotion: reduceMotion
        )
        scrollToTopIfNeeded(in: webView, context: context)
        performFindIfNeeded(in: webView, context: context)
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        // WebView 退出 SwiftUI 层级后仍可能持有媒体进程；先暂停并终止请求，避免关窗后残留声音。
        coordinator.cancelFind()
        coordinator.stopMediaPlayback(stopLoading: true)
        coordinator.removeScriptMessageHandler()
    }

    // MARK: - Private

    /// 让 README 的 WebKit 滚动条与详情页其它滚动区域保持一致：只在滚动时以 overlay 方式出现。
    ///
    /// `WKWebView` 没有公开 macOS scrollView 属性，只能在 view hierarchy 建好后查找内部
    /// `NSScrollView`。这里不依赖具体私有 class 名，只配置第一个找到的标准 AppKit scroll view，
    /// 避免把 WebKit 内部实现细节泄漏到业务层。
    private func configureScrollbar(for webView: WKWebView) {
        DispatchQueue.main.async {
            guard let scrollView = webView.firstDescendant(ofType: NSScrollView.self) else { return }
            scrollView.scrollerStyle = .overlay
            scrollView.autohidesScrollers = true
        }
    }

    /// 仅在 html 内容或主题变化时重新 loadHTML；仅字号变化时走 JS 动态更新 CSS 变量。
    ///
    /// 调用 `loadHTMLString` 前会把 `expectsInitialLoad` 置 true，让 Coordinator
    /// 放行紧接而来的那一次主框架导航，之后所有主框架导航全部 cancel
    /// （挡住右键菜单"重新加载"会把整页 GitHub 拉进来的副作用）。
    ///
    /// 字号调整不触发 HTML 重载：重载会产生 scroll 事件 → `collapseToolbarForScroll()`
    /// 把字号面板意外关闭，用户体验上无法连续调整。改为 `evaluateJavaScript` 直接写
    /// `--readme-body-font-size` CSS 变量，无重载、无白闪、不触发 scroll。
    private func loadIfNeeded(into webView: WKWebView, context: Context) {
        let bodyFontSize = MarkdownTypography.bodyFontSize(
            scale: interfaceScale, adjustment: readmeFontSizeAdjustment, baseline: bodyBaseline
        )
        let contentKey = ReadmeKey(
            documentID: documentID ?? htmlFragment,
            baseURL: baseURL,
            isDark: colorScheme == .dark,
            interfaceScale: interfaceScale,
            resourcePolicy: resourcePolicy
        )

        // 内容或主题变化 → 完整重载 HTML（含初始字号）
        if context.coordinator.lastLoadedKey != contentKey {
            context.coordinator.lastLoadedKey = contentKey
            context.coordinator.lastAppliedBodyFontSize = bodyFontSize
            // loadHTMLString 替换 DOM 前主动暂停旧文档，避免切换 repo 的短暂异步窗口继续出声。
            context.coordinator.stopMediaPlayback(stopLoading: false)
            context.coordinator.prepareForDocumentReload()
            context.coordinator.diagnosticOperation?.event(phase: "assembling",
                fields: ["htmlCharacters": .integer(htmlFragment.count),
                         "documentID": .string(DiagnosticEvent.anonymousReference(documentID ?? "unknown"))])

            // HOM-201 P1-2（2026-06-14）：`htmlFragment` 已是 `ReadmeAPI` rewrite 后的
            // 内容(img src 已是 raw.githubusercontent.com 绝对 URL),这里直接 wrap document,
            // 不再在渲染线程跑 NSRegularExpression。
            let fullHTML = Self.assembleDocument(
                fragment: htmlFragment,
                isDark: colorScheme == .dark,
                interfaceScale: interfaceScale,
                readmeFontSizeAdjustment: readmeFontSizeAdjustment,
                resourcePolicy: resourcePolicy,
                bodyBaseline: bodyBaseline
            )
            context.coordinator.expectsInitialLoad = true
            context.coordinator.documentNavigation = webView.loadHTMLString(fullHTML, baseURL: baseURL)
            return
        }

        // 仅字号变化 → JS 动态更新 CSS 变量，不重载 HTML，不触发 scroll 事件
        if context.coordinator.lastAppliedBodyFontSize != bodyFontSize {
            context.coordinator.lastAppliedBodyFontSize = bodyFontSize
            let cssPixels = String(format: "%.2fpx", Double(bodyFontSize))
            webView.evaluateJavaScript(
                "document.documentElement.style.setProperty('--readme-body-font-size', '\(cssPixels)');"
            )
        }
    }

    private func scrollToTopIfNeeded(in webView: WKWebView, context: Context) {
        guard scrollToTopRequestID != context.coordinator.lastScrollToTopRequestID else { return }
        context.coordinator.lastScrollToTopRequestID = scrollToTopRequestID
        guard scrollToTopRequestID > 0 else { return }
        webView.evaluateJavaScript("window.scrollTo({ top: 0, behavior: 'smooth' });")
    }

    /// 用 WebKit 公开的 `find` API 高亮正文。不能走 `NSTextFinder`：那会在宿主
    /// `WKWebView` 上插入 Find Bar 子视图，和 SwiftUI representable 的布局冲突。
    private func performFindIfNeeded(in webView: WKWebView, context: Context) {
        context.coordinator.onFindResult = onFindResult
        context.coordinator.performFind(findRequest, in: webView)
    }

    /// 将 GitHub 的 HTML 片段包装为完整文档（带 GFM 主题 CSS）。
    static func assembleDocument(
        fragment: String,
        isDark: Bool,
        interfaceScale: InterfaceScale = .standard,
        readmeFontSizeAdjustment: Int = 0,
        resourcePolicy: ReadmeResourcePolicy = .repository,
        bodyBaseline: MarkdownTypography.BodyBaseline = .standard
    ) -> String {
        let css = ReadmeCSS.full + "\n" + ReadmeMermaidDOM.css + "\n" + ReadmeTranslationDOM.css + "\n" + ReadmeStarHistoryDOM.css + "\n" + ReadmeCSS.readingVariables(
            bodyFontSize: MarkdownTypography.bodyFontSize(
                scale: interfaceScale, adjustment: readmeFontSizeAdjustment, baseline: bodyBaseline
            ),
            lineHeight: readmeLineHeight
        )
        let bodyClass = isDark ? "markdown-body dark" : "markdown-body"
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta http-equiv="Content-Security-Policy" content="\(resourcePolicy.contentSecurityPolicy)">
        <style>\(css)</style>
        </head>
        <body class="\(bodyClass)">
        <article>\(ReadmeAssetURLRewriter.rewriteAttachmentImagesForDisplay(in: fragment))</article>
        <div id="starcat-readme-star-history" data-starcat-owned="true" hidden></div>
        </body>
        </html>
        """
    }

    /// README 是长文阅读区，标准档比列表正文更偏阅读舒适；用户设置的界面倍率仍统一生效。
    private static let readmeLineHeight: CGFloat = 1.62

    // MARK: - Coordinator

    /// 同时负责导航委托 + 记录上次加载的 HTML（避免重复 load 触发白闪）。
    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

        weak var webView: WKWebView?
        var accountID: Int64?
        private var imagePreviewController: ReadmeImagePreviewController?
        var lastLoadedKey: ReadmeKey?
        /// 用导航对象识别当前加载失败；正文就绪另由逐导航的 JS 令牌校验。
        var documentNavigation: WKNavigation?
        /// 每次导航独立令牌：主题重载也可能沿用 documentID，不能只按业务文档身份验收 JS 消息。
        private var documentReadyToken: String?
        /// ready 令牌在首次交接后会清空；图片浮层需在整份文档存活期间识别消息来源。
        private var imagePreviewDocumentToken: String?
        /// 当前翻译消费者及模式；nil 表示无消费者，页面不提取、不建 targets、不上桥。
        /// 消息校验与测试都要读它，所以只限制写入。
        private(set) var translationConsumerMode: ReadmeTranslationMode?
        /// 提取请求序号：导航切换和同导航内切模式都会 bump；旧序号/旧模式的迟到
        /// 提取结果据此作废，防止覆盖当前快照。
        private(set) var translationRequestID = 0
        /// 当前模式的 targets 是否已在页面建立。可见译文必须等它就绪才能回放：
        /// 提前应用时 JS 找不到 target 会静默丢弃，且 revision 已记账会阻断后续重放。
        private var hasCurrentModeTargets = false
        var lastScrollToTopRequestID = 0
        var onScrollReportChange: (RepoDetailScrollReport) -> Void = { _ in }
        var onTranslationSourceChange: (ReadmeTranslationSourceSnapshot) -> Void = { _ in }
        var onApproachingBottom: () -> Void = {}
        var onDocumentReady: (String) -> Void = { _ in }
        var onDocumentFailed: (String) -> Void = { _ in }
        var onImagePreviewVisibilityChange: (Bool) -> Void = { _ in }
        var allowsSameDocumentAnchors = false
        var onFindResult: (Bool?) -> Void = { _ in }
        var openRepositoryMarkdownInApp = false
        var markdownLinkRepositoryOwner: String?
        var markdownLinkRepositoryName: String?
        var onOpenRepositoryMarkdown: ((RepositoryMarkdownLinkTarget) -> Void)?
        private weak var userContentController: WKUserContentController?
        private var pendingTranslationRenderState: ReadmeTranslationRenderState = .hidden
        private var lastAppliedTranslationRevision: Int?
        private var pendingStarHistoryRenderState: ReadmeStarHistoryRenderState = .empty
        private var lastAppliedStarHistoryRevision: String?
        private var starHistoryDOMTask: Task<Void, Never>?
        private var didReportApproachingBottom = false
        /// App 关动画或系统 Reduce Motion 时，DOM 入场一律关掉。
        private var translationReduceMotion = false
        /// 同上，作用于 Star History 卡片的曲线生长入场；WebView 内 CSS 的
        /// `prefers-reduced-motion` 只感知系统偏好，App 内开关必须由 Swift 侧 OR 后传入。
        private var starHistoryReduceMotion = false
        private var mermaidDocumentRevision = 0
        private var mermaidRuntimeTask: Task<Void, Never>?
        private var findTask: Task<Void, Never>?
        private var lastFindGeneration: UInt64 = 0

        /// 在 layout 之外的下一拍执行查找，避免和 SwiftUI `updateNSView` 抢同一轮视图更新。
        func performFind(_ request: ReadmeFindRequest, in webView: WKWebView) {
            guard request.generation != lastFindGeneration else { return }
            lastFindGeneration = request.generation
            guard request.generation > 0 else { return }
            findTask?.cancel()
            let query = request.query
            let backwards = request.backwards
            findTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                let configuration = WKFindConfiguration()
                configuration.backwards = backwards
                configuration.wraps = true
                if query.isEmpty {
                    _ = try? await webView.find("", configuration: configuration)
                    self.onFindResult(nil)
                    return
                }
                let result = try? await webView.find(query, configuration: configuration)
                guard !Task.isCancelled, let result else { return }
                self.onFindResult(result.matchFound)
            }
        }

        func cancelFind() {
            findTask?.cancel()
            findTask = nil
        }

        /// 上次已应用的实际正文尺寸，包含基准、界面倍率和阅读偏移。
        ///
        /// 用于在 `updateNSView` 时检测"仅字号变化"场景：如果内容 key 未变但字号变了，
        /// 走 JS 动态更新 CSS 变量而非 `loadHTMLString` 重载，避免重载触发的 scroll 事件
        /// 把字号面板意外关闭，同时消除白闪。
        var lastAppliedBodyFontSize: CGFloat?

        /// 由 `loadIfNeeded` 在调用 `loadHTMLString` 前置 true，
        /// 用于放行紧接而来的那一次主框架导航；放行后立即置 false。
        /// 之后任何主框架导航（reload / meta refresh / 页内 location）都会被 cancel。
        var expectsInitialLoad: Bool = false
        var diagnosticOperation: DiagnosticOperation?

        /// 构造 README 阅读增强桥接；脚本在每次导航准备时携带独立令牌安装。
        ///
        /// 为什么不用 NSScrollView 观察：macOS `WKWebView` 没有公开 `scrollView` 属性，
        /// 并且不同 WebKit 版本的内部 NSView 子树并不稳定。直接从文档里监听 `scroll`
        /// 事件拿 `window.scrollY` 更接近真实阅读位置，也不会依赖私有 view class。
        ///
        /// 安全边界：
        /// - user script 只读取候选段落的可见文本并回传当前进程；未点击翻译前不出本机；
        /// - 只扫描 h1...h6 / p / li / blockquote / td / th / summary / dt / dd，
        ///   明确排除 pre / code / script / style / svg 等非自然语言节点；
        /// - Mermaid handler 只接收 1...100 的图表数量；源码留在 DOM 内并限制单图 50,000 字符；
        /// - HTML 文档里加了 CSP `script-src 'none'`，页面自带 `<script>` / inline handler 不执行。
        /// - message handler 对滚动 payload 和段落数组分别做类型、长度校验。
        func makeUserContentController() -> WKUserContentController {
            let controller = WKUserContentController()
            controller.add(self, name: ReadmeWebViewConstants.scrollMessageName)
            controller.add(self, name: ReadmeWebViewConstants.translationSourceMessageName)
            controller.add(self, name: ReadmeWebViewConstants.mermaidRequestMessageName)
            controller.add(self, name: ReadmeWebViewConstants.documentReadyMessageName)
            controller.add(self, name: ReadmeWebViewConstants.imagePreviewMessageName)
            userContentController = controller
            return controller
        }

        /// Swift 6 下 `deinit` 是非隔离上下文，不能直接调用 MainActor 隔离的
        /// `WKUserContentController.removeScriptMessageHandler`。SwiftUI 拆除 NSView 时会在
        /// 主线程调用 `dismantleNSView`，这里集中做 WebKit handler 清理，避免循环持有。
        func removeScriptMessageHandler() {
            imagePreviewController?.dismiss(animated: false)
            imagePreviewController = nil
            userContentController?.removeScriptMessageHandler(forName: ReadmeWebViewConstants.scrollMessageName)
            userContentController?.removeScriptMessageHandler(
                forName: ReadmeWebViewConstants.translationSourceMessageName
            )
            userContentController?.removeScriptMessageHandler(
                forName: ReadmeWebViewConstants.mermaidRequestMessageName
            )
            userContentController?.removeScriptMessageHandler(
                forName: ReadmeWebViewConstants.documentReadyMessageName
            )
            userContentController?.removeScriptMessageHandler(
                forName: ReadmeWebViewConstants.imagePreviewMessageName
            )
            documentReadyToken = nil
            imagePreviewDocumentToken = nil
            starHistoryDOMTask?.cancel()
            starHistoryDOMTask = nil
            mermaidRuntimeTask?.cancel()
            mermaidRuntimeTask = nil
            userContentController = nil
        }

        /// 暂停当前 README 的所有媒体；销毁时额外停止尚未完成的网络加载。
        ///
        /// 使用 WebKit 的页面级 API，而不是遍历 DOM 调 `pause()`：即使视频处于全屏等媒体展示态，
        /// WebKit 仍能统一收口；同时不需要把播放器状态复制到 SwiftUI 或 Coordinator。
        func stopMediaPlayback(stopLoading: Bool) {
            guard let webView else { return }
            webView.pauseAllMediaPlayback(completionHandler: nil)
            if stopLoading {
                webView.stopLoading()
            }
        }

        /// 内容或主题重载后，旧 DOM 已消失；正文就绪时必须把当前翻译状态重新注入。
        /// 同时取消旧文档尚未完成的 Mermaid 任务，避免切换仓库后把图表写进新 DOM。
        func prepareForDocumentReload() {
            imagePreviewController?.dismiss(animated: false)
            imagePreviewController = nil
            diagnosticOperation?.finish(.cancelled)
            diagnosticOperation = DiagnosticOperation(category: "readme", name: "webDocument")
            lastAppliedTranslationRevision = nil
            lastAppliedStarHistoryRevision = nil
            didReportApproachingBottom = false
            starHistoryDOMTask?.cancel()
            starHistoryDOMTask = nil
            mermaidDocumentRevision &+= 1
            mermaidRuntimeTask?.cancel()
            mermaidRuntimeTask = nil

            let readyToken = UUID().uuidString
            documentReadyToken = readyToken
            imagePreviewDocumentToken = readyToken
            // 新导航作废上一文档的一切提取请求：旧文档排队中的翻译源消息会带着
            // 旧 requestID 回来，bump 之后一律不再被验收。
            translationRequestID &+= 1
            hasCurrentModeTargets = false
            // controller 仅承载本阅读器的脚本；逐导航替换，旧 DOM 排队中的消息仍携带旧令牌。
            userContentController?.removeAllUserScripts()
            userContentController?.addUserScript(WKUserScript(
                source: ReadmeWebView.readmeEnhancementScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
            userContentController?.addUserScript(WKUserScript(
                source: """
                (() => {
                    const article = document.querySelector('body > article');
                    if (!article) return;
                    document.body.dataset.readmeDocumentToken = '\(readyToken)';
                    // 新文档重置译文入场去重表；提取请求只在消费者发起时运行，
                    // 所以这里（每文档一次）是唯一可靠的复位时机。
                    window.starcatReadmeAnimatedTranslationIDs = {};
                    document.body.classList.toggle('readme-reduce-motion', \(translationReduceMotion));
                    // document-end 已解析正文与本地 CSS；读取布局后即可交接，不等整页 load。
                    article.getBoundingClientRect();
                    window.webkit.messageHandlers.\(ReadmeWebViewConstants.documentReadyMessageName)
                        .postMessage('\(readyToken)');
                })();
                """,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
        }

        /// 更新翻译消费者模式（nil = 无消费者）。
        ///
        /// 模式变化必须 bump 请求序号并清 targets 标记：同一导航内切模式时页面 DOM
        /// 可能还挂着上一模式的译文，JS 会先复位再按新模式重抽；旧模式的迟到消息
        /// 因 requestID/模式不匹配被丢弃，不会覆盖当前快照。切到 nil 只作废请求，
        /// 不再发起新提取（页面不清理也无妨，译文不会被应用）。
        func updateTranslationConsumerMode(_ mode: ReadmeTranslationMode?) {
            guard mode != translationConsumerMode else { return }
            translationConsumerMode = mode
            translationRequestID &+= 1
            hasCurrentModeTargets = false
            // 同一文档内模式往返（源码↔渲染、segmented↔full）会走 resetTranslationDOM
            // 把页面恢复成原文再重建 targets；若保留已应用 revision，pending 状态会被
            // 「该 revision 已应用」记账挡住，译文无法回放到新 targets——源码往返后
            // 译文就此消失（快照只喂翻译按钮，没有其它自动重放路径）。与导航路径
            // prepareForDocumentReload 的清零对齐。
            lastAppliedTranslationRevision = nil
            requestTranslationExtraction()
        }

        /// 请求页面按当前消费者模式提取翻译源。
        ///
        /// 为什么用 evaluateJavaScript 而不是向页面发消息：提取逻辑在页面脚本里，
        /// 页面尚未就绪（脚本未注入）时调用会静默失败；body-ready 交接与每次模式
        /// 切换都会走到这里，天然覆盖「脚本晚于首次调用」的窗口。
        func requestTranslationExtraction() {
            guard let webView, let mode = translationConsumerMode else { return }
            // mode 是受控枚举字符串、requestID 是整数，均无注入面。
            webView.evaluateJavaScript(
                "window.starcatRequestReadmeTranslationSource && window.starcatRequestReadmeTranslationSource('\(mode.rawValue)', \(translationRequestID));"
            )
        }

        /// 保存最新 SwiftUI 状态，并在当前文档已可用时做无重载 DOM 更新。
        func updateTranslationRenderState(
            _ state: ReadmeTranslationRenderState,
            reduceMotion: Bool
        ) {
            pendingTranslationRenderState = state
            if translationReduceMotion != reduceMotion {
                // CSS 媒体查询只感知系统偏好；App 开关也应即时作用于当前图片浮层。
                webView?.evaluateJavaScript(
                    "document.body.classList.toggle('readme-reduce-motion', \(reduceMotion));"
                )
                imagePreviewController?.updateReduceMotion(reduceMotion)
            }
            translationReduceMotion = reduceMotion
            applyTranslationRenderStateIfNeeded()
        }

        private func applyTranslationRenderStateIfNeeded() {
            guard let webView,
                  lastAppliedTranslationRevision != pendingTranslationRenderState.revision,
                  // targets 未就绪时不回放可见译文：JS 找不到 target 会静默丢弃该条，
                  // 而 revision 已在这里记账的话，提取结果回来后也无法重放。
                  !pendingTranslationRenderState.isVisible || hasCurrentModeTargets
            else { return }

            let state = pendingTranslationRenderState
            let payload: [[String: String]] = state.translations.map {
                ["id": $0.id, "translation": $0.translatedText]
            }
            let animateEntrance = state.prefersAnimatedEntrance && !translationReduceMotion
            lastAppliedTranslationRevision = state.revision
            Task { @MainActor in
                do {
                    _ = try await webView.callAsyncJavaScript(
                        """
                        if (typeof window.starcatApplyReadmeTranslations === 'function') {
                            window.starcatApplyReadmeTranslations(mode, isVisible, translations, animate);
                        }
                        """,
                        arguments: [
                            "isVisible": state.isVisible,
                            "mode": state.mode.rawValue,
                            "translations": payload,
                            "animate": animateEntrance
                        ],
                        in: nil,
                        contentWorld: .page
                    )
                } catch {
                    AppLog.ui.debug("Readme translation DOM update deferred: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        /// 保存最新摘要并在当前文档中原地替换 placeholder。
        ///
        /// HTML 由 Swift 固定模板生成并完成转义，通过 `arguments` 桥接给 WebKit；这里不把
        /// HTML 插进 JavaScript 源码，避免引号或换行改变脚本结构。revision 相同则完全跳过。
        /// `animate` 与翻译入场同一门控：状态声明「这是一次入场」且未开 Reduce Motion。
        func updateStarHistoryRenderState(
            _ state: ReadmeStarHistoryRenderState,
            reduceMotion: Bool
        ) {
            pendingStarHistoryRenderState = state
            starHistoryReduceMotion = reduceMotion
            applyStarHistoryRenderStateIfNeeded()
        }

        private func applyStarHistoryRenderStateIfNeeded() {
            guard let webView,
                  lastAppliedStarHistoryRevision != pendingStarHistoryRenderState.revision
            else { return }

            let state = pendingStarHistoryRenderState
            let revision = state.revision
            let animateEntrance = state.prefersAnimatedEntrance && !starHistoryReduceMotion
            starHistoryDOMTask?.cancel()
            starHistoryDOMTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !Task.isCancelled else { return }
                do {
                    _ = try await webView.callAsyncJavaScript(
                        """
                        if (typeof window.starcatReplaceReadmeStarHistory !== 'function') {
                            throw new Error('Starcat README Star History bridge is unavailable');
                        }
                        window.starcatReplaceReadmeStarHistory(html, animate);
                        """,
                        arguments: [
                            "html": state.html ?? "",
                            "animate": animateEntrance
                        ],
                        in: nil,
                        contentWorld: .page
                    )
                    guard !Task.isCancelled,
                          revision == self.pendingStarHistoryRenderState.revision
                    else { return }
                    self.lastAppliedStarHistoryRevision = revision
                } catch {
                    // updateNSView 可能早于 document-end script；正文就绪后会再次应用。
                    AppLog.ui.debug("README Star History DOM update deferred: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        /// 收到文档端的“存在 Mermaid”信号后才读取并执行约 3.4 MB 的本地运行时。
        ///
        /// 关键约束：
        /// - README 自带脚本仍被 CSP 禁止；这里只通过 WebKit 原生 API 执行 App Bundle 内
        ///   固定版本的 Mermaid，不把任意远端脚本注入页面。
        /// - Bundle IO 放到后台任务，避免长 README 首帧被同步文件读取阻塞。
        /// - `mermaidDocumentRevision` 把异步结果绑定到发起请求的文档；用户快速切仓库或
        ///   切换主题时，旧任务即使晚返回也不能改写新文档。
        /// - Mermaid 使用 `securityLevel: sandbox`，最终 SVG 位于无脚本权限的 data URL
        ///   iframe 内，图表文本不能逃逸到 README 主文档。
        private func loadMermaidRuntimeIfNeeded(sectionCount: Int) {
            guard (1...ReadmeWebViewConstants.maximumMermaidSectionCount).contains(sectionCount),
                  mermaidRuntimeTask == nil,
                  let webView
            else { return }

            let revision = mermaidDocumentRevision
            let failureMessage = String.l10n("readme.mermaid.renderFailed")
            mermaidRuntimeTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }

                do {
                    guard let runtimeURL = Bundle.main.url(
                        forResource: ReadmeWebView.mermaidRuntimeResourceName,
                        withExtension: "js"
                    ) else {
                        throw MermaidRuntimeError.resourceMissing
                    }

                    let runtimeSource = try await Task.detached(priority: .userInitiated) {
                        try String(contentsOf: runtimeURL, encoding: .utf8)
                    }.value

                    try Task.checkCancellation()
                    guard revision == self.mermaidDocumentRevision else { return }

                    // `evaluateJavaScript` 来自 App 进程，不受页面 `script-src 'none'`
                    // 影响；这正是保持 README 页面脚本全禁用的同时提供本地图表渲染的边界。
                    // Bundle 尾表达式会把 `mermaid` 对象赋给 globalThis；额外返回布尔值，
                    // 避免 WebKit 尝试把包含函数的巨大 JS 对象桥接回 Swift。
                    _ = try await webView.evaluateJavaScript(runtimeSource + "\n;true;")
                    try Task.checkCancellation()
                    guard revision == self.mermaidDocumentRevision else { return }

                    _ = try await webView.callAsyncJavaScript(
                        """
                        if (typeof window.starcatRenderMermaidSections !== 'function') {
                            throw new Error('Starcat Mermaid bridge is unavailable');
                        }
                        return await window.starcatRenderMermaidSections(failureMessage);
                        """,
                        arguments: ["failureMessage": failureMessage],
                        in: nil,
                        contentWorld: .page
                    )
                } catch is CancellationError {
                    // 文档切换时主动取消，不属于用户可见错误。
                } catch {
                    guard revision == self.mermaidDocumentRevision else { return }
                    await self.markMermaidSectionsFailed(
                        in: webView,
                        message: failureMessage
                    )
                    AppLog.ui.error(
                        "README Mermaid render failed: \(error.localizedDescription, privacy: .public)"
                    )
                }

                if revision == self.mermaidDocumentRevision {
                    self.mermaidRuntimeTask = nil
                }
            }
        }

        private func markMermaidSectionsFailed(in webView: WKWebView, message: String) async {
            do {
                _ = try await webView.callAsyncJavaScript(
                    """
                    if (typeof window.starcatFailMermaidSections === 'function') {
                        window.starcatFailMermaidSections(message);
                    }
                    """,
                    arguments: ["message": message],
                    in: nil,
                    contentWorld: .page
                )
            } catch {
                AppLog.ui.debug(
                    "README Mermaid fallback could not update DOM: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        private enum MermaidRuntimeError: LocalizedError {
            case resourceMissing

            var errorDescription: String? {
                switch self {
                case .resourceMissing:
                    "Bundled Mermaid \(ReadmeWebView.mermaidRendererVersion) resource is missing"
                }
            }
        }

        /// 文案在获取脚本时按当前 App 语言生成，避免首次访问静态脚本后锁死语言。
        private static var imagePreviewLabelsJSON: String {
            let keys = ["title", "previous", "next", "zoomIn", "zoomOut", "fit", "actualSize", "loading", "failed"]
            var labels = Dictionary(uniqueKeysWithValues: keys.map {
                ($0, String.l10n("readme.imagePreview.\($0)"))
            })
            labels["close"] = String.l10n("common.close")
            let data = try? JSONEncoder().encode(labels)
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }

        fileprivate static var readmeEnhancementScript: String {
        """
        (function() {
            var lastY = -1;
            var lastOverflow = -1;
            var ticking = false;
            var previewOverlay = null;
            var previewState = null;
            var previewLabels = \(imagePreviewLabelsJSON);
            var badgeRules = \(ReadmeImageBadgeRules.json);

            \(ReadmeStarHistoryDOM.script)

            function currentY() {
                return window.scrollY ||
                    document.documentElement.scrollTop ||
                    document.body.scrollTop ||
                    0;
            }

            function currentOverflow() {
                var scrollHeight = Math.max(
                    document.documentElement.scrollHeight || 0,
                    document.body.scrollHeight || 0
                );
                var clientHeight = window.innerHeight ||
                    document.documentElement.clientHeight ||
                    0;
                return Math.max(0, scrollHeight - clientHeight);
            }

            // 每次调用递增：Swift 渲染状态（骨架 → 正式卡 → 刷新）每次都会重新调
            // 用桥接函数，上一轮挂起的异步兜底闭包拿到旧 html 晚到时必须失效。
            var starHistoryApplyEpoch = 0;

            function removeReadmeStarHistory(host) {
                host.replaceChildren();
                host.hidden = true;
                // 卡片被移除：尚未兑现的入场动画一并取消，不转移到之后无关的卡片。
                host.starcatHistoryRevealOwed = false;
            }

            function applyReadmeStarHistory(host, html, animate) {
                host.innerHTML = html;
                host.querySelectorAll('.starcat-star-history-avatar img').forEach(function(image) {
                    image.addEventListener('error', function() {
                        // 缓存图片无法解码时移除损坏图像，保留圆角底框，不显示破图或字母占位。
                        image.remove();
                    }, { once: true });
                });
                host.hidden = false;
                // animate 由 Swift 侧 OR 过 Reduce Motion 后传入：true 只在本仓首张
                // 正式卡片（骨架 → 曲线的入场帧）出现，重渲染一律 false。
                configureStarHistory(host, animate === true);
            }

            window.starcatReplaceReadmeStarHistory = function(html, animate) {
                var host = document.getElementById('starcat-readme-star-history');
                if (!host) { return; }
                if (host.starcatHistoryCleanup) { host.starcatHistoryCleanup(); }
                starHistoryApplyEpoch += 1;
                var epoch = starHistoryApplyEpoch;
                if (!html) {
                    removeReadmeStarHistory(host);
                    schedule();
                    return;
                }
                // README 已内嵌 history-api 的星标历史卡片时跳过注入，避免同一页面
                // 出现两张相同卡片。GitHub 渲染会剥掉 data-starcat-star-history
                // 自定义属性，并把图片 URL 换成 camo 代理地址、原始 URL 保留在
                // data-canonical-src；因此按四种特征识别：官方模板属性、
                // canonical 原始 URL、以及未代理场景的 img/source 直链。
                var embedded = document.querySelector(
                    '[data-starcat-star-history],' +
                    '[data-canonical-src*="/embed/v1/repos/"][data-canonical-src*="star-history.svg"],' +
                    'img[src*="/embed/v1/repos/"][src*="star-history.svg"],' +
                    'source[srcset*="/embed/v1/repos/"][srcset*="star-history.svg"]'
                );
                if (!embedded) {
                    applyReadmeStarHistory(host, html, animate === true);
                    schedule();
                    return;
                }
                // 内嵌标记只证明「作者放了卡片」，不代表图片真的加载成功：camo
                // 偶发 429/503 或源站抖动时内嵌图裂开，原生卡片又被跳过，README
                // 底部会彻底空白。因此图片确认加载失败时改注入原生卡片兜底，并
                // 隐藏整张破损 picture（破图占位 + 兜底卡同框更难看）；若图片稍后
                // 恢复加载（picture 按 prefers-color-scheme 换源成功等），还原
                // picture 并撤下兜底卡片，始终只有一张卡片在页面上。
                var embeddedContainer = embedded.tagName === 'IMG'
                    ? null
                    : (embedded.closest('picture') || embedded.parentElement);
                var embeddedImage = embedded.tagName === 'IMG'
                    ? embedded
                    : (embeddedContainer ? embeddedContainer.querySelector('img') : null);
                // 兜底显示目标：优先整个 <picture>；裸 <img> 时藏 img 自身。
                var embeddedPicture = embeddedImage
                    ? (embeddedImage.closest('picture') || embeddedImage)
                    : null;
                removeReadmeStarHistory(host);
                // 先还原显示：上一轮兜底可能已把 picture 隐藏，本轮按图片真实
                // 状态重新结算（epoch 推进后旧恢复监听已失效，这里兜住「恢复发
                // 生在两轮调用之间」的窗口）。
                if (embeddedPicture) { embeddedPicture.style.display = ''; }
                if (!embeddedImage) { schedule(); return; }
                if (embeddedImage.complete && embeddedImage.naturalWidth === 0) {
                    // 加载已结束且失败：load 事件不会再触发，必须立即结算兜底。
                    applyReadmeStarHistory(host, html, animate === true);
                    embeddedPicture.style.display = 'none';
                    watchEmbeddedStarHistoryRecovery(host, embeddedImage, embeddedPicture, epoch);
                } else if (!embeddedImage.complete) {
                    embeddedImage.addEventListener('error', function() {
                        if (epoch !== starHistoryApplyEpoch) { return; }
                        applyReadmeStarHistory(host, html, animate === true);
                        embeddedPicture.style.display = 'none';
                        schedule();
                        watchEmbeddedStarHistoryRecovery(host, embeddedImage, embeddedPicture, epoch);
                    }, { once: true });
                }
                schedule();
            };

            // 兜底卡片上屏后监听内嵌图片恢复：一旦加载成功就还原 picture 并撤下
            // 兜底，避免双卡，也避免内嵌图被永久隐藏。
            function watchEmbeddedStarHistoryRecovery(host, embeddedImage, embeddedPicture, epoch) {
                embeddedImage.addEventListener('load', function() {
                    if (epoch !== starHistoryApplyEpoch) { return; }
                    embeddedPicture.style.display = '';
                    removeReadmeStarHistory(host);
                    schedule();
                }, { once: true });
            }

            function report() {
                ticking = false;
                var y = currentY();
                var overflow = currentOverflow();
                if (Math.abs(y - lastY) < 1 && Math.abs(overflow - lastOverflow) < 1) { return; }
                lastY = y;
                lastOverflow = overflow;
                window.webkit.messageHandlers.\(ReadmeWebViewConstants.scrollMessageName).postMessage({
                    y: y,
                    scrollHeight: overflow + (window.innerHeight || document.documentElement.clientHeight || 0),
                    clientHeight: window.innerHeight || document.documentElement.clientHeight || 0,
                    isNearBottom: Math.max(0, overflow - y) <=
                        2 * (window.innerHeight || document.documentElement.clientHeight || 0)
                });
            }

            // 独立浏览文档只上报开关；原 README 通过 requestImagePreview 传资源列表。
            function reportImagePreview(visible) {
                var handler = window.webkit.messageHandlers.\(ReadmeWebViewConstants.imagePreviewMessageName);
                if (handler) {
                    handler.postMessage({ visible: visible, token: document.body.dataset.readmeDocumentToken });
                }
            }

            function closeImagePreview() {
                if (!previewState) { return; }
                var state = previewState;
                cancelPreviewImageChange(state);
                previewState = null;
                previewOverlay = null;
                document.documentElement.style.overflow = state.htmlOverflow;
                document.body.style.overflow = state.bodyOverflow;
                state.article.inert = state.articleInert;
                if (state.focus && state.focus.isConnected) { state.focus.focus({ preventScroll: true }); }
                window.scrollTo(state.scrollX, state.scrollY);
                state.overlay.classList.remove('readme-image-preview-open');
                state.overlay.style.pointerEvents = 'none';
                // 整窗淡出由原生宿主负责，DOM 保留最后一帧，避免先清空图片再淡出背景。
                reportImagePreview(false);
            }

            function fitPreviewScale(state) {
                return Math.min(1, Math.max(1, state.stage.clientWidth - 32) / state.width,
                    Math.max(1, state.stage.clientHeight - 32) / state.height);
            }

            function renderPreviewTransform(state) {
                var maxX = Math.max(0, (state.width * state.scale - state.stage.clientWidth) / 2);
                var maxY = Math.max(0, (state.height * state.scale - state.stage.clientHeight) / 2);
                state.offsetX = Math.max(-maxX, Math.min(maxX, state.offsetX));
                state.offsetY = Math.max(-maxY, Math.min(maxY, state.offsetY));
                state.image.style.width = (state.width * state.scale) + 'px';
                state.image.style.height = (state.height * state.scale) + 'px';
                state.image.style.transform = 'translate(-50%, -50%) translate('
                    + state.offsetX + 'px, ' + state.offsetY + 'px)';
                state.stage.classList.toggle('readme-image-preview-pannable', maxX > 0 || maxY > 0);
                state.zoom.textContent = Math.round(state.scale * 100) + '%';
                state.zoomOut.disabled = state.scale <= Math.min(0.1, fitPreviewScale(state)) + 0.0001;
                state.zoomIn.disabled = state.scale >= 8;
            }

            function zoomPreview(scale, clientX, clientY) {
                var state = previewState;
                if (!state || !state.ready) { return; }
                var bounds = state.stage.getBoundingClientRect();
                var anchorX = typeof clientX === 'number' ? clientX - bounds.left - bounds.width / 2 : 0;
                var anchorY = typeof clientY === 'number' ? clientY - bounds.top - bounds.height / 2 : 0;
                var nextScale = Math.max(Math.min(0.1, fitPreviewScale(state)), Math.min(8, scale));
                var ratio = nextScale / state.scale;
                state.offsetX = anchorX - (anchorX - state.offsetX) * ratio;
                state.offsetY = anchorY - (anchorY - state.offsetY) * ratio;
                state.scale = nextScale;
                state.fitted = false;
                renderPreviewTransform(state);
            }

            function fitPreview() {
                var state = previewState;
                if (!state || !state.ready) { return; }
                state.scale = fitPreviewScale(state);
                state.offsetX = 0;
                state.offsetY = 0;
                state.fitted = true;
                renderPreviewTransform(state);
            }

            // 切图只保留当前展示和最新候选；取消旧候选，迟到回调不能覆盖最后一次选择。
            function cancelPreviewImageChange(state) {
                window.clearTimeout(state.loadingTimer);
                if (state.pendingImage) {
                    state.pendingImage.remove();
                    state.pendingImage.removeAttribute('src');
                    state.pendingImage = null;
                }
                if (state.image) {
                    state.image.getAnimations().forEach(function(animation) { animation.cancel(); });
                }
                if (state.fadingImage) {
                    state.fadingImage.getAnimations().forEach(function(animation) { animation.cancel(); });
                    state.fadingImage.remove();
                    state.fadingImage = null;
                }
            }

            function showPreviewImage(index) {
                var state = previewState;
                if (!state || index < 0 || index >= state.images.length) { return; }
                if (state.index === index && (state.ready || state.pendingImage)) { return; }
                cancelPreviewImageChange(state);
                state.index = index;
                state.ready = false;
                state.drag = null;
                state.stage.classList.remove('readme-image-preview-pannable', 'readme-image-preview-dragging');
                state.previous.disabled = index === 0;
                state.next.disabled = index === state.images.length - 1;
                state.counter.textContent = (index + 1) + ' / ' + state.images.length;
                state.zoom.textContent = '—';
                state.zoomButtons.forEach(function(button) { button.disabled = true; });
                state.status.hidden = true;
                state.status.classList.remove('readme-image-preview-loading');
                var source = state.images[index];
                var image = document.createElement('img');
                image.className = 'readme-image-preview-image';
                image.alt = source.alt || '';
                image.draggable = false;
                image.decoding = 'async';
                image.hidden = true;
                state.pendingImage = image;
                // 缓存命中也需在独立文档解码；仅真正等待时显示提示，不人为延迟图片就绪。
                state.loadingTimer = window.setTimeout(function() {
                    if (previewState !== state || state.pendingImage !== image) { return; }
                    state.status.hidden = false;
                    state.status.textContent = previewLabels.loading;
                    state.status.classList.add('readme-image-preview-loading');
                }, 180);
                function loaded() {
                    if (previewState !== state || state.pendingImage !== image) { return; }
                    if (!image.naturalWidth || !image.naturalHeight) { failed(); return; }
                    window.clearTimeout(state.loadingTimer);
                    var previous = state.image;
                    state.pendingImage = null;
                    state.image = image;
                    state.width = image.naturalWidth;
                    state.height = image.naturalHeight;
                    state.ready = true;
                    state.status.hidden = true;
                    state.status.classList.remove('readme-image-preview-loading');
                    image.hidden = false;
                    state.zoomButtons.forEach(function(button) { button.disabled = false; });
                    fitPreview();
                    // 只过渡透明度，缩放与拖动持续跟手；减少动态效果时直接交接。
                    var reduced = document.body.classList.contains('readme-reduce-motion')
                        || window.matchMedia('(prefers-reduced-motion: reduce)').matches;
                    if (!previous || reduced) {
                        if (previous) { previous.remove(); }
                        return;
                    }
                    state.fadingImage = previous;
                    previous.setAttribute('aria-hidden', 'true');
                    previous.style.pointerEvents = 'none';
                    previous.classList.remove('readme-image-preview-image');
                    previous.classList.add('readme-image-preview-outgoing');
                    image.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 180, easing: 'ease-out' });
                    var exit = previous.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 180, easing: 'ease-out' });
                    // finished Promise 不依赖下一次绘制派发事件，窗口隐藏后也能完成旧图清理。
                    // 快速切图的 cancel 会拒绝 Promise；旧图已由 cancelPreviewImageChange 同步移除。
                    exit.finished.then(function() {
                        previous.remove();
                        if (state.fadingImage === previous) { state.fadingImage = null; }
                    }, function() {});
                }
                function failed() {
                    if (previewState !== state || state.pendingImage !== image) { return; }
                    window.clearTimeout(state.loadingTimer);
                    state.pendingImage = null;
                    image.remove();
                    if (state.image) { state.image.remove(); state.image = null; }
                    state.status.hidden = false;
                    state.status.classList.remove('readme-image-preview-loading');
                    state.status.textContent = previewLabels.failed;
                }
                image.addEventListener('load', loaded);
                image.addEventListener('error', failed);
                state.stage.appendChild(image);
                image.src = source.currentSrc || source.src;
                if (image.complete) {
                    if (image.naturalWidth > 0) { loaded(); } else { failed(); }
                }
            }

            function matchesBadgeRules(source, rules) {
                if (!source) { return false; }
                var url;
                try {
                    url = new URL(source, document.baseURI);
                    if (url.protocol === 'starcat-readme-image:' && url.hostname === 'remote') {
                        url = new URL(url.searchParams.get('url'));
                    }
                } catch (_) { return false; }
                var host = url.hostname.toLowerCase();
                return rules.some(function(rule) {
                    return (!rule.hosts.length || rule.hosts.some(function(domain) {
                        return host === domain || host.endsWith('.' + domain);
                    })) && new RegExp(rule.path, 'i').test(url.pathname)
                        && new RegExp(rule.query, 'i').test(url.search.slice(1));
                });
            }

            // 来源 / canonical / 明确推广外链共用 Swift 规则，不按尺寸或 alt 猜测普通小图。
            function isBadgeImage(image) {
                var linked = image.closest('a[href]');
                return [image.currentSrc, image.src, image.getAttribute('data-canonical-src')].some(function(source) {
                    return matchesBadgeRules(source, badgeRules.sources);
                }) || (linked && matchesBadgeRules(linked.href, badgeRules.links));
            }

            function requestImagePreview(image) {
                var article = document.querySelector('body > article');
                // 徽章只留在正文；尚未加载的内容图仍可切换，顺序与当前可见主题分支一致。
                var images = Array.from(article.querySelectorAll('img')).filter(function(candidate) {
                    return !isBadgeImage(candidate) && (candidate.currentSrc || candidate.src) && candidate.getClientRects().length
                        && getComputedStyle(candidate).visibility !== 'hidden';
                });
                var index = images.indexOf(image);
                if (index < 0) { return; }
                // currentSrc 已解析 picture 与相对地址。只传元数据，图片字节仍走原缓存。
                window.webkit.messageHandlers.\(ReadmeWebViewConstants.imagePreviewMessageName).postMessage({
                    token: document.body.dataset.readmeDocumentToken,
                    index: index,
                    images: images.map(function(candidate) {
                        return { src: candidate.currentSrc || candidate.src, alt: candidate.alt || '' };
                    })
                });
            }

            function openImagePreview(request) {
                var article = document.querySelector('body > article');
                var images = request.images;
                var index = request.index;
                closeImagePreview();
                document.querySelectorAll('.readme-image-preview').forEach(function(old) { old.remove(); });
                var overlay = document.createElement('div');
                overlay.className = 'readme-image-preview';
                overlay.tabIndex = -1;
                overlay.setAttribute('role', 'dialog');
                overlay.setAttribute('aria-modal', 'true');
                overlay.setAttribute('aria-label', previewLabels.title);
                var stage = document.createElement('div');
                stage.className = 'readme-image-preview-stage';
                var status = document.createElement('div');
                status.className = 'readme-image-preview-status';
                status.setAttribute('role', 'status');
                stage.appendChild(status);
                var toolbar = document.createElement('div');
                toolbar.className = 'readme-image-preview-controls';
                var navigation = document.createElement('div');
                navigation.className = 'readme-image-preview-group';
                var zoomControls = document.createElement('div');
                zoomControls.className = 'readme-image-preview-group';
                toolbar.append(navigation, zoomControls);
                function button(parent, action, symbol, label, callback) {
                    var control = document.createElement('button');
                    control.type = 'button';
                    control.dataset.action = action;
                    control.textContent = symbol;
                    control.title = label;
                    control.setAttribute('aria-label', label);
                    control.addEventListener('click', callback);
                    parent.appendChild(control);
                    return control;
                }
                var close = button(overlay, 'close', '×', previewLabels.close, closeImagePreview);
                close.className = 'readme-image-preview-close';
                var previous = button(navigation, 'previous', '‹', previewLabels.previous, function() {
                    showPreviewImage(previewState.index - 1);
                });
                var counter = document.createElement('span');
                counter.className = 'readme-image-preview-counter';
                counter.setAttribute('aria-live', 'polite');
                navigation.appendChild(counter);
                var next = button(navigation, 'next', '›', previewLabels.next, function() {
                    showPreviewImage(previewState.index + 1);
                });
                var zoomOut = button(zoomControls, 'zoomOut', '−', previewLabels.zoomOut, function() {
                    zoomPreview(previewState.scale / 1.25);
                });
                var zoom = document.createElement('span');
                zoom.className = 'readme-image-preview-zoom';
                zoomControls.appendChild(zoom);
                var zoomIn = button(zoomControls, 'zoomIn', '+', previewLabels.zoomIn, function() {
                    zoomPreview(previewState.scale * 1.25);
                });
                var fit = button(zoomControls, 'fit', previewLabels.fit, previewLabels.fit, fitPreview);
                var actual = button(zoomControls, 'actualSize', '1:1', previewLabels.actualSize, function() {
                    zoomPreview(1);
                });
                overlay.append(stage, toolbar);
                var state = {
                    overlay: overlay, article: article, images: images, index: index,
                    stage: stage, status: status, previous: previous, next: next, counter: counter,
                    zoom: zoom, zoomOut: zoomOut, zoomIn: zoomIn, zoomButtons: [zoomOut, zoomIn, fit, actual],
                    image: null, pendingImage: null, fadingImage: null, loadingTimer: null,
                    ready: false, scale: 1, offsetX: 0, offsetY: 0, drag: null,
                    focus: document.activeElement, articleInert: article.inert,
                    htmlOverflow: document.documentElement.style.overflow, bodyOverflow: document.body.style.overflow,
                    scrollX: window.scrollX, scrollY: window.scrollY
                };
                previewOverlay = overlay;
                previewState = state;
                article.inert = true;
                document.documentElement.style.overflow = 'hidden';
                document.body.style.overflow = 'hidden';
                document.body.appendChild(overlay);
                overlay.addEventListener('click', function(event) {
                    // pointer capture 会把图片上的抬手 / click 重定向到 stage，拖动结束不能误关浮层。
                    var blank = event.target === overlay || (event.target === stage && !state.pointerStartedOnImage);
                    state.pointerStartedOnImage = false;
                    if (blank) { closeImagePreview(); }
                });
                stage.addEventListener('wheel', function(event) {
                    event.preventDefault();
                    if (!state.pinching) {
                        zoomPreview(state.scale * Math.exp(-event.deltaY * (event.deltaMode === 1 ? 0.04 : 0.002)),
                            event.clientX, event.clientY);
                    }
                }, { passive: false });
                // WebKit 的触控板捏合使用 gesture 事件；同一手势中的 wheel 不再叠加缩放。
                stage.addEventListener('gesturestart', function(event) {
                    event.preventDefault();
                    state.pinching = true;
                    state.gestureScale = state.scale;
                }, { passive: false });
                stage.addEventListener('gesturechange', function(event) {
                    event.preventDefault();
                    zoomPreview(state.gestureScale * event.scale, event.clientX, event.clientY);
                }, { passive: false });
                stage.addEventListener('gestureend', function(event) {
                    event.preventDefault();
                    state.pinching = false;
                }, { passive: false });
                stage.addEventListener('pointerdown', function(event) {
                    state.pointerStartedOnImage = event.target === state.image;
                    if (event.button !== 0 || event.target !== state.image || !state.ready) { return; }
                    state.drag = { x: event.clientX, y: event.clientY, offsetX: state.offsetX, offsetY: state.offsetY };
                    stage.setPointerCapture(event.pointerId);
                    stage.classList.add('readme-image-preview-dragging');
                    event.preventDefault();
                });
                stage.addEventListener('pointermove', function(event) {
                    if (!state.drag) { return; }
                    state.offsetX = state.drag.offsetX + event.clientX - state.drag.x;
                    state.offsetY = state.drag.offsetY + event.clientY - state.drag.y;
                    renderPreviewTransform(state);
                });
                function endDrag() {
                    state.drag = null;
                    stage.classList.remove('readme-image-preview-dragging');
                }
                stage.addEventListener('pointerup', endDrag);
                stage.addEventListener('pointercancel', endDrag);
                stage.addEventListener('lostpointercapture', endDrag);
                showPreviewImage(index);
                // 先聚焦对话框以接收快捷键，把按钮的焦点描边留给实际键盘导航。
                overlay.focus({ preventScroll: true });
                reportImagePreview(true);
                window.requestAnimationFrame(function() {
                    if (previewState === state) { overlay.classList.add('readme-image-preview-open'); }
                });
            }

            function enhanceImage(image) {
                if (image.dataset.readmeEnhanced === 'true') { return; }
                image.dataset.readmeEnhanced = 'true';
                var loadingTimer;

                function clearLoading() {
                    window.clearTimeout(loadingTimer);
                    image.classList.remove('readme-image-loading', 'readme-image-loading-height', 'readme-image-loading-width');
                }

                // 延迟显示以免缓存图闪烁；直接画在 img 背景上，不包裹 picture /
                // 链接，也不改 src，避免破坏主题换源或重新下载大 GIF。
                function showLoading() {
                    if (image.complete) { return; }
                    var width = parseFloat(image.getAttribute('width'));
                    var height = parseFloat(image.getAttribute('height'));
                    if (width <= 96 || height <= 48) { return; }
                    // GitHub 自定义 themed-picture 也常用于无尺寸 hero 图；把它纳入
                    // 独立图判断，避免落到远处外层 div 后被误判成普通行内图。
                    var container = image.closest('p, div, td, li, figure, themed-picture');
                    var standalone = container && container.querySelectorAll('img').length === 1
                        && container.textContent.trim() === '';
                    if (!(width >= 160 || height >= 96 || standalone)) { return; }
                    var bounds = image.getBoundingClientRect();
                    // 未知尺寸的独立正文图只在等待期借用少量空间；结算后完全交还
                    // 原始布局。明确的小图和徽章组不扩高，已声明的尺寸也不覆盖。
                    if ((standalone || width >= 160) && !height && !image.style.height && bounds.height < 48) {
                        image.classList.add('readme-image-loading-height');
                    }
                    if (standalone && !width && !image.style.width && bounds.width < 160) {
                        image.classList.add('readme-image-loading-width');
                    }
                    image.classList.add('readme-image-loading');
                }

                function clearPreviewSemantics() {
                    image.removeAttribute('data-readme-zoomable');
                    image.removeAttribute('tabindex');
                    image.removeAttribute('role');
                    image.removeAttribute('aria-haspopup');
                }

                function markLoaded() {
                    clearLoading();
                    image.classList.remove('readme-image-failed');
                    image.classList.add('readme-image-loaded');
                    // 每次 load 都重新判断，picture 换源后不能残留放大光标与按钮语义。
                    if (isBadgeImage(image)) { clearPreviewSemantics(); return; }
                    image.dataset.readmeZoomable = 'true';
                    image.tabIndex = 0;
                    image.setAttribute('role', 'button');
                    image.setAttribute('aria-haspopup', 'dialog');
                }

                // 加载失败也必须解除隐形：渐显样式把未标记的图片钉在 opacity:0，
                // 失败图片若停留该状态，用户看到的是"图片凭空消失"而不是破图 /
                // alt 文案。失败同时撤掉放大光标与点击预览，避免点开一张裂图。
                function markFailed() {
                    clearLoading();
                    image.classList.remove('readme-image-loaded');
                    image.classList.add('readme-image-failed');
                    clearPreviewSemantics();
                }

                // 持续监听，picture 换源后仍能从失败恢复；缓存命中则立即结算。
                image.addEventListener('load', markLoaded);
                image.addEventListener('error', markFailed);
                if (image.complete) {
                    // complete 且 naturalWidth 为 0 说明加载已经结束且失败
                    //（404 / 解码错误 / camo 偶发 429-503），load 事件不会再触发，
                    // 必须在这里直接结算，不能等永远不会来的事件。
                    if (image.naturalWidth > 0) { markLoaded(); } else { markFailed(); }
                } else {
                    loadingTimer = window.setTimeout(showLoading, 150);
                }

                image.addEventListener('click', function(event) {
                    // 徽章常包在构建 / 包版本链接中，不能吞掉它们原有的导航与冒泡。
                    if (isBadgeImage(image)) { return; }
                    event.preventDefault();
                    event.stopPropagation();
                    if (!image.classList.contains('readme-image-loaded')) { return; }
                    requestImagePreview(image);
                });
                image.addEventListener('keydown', function(event) {
                    if (event.key !== 'Enter' && event.key !== ' ') { return; }
                    if (isBadgeImage(image) || !image.classList.contains('readme-image-loaded')) { return; }
                    event.preventDefault();
                    event.stopPropagation();
                    requestImagePreview(image);
                });
            }

            function enhanceImages() {
                document.body.classList.add('readme-js-ready');
                var images = document.querySelectorAll('.markdown-body img');
                for (var index = 0; index < images.length; index += 1) {
                    enhanceImage(images[index]);
                }
            }

            function enhanceVideo(video) {
                if (video.dataset.readmeVideoEnhanced === 'true') { return; }
                video.dataset.readmeVideoEnhanced = 'true';

                // GitHub HTML 通常已经输出 controls，但这里仍强制统一安全策略：
                // autoplay 由页面内容控制，不应绕过 Starcat 的用户手势播放约束。
                video.removeAttribute('autoplay');
                video.autoplay = false;
                video.controls = true;
                video.preload = 'metadata';
                video.setAttribute('playsinline', '');
            }

            function enhanceVideos() {
                var videos = document.querySelectorAll('.markdown-body video');
                for (var index = 0; index < videos.length; index += 1) {
                    enhanceVideo(videos[index]);
                }
            }

            function mermaidSections() {
                return Array.prototype.slice.call(
                    document.querySelectorAll('section[data-type="mermaid"]'),
                    0,
                    \(ReadmeWebViewConstants.maximumMermaidSectionCount)
                );
            }

            function mermaidSource(section) {
                var target = section.querySelector('.js-render-enrichment-target') || section;
                // GitHub 的 data-json 为了嵌入 HTML attribute 会把 Mermaid 自身实体再
                // 转义一层，例如 `->>` 变成 `-&amp;gt;&amp;gt;`。DOM 解开外层后，
                // JSON.parse 得到的仍是 `-&gt;&gt;`，会被 Mermaid 当作语法错误。
                // data-plain / raw pre 都是浏览器已正确解码的原文，因此必须优先使用。
                var plain = target.getAttribute('data-plain');
                if (typeof plain === 'string' && plain.length > 0) {
                    return plain;
                }
                var raw = target.querySelector('pre[lang="mermaid"], pre');
                if (raw && raw.textContent) {
                    return raw.textContent;
                }

                var json = target.getAttribute('data-json');
                if (!json) { return ''; }
                try {
                    var payload = JSON.parse(json);
                    if (!payload || typeof payload.data !== 'string') { return ''; }
                    // 只有 data-plain 与 raw pre 都缺失时才走旧 JSON 回退。这里仅解码
                    // Mermaid 语法需要的安全字符，不通过 innerHTML 解析不可信 README。
                    return payload.data
                        .replace(/&quot;/gi, '"')
                        .replace(/&#(?:39|x27);/gi, "'")
                        .replace(/&lt;/gi, '<')
                        .replace(/&#(?:60|x3c);/gi, '<')
                        .replace(/&gt;/gi, '>')
                        .replace(/&#(?:62|x3e);/gi, '>')
                        .replace(/&amp;/gi, '&');
                } catch (_) {
                    return '';
                }
            }

            function mermaidSandboxIntrinsicSize(iframe) {
                var source = iframe.getAttribute('src') || '';
                var delimiterIndex = source.indexOf(',');
                if (source.indexOf('data:text/html') !== 0 || delimiterIndex < 0) {
                    return null;
                }

                try {
                    var metadata = source.slice(0, delimiterIndex);
                    var payload = source.slice(delimiterIndex + 1);
                    var markup = /;base64/i.test(metadata)
                        ? window.atob(payload)
                        : decodeURIComponent(payload);
                    // Mermaid 11 sandbox 返回 data URL iframe。这里仅在 inert DOM 中读取
                    // 本地运行时生成的 SVG viewBox，不执行或回填其中的任何 HTML。
                    var parsed = new DOMParser().parseFromString(markup, 'text/html');
                    var svg = parsed.querySelector('svg[viewBox]');
                    if (!svg) { return null; }

                    var values = svg.getAttribute('viewBox').trim().split(/[\\s,]+/);
                    if (values.length !== 4) { return null; }
                    var width = Number(values[2]);
                    var height = Number(values[3]);
                    if (!Number.isFinite(width) || !Number.isFinite(height) ||
                        width <= 0 || height <= 0) {
                        return null;
                    }
                    return { width: width, height: height };
                } catch (_) {
                    return null;
                }
            }

            function makeMermaidSandboxResponsive(rendered) {
                var iframe = rendered.querySelector(':scope > iframe');
                if (!iframe) { return; }

                var size = mermaidSandboxIntrinsicSize(iframe);
                if (!size) { return; }

                // Mermaid 把 SVG 原始高度写成 iframe 固定像素高度；窄详情栏中 SVG 会
                // 等比缩小，但 iframe 不会，因而在图表下方留下大块空白。用 viewBox
                // 建立原始宽高比后，WebKit 会随容器宽度自动调整，无需额外 resize 监听。
                iframe.style.width = '100%';
                iframe.style.maxWidth = size.width + 'px';
                iframe.style.height = 'auto';
                iframe.style.aspectRatio = size.width + ' / ' + size.height;
                iframe.removeAttribute('height');
            }

            function cleanupMermaidRenderArtifacts(renderID) {
                // Mermaid 11 sandbox 模式解析失败时会把临时 iframe `i<renderID>`
                // 留在 document.body。它虽然不在正文位置，却仍进入可访问性树并显示
                // “Syntax error in text”；失败回退前必须显式清理。
                var temporaryIDs = [renderID, 'i' + renderID, 'd' + renderID];
                for (var index = 0; index < temporaryIDs.length; index += 1) {
                    var node = document.getElementById(temporaryIDs[index]);
                    if (node) { node.remove(); }
                }
            }

            function setMermaidFailure(section, message) {
                section.dataset.starcatMermaidState = 'failed';
                var loader = section.querySelector('.js-render-enrichment-loader');
                if (loader) { loader.hidden = true; }

                var raw = section.querySelector('.render-plaintext-hidden');
                if (raw) { raw.hidden = false; }

                var existing = section.querySelector('.starcat-mermaid-error');
                if (!existing) {
                    existing = document.createElement('div');
                    existing.className = 'starcat-mermaid-error';
                    section.appendChild(existing);
                }
                existing.textContent = message;
            }

            window.starcatFailMermaidSections = function(message) {
                var sections = mermaidSections();
                for (var index = 0; index < sections.length; index += 1) {
                    if (sections[index].dataset.starcatMermaidState !== 'ready') {
                        setMermaidFailure(sections[index], message);
                    }
                }
                schedule();
            };

            window.starcatRenderMermaidSections = async function(failureMessage) {
                var sections = mermaidSections();
                if (!window.mermaid || typeof window.mermaid.render !== 'function') {
                    window.starcatFailMermaidSections(failureMessage);
                    return 0;
                }

                if (!window.starcatMermaidInitialized) {
                    window.mermaid.initialize({
                        startOnLoad: false,
                        securityLevel: 'sandbox',
                        theme: document.body.classList.contains('dark') ? 'dark' : 'default',
                        maxTextSize: \(ReadmeWebViewConstants.maximumMermaidSourceLength)
                    });
                    window.starcatMermaidInitialized = true;
                }

                var renderedCount = 0;
                for (var index = 0; index < sections.length; index += 1) {
                    var section = sections[index];
                    if (section.dataset.starcatMermaidState === 'ready') { continue; }

                    var source = mermaidSource(section).trim();
                    if (source.length === 0 ||
                        source.length > \(ReadmeWebViewConstants.maximumMermaidSourceLength)) {
                        setMermaidFailure(section, failureMessage);
                        continue;
                    }

                    section.dataset.starcatMermaidState = 'loading';
                    var renderID = 'starcat-mermaid-' + Date.now() + '-' + index;
                    try {
                        // 逐张 await，避免 Mermaid 的全局临时节点在并发 render 时互相覆盖。
                        var result = await window.mermaid.render(
                            renderID,
                            source
                        );
                        var target = section.querySelector('.js-render-enrichment-target') || section;
                        var existing = target.querySelector(':scope > .starcat-mermaid-rendered');
                        if (existing) { existing.remove(); }

                        var rendered = document.createElement('div');
                        rendered.className = 'starcat-mermaid-rendered';
                        rendered.innerHTML = result.svg;
                        target.insertBefore(rendered, target.firstChild);
                        makeMermaidSandboxResponsive(rendered);
                        if (typeof result.bindFunctions === 'function') {
                            result.bindFunctions(rendered);
                        }

                        var raw = target.querySelector('.render-plaintext-hidden');
                        if (raw) { raw.hidden = true; }
                        var loader = section.querySelector('.js-render-enrichment-loader');
                        if (loader) { loader.hidden = true; }
                        var errorNode = section.querySelector('.starcat-mermaid-error');
                        if (errorNode) { errorNode.remove(); }
                        section.dataset.starcatMermaidState = 'ready';
                        renderedCount += 1;
                    } catch (_) {
                        cleanupMermaidRenderArtifacts(renderID);
                        setMermaidFailure(section, failureMessage);
                    }
                }
                schedule();
                return renderedCount;
            };

            function requestMermaidRendering() {
                var sections = mermaidSections();
                if (sections.length === 0 || window.starcatMermaidRuntimeRequested) { return; }
                window.starcatMermaidRuntimeRequested = true;
                window.webkit.messageHandlers.\(ReadmeWebViewConstants.mermaidRequestMessageName)
                    .postMessage({ count: sections.length });
            }

            function normalizedSegmentText(element) {
                var clone = element.cloneNode(true);

                // 父块和子块分别翻译，先从父块副本移除后代候选，避免同一句重复发送。
                var nestedBlocks = clone.querySelectorAll(
                    'h1, h2, h3, h4, h5, h6, p, li, blockquote, td, th, summary, dt, dd'
                );
                for (var nestedIndex = 0; nestedIndex < nestedBlocks.length; nestedIndex += 1) {
                    nestedBlocks[nestedIndex].remove();
                }

                var excluded = clone.querySelectorAll('pre, script, style, svg, noscript');
                for (var excludedIndex = 0; excludedIndex < excluded.length; excludedIndex += 1) {
                    excluded[excludedIndex].remove();
                }

                // 双语译文是纯文本；用反引号标记内联代码，提醒模型按字面量保留。
                var literals = clone.querySelectorAll('code, kbd, samp');
                for (var literalIndex = 0; literalIndex < literals.length; literalIndex += 1) {
                    var literal = literals[literalIndex];
                    literal.replaceWith(document.createTextNode('`' + (literal.textContent || '') + '`'));
                }

                return (clone.textContent || '').replace(/\\s+/g, ' ').trim();
            }

            // 翻译 DOM 复位：恢复全文 Text node、拆掉全文包装 span、删除分段译文行，
            // 再清空双 targets 存储与 dataset 标记。
            // 为什么每次提取前必须复位：同一导航内切换模式时页面可能还挂着上一模式的
            // 译文 DOM，从译文上再提取会把译文当原文发给 AI。
            function resetTranslationDOM() {
                restoreFullTranslationTextNodes();
                var fullNodes = window.starcatReadmeFullTextNodes || {};
                var fullIDs = Object.keys(fullNodes);
                for (var fullIndex = 0; fullIndex < fullIDs.length; fullIndex += 1) {
                    var entry = fullNodes[fullIDs[fullIndex]];
                    var wrapper = entry && entry.wrapper;
                    if (wrapper && wrapper.parentNode) {
                        // Text node 移回原父级后再删包装，恢复后的结构与初始 DOM 一致。
                        while (wrapper.firstChild) {
                            wrapper.parentNode.insertBefore(wrapper.firstChild, wrapper);
                        }
                        wrapper.parentNode.removeChild(wrapper);
                    }
                    if (entry) { entry.wrapper = null; }
                }
                var lines = document.querySelectorAll('.starcat-readme-translation');
                for (var lineIndex = 0; lineIndex < lines.length; lineIndex += 1) {
                    lines[lineIndex].parentNode.removeChild(lines[lineIndex]);
                }
                var marked = document.querySelectorAll('[data-starcat-translation-id]');
                for (var markedIndex = 0; markedIndex < marked.length; markedIndex += 1) {
                    delete marked[markedIndex].dataset.starcatTranslationSource;
                    delete marked[markedIndex].dataset.starcatTranslationId;
                }
                window.starcatReadmeSegmentElements = {};
                window.starcatReadmeFullTextNodes = {};
            }

            // 单条翻译源的字素上限；Swift 侧 decode 还保留同值兜底。
            var README_TRANSLATION_MAX_GRAPHEMES = 20000;
            // undefined = 未探测；null = 探测失败；其它 = 已就绪的 Segmenter 实例。
            var readmeTranslationGraphemeSegmenter = undefined;

            function exceedsGraphemeLimit(text) {
                var value = text || '';
                // Intl.Segmenter 不可用时退回 UTF-16 长度：emoji 密集的长文可能被
                // 提前拦下，但方向保守——少发一段优于把半个字素发给 AI。
                if (typeof Intl === 'undefined' || typeof Intl.Segmenter !== 'function') {
                    return value.length > README_TRANSLATION_MAX_GRAPHEMES;
                }
                if (readmeTranslationGraphemeSegmenter === undefined) {
                    try {
                        readmeTranslationGraphemeSegmenter =
                            new Intl.Segmenter(undefined, { granularity: 'grapheme' });
                    } catch (error) {
                        readmeTranslationGraphemeSegmenter = null;
                    }
                }
                if (!readmeTranslationGraphemeSegmenter) {
                    return value.length > README_TRANSLATION_MAX_GRAPHEMES;
                }
                var count = 0;
                // 逐段计数、超限立即返回，避免对超长文本做完整分词。
                var segments = readmeTranslationGraphemeSegmenter.segment(value);
                for (var chunk of segments) {
                    count += 1;
                    if (count > README_TRANSLATION_MAX_GRAPHEMES) { return true; }
                }
                return false;
            }

            // 翻译源提取为按需请求制：Swift 侧存在消费者（translationMode 非 nil）才调用。
            // 为什么：对大文档全量克隆候选块 / 遍历 Text node 属于纯浪费，无消费者时
            // 必须零开销；targets 也只建立当前模式的，桥接只携带所选模式原文。
            window.starcatRequestReadmeTranslationSource = function(mode, requestID) {
                var article = document.querySelector('.markdown-body article') ||
                    document.querySelector('.markdown-body');
                if (!article) { return; }

                resetTranslationDOM();

                var items = [];
                if (mode === 'segmented') {
                    var segmentQuota = 2000;
                    var candidates = article.querySelectorAll(
                        'h1, h2, h3, h4, h5, h6, p, li, blockquote, td, th, summary, dt, dd'
                    );
                    var slot = 0;
                    for (var index = 0; index < candidates.length && slot < segmentQuota; index += 1) {
                        var element = candidates[index];
                        // mermaid 渲染失败的本地化提示是异步插入的：若被编入正文编号，
                        // 提取时序不同会产生两套编号，主题重载后按旧 ID 回放就会错位。
                        if (element.closest('pre, code, kbd, samp, script, style, svg, noscript, .starcat-mermaid-error')) {
                            continue;
                        }
                        var text = normalizedSegmentText(element);
                        if (text.length < 2 || /^https?:\\/\\/\\S+$/.test(text)) {
                            continue;
                        }
                        // 名额按过筛候选计：超长项同样占名额，但不注册 target、不进发送
                        // 列表；后续合法项保留原 DOM 序号（ID 跳号），前缀之外不补位。
                        var id = 'starcat-readme-segment-' + slot;
                        slot += 1;
                        if (exceedsGraphemeLimit(text)) { continue; }
                        element.dataset.starcatTranslationSource = 'true';
                        element.dataset.starcatTranslationId = id;
                        window.starcatReadmeSegmentElements[id] = element;
                        items.push({ id: id, text: text });
                    }
                } else if (mode === 'full') {
                    var fullQuota = 8000;
                    // 全文模式按 Text node 替换译文，而不是覆盖 element.innerHTML。
                    // 这样 inline link、图片、属性和代码节点始终由原 DOM 持有；切回原文时
                    // 只需恢复 nodeValue，不需要重载整份 README。
                    var walker = document.createTreeWalker(
                        article,
                        NodeFilter.SHOW_TEXT,
                        {
                            acceptNode: function(node) {
                                var parent = node.parentElement;
                                // .starcat-mermaid-error 同分段路径：异步插入的错误提示
                                // 不得占用正文编号，否则提取时序会改变后续段落 ID。
                                if (!parent || parent.closest(
                                    'pre, code, kbd, samp, script, style, svg, noscript, .starcat-readme-translation, .starcat-mermaid-error'
                                )) {
                                    return NodeFilter.FILTER_REJECT;
                                }
                                var text = (node.nodeValue || '').trim();
                                if (text.length < 2 || /^https?:\\/\\/\\S+$/.test(text)) {
                                    return NodeFilter.FILTER_REJECT;
                                }
                                return NodeFilter.FILTER_ACCEPT;
                            }
                        }
                    );
                    var slot = 0;
                    var textNode = walker.nextNode();
                    while (textNode && slot < fullQuota) {
                        var id = 'starcat-readme-text-' + slot;
                        slot += 1;
                        var trimmed = (textNode.nodeValue || '').trim();
                        if (exceedsGraphemeLimit(trimmed)) {
                            // 名额已满就不再前进：nextNode() 会连续执行过滤器跳过不合格
                            // 节点，直到下一个合格项或文档末尾——尾部大量代码块文本时
                            // 这次多余扫描可能横跨整份剩余文档。
                            if (slot >= fullQuota) { break; }
                            textNode = walker.nextNode();
                            continue;
                        }
                        window.starcatReadmeFullTextNodes[id] = {
                            node: textNode,
                            original: textNode.nodeValue || ''
                        };
                        items.push({ id: id, text: trimmed });
                        if (slot >= fullQuota) { break; }
                        textNode = walker.nextNode();
                    }
                } else {
                    return;
                }

                window.webkit.messageHandlers.\(ReadmeWebViewConstants.translationSourceMessageName)
                    .postMessage({
                        token: document.body.dataset.readmeDocumentToken || '',
                        mode: mode,
                        request: requestID,
                        items: items
                    });
            };

            function restoreFullTranslationTextNodes() {
                var nodes = window.starcatReadmeFullTextNodes || {};
                Object.keys(nodes).forEach(function(id) {
                    var entry = nodes[id];
                    if (entry && entry.node) {
                        entry.node.nodeValue = entry.original;
                    }
                    if (entry && entry.wrapper) {
                        entry.wrapper.classList.remove('is-crossfading');
                    }
                });
            }

            function hideSegmentedTranslations() {
                var existing = document.querySelectorAll('.starcat-readme-translation');
                for (var index = 0; index < existing.length; index += 1) {
                    existing[index].hidden = true;
                    existing[index].classList.remove('is-entering');
                }
            }

            function hasAnimatedTranslation(id) {
                return !!(window.starcatReadmeAnimatedTranslationIDs &&
                    window.starcatReadmeAnimatedTranslationIDs[id]);
            }

            function markAnimatedTranslation(id) {
                window.starcatReadmeAnimatedTranslationIDs =
                    window.starcatReadmeAnimatedTranslationIDs || {};
                window.starcatReadmeAnimatedTranslationIDs[id] = true;
            }

            function ensureFullTranslationWrapper(entry) {
                if (entry.wrapper && entry.wrapper.isConnected) {
                    return entry.wrapper;
                }
                var node = entry.node;
                if (!node || !node.parentNode) { return null; }
                var span = document.createElement('span');
                span.className = 'starcat-readme-full-target';
                node.parentNode.insertBefore(span, node);
                span.appendChild(node);
                entry.wrapper = span;
                return span;
            }

            // 用两帧 requestAnimationFrame 让初始透明度先交给浏览器绘制，再移除状态类。
            // 不能用 offsetWidth 强制刷新布局：README 可能包含大量段落，同步 reflow 会把
            // 翻译批次变成主线程长任务。这里的 class 只改变 opacity / transform，不改变布局。
            var pendingTranslationAnimationResets = [];
            var translationAnimationResetScheduled = false;

            function scheduleTranslationAnimationReset(element, className) {
                for (var index = 0; index < pendingTranslationAnimationResets.length; index += 1) {
                    var pending = pendingTranslationAnimationResets[index];
                    if (pending.element === element && pending.className === className) {
                        return;
                    }
                }
                pendingTranslationAnimationResets.push({ element: element, className: className });
                if (translationAnimationResetScheduled) { return; }
                translationAnimationResetScheduled = true;

                window.requestAnimationFrame(function() {
                    window.requestAnimationFrame(function() {
                        var pendingResets = pendingTranslationAnimationResets;
                        pendingTranslationAnimationResets = [];
                        translationAnimationResetScheduled = false;
                        for (var resetIndex = 0; resetIndex < pendingResets.length; resetIndex += 1) {
                            var reset = pendingResets[resetIndex];
                            if (reset.element) {
                                reset.element.classList.remove(reset.className);
                            }
                        }
                    });
                });
            }

            function playSegmentedEntrance(element, id, animate) {
                if (hasAnimatedTranslation(id)) { return; }
                if (animate) {
                    element.classList.add('is-entering');
                    scheduleTranslationAnimationReset(element, 'is-entering');
                }
                markAnimatedTranslation(id);
            }

            function playFullCrossfade(wrapper, id, animate) {
                if (!wrapper || hasAnimatedTranslation(id)) { return; }
                if (animate) {
                    wrapper.classList.add('is-crossfading');
                    scheduleTranslationAnimationReset(wrapper, 'is-crossfading');
                }
                markAnimatedTranslation(id);
            }

            window.starcatApplyReadmeTranslations = function(mode, isVisible, translations, animate) {
                // 每次先回到原始 Text node，再应用当前模式，避免全文/分段切换时残留旧 DOM。
                restoreFullTranslationTextNodes();
                if (!isVisible) {
                    hideSegmentedTranslations();
                    schedule();
                    return;
                }

                if (mode === 'full') {
                    hideSegmentedTranslations();
                    var fullNodes = window.starcatReadmeFullTextNodes || {};
                    for (var fullIndex = 0; fullIndex < translations.length; fullIndex += 1) {
                        var fullItem = translations[fullIndex];
                        var entry = fullNodes[fullItem.id];
                        if (!entry || !entry.node) { continue; }

                        // AI 只翻译 trim 后的正文；原节点首尾空白必须保留，否则 inline
                        // element 之间会粘连（例如 "with <a>React</a> and"）。
                        var original = entry.original || '';
                        var leading = (original.match(/^\\s*/) || [''])[0];
                        var trailing = (original.match(/\\s*$/) || [''])[0];
                        var nextValue = leading + fullItem.translation.trim() + trailing;
                        var wrapper = ensureFullTranslationWrapper(entry);
                        playFullCrossfade(wrapper, fullItem.id, !!animate);
                        entry.node.nodeValue = nextValue;
                    }
                    schedule();
                    return;
                }

                var expected = new Set();
                for (var index = 0; index < translations.length; index += 1) {
                    var item = translations[index];
                    expected.add(item.id);
                    var source = window.starcatReadmeSegmentElements
                        ? window.starcatReadmeSegmentElements[item.id]
                        : null;
                    if (!source) { continue; }

                    var translated = source.querySelector(':scope > .starcat-readme-translation');
                    if (!translated) {
                        translated = document.createElement('span');
                        translated.className = 'starcat-readme-translation';
                        translated.setAttribute('aria-label', 'Translation');
                        source.appendChild(translated);
                    }
                    translated.textContent = item.translation;
                    translated.hidden = !isVisible;
                    playSegmentedEntrance(translated, item.id, !!animate);
                }

                var existing = document.querySelectorAll('.starcat-readme-translation');
                for (var existingIndex = 0; existingIndex < existing.length; existingIndex += 1) {
                    var node = existing[existingIndex];
                    var parentID = node.parentElement
                        ? (node.parentElement.dataset.starcatTranslationId || '')
                        : '';
                    if (!expected.has(parentID)) {
                        node.remove();
                    } else {
                        node.hidden = !isVisible;
                    }
                }
                schedule();
            };

            function schedule() {
                if (window.starcatImagePreviewRequest) { return; }
                if (ticking) { return; }
                ticking = true;
                window.requestAnimationFrame(report);
            }

            function scheduleAfterScroll() {
                schedule();
            }

            window.addEventListener('scroll', scheduleAfterScroll, { passive: true });
            window.addEventListener('resize', function() {
                schedule();
                if (!previewState || !previewState.ready) { return; }
                if (previewState.fitted) { fitPreview(); } else { renderPreviewTransform(previewState); }
            }, { passive: true });
            window.addEventListener('keydown', function(event) {
                if (!previewState) { return; }
                if (event.key === 'Escape' || event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
                    event.preventDefault();
                    event.stopPropagation();
                    if (event.key === 'Escape') { closeImagePreview(); }
                    else { showPreviewImage(previewState.index + (event.key === 'ArrowLeft' ? -1 : 1)); }
                } else if (event.key === 'Tab') {
                    var buttons = Array.from(previewOverlay.querySelectorAll('button:not(:disabled)'));
                    var first = buttons[0];
                    var last = buttons[buttons.length - 1];
                    var active = document.activeElement;
                    if (active === previewOverlay || active === (event.shiftKey ? first : last)) {
                        event.preventDefault();
                        (event.shiftKey ? last : first).focus();
                    }
                }
            }, true);
            // 窗口级浏览器只复用图片交互，不执行正文滚动、翻译与 Mermaid 桥接。
            if (window.starcatImagePreviewRequest) {
                openImagePreview(window.starcatImagePreviewRequest);
                return;
            }
            window.addEventListener('load', report);
            enhanceImages();
            enhanceVideos();
            // 翻译源不再无条件提取：由 Swift 侧 translationMode 非 nil 时按需调用
            // starcatRequestReadmeTranslationSource，无消费者时页面零提取开销。
            requestMermaidRendering();
            setTimeout(report, 0);
        })();
        """
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            // 原本不加载附件的本机 Skill 不启用图片预览或 Mermaid 附件桥接。
            if lastLoadedKey?.resourcePolicy == .localTextOnly,
               [ReadmeWebViewConstants.imagePreviewMessageName, ReadmeWebViewConstants.mermaidRequestMessageName].contains(message.name) {
                return
            }
            if message.name == ReadmeWebViewConstants.imagePreviewMessageName {
                guard message.frameInfo.isMainFrame,
                      let payload = message.body as? [String: Any],
                      let token = payload["token"] as? String,
                      let request = imagePreviewRequest(from: payload) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.imagePreviewDocumentToken == token,
                          let webView = self.webView,
                          let contentView = webView.window?.contentView else { return }
                    self.imagePreviewController?.dismiss(animated: false)
                    let controller = ReadmeImagePreviewController(
                        request: request,
                        accountID: self.accountID,
                        isDark: self.lastLoadedKey?.isDark ?? false,
                        interfaceScale: self.lastLoadedKey?.interfaceScale ?? .standard,
                        reduceMotion: self.translationReduceMotion
                    )
                    controller.onDismiss = { [weak self, weak controller] in
                        Task { @MainActor [weak self, weak controller] in
                            guard let self, let controller,
                                  self.imagePreviewController === controller else { return }
                            self.imagePreviewController = nil
                            self.onImagePreviewVisibilityChange(false)
                        }
                    }
                    self.imagePreviewController = controller
                    controller.present(over: contentView, restoringFocusTo: webView)
                    self.onImagePreviewVisibilityChange(true)
                }
                return
            }
            if message.name == ReadmeWebViewConstants.documentReadyMessageName {
                guard message.frameInfo.isMainFrame,
                      let token = message.body as? String,
                      token == documentReadyToken,
                      let documentID = lastLoadedKey?.documentID else { return }
                // 避开 WebKit 回调栈触发 SwiftUI 更新；执行前再次验令牌，防止排队期间已经切仓。
                Task { @MainActor [weak self] in
                    guard let self, self.documentReadyToken == token else { return }
                    self.documentReadyToken = nil
                    self.diagnosticOperation?.event(phase: "bodyReady")
                    self.lastAppliedTranslationRevision = nil
                    self.applyTranslationRenderStateIfNeeded()
                    self.lastAppliedStarHistoryRevision = nil
                    self.applyStarHistoryRenderStateIfNeeded()
                    self.onImagePreviewVisibilityChange(false)
                    self.onDocumentReady(documentID)
                    // 正文就绪后增强脚本一定已注入；这里是提取请求最可靠的兜底触发点。
                    self.requestTranslationExtraction()
                }
                return
            }

            if message.name == ReadmeWebViewConstants.mermaidRequestMessageName {
                guard let payload = message.body as? [String: Any],
                      let count = payload["count"] as? NSNumber
                else { return }
                loadMermaidRuntimeIfNeeded(sectionCount: count.intValue)
                return
            }

            if message.name == ReadmeWebViewConstants.translationSourceMessageName {
                // 按需请求制的验收门：导航令牌（复用图片浮层的存活期令牌）+ 当前请求
                // 序号 + 当前消费者模式三者都对上才接受。主题重载可能沿用 documentID，
                // 模式切换也可能发生在同一导航内，所以三个身份缺一不可。
                guard message.frameInfo.isMainFrame,
                      let payload = message.body as? [String: Any],
                      let token = payload["token"] as? String,
                      let requestID = (payload["request"] as? NSNumber)?.intValue,
                      let modeRaw = payload["mode"] as? String,
                      let mode = ReadmeTranslationMode(rawValue: modeRaw),
                      token == imagePreviewDocumentToken,
                      requestID == translationRequestID,
                      mode == translationConsumerMode
                else { return }

                let idPrefix: String
                let limit: Int
                switch mode {
                case .segmented:
                    idPrefix = "starcat-readme-segment-"
                    limit = 2_000
                case .full:
                    idPrefix = "starcat-readme-text-"
                    limit = 8_000
                }
                let items = (payload["items"] as? [[String: Any]] ?? []).prefix(limit).compactMap {
                    item -> ReadmeSourceSegment? in
                    guard let id = item["id"] as? String,
                          let text = item["text"] as? String,
                          id.hasPrefix(idPrefix),
                          !text.isEmpty,
                          // JS 已按字素上限拦截；这里兜底 Segmenter 不可用时的 UTF-16 路径。
                          text.count <= 20_000
                    else { return nil }
                    return ReadmeSourceSegment(id: id, text: text)
                }
                // 快照只填当前模式：无消费者的另一侧保持空，调用方不会误读旧数据。
                let snapshot = mode == .segmented
                    ? ReadmeTranslationSourceSnapshot(segmented: items, full: [])
                    : ReadmeTranslationSourceSnapshot(segmented: [], full: items)
                hasCurrentModeTargets = true
                let capturedRequestID = translationRequestID
                let capturedMode = translationConsumerMode
                Task { @MainActor [weak self] in
                    // 消息验证与主线程交付之间可能已切模式或导航；迟到的提取结果
                    // 不得覆盖当前快照，也不得触发当前文档的译文回放。
                    guard let self,
                          capturedRequestID == self.translationRequestID,
                          capturedMode == self.translationConsumerMode else { return }
                    self.onTranslationSourceChange(snapshot)
                    self.applyTranslationRenderStateIfNeeded()
                }
                return
            }

            guard message.name == ReadmeWebViewConstants.scrollMessageName,
                  let payload = message.body as? [String: Any],
                  let yValue = payload["y"] as? NSNumber
            else { return }
            do {
                let scrollHeight = (payload["scrollHeight"] as? NSNumber).map { CGFloat(truncating: $0) }
                let clientHeight = (payload["clientHeight"] as? NSNumber).map { CGFloat(truncating: $0) }
                let overflow: CGFloat?
                if let scrollHeight, let clientHeight {
                    overflow = max(0, scrollHeight - clientHeight)
                } else {
                    overflow = nil
                }
                let report = RepoDetailScrollReport(
                    offsetY: CGFloat(truncating: yValue),
                    scrollOverflow: overflow
                )
                if (payload["isNearBottom"] as? NSNumber)?.boolValue == true,
                   !didReportApproachingBottom {
                    didReportApproachingBottom = true
                    // 首帧预加载未启动或被取消时仍可兜底；Coordinator 每份文档只上报一次。
                    Task { @MainActor in
                        self.onApproachingBottom()
                    }
                }
                // 避免在 WebKit 回调栈内同步触发 SwiftUI 重排，干扰 loadHTMLString 首帧。
                Task { @MainActor in
                    self.onScrollReportChange(report)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let diagnostic = diagnosticOperation
            diagnostic?.event(phase: "navigationFinished")
            // 只读取布局计数；回调显式携带本次文档操作，不能继承之后新文档的身份。
            webView.evaluateJavaScript("({elements: document.body ? document.body.children.length : 0, height: document.body ? document.body.scrollHeight : 0})") { value, error in
                if let error { diagnostic?.finish(.failed, error: error); return }
                let values = value as? [String: Any]
                let elements = (values?["elements"] as? NSNumber)?.intValue ?? 0
                diagnostic?.event(phase: "layoutObserved", fields: [
                    "elementCount": .integer(elements),
                    "height": .integer((values?["height"] as? NSNumber)?.intValue ?? 0)
                ])
                diagnostic?.finish(elements > 0 ? .succeeded : .partial)
            }
            PerformanceTracer.shared.mark(.readmeWebViewNavigationFinished)
            // 正文就绪时已应用增强状态；这里只补尚未成功的 revision，避免慢媒体结束后重播入场。
            applyTranslationRenderStateIfNeeded()
            applyStarHistoryRenderStateIfNeeded()
            // 整页完成可能等待慢媒体，仅作诊断和增强状态补应用；正文已由 document-end 独立交接。
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            // 1. 用户点链接 → 同仓 Markdown 按偏好交给调用方，其余转系统浏览器
            //
            // 历史 bug：之前默认策略是 `.cancel`，导致 `loadHTMLString(_, baseURL: repo.htmlUrl)`
            // 触发的主框架首次导航（url == baseURL，navigationType == .other）也被 cancel，
            // WebView 直接白屏。修复后改为「除 linkActivated 外有条件允许」。
            if navigationAction.navigationType == .linkActivated {
                if allowsSameDocumentAnchors, ReadmeWebView.isSameDocumentAnchor(url, currentURL: webView.url) {
                    decisionHandler(.allow)
                    return
                }
                guard lastLoadedKey?.resourcePolicy.allowsUserLink(url) != false else {
                    decisionHandler(.cancel)
                    return
                }
                if openRepositoryMarkdownIfNeeded(
                    url: url,
                    modifierFlags: navigationAction.modifierFlags
                ) {
                    decisionHandler(.cancel)
                    return
                }
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }

            // 2. 主框架导航管控
            //
            // 现象：`loadHTMLString(_, baseURL: repo.htmlUrl)` 会把 WebView 的 URL 字段
            // 设为 baseURL（=repo 的 GitHub 页面）。用户在 WebView 上右键 → 重新加载
            // 会触发 `webView.reload()` → 发起对 baseURL 的真实网络请求，整个 GitHub
            // 仓库页面被拉进 README 区域。
            //
            // 修复：只放行 expectsInitialLoad 标记的那一次（loadHTMLString 触发），
            // 后续所有主框架导航一律 cancel。"真正的刷新" 由底栏"刷新"按钮调
            // `ReadmeViewModel.reload()` 走 ETag 缓存路径，由 SwiftUI 重建 view
            // 时再走一遍 loadHTMLString。
            //
            // about: scheme（about:blank 等 WebView 初始化噪音）无条件放行，
            // 不消耗 expectsInitialLoad 标志。
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
            if isMainFrame {
                if url.scheme == "about" {
                    decisionHandler(.allow)
                    return
                }
                if expectsInitialLoad {
                    expectsInitialLoad = false
                    decisionHandler(.allow)
                    return
                }
                AppLog.ui.debug("ReadmeWebView blocked main-frame navigation: \(url.absoluteString, privacy: .public) type=\(String(describing: navigationAction.navigationType), privacy: .public)")
                decisionHandler(.cancel)
                return
            }

            // 3. 非主框架（iframe 等）：放行
            decisionHandler(.allow)
        }

        /// 选择应用内打开且不是 ⌘-点击时，把同仓 Markdown 交给阅读区路由。
        ///
        /// ⌘-点击故意保留浏览器逃生口，避免偶发误拦。开关关闭时本方法直接 false，
        /// 行为与改之前完全一致。
        private func openRepositoryMarkdownIfNeeded(
            url: URL,
            modifierFlags: NSEvent.ModifierFlags
        ) -> Bool {
            guard openRepositoryMarkdownInApp else { return false }
            guard !modifierFlags.contains(.command) else { return false }
            guard let owner = markdownLinkRepositoryOwner,
                  let repo = markdownLinkRepositoryName,
                  let onOpen = onOpenRepositoryMarkdown
            else { return false }
            guard let target = RepositoryMarkdownLink.classify(url, owner: owner, repo: repo) else {
                return false
            }
            onOpen(target)
            return true
        }

        /// 文档切换后仍可能收到旧 DOM 的点击；必须先核对当前导航令牌再解码图片列表。
        func imagePreviewRequest(from messageBody: Any) -> ReadmeImagePreviewRequest? {
            guard let payload = messageBody as? [String: Any],
                  let token = payload["token"] as? String,
                  token == imagePreviewDocumentToken else { return nil }
            return ReadmeImagePreviewRequest(messageBody: payload)
        }

        // 渲染失败日志，方便后续排查（沙箱、CSS、HTML 片段异常都会落在这里）
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            diagnosticOperation?.finish(.failed, error: error, impact: .blocked, summary: .readmeUnavailable)
            AppLog.ui.error("ReadmeWebView didFail: \(error.localizedDescription, privacy: .public)")
            reportDocumentFailure(navigation, error: error)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            diagnosticOperation?.finish(.failed, error: error, impact: .blocked, summary: .readmeUnavailable)
            AppLog.ui.error("ReadmeWebView didFailProvisional: \(error.localizedDescription, privacy: .public)")
            reportDocumentFailure(navigation, error: error)
        }

        /// 切换文档会取消旧导航，该取消不能把当前文档误报成加载失败。
        private func reportDocumentFailure(_ navigation: WKNavigation?, error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled,
                  navigation === documentNavigation, let documentID = lastLoadedKey?.documentID else { return }
            documentReadyToken = nil
            imagePreviewController?.dismiss(animated: false)
            onDocumentFailed(documentID)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            imagePreviewController?.dismiss(animated: false)
            guard webView.window != nil else { return }
            let diagnostic = DiagnosticOperation(category: "readme", name: "contentProcessTerminated")
            diagnostic.finish(.failed, impact: .blocked, summary: .readmeUnavailable)
            if let documentID = lastLoadedKey?.documentID { onDocumentFailed(documentID) }
        }
    }
}

private enum ReadmeWebViewConstants {
    static let imagePreviewMessageName = ReadmeImagePreviewController.messageName
    static let documentReadyMessageName = "readmeDocumentReady"
    static let scrollMessageName = "readmeScroll"
    static let translationSourceMessageName = "readmeTranslationSource"
    static let mermaidRequestMessageName = "readmeMermaidRequest"
    static let maximumMermaidSectionCount = 100
    static let maximumMermaidSourceLength = 50_000
}

/// GitHub 的 Mermaid enrichment HTML 默认等待 Viewscreen iframe 回填；Starcat 不加载
/// GitHub 页面脚本，因此在原位置提供本地加载态、沙箱 iframe 与失败时 raw code 回退样式。
private enum ReadmeMermaidDOM {
    static let css = """
    .markdown-body section[data-type="mermaid"] {
        min-width: 0;
        margin: 0 0 16px;
    }
    .markdown-body section[data-type="mermaid"] .render-plaintext-hidden {
        display: none;
    }
    .markdown-body section[data-type="mermaid"][data-starcat-mermaid-state="failed"]
        .render-plaintext-hidden {
        display: block;
    }
    .markdown-body .js-render-enrichment-loader {
        display: flex;
        align-items: center;
        gap: 8px;
        min-height: 36px;
        color: var(--muted);
    }
    .markdown-body .js-render-enrichment-loader[hidden] {
        display: none;
    }
    .markdown-body .js-render-enrichment-loader .octospinner {
        width: 20px;
        height: 20px;
        color: var(--muted);
    }
    .markdown-body .js-render-enrichment-loader .anim-rotate {
        animation: starcat-mermaid-spin 1s linear infinite;
    }
    .markdown-body .sr-only {
        position: absolute;
        width: 1px;
        height: 1px;
        padding: 0;
        margin: -1px;
        overflow: hidden;
        clip: rect(0, 0, 0, 0);
        white-space: nowrap;
        border: 0;
    }
    .markdown-body .starcat-mermaid-rendered {
        width: 100%;
        max-width: 100%;
        overflow-x: auto;
    }
    .markdown-body .starcat-mermaid-rendered iframe {
        display: block;
        width: 100%;
        max-width: 100%;
        border: 0;
        background: transparent;
    }
    .markdown-body .starcat-mermaid-error {
        margin-top: 8px;
        color: var(--muted);
        font-size: 0.88em;
    }
    @keyframes starcat-mermaid-spin {
        to { transform: rotate(360deg); }
    }
    @media (prefers-reduced-motion: reduce) {
        .markdown-body .js-render-enrichment-loader .anim-rotate {
            animation: none;
        }
    }
    """
}

/// 双语译文只作为原文块的次级说明，不改变原 README 的字号层级和链接结构。
private enum ReadmeTranslationDOM {
    static let css = """
    .starcat-readme-translation {
        display: block;
        margin: 0.42em 0 0.18em;
        padding: 0.28em 0 0.28em 0.72em;
        border-left: 2px solid color-mix(in srgb, var(--color-accent-fg) 45%, transparent);
        color: var(--fgColor-muted, #656d76);
        font-size: 0.92em;
        font-weight: 400;
        line-height: 1.58;
        white-space: pre-wrap;
    }
    .dark .starcat-readme-translation {
        color: var(--fgColor-muted, #8b949e);
    }
    .starcat-readme-translation[hidden] {
        display: none;
    }
    /* 只动画合成属性；不能动画高度、间距或字号，否则翻译批次会反复触发布局。 */
    .starcat-readme-translation {
        transition: opacity 180ms ease-out, transform 180ms ease-out;
    }
    /* 分段：新译文轻微淡入并上移 3px。同一段再次显示不重播。 */
    .starcat-readme-translation.is-entering {
        opacity: 0;
        transform: translateY(3px);
    }
    /* 全文：文本替换时只降低透明度，不移动正文，避免视觉晃动和布局动画。 */
    .starcat-readme-full-target {
        transition: opacity 160ms ease-out;
    }
    .starcat-readme-full-target.is-crossfading {
        opacity: 0.58;
    }
    @media (prefers-reduced-motion: reduce) {
        .starcat-readme-translation.is-entering,
        .starcat-readme-full-target.is-crossfading {
            transition: none;
        }
    }
    """
}

private struct ReadmeFindBar: View {
    @Binding var query: String
    var hasMatch: Bool?
    var isFindFieldFocused: FocusState<Bool>.Binding
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("readme.find.placeholder", text: $query)
                .textFieldStyle(.plain)
                .focused(isFindFieldFocused)
                .onSubmit(onNext)
            if let hasMatch, !query.isEmpty, !hasMatch {
                Text("readme.find.noMatch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            findStepButton(
                systemImage: "chevron.up",
                helpKey: "readme.find.previous",
                action: onPrevious
            )
            findStepButton(
                systemImage: "chevron.down",
                helpKey: "readme.find.next",
                action: onNext
            )
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("readme.find.close")
            .accessibilityLabel(Text("readme.find.close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // 不能顶满详情栏铺一条矩形：宿主顶部是圆角，材质会跟着切圆，底边却仍是直角。
        // 四角同一套 continuous 圆角，并与字号浮窗留白对齐。
        .starcatInteractiveGlassSurface(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.09), radius: 8, x: 0, y: 4)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .onExitCommand(perform: onClose)
        .onAppear {
            isFindFieldFocused.wrappedValue = true
        }
    }

    private func findStepButton(
        systemImage: String,
        helpKey: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(query.isEmpty ? Color.secondary.opacity(0.38) : Color.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(query.isEmpty)
        .help(helpKey)
        .accessibilityLabel(Text(helpKey))
    }
}

private struct ReadmeFloatingToolbar: View {
    let fontSizeAdjustment: Int
    let isExpanded: Bool
    let toggleExpanded: () -> Void
    let decreaseFontSize: () -> Void
    let resetFontSize: () -> Void
    let increaseFontSize: () -> Void

    /// 「在新窗口打开 README」回调。nil 时隐藏该按钮（独立窗口不提供此操作）。
    let openInNewWindow: (() -> Void)?

    /// 「导出 README Markdown」回调。nil 时隐藏该按钮。
    let onExportMarkdown: (() -> Void)?

    @Environment(\.starcatReduceMotion) private var reduceMotion

    /// 鼠标是否悬停在浮窗上。
    ///
    /// dong4j 2026-07-04：浮窗默认占用 README 阅读区右下角，长期 100% 不透明会与正文抢戏。
    /// 在「hover / 展开 / 用户已调整过字号」三种状态下保持 100%，其余降到 45%，
    /// 既不抢阅读视线，也保证在意这个工具的用户能稳定看到反馈。
    @State private var isHovering = false
    @State private var bounceToken = 0

    private var canDecrease: Bool {
        fontSizeAdjustment > AppSettings.readmeFontSizeAdjustmentRange.lowerBound
    }

    private var canIncrease: Bool {
        fontSizeAdjustment < AppSettings.readmeFontSizeAdjustmentRange.upperBound
    }

    private var isIdle: Bool {
        !isHovering && !isExpanded && fontSizeAdjustment == 0
    }

    var body: some View {
        VStack(spacing: 5) {
            if isExpanded {
                toolbarButton(
                    systemImage: "textformat.size.smaller",
                    helpKey: "readme.toolbar.fontSmaller",
                    isDisabled: !canDecrease,
                    action: decreaseFontSize
                )
                toolbarButton(
                    systemImage: "textformat.size",
                    helpKey: "readme.toolbar.fontReset",
                    isDisabled: fontSizeAdjustment == 0,
                    action: resetFontSize
                )
                toolbarButton(
                    systemImage: "textformat.size.larger",
                    helpKey: "readme.toolbar.fontLarger",
                    isDisabled: !canIncrease,
                    action: increaseFontSize
                )
                Divider()
                    .frame(width: 16)
                    .padding(.vertical, 1)
                    .transition(.opacity)
                if let onExportMarkdown {
                    toolbarButton(
                        systemImage: "arrow.down.doc",
                        helpKey: "readme.toolbar.exportMarkdown",
                        isDisabled: false,
                        assetImage: "markdown",
                        action: onExportMarkdown
                    )
                    Divider()
                        .frame(width: 16)
                        .padding(.vertical, 1)
                        .transition(.opacity)
                }
                if let openInNewWindow {
                    toolbarButton(
                        systemImage: "rectangle.on.rectangle",
                        helpKey: "readme.toolbar.openInNewWindow",
                        isDisabled: false,
                        action: openInNewWindow
                    )
                    Divider()
                        .frame(width: 16)
                        .padding(.vertical, 1)
                        .transition(.opacity)
                }
            }
            Button {
                if !reduceMotion { bounceToken &+= 1 }
                toggleExpanded()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .symbolEffect(.bounce, value: bounceToken)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isExpanded || fontSizeAdjustment != 0 ? Color.accentColor.opacity(0.12) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("readme.toolbar.fontMenu")
            .accessibilityLabel(Text("readme.toolbar.fontMenu"))
        }
        // 收起时与回顶、安装入口同为 30pt；展开仅为附加工具保留内边距。
        .padding(isExpanded ? 4 : 0)
        .starcatInteractiveGlassSurface(.thinMaterial, in: RoundedRectangle(cornerRadius: isExpanded ? 12 : 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: isExpanded ? 12 : 10, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.09), radius: 8, x: 0, y: 4)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isExpanded)
        // idle 变淡：避免常驻浮窗与 README 正文抢视线；hover / 展开 / 已调过字号 时保持不淡。
        .opacity(isIdle ? 0.45 : 1.0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isHovering)
        .onHover { isHovering = $0 }
    }

    private func toolbarButton(
        systemImage: String,
        helpKey: LocalizedStringKey,
        isDisabled: Bool,
        assetImage: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            if let assetImage {
                Image(assetImage)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(isDisabled ? Color.secondary.opacity(0.38) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isDisabled ? Color.secondary.opacity(0.38) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(isDisabled)
        .help(helpKey)
        .accessibilityLabel(Text(helpKey))
    }
}

private struct ReadmeBackToTopButton: View {
    let action: () -> Void

    @Environment(\.starcatReduceMotion) private var reduceMotion

    /// 右下角浮动按钮常驻在阅读区，默认弱化；只有鼠标指向时才完整显示，避免压住 README 正文。
    @State private var isHovering = false
    @State private var bounceToken = 0

    var body: some View {
        Button {
            if !reduceMotion { bounceToken &+= 1 }
            action()
        } label: {
            Image(systemName: "arrow.up.circle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 30, height: 30)
                .starcatInteractiveGlassSurface(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.16), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .symbolEffect(.bounce, value: bounceToken)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("readme.toolbar.backToTop")
        .accessibilityLabel(Text("readme.toolbar.backToTop"))
        .shadow(color: Color.black.opacity(0.09), radius: 8, x: 0, y: 4)
        .opacity(isHovering ? 1.0 : 0.45)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isHovering)
        .onHover { isHovering = $0 }
    }
}

private extension NSView {
    /// 在 WebKit 这类内部视图层级里查找标准 AppKit 子视图。
    ///
    /// 只按公开类型递归，不匹配私有 class name；这样即使 WebKit 内部层级微调，
    /// 找不到时也只是保持系统默认滚动条，不会影响 README 正文渲染。
    func firstDescendant<ViewType: NSView>(ofType type: ViewType.Type) -> ViewType? {
        for subview in subviews {
            if let match = subview as? ViewType {
                return match
            }
            if let match = subview.firstDescendant(ofType: type) {
                return match
            }
        }
        return nil
    }
}

/// README 页内查找请求。generation 变化才真正执行，避免 SwiftUI 每帧重复 find。
struct ReadmeFindRequest: Equatable {
    var query = ""
    var generation: UInt64 = 0
    var backwards = false
}

/// 缓存键：轻量文档身份 + base URL + 主题，用于判断是否需要重新 loadHTMLString。
///
/// 字号调整不在此键中：字号变化时通过 JS 动态更新 CSS 变量 `--readme-body-font-size`，
/// 避免 `loadHTMLString` 重载触发 scroll 事件导致字号面板意外关闭。
struct ReadmeKey: Equatable {
    let documentID: String
    let baseURL: URL?
    let isDark: Bool
    let interfaceScale: InterfaceScale
    var resourcePolicy: ReadmeResourcePolicy = .repository
}

// MARK: - GFM CSS

/// 内嵌 GFM 主题 CSS（精简版）。
///
/// 设计：
/// - 完全离线（不引用任何 CDN）
/// - 同时定义亮/暗变量，通过 body.dark 切换
/// - 与 GitHub 渲染好的 HTML 类名对齐（.markdown-body / .highlight / .anchor 等）
/// - 字体大小、行距与 GitHub 网页保持相近，方便用户上下文切换
/// - 暗色 `--code-bg` / `--border` 用半透明白相对系统窗底抬升，不用 GitHub 画布色
enum ReadmeCSS {
    static let full: String = """
    :root {
        --bg: #ffffff;
        --fg: #1f2328;
        --muted: #59636e;
        --link: #0969da;
        --border: #d0d7de;
        --code-bg: #f6f8fa;
        --blockquote-fg: #59636e;
        --blockquote-border: #d0d7de;
        --image-preview-bg: rgba(246, 248, 250, 0.86);
        --image-preview-shadow: rgba(31, 35, 40, 0.24);
        /* 浅色宿主上用灰色扫光拉开明暗差，避免白色高光融入页面背景。 */
        --image-loading-bg: rgba(31, 35, 40, 0.10);
        --image-loading-highlight: rgba(31, 35, 40, 0.08);
    }
    body.dark {
        --bg: #0d1117;
        --fg: #e6edf3;
        --muted: #8b949e;
        --link: #4493f8;
        /* 相对透明页透出的系统窗底抬升，跟随真实底色（含 Sequoia 偏紫灰），避免 GitHub #161b22 沉成黑坑 */
        --border: rgba(255, 255, 255, 0.14);
        --code-bg: rgba(255, 255, 255, 0.08);
        --blockquote-fg: #8b949e;
        --blockquote-border: rgba(255, 255, 255, 0.14);
        --image-preview-bg: rgba(13, 17, 23, 0.88);
        --image-preview-shadow: rgba(0, 0, 0, 0.42);
        --image-loading-bg: rgba(255, 255, 255, 0.08);
        --image-loading-highlight: rgba(255, 255, 255, 0.09);
    }
    /*
     * 背景刻意设为 transparent：
     * 配合 WKWebView 的 `drawsBackground = false`（见 ReadmeWebView.makeNSView），
     * 让 SwiftUI 宿主（详情页系统暗灰 `NSColor.windowBackgroundColor`）的底色透上来，
     * 避免 README 区与上方元信息卡片之间出现色差（GitHub `#0d1117` ↔ macOS 系统暗灰）。
     * 亮色下系统底色 ≈ 纯白，效果也一致。
     * `--bg` 变量保留给后续可能用到的局部组件，不在此处画背景。
     * 代码块 / 表格线用 `--code-bg` / `--border`；暗色是半透明白，叠在这层透明底上才会相对窗底抬升。
     */
    html, body {
        margin: 0;
        padding: 0;
        background: transparent;
        color: var(--fg);
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "Helvetica Neue", Arial, sans-serif;
        font-size: var(--readme-body-font-size, 16px);
        line-height: var(--readme-line-height, 1.62);
        -webkit-text-size-adjust: 100%;
        -webkit-font-smoothing: antialiased;
    }
    article.markdown-body, .markdown-body {
        max-width: 100%;
        padding: 16px 24px 64px 24px;
        word-wrap: break-word;
    }
    /* 标题 */
    .markdown-body h1,
    .markdown-body h2,
    .markdown-body h3,
    .markdown-body h4,
    .markdown-body h5,
    .markdown-body h6 {
        margin-top: 24px;
        margin-bottom: 16px;
        font-weight: 600;
        line-height: 1.25;
    }
    .markdown-body h1 { font-size: \(MarkdownTypography.Heading.h1.ratio)em; border-bottom: 1px solid var(--border); padding-bottom: 0.3em; }
    .markdown-body h2 { font-size: \(MarkdownTypography.Heading.h2.ratio)em; border-bottom: 1px solid var(--border); padding-bottom: 0.3em; }
    .markdown-body h3 { font-size: \(MarkdownTypography.Heading.h3.ratio)em; }
    .markdown-body h4 { font-size: \(MarkdownTypography.Heading.h4.ratio)em; }
    .markdown-body h5 { font-size: \(MarkdownTypography.Heading.h5.ratio)em; }
    .markdown-body h6 { font-size: \(MarkdownTypography.Heading.h6.ratio)em; color: var(--muted); }
    /* 段落 / 列表 */
    .markdown-body p,
    .markdown-body ul,
    .markdown-body ol,
    .markdown-body blockquote,
    .markdown-body table,
    .markdown-body pre {
        margin-top: 0;
        margin-bottom: 16px;
    }
    .markdown-body ul, .markdown-body ol { padding-left: 2em; }
    /* 链接 */
    .markdown-body a { color: var(--link); text-decoration: none; }
    .markdown-body a:hover { text-decoration: underline; }
    /* anchor 链接（GitHub 在标题前生成的不可见 anchor） */
    .markdown-body .anchor { display: none; }
    /* 代码 */
    .markdown-body code, .markdown-body tt {
        padding: 0.2em 0.4em;
        margin: 0;
        font-size: \(MarkdownTypography.inlineCodeRatio * 100)%;
        background: var(--code-bg);
        border-radius: 6px;
        font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, monospace;
    }
    .markdown-body pre {
        padding: 12px 16px;
        overflow: auto;
        background: var(--code-bg);
        border-radius: 6px;
        line-height: 1.45;
    }
    /* GitHub 带语言 fence 会包一层 .highlight；底色只画在外层，避免暗色 rgba 叠两次变黑 */
    .markdown-body .highlight {
        background: var(--code-bg);
        border-radius: 6px;
        overflow: auto;
    }
    .markdown-body .highlight pre {
        background: transparent;
        margin-bottom: 0;
    }
    .markdown-body pre code {
        padding: 0;
        background: transparent;
        border-radius: 0;
        font-size: \(MarkdownTypography.codeBlockRatio * 100)%;
    }
    /* 引用 */
    .markdown-body blockquote {
        padding: 0 1em;
        color: var(--blockquote-fg);
        border-left: 0.25em solid var(--blockquote-border);
    }
    /* 表格 */
    .markdown-body table {
        border-collapse: collapse;
        display: block;
        overflow: auto;
    }
    .markdown-body table th, .markdown-body table td {
        padding: 6px 13px;
        border: 1px solid var(--border);
    }
    .markdown-body table tr:nth-child(2n) { background: var(--code-bg); }
    /* 图片 */
    .markdown-body img {
        max-width: 100%;
        background: transparent;
        border-radius: 4px;
        opacity: 1;
        transition: opacity 180ms ease, filter 180ms ease, transform 180ms ease;
    }
    /* markdown-body 已挂在 body 本身；正文 article 是稳定边界，不能依赖 GitHub
       再包一层同名 class。预览层直接挂 body，必须排除在正文加载状态之外。 */
    body.readme-js-ready > article img[data-readme-zoomable="true"] {
        cursor: zoom-in;
    }
    body.readme-js-ready > article img:not(.readme-image-loaded) {
        opacity: 0;
        filter: blur(6px);
        transform: translateY(2px);
    }
    body.readme-js-ready > article img.readme-image-loaded {
        opacity: 1;
        filter: blur(0);
        transform: translateY(0);
    }
    /* 加载态必须覆盖旧渐显的 opacity:0，否则背景占位也会一起隐形。
       背景不遮挡 WebKit 已解码的渐进内容，load / error 后由脚本撤掉。 */
    body.readme-js-ready > article img.readme-image-loading {
        opacity: 1;
        filter: none;
        transform: none;
        background-color: var(--image-loading-bg);
        background-image: linear-gradient(100deg, transparent 30%, var(--image-loading-highlight) 50%, transparent 70%);
        background-size: 240% 100%;
        animation: readme-image-loading 1.6s ease-in-out infinite;
        transition: none;
    }
    .markdown-body img.readme-image-loading-height { min-height: 120px; }
    .markdown-body img.readme-image-loading-width { width: min(100%, 320px); }
    @keyframes readme-image-loading {
        from { background-position: 100% 0; }
        to { background-position: -100% 0; }
    }
    /* 失败图片必须与"未标记"区分：未标记=等待渐显，失败=立即显示（WebKit 会
       退化渲染 alt 文案），否则加载失败表现为整张图凭空消失。放在 loaded 规则
       之后，与 :not(.readme-image-loaded) 隐藏规则同特异性时由源顺序取胜。 */
    body.readme-js-ready > article img.readme-image-failed {
        opacity: 1;
        filter: none;
        transform: none;
    }
    /* 视频使用 WebKit 原生 controls；这里只约束正文布局，不自绘播放器。 */
    .markdown-body video {
        display: block;
        width: auto;
        max-width: 100%;
        height: auto;
        max-height: 640px;
        margin: 0 0 16px;
        background: #000000;
        border-radius: 8px;
        object-fit: contain;
    }
    .readme-image-preview {
        position: fixed;
        inset: 0;
        z-index: 9999;
        display: flex;
        flex-direction: column;
        gap: 12px;
        padding: 44px 12px 16px;
        box-sizing: border-box;
        background: var(--image-preview-bg);
        -webkit-backdrop-filter: blur(10px);
        backdrop-filter: blur(10px);
        opacity: 0;
        font-size: 13px;
        line-height: 1.35;
        transition: opacity 180ms ease;
    }
    .readme-image-preview-open {
        opacity: 1;
    }
    .readme-image-preview:focus {
        outline: none;
    }
    /* 整窗背景模糊与淡入淡出由原生宿主负责，避免 WebKit 内重复动画。 */
    body.readme-image-viewer .readme-image-preview {
        opacity: 1;
        transition: none;
        -webkit-backdrop-filter: none;
        backdrop-filter: none;
    }
    .readme-image-preview-stage {
        position: relative;
        flex: 1;
        min-height: 0;
        width: 100%;
        overflow: hidden;
        touch-action: none;
        user-select: none;
    }
    .readme-image-preview .readme-image-preview-image,
    .readme-image-preview .readme-image-preview-outgoing {
        position: absolute;
        left: 50%;
        top: 50%;
        max-width: none;
        max-height: none;
        margin: 0;
        padding: 0;
        background: transparent;
        border-radius: 4px;
        box-shadow: 0 18px 60px var(--image-preview-shadow);
        /* 缩放与拖动必须即时跟手，不能继承正文图片的 transform 渐显过渡。 */
        transition: none;
    }
    .readme-image-preview-pannable { cursor: grab; }
    .readme-image-preview-dragging { cursor: grabbing; }
    .readme-image-preview-controls,
    .readme-image-preview-group {
        display: flex;
        flex-wrap: wrap;
        align-items: center;
        justify-content: center;
        gap: 6px;
        min-width: 0;
        max-width: 100%;
    }
    .readme-image-preview-controls {
        flex: 0 1 auto;
        max-height: 45%;
        overflow-y: auto;
        gap: 8px 18px;
        padding: 8px;
        border: 1px solid var(--border);
        border-radius: 12px;
        background: var(--bg);
        box-sizing: border-box;
    }
    .readme-image-preview button {
        appearance: none;
        font: inherit;
        color: var(--fg);
        background: transparent;
        border: 0;
        border-radius: 6px;
        min-width: 30px;
        min-height: 30px;
        max-width: 100%;
        padding: 5px 8px;
        cursor: pointer;
        white-space: nowrap;
        transition: background-color 120ms ease;
    }
    .readme-image-preview button:hover:not(:disabled) { background: var(--code-bg); }
    .readme-image-preview button:active:not(:disabled) { background: var(--border); }
    .readme-image-preview button:disabled { color: var(--muted); cursor: default; }
    .readme-image-preview button:focus-visible,
    body > article img[data-readme-zoomable="true"]:focus-visible {
        outline: 2px solid var(--link);
        outline-offset: 2px;
    }
    .readme-image-preview .readme-image-preview-close {
        position: absolute;
        top: 10px;
        right: 12px;
        border-radius: 50%;
        background: color-mix(in srgb, var(--muted) 12%, transparent);
        color: var(--muted);
        font-size: 20px;
        font-weight: 600;
        line-height: 1;
        padding: 0;
        min-width: 26px;
        min-height: 26px;
    }
    .readme-image-preview .readme-image-preview-close:hover:not(:active) {
        background: color-mix(in srgb, var(--muted) 22%, transparent);
    }
    .readme-image-preview-counter,
    .readme-image-preview-zoom {
        min-width: 55px;
        text-align: center;
        font-variant-numeric: tabular-nums;
    }
    .readme-image-preview-status {
        position: absolute;
        z-index: 1;
        inset: 0;
        display: flex;
        align-items: center;
        justify-content: center;
        color: var(--muted);
        padding: 16px;
        text-align: center;
        pointer-events: none;
    }
    .readme-image-preview-status[hidden],
    .readme-image-preview-image[hidden] { display: none; }
    .readme-image-preview-loading {
        border-radius: 8px;
        background: linear-gradient(100deg, transparent 20%, var(--image-loading-highlight) 50%, transparent 80%);
        background-size: 240% 100%;
        animation: readme-image-loading 1.8s ease-in-out infinite;
    }
    /* App 内关动画与系统 Reduce Motion 同等生效；加载态保留文字，取消扫光。 */
    body.readme-reduce-motion .readme-image-preview,
    body.readme-reduce-motion .readme-image-preview button { transition: none; }
    body.readme-reduce-motion .readme-image-preview-loading { animation: none; background-image: none; }
    @media (prefers-reduced-motion: reduce) {
        .readme-image-preview-loading {
            animation: none;
            background-image: none;
        }
        body.readme-js-ready > article img.readme-image-loading {
            animation: none;
            background-image: none;
        }
        .markdown-body img,
        .readme-image-preview button,
        .readme-image-preview {
            transition: none;
        }
    }
    /* 水平线 */
    .markdown-body hr {
        height: 0.25em;
        padding: 0;
        margin: 24px 0;
        background: var(--border);
        border: 0;
    }
    /* 任务列表 */
    .markdown-body .task-list-item { list-style-type: none; }
    .markdown-body .task-list-item input[type=checkbox] {
        margin: 0 0.2em 0.25em -1.4em;
        vertical-align: middle;
    }
    /* GitHub alert（>[!NOTE] 等） */
    .markdown-body .markdown-alert {
        padding: 8px 16px;
        margin-bottom: 16px;
        border-left: 4px solid var(--border);
        background: var(--code-bg);
        border-radius: 4px;
    }
    """

    /// README 文档由 WebKit 渲染，不能直接套 SwiftUI `Font`；这里用 CSS variables
    /// 把 Starcat 的 `InterfaceScale` 注入 GFM 样式，同时保留标题和代码块的 em 层级。
    static func readingVariables(bodyFontSize: CGFloat, lineHeight: CGFloat) -> String {
        """
        :root {
            --readme-body-font-size: \(cssPixels(bodyFontSize));
            --readme-line-height: \(String(format: "%.2f", Double(lineHeight)));
        }
        """
    }

    private static func cssPixels(_ value: CGFloat) -> String {
        String(format: "%.2fpx", Double(value))
    }
}
