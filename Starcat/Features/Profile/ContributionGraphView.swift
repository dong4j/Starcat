//
//  ContributionGraphView.swift
//  Starcat
//
//  GitHub 贡献草坪 SwiftUI 原生渲染（53 周 × 7 天）+ 可插拔贪吃蛇动画。
//  HOM-PROFILE 2026-06-05 引入，2026-06-05 v2 加贪吃蛇，
//  2026-06-05 v3 修复"草坪太窄"，
//  HOM-SNAKE-MODES 2026-06-05 v4 把蛇玩法抽成 SnakeAnimator 协议，
//  支持 dong4j 在 Settings 切换 6 种玩法（off / zigzag / greedy / multiMode /
//  foodChase / hilbert / multiSnake）。
//
//  设计动机：
//  - dong4j 希望"零第三方依赖、自动适配明暗主题"。
//  - 比 Platane/snk 输出 SVG 再渲染更优：原生 Canvas 一次绘制完成、矢量缩放、
//    `Color` 自动响应 colorScheme，无需备双 SVG。
//  - **贪吃蛇可插拔**（v4）：本 View 不再写死 zigzag 路径，改用 `SnakeAnimator`
//    协议；切换 settings.snakeStyle 后通过 onChange 重建 animator 即可。
//    各玩法实现见 `Features/Profile/SnakeAnimator/*.swift`。
//
//  布局：
//  - 53 列 × 7 行 = 一年草坪。每格 10pt 宽 × 14pt 高（矩形，非 GitHub 同款正方形），
//    间距 2 pt。
//  - sidebar 宽度 240-320，Canvas 自身按可用尺寸等比缩放（aspectRatio 保证不变形）。
//  - **关键约束**：草坪外层 frame 高度由 `aspectRatio` 自动算出，**禁止再用固定
//    heightScale**——否则 frame 高 ≠ Canvas 实际渲染高，多出来的空白会把 sidebar
//    下方"管理/趋势/活动"挤下去、进而遮住 List 顶部的分类（dong4j 2026-06-05 反馈）。
//  - 不显示星期/月份标签（sidebar 紧凑环境下省略）。
//  - 顶部一行：贡献总数 + "更新于 X 分前"，无右侧跳转按钮（头像已可点击跳转）。
//
//  颜色规范（与 GitHub 主页 1:1 对齐）：
//  - light 模式：#ebedf0 / #9be9a8 / #40c463 / #30a14e / #216e39
//  - dark  模式：#161b22 / #0e4429 / #006d32 / #26a641 / #39d353
//
//  蛇渲染细节：
//  - **蛇身**：每节 head 在前，尾部按 alpha 阶梯衰减；蛇头比格子稍大 1.2x 让它
//    "包住"目标格子，符合 snk 视觉。多条蛇并发时各自独立渲染。
//  - **吃格**：animator 返回的 eatenCells 集合内的格子渲染为 NONE 色，
//    模拟"被吃掉"。每轮重启时由 animator 自己控制是否清空（zigzag/greedy 等不清，
//    新一轮通过 currentStep nil → 完整草坪回归）。
//  - **食物**（FoodChase 专属）：在 foodCells 集合的格子叠一层脉冲高亮。
//  - **reduceMotion**：完全跳过蛇，只静态显示草坪——前庭敏感用户优先。
//
//  关键约束：
//  - `Canvas` 在 List/ScrollView 中要给定 `frame(height:)` 否则尺寸坍缩。
//  - 不要加 `drawingGroup()`：Canvas 本身是 immediate 模式，再叠 MTL renderer 反而拖慢。
//  - 草坪由后台任务驱动，不会因 AppKit 窗口失焦自动停表；不可见和 Sheet 暂停由宿主传入。
//

import AppKit
import SwiftUI

/// 贡献草坪渲染视图。
///
/// 用法：
/// ```swift
/// ContributionGraphView(
///     payload: service.payload,
///     isLoading: service.isLoading,
///     lastFetchedAt: service.lastFetchedAt,
///     login: user.login
/// )
/// ```
/// 草坪局部视觉样式。默认值保持所有既有调用不变，Owner Dark 仅提高空格子的可辨识度。
enum ContributionGraphStyle: Equatable, Sendable {
    case standard
    case ownerCardDark
}

struct ContributionGraphView: View {

    /// 贡献数据；nil 时显示占位（首次加载未完成）。
    let payload: ContributionCalendarPayload?

    /// 是否处于加载中（用于占位骨架颜色微调，避免空白突兀）。
    var isLoading: Bool = false

    /// 上次成功加载时间戳；用于显示 "更新于 X 分前"。nil 表示从未成功加载过。
    var lastFetchedAt: Date?

    /// 单日明细使用的 GitHub 登录名。
    var login: String?

    /// 调色板只影响后台位图渲染，不改变草坪的动态固有高度。
    var style: ContributionGraphStyle = .standard

    /// 仅侧栏提供范围、玩法与逐日悬停入口，资料卡继续作为只读内容。
    var allowsStyleCycling: Bool = false
    var detailService: ContributionService?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    /// Sheet 不会让宿主窗口失去前台状态，不能依赖 TimelineView 自动停表。
    /// 宿主明确暂停时改画静态草坪，彻底卸掉 display-link 更新。
    @Environment(\.starcatContinuousAnimationsPaused) private var continuousAnimationsPaused
    /// 相对时间 helper 需要显式 `\.locale`，否则 formatter 会回到系统语言。
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    /// HOM-SNAKE-MODES：读取用户选的玩法。
    @Environment(AppSettings.self) private var settings

    /// 后台动画驱动：定时计算帧 + CGContext 渲染 CGImage，主线程只读 frameImage 显示。
    /// 动画的重活（371 格 + 蛇身 + 食物）都在后台队列，切换模块/分类时不再掉帧。
    @State private var renderService = SnakeRenderService()

    /// 只淡化草坪位图，标题、点击区域和后台服务身份保持稳定。
    @State private var isGridVisible = true
    @State private var isStyleFadingOut = false
    @State private var isAwaitingStyleFrame = false
    /// 侧栏首次显示与切换账号默认展示90天，首帧布局也必须与所选范围一致。
    @State private var selectedRange: ContributionGraphRange = .recent90
    /// 旧位图淡出后才交接布局，防止年度图片先被压进两行网格。
    @State private var renderedRange: ContributionGraphRange = .recent90
    @State private var hoveredPosition: GridPosition?
    @State private var isInspecting = false
    @State private var isRangeHovered = false
    /// 信息面板的第一次出现时机。方格描边不走这里，仍然跟手。
    @State private var tooltipReveal = ContributionTooltipReveal()

    /// 资料卡的汇总仍为年度数据，网格和动画必须使用同一年度范围。
    private var displayedRange: ContributionGraphRange {
        allowsStyleCycling ? renderedRange : .year
    }

    private var rangeSwitchHint: String {
        guard let days = selectedRange.next.dayCount else {
            return String.l10n("contribution.range.showYear")
        }
        return String(
            format: String.l10n("contribution.range.showDays"), locale: locale,
            days.formatted(.number.locale(locale))
        )
    }

    private var summaryText: String {
        if let days = selectedRange.dayCount {
            let count = ContributionGrid(payload: payload, range: selectedRange).totalContributions
            return String(
                format: String.l10n("contribution.range.daysCount"), locale: locale,
                days.formatted(.number.locale(locale)), count.formatted(.number.locale(locale))
            )
        }
        return String(
            format: String.l10n("contribution.range.yearCount"), locale: locale,
            (payload?.totalContributions ?? 0).formatted(.number.locale(locale))
        )
    }

    var body: some View {
        let grid = ContributionGrid(payload: payload, range: displayedRange)
        let day = hoveredPosition.flatMap { grid.day(at: $0) }
        let dayDetail = detail(for: day)
        VStack(alignment: .leading, spacing: 6) {
            headerRow

            // 各范围共用原年度比例的容器；浮层只做 overlay，不能改变草坪布局和命中区域。
            GeometryReader { proxy in
                let geometry = ContributionGraphGeometry(
                    layout: displayedRange.layout, containerSize: proxy.size
                )
                gridContent(grid: grid)
                    .frame(width: geometry.gridRect.width, height: geometry.gridRect.height)
                    .position(x: geometry.gridRect.midX, y: geometry.gridRect.midY)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard allowsStyleCycling, isGridVisible else { return }
                        switch phase {
                        case .active(let point):
                            let position = geometry.inspectionPosition(
                                at: point, in: grid, previous: hoveredPosition
                            )
                            if position != hoveredPosition {
                                hoveredPosition = position
                            }
                            // 描边立刻跟上。面板和「停下贪吃蛇、露出完整草坪」共用第一次进入的等待。
                            let isInside = position != nil
                            if isInside != tooltipReveal.isTracking {
                                tooltipReveal.pointer(isInside: isInside)
                            }
                            if !isInside {
                                isInspecting = false
                            } else if tooltipReveal.isReady {
                                isInspecting = true
                            }
                        case .ended:
                            stopInspection()
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if let hoveredPosition, day != nil {
                            let rect = geometry.rect(at: hoveredPosition)
                            RoundedRectangle(cornerRadius: displayedRange == .year ? 1 : 3)
                                .strokeBorder(.primary.opacity(0.8), lineWidth: 1)
                                .frame(width: rect.width, height: rect.height)
                                .position(x: rect.midX, y: rect.midY)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .background {
                        ContributionTooltipPresenter(
                            cell: isGridVisible && tooltipReveal.isReady && day != nil
                                ? hoveredPosition.map(geometry.rect(at:)) : nil
                        ) {
                            if let day {
                                let palette = ContributionPalette.palette(for: colorScheme, style: style)
                                ContributionTooltipCard(
                                    metrics: ContributionTooltipMetrics(
                                        day: day, maximumCount: payload?.maximumCount ?? 0, grid: grid, locale: locale
                                    ),
                                    color: palette.tooltipColor(for: day.contributionLevel, scheme: colorScheme),
                                    detail: dayDetail
                                )
                            }
                        }
                        .allowsHitTesting(false)
                    }
            }
                .opacity(isGridVisible ? 1 : 0)
                .allowsHitTesting(isGridVisible)
                .accessibilityHidden(!isGridVisible)
                .aspectRatio(
                    SnakeFrameRenderer.Layout.standard.size.width / SnakeFrameRenderer.Layout.standard.size.height,
                    contentMode: .fit
                )
        }
        .opacity(isLoading && payload == nil ? 0.6 : 1.0)
        .task(id: login) {
            if let login { detailService?.load(login: login, activityRange: selectedRange) }
        }
        // pendingGeneration 就是这一次等待的身份。离开草坪会把它归零，从而取消还没到期的等待。
        .task(id: tooltipReveal.pendingGeneration) {
            let generation = tooltipReveal.pendingGeneration
            guard generation != 0 else { return }
            try? await Task.sleep(for: ContributionTooltipReveal.initialDelay)
            guard !Task.isCancelled else { return }
            tooltipReveal.delayElapsed(generation: generation)
            // 和面板同一时刻停下贪吃蛇。等待期间蛇继续走，路过不会整片闪成完整草坪。
            if tooltipReveal.isReady {
                isInspecting = true
            }
        }
        // v4 HOM-SNAKE-MODES：根据玩法 / 数据变化重建 animator
        .onAppear { rebuildAnimator() }
        .onChange(of: settings.snakeStyle) { _, _ in transitionToSelectedStyle() }
        .onChange(of: selectedRange) { _, range in
            if let login { detailService?.load(login: login, activityRange: range) }
            transitionToSelectedStyle()
        }
        .onChange(of: isInspecting) { _, _ in rebuildAnimator() }
        .onChange(of: continuousAnimationsPaused) { _, paused in
            if paused && isStyleFadingOut {
                // 淡出期间暂不重建画面，但不可见时不能等转场结束才停后台任务。
                renderService.stop()
            } else {
                rebuildAnimator()
            }
        }
        .onChange(of: renderService.readyRevision) { _, _ in
            guard isAwaitingStyleFrame, !isStyleFadingOut else { return }
            isAwaitingStyleFrame = false
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.12)) {
                isGridVisible = true
            }
        }
        .onChange(of: reduceMotion) { _, _ in
            isStyleFadingOut = false
            isAwaitingStyleFrame = false
            isGridVisible = true
            rebuildAnimator()
        }
        // payload 从 nil → 有数据时也要重建，让 greedy / foodChase / multiSnake 拿到真实 weeks
        .onChange(of: payload) { _, _ in
            hoveredPosition = nil
            // 数据换了就结束这一次查看。下一次进入重新等待，蛇也先恢复。
            tooltipReveal.pointer(isInside: false)
            isInspecting = false
            rebuildAnimator()
        }
        .onChange(of: login) { _, _ in
            stopInspection()
            selectedRange = .recent90
            rebuildAnimator()
        }
        // 明暗主题切换时也要重建：草坪是 CGContext 后台渲染成 CGImage 的，
        // 配色在 configure 时按 colorScheme 固化，不随主题切换自动更新，否则明亮主题下仍显示暗色格子。
        .onChange(of: colorScheme) { _, _ in rebuildAnimator() }
        .onChange(of: style) { _, _ in rebuildAnimator() }
        .onDisappear {
            // 退场后使尚未完成的淡出回调失效；再次出现时仍由 onAppear 恢复同一个服务。
            isStyleFadingOut = false
            isAwaitingStyleFrame = false
            isGridVisible = true
            stopInspection()
            renderService.stop()
        }
    }

    /// 结束这一次查看。下一次从草坪外进来会重新等待，不会接着上一次的面板。
    private func stopInspection() {
        hoveredPosition = nil
        isInspecting = false
        tooltipReveal.pointer(isInside: false)
    }

    /// 淡出完成后才读取最新设置，连续点击不会排队播放已经过时的玩法。
    private func transitionToSelectedStyle() {
        stopInspection()
        guard !reduceMotion else {
            rebuildAnimator()
            return
        }
        guard !isStyleFadingOut else { return }
        isStyleFadingOut = true
        withAnimation(.easeOut(duration: 0.12), completionCriteria: .removed) {
            isGridVisible = false
        } completion: {
            guard isStyleFadingOut else { return }
            isStyleFadingOut = false
            isAwaitingStyleFrame = true
            rebuildAnimator()
        }
    }

    /// 根据当前 settings.snakeStyle + payload 重建 animator 并驱动后台渲染。
    /// 频次很低（用户切换 / 数据到位），每次 init 可能要做几十毫秒的预计算（greedy 最重），
    /// 但仍在主线程能容忍范围；避免在 frame(at:) 这种每帧路径上做重活。
    private func rebuildAnimator() {
        // 数据或主题在淡出期间到达时，也等旧画面退完再使用最新输入重建。
        guard !isStyleFadingOut else { return }
        renderedRange = selectedRange
        // 查日数据时显示真实底图，时机和信息面板相同：第一次进入先等，格子之间不再等。
        // 离开整个网格后恢复当前玩法。
        let shouldAnimate = !reduceMotion && !continuousAnimationsPaused && !isInspecting
        let animator = shouldAnimate ? SnakeAnimatorFactory.make(
            style: settings.snakeStyle, payload: payload, range: displayedRange
        ) : nil
        renderService.configure(
            animator: animator,
            payload: payload,
            colorScheme: colorScheme,
            style: style,
            range: displayedRange
        )
    }

    // MARK: - Header

    /// 顶部一行：左侧"近一年贡献 X 次"，右侧"更新于 X 分前"。
    ///
    /// dong4j 2026-06-05 反馈：去掉右上角跳转链接图标（头像已可点击跳转）；
    /// 加"更新于 X 分前"但 i18n 要简短。使用 `RelativeTimeText` 统一兜底近实时边界，
    /// 避免刷新瞬间显示没有意义的"0 秒后"。
    /// 加 `clock` 图标省去 "更新于"/"Updated" 文字前缀，更紧凑。
    @ViewBuilder
    private var headerRow: some View {
        HStack(spacing: 6) {
            if payload != nil, allowsStyleCycling {
                Button {
                    selectedRange = selectedRange.next
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: summaryText)
                            .lineLimit(1)
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 8))
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isRangeHovered ? .primary : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .onHover { isRangeHovered = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isRangeHovered)
                .help(Text(verbatim: rangeSwitchHint))
                .accessibilityHint(Text(verbatim: rangeSwitchHint))
            } else if let count = payload?.totalContributions {
                // 2026-06-16 i18n root cause #3:`String(localized:)` 在 macOS 上的
                // `locale:` 参数仅用于 plural/number/date 格式化,**不**用于选 lproj
                // (实测硬编码 `Locale("en")` 也返回中文)。改用 `String.l10n(_:)`
                // wrapper 直接走 LocaleStore 选 lproj 子 bundle 查表。
                // 详见 `Starcat/Shared/Utilities/L10n.swift` 顶部注释。
                Text(String(format: String.l10n("contribution.totalCount"), count))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("contribution.title")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if let lastFetchedAt {
                // 图标 + 相对时间双 view 组合，整体作为"更新时间戳"展示。
                // `.relative` 在 SwiftUI 5 上会自动选 narrow/short 风格（按 locale）。
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                        .font(.system(size: 9))
                    Text(verbatim: RelativeTimeText.pastEvent(lastFetchedAt, locale: locale, unitsStyle: .abbreviated))
                        .monospacedDigit()
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .help(Text("contribution.lastUpdated"))
            }
        }
    }

    // MARK: - 草坪 + 蛇身显示

    /// 草坪 + 蛇身合成视图。
    ///
    /// 帧由后台 `SnakeRenderService` 用 CGContext 渲染成 CGImage，这里只做 Image 显示，
    /// 避免每帧 371 格重绘占用主线程导致切换模块/分类时动画掉帧。
    /// 外层 aspectRatio 保证 Image 与 intrinsicSize 等比缩放。
    @ViewBuilder
    private func gridContent(grid: ContributionGrid) -> some View {
        // 只有这个叶子 View 读取 `frameImage`。把 Observation 依赖隔离在这里后，
        // 每帧发布不会让上方标题、相对时间和整张贡献卡片一起重算。
        if allowsStyleCycling {
            Button {
                // 与设置页共用枚举顺序，末项回到关闭；直接写设置以同步并保存选择。
                let nextStyle = SnakeStyle.allCases
                    .drop(while: { $0 != settings.snakeStyle })
                    .dropFirst()
                    .first ?? .off
                settings.snakeStyle = nextStyle
            } label: {
                SnakeFrameImageView(renderService: renderService)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("settings.snakeStyle.title"))
            .accessibilityValue(Text(LocalizedStringKey(settings.snakeStyle.displayNameKey)))
            .accessibilityChildren {
                ForEach(grid.allPositions, id: \.self) { position in
                    if let day = grid.cell(at: position) {
                        Text(verbatim: "\(dateText(day)) — \(dayCountText(day))")
                    }
                }
            }
        } else {
            SnakeFrameImageView(renderService: renderService)
                .help(payload != nil ? Text("contribution.hoverHint") : Text("contribution.loading"))
        }
    }

    private func detail(for day: ContributionDay?) -> ContributionTooltipDetail {
        guard isGridVisible, let day else { return .unavailable }
        if day.contributionCount == 0 { return .loaded(.empty) }
        guard let login, let detailService else { return .unavailable }
        if let activity = detailService.cachedDayActivity(login: login, day: day) { return .loaded(activity) }
        return detailService.isPrefetchingDayActivity ? .loading : .unavailable
    }

    private func dayCountText(_ day: ContributionCalendarPayload.Day) -> String {
        String(
            format: String.l10n("contribution.day.count"), locale: locale,
            day.contributionCount.formatted(.number.locale(locale))
        )
    }

    private func dateText(_ day: ContributionCalendarPayload.Day) -> String {
        let format = Date.FormatStyle(
            locale: locale,
            calendar: Calendar(identifier: .gregorian),
            timeZone: TimeZone(secondsFromGMT: 0)!
        ).year().month(.abbreviated).day().weekday(.abbreviated)
        return day.calendarDate.formatted(format)
    }
}

/// 概览不依赖明细请求，失败也不丢失日期、总数和日均。
enum ContributionTooltipDetail: Equatable {
    case loading
    case loaded(ContributionDayActivity)
    case unavailable

    var activity: ContributionDayActivity? {
        if case .loaded(let value) = self { return value }
        return nil
    }
}

/// 卡片宽度和明细行高在日期及加载状态间保持稳定。
struct ContributionTooltipCard: View {
    let metrics: ContributionTooltipMetrics
    let color: Color
    var detail: ContributionTooltipDetail = .loading

    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        VStack(alignment: .leading, spacing: interfaceScale.scaled(8)) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: metrics.dateText)
                Spacer()
                Text(verbatim: metrics.weekdayText)
            }
            .font(interfaceScale.font(.caption))
            .monospacedDigit()
            .foregroundStyle(.secondary)

            HStack(spacing: interfaceScale.scaled(6)) {
                RoundedRectangle(cornerRadius: interfaceScale.scaled(2))
                    .fill(color)
                    .frame(width: interfaceScale.scaled(7), height: interfaceScale.scaled(7))
                Text(verbatim: metrics.countPlaceholder)
                    .hidden()
                    .overlay(alignment: .trailing) {
                        Text(verbatim: metrics.countText)
                    }
                    .font(interfaceScale.font(.workspaceTitle, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text("contribution.day.unit")
                    .font(interfaceScale.font(.body))
                    .foregroundStyle(.secondary)
            }

            if let comparison = metrics.comparison {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: formatted("contribution.day.average", comparison.dayCount, comparison.average))
                    Spacer(minLength: 8)
                    if let ratio = comparison.ratio {
                        Text(verbatim: formatted("contribution.day.averageRatio", ratio))
                            .fontWeight(.semibold)
                            .foregroundStyle(.primary)
                    }
                }
                .font(interfaceScale.font(.captionSmall))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }

            Divider()
            breakdown
        }
        .lineLimit(1)
        .padding(.horizontal, interfaceScale.scaled(10))
        .padding(.vertical, interfaceScale.scaled(12))
        .frame(width: interfaceScale.scaled(240))
        .fixedSize(horizontal: false, vertical: true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var breakdown: some View {
        let activity = detail.activity
        return VStack(alignment: .leading, spacing: interfaceScale.scaled(7)) {
            HStack {
                Text(LocalizedStringKey(
                    detail == .unavailable ? "contribution.day.unavailable" : "contribution.day.breakdown"
                ))
                Spacer()
                if detail == .loading {
                    if reduceMotion {
                        Text(verbatim: "…")
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                } else if let activity, activity.unclassifiedCount > 0 {
                    Text(verbatim: formatted(
                        "contribution.day.unclassified", activity.unclassifiedCount.formatted(.number.locale(locale))
                    ))
                }
            }
            .font(interfaceScale.font(.captionSmall))
            .foregroundStyle(.secondary)
            .frame(height: interfaceScale.scaled(16))

            activityRow("insights.repo.activity.commits", count: activity?.commits)
            activityRow("insights.repo.activity.pullRequests", count: activity?.pullRequests)
            activityRow("contribution.day.review", count: activity?.reviews)
            activityRow("insights.repo.activity.issues", count: activity?.issues)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: detail)
    }

    private func activityRow(_ label: LocalizedStringKey, count: Int32?) -> some View {
        let share = count.flatMap { detail.activity?.share(of: $0) }
        return VStack(alignment: .leading, spacing: interfaceScale.scaled(3)) {
            HStack(alignment: .firstTextBaseline, spacing: interfaceScale.scaled(6)) {
                Text(label)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                Text(verbatim: count?.formatted(.number.locale(locale)) ?? "—")
                    .fontWeight(.semibold)
                Text(verbatim: share?.formatted(.percent.precision(.fractionLength(0)).locale(locale)) ?? "—")
                    .foregroundStyle(.secondary)
                    .frame(width: interfaceScale.scaled(36), alignment: .trailing)
            }
            .font(interfaceScale.font(.caption))
            .monospacedDigit()
            Capsule()
                .fill(.primary.opacity(0.08))
                .frame(height: interfaceScale.scaled(3))
                .overlay(alignment: .leading) {
                    GeometryReader { track in
                        Capsule()
                            .fill(color)
                            .frame(width: track.size.width * (share ?? 0))
                    }
                }
        }
    }

    private func formatted(_ key: String, _ values: CVarArg...) -> String {
        String(format: String.l10n(key), locale: locale, arguments: values)
    }
}

/// 贡献草坪信息面板的第一次出现时机。
///
/// 光标从草坪外进入时先等 `initialDelay`，过滤从菜单移到头像这种路过。
/// 等待期间换格不重新计时，到点同时打开信息面板并停下贪吃蛇，露出被吃掉的绿色格子。
/// 面板出现之后，格子之间马上更新，蛇保持停下。离开整片草坪立刻收起并恢复蛇，下次进入再等一次。
///
/// `pendingGeneration` 只增不减，并交给 SwiftUI `.task(id:)`。离开时归零会取消未到期的等待；
/// 更早那次等待即使晚到，代数对不上也不能把面板打开。
/// 这段等待是误触过滤，不是装饰动画，减少动态效果时仍然保留。
struct ContributionTooltipReveal: Equatable, Sendable {
    static let initialDelay: Duration = .milliseconds(300)

    private(set) var isReady = false
    /// 非 0 表示正在等第一次展示。
    private(set) var pendingGeneration: UInt = 0
    private var nextGeneration: UInt = 0

    /// 这一次查看还没结束：面板已经显示，或第一次延迟还没到。
    var isTracking: Bool { isReady || pendingGeneration != 0 }

    mutating func pointer(isInside: Bool) {
        guard isInside else {
            guard isTracking else { return }
            isReady = false
            pendingGeneration = 0
            return
        }
        guard !isTracking else { return }
        nextGeneration &+= 1
        pendingGeneration = nextGeneration
    }

    /// 只有代数仍是当前这一次等待时才展示。离开或已经展示过的代数直接丢掉。
    mutating func delayElapsed(generation: UInt) {
        guard generation != 0, generation == pendingGeneration else { return }
        pendingGeneration = 0
        isReady = true
    }
}

/// 系统子面板可越过主窗上边缘，避免紧贴标题栏的草坪方格总是被迫向下弹出。
///
/// 面板跟随宿主窗口排序且不接收鼠标事件。SwiftUI 环境跨宿主传递，语言、主题和字号保持一致。
@MainActor
private struct ContributionTooltipPresenter<Content: View>: NSViewRepresentable {
    let cell: CGRect?
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onGeometryChange = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.position(from: view)
        }
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        context.coordinator.update(
            from: nsView, cell: cell, content: AnyView(content()), environment: context.environment
        )
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        nsView.onGeometryChange = nil
        coordinator.detach()
    }

    /// 同一个宿主在相邻日期间复用；位置直接更新，不给高频鼠标移动叠加位移动画。
    @MainActor
    final class Coordinator {
        private var panel: NSPanel?
        private var hostingView: NSHostingView<AnyView>?
        private var cell: CGRect?
        private var placement: ContributionTooltipGeometry?
        private var content = AnyView(EmptyView())
        private var environment = EnvironmentValues()

        func update(from anchor: AnchorView, cell: CGRect?, content: AnyView, environment: EnvironmentValues) {
            self.cell = cell
            guard cell != nil else {
                hide()
                hostingView?.rootView = AnyView(EmptyView())
                return
            }
            self.content = content
            self.environment = environment
            if let hostingView {
                hostingView.rootView = rootView()
            } else {
                let view = NSHostingView(rootView: rootView())
                view.sizingOptions = [.intrinsicContentSize]
                view.safeAreaRegions = []
                view.setAccessibilityHidden(true)
                hostingView = view

                let panel = NSPanel(
                    contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: false
                )
                panel.backgroundColor = .clear
                panel.isOpaque = false
                panel.hasShadow = true
                panel.animationBehavior = .none
                panel.ignoresMouseEvents = true
                panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
                panel.contentView = view
                self.panel = panel
            }
            position(from: anchor)
        }

        /// 先换算到屏幕，再使用方格所在显示器的可用范围决定方向。
        func position(from anchor: AnchorView) {
            guard let cell, let panel, let hostingView, let parent = anchor.window,
                  parent.isKeyWindow, parent.isVisible, parent.attachedSheet == nil else {
                hide()
                return
            }
            let screenCell = parent.convertToScreen(anchor.convert(cell, to: nil))
            let center = CGPoint(x: screenCell.midX, y: screenCell.midY)
            let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? parent.screen
            guard let screen, let next = ContributionTooltipGeometry(
                cell: screenCell, size: hostingView.fittingSize, within: screen.visibleFrame
            ) else {
                hide()
                return
            }

            if placement?.arrowX != next.arrowX || placement?.isAbove != next.isAbove {
                placement = next
                hostingView.rootView = rootView()
                panel.invalidateShadow()
            }
            panel.setFrame(next.frame, display: panel.isVisible)
            if panel.parent !== parent {
                panel.parent?.removeChildWindow(panel)
                parent.addChildWindow(panel, ordered: .above)
                panel.orderFront(nil)
            }
        }

        private func rootView() -> AnyView {
            AnyView(ContributionTooltipBubble(
                content: content, arrowX: placement?.arrowX, isAbove: placement?.isAbove ?? true
            )
            .appLocaleEnvironment()
            .environment(\.self, environment))
        }

        private func hide() {
            guard let panel, panel.parent != nil else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }

        func detach() {
            hide()
            panel = nil
            hostingView = nil
            cell = nil
        }
    }

    /// 坐标与 SwiftUI 的左上原点保持一致；探针自身完全不参与鼠标命中。
    @MainActor
    final class AnchorView: NSView {
        var onGeometryChange: (() -> Void)?

        override var isFlipped: Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            NotificationCenter.default.removeObserver(self)
            guard let newWindow else { return }
            for name in [
                NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                NSWindow.didChangeScreenNotification, NSWindow.didResignKeyNotification,
                NSWindow.didBecomeKeyNotification
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowGeometryChanged(_:)), name: name, object: newWindow
                )
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onGeometryChange?()
        }

        override func layout() {
            super.layout()
            onGeometryChange?()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        @objc private func windowGeometryChanged(_ notification: Notification) {
            onGeometryChange?()
        }
    }
}

/// 圆角卡片和箭头共用一个轮廓，避免箭头根部出现描边接缝。
private struct ContributionTooltipBubble: View {
    let content: AnyView
    let arrowX: CGFloat?
    let isAbove: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let outline = Outline(arrowX: arrowX, isAbove: isAbove)
        content
            .padding(isAbove ? .bottom : .top, ContributionTooltipGeometry.arrowHeight)
            .background { outline.fill(StarcatSurface.panel(colorScheme: colorScheme)) }
            .overlay { outline.stroke(.primary.opacity(0.12), lineWidth: 1) }
    }

    private struct Outline: Shape {
        let arrowX: CGFloat?
        let isAbove: Bool

        func path(in rect: CGRect) -> Path {
            let arrowHeight = ContributionTooltipGeometry.arrowHeight
            let cornerRadius: CGFloat = 11
            let halfBase: CGFloat = 7
            let body = CGRect(
                x: rect.minX, y: rect.minY + (isAbove ? 0 : arrowHeight),
                width: rect.width, height: rect.height - arrowHeight
            )
            let tipX = arrowX ?? rect.midX
            let baseInset = cornerRadius + halfBase
            let baseX = min(max(tipX, rect.minX + baseInset), rect.maxX - baseInset)
            let baseY = isAbove ? body.maxY - 1 : body.minY + 1
            let arrow = Path { path in
                path.move(to: CGPoint(x: baseX - halfBase, y: baseY))
                path.addLine(to: CGPoint(x: tipX, y: isAbove ? rect.maxY : rect.minY))
                path.addLine(to: CGPoint(x: baseX + halfBase, y: baseY))
                path.closeSubpath()
            }
            return RoundedRectangle(cornerRadius: cornerRadius).path(in: body).union(arrow)
        }
    }
}

/// 动画帧最小观察边界：只替换 CGImage，不把 10~12 FPS 的更新扩散到父视图。
private struct SnakeFrameImageView: View {
    let renderService: SnakeRenderService

    @ViewBuilder
    var body: some View {
        if let image = renderService.frameImage {
            // 后台已经用 CGContext 渲染好一帧（草坪 + 蛇身 + 食物），主线程只显示图片。
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
        } else {
            // 首次渲染前：透明占位，保持 aspectRatio 高度不变。
            Color.clear
        }
    }
}

// MARK: - 颜色调色板

/// 贡献草坪颜色调色板（5 档 × 2 主题）。
///
/// 亮色沿用 GitHub 色板。暗色提亮低档绿，使小方块在侧栏与悬浮卡上都能辨识。
struct ContributionPalette {
    let none: Color
    let noneBorder: Color?
    let l1: Color
    let l2: Color
    let l3: Color
    let l4: Color

    /// 既有分享卡主题无需边框；默认 nil 保持原渲染，仅 Owner Dark 显式传入描边色。
    init(
        none: Color,
        noneBorder: Color? = nil,
        l1: Color,
        l2: Color,
        l3: Color,
        l4: Color
    ) {
        self.none = none
        self.noneBorder = noneBorder
        self.l1 = l1
        self.l2 = l2
        self.l3 = l3
        self.l4 = l4
    }

    func color(for level: ContributionLevel) -> Color {
        switch level {
        case .none:            return none
        case .firstQuartile:   return l1
        case .secondQuartile:  return l2
        case .thirdQuartile:   return l3
        case .fourthQuartile:  return l4
        }
    }

    func tooltipColor(for level: ContributionLevel, scheme: ColorScheme) -> Color {
        scheme == .dark && level == .none ? .secondary : color(for: level)
    }

    static let light = ContributionPalette(
        none: Color(hex6: 0xebedf0),
        noneBorder: nil,
        l1:   Color(hex6: 0x9be9a8),
        l2:   Color(hex6: 0x40c463),
        l3:   Color(hex6: 0x30a14e),
        l4:   Color(hex6: 0x216e39)
    )

    static let dark = ContributionPalette(
        none: Color(hex6: 0x373e47),
        noneBorder: nil,
        l1:   Color(hex6: 0x369e62),
        l2:   Color(hex6: 0x43b875),
        l3:   Color(hex6: 0x5cd485),
        l4:   Color(hex6: 0x88e9a6)
    )

    /// Owner Dark 的空格子有描边，便于从卡片底色里区分独立方格。
    static let ownerCardDark = ContributionPalette(
        none: dark.none,
        noneBorder: Color(hex6: 0x4a535f),
        l1: dark.l1,
        l2: dark.l2,
        l3: dark.l3,
        l4: dark.l4
    )

    static func palette(
        for scheme: ColorScheme,
        style: ContributionGraphStyle = .standard
    ) -> ContributionPalette {
        if scheme == .dark, style == .ownerCardDark {
            return .ownerCardDark
        }
        return scheme == .dark ? .dark : .light
    }
}

// MARK: - Color hex 便捷构造

/// 6 位 RGB hex int 构造 Color。
///
/// 之所以不复用项目里已有的 `Color(hex: String)` 扩展，是因为那个返回 Color? 并需要解析字符串；
/// 这里固定 6 位 RGB int 是编译期常量，更省运行时开销。
private extension Color {
    init(hex6: UInt32) {
        let r = Double((hex6 >> 16) & 0xFF) / 255.0
        let g = Double((hex6 >> 8) & 0xFF) / 255.0
        let b = Double(hex6 & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }
}

// MARK: - Sidebar 隔离宿主

/// Sidebar 贡献草坪独立分区 — **与 Activity / Manage / Trending 选中态零耦合**。
///
/// Activity 切分类时 `SidebarView` 会因 `currentActivityTintColor` 重算 body，但草坪只
/// 订阅 `ContributionService` + 用户 login + snakeStyle 等；内层宿主不读取 Activity 字段，
/// 避免把侧栏选中态传入草坪绘制边界。
///
/// 固定 `.id("sidebar-contribution-graph")` 由 `SidebarView` 挂载，保证 SwiftUI identity 稳定。
struct SidebarContributionGraphSection: View {

    @Environment(ContributionService.self) private var contributionService
    @Environment(AuthSession.self) private var authSession
    @Environment(UserProfileService.self) private var userProfileService
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    var body: some View {
        if case .authenticated(let user) = authSession.state {
            EquatableContributionGraphHost(
                login: user.login,
                payload: contributionService.payload,
                isLoading: contributionService.isLoading,
                lastFetchedAt: contributionService.lastFetchedAt,
                snakeStyle: settings.snakeStyle,
                colorScheme: colorScheme,
                localeID: locale.identifier,
                detailService: contributionService
            )
            .padding(.horizontal, 14)
            // 语言条下方热区已留 6pt，这里只补 2pt，保持两区紧凑衔接。
            .padding(.top, 2)
            // 2026-06-05 v3 follow-up：dong4j 反馈"管理/趋势/活动 再上移 1/3"。
            // 原 .bottom 8 + rootNavigationBar.top 10 = 18pt 间距，减 1/3 → 12pt。
            // 拆成 bottom 4 + top 8 = 12pt，对称收缩、视觉更聚拢。
            .padding(.bottom, 4)
            .task(id: user.login) {
                userProfileService.load(login: user.login)
            }
        }
    }
}

/// 贡献草坪宿主：集中传入草坪渲染需要的外部状态，避免外层容器直接展开绘制细节。
private struct EquatableContributionGraphHost: View {

    let login: String
    let payload: ContributionCalendarPayload?
    let isLoading: Bool
    let lastFetchedAt: Date?
    let snakeStyle: SnakeStyle
    let colorScheme: ColorScheme
    let localeID: String
    let detailService: ContributionService

    var body: some View {
        ContributionGraphView(
            payload: payload,
            isLoading: isLoading,
            lastFetchedAt: lastFetchedAt,
            login: login,
            allowsStyleCycling: true,
            detailService: detailService
        )
    }
}

// MARK: - Preview

#Preview("Contribution Graph - 已加载（含贪吃蛇）") {
    let mockPayload = makeMockPayload()
    return VStack {
        ContributionGraphView(
            payload: mockPayload,
            lastFetchedAt: Date().addingTimeInterval(-3 * 60),
            login: "dong4j"
        )
        .frame(width: 260)
        .padding()
        .background(Color.gray.opacity(0.1))

        ContributionGraphView(
            payload: mockPayload,
            lastFetchedAt: Date().addingTimeInterval(-90 * 60),
            login: "dong4j"
        )
        .frame(width: 260)
        .padding()
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }
    .padding()
    .environment(AppSettings.shared)
}

#Preview("Contribution Graph - 加载中") {
    ContributionGraphView(payload: nil, isLoading: true, login: nil)
        .frame(width: 260)
        .padding()
        .environment(AppSettings.shared)
}

/// 生成一份近似真实的 mock payload（53 周 × 7 天，随机分级），仅供 Preview 用。
private func makeMockPayload() -> ContributionCalendarPayload {
    let levels: [ContributionLevel] = [.none, .none, .none, .firstQuartile, .secondQuartile, .thirdQuartile, .fourthQuartile]
    let weeks = (0..<53).map { weekIdx -> ContributionWeek in
        let days = (0..<7).map { dayIdx -> ContributionDay in
            let level = levels.randomElement() ?? .none
            return ContributionDay(
                date: "2026-01-\(String(format: "%02d", weekIdx % 28 + 1))",
                contributionCount: Int.random(in: 0...20),
                contributionLevel: level,
                weekday: dayIdx
            )
        }
        return ContributionWeek(contributionDays: days)
    }
    return ContributionCalendarPayload(totalContributions: 1234, weeks: weeks)
}
