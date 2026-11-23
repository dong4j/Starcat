//
//  RepoAIWindowContentView.swift
//  Starcat
//
//  详情页 AI 助手窗口的 SwiftUI 内容（HOM-150）。
//
//  模块职责：
//  - 把"AI 摘要"和"AI 对话"放在同一个浮动窗口里，但状态完全独立：
//    重新生成摘要不会清空对话；发送消息不会丢失摘要。
//  - 单面板模式（HOM-150 dong4j 2026-06-04 15:30 重设计）：
//    任一时刻只创建并展示「摘要」**或**「对话」之一，中间 segmented toggle 切换。
//  - 摘要部分复用既有的 `RepoAIInsightViewModel`（生成 / 缓存 / 标签推荐三段），
//    对话部分由新的 `RepoAIChatViewModel` 承担。
//  - 空态让用户为这一次生成选择代码上下文 / 外部搜索；解析分支、下载 ZIP、生成 XML
//    只在用户发起生成 / 重新生成后执行并展示进度。本次选择不写回全局设置。
//
//  关键约束（HOM-150 累计 4 轮 dong4j 反馈整合）：
//  - **单面板互斥**（dong4j 2026-06-04 15:30）：用 `AIPanelMode` 枚举控制当前激活
//    哪一边，非活动面板不进入视图树；segmented bar 用户可主动切换；初始默认
//    `.summary`（最大化摘要），用户发送任何消息后自动切到 `.chat`（最大化对话）。
//  - **顶部下拉展开摘要**（dong4j 2026-06-04 15:30）：在 `.chat` 模式下，用户把
//    对话滚到顶部后再下拉到 -60pt overscroll → 切回 `.summary`；这是替代旧 32/8pt
//    hysteresis 的新交互——边界更清晰，不再在普通滚动里反复抖动。
//  - 流式生成摘要时摘要内部 ScrollView 必须**实时滚到底部**（ScrollViewReader +
//    底锚 + onChange of streamingSummaryText）。
//  - 复制按钮（摘要 header / 气泡时间戳 / 对话底部"复制全部"）统一走
//    `CopyFeedbackButton`：icon 切 ✓ + 绿色 + tooltip 切「已复制」+ 1.5s 复位。
//  - 对话 ScrollView 与根视图保持透明，背景统一由 AppKit `NSVisualEffectView`
//    提供；AI 气泡无背景，明暗主题切换下视觉一体。
//  - 摘要 "重新生成"/"复制" 按钮放在 header 右上角，与对话区互不抢位。
//  - 错误条采用克制橙色样式；两个 VM 各自的 errorMessage 都留位置。
//
//  历史背景：本视图随 HOM-150 累计 4 轮迭代——
//  v1 内嵌 segmented tab，v2 浮窗 + 三段布局 + 旧 hysteresis 折叠，v3 phase 门控
//  修反馈循环，**v4 (本版)** 完全删掉滚动 hysteresis、改单面板互斥 + top overscroll
//  + segmented toggle bar，把"滚动控制布局"这条不直觉的交互彻底剥离。
//

import AppKit
import SwiftUI

/// AI 助手窗口当前激活的面板（互斥）。
///
/// 设计：单面板互斥而非"两边都能 0~1 范围调节"，因为：
/// 1. 任意时刻用户都有一个明确的关注焦点（看摘要 / 跟 AI 聊）；
/// 2. 互斥设计省掉"两边都折叠看到空白"这种边界状态，UI 状态机更简洁；
/// 3. 与 dong4j 2026-06-04 15:30 的明确要求一致：「打开默认最大化摘要，
///    输入后切对话」。
enum AIPanelMode: String, CaseIterable, Identifiable, Hashable {
    /// 只创建摘要面板。
    case summary
    /// 只创建对话面板。
    case chat

    var id: String { rawValue }

    /// 分段切换器展示文案（与 Trending `TrendingPeriod.displayName` 同模式）。
    var displayName: LocalizedStringKey {
        switch self {
        case .summary: return "ai.assistant.toggle.summary"
        case .chat: return "ai.assistant.toggle.chat"
        }
    }
}

/// AppKit 独立 AI 窗口通过本动作注入具体设置目标；详情页内联浮层则直接走
/// `AppDelegate.openSettingsWindow(target:)`。两条路径最终都由 SwiftUI
/// `openWindow(id:)` 打开同一个设置窗口。
struct AISettingsNavigationAction {
    private let handler: (@MainActor (String) -> Void)?

    init(handler: (@MainActor (String) -> Void)? = nil) {
        self.handler = handler
    }

    var isInjected: Bool { handler != nil }

    @MainActor
    func callAsFunction(_ target: String) {
        handler?(target)
    }
}

private struct AISettingsNavigationActionKey: EnvironmentKey {
    static let defaultValue = AISettingsNavigationAction()
}

extension EnvironmentValues {
    var aiSettingsNavigation: AISettingsNavigationAction {
        get { self[AISettingsNavigationActionKey.self] }
        set { self[AISettingsNavigationActionKey.self] = newValue }
    }
}

struct RepoAIWindowContentView: View {
    @Namespace private var historySelectionSpace

    let repo: Repo
    let autoGenerateSummaryOnOpen: Bool
    let respondsToInlineGenerateRequests: Bool
    let onClose: () -> Void
    let onInlineResizeTapped: (() -> Void)?
    let onOpenDetachedWindow: (() -> Void)?
    let isInlineMaximized: Bool

    init(
        repo: Repo,
        autoGenerateSummaryOnOpen: Bool = false,
        respondsToInlineGenerateRequests: Bool = false,
        onClose: @escaping () -> Void,
        onInlineResizeTapped: (() -> Void)? = nil,
        onOpenDetachedWindow: (() -> Void)? = nil,
        isInlineMaximized: Bool = false
    ) {
        self.repo = repo
        self.autoGenerateSummaryOnOpen = autoGenerateSummaryOnOpen
        self.respondsToInlineGenerateRequests = respondsToInlineGenerateRequests
        self.onClose = onClose
        self.onInlineResizeTapped = onInlineResizeTapped
        self.onOpenDetachedWindow = onOpenDetachedWindow
        self.isInlineMaximized = isInlineMaximized
    }

    @Environment(AppDependencies.self) private var dependencies
    @Environment(HomeViewModel.self) private var homeViewModel
    /// 读取当前登录用户的 GitHub username，供"复制完整对话"导出 Markdown 时
    /// 把角色标头里的 "你" 替换成真实 login（HOM-150 dong4j 2026-06-04 15:48）。
    /// 控制器创建 hosting 时已 `.environment(dependencies.authSession)` 注入。
    @Environment(AuthSession.self) private var authSession

    /// Y9（2026-06-14）：响应快捷菜单 / Settings 页面对开关字段的修改，让
    /// `chatContextStatusRow` 能即时刷新；与 `AIChatInputView` 共用同一份注入。
    @Environment(AppSettings.self) private var settings

    /// 2026-06-15:摘要 / chat panel 切换、tail follow toggle 等多处
    /// 0.2-0.3s 隐式动画在「关闭应用内动画」时全部跳过。
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.aiSettingsNavigation) private var aiSettingsNavigation

    @State private var insightVM: RepoAIInsightViewModel?
    @State private var chatVM: RepoAIChatViewModel?
    @State private var didRunInitialExternalSummaryRequest = false
    @State private var areExternalContextSourcesExpanded = false
    @State private var isPreparingContextRowHovered = false
    /// 历史消息的“修改”操作通过一次性请求回填输入组件。正常键入只改输入组件
    /// 内部 `@State`，不会让本窗口根视图跟着每个字符失效。
    @State private var pendingChatDraftReplacement: String?
    @FocusState private var isChatInputFocused: Bool
    @FocusState private var isPreparingContextStopFocused: Bool

    /// AI 窗口打开瞬间冻结的 star 状态（R-01 §3.2.7 Step 8）。
    ///
    /// 设计动机：用户打开 AI 窗口后，可能在主窗 / 详情页 star/unstar 同一 repo。
    /// 如果 AI 窗口的标签段（"AI 推荐标签 + 应用按钮"）跟随 `StarredRegistry.ids`
    /// 实时变化，会出现「窗口打开后标签段突然消失 / 突然冒出」的诡异交互。
    ///
    /// 决策：窗口打开时**捕获一次**当前 star 状态，本轮窗口生命周期内**不响应**
    /// `registry.ids` 的后续变化。关闭窗口再重新打开时按新状态重新决定。
    /// `nil` = 还未捕获（首次 .task 时初始化）；其后只读不写。
    @State private var starredAtOpen: Bool?

    /// 当前激活的面板（摘要 / 对话）。
    ///
    /// 初始 `.summary`——dong4j 2026-06-04 15:30 要求"打开默认最大化摘要面板"。
    /// 用户发送任何消息后 `sendChatMessage` 自动切到 `.chat`；在 `.chat` 状态下
    /// 对话区顶部下拉超过 -60pt（overscroll）会切回 `.summary`，作为"主动看回
    /// 摘要"的快捷手势。两个方向都靠中间的 segmented toggle bar 主动切换兜底。
    @State private var panelMode: AIPanelMode = .summary

    /// 首次切到对话时，历史 session 需要异步读盘。准备完成前继续保留摘要面板，
    /// 避免先插入空 chat view、随后又在同一个动画事务里替换成真实聊天内容。
    @State private var isPreparingChat: Bool = false

    /// 面板结构替换本身始终瞬时完成；目标面板插入后只做单向淡入。
    /// 这样旧面板不会以 transition snapshot 的形式与新文字交叉叠加。
    @State private var panelContentOpacity: Double = 1

    /// 摘要 / 对话各自的"跟随尾部"状态机（2026-06-15 dong4j 反馈）。
    ///
    /// 用户痛点：流式生成 AI 摘要 / 对话时，UI 强制 scrollTo(.bottom) 会把
    /// 用户主动上滚到的位置又拽回底部，无法回看已经吐出来的内容。
    ///
    /// 解决：把"跟随尾部 + 滚回底部自动恢复"抽到 `ScrollTailController`
    /// （见 `Starcat/Shared/Components/ScrollFollowTail.swift`），摘要段
    /// 与对话段各持一个独立 controller——两边逻辑同源、状态隔离。
    ///
    /// `chatTail.lastPhase` 同时承担旧 `lastChatScrollPhase` 的职责
    /// （overscroll 切回摘要面板时的 phase 门控），不再单独维护一份 state。
    @State private var summaryTail = ScrollTailController()
    @State private var chatTail = ScrollTailController()
    /// 合并同一 run-loop 内的多个流式更新，避免连续向 ScrollViewReader 排队 scrollTo。
    @State private var isChatTailScrollScheduled: Bool = false

    /// HOM-70：session 列表 popover 显示状态。
    @State private var isSessionListPresented: Bool = false

    /// HOM-70 v2：「承接自上一对话」banner 的 view-端 dismiss 跟踪。
    ///
    /// **关键解耦**：dismiss 仅翻 view 端状态隐藏 banner UI，**不动**
    /// `chat.currentCarriedOverSummary` —— AI 仍能从 system prompt 的
    /// `{previousSessionCarryOver}` section 看到承接段，让"AI 知道" vs "用户视觉"
    /// 完全独立。用户点 ✕ 表达"我不需要继续看到这个提醒"而不是"清除上文承接"。
    ///
    /// 用 `Set<UUID>` 按 session id 跟踪：切回已 dismiss 的 session 不再弹 banner；
    /// 切到其它带承接的 session 仍正常显示。@State 仅生命周期内有效，重启窗口
    /// 后所有 dismiss 清零（行为可接受，用户重新打开 = 给一次提醒机会）。
    @State private var carryOverDismissedSessions: Set<UUID> = []
    /// HOM-70 v2：「承接自上一对话」banner 的展开/收起跟踪（按 session 独立）。
    /// 承接摘要末 6 条对话拼的 markdown 可能比较长，默认 3 行预览 + 用户点击展开看全文。
    @State private var carryOverExpandedSessions: Set<UUID> = []

    /// HOM-70：清除当前 repo 对话历史的确认弹窗状态。
    @State private var pendingClearCurrentRepoConfirm: Bool = false

    /// Top overscroll 触发摘要展开的阈值（pt）。
    ///
    /// macOS ScrollView 默认 bouncing 行为：滚到顶部后继续下拉，contentOffset.y
    /// 会进入负值区域。-60pt 是经验阈值——比"无意 bounce"幅度大（一次轻拉
    /// 大致在 -10 ~ -25），又比"触控板用力下拉"小（容易做到 -80 以上），不
    /// 误触也不难触发。
    private let overscrollExpandThreshold: CGFloat = -60

    var body: some View {
        VStack(spacing: 0) {
            panelHeader

            Divider()

            activePanel
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .opacity(panelContentOpacity)

            panelToggleBar

            Divider()

            AIChatInputView(
                pendingReplacement: $pendingChatDraftReplacement,
                focus: $isChatInputFocused,
                isSending: chatVM?.isSending ?? false,
                onSend: sendChatMessage,
                onCancel: cancelChatStreaming
            )

            // 对话上下文状态提示（Y8，2026-06-14；2026-06-15 13:05 dong4j 反馈把它
            // 移到输入框**下方**）：原设计放在 chat 输入框上方，与 macOS 习惯不符——
            // macOS 常见模式是「输入主体在上 / 状态条在下」（Xcode 编辑器底栏、Mail
            // 写信底栏都是这个布局）。把 caption 紧贴底部，让上下文标签作为输入框的
            // 辅助状态信息，而不是 banner-style 横在头顶。
            //
            // 关键设计：
            //   - **数据源复用摘要 vm**：`insight.contextMetadata` 在摘要 generate 路径已被
            //     填充，chat 路径与摘要共用同一份 makeSource 结果，
            //     不需要在 RepoAIChatViewModel 里再持一份；
            //   - **只在 .chat 面板显示**：摘要面板已有 banner / footer 双重提示，无需重复；
            //   - **3 态不显**（用户主动关总开关 / 摘要还没生成过 / 网络在跑）：不打扰，
            //     让"轻量"原则真的轻量——只在有明确信号时给反馈。
            if panelMode == .chat {
                chatContextStatusRow
                    .transition(.opacity)
            }
        }
        // 外层圆角 / 阴影仍由浮层或独立窗口的 AppKit 材质负责。
        // 内容层必须自己铺一层不透明底：浅色避免 behindWindow 采样把面板压灰；
        // 深色不再透玻璃——README 的暗底会把 vibrancy 染成近黑紫，输入框再叠
        // controlBackgroundColor 就变成黑洞。深色走 DESIGN.md panel-dark。
        .background(StarcatSurface.panel(colorScheme: colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .onAppear {
            // 内联浮层与独立窗口都走同一内容 View；用引用计数记录可见性，
            // 只有所有摘要面板都关闭时，运行任务才进入 Sidebar 后台任务区。
            dependencies.repoAIInsightSessionStore.panelDidAppear(for: repo.id)
        }
        .onDisappear {
            dependencies.repoAIInsightSessionStore.panelDidDisappear(for: repo.id)
        }
        .task(id: repo.id) {
            // R-01 §3.2.7 Step 8：第一次 task 触发时冻结 star 状态。
            // 窗口可能在 task 期间被切换 repo（id 变化触发 task 重跑），那种情况
            // 我们也重新捕获一次（视为"等价于关闭再打开"）——通过 nil-check 之后
            // 直接覆盖式赋值实现，每次 task 重跑都重新读取当前 registry。
            starredAtOpen = dependencies.starredRegistry.contains(ghRepoId: repo.id)
            await initializeInsightViewModelIfNeeded()
            insightVM?.syncGenerationOptions(for: repo)
            await insightVM?.load(repo: repo)
            if autoGenerateSummaryOnOpen, !didRunInitialExternalSummaryRequest {
                didRunInitialExternalSummaryRequest = true
                await generateSummaryFromExternalRequest()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .repoAIInlineGenerateSummaryRequested)) { notification in
            guard respondsToInlineGenerateRequests else { return }
            guard let repoID = notification.userInfo?["repoId"] as? Repo.ID, repoID == repo.id else { return }
            Task { await generateSummaryFromExternalRequest() }
        }
        .sheet(item: aiPaywallBinding) { context in
            ProPaywallSheet.hosted(context: context, dependencies: dependencies)
        }
    }

    private var aiPaywallBinding: Binding<ProPaywallContext?> {
        Binding(
            get: {
                insightVM?.paywallContext ?? chatVM?.paywallContext
            },
            set: { newValue in
                if newValue == nil {
                    insightVM?.dismissPaywall()
                    chatVM?.dismissPaywall()
                }
            }
        )
    }

    /// Browser Plugin 触发“生成摘要”时复用窗口内 ViewModel。
    ///
    /// 关键约束：
    /// - 仍走 `RepoAIInsightViewModel.generate`，因此 Pro 门控、Keychain、流式状态、
    ///   tag hints、缓存写入和 SSE 推送都沿用现有路径；
    /// - 已在生成中则不重复发起，避免浏览器重复点击造成并发 LLM 请求。
    private func generateSummaryFromExternalRequest() async {
        await initializeInsightViewModelIfNeeded()
        guard let vm = insightVM, !vm.isGenerating else { return }
        panelMode = .summary
        dependencies.repoAIInsightSessionStore.startGeneration(
            for: repo,
            includeTags: starredAtOpen == true
        )
    }

    /// 任一时刻只让当前面板进入 SwiftUI 视图树。旧实现把另一面板压到高度 0，
    /// 但隐藏的 Markdown 仍会解析、布局并响应状态变化，是输入和切换卡顿的主因。
    @ViewBuilder
    private var activePanel: some View {
        switch panelMode {
        case .summary:
            summarySection
        case .chat:
            chatSection
        }
    }

    /// 自定义面板标题栏。系统标题栏被隐藏后，主动关闭入口必须留在内容树中；
    /// 标题空白区域的窗口拖动由 `RepoAIWindowController` 在 AppKit 层叠加的
    /// `RepoAIWindowDragStripView` 承担（SwiftUI 全幅内容会吞掉 mouseDown，
    /// `isMovableByWindowBackground` 单独不生效，2026-11-04 修订）。
    private var panelHeader: some View {
        RepoPanelHeader(repo: repo, title: "ai.assistant.window.panelTitle") {
            RepoPanelHeaderActions(
                onClose: onClose,
                onOpenDetachedWindow: onOpenDetachedWindow,
                onToggleExpanded: onInlineResizeTapped,
                isExpanded: isInlineMaximized,
                closeHelpKey: "ai.assistant.window.close.help"
            )
        }
    }

    // MARK: - 初始化

    /// 首次进入窗口时只构造摘要 VM；聊天 VM 延迟到首次使用。
    ///
    /// 用 `@State` 包一层而不是在 init 里直接创建，是因为 SwiftUI struct init 不能
    /// 安全地访问 @Environment（环境在 body 求值时才注入）；放进 `.task` 拿到环境
    /// 后再创建可靠得多。
    private func initializeInsightViewModelIfNeeded() async {
        if insightVM == nil {
            // 摘要 VM 由 App 级 session store 按 repo 复用。浮层收起或切到其它仓库时，
            // 当前生成 Task 与 streaming 状态仍然存活，切回来直接接上原状态。
            let ivm = dependencies.repoAIInsightSessionStore.viewModel(for: repo.id)
            // 与旧详情页 AI Tab 行为一致：应用标签后刷新主窗 Sidebar + 列表。
            // 窗口可能独立于主窗存在，但 HomeViewModel 是同一实例，刷新调用安全。
            ivm.onTagsChanged = { [weak homeViewModel] in
                Task {
                    await homeViewModel?.refreshSidebar()
                    await homeViewModel?.reloadItems(forceRefresh: true)
                }
            }
            insightVM = ivm
        }
    }

    /// 聊天历史只在用户首次进入聊天面板或首次发送时加载。窗口默认展示摘要，
    /// 首帧不应该为不可见的聊天 Markdown 支付解析和布局成本。
    private func prepareChatIfNeeded() async {
        let vm: RepoAIChatViewModel
        if let chatVM {
            vm = chatVM
        } else {
            let newVM = RepoAIChatViewModel(
                service: dependencies.repoAIInsightService,
                wikiContextService: dependencies.wikiContextService,
                historyStore: dependencies.diskChatHistoryStore
            )
            chatVM = newVM
            vm = newVM
        }
        await vm.bootstrap(repo: repo)
    }

    // MARK: - 摘要段

    @ViewBuilder
    private var summarySection: some View {
        if let vm = insightVM {
            VStack(alignment: .leading, spacing: 0) {
                summaryHeader(vm: vm)

                // ScrollViewReader 内嵌 ScrollView，让流式 token 进来时能 `scrollTo`
                // 底部锚点（dong4j 优化 1：现在像 ChatGPT 一样实时滚字）。
                //
                // 2026-06-15 dong4j 优化：加入「跟随尾部」机制——用户主动上滚后
                // 自动停止跟随，滚回底部后自动恢复。具体见
                // `Starcat/Shared/Components/ScrollFollowTail.swift` 的设计注释。
                //
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                if let error = vm.errorMessage {
                                    errorBanner(message: error)
                                }

                                // Y4：代码上下文降级 banner——只在 generate 路径（非 load 缓存路径）显示。
                                // 与 errorBanner 风格区分：errorBanner 是错误红色，本 banner 是
                                // 信息黄色（系统 .yellow 圆点 + 提示文案），让用户知道"虽然摘要生成了，
                                // 但这次没用上代码内容"。
                                if let reason = vm.contextDegradationReason {
                                    contextDegradationBanner(reason)
                                }

                                // Y9.3（2026-06-14 dong4j 反馈）：External Search 外部上下文降级 banner。
                                // 与代码上下文降级 banner 并行存在但相互正交，两路可同时显示。
                                // 用户开了 External Context 后，若上游 502 / 网络异常 / Key 失效 /
                                // 配额用完 / 限流 / 能力未启用，本 banner 给出对应分类的提示文案，避免
                                // 静默降级让用户疑惑"我都开了为什么没注入"。
                                if let reason = vm.externalContextDegradationReason {
                                    externalContextDegradationBanner(reason)
                                }

                                // W4（2026-06-21）：原 `if vm.isLoading` 分支承载「正在读取本地 AI 缓存…」
                                // 文案，但该文案承诺的是"读本地缓存"，实际行为却跑 resolveBranch +
                                // ZIP 下载 + packer（详见 `RepoAIInsightService.cachedInsight` 旧注释）。
                                // 现改为：打开面板时 load 路径只查 DB + JSON decode（`cachedInsightFast`），
                                // 耗时 ~10ms 不可见；代码上下文只在用户发起生成后准备并展示步骤。
                                // 首次进入直接落到 `emptySummaryState`，不产生网络或磁盘副作用。
                                if vm.isGenerating, vm.phase == .preparingContext {
                                    preparingContextPlaceholder(vm: vm)
                                } else if vm.isGenerating,
                                          vm.phase == .fetchingExternalContext
                                            || vm.phase == .requestingSummary {
                                    requestingSummaryPlaceholder(vm: vm)
                                } else if let draft = vm.streamingSummaryText, !draft.isEmpty {
                                    streamingSummary(draft)
                                } else if let insight = vm.insight {
                                    insightContent(insight, vm: vm)
                                } else {
                                    emptySummaryState(vm: vm)
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id(Self.summaryBottomAnchorID)
                                    .onScrollVisibilityChange(threshold: 0.5) { isVisible in
                                        summaryTail.updateBottomVisibility(isVisible)
                                    }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .onScrollPhaseChange { _, newPhase in
                            summaryTail.updatePhase(newPhase)
                        }
                        .onChange(of: vm.streamingSummaryText ?? "") { _, newValue in
                            guard !newValue.isEmpty, summaryTail.isFollowing else { return }
                            proxy.scrollTo(Self.summaryBottomAnchorID, anchor: .bottom)
                        }
                        .onChange(of: vm.insight?.summaryMarkdown ?? "") { _, _ in
                            guard summaryTail.isFollowing else { return }
                            proxy.scrollTo(Self.summaryBottomAnchorID, anchor: .bottom)
                        }

                    }
                }
            }
        } else {
            HStack {
                ProgressView().controlSize(.small)
                Text("ai.assistant.summary.initializing")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private static let summaryBottomAnchorID = "summary-bottom-anchor"

    private func summaryHeader(vm: RepoAIInsightViewModel) -> some View {
        @Bindable var vm = vm
        return HStack(alignment: .center, spacing: 10) {
            Label {
                Text("ai.assistant.summary.title")
            } icon: {
                BusinessIcon(.summary, pointSize: 20, weight: .semibold)
            }
            .font(interfaceScale.font(.panelTitle, weight: .semibold))
            .labelStyle(.titleAndIcon)
                .foregroundStyle(.primary)

            Spacer()

            if let insight = vm.insight, !vm.isGenerating {
                copyButton(insight: insight)

                // Y6（2026-06-13）：右上角原"重新生成"单按钮改为 ellipsis.circle Menu，
                // 让"打开代码上下文"找得到地方挂。
                //
                // Menu 项：
                //   1. 本次代码上下文 / 外部搜索：与空态卡片同一份 ViewModel 绑定，
                //      重新生成前仍能改，且不写回全局设置；
                //   2. 重新生成：与历史按钮等价；
                //   3. 打开代码上下文：当 insight.contextMetadata 非 nil 才出现
                //      （README-only 路径下没意义）；点击调 RepoContextStorage.shared.revealProject。
                Menu {
                    Toggle(isOn: $vm.includeCodeContextForNextGeneration) {
                        Label(
                            "ai.assistant.summary.options.codeContext.title",
                            systemImage: "doc.text.magnifyingglass"
                        )
                    }
                    .disabled(!vm.canPrepareCodeContext)

                    Toggle(isOn: $vm.includeExternalSearchForNextGeneration) {
                        Label(
                            "ai.assistant.summary.options.externalSearch.title",
                            systemImage: "globe"
                        )
                    }
                    .disabled(isExternalSearchBlockedForCurrentRepo)

                    Divider()

                    Button {
                        dependencies.repoAIInsightSessionStore.startGeneration(
                            for: repo,
                            includeTags: starredAtOpen == true
                        )
                    } label: {
                        Label("ai.assistant.summary.regenerate", systemImage: "arrow.clockwise")
                    }

                    if insight.contextMetadata != nil {
                        Divider()
                        Button {
                            revealContextInFinder()
                        } label: {
                            Label("ai.assistant.summary.menu.revealContext", systemImage: "folder")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 20)
                .focusEffectDisabled()
                .help("ai.assistant.summary.menu.help")
            }
            // 生成中不再在 header 放 ProgressView：正文 `preparingContextPlaceholder` /
            // `streamingSummary` / 空态按钮已经各自带 spinner + 文案，再画一处会叠成双转圈。
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    /// Y6：从右上角 Menu 触发，在 Finder 选中本仓库的 `context.xml`。
    ///
    /// 走 `RepoContextStorage.shared`（与 StorageSettingsTab 同款 security scope 模式）。
    /// 找不到 stored project（被外部删了 / bookmark 失效）时静默吞错——这只是个"便捷
    /// 跳转"，失败不应该弹 alert 打扰用户。
    private func revealContextInFinder() {
        let storage = RepoContextStorage.shared
        guard let project = try? storage.existingProject(owner: repo.localStorageAddress.owner, repo: repo.localStorageAddress.name) else {
            return
        }
        try? storage.revealProject(project)
    }

    /// 复制按钮（含点击反馈，HOM-150 dong4j 优化 2）。
    ///
    /// 直接复用 `CopyFeedbackButton`，与气泡复制按钮 / 对话底部"复制全部"同源；
    /// 内容只取摘要 Markdown（`summaryMarkdown ?? summary`），不带对话 / 推荐
    /// 标签，与 HOM-150 验收要求一致。
    private func copyButton(insight: RepoAIInsight) -> some View {
        CopyFeedbackButton(
            providesContent: { insight.summaryMarkdown ?? insight.summary },
            tooltip: "ai.assistant.summary.copy.tooltip"
        ) { didCopy in
            Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                .foregroundStyle(didCopy ? Color.green : Color.primary)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
        }
    }

    private func emptySummaryState(vm: RepoAIInsightViewModel) -> some View {
        @Bindable var vm = vm
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("ai.assistant.summary.empty.title")
                    .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
                Text("ai.assistant.summary.empty.lead")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            RepoAIGenerationOptionsSection(
                includeCodeContext: $vm.includeCodeContextForNextGeneration,
                includeExternalSearch: $vm.includeExternalSearchForNextGeneration,
                isDisabled: vm.isGenerating,
                canPrepareCodeContext: vm.canPrepareCodeContext,
                repoIsPrivate: repo.isPrivate,
                allowPrivateExternalSearch: settings.externalSearchAllowPrivateRepos,
                hasUsableExternalSearchProvider: hasUsableExternalSearchProvider
            )

            Button {
                // R-01 §3.2.7 Step 8：includeTags 由窗口打开瞬间冻结的 star 状态决定。
                dependencies.repoAIInsightSessionStore.startGeneration(
                    for: repo,
                    includeTags: starredAtOpen == true
                )
            } label: {
                if vm.isGenerating {
                    ProgressView().controlSize(.small)
                } else {
                    Label("ai.assistant.summary.generate", systemImage: "sparkles")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .focusEffectDisabled()
            .disabled(vm.isGenerating)
        }
    }

    /// 当前仓库是否被私仓门控或缺少 Provider 拦住，不能开本次外部搜索。
    private var isExternalSearchBlockedForCurrentRepo: Bool {
        (repo.isPrivate && !settings.externalSearchAllowPrivateRepos)
            || !hasUsableExternalSearchProvider
    }

    private var hasUsableExternalSearchProvider: Bool {
        ExternalSearchRegistry(settings: settings).usableProviderIDs().isEmpty == false
    }

    /// 打开「设置 → AI → 项目上下文」。
    ///
    /// - 内联浮层：直接调用统一设置窗口入口。
    /// - 独立 NSPanel：用 `show` 时注入的 `aiSettingsNavigation`。
    /// Settings Scene 首次创建后才有 Tab 监听，因此定位通知延后一轮，与
    /// `AppStatusToolbarButton` / RAG 工作台同款。
    private func openCodeContextSettings() {
        if aiSettingsNavigation.isInjected {
            aiSettingsNavigation("ai.repoContext")
            return
        }
        AppDelegate.openSettingsWindow(target: "ai.repoContext")
    }

    /// W4：prep 步骤 chip 行 —— 3 个 step 横排，每段带 SF Symbol 状态指示。
    ///
    /// 视觉规则：
    ///   - 已完成：✓（绿色）+ 当前 step 之前的所有 step 都打 ✓
    ///   - 进行中：旋转 spinner（仅当前 step）
    ///   - 未开始：空心 circle（dim 灰色）
    ///   - 失败态：chip 行所有 step 都用 pending 样式（暗），具体原因由降级 banner 给出
    ///
    /// 字体与间距：caption2 + 4pt icon-label gap，与现有 `preparingContextPlaceholder`
    /// 的 caption2 风格对齐，避免引入新的字号层次。
    @ViewBuilder
    private func prepStepChipRow(vm: RepoAIInsightViewModel) -> some View {
        let order: [PrepStep] = [.resolvingBranch, .downloadingArchive, .packingContext]
        HStack(spacing: 6) {
            ForEach(Array(order.enumerated()), id: \.offset) { index, step in
                prepStepChip(step: step, vm: vm)
                if index < order.count - 1 {
                    Image(systemName: "circle.dotted")
                        .font(interfaceScale.font(.captionSmall))
                        // 故意用 .tertiary + 低 opacity：纯装饰连接符，不承载语义信息。
                        .foregroundStyle(.tertiary)
                        .opacity(0.4)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(prepChipRowAccessibilityLabel(vm: vm))
    }

    @ViewBuilder
    private func prepStepChip(
        step: PrepStep,
        vm: RepoAIInsightViewModel
    ) -> some View {
        let state = prepStepState(step: step, vm: vm)
        HStack(spacing: 4) {
            prepStepIcon(state: state)
            Text(step.displayKey)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(prepStepTextColor(state: state))
        }
        .opacity(prepStepOpacity(state: state))
    }

    @ViewBuilder
    private func prepStepIcon(state: PrepStepState) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .active:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        case .pending:
            Image(systemName: "circle")
                // 故意用 .tertiary：pending 是「视觉降级」态，需要明显比 active 暗一档。
                // 此处属"刻意弱化的装饰性图标占位"例外，详见 CLAUDE.md UI 颜色规范说明。
                .foregroundStyle(.tertiary)
        }
    }

    private enum PrepStepState { case done, active, pending }

    private func prepStepState(step: PrepStep, vm: RepoAIInsightViewModel) -> PrepStepState {
        switch vm.prepProgress {
        case .preparing(let current):
            let order: [PrepStep] = [.resolvingBranch, .downloadingArchive, .packingContext]
            guard let currentIdx = order.firstIndex(of: current),
                  let stepIdx = order.firstIndex(of: step) else { return .pending }
            if stepIdx == currentIdx { return .active }
            return stepIdx < currentIdx ? .done : .pending
        case .idle:
            // 生成入口会在渲染步骤前先种入 resolving；idle 只作为防御性兜底。
            return .pending
        }
    }

    private func prepStepTextColor(state: PrepStepState) -> Color {
        switch state {
        case .done: return .secondary
        case .active: return .primary
        case .pending: return .secondary
        }
    }

    private func prepStepOpacity(state: PrepStepState) -> Double {
        switch state {
        case .done, .active: return 1.0
        case .pending: return 0.55
        }
    }

    /// W4：prep chip 行的 VoiceOver 标签，3 段拼成一句完整描述。
    /// 不读出每个 chip 的图标，只朗读「解析分支完成 / 下载项目代码进行中」这种语义。
    ///
    /// `.idle` 返回空（不该触发，但兜底防 crash）。
    private func prepChipRowAccessibilityLabel(vm: RepoAIInsightViewModel) -> String {
        let order: [PrepStep] = [.resolvingBranch, .downloadingArchive, .packingContext]
        let segments: [String]
        switch vm.prepProgress {
        case .preparing(let current):
            guard let currentIdx = order.firstIndex(of: current) else {
                return String.l10n("ai.assistant.prep.accessibility.running")
            }
            segments = order.enumerated().map { idx, step in
                let stateLabel: String
                if idx < currentIdx { stateLabel = String.l10n("ai.assistant.prep.accessibility.done") }
                else if idx == currentIdx { stateLabel = String.l10n("ai.assistant.prep.accessibility.active") }
                else { stateLabel = String.l10n("ai.assistant.prep.accessibility.pending") }
                return "\(step.displayName): \(stateLabel)"
            }
        case .idle:
            // 生成入口会先切到 preparing；idle 只作为防御性兜底。
            return ""
        }
        return segments.joined(separator: ", ")
    }

    private func streamingSummary(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("ai.assistant.summary.streaming")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
            }
            RepoAISummaryMarkdownView(markdown: text)
        }
    }

    /// Y1：RepoContextPacker 打包阶段的"准备中"占位。
    ///
    /// 与 `streamingSummary` 视觉上一致（同款 spinner + caption），但文案区分：
    ///   - streaming：用户已经看到 LLM 在吐字了 → caption 提示"摘要正在生成"
    ///   - preparingContext：没有任何文字输出，但后台 packer 正在工作 → caption 提示
    ///     "正在分析仓库代码结构"，避免用户以为 App 卡死
    ///
    /// 跳过入口常显 stop 图标 +「跳过」文案：AI 浮层上纯 hover 换图标不够稳，
    /// 用户容易以为没有取消能力。整行仍可点。
    private func preparingContextPlaceholder(vm: RepoAIInsightViewModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                vm.skipCodeContextForCurrentGeneration(repo: repo)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "stop.circle.fill")
                        .font(interfaceScale.font(.iconSmall))
                        .foregroundStyle(isPreparingContextRowHovered || isPreparingContextStopFocused ? Color.primary : Color.secondary)
                        .frame(width: 16, height: 16)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("ai.assistant.summary.preparingContext")
                            .font(interfaceScale.font(.caption))
                            .foregroundStyle(.primary)
                        if let step = currentPreparingStep(vm: vm) {
                            Text(step.displayKey)
                                .font(interfaceScale.font(.captionSmall))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    Text("ai.assistant.prep.skipCurrent")
                        .font(interfaceScale.font(.captionSmall, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .focused($isPreparingContextStopFocused)
            .onHover { isPreparingContextRowHovered = $0 }
            .accessibilityLabel(Text("ai.assistant.prep.skipCurrent.accessibility"))
            .help("ai.assistant.prep.skipCurrent.accessibility")

            // 摘要点击后的正文加载态也展示三段真实步骤；active step 用 spinner，
            // 取消入口统一放在上面的文本行，避免同一区域出现两个停止按钮。
            prepStepChipRow(vm: vm)

            Text("ai.assistant.summary.preparingContext.caption")
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
        }
    }

    /// 生成中准备态的当前步骤；`.ready` / `.failed` / `.idle` 时不额外显示副标题。
    private func currentPreparingStep(vm: RepoAIInsightViewModel) -> PrepStep? {
        if case let .preparing(step) = vm.prepProgress {
            return step
        }
        return nil
    }

    /// 代码上下文已经完成或被主动跳过后，等待外部材料与 LLM 首个 token 的过渡态。
    ///
    /// 单独拆出该阶段，避免 XML 已经注入后仍显示可点击的“停止”按钮，造成操作成功但
    /// 实际无法撤回上下文的假反馈。
    ///
    /// 若本次生成冻结了 External Search，额外展示两段 chip：
    /// `获取外部资料` → `准备摘要请求`，把外搜耗时从笼统文案里拆出来。
    private func requestingSummaryPlaceholder(vm: RepoAIInsightViewModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Group {
                    if vm.phase == .fetchingExternalContext {
                        Text("ai.assistant.summary.fetchingExternal")
                    } else if vm.didSkipCodeContextForCurrentGeneration {
                        Text("ai.assistant.summary.contextSkipped")
                    } else {
                        Text("ai.assistant.summary.requesting")
                    }
                }
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
            }

            if vm.usesExternalContextForCurrentGeneration {
                requestPrepStepChipRow(vm: vm)
            }

            Text(
                vm.phase == .fetchingExternalContext
                    ? "ai.assistant.summary.fetchingExternal.caption"
                    : "ai.assistant.summary.requesting.caption"
            )
            .font(interfaceScale.font(.captionSmall))
            .foregroundStyle(.secondary)
        }
    }

    /// External Search 开启时，代码上下文之后的两段可见步骤。
    @ViewBuilder
    private func requestPrepStepChipRow(vm: RepoAIInsightViewModel) -> some View {
        let order: [RequestPrepStep] = [.externalSearch, .requestingLLM]
        HStack(spacing: 6) {
            ForEach(Array(order.enumerated()), id: \.offset) { index, step in
                requestPrepStepChip(step: step, vm: vm)
                if index < order.count - 1 {
                    Image(systemName: "circle.dotted")
                        .font(interfaceScale.font(.captionSmall))
                        // 故意用 .tertiary + 低 opacity：纯装饰连接符，不承载语义信息。
                        .foregroundStyle(.tertiary)
                        .opacity(0.4)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(requestPrepChipRowAccessibilityLabel(vm: vm))
    }

    @ViewBuilder
    private func requestPrepStepChip(step: RequestPrepStep, vm: RepoAIInsightViewModel) -> some View {
        let state = requestPrepStepState(step: step, vm: vm)
        HStack(spacing: 4) {
            prepStepIcon(state: state)
            Text(step.displayKey)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(prepStepTextColor(state: state))
        }
        .opacity(prepStepOpacity(state: state))
    }

    private func requestPrepStepState(step: RequestPrepStep, vm: RepoAIInsightViewModel) -> PrepStepState {
        let current: RequestPrepStep
        switch vm.phase {
        case .fetchingExternalContext:
            current = .externalSearch
        case .requestingSummary, .streamingSummary, .preparingContext, .none:
            current = .requestingLLM
        }
        let order: [RequestPrepStep] = [.externalSearch, .requestingLLM]
        guard let currentIdx = order.firstIndex(of: current),
              let stepIdx = order.firstIndex(of: step) else { return .pending }
        if stepIdx == currentIdx { return .active }
        return stepIdx < currentIdx ? .done : .pending
    }

    private func requestPrepChipRowAccessibilityLabel(vm: RepoAIInsightViewModel) -> String {
        let order: [RequestPrepStep] = [.externalSearch, .requestingLLM]
        let current: RequestPrepStep = vm.phase == .fetchingExternalContext
            ? .externalSearch
            : .requestingLLM
        guard let currentIdx = order.firstIndex(of: current) else {
            return String.l10n("ai.assistant.prep.accessibility.running")
        }
        let segments = order.enumerated().map { idx, step in
            let stateLabel: String
            if idx < currentIdx {
                stateLabel = String.l10n("ai.assistant.prep.accessibility.done")
            } else if idx == currentIdx {
                stateLabel = String.l10n("ai.assistant.prep.accessibility.active")
            } else {
                stateLabel = String.l10n("ai.assistant.prep.accessibility.pending")
            }
            return "\(step.displayName): \(stateLabel)"
        }
        return segments.joined(separator: ", ")
    }

    @ViewBuilder
    private func insightContent(_ insight: RepoAIInsight, vm: RepoAIInsightViewModel) -> some View {
        RepoAISummaryMarkdownView(markdown: insight.summaryMarkdown ?? insight.summary)

        if let sources = insight.externalContextSources, !sources.isEmpty {
            externalContextSourcesBlock(sources)
        }

        // R-01 §3.2.7 Step 8：未 star 时**不渲染**标签段（即便 insight.suggestedTags
        // 来自历史缓存有内容，也按窗口打开瞬间冻结的 star 状态决定，避免奇怪的"未
        // star 却能应用标签"逻辑漏洞）。已 star 才渲染，保持对历史摘要缓存兼容。
        if starredAtOpen == true, !insight.suggestedTags.isEmpty {
            Divider()
            tagSuggestionsBlock(insight.suggestedTags, vm: vm)
        }

        if starredAtOpen == true, let tagError = vm.tagErrorMessage {
            errorBanner(
                message: String(
                    format: String.l10n("ai.assistant.tags.parseErrorFormat"),
                    tagError
                )
            )
        }

        footer(insight)
    }

    private func externalContextSourcesBlock(_ sources: [AIExternalContextSource]) -> some View {
        DisclosureGroup(isExpanded: $areExternalContextSourcesExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                    Button {
                        NSWorkspace.shared.open(source.url)
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "link")
                                .foregroundStyle(.secondary)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.title)
                                    .font(interfaceScale.font(.caption, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Text("\(source.host) · \(source.provider.displayName)")
                                    .font(interfaceScale.font(.captionSmall))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .listRowSurface(index: index)
                }
            }
            .padding(.top, 6)
        } label: {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    areExternalContextSourcesExpanded.toggle()
                }
            } label: {
                HStack {
                    Label("External Context Sources", systemImage: "globe")
                        .font(interfaceScale.font(.caption, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .padding(.top, 6)
    }

    /// 推荐标签列表。多条建议必须能扫读，所以做成斑马纹行，而不是一张卡片里用 Divider 硬隔。
    ///
    /// - 标题 / 「全部应用」留在列表外，不参与斑马；
    /// - hover 覆盖斑马底，让光标所在行可辨；
    /// - 行本身不可点，只有「应用」才会落库，保持「AI 只建议、用户确认后写入」。
    private func tagSuggestionsBlock(_ tags: [AITagSuggestion], vm: RepoAIInsightViewModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("ai.assistant.tags.title")
                    .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
                Spacer()
                Button("ai.assistant.tags.applyAll") {
                    Task { await vm.applyAllTags(repo: repo) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(tags.allSatisfy { vm.appliedTagNames.contains($0.name.trimmingNormalized) })
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            VStack(spacing: 0) {
                ForEach(
                    Array(AITagSuggestionPolicy.sortedByConfidenceDescending(tags).enumerated()),
                    id: \.element.id
                ) { index, tag in
                    AITagSuggestionRow(
                        tag: tag,
                        rowIndex: index,
                        isApplied: vm.appliedTagNames.contains(tag.name.trimmingNormalized)
                    ) {
                        Task { await vm.applyTag(tag, repo: repo) }
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Y2（2026-06-13）：footer 两行结构。
    ///   - 第一行：由 X 模型生成 · 时间（旧版独占）
    ///   - 第二行：基于 commit abc1234 (4280 tokens · 38 files)
    ///     仅当 insight.contextMetadata 非 nil 时出现；不存在的旧缓存 insight 上行兼容。
    ///
    /// **2026-06-14 D-31 follow-up**：颜色从 `.tertiary` 升到 `.secondary`。
    /// `.tertiary` 在浅色主题下对比度只有 ~1.5:1，肉眼几乎"灰糊"在白底上；
    /// 与 D-31 空状态组件统一对齐到 `.secondary`（4.5:1+ 满足 WCAG AA）。
    private func footer(_ insight: RepoAIInsight) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal")
                // "由 X 生成 · 时间" 含两个动态占位，走 String(format:) + 本地化模板，
                // 比直接 `Text("由 \(...) 生成")` 让 Xcode 自动抽 key 更可控、key 名也
                // 不会被改文案时连带破坏（key 名是稳定 identifier）。
                Text(
                    String(
                        format: String.l10n("ai.assistant.summary.footer.generatedByFormat"),
                        insight.model,
                        formattedDate(insight.generatedAt)
                    )
                )
            }

            if let meta = insight.contextMetadata {
                contextMetaFooterRow(meta)
            }
        }
        .font(interfaceScale.font(.captionSmall))
        .foregroundStyle(.secondary)
    }

    /// Y2：代码上下文元信息行。展示 "基于 <commit-7位> (N tokens · M files)"。
    ///
    /// **2026-06-15 dong4j**：commit short sha 改为可点击链接，点击跳转 GitHub commit 详情页。
    ///
    /// 设计选择：
    /// - **i18n 拆三段** 而非 `String(format:)` 整段拼接 —— 因为中间要嵌入交互式 view（不是文本），
    ///   无法走 `%@` 占位符。拆成 prefix（"基于"）+ `CommitHashLink`（short sha）+ statsFormat
    ///   （"(N tokens · M files)"）三个 SwiftUI 元素，HStack 拼装。这种拆法在多语言里仍然成立：
    ///   英文 "Based on <link> (N tokens · M files)" 与中文 "基于 <link>（N tokens · M files）"
    ///   语法结构相同（前缀 + 链接 + 括号统计段），翻译方不会出现"语序错位 → 词组拆碎"问题。
    /// - **抽出 `CommitHashLink` 子 view** —— SwiftUI `Link(destination:label:)` closure 形式
    ///   **绕过了** macOS 内置 `_LinkLabel` 私有装饰链（hover 下划线 / 手型指针 cursor），只剩
    ///   tint 着色和点击行为。10:53 dong4j 反馈"hover 没下划线 / 没手型 / 没 tooltip"就是这个
    ///   坑。修复路线 = 保留 `Link`（让点击 + VoiceOver + 键盘导航免费）+ 子 view 持有 `@State
    ///   isHovered` 手动加 `.underline(isHovered)` + `.pointerStyle(.link)` (macOS 15+) 显式手型，
    ///   tooltip 通过 `.help(...)` 自然继承 hover 状态。
    /// - **URL 用 full sha 而非 commitShaShort** —— `RepoAIInsightContextMeta.commitSha` 是 40 字符
    ///   full sha，传给 GitHub 不会有碰撞风险也不会触发 302 重定向。展示层用 short（commitShaShort）
    ///   只是为了视觉简洁。
    private func contextMetaFooterRow(_ meta: RepoAIInsightContextMeta) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "doc.text.magnifyingglass")
            Text("ai.assistant.summary.footer.contextMeta.prefix")
            CommitHashLink(
                shortSha: meta.commitShaShort,
                destination: GitHubURLs.repoCommit(
                    owner: repo.owner,
                    repo: repo.name,
                    sha: meta.commitSha
                )
            )
            Text(
                String(
                    format: String.l10n("ai.assistant.summary.footer.contextMeta.statsFormat"),
                    meta.actualTokens,
                    meta.totalFiles
                )
            )
        }
    }

    private func formattedDate(_ value: String) -> String {
        guard let date = ISO8601DateFormatter.shared.date(from: value) else { return value }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - 面板切换条（HOM-150 dong4j 2026-06-04 15:30 重设计）

    /// 摘要 / 对话之间的 segmented 切换条。
    ///
    /// 设计要点：
    /// - 复用 `PillSegmentedControl` compact（与详情 README / 洞察切换同密度）：
    ///   胶囊外框 + 内嵌选中 pill，替代系统 `Picker(.segmented)` 的灰底蓝块风格；
    /// - 首次进入聊天先异步准备数据，期间保留摘要内容并在右侧显示进度；
    /// - 面板结构无动画替换，下一帧仅让目标面板做 0.12s 单向淡入，旧、新文字
    ///   永远不会同时存在；
    /// - bar 自带细分隔线，视觉上是上下两段面板的边界。
    private var panelToggleBar: some View {
        HStack(spacing: 0) {
            PillSegmentedControl(
                items: Array(AIPanelMode.allCases),
                selection: panelModeBinding,
                title: \.displayName,
                // 底部切换条与详情内嵌胶囊同密度（11pt），避免 13pt regular 抢视觉焦点。
                size: .compact
            )
            .disabled(isPreparingChat)
            .help("ai.assistant.toggle.help")
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 0.5)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: 0.5)
        }
        .overlay(alignment: .trailing) {
            if isPreparingChat {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 16)
            }
        }
    }

    // MARK: - 对话段

    @ViewBuilder
    private var chatSection: some View {
        if let chat = chatVM {
            VStack(spacing: 0) {
                chatSessionToolbar(chat: chat)
                Divider().opacity(0.5)
                chatScrollArea(chat: chat)
            }
        } else {
            Color.clear
        }
    }

    /// HOM-70：对话面板右上角 session 控制栏。
    ///
    /// 左侧：当前 session 标题（空 session 显示「新对话」），溢出截断。
    /// 右侧：「+ 新建」、「session 列表」（popover）、「⋯ 菜单」（清当前 repo / 删本 session）。
    /// 全部按钮严格遵守 `.buttonStyle(.plain) + .focusEffectDisabled()` 规则。
    private func chatSessionToolbar(chat: RepoAIChatViewModel) -> some View {
        HStack(spacing: 8) {
            BusinessIcon(.ragWorkspace, pointSize: 13, weight: .semibold)
                .foregroundStyle(.secondary)
            Text(verbatim: displayTitle(for: chat))
                .font(interfaceScale.font(.caption, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Button {
                chat.startNewSession()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(interfaceScale.font(.captionStrong, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("ai.assistant.chat.session.new.help")
            .disabled(chat.isSending)

            Button {
                isSessionListPresented = true
                Task { await chat.refreshSessions(repo: repo) }
            } label: {
                Image(systemName: "list.bullet.rectangle")
                    .font(interfaceScale.font(.captionStrong, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("ai.assistant.chat.session.list.help")
            .popover(isPresented: $isSessionListPresented, arrowEdge: .top) {
                sessionListPopover(chat: chat)
                    .appLocaleEnvironment()
            }

            Menu {
                Button(role: .destructive) {
                    pendingClearCurrentRepoConfirm = true
                } label: {
                    Label("ai.assistant.chat.session.clearCurrentRepo", systemImage: "trash")
                }
                .disabled(chat.sessions.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(interfaceScale.font(.captionStrong, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 22, height: 22)
            .focusEffectDisabled()
            .help("ai.assistant.chat.session.menu.help")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .alert(
            "ai.assistant.chat.session.clearCurrentRepo.confirm",
            isPresented: $pendingClearCurrentRepoConfirm
        ) {
            Button("general.clear", role: .destructive) {
                Task { await chat.deleteAllForCurrentRepo(repo: repo) }
            }
            Button("general.cancel", role: .cancel) { }
        } message: {
            Text("ai.assistant.chat.session.clearCurrentRepo.message")
        }
    }

    /// session 列表 popover。
    ///
    /// 极简列表：title + 时间 + 消息数；当前 session 用蓝色 chevron 标记。
    /// 点击一项 → 切换；尾部 swipe / 单项删除按钮 → 删 session。
    private func sessionListPopover(chat: RepoAIChatViewModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("ai.assistant.chat.session.list.title")
                    .font(interfaceScale.font(.panelTitle, weight: .semibold))
                Spacer()
                Button {
                    chat.startNewSession()
                    isSessionListPresented = false
                } label: {
                    Label("ai.assistant.chat.session.new", systemImage: "plus")
                        .font(interfaceScale.font(.caption, weight: .medium))
                }
                .buttonStyle(.borderless)
                .focusEffectDisabled()
                .disabled(chat.isSending)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            Divider()
            if chat.sessions.isEmpty {
                Text("ai.assistant.chat.session.list.empty")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 28)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(chat.sessions.enumerated()), id: \.element.id) { index, summary in
                            sessionListRow(summary: summary, rowIndex: index, chat: chat)
                            if summary.id != chat.sessions.last?.id {
                                Divider().opacity(0.4)
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 320)
    }

    private func sessionListRow(summary: ChatSessionSummary, rowIndex: Int, chat: RepoAIChatViewModel) -> some View {
        let isCurrent = summary.id == chat.currentSessionId
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isCurrent ? "checkmark.circle.fill" : "circle")
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary.opacity(0.5))
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: summary.title.isEmpty
                     ? String.l10n("ai.assistant.chat.session.untitled")
                    : summary.title)
                    .font(interfaceScale.font(.caption, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(verbatim: formattedSessionMeta(summary))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            DestructiveIconButton(
                help: Text("ai.assistant.chat.session.delete.help"),
                font: interfaceScale.font(.caption)
            ) {
                Task { await chat.deleteSession(sessionId: summary.id, repo: repo) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            Task {
                await chat.switchSession(to: summary.id, repo: repo)
                isSessionListPresented = false
            }
        }
        .listRowSurface(index: rowIndex, isSelected: isCurrent, selectionNamespace: historySelectionSpace)
    }

    /// Picker 只表达用户意图，真正切换统一交给 `requestPanelMode(_:)`。
    /// 准备聊天期间让 segmented 先显示目标项，但内容仍保留摘要，避免空白闪烁。
    private var panelModeBinding: Binding<AIPanelMode> {
        Binding(
            get: { isPreparingChat ? .chat : panelMode },
            set: { newMode in
                guard !isPreparingChat else { return }
                Task { await requestPanelMode(newMode) }
            }
        )
    }

    /// 面板切换的唯一入口。
    ///
    /// 首次进入 chat 必须等 bootstrap 完成，确保插入视图树的第一帧就是完整聊天内容。
    /// 提交时禁用 transaction animation，让旧面板立刻离树；随后下一帧只把新面板
    /// 从透明淡入，因此不存在 cross-fade 导致的文字重合。
    @MainActor
    private func requestPanelMode(_ newMode: AIPanelMode) async {
        guard newMode != panelMode else { return }

        if newMode == .chat {
            guard !isPreparingChat else { return }
            isPreparingChat = true
            await prepareChatIfNeeded()
        }

        await RepoPanelContentTransition.replace(opacity: $panelContentOpacity, reduceMotion: reduceMotion) {
            isPreparingChat = false
            panelMode = newMode
        }
    }

    private func displayTitle(for chat: RepoAIChatViewModel) -> String {
        if let current = chat.sessions.first(where: { $0.id == chat.currentSessionId }), !current.title.isEmpty {
            return current.title
        }
        return String.l10n("ai.assistant.chat.session.untitled")
    }

    private func formattedSessionMeta(_ summary: ChatSessionSummary) -> String {
        let relative = summary.updatedAt.formatted(date: .abbreviated, time: .shortened)
        return String(
            format: String.l10n("ai.assistant.chat.session.list.metaFormat"),
            summary.messageCount,
            relative
        )
    }

    @ViewBuilder
    private func chatScrollArea(chat: RepoAIChatViewModel) -> some View {
        ScrollViewReader { proxy in
                // 2026-06-15 dong4j 优化：与摘要段同源接入 ScrollTailController。
                //
                // 对话段比摘要段多一件事：还要监听顶部下拉 overscroll（≤ -60pt）
                // 来切回摘要面板。两个滚动驱动行为共享同一份 phase / geometry：
                //   - `chatTail.lastPhase` 同时给"跟随"判定 + "overscroll"门控用；
                //   - `onScrollGeometryChange` 只读取顶部 overscroll 所需的 offsetY；
                //   - 是否到底由底部 sentinel 可见性独立判断，不再读 content geometry。
                ScrollView {
                        // 2026-06-15 dong4j 反馈：历史对话滚动像按消息分块跳跃。
                        // AI 回复是高度差异很大的 Markdown；LazyVStack 会在长消息进入
                        // 可视区时才实例化并重新测量 cell，随后修正此前估算的 content
                        // offset，表现为跨消息边界时整块跳动。对话受模型上下文限制，
                        // 单 session 消息规模可控，因此这里主动换取一次性准确布局，
                        // 使用 VStack 保证连续滚动，不做惰性高度估算。
                        VStack(alignment: .leading, spacing: 14) {
                            // HOM-70 v2：「承接自上一对话」banner —— 放在 ScrollView 内部最顶部，
                            // 跟随滚动（聊久了自动滚出视野不占屏）；空 session（刚承接还没消息）
                            // 也显示，让用户立刻知道"这是承接自上一对话的新 session"。
                            if shouldShowCarryOverBanner(chat: chat) {
                                carriedOverSummaryBanner(chat: chat)
                                    .padding(.horizontal, 16)
                            }

                            if chat.messages.isEmpty {
                                chatEmptyState
                                    .padding(.top, 60)
                            } else {
                                if chat.hasEarlierMessages {
                                    loadEarlierMessagesButton(chat: chat)
                                        .padding(.horizontal, 16)
                                }

                                ForEach(chat.messages) { message in
                                    AIChatBubble(
                                        message: message,
                                        userAvatarURL: authSession.state.user?.avatarUrl,
                                        onEditUserMessage: editUserMessage
                                    )
                                }

                                if let streaming = chat.streamingPresentation {
                                    AIStreamingChatBubble(
                                        snapshot: streaming,
                                        reasoning: chat.streamingReasoningPresentation,
                                        liveReasoningSession: chat.liveChatReasoningSession()
                                    )
                                }

                                // 对话底部"复制全部"区域：流式中（chat.isSending）暂时
                                // 隐藏，避免用户在 token 还在流时复制到半截 Markdown。
                                if !chat.isSending {
                                    conversationCopyRow(chat: chat)
                                }

                                // 锚点：scrollTo 用，让"新消息追加后自动滚到最底部"。
                                // 单独留一个 0 高度 anchor 比 scrollTo 最后一条 message.id
                                // 更稳：流式中助手 message 不断改 content，scrollTo 同一个
                                // id 在某些版本 SwiftUI 下不重新触发滚动，0 高度 anchor 不会。
                                Color.clear
                                    .frame(height: 1)
                                    .id(Self.chatBottomAnchorID)
                                    .onScrollVisibilityChange(threshold: 0.5) { isVisible in
                                        chatTail.updateBottomVisibility(isVisible)
                                    }
                            }
                        }
                        .padding(.vertical, 16)
                    }
                    .stableDetailTransition(value: chat.currentSessionId)
                    .background(Color.clear)
                    .onChange(of: chat.messages.count) { _, _ in
                        scheduleChatTailScroll(proxy: proxy)
                    }
                    .onChange(of: chat.streamingPresentation?.revision ?? 0) { _, _ in
                        scheduleChatTailScroll(proxy: proxy)
                    }
                    .onChange(of: chat.isSending) { _, isSending in
                        // 流式结束后会插入“复制完整对话”行，它位于 sentinel 之前；
                        // 高度变化也要补一次尾部对齐，否则视觉上会停在按钮上方。
                        guard !isSending else { return }
                        scheduleChatTailScroll(proxy: proxy)
                    }
                    // dong4j 2026-06-04 15:30 重设计：识别"顶部下拉 overscroll"切回摘要面板。
                    // dong4j 2026-06-15 复用：同一份 phase / geometry 同时给"跟随尾部"用。
                    .onScrollPhaseChange { _, newPhase in
                        chatTail.updatePhase(newPhase)
                    }
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentOffset.y < overscrollExpandThreshold
                    } action: { oldValue, newValue in
                        guard !oldValue, newValue else { return }
                        handleChatOverscroll(
                            hasMessages: !chat.messages.isEmpty || chat.streamingPresentation != nil
                        )
                    }

            if chat.isContextOverflow {
                contextOverflowBanner(chat: chat)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            } else if let err = chat.errorMessage {
                chatErrorBanner(message: err) {
                    chat.dismissError()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            } else if chat.wasContextCompacted {
                Label("ai.assistant.chat.contextBudget.compacted", systemImage: "info.circle")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: chat.wasContextCompacted)
    }

    /// HOM-70 v2：是否应该在 chatScrollArea 顶部展示「承接自上一对话」banner。
    ///
    /// 三个条件全满足：① 当前 session 有非空 `carriedOverSummary` 字段；
    /// ② 当前 session id 存在；③ 用户没在本 session 主动 dismiss 过 banner。
    /// 切到无承接的 session / 用户已 dismiss 的 session → 不显示。
    private func shouldShowCarryOverBanner(chat: RepoAIChatViewModel) -> Bool {
        guard let summary = chat.currentCarriedOverSummary, !summary.isEmpty,
              let sid = chat.currentSessionId else {
            return false
        }
        return !carryOverDismissedSessions.contains(sid)
    }

    /// 分页加载更早历史。
    ///
    /// 首屏只渲染最近 2 条消息，避免大量 Markdown 气泡拖慢 AI 窗口和输入框。用户确实
    /// 要回看历史时再按 20 条一个 chunk 向前加载；按钮放在滚动内容顶部，语义上等价于
    /// 常见聊天 App 的“加载更早消息”。
    private func loadEarlierMessagesButton(chat: RepoAIChatViewModel) -> some View {
        HStack {
            Spacer()
            Button {
                Task { await chat.loadEarlierMessages(repo: repo) }
            } label: {
                HStack(spacing: 6) {
                    if chat.isLoadingEarlierMessages {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.up.circle")
                    }
                    Text(chat.isLoadingEarlierMessages
                         ? "ai.assistant.chat.history.loadingEarlier"
                        : "ai.assistant.chat.history.loadEarlier")
                        .font(interfaceScale.font(.caption, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                )
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(chat.isLoadingEarlierMessages)
            .help("ai.assistant.chat.history.loadEarlier.help")
            Spacer()
        }
    }

    /// HOM-70 v2：「承接自上一对话」banner —— 用户点上下文溢出 banner 的「新建并承接」
    /// 后，新 session 的 `currentCarriedOverSummary` 拿到上一对话末 6 条 turn 的 markdown
    /// 摘要。本 banner 让用户**看到**承接段（视觉），与 AI 通过 system prompt 的
    /// `{previousSessionCarryOver}` section **读到**承接段（prompt）相互独立。
    ///
    /// 视觉：紫色 `arrow.uturn.backward.circle.fill` icon + 标题"承接自上一对话" +
    /// 默认 3 行 markdown 预览（lineLimit:3 + .textSelection 让用户能复制）+
    /// 展开/收起按钮（按 session 跟踪独立状态）+ 右上 ✕ dismiss（仅翻 view 端 @State
    /// 不动 VM 数据，AI 仍能从 prompt 看到承接段）。
    ///
    /// 紫色与 sparkles AI icon 同色系，与 contextOverflowBanner 黄色（系统警告色）/
    /// chatErrorBanner 红色（错误色）形成语义区分：紫色 = "AI 元信息"。
    private func carriedOverSummaryBanner(chat: RepoAIChatViewModel) -> some View {
        let summaryText = chat.currentCarriedOverSummary ?? ""
        let sid = chat.currentSessionId
        let isExpanded = sid.map { carryOverExpandedSessions.contains($0) } ?? false

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.title3)
                .foregroundStyle(.purple)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 6) {
                Text("ai.assistant.chat.carryOver.title")
                    .font(interfaceScale.font(.caption, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(summaryText)
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(isExpanded ? nil : 3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    guard let sid else { return }
                    if isExpanded {
                        carryOverExpandedSessions.remove(sid)
                    } else {
                        carryOverExpandedSessions.insert(sid)
                    }
                } label: {
                    Text(isExpanded
                        ? "ai.assistant.chat.carryOver.collapse"
                         : "ai.assistant.chat.carryOver.expand")
                        .font(interfaceScale.font(.captionSmall, weight: .medium))
                }
                .buttonStyle(.borderless)
                .focusEffectDisabled()
            }

            Spacer(minLength: 4)

            Button {
                if let sid {
                    carryOverDismissedSessions.insert(sid)
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("ai.assistant.chat.carryOver.dismiss.help")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.purple.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.purple.opacity(0.30), lineWidth: 0.5)
        )
    }

    /// HOM-70：上下文溢出 banner。
    ///
    /// 触发条件：`chat.isContextOverflow == true`（chatStream 错误描述命中
    /// `RepoAIChatViewModel.looksLikeContextOverflow` 的关键字集）。
    /// 行为：左侧文案解释"上下文已满"，右侧两个按钮：
    ///   - "新建并承接"：调 `chat.startNewSessionAfterOverflow(repo:)`，把末尾 6 条
    ///     摘要塞进新 session 的 carriedOverSummary；
    ///   - 关闭：仅 dismiss banner，不创建新 session。
    /// 视觉沿用 contextDegradationBanner 的黄色 info 系。
    private func contextOverflowBanner(chat: RepoAIChatViewModel) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text("ai.assistant.chat.contextOverflow.message")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Button {
                Task { await chat.startNewSessionAfterOverflow(repo: repo) }
            } label: {
                Text("ai.assistant.chat.contextOverflow.newWithCarry")
                    .font(interfaceScale.font(.caption, weight: .medium))
            }
            .buttonStyle(.borderless)
            .focusEffectDisabled()
            .disabled(chat.isSending)
            Button {
                chat.dismissContextOverflow()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.yellow.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.yellow.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private static let chatBottomAnchorID = "chat-bottom-anchor"

    /// 对话区"顶部下拉 overscroll"检测（HOM-150 dong4j 2026-06-04 15:30 新设计）。
    ///
    /// 触发条件（全部成立才切换）：
    /// 1. `panelMode == .chat`：当前在对话模式（在摘要模式下这个 handler 没意义）；
    /// 2. `hasMessages`：对话非空（空状态下 contentOffset 抖动语义不明确）；
    /// 3. 用户手势驱动相位（`.tracking / .interacting / .decelerating`）：排除
    ///    流式 `proxy.scrollTo` 程序化滚动（phase = `.animating`）和布局抖动
    ///    （phase = `.idle`）触发的偏移变化——同 v3 修反馈循环时的门控逻辑；
    /// 4. geometry transform 已把连续 offset 压成“是否越过 -60pt”布尔值，只有
    ///    false → true 才调用本方法，流式布局期间不再每帧回调主视图；
    /// 5. `panelMode == .chat` 守门防止在动画切到 `.summary` 后又被 layout 抖动
    ///    再次触发（虽然 phase 门控基本兜住，多一道守门更稳）。
    ///
    /// 为什么不用 `.refreshable {}`：那个 modifier 会在 ScrollView 顶部加一个
    /// pull-to-refresh ProgressView 圆圈，视觉上像"加载指示"而不是"展开面板"，
    /// 容易引起用户误解。手动监听 contentOffset 的负值区间更纯粹。
    private func handleChatOverscroll(hasMessages: Bool) {
        guard panelMode == .chat else { return }
        guard hasMessages else { return }

        // 2026-06-15：phase 来源从原 `lastChatScrollPhase` 切到 `chatTail.lastPhase`，
        // 跟「跟随尾部」状态机共享同一份 phase tracking，避免一个 view 上挂两个
        // onScrollPhaseChange + 两份独立 state 漂移。门控语义不变。
        switch chatTail.lastPhase {
        case .interacting, .decelerating, .tracking:
            break
        case .idle, .animating:
            return
        @unknown default:
            return
        }

        Task { await requestPanelMode(.summary) }
    }

    /// 对话底部"复制全部对话"区域。
    ///
    /// 复用 `CopyFeedbackButton`，反馈机制与摘要 / 气泡复制按钮完全一致：
    /// icon 切 ✓ + 绿色 + tooltip 切「已复制 ✓」+ 1.5s 复位。
    /// 调用 `chat.markdownExport(repo:)` 拼完整 Markdown 文档（结构见
    /// `RepoAIChatViewModel.markdownExport` 注释）；providesContent 是 closure，
    /// 按下瞬间才拼字符串，避免每次 view 重绘都做 N 条消息的字符串拼接。
    ///
    /// 2026-06-15 13:12 dong4j 反馈"不要圆形边框了,简单点即可"：去掉 capsule fill
    /// 和 strokeBorder,只保留 icon + 文字 + hover 反馈。原方案的 `.thinMaterial`
    /// capsule + 0.18 描边在玻璃态背景上虽然可读,但视觉权重偏重,与"次级操作"
    /// 定位不符。简化为"裸 icon + 文字"是 ChatGPT / Claude 等 AI 对话框底部
    /// 工具行的主流做法。
    /// - icon 与 user/assistant 气泡复制按钮同款（13pt medium + 14×14 frame）,杜绝
    ///   切换抖动；
    /// - 文字保持 `.caption`,与"次级辅助操作"层级一致；
    /// - `pressableHover` 保留作为唯一的"我可点击"暗示,鼠标悬停 + 按下时有微动反馈。
    private func conversationCopyRow(chat: RepoAIChatViewModel) -> some View {
        HStack {
            Spacer()
            CopyFeedbackButton(
                providesContent: { chat.markdownExport(repo: repo, userLogin: currentUserLogin) },
                tooltip: "ai.assistant.chat.copyAll.tooltip"
            ) { didCopy in
                HStack(spacing: 6) {
                    // 13:46 dong4j 反馈"复制图标要和字体大小匹配"：原 `system(size: 13)`
                    // 让 icon 比文字 `.caption`(~12pt) 大一档。统一用 `.font(.caption)`
                    // 让 SwiftUI 系统级保证 icon 与文字字号一致；frame 14×14 保留作为
                    // 防抖容器(SF Symbol 内在尺寸约 ~14pt,容器紧贴不留多余白)。
                    Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(interfaceScale.font(.caption))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .frame(width: 14, height: 14)
                    Text(didCopy ? "ai.assistant.copy.copied" : "ai.assistant.chat.copyAll.label")
                        .font(interfaceScale.font(.caption))
                }
                .foregroundStyle(didCopy ? Color.green : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .pressableHover(opacity: 0.65, scale: 1.03)
            }
            Spacer()
        }
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var chatEmptyState: some View {
        EmptyStateView(
            systemImage: "",
            title: "ai.assistant.chat.empty.title",
            subtitle: "ai.assistant.chat.empty.description",
            subtitleHorizontalPadding: 40,
            businessIcon: .ragWorkspace
        )
        .frame(maxWidth: .infinity)
    }

    /// 把历史用户问题回填到底部输入框并聚焦，用户确认后再发送。
    private func editUserMessage(_ content: String) {
        pendingChatDraftReplacement = content
        Task { @MainActor in
            // 等 binding 先把文本提交给 TextField，再请求焦点，避免焦点切换抢在内容更新前。
            await Task.yield()
            isChatInputFocused = true
        }
    }

    /// 合并同一主线程周期内的尾部滚动请求。
    ///
    /// 流式 Markdown 每次提交会同时改变文本高度和 sentinel 位置；直接在每个
    /// onChange 中 scrollTo 会堆积程序化滚动。这里最多保留一个待执行请求，且自动
    /// 跟随不使用动画，用户一旦开始滚动，执行前的二次 guard 会立即取消拉底。
    private func scheduleChatTailScroll(proxy: ScrollViewProxy) {
        guard chatTail.isFollowing, !isChatTailScrollScheduled else { return }
        isChatTailScrollScheduled = true

        Task { @MainActor in
            await Task.yield()
            defer { isChatTailScrollScheduled = false }
            guard chatTail.isFollowing else { return }

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(Self.chatBottomAnchorID, anchor: .bottom)
            }
        }
    }

    /// 当前登录用户的 GitHub username（如 `dong4j`）。
    ///
    /// 用于"复制完整对话"导出的 Markdown 文档里替换角色标头的 "你"。未登录
    /// 或 state 不是 `.authenticated` 时返回 nil，markdownExport 内部会兜底
    /// 回退为 "你"，保留旧行为。
    private var currentUserLogin: String? {
        if case .authenticated(let user) = authSession.state {
            return user.login
        }
        return nil
    }

    /// 发送当前输入。
    ///
    /// dong4j 2026-06-04 15:30 反馈："用户输入对话时折叠 AI 摘要，展开 AI 对话框
    /// 面板"——所以发送时如果当前不在 `.chat` 模式则切过去，并不区分"是不是第
    /// 一条"。若已经在 `.chat`，跳过切换避免无谓动画。
    private func sendChatMessage(_ text: String) {
        let repoSnapshot = repo
        Task {
            await requestPanelMode(.chat)
            // 已经在 chat 时 requestPanelMode 会立即返回；仍需确保 VM 存在，
            // 覆盖用户直接在默认摘要页输入并发送的首次路径。
            await prepareChatIfNeeded()
            await chatVM?.sendMessage(text, repo: repoSnapshot)
        }
    }

    /// 2026-06-15 13:12 dong4j 反馈"AI 输出时发送按钮变成终止按钮"：用户在流式
    /// 期间点击 stop,vm 内 sendTask cancel → 已累积的 partial 被当作正常完成的
    /// 助手消息保存（ChatGPT / Claude 同款）。
    ///
    /// 本函数只做透传,不做任何"是否真的在流式"判定 —— AIChatInputView 自身根据
    /// `isSending` 切换图标与点击语义,只有处于流式态时按钮才会触发这条路径,
    /// 重复防护交给 vm 的 `cancelStreaming()`（sendTask 为 nil 时调 cancel 安全）。
    private func cancelChatStreaming() {
        chatVM?.cancelStreaming()
    }

    // MARK: - 错误条

    /// Y9.2 玻璃态主题适配：icon 保持 `.orange` 当色彩标识，文字 `.primary` 跟随主题；
    /// 背景 0.12 → 0.18 + strokeBorder 让 banner 在 popover 玻璃态背景下有清晰轮廓。
    private func errorBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                )
        )
    }

    /// Y4：代码上下文降级 banner。
    ///
    /// 视觉上比 errorBanner 克制——这不是错误（摘要照常生成了），只是告诉用户"这次
    /// 没用上代码内容"。
    ///
    /// Y9.2（2026-06-14 dong4j 反馈玻璃态主题适配）：
    ///   - 原方案整段 `foregroundStyle(.yellow)` 让文字在浅色 / 玻璃态下都成淡黄看不清；
    ///   - 改为 icon 留 `.yellow` 当色彩标识，文字用 `.primary` 跟随主题；
    ///   - 背景 0.10 → 0.18 + strokeBorder 让 banner 在玻璃态下有清晰轮廓。
    /// 文案 5 case 全部走 i18n key（在 Y4 一并补 Localizable.xcstrings）。
    private func contextDegradationBanner(_ reason: ContextDegradationReason) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.yellow)
            Text(verbatim: reason.bannerMessage(
                maximumArchiveMB: settings.aiRepoContextMaximumArchiveMB
            ))
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            if reason == .archiveTooLarge {
                Button("codeGraph.archiveLimit.adjust") {
                    openCodeContextSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.yellow.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.yellow.opacity(0.35), lineWidth: 1)
                )
        )
    }

    /// Y9.3（2026-06-14 dong4j 反馈）：External Search 外部上下文降级 banner。
    ///
    /// 与 contextDegradationBanner 共享 Y9.2 玻璃态适配同款视觉（黄色 info 系），
    /// 与 errorBanner 区分（红色错误 ≠ 黄色信息）。两路 banner 可同时显示，给用户
    /// "代码上下文 + 外部网页材料"两个独立维度的反馈。
    ///
    /// 文案策略：7 case 都走 i18n key，UI 层零硬编码（i18n 在 Y9.3 一并补齐）。
    /// 不在 banner 显示具体 statusCode 值（如 502）—— bannerMessageKey 已在中文文案里
    /// 把"上游临时不可用"的语义讲清楚，附加数字反而干扰 glance 阅读。需要细节排查的
    /// 用户可以去 Console.app 看 OSLog（已有诊断 log 链路）。
    private func externalContextDegradationBanner(_ reason: ExternalContextDegradationReason) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(.yellow)
            Text(LocalizedStringKey(reason.bannerMessageKey))
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.yellow.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.yellow.opacity(0.35), lineWidth: 1)
                )
        )
    }

    /// Y9（2026-06-14，决议 E=e3+）：对话输入框上方的"上下文汇总"状态行。
    ///
    /// 展示规则：
    ///   1. **3 维汇总**：按当前 settings + cachedInsight 动态拼接「摘要 · 代码 · 外网」
    ///      - 摘要：`vm.insight?.summaryMarkdown` 非空（说明用户至少生成过一次）；
    ///      - 代码：`settings.aiRepoContextEnabled == true` 且 contextMetadata 实际有
    ///        （上次确实 pack 成功 / 还在缓存里）；
    ///      - 外网：settings 当前允许 External Context（开关 + 私仓门控）且
    ///        `vm.insight?.externalContextMarkdown` 有缓存。
    ///   2. **三者都为 false**：完全不显示（README-only 是默认状态，无需占位）。
    ///
    /// 代码上下文降级原因只在 AI 摘要面板展示。对话页只回答“当前实际带了哪些上下文”，
    /// 不重复超限、网络失败等提示，避免同一问题在两个 Tab 反复出现。
    ///
    /// 为什么混用「settings 当前值」+「cachedInsight 实际有否」：
    ///   - settings 反映"用户当前意图"（即将翻译成 system prompt 的开关）；
    ///   - cachedInsight 反映"对话路径实际能拿到的物料"（决议 B=b2，对话不重新拉
    ///     外部搜索 HTTP，只读缓存）。
    ///   - 仅看 settings 会误报（关了 External Context 但缓存里还有 markdown：实际不会用，
    ///     状态行不该说带）；仅看缓存会漏报（用户开了代码开关但还没生成新摘要：
    ///     下条对话就会带 Code XML，状态行该说带）。
    ///
    /// 当用户在快捷菜单翻完开关 → settings.didSet → @Observable 触发 view 刷新 →
    /// 本行立即更新（无需等 chatVM 异步重算）。
    @ViewBuilder
    private var chatContextStatusRow: some View {
        if let vm = insightVM {
            summarizedStatusRow(vm: vm)
        }
    }

    /// 3 维汇总状态行。
    ///
    /// 2026-06-14 视觉对齐 repo 卡片：3 维由"text 拼字串 · 分隔符"改成 3 个独立 pill
    /// （capsule + 图标 + 文字），样式与 `UnifiedRepoRow.RepoCardInlineMetadataBadge`
    /// 完全一致（9pt semibold icon + 10pt semibold monospaced text + 5/2 padding +
    /// `secondary.opacity(0.10)` capsule + secondary 灰色），让"对话窗口下方的状态条"
    /// 与"列表卡片的元数据 pill"风格统一，用户对"灰色小胶囊 = 状态信号"的认知能直接
    /// 迁移。"📎 上下文："prefix 保留——单看 pill 行可能不知道这是干嘛，prefix 给一个
    /// 一秒能读懂的语义锚点。
    @ViewBuilder
    private func summarizedStatusRow(vm: RepoAIInsightViewModel) -> some View {
        let hasSummary = (vm.insight?.summaryMarkdown?.isEmpty == false)
        let hasCode = settings.aiRepoContextEnabled && vm.insight?.contextMetadata != nil
        let externalAllowed = ExternalSearchContextProvider.allowsExternalContext(
            repoIsPrivate: repo.isPrivate,
            enabled: settings.externalContextEnabled,
            allowPrivate: settings.externalSearchAllowPrivateRepos
        )
        let hasExternal = externalAllowed && (vm.insight?.externalContextMarkdown?.isEmpty == false)
        let hasExternalUnavailable = externalAllowed && vm.externalContextDegradationReason != nil && !hasExternal

        if hasSummary || hasCode || hasExternal || hasExternalUnavailable {
            HStack(spacing: 6) {
                Image(systemName: "paperclip")
                    .foregroundStyle(.secondary)
                Text("ai.assistant.chat.contextStatus.prefix")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                // pill 行——3 个维度按命中条件渲染，缺失维度不占位。pill 之间用 spacing 4
                // （与 RepoCardInlineMetadataBadge 在 repo 卡片底排连排时的间距一致）。
                //
                // 3 色语义化分布（2026-06-14 dong4j 反馈"统一灰底太单调"）：
                //   - 摘要 → 紫色（与 summaryHeader 的 sparkles 同色，项目内 AI 主色）
                //   - 代码 → 蓝色（代码语义经典色 + macOS accent 默认色）
                //   - 外网 → 绿色（globe / 互联网语义）
                // 三色都是 SwiftUI 系统色，在浅 / 深主题下都自适应不需要手写双套色。
                HStack(spacing: 4) {
                    if hasSummary {
                        contextStatusPill(
                            icon: "sparkles",
                            labelKey: "ai.assistant.chat.contextStatus.summary",
                            tint: .purple
                        )
                    }
                    if hasCode {
                        contextStatusPill(
                            icon: "doc.text.magnifyingglass",
                            labelKey: "ai.assistant.chat.contextStatus.code",
                            tint: .blue
                        )
                    }
                    if hasExternal {
                        dynamicContextStatusPill(
                            icon: "globe",
                            label: externalContextStatusLabel(vm: vm),
                            tint: .green,
                            help: externalContextStatusHelp(vm: vm)
                        )
                    } else if hasExternalUnavailable {
                        dynamicContextStatusPill(
                            icon: "globe.badge.exclamationmark",
                            label: String.l10n("ai.assistant.chat.contextStatus.externalUnavailable"),
                            tint: .orange,
                            help: vm.externalContextDegradationReason.map { String.l10n($0.bannerMessageKey) }
                        )
                    }
                }
            }
            // 顶 2pt + 输入框底 8pt = 10pt；底 6pt 作为窗口底边呼吸距。
            .padding(.horizontal, 20)
            .padding(.top, 2)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // 三者都为 false：返回隐含 EmptyView，配合外层 frame(maxHeight: 0) 完全不占位。
    }

    /// 单个 context 维度 pill（沿用 repo 卡片 `RepoCardInlineMetadataBadge` 的尺寸 /
    /// 字号 / padding / capsule 几何，但底色 + 前景从单色灰升级为 `tint` 驱动的彩色
    /// 语义标签）。
    ///
    /// 视觉规格：
    ///   - 9pt semibold icon + 10pt semibold monospaced text；
    ///   - 5pt horizontal / 2pt vertical padding（与 RepoCardInlineMetadataBadge 一致）；
    ///   - 前景（icon + text）= `tint`；
    ///   - 背景 capsule = `tint.opacity(0.15)`（比 banner 的 0.18 略轻，因 pill 面积小、
    ///     高 opacity 会让小 chip 过于刺眼）；
    ///   - `fixedSize(horizontal: true)` 防内容自适应引起布局抖动。
    ///
    /// 2026-06-14 演进：dong4j 反馈"3 个 pill 统一灰底太单调"，从原本的
    /// `Color.secondary.opacity(0.10)` + `.secondary` 前景升级为 tint 驱动的彩色方案。
    /// 不再与 `RepoCardInlineMetadataBadge` 视觉完全一致——repo 卡片底排 pill 是元数据
    /// 列表（语言 / star / fork），用一种灰色避免抢戏；本 chat 状态条 3 项是不同语义维度
    /// （AI 摘要 / 代码上下文 / 外部材料），彩色区分让用户一眼分辨"当前对话带了哪几路
    /// 上下文"。
    ///
    /// 不抽到 `Shared/Components` 共享：本视图局部用 3 次，复制 ~15 行实现成本低于打开
    /// API 边界的维护成本；如果未来还有第 4 个调用方再做一次 surgical 抽提到共享层。
    private func contextStatusPill(
        icon: String,
        labelKey: LocalizedStringKey,
        tint: Color
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
            Text(labelKey)
                .font(interfaceScale.font(.captionSmall, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(tint.opacity(0.15))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// 动态 context pill：label/help 已经由调用方用 `String.l10n` 或 `String(format:)`
    /// 渲染成最终文案，这里必须用 `Text(verbatim:)`，避免 provider 名称等动态内容被
    /// SwiftUI 当成本地化 key 再查一次。
    private func dynamicContextStatusPill(
        icon: String,
        label: String,
        tint: Color,
        help: String? = nil
    ) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
            Text(verbatim: label)
                .font(interfaceScale.font(.captionSmall, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(tint.opacity(0.15))
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(help ?? label)
    }

    private func externalContextStatusLabel(vm: RepoAIInsightViewModel) -> String {
        guard let sources = vm.insight?.externalContextSources, !sources.isEmpty else {
            return String.l10n("ai.assistant.chat.contextStatus.external")
        }
        let providers = Set(sources.map(\.provider))
        if settings.aggregateExternalContextSearchEnabled && settings.isProUser {
            return String(format: String.l10n("ai.assistant.chat.contextStatus.externalAggregateFormat"), providers.count, ExternalSearchProviderID.allCases.count)
        }
        if providers.count == 1, let provider = providers.first {
            return String(format: String.l10n("ai.assistant.chat.contextStatus.externalProviderFormat"), provider.displayName)
        }
        return String(format: String.l10n("ai.assistant.chat.contextStatus.externalProvidersFormat"), providers.count)
    }

    private func externalContextStatusHelp(vm: RepoAIInsightViewModel) -> String {
        guard let sources = vm.insight?.externalContextSources, !sources.isEmpty else {
            return String.l10n("ai.assistant.chat.contextStatus.external")
        }
        let counts = Dictionary(grouping: sources, by: \.provider)
            .map { provider, items in "\(provider.displayName): \(items.count)" }
            .sorted()
            .joined(separator: "\n")
        return counts.isEmpty ? externalContextStatusLabel(vm: vm) : counts
    }

    /// Y9.2 玻璃态主题适配：与 errorBanner 同款风格——背景 0.12 → 0.18 + strokeBorder。
    private func chatErrorBanner(message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                )
        )
    }
}

/// 摘要面板推荐标签的行底色。
///
/// 斑马纹让多条建议可扫；hover 用更高对比覆盖斑马，表达「光标正在这一行」。
enum AITagSuggestionRowChrome {
    static func background(rowIndex: Int, isHovered: Bool) -> Color {
        if isHovered {
            return Color.accentColor.opacity(0.10)
        }
        // 浓度对齐 RAG 工作台斑马纹：primary 极低透明，明暗主题都能扫出来。
        return rowIndex.isMultiple(of: 2)
            ? Color.clear
            : Color.primary.opacity(0.045)
    }

    /// 置信度用色阶扫读，阈值对齐 GitHub Lists 分组审核。
    /// 这是状态色而不是正文灰阶，所以不用 `.secondary`。
    static func confidenceColor(_ confidence: Double) -> Color {
        if confidence >= 0.9 { return .green }
        if confidence >= 0.7 { return .accentColor }
        return .orange
    }
}

/// 单条推荐标签。hover 状态必须放在独立 View 里，ForEach 闭包不能持有 `@State`。
private struct AITagSuggestionRow: View {
    let tag: AITagSuggestion
    let rowIndex: Int
    let isApplied: Bool
    let onApply: () -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(tag.name)
                    .font(interfaceScale.font(.bodyEmphasis, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(confidencePercentText)
                    .font(interfaceScale.font(.caption, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(AITagSuggestionRowChrome.confidenceColor(tag.confidence))
                // tag.name / tag.reason 是模型返回的原始字符串，无需本地化。
                Button(isApplied ? "ai.assistant.tags.applied" : "ai.assistant.tags.apply") {
                    onApply()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isApplied)
            }

            dashedRowDivider

            Text(tag.reason)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(AITagSuggestionRowChrome.background(rowIndex: rowIndex, isHovered: isHovered))
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                isHovered = hovering
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var confidencePercentText: String {
        "\(Int((max(0, min(tag.confidence, 1)) * 100).rounded()))%"
    }

    /// 名称行和描述行之间的虚线，避免两行糊成一块。
    /// 用单条 Path 而不是 1pt Rectangle 描边：后者四边都会画，看起来像实心细条。
    private var dashedRowDivider: some View {
        GeometryReader { proxy in
            Path { path in
                path.move(to: CGPoint(x: 0, y: 0.5))
                path.addLine(to: CGPoint(x: proxy.size.width, y: 0.5))
            }
            .stroke(
                Color.secondary.opacity(0.40),
                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [4, 3])
            )
        }
        .frame(height: 1)
        .accessibilityHidden(true)
    }
}

// MARK: - String helpers

private extension String {
    /// 与 RepoAIInsightViewModel.normalizedTagName 行为一致——
    /// 那个 extension 是 private，本文件需要同等规则匹配 `appliedTagNames`
    /// 集合时复制一份逻辑，避免破开既有 VM 的访问控制。
    var trimmingNormalized: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}

/// W4：prep step 在 UI 层的展示文案扩展。
///
/// 与 VM 里的 `PrepStep` raw 值一一对应；集中在此而非 VM 内，便于以后调整 UI 文案时
/// 不污染状态机本身。i18n key 必须与 `Localizable.xcstrings` 里的条目对齐。
extension PrepStep {
    /// SwiftUI `Text` 直接消费的 `LocalizedStringKey`（用于 `Text(step.displayKey)`）。
    var displayKey: LocalizedStringKey {
        switch self {
        case .resolvingBranch: return "ai.assistant.prep.step.resolvingBranch"
        case .downloadingArchive: return "ai.assistant.prep.step.downloadingArchive"
        case .packingContext: return "ai.assistant.prep.step.packingContext"
        }
    }

    /// VoiceOver / accessibility label 用的原生 String 文案（绕过 LocalizedStringKey，
    /// 因为 `accessibilityLabel` 接 `String`），返回用户语言下的 step 名。
    var displayName: String {
        switch self {
        case .resolvingBranch: return String.l10n("ai.assistant.prep.step.resolvingBranch")
        case .downloadingArchive: return String.l10n("ai.assistant.prep.step.downloadingArchive")
        case .packingContext: return String.l10n("ai.assistant.prep.step.packingContext")
        }
    }
}

extension RequestPrepStep {
    var displayKey: LocalizedStringKey {
        switch self {
        case .externalSearch: return "ai.assistant.prep.step.externalSearch"
        case .requestingLLM: return "ai.assistant.prep.step.requestingLLM"
        }
    }

    var displayName: String {
        switch self {
        case .externalSearch: return String.l10n("ai.assistant.prep.step.externalSearch")
        case .requestingLLM: return String.l10n("ai.assistant.prep.step.requestingLLM")
        }
    }
}

/// 统一笔记和 AI 面板的标题布局，同源同尺寸的 owner 头像可以共用缓存。
struct RepoPanelHeader<Actions: View>: View {
    let repo: Repo
    let title: LocalizedStringKey
    @ViewBuilder let actions: () -> Actions

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 10) {
            RemoteAvatar(
                urlString: repo.ownerAvatar ?? RepoAvatarURL.from(owner: repo.owner),
                size: StarcatTypography.iconLarge.pointSize,
                showBorder: false
            )
            .accessibilityHidden(true)

            Text(title)
                .font(interfaceScale.font(.panelTitle))
                .lineLimit(1)
                .help(title)

            Spacer(minLength: 12)

            actions()
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
    }
}

/// 笔记与 AI 浮层使用相同的操作顺序、点击热区和图标。
struct RepoPanelHeaderActions: View {
    let onClose: () -> Void
    var onOpenDetachedWindow: (() -> Void)? = nil
    var onToggleExpanded: (() -> Void)? = nil
    var isExpanded = false
    var isDetachDisabled = false
    var closeHelpKey: LocalizedStringKey = "common.close"

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 6) {
                actions
            }
        } else {
            actions
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if let onOpenDetachedWindow {
                iconButton(
                    "rectangle.on.rectangle",
                    help: "ai.assistant.inline.detach.help",
                    action: onOpenDetachedWindow
                )
                .disabled(isDetachDisabled)
            }
            if let onToggleExpanded {
                iconButton(
                    isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: isExpanded ? "ai.assistant.inline.resize.restore.help" : "ai.assistant.inline.resize.maximize.help",
                    action: onToggleExpanded
                )
            }
            SheetCloseButton(
                action: onClose,
                iconFont: .system(size: 16, weight: .medium),
                frameSize: 26,
                helpKey: closeHelpKey
            )
            .repoPanelHeaderControlSurface()
            .accessibilityLabel(Text(closeHelpKey))
        }
    }

    private func iconButton(
        _ icon: String,
        help: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(interfaceScale.font(.iconSmall, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .repoPanelHeaderControlSurface()
        .help(help)
        .accessibilityLabel(Text(help))
    }
}

/// 先移除旧正文，再淡入新正文，避免两份文字与原生编辑器快照重叠。
enum RepoPanelContentTransition {
    @MainActor
    static func replace(opacity: Binding<Double>, reduceMotion: Bool, update: () -> Void) async {
        var replacement = Transaction()
        replacement.disablesAnimations = true
        withTransaction(replacement) {
            update()
            opacity.wrappedValue = reduceMotion ? 1 : 0
        }

        guard !reduceMotion else { return }
        await Task.yield()
        withAnimation(.easeOut(duration: 0.12)) {
            opacity.wrappedValue = 1
        }
    }
}

private extension View {
    @ViewBuilder
    func repoPanelHeaderControlSurface() -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: Circle())
        } else {
            self
        }
    }
}
