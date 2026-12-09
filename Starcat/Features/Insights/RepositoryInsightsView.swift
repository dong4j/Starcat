//
//  RepositoryInsightsView.swift
//  Starcat
//
//  仓库详情内的洞察页面。
//
//  Star 趋势使用独立 ViewModel 与范围，避免活动指标的 range、刷新和失败状态污染
//  长期历史；其余区块继续消费各自的本地或远端状态机。
//
//  层级约定（对齐我的洞察）：window 灰底 → KPI / 事实块浅色 tint → emphasized section
//  面板 + 彩色标题图标；概览带与深潜带用组间间距区分，不引入嵌套大卡片。
//

import AppKit
import Charts
import Kingfisher
import SwiftUI

enum StarHistoryChartSeriesBuilder {
    /// 每个范围都限制 Swift Charts Mark 数量；近期范围同样可能包含数百个日级点。
    static let threeMonthsPointLimit = 60
    static let oneYearPointLimit = 80
    static let allRangePointLimit = 90

    /// 为图表准备最终渲染点：全部范围补齐创建日起点，各范围都用 LTTB 保留主要视觉拐点。
    ///
    /// 原始日级事件仍完整保留在 ViewModel 中，统计值和缓存不会因图表抽稀而丢失；
    /// 这里只减少 Swift Charts 的 Mark 数量；数据来源与精度仍完整保留在原始数据中。
    static func renderedPoints(
        _ points: [StarHistoryPoint],
        range: StarHistoryRange,
        repositoryCreatedAt: Date?,
        maximumPointCount: Int? = nil
    ) -> [StarHistoryPoint] {
        let sorted = points.sorted { $0.date < $1.date }
        let anchored = addingCreationBaseline(
            to: sorted,
            range: range,
            repositoryCreatedAt: repositoryCreatedAt
        )
        let pointLimit = maximumPointCount ?? pointLimit(for: range)
        guard anchored.count > pointLimit
        else {
            return anchored
        }
        return largestTriangleThreeBuckets(
            anchored,
            maximumPointCount: pointLimit
        )
    }

    private static func pointLimit(for range: StarHistoryRange) -> Int {
        switch range {
        case .threeMonths: threeMonthsPointLimit
        case .oneYear: oneYearPointLimit
        case .all: allRangePointLimit
        }
    }

    /// 只显示创建点和最新点，避免来源交接点形成点阵并遮住趋势线。
    static func landmarkPoints(in points: [StarHistoryPoint]) -> [StarHistoryPoint] {
        guard let first = points.first else { return [] }
        guard let last = points.last, last.id != first.id else { return [first] }
        return [first, last]
    }

    /// 输入必须按日期升序；完整交互序列与抽稀曲线共用起点，补点不得写回统计或缓存。
    static func addingCreationBaseline(
        to points: [StarHistoryPoint],
        range: StarHistoryRange,
        repositoryCreatedAt: Date?
    ) -> [StarHistoryPoint] {
        guard range == .all,
              let repositoryCreatedAt,
              let first = points.first
        else {
            return points
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let hasCreationDayRecord = calendar.isDate(first.date, inSameDayAs: repositoryCreatedAt)
        guard hasCreationDayRecord || repositoryCreatedAt < first.date else { return points }

        // 日级历史可能位于 UTC 零点，而 createdAt 带具体时分秒：同日优先保留观测值，
        // 只对齐绘图时间；缺少创建日记录时才补 0，不能把这个视觉起点声称为真实快照。
        let baseline = StarHistoryPoint(
            date: repositoryCreatedAt,
            count: hasCreationDayRecord ? first.count : 0,
            source: first.source,
            precision: hasCreationDayRecord ? first.precision : .estimated,
            fetchedAt: first.fetchedAt
        )
        return [baseline] + (hasCreationDayRecord ? Array(points.dropFirst()) : points)
    }

    /// Largest-Triangle-Three-Buckets：按相邻桶形成的三角形面积保留最能表达形状的点。
    /// 与简单“每 N 个取一个”相比，它能保住 Star 曲线中的突增和平台转折。
    private static func largestTriangleThreeBuckets(
        _ points: [StarHistoryPoint],
        maximumPointCount: Int
    ) -> [StarHistoryPoint] {
        guard maximumPointCount >= 3,
              points.count > maximumPointCount
        else {
            return points
        }

        // LTTB 自身一定包含首尾点；统一实线后无需额外保留来源边界。
        let samplingCount = min(points.count, maximumPointCount)
        let bucketWidth = Double(points.count - 2) / Double(samplingCount - 2)
        var sampledIndices: Set<Int> = [0, points.count - 1]
        var previousSelectedIndex = 0

        for bucketIndex in 0..<(samplingCount - 2) {
            let averageStart = min(
                Int(floor(Double(bucketIndex + 1) * bucketWidth)) + 1,
                points.count - 1
            )
            let averageEnd = min(
                Int(floor(Double(bucketIndex + 2) * bucketWidth)) + 1,
                points.count
            )
            let averageRange = averageStart..<max(averageStart + 1, averageEnd)
            let averagePoint = averageCoordinates(
                points,
                indices: averageRange.clamped(to: 0..<points.count)
            )

            let candidateStart = min(
                Int(floor(Double(bucketIndex) * bucketWidth)) + 1,
                points.count - 2
            )
            let candidateEnd = min(
                Int(floor(Double(bucketIndex + 1) * bucketWidth)) + 1,
                points.count - 1
            )
            let previous = coordinates(of: points[previousSelectedIndex])

            var selectedIndex = candidateStart
            var largestArea = -Double.infinity
            for candidateIndex in candidateStart..<max(candidateStart + 1, candidateEnd) {
                let candidate = coordinates(of: points[candidateIndex])
                let area = abs(
                    (previous.x - averagePoint.x) * (candidate.y - previous.y)
                        - (previous.x - candidate.x) * (averagePoint.y - previous.y)
                )
                if area > largestArea {
                    largestArea = area
                    selectedIndex = candidateIndex
                }
            }
            sampledIndices.insert(selectedIndex)
            previousSelectedIndex = selectedIndex
        }

        return sampledIndices.sorted().map { points[$0] }
    }

    private static func averageCoordinates(
        _ points: [StarHistoryPoint],
        indices: Range<Int>
    ) -> (x: Double, y: Double) {
        guard !indices.isEmpty else {
            guard let last = points.last else { return (0, 0) }
            return coordinates(of: last)
        }
        let totals = indices.reduce(into: (x: 0.0, y: 0.0)) { result, index in
            let point = coordinates(of: points[index])
            result.x += point.x
            result.y += point.y
        }
        let count = Double(indices.count)
        return (totals.x / count, totals.y / count)
    }

    private static func coordinates(of point: StarHistoryPoint) -> (x: Double, y: Double) {
        (point.date.timeIntervalSinceReferenceDate, Double(point.count))
    }
}

/// Star 历史图表的纯布局策略。
///
/// 把时间轴和数值轴计算从 SwiftUI View 拆出来，是为了让“全部范围从仓库创建日开始”
/// 以及近期范围的缩放规则可单测；创建日零基线由 SeriesBuilder 单独注入渲染序列。
enum StarHistoryChartLayoutPolicy {
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    static func xDomain(
        range: StarHistoryRange,
        repositoryCreatedAt: Date?,
        points: [StarHistoryPoint],
        now: Date = Date()
    ) -> ClosedRange<Date> {
        let sorted = points.sorted { $0.date < $1.date }
        let end = max(now, sorted.last?.date ?? now)
        let firstPoint = sorted.first?.date

        let start: Date
        switch range {
        case .threeMonths:
            let cutoff = utcCalendar.date(byAdding: .month, value: -3, to: end) ?? end
            start = max(cutoff, repositoryCreatedAt ?? cutoff)
        case .oneYear:
            let cutoff = utcCalendar.date(byAdding: .year, value: -1, to: end) ?? end
            start = max(cutoff, repositoryCreatedAt ?? cutoff)
        case .all:
            switch (repositoryCreatedAt, firstPoint) {
            case let (created?, first?): start = min(created, first)
            case let (created?, nil): start = created
            case let (nil, first?): start = first
            case (nil, nil): start = utcCalendar.date(byAdding: .day, value: -1, to: end) ?? end
            }
        }

        // 单日仓库也需要一个非零 Plot domain，否则 Charts 无法建立可选中的 X 轴。
        let minimumEnd = utcCalendar.date(byAdding: .day, value: 1, to: start) ?? end
        return start...max(end, minimumEnd)
    }

    static func yDomain(
        range: StarHistoryRange,
        points: [StarHistoryPoint]
    ) -> ClosedRange<Double> {
        let values = points.map { Double($0.count) }
        guard let minimum = values.min(), let maximum = values.max() else {
            return 0...1
        }
        guard range != .all else {
            return 0...max(1, maximum * 1.12)
        }

        // 近期趋势需要看得见变化；留出至少 6% 当前量级的上下空间，且不跌破零。
        let spread = maximum - minimum
        let padding = max(1, maximum * 0.06, spread * 0.18)
        let lower = max(0, minimum - padding)
        return lower...max(lower + 1, maximum + padding)
    }

    /// 使用固定数量的等距时间刻度，避免 `.automatic` 在窄窗口里生成重复月份或截断末项。
    static func xAxisDates(
        domain: ClosedRange<Date>,
        range: StarHistoryRange
    ) -> [Date] {
        let intervalCount = range == .all ? 5 : 4
        let duration = domain.upperBound.timeIntervalSince(domain.lowerBound)
        return (0...intervalCount).map { index in
            domain.lowerBound.addingTimeInterval(
                duration * Double(index) / Double(intervalCount)
            )
        }
    }

    /// 只有相邻刻度至少跨一年时才只显示年份，否则 2～5 年范围会出现重复年份标签。
    static func usesYearOnlyAxisLabels(domain: ClosedRange<Date>) -> Bool {
        let intervalDuration = domain.upperBound.timeIntervalSince(domain.lowerBound) / 5
        return intervalDuration >= 365 * 24 * 3600
    }

    /// 新仓库的全部范围可能只有数周；此时只显示年月会得到一排重复标签。
    static func usesDayAxisLabels(domain: ClosedRange<Date>) -> Bool {
        domain.upperBound.timeIntervalSince(domain.lowerBound) <= 180 * 24 * 3600
    }
}

/// 提交活动只抽稀日期标签，完整分类域继续供柱状图与悬停命中使用。
enum CommitActivityChartLayoutPolicy {
    /// 根据实际绘图区和字号预留日期间距；均分首尾索引，避免补末项时挤出相邻标签。
    static func xAxisLabelIndices(
        count: Int,
        plotWidth: CGFloat,
        scale: CGFloat
    ) -> [Int] {
        guard count > 0, plotWidth > 0 else { return [] }
        let minimumSpacing = 88 * scale
        let categoryWidth = plotWidth / CGFloat(count)
        let minimumStride = max(1, Int(ceil(minimumSpacing / categoryWidth)))
        let labelCount = min(6, 1 + (count - 1) / minimumStride)
        guard labelCount > 1 else { return [0] }

        return (0..<labelCount).map { index in
            Int((Double(index) * Double(count - 1) / Double(labelCount - 1)).rounded())
        }
    }
}

enum StarHistoryRestrictionNoticePolicy {
    /// 已拿到 GitHub 官方历史时不再提示；私仓 / privateOnly 不适用「公开 API 限制」文案。
    /// 加载与失败状态也不抢占主反馈。
    static func shouldShow(
        points: [StarHistoryPoint],
        phase: StarHistoryViewPhase,
        isPrivateRepository: Bool = false
    ) -> Bool {
        guard !points.contains(where: { $0.source == .githubHistory }) else {
            return false
        }
        // 私仓与 privateOnly 不具备公开历史，挂公开 API 限制链接会误导。
        if isPrivateRepository || phase == .privateOnly {
            return false
        }
        switch phase {
        case .content, .stale, .unavailable:
            return true
        case .idle, .loading, .building, .failed, .privateOnly:
            return false
        }
    }
}

/// 发布节奏卡片：最新 Release 附件默认露 3 条，避免把洞察页撑成下载列表。
enum ReleaseCadenceAssetsDisplayPolicy {
    static let collapsedLimit = 3

    static func visibleAssets<Asset>(_ assets: [Asset], expanded: Bool) -> [Asset] {
        if expanded || assets.count <= collapsedLimit {
            return assets
        }
        return Array(assets.prefix(collapsedLimit))
    }

    static func remainingCount(_ total: Int) -> Int {
        max(0, total - collapsedLimit)
    }
}

enum StarHistoryDisplayPolicy {
    /// 图表选中日期后返回最近点，供图内 RuleMark 和浮层使用。
    static func selectedPoint(
        in points: [StarHistoryPoint],
        selectedDate: Date?
    ) -> StarHistoryPoint? {
        guard let selectedDate else { return nil }
        return points.min {
            abs($0.date.timeIntervalSince(selectedDate))
                < abs($1.date.timeIntervalSince(selectedDate))
        }
    }
}

struct RepositoryInsightsView: View {
    private struct TimelineDisplayItem: Identifiable {
        let id: String
        let title: String
        let detail: String
        let occurredAt: Date
        let systemImage: String
        let tintName: String
        /// 有值时可跳 GitHub（PR / Issue / Release）；提交汇总行保持 nil。
        let destinationURL: URL?
    }

    let repo: Repo
    let viewModel: RepositoryInsightsViewModel
    let starHistoryViewModel: StarHistoryViewModel
    let onScrollReport: (RepoDetailScrollReport) -> Void
    /// Star 历史由独立 ViewModel 刷新，完成后单独通知共享 XML Coordinator。
    let onStarHistoryChanged: @MainActor @Sendable (Repo) async -> Void

    /// Commit 柱图悬停选中的周序号（分类轴 index），与柱一一对应。
    @State private var selectedCommitWeekIndex: Int?
    /// 使用绘图区实宽而非整张卡片宽度，避免 Y 轴占位和窗口缩放挤压日期。
    @State private var commitPlotWidth: CGFloat = 0
    /// 时间线悬停行，用于光标聚焦高亮。
    @State private var hoveredTimelineItemID: String?
    /// Community / Security 信号行悬停，交互与时间线一致。
    @State private var hoveredLocalSignalID: String?
    /// 贡献者卡片悬停。
    @State private var hoveredContributorID: String?
    /// 发布节奏默认只展示最新 Release 的前 3 个附件。
    @State private var isReleaseAssetsExpanded = false
    /// 洞察页持有下载，折叠附件列表时仍保留进度和已保存的路径。
    @State private var releaseAssetDownloads = ReleaseWorkspaceDownloads()
    /// 时间线默认只展示最近几条，避免整页被事件列表撑满。
    @State private var isTimelineExpanded = false
    /// 贡献者默认截断；更多走底部「查看全部」，不在网格里再塞 +N。
    @State private var isContributorsExpanded = false
    /// ScrollView 内容固有高度。Hero 折叠后视口变高时，用它锁死 contentSize，
    /// 避免 VStack 吃满纵向 proposal 在末卡后留下可滚留白。
    @State private var insightsContentHeight: CGFloat = 0
    /// 屏幕上 Star 趋势卡的实测尺寸，屏外克隆必须按这个 frame 截，否则 Charts 会被压扁。
    @State private var starHistoryCardSize: CGSize = .zero

    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(AuthSession.self) private var authSession

    /// 折叠态只展示前 4 人；样本人数已在集中度行给出总量。
    private static let visibleContributorLimit = 4
    /// 洞察页保持紧凑，只展示最近 5 条；完整历史继续交给 GitHub 公告页。
    private static let visibleSecurityAdvisoryLimit = 5
    private static let collapsedTimelineLimit = 5
    /// 与 RepoDetailScrollReport 同口径，忽略亚像素测高抖动。
    private static let contentHeightTolerance: CGFloat = 0.5
    /// GitHub 公告解释了 Stargazers 列表的权限收紧，比通用 API 参数页更直接。
    private static let githubStargazersRestrictionURL = URL(
        string: "https://github.blog/changelog/2026-06-30-upcoming-access-restrictions-to-public-api-endpoints-and-ui-views/"
    )!

    init(
        repo: Repo,
        viewModel: RepositoryInsightsViewModel,
        starHistoryViewModel: StarHistoryViewModel,
        onScrollReport: @escaping (RepoDetailScrollReport) -> Void,
        onStarHistoryChanged:
            @escaping @MainActor @Sendable (Repo) async -> Void = { _ in }
    ) {
        self.repo = repo
        self.viewModel = viewModel
        self.starHistoryViewModel = starHistoryViewModel
        self.onScrollReport = onScrollReport
        self.onStarHistoryChanged = onStarHistoryChanged
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                // 洞察页区块含 Charts；LazyVStack 会反复估算高度并与滚动回写形成反馈。
                // 改为 VStack，并用「概览 / 趋势 / 健康信号」三段节奏降低同权卡片疲劳。
                // 组间只靠 spacing，不再插 Divider——emphasized 卡片本身已有边界。
                ScrollViewReader { proxy in
                    // 「本地洞察」卡片的 chevron 会在页内滚动到对应深潜区块。
                    let scrollToAnchor: (String) -> Void = { anchor in
                        if reduceMotion {
                            proxy.scrollTo(anchor, anchor: .top)
                        } else {
                            withAnimation(.easeOut(duration: 0.3)) {
                                proxy.scrollTo(anchor, anchor: .top)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 24) {
                        // 上半：一眼能扫完的本地事实 + 活动 KPI
                        VStack(alignment: .leading, spacing: 12) {
                            localOverviewSection(onDetailsScroll: scrollToAnchor)
                            activitySection
                        }

                        // 中段：需要盯图的趋势深潜
                        VStack(alignment: .leading, spacing: 12) {
                            starHistorySection
                            commitSection
                            contributorSection
                        }

                        // 下半：节奏 / 健康 / 社区安全 / 时间线
                        VStack(alignment: .leading, spacing: 12) {
                            releaseCadenceSection
                                .id(InsightsSectionAnchor.releaseCadence)
                            healthSection
                                .id(InsightsSectionAnchor.health)
                            localSignalsSection
                            timelineSection
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                    // 外层 Scaffold 在 Hero 折叠后会扩大正文视口；内容栈必须坚持使用卡片的
                    // 固有高度，否则 VStack 会接受扩大的纵向 proposal，在最后一张卡片后留下
                    // 一段可滚动但不可见的空白。fixedSize 测固有高，再 frame 锁死，
                    // 比单靠 fixedSize 更能扛住折叠瞬间的 proposal 拉伸。
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: InsightsContentHeightKey.self,
                                value: proxy.size.height
                            )
                        }
                    }
                    .onPreferenceChange(InsightsContentHeightKey.self) { height in
                        guard height > 0,
                              abs(height - insightsContentHeight) > Self.contentHeightTolerance
                        else { return }
                        insightsContentHeight = height
                    }
                    .frame(
                        height: insightsContentHeight > 0 ? insightsContentHeight : nil,
                        alignment: .top
                    )
                    .padding(18)
                }
            }
            .detailScrollViewStyle()
            .onScrollGeometryChange(for: RepoDetailScrollReport.self) { geometry in
                RepoDetailScrollReport(
                    offsetY: max(0, geometry.contentOffset.y),
                    scrollOverflow: max(0, geometry.contentSize.height - geometry.containerSize.height)
                )
            } action: { previous, report in
                guard report.differsMeaningfully(from: previous) else { return }
                onScrollReport(report)
            }

            // 对齐 README cacheFooter：底栏只挂全局 Sync；左侧不放「缓存于」。
            insightsGlobalFooter
        }
        // 与 Release 详情一致：body 吃满 Scaffold 剩余空间，滚动发生在内容区自身。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .releaseAssetDownloadToast(
            message: $releaseAssetDownloads.message,
            fileURL: $releaseAssetDownloads.fileURL
        )
        .onChange(of: repo.id) { _, _ in
            // 切仓库时清掉旧高度，避免短暂锁在上一仓的 contentSize。
            insightsContentHeight = 0
            isReleaseAssetsExpanded = false
            releaseAssetDownloads = ReleaseWorkspaceDownloads()
        }
        .accessibilityLabel(Text("insights.repo.mode.insights"))
    }

    /// README 底栏同款 `.bar`；右侧全局刷新，分区 Sync 全部保留。
    ///
    /// 刷新归属：
    /// - 点全局 → `isRefreshingAll`，各面板 Sync 通过 `|| isRefreshingAll` 一起转；
    /// - 点某面板 → 只拉高该面板旗标，**不**带动全局（全局只看 `isRefreshingAll`）。
    private var insightsGlobalFooter: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            SyncIconButton(
                isRefreshing: viewModel.isRefreshingAll,
                disabled: viewModel.isRefreshingAll,
                font: .caption2,
                frameSize: 18,
                tooltip: String.l10n("insights.repo.refreshAll"),
                action: {
                    Task {
                        await refreshAllInsights()
                    }
                }
            )
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .foregroundStyle(.secondary)
        .background(.bar)
    }

    private func refreshAllInsights() async {
        let authenticated = authSession.state.isAuthenticated
        // Star 与其它区块共用「全局」冷却；未真正开刷时只靠 isRefreshingAll 脉冲带动各面板确认转圈。
        let started = await viewModel.refreshAll(
            repo: repo,
            isAuthenticated: authenticated
        )
        guard started else { return }
        // 远端区块已返回后仍保持 isRefreshingAll，直到 Star 也结束，避免全局图标先停、Star 还在转。
        defer { viewModel.finishGlobalRefresh() }
        await starHistoryViewModel.refresh(repo: repo)
        await onStarHistoryChanged(repo)
    }

    /// 本地洞察：四张彩色摘要卡。chevron 在页内滚动到对应深潜区块（原型交互）。
    private func localOverviewSection(
        onDetailsScroll: @escaping (String) -> Void
    ) -> some View {
        InsightsSectionContainer(
            title: "insights.repo.section.local",
            subtitle: "insights.repo.section.local.subtitle",
            systemImage: "cylinder.fill",
            iconColor: .blue,
            chrome: .emphasized
        ) {
            HStack(alignment: .top, spacing: 10) {
                localFact(
                    title: "insights.repo.local.release",
                    caption: "insights.repo.local.release.caption",
                    iconSource: .system("tag.fill"),
                    tintName: "blue",
                    motif: .releaseFolder,
                    value: releaseValue,
                    detailsHelpKey: "insights.repo.local.release.details",
                    anchorID: InsightsSectionAnchor.releaseCadence,
                    onDetailsScroll: onDetailsScroll
                )
                localFact(
                    title: "insights.repo.local.license",
                    caption: "insights.repo.local.license.caption",
                    iconSource: .business(.license),
                    tintName: "green",
                    motif: .licenseDocument,
                    value: repo.license ?? String.l10n("insights.repo.state.noData"),
                    detailsHelpKey: "insights.repo.local.license.details",
                    anchorID: InsightsSectionAnchor.community,
                    onDetailsScroll: onDetailsScroll
                )
                localFact(
                    title: "insights.repo.local.health",
                    caption: "insights.repo.local.health.caption",
                    iconSource: .business(.repositoryHealth),
                    tintName: "orange",
                    motif: .healthBars,
                    value: healthValue,
                    detailsHelpKey: "insights.repo.local.health.details",
                    anchorID: InsightsSectionAnchor.health,
                    onDetailsScroll: onDetailsScroll
                )
                localFact(
                    title: "insights.repo.local.openssf",
                    caption: "insights.repo.local.openssf.caption",
                    iconSource: .system("shield.fill"),
                    tintName: "purple",
                    motif: .securityShield,
                    value: openSSFValue,
                    detailsHelpKey: "insights.repo.local.openssf.details",
                    anchorID: InsightsSectionAnchor.security,
                    onDetailsScroll: onDetailsScroll
                )
            }
        }
    }

    /// 本地事实卡统一走 InsightsSummaryCard；chevron 跟数值同一行贴右。
    private func localFact(
        title: LocalizedStringKey,
        caption: LocalizedStringKey,
        iconSource: BusinessIcon.Source,
        tintName: String,
        motif: InsightsCardIllustrationMotif,
        value: String?,
        detailsHelpKey: String,
        anchorID: String,
        onDetailsScroll: @escaping (String) -> Void
    ) -> some View {
        let isPlaceholder = value == nil
            || value == String.l10n("insights.repo.state.noData")
            || value == String.l10n("error.loadFailed")

        return InsightsSummaryCard(
            title: title,
            iconSource: iconSource,
            tint: InsightsColor.resolve(tintName),
            value: value ?? "—",
            isPlaceholder: isPlaceholder,
            caption: caption,
            motif: motif,
            chevronHelpText: String.l10n(detailsHelpKey),
            onChevron: { onDetailsScroll(anchorID) }
        )
    }

    private var releaseValue: String? {
        switch viewModel.releaseState {
        case .loading, .idle:
            return nil
        case .content(let release):
            return release.tagName
        case .empty, .unavailable:
            return String.l10n("insights.repo.state.noData")
        case .failed:
            return String.l10n("error.loadFailed")
        }
    }

    private var healthValue: String? {
        switch viewModel.healthState {
        case .loading, .idle:
            return nil
        case .content(let health):
            return "\(health.overallScore) · \(health.grade)"
        case .empty, .unavailable:
            return String.l10n("insights.repo.state.noData")
        case .failed:
            return String.l10n("error.loadFailed")
        }
    }

    private var openSSFValue: String? {
        switch viewModel.openSSFState {
        case .loading, .idle:
            return nil
        case .content(let openSSF):
            return String(format: "%.1f / 10", locale: locale, openSSF.score)
        case .empty, .unavailable:
            return String.l10n("insights.repo.state.noData")
        case .failed:
            return String.l10n("error.loadFailed")
        }
    }

    private var activitySection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.activity",
            subtitle: "insights.repo.section.activity.subtitle",
            systemImage: "waveform.path.ecg",
            iconColor: .orange,
            chrome: .emphasized,
            headerTrailing: {
                // 原型把范围切换 + 刷新放在区块标题行右侧，内容区完整留给指标卡。
                activityControls
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // 派生三指标独占一行；等待首次数据时用骨架占位，避免行高跳动。
                if let counts = displayedActivityCounts {
                    activityDerivedMetricsRow(counts)
                } else if isActivityAwaitingFirstContent {
                    InsightsSectionSkeleton(kind: .derivedPills())
                }

                ZStack(alignment: .topLeading) {
                    activityBody
                        .id(viewModel.activityRange)
                        .detailContentTransition()
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.35),
                    value: viewModel.activityRange
                )
            }
        }
    }

    private var activityControls: some View {
        // 活动范围只在这里控制；提交图有独立 range，避免双控件抢同一状态。
        HStack(spacing: 8) {
            activityRangePicker
            activityRefreshButton
        }
    }

    @ViewBuilder
    private var activityBody: some View {
        if let counts = displayedActivityCounts {
            // 有缓存就只展示四卡；刷新态由 SyncIconButton 表达，派生指标已上移到控件行。
            HStack(alignment: .top, spacing: 10) {
                ForEach(activityMetrics(from: counts)) { metric in
                    activityMetric(metric)
                }
            }
        } else {
            switch viewModel.activityState {
            case .idle, .loading:
                InsightsSectionSkeleton(kind: .metricTiles())
            case .generating:
                // GitHub 仍在准备：保持骨架轮廓，弱文案不抢戏。
                InsightsSectionSkeleton(
                    kind: .metricTiles(),
                    statusCaptionKey: "insights.repo.state.generating"
                )
            case .unavailable:
                compactEmptyState(
                    authSession.state.isAuthenticated
                        ? "insights.repo.state.noData"
                        : "insights.repo.state.loginRequired",
                    systemImage: "person.crop.circle.badge.exclamationmark"
                )
            case .failed:
                compactEmptyState(
                    "error.loadFailed",
                    systemImage: "exclamationmark.triangle"
                )
            case .content, .stale:
                EmptyView()
            }
        }
    }

    /// 活动区尚无缓存内容，且仍在首次拉取 / GitHub 准备中。
    private var isActivityAwaitingFirstContent: Bool {
        switch viewModel.activityState {
        case .idle, .loading, .generating:
            return true
        case .content, .stale, .unavailable, .failed:
            return false
        }
    }

    /// 派生三指标大卡（原型）：彩色图标 + 大数值 + 等级徽章 + 底部占比条。
    private func activityDerivedMetricsRow(_ counts: RepositoryActivityCounts) -> some View {
        HStack(alignment: .top, spacing: 10) {
            activityThroughputCard(
                title: "insights.repo.activity.prThroughput",
                ratio: counts.pullRequestThroughput,
                systemImage: "arrow.triangle.merge",
                tintName: "green",
                grade: Self.prThroughputGrade(counts.pullRequestThroughput)
            )
            activityThroughputCard(
                title: "insights.repo.activity.issueThroughput",
                ratio: counts.issueThroughput,
                systemImage: "checkmark.circle",
                tintName: "blue",
                grade: Self.issueThroughputGrade(counts.issueThroughput)
            )
            activityNetIssueCard(counts)
        }
        .accessibilityElement(children: .contain)
    }

    /// 派生指标卡标题行的图标列宽 + 间距。三个 SF Symbol 自然宽度不一致，
    /// 钉死列宽才能让三张卡标题文字与数值行都落在同一条 x 线上。
    private let activityIconColumnWidth: CGFloat = 20

    /// 吞吐率卡：进度条直接表达「已处理 / 新建」占比，超过 100% 的合并比例按满格封顶。
    private func activityThroughputCard(
        title: LocalizedStringKey,
        ratio: Double?,
        systemImage: String,
        tintName: String,
        grade: ActivityMetricGrade?
    ) -> some View {
        let tint = InsightsColor.resolve(tintName)
        let value = activityRatio(ratio)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(interfaceScale.font(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: activityIconColumnWidth, alignment: .leading)
                Text(title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 6)
                if let grade {
                    activityGradeBadge(grade, tint: tint)
                }
            }

            Text(verbatim: value)
                .font(interfaceScale.font(size: 21, weight: .semibold))
                .foregroundStyle(ratio == nil ? .secondary : .primary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.leading, activityIconColumnWidth + 7)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(tint.opacity(0.15))
                    Capsule()
                        .fill(tint.opacity(0.75))
                        .frame(width: max(0, proxy.size.width * CGFloat(min(ratio ?? 0, 1))))
                }
            }
            .frame(height: 4)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
        .insightsTintedCardBackground(tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: value))
    }

    /// 净新增卡。净增没有天然 0–100 占比，进度条改画「范围内已关闭占全部 Issue 流量的
    /// 比例」：两个数字来自同一次 GitHub 计数，纯 UI 派生，不引入新数据口径。
    private func activityNetIssueCard(_ counts: RepositoryActivityCounts) -> some View {
        let tint = InsightsColor.resolve(counts.netIssueChange > 0 ? "orange" : "green")
        let flow = counts.createdIssues + counts.closedIssues
        let resolvedFraction = flow > 0 ? Double(counts.closedIssues) / Double(flow) : 0
        let grade: ActivityMetricGrade = counts.netIssueChange > 0
            ? .active
            : (counts.netIssueChange < 0 ? .draining : .balanced)
        let value = signedActivityChange(counts.netIssueChange)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(interfaceScale.font(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: activityIconColumnWidth, alignment: .leading)
                Text("insights.repo.activity.netIssueChange")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 6)
                activityGradeBadge(grade, tint: tint)
            }

            Text(verbatim: value)
                .font(interfaceScale.font(size: 21, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.leading, activityIconColumnWidth + 7)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(tint.opacity(0.15))
                    Capsule()
                        .fill(tint.opacity(0.75))
                        .frame(width: max(0, proxy.size.width * CGFloat(resolvedFraction)))
                }
            }
            .frame(height: 4)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
        .insightsTintedCardBackground(tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("insights.repo.activity.netIssueChange"))
        .accessibilityValue(Text(verbatim: value))
    }

    /// 等级徽章（优秀 / 待提升 / 较活跃…）。阈值是纯展示口径，不写回数据层。
    private func activityGradeBadge(
        _ grade: ActivityMetricGrade,
        tint: Color
    ) -> some View {
        HStack(spacing: 3) {
            Image(systemName: grade.systemImage)
                .font(interfaceScale.font(size: 9, weight: .bold))
            Text(LocalizedStringKey(grade.titleKey))
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.13)))
        .accessibilityHidden(true)
    }

    private var activityRangePicker: some View {
        PillSegmentedControl(
            items: Array(RepositoryActivityRange.allCases),
            selection: activityRangeBinding,
            title: { LocalizedStringKey($0.titleKey) },
            size: .compact
        )
        .accessibilityLabel(Text("insights.repo.activity.range.label"))
    }

    private var activityRefreshButton: some View {
        SyncIconButton(
            isRefreshing: viewModel.isRefreshingActivity || viewModel.isRefreshingAll,
            disabled: viewModel.isRefreshingActivity || viewModel.isRefreshingAll,
            tooltip: String.l10n("insights.repo.activity.refresh")
        ) {
            Task {
                await viewModel.refreshActivity(
                    repo: repo,
                    isAuthenticated: authSession.state.isAuthenticated
                )
            }
        }
    }

    private var activityRangeBinding: Binding<RepositoryActivityRange> {
        Binding(
            get: { viewModel.activityRange },
            set: { range in
                Task {
                    await viewModel.selectActivityRange(
                        range,
                        repo: repo,
                        isAuthenticated: authSession.state.isAuthenticated
                    )
                }
            }
        )
    }

    private var commitActivityRangeBinding: Binding<RepositoryActivityRange> {
        Binding(
            get: { viewModel.commitActivityRange },
            set: { range in
                selectedCommitWeekIndex = nil
                viewModel.selectCommitActivityRange(range)
            }
        )
    }

    private var displayedActivityCounts: RepositoryActivityCounts? {
        switch viewModel.activityState {
        case .content(let value), .stale(let value):
            return value
        case .loading(let cached),
             .generating(let cached),
             .unavailable(let cached),
             .failed(let cached):
            return cached
        case .idle:
            return nil
        }
    }

    private func activityMetrics(
        from counts: RepositoryActivityCounts
    ) -> [RepositoryActivityMetric] {
        [
            RepositoryActivityMetric(
                id: "createdPullRequests",
                titleKey: "insights.repo.activity.createdPullRequests",
                value: counts.createdPullRequests,
                delta: nil,
                systemImage: "arrow.triangle.pull",
                tintName: "purple"
            ),
            RepositoryActivityMetric(
                id: "mergedPullRequests",
                titleKey: "insights.repo.activity.mergedPullRequests",
                value: counts.mergedPullRequests,
                delta: nil,
                systemImage: "arrow.triangle.merge",
                tintName: "green"
            ),
            RepositoryActivityMetric(
                id: "createdIssues",
                titleKey: "insights.repo.activity.createdIssues",
                value: counts.createdIssues,
                delta: nil,
                systemImage: "record.circle",
                tintName: "orange"
            ),
            RepositoryActivityMetric(
                id: "closedIssues",
                titleKey: "insights.repo.activity.closedIssues",
                value: counts.closedIssues,
                delta: nil,
                systemImage: "checkmark.circle",
                tintName: "blue"
            )
        ]
    }

    private func activityMetric(_ metric: RepositoryActivityMetric) -> some View {
        // 布局/字号/底色与本地事实卡保持同一套，避免两块「看起来像两套组件」。
        let helpText = String.l10n(activityMetricHelpKey(for: metric.id))
        return InsightsSummaryCard(
            title: LocalizedStringKey(metric.titleKey),
            iconSource: .system(metric.systemImage),
            tint: InsightsColor.resolve(metric.tintName),
            value: metric.value.formatted(.number.locale(locale)),
            isPlaceholder: false,
            delta: metric.delta,
            motif: activityMetricMotif(for: metric.id),
            chevronHelpText: helpText,
            onChevron: {
                if let url = activityMetricDestinationURL(for: metric.id) {
                    NSWorkspace.shared.open(url)
                }
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(LocalizedStringKey(metric.titleKey)))
        .accessibilityValue(Text(verbatim: activityMetricAccessibilityValue(metric)))
    }

    /// 四张活动卡的 GitHub 下钻列表：PR / Issue 的原生列表页，口径与计数一致。
    private func activityMetricDestinationURL(for id: String) -> URL? {
        let base = repo.htmlUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch id {
        case "createdPullRequests":
            return URL(string: "\(base)/pulls")
        case "mergedPullRequests":
            return URL(string: "\(base)/pulls?q=is%3Apr+is%3Amerged")
        case "createdIssues":
            return URL(string: "\(base)/issues")
        case "closedIssues":
            return URL(string: "\(base)/issues?q=is%3Aissue+is%3Aclosed")
        default:
            return nil
        }
    }

    private func activityMetricMotif(
        for id: String
    ) -> InsightsCardIllustrationMotif {
        switch id {
        case "createdPullRequests": return .branchGraph
        case "mergedPullRequests": return .mergeCurve
        case "createdIssues": return .issueDocument
        case "closedIssues": return .checkCircle
        default: return .branchGraph
        }
    }

    private func activityMetricHelpKey(for id: String) -> String {
        switch id {
        case "createdPullRequests": return "insights.repo.activity.openPulls"
        case "mergedPullRequests": return "insights.repo.activity.openMergedPulls"
        case "createdIssues": return "insights.repo.activity.openIssues"
        case "closedIssues": return "insights.repo.activity.openClosedIssues"
        default: return "insights.repo.activity.range.label"
        }
    }

    private func activityRatio(_ ratio: Double?) -> String {
        guard let ratio else {
            return String.l10n("insights.repo.state.noData")
        }
        return ratio.formatted(
            .percent.precision(.fractionLength(ratio < 1 ? 0 : 1)).locale(locale)
        )
    }

    private func signedActivityChange(_ value: Int) -> String {
        let formatted = abs(value).formatted(.number.locale(locale))
        if value > 0 { return "+\(formatted)" }
        if value < 0 { return "−\(formatted)" }
        return "0"
    }

    /// PR 合并率的展示等级：≥90% 优秀、≥50% 良好、其余待提升；无新建 PR 时不评等级。
    private static func prThroughputGrade(_ ratio: Double?) -> ActivityMetricGrade? {
        guard let ratio else { return nil }
        if ratio >= 0.9 { return .excellent }
        if ratio >= 0.5 { return .good }
        return .needsAttention
    }

    /// Issue 关闭率的展示等级：≥80% 优秀、≥40% 良好、其余待提升；无新建 Issue 时不评等级。
    private static func issueThroughputGrade(_ ratio: Double?) -> ActivityMetricGrade? {
        guard let ratio else { return nil }
        if ratio >= 0.8 { return .excellent }
        if ratio >= 0.4 { return .good }
        return .needsAttention
    }

    private func activityMetricAccessibilityValue(_ metric: RepositoryActivityMetric) -> String {
        let value = metric.value.formatted(.number.locale(locale))
        let delta = metric.delta.map { $0 >= 0 ? "+\($0)%" : "\($0)%" }
        return [
            value,
            delta,
            String.l10n(viewModel.activityRange.titleKey)
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    private var starHistorySection: some View {
        starHistoryCard(isShareCapture: false)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: StarHistoryCardSizeKey.self,
                        value: geometry.size
                    )
                }
            }
            .onPreferenceChange(StarHistoryCardSizeKey.self) { size in
                // 滚动和材质刷新可能重复上报相同尺寸；无变化时不写 @State，避免整页重算。
                guard abs(size.width - starHistoryCardSize.width) > Self.contentHeightTolerance
                    || abs(size.height - starHistoryCardSize.height) > Self.contentHeightTolerance
                else { return }
                starHistoryCardSize = size
            }
    }

    /// 屏幕与剪贴板共用同一套卡片；导出态只藏操作 chrome，不另起布局。
    @ViewBuilder
    private func starHistoryCard(isShareCapture: Bool) -> some View {
        InsightsSectionContainer(
            title: "insights.repo.section.stars",
            subtitle: "insights.repo.section.stars.subtitle",
            systemImage: "star.fill",
            iconColor: .yellow,
            chrome: .emphasized,
            headerTrailing: {
                // 与活动概览同款：范围切换 + 刷新放标题行；导出图保留范围上下文，只藏操作按钮。
                HStack(spacing: 6) {
                    starDataSourceBadge
                    starRangePicker
                    if StarHistoryShareCaptureChrome.showsActionButtons(isShareCapture) {
                        starRefreshButton
                        starHistoryShareButton
                    }
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if StarHistoryShareCaptureChrome.showsRepositoryIdentity(isShareCapture) {
                    starHistoryExportIdentity
                }

                if isStarHistoryWaitingForFirstPaint {
                    InsightsSectionSkeleton(kind: .metricTiles(count: 3, minHeight: 58))
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    starMetrics
                }

                if isStarHistoryWaitingForFirstPaint {
                    VStack(alignment: .leading, spacing: 10) {
                        InsightsSectionSkeleton(kind: .derivedPills(count: 2))
                        InsightsSectionSkeleton(
                            kind: .chart(height: Self.chartPlotHeight),
                            statusCaptionKey: isStarHistoryBuilding
                                ? "insights.repo.state.generating"
                                : nil
                        )
                    }
                } else if !displayedStarPoints.isEmpty {
                    // 图表单独做范围过渡；只用淡入淡出，不用上下位移（会顶布局抖页面）。
                    VStack(alignment: .leading, spacing: 10) {
                        ZStack(alignment: .topLeading) {
                            starChart(isShareCapture: isShareCapture)
                                .id(starHistoryViewModel.range)
                                .transition(.opacity)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        .animation(
                            reduceMotion ? nil : .easeOut(duration: 0.2),
                            value: starHistoryViewModel.range
                        )

                        starFooter(isShareCapture: isShareCapture)
                    }
                } else {
                    chartEmptyState(
                        "insights.repo.star.state.unavailable",
                        systemImage: "star.slash"
                    )
                }

                if displayedStarPoints.isEmpty,
                   StarHistoryShareCaptureChrome.showsRestrictionLink(
                    isShareCapture,
                    allowedByPolicy: StarHistoryRestrictionNoticePolicy.shouldShow(
                        points: displayedStarPoints,
                        phase: starHistoryViewModel.phase,
                        isPrivateRepository: repo.isPrivate
                    )
                   ) {
                    starHistoryRestrictionLink
                        .padding(.horizontal, 2)
                }
            }
        }
    }

    /// 视觉仍跟其它增长分享入口对齐；写入的是卡片图，不是摘要文本。
    private var starHistoryShareButton: some View {
        CopyFeedbackButton(
            performCopy: copyStarHistoryCardImage,
            tooltip: "insights.repo.star.share.copyImage"
        ) { didCopy in
            Image(systemName: didCopy ? "checkmark.circle.fill" : "square.and.arrow.up")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(didCopy ? Color.green : Color.secondary)
                .frame(width: 24, height: 24)
        }
        .accessibilityLabel(Text("insights.repo.star.share.copyImage"))
    }

    /// 按屏幕上的实测尺寸克隆导出态卡片。尺寸未就绪或渲染失败都不写剪贴板。
    private func copyStarHistoryCardImage() -> Bool {
        ViewSnapshotPasteboard.copyImage(
            starHistoryCard(isShareCapture: true)
                .environment(\.starHistoryShareCapture, true)
                .environment(\.locale, locale)
                .environment(\.colorScheme, colorScheme)
                .environment(\.starcatInterfaceScale, interfaceScale)
                .appLocaleEnvironment(),
            size: starHistoryCardSize,
            colorScheme: colorScheme
        )
    }

    /// 首次拉取尚未落点时，用骨架占位；不再留空白或叠空态。
    private var isStarHistoryWaitingForFirstPaint: Bool {
        switch starHistoryViewModel.phase {
        case .idle, .loading, .building:
            return displayedStarPoints.isEmpty
        default:
            return false
        }
    }

    /// GitHub Star History 仍在异步构建（202 / building）。
    private var isStarHistoryBuilding: Bool {
        if case .building = starHistoryViewModel.phase {
            return displayedStarPoints.isEmpty
        }
        return false
    }

    /// 日期范围已经包含最后观测日期，更新时间只保留时分，避免同一天日期重复两次。
    private var starCoverageSummary: some View {
        HStack(spacing: 5) {
            Text(verbatim: starCoverageRangeText)
            Text("·")
            Text("insights.repo.star.updated")
            if let updatedAt = starHistoryViewModel.updatedAt {
                Text(updatedAt, format: .dateTime.hour().minute())
            } else {
                Text("insights.repo.state.noData")
            }
        }
    }

    private var starCoverageRangeText: String {
        guard let coverageStart = starHistoryViewModel.coverageStart else {
            return String.l10n("insights.repo.state.noData")
        }
        let coverageEnd = max(coverageStart, displayedStarPoints.last?.date ?? coverageStart)
        return Date.IntervalFormatStyle(
            date: .abbreviated,
            time: .omitted,
            locale: locale
        ).format(coverageStart..<coverageEnd)
    }

    /// 覆盖信息靠右；限制链接保留第二行并独立右对齐。导出图不带帮助链接。
    private func starFooter(isShareCapture: Bool) -> some View {
        let showsRestriction = StarHistoryShareCaptureChrome.showsRestrictionLink(
            isShareCapture,
            allowedByPolicy: StarHistoryRestrictionNoticePolicy.shouldShow(
                points: displayedStarPoints,
                phase: starHistoryViewModel.phase,
                isPrivateRepository: repo.isPrivate
            )
        )
        return VStack(alignment: .trailing, spacing: 4) {
            starCoverageSummary
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
            if showsRestriction {
                starHistoryRestrictionLink
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(interfaceScale.font(.captionSmall))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 2)
    }

    /// 页面只显示问题式短链接；完整限制说明保留在 help 与 VoiceOver hint。
    private var starHistoryRestrictionLink: some View {
        Link(destination: Self.githubStargazersRestrictionURL) {
            HStack(spacing: 4) {
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
                Text("insights.repo.star.restriction.learnMore")
                    .underline()
            }
        }
        .lineLimit(1)
        .help(Text("insights.repo.star.restriction.message"))
        .accessibilityHint(Text("insights.repo.star.restriction.message"))
    }

    private func starMetric(
        value: String,
        label: LocalizedStringKey,
        motifID: String,
        motifSeed: Int,
        semantic: StatSemanticColor
    ) -> some View {
        // 不用系统 `.yellow.opacity(0.08)`：浅色主题下三张卡会糊成一片奶油底。
        // StatSemanticColor 已按 light/dark 成对校过对比度，和详情页 Stars chip 同源。
        let tint = semantic.resolved(colorScheme: colorScheme)
        let fill = semantic.background(colorScheme: colorScheme, hovered: false)
        let strokeOpacity = colorScheme == .dark ? 0.40 : 0.30
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(interfaceScale.font(size: 20, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        .background {
            ZStack(alignment: .bottomTrailing) {
                shape.fill(fill)
                // Star 趋势三卡比我的洞察 KPI 更矮，用 compact 口袋避免压住数字。
                InsightsMetricMotifCorner(
                    metricID: motifID,
                    value: abs(motifSeed),
                    tint: tint,
                    pocket: .compact
                )
            }
            .clipShape(shape)
        }
        .overlay {
            shape.stroke(tint.opacity(strokeOpacity), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: value))
    }

    /// 导出图里才出现：屏幕上的卡片已经在仓库详情上下文中。
    private var starHistoryExportIdentity: some View {
        HStack(spacing: 8) {
            starHistoryExportAvatar
            Text(verbatim: repo.fullName)
                .font(interfaceScale.font(.bodyEmphasis))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: repo.fullName))
    }

    /// 屏外截图不能挂 KFImage：28pt 的 cache key 对不上 hero / 列表已缓存的尺寸。
    @ViewBuilder
    private var starHistoryExportAvatar: some View {
        let size: CGFloat = 28
        Group {
            if let image = SnapshotAvatarImage.cachedNSImage(
                owner: repo.owner,
                ownerAvatar: repo.ownerAvatar,
                displayDiameter: size
            ) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                // 故意弱化：截图时缓存未命中的 logo 占位，非可读正文。
                Image(systemName: "shippingbox.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.tertiary)
                    .padding(2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle().stroke(.secondary.opacity(0.18), lineWidth: 0.5)
        }
    }

    private func starVelocityMetric(
        value: String,
        label: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.blue)
            Text(label)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(interfaceScale.font(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            Color.blue.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.blue.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: value))
    }

    private var starMetrics: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 三个总量指标固定一行：自适应网格会把「1 年增长」挤到下一行。
            HStack(alignment: .top, spacing: 8) {
                starMetric(
                    value: starHistoryViewModel.currentStars?.formatted(.number.locale(locale))
                        ?? String.l10n("insights.repo.state.noData"),
                    label: "insights.repo.star.current",
                    motifID: "starCurrent",
                    motifSeed: starHistoryViewModel.currentStars ?? 0,
                    semantic: .star
                )
                starMetric(
                    value: signed(starHistoryViewModel.growth30Days),
                    label: "insights.repo.star.growth30Days",
                    motifID: "starGrowth30",
                    motifSeed: starHistoryViewModel.growth30Days ?? 0,
                    semantic: .language
                )
                starMetric(
                    value: signed(starHistoryViewModel.growthOneYear),
                    label: "insights.repo.star.growthOneYear",
                    motifID: "starGrowthYear",
                    motifSeed: starHistoryViewModel.growthOneYear ?? 0,
                    semantic: .watchers
                )
            }

            HStack(spacing: 8) {
                starVelocityMetric(
                    value: signedRate(starHistoryViewModel.averageDailyGrowth30Days),
                    label: "insights.repo.star.velocity30Days",
                    systemImage: "calendar.day.timeline.leading"
                )
                starVelocityMetric(
                    value: signedRate(starHistoryViewModel.averageMonthlyGrowthOneYear),
                    label: "insights.repo.star.velocityOneYear",
                    systemImage: "calendar"
                )
            }
        }
    }

    private func signedRate(_ value: Double?) -> String {
        guard let value else {
            return String.l10n("insights.repo.state.noData")
        }
        let fractionDigits = abs(value) < 1 ? 2 : 1
        let formatted = abs(value).formatted(
            .number.precision(.fractionLength(fractionDigits)).locale(locale)
        )
        if value > 0 { return "+\(formatted)" }
        if value < 0 { return "−\(formatted)" }
        return formatted
    }

    /// Star 历史范围切换，现居区块标题行；导出图也保留它作为范围上下文。
    private var starRangePicker: some View {
        PillSegmentedControl(
            items: Array(StarHistoryRange.allCases),
            selection: starRangeBinding,
            title: starRangeTitle,
            size: .compact
        )
        .accessibilityLabel(Text("insights.repo.star.range.label"))
    }

    private var starRefreshButton: some View {
        SyncIconButton(
            // 全局刷新时跟着转；单独刷 Star 不得带动底栏全局图标。
            isRefreshing: starHistoryViewModel.isRefreshing || viewModel.isRefreshingAll,
            disabled: starHistoryViewModel.isRefreshing || viewModel.isRefreshingAll,
            tooltip: String.l10n("insights.repo.star.refresh")
        ) {
            Task {
                await starHistoryViewModel.refresh(repo: repo)
                await onStarHistoryChanged(repo)
            }
        }
    }

    private var displayedStarPoints: [StarHistoryPoint] {
        starHistoryViewModel.points
    }

    private func signed(_ value: Int?) -> String {
        guard let value else {
            return String.l10n("insights.repo.state.noData")
        }
        let formatted = value.formatted(.number.locale(locale))
        return value >= 0 ? "+\(formatted)" : formatted
    }

    private func fullDate(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle()
                .year()
                .month()
                .day()
                .locale(locale)
        )
    }

    private func shortDate(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted)
                .locale(locale)
        )
    }

    private var starRangeBinding: Binding<StarHistoryRange> {
        Binding(
            get: { starHistoryViewModel.range },
            set: { newRange in
                Task {
                    await starHistoryViewModel.selectRange(newRange, repo: repo)
                }
            }
        )
    }

    private func starRangeTitle(_ range: StarHistoryRange) -> LocalizedStringKey {
        switch range {
        case .threeMonths: return "insights.repo.star.range.threeMonths"
        case .oneYear: return "insights.repo.star.range.oneYear"
        case .all: return "insights.repo.star.range.all"
        }
    }

    /// 标题行右侧数据来源徽章：只留图标，文案走 help / VoiceOver，避免图表下再塞一行提示。
    @ViewBuilder
    private var starDataSourceBadge: some View {
        if let badge = starDataSourceBadgeInfo {
            Image(systemName: badge.systemImage)
                .font(interfaceScale.font(.caption, weight: .medium))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
                .help(Text(badge.helpKey))
                .accessibilityLabel(Text(badge.helpKey))
        }
    }

    private var starDataSourceBadgeInfo: (systemImage: String, helpKey: LocalizedStringKey)? {
        switch starHistoryViewModel.phase {
        case .building:
            return ("clock.arrow.circlepath", "insights.repo.star.state.building")
        case .stale:
            // 远端刷新失败、当前本地缓存。
            return ("icloud.slash", "insights.repo.star.state.stale")
        case .privateOnly:
            return ("lock.fill", "insights.repo.star.state.private")
        case .failed where displayedStarPoints.isEmpty:
            return ("exclamationmark.triangle", "error.loadFailed")
        case .unavailable where displayedStarPoints.isEmpty:
            return ("star.slash", "insights.repo.star.state.unavailable")
        default:
            // 正常曲线不再暴露来源差异；只保留需要用户感知的状态反馈。
            return nil
        }
    }

    private func starChart(isShareCapture: Bool) -> some View {
        StarHistoryChartView(
            model: starHistoryViewModel.chartRenderModel,
            interactionEnabled: StarHistoryShareCaptureChrome.showsChartSelection(isShareCapture),
            accessibilityValue: starChartAccessibilityValue,
            height: Self.chartPlotHeight,
            // 导出截图必须直接得到完整终态曲线，不能截到半绘制的入场动画中间帧。
            animateEntrance: !isShareCapture
        )
    }

    private var starChartAccessibilityValue: String {
        guard let first = displayedStarPoints.first,
              let latest = displayedStarPoints.last
        else {
            return String.l10n("insights.repo.star.state.unavailable")
        }
        return String(
            format: String.l10n("insights.repo.star.chart.summaryFormat"),
            locale: locale,
            shortDate(first.date),
            shortDate(latest.date),
            latest.count.formatted(.number.locale(locale)),
            signed(starHistoryViewModel.growthOneYear)
        )
    }

    private var commitSection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.commits",
            subtitle: LocalizedStringKey(
                viewModel.commitActivityRange.usesDailyCommitBars
                    ? "insights.repo.section.commits.subtitle.daily"
                    : "insights.repo.section.commits.subtitle"
            ),
            systemImage: "chart.bar.fill",
            iconColor: .blue,
            chrome: .emphasized,
            // 与活动概览 / Star 趋势同款：范围切换 + 刷新放标题行，内容区完整留给脉搏与图表。
            headerTrailing: {
                commitControls
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if let pulse = displayedCommitActivity?.maintenancePulse {
                    maintenancePulseRow(pulse)
                } else if isCommitAwaitingFirstContent {
                    InsightsSectionSkeleton(kind: .derivedPills())
                }

                ZStack(alignment: .topLeading) {
                    commitBody
                        .id(viewModel.commitActivityRange)
                        .transition(.opacity)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.2),
                    value: viewModel.commitActivityRange
                )
            }
        }
    }

    private var commitControls: some View {
        HStack(spacing: 8) {
            PillSegmentedControl(
                items: Array(RepositoryActivityRange.allCases),
                selection: commitActivityRangeBinding,
                title: { LocalizedStringKey($0.titleKey) },
                size: .compact
            )
            .accessibilityLabel(Text("insights.repo.activity.range.label"))

            SyncIconButton(
                isRefreshing: viewModel.isRefreshingCommitActivity || viewModel.isRefreshingAll,
                disabled: viewModel.isRefreshingCommitActivity || viewModel.isRefreshingAll,
                tooltip: String.l10n("insights.repo.commit.refresh")
            ) {
                Task {
                    await viewModel.refreshCommitActivity(
                        repo: repo,
                        isAuthenticated: authSession.state.isAuthenticated
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var commitBody: some View {
        if let activity = displayedCommitActivity {
            let points = activity.points(in: viewModel.commitActivityRange)
            if points.isEmpty {
                chartEmptyState(
                    commitEmptyStateKey,
                    systemImage: commitEmptyStateSystemImage
                )
            } else {
                commitChart(points: points)
            }
        } else {
            switch viewModel.commitActivityState {
            case .idle, .loading:
                InsightsSectionSkeleton(kind: .chart(height: Self.chartPlotHeight))
            case .generating:
                InsightsSectionSkeleton(
                    kind: .chart(height: Self.chartPlotHeight),
                    statusCaptionKey: "insights.repo.state.generating"
                )
            case .unavailable:
                chartEmptyState(
                    authSession.state.isAuthenticated
                        ? "insights.repo.state.noData"
                        : "insights.repo.state.loginRequired",
                    systemImage: authSession.state.isAuthenticated
                        ? "chart.bar.xaxis"
                        : "person.crop.circle.badge.exclamationmark"
                )
            case .failed:
                chartEmptyState("error.loadFailed", systemImage: "exclamationmark.triangle")
            case .content, .stale:
                EmptyView()
            }
        }
    }

    /// 提交图尚无缓存，且仍在首次拉取 / GitHub 准备中。
    private var isCommitAwaitingFirstContent: Bool {
        switch viewModel.commitActivityState {
        case .idle, .loading, .generating:
            return true
        case .content, .stale, .unavailable, .failed:
            return false
        }
    }

    private func maintenancePulseRow(_ pulse: RepositoryMaintenancePulse) -> some View {
        HStack(spacing: 8) {
            commitPulseMetric(
                title: "insights.repo.commit.pulse.recent",
                value: pulse.recentCommits.formatted(.number.locale(locale)),
                systemImage: "bolt.fill"
            )
            commitPulseMetric(
                title: "insights.repo.commit.pulse.comparison",
                value: signedPercentage(pulse.comparisonPercentage),
                systemImage: "chart.line.uptrend.xyaxis"
            )
            commitPulseMetric(
                title: "insights.repo.commit.pulse.activeWeeks",
                value: String(
                    format: String.l10n("insights.repo.commit.pulse.activeWeeksFormat"),
                    locale: locale,
                    pulse.activeWeeks
                ),
                systemImage: "calendar.badge.checkmark"
            )
        }
        .accessibilityElement(children: .contain)
    }

    private func commitPulseMetric(
        title: LocalizedStringKey,
        value: String,
        systemImage: String
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.blue)
            Text(title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(interfaceScale.font(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            Color.blue.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.blue.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: value))
    }

    private func signedPercentage(_ value: Int?) -> String {
        guard let value else {
            return String.l10n("insights.repo.state.noData")
        }
        if value > 0 { return "+\(value)%" }
        return "\(value)%"
    }

    private func commitChart(points: [RepositoryCommitActivityPoint]) -> some View {
        let categories = points.indices.map(commitWeekCategory)
        let labelCategories = commitAxisLabelCategories(count: points.count)
        // 锁死 Y 域：悬停浮层不进 Chart marks，坐标轴不会因标注重算而抖。
        let yUpper = commitYAxisUpperBound(for: points)
        return Chart {
            ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                let isHighlighted = selectedCommitWeekIndex == index
                // 必须用分类轴（String）：连续 Int 域下 BarMark 默认带宽≈0，柱会「消失」。
                BarMark(
                    x: .value("Week", commitWeekCategory(index)),
                    y: .value("Commits", point.commits),
                    width: .ratio(0.72)
                )
                .foregroundStyle(commitBarFill(isHighlighted: isHighlighted))
                .cornerRadius(5)
            }
        }
        .chartXAxis {
            AxisMarks(values: categories) { value in
                // 在标签生成处明确过滤；未选中的分类仍保留柱和完整悬停日期。
                if let category = value.as(String.self),
                   labelCategories.contains(category),
                   let index = commitWeekIndex(fromCategory: category),
                   points.indices.contains(index) {
                    AxisValueLabel(centered: false, collisionResolution: .greedy) {
                        Text(
                            points[index].weekStart,
                            format: Date.FormatStyle()
                                .month(.abbreviated)
                                .day()
                                .locale(locale)
                        )
                        .font(interfaceScale.font(.captionSmall))
                        .lineLimit(1)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) {
                AxisValueLabel()
                    .font(interfaceScale.font(.captionSmall))
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.12))
            }
        }
        .chartXScale(domain: categories)
        .chartYScale(domain: 0...yUpper)
        // 详情浮在绘图区上方；命中用 hover 坐标反查分类，离开清空，避免粘滞选中。
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = proxy.plotFrame.map { geometry[$0] }

                Color.clear
                    .onGeometryChange(for: CGFloat.self) { _ in
                        plot?.width ?? 0
                    } action: { width in
                        commitPlotWidth = width
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            // location 在 overlay GeometryReader 坐标系；value(atX:) /
                            // position(forX:) 用的是 plot 原点相对坐标，必须先减掉 Y 轴占位。
                            guard let plot, plot.contains(location) else {
                                clearCommitHoverSelection()
                                return
                            }
                            let xInPlot = location.x - plot.origin.x
                            guard let index = commitWeekIndex(
                                nearestToX: xInPlot,
                                proxy: proxy,
                                pointCount: points.count
                            ) else {
                                clearCommitHoverSelection()
                                return
                            }
                            // 柱间切换：无动画瞬切，避免 snappy / ease 拖出「延迟感」。
                            // 从无选中 → 首次命中：只给浮层一次极短淡入。
                            guard selectedCommitWeekIndex != index else { return }
                            if selectedCommitWeekIndex == nil, !reduceMotion {
                                withAnimation(.easeOut(duration: 0.08)) {
                                    selectedCommitWeekIndex = index
                                }
                            } else {
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) {
                                    selectedCommitWeekIndex = index
                                }
                            }
                        case .ended:
                            clearCommitHoverSelection()
                        }
                    }

                if let index = selectedCommitWeekIndex,
                   points.indices.contains(index),
                   let plot,
                   let xInPlot = proxy.position(forX: commitWeekCategory(index)) {
                    let point = points[index]
                    let tooltipWidth: CGFloat = 168
                    let rawX = plot.origin.x + xInPlot
                    let clampedX = min(
                        max(rawX, plot.minX + tooltipWidth / 2),
                        plot.maxX - tooltipWidth / 2
                    )
                    commitHoverTooltip(point)
                        .position(x: clampedX, y: plot.minY + 16)
                        // 柱间移动不插值位移（那会又慢又生硬）；仅首次出现淡入。
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: Self.chartPlotHeight)
        .padding(10)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(0.35),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .accessibilityLabel(Text("insights.repo.section.commits"))
        .accessibilityValue(
            Text(verbatim: commitChartAccessibilityValue(points: points))
        )
    }

    /// 分类轴稳定 key；避免用 Date 连续轴导致选中吸错柱。
    private func commitWeekCategory(_ index: Int) -> String {
        String(format: "%03d", index)
    }

    private func commitWeekIndex(fromCategory category: String) -> Int? {
        Int(category)
    }

    /// 在 plot 相对 X 上按柱中心找最近周。分类轴离散，比 `value(atX:)` 更贴光标。
    private func commitWeekIndex(
        nearestToX xInPlot: CGFloat,
        proxy: ChartProxy,
        pointCount: Int
    ) -> Int? {
        guard pointCount > 0 else { return nil }
        var bestIndex: Int?
        var bestDistance = CGFloat.infinity
        for index in 0..<pointCount {
            guard let barX = proxy.position(forX: commitWeekCategory(index)) else { continue }
            let distance = abs(barX - xInPlot)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// 标签密度随绘图区和界面字号调整，不影响每根柱的数据或命中范围。
    private func commitAxisLabelCategories(count: Int) -> [String] {
        CommitActivityChartLayoutPolicy.xAxisLabelIndices(
            count: count,
            plotWidth: commitPlotWidth,
            scale: interfaceScale.multiplier
        ).map(commitWeekCategory)
    }

    private func commitYAxisUpperBound(for points: [RepositoryCommitActivityPoint]) -> Double {
        let maxCommits = points.map(\.commits).max() ?? 0
        guard maxCommits > 0 else { return 1 }
        // 略留头顶空间给浮层，刻度仍由 Charts 取整显示。
        return Double(maxCommits) * 1.18
    }

    /// 悬停只「加亮当前柱」，不压暗其它柱——Charts 对 gradient 插值差，压暗会像硬切。
    private func commitBarFill(isHighlighted: Bool) -> LinearGradient {
        let topOpacity: Double = isHighlighted ? 1.0 : 0.88
        let bottomOpacity: Double = isHighlighted ? 0.82 : 0.52
        return LinearGradient(
            colors: [
                Color.accentColor.opacity(topOpacity),
                Color.accentColor.opacity(bottomOpacity)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 离开绘图区时清选中；短淡出浮层，柱色仍瞬切。
    private func clearCommitHoverSelection() {
        guard selectedCommitWeekIndex != nil else { return }
        if reduceMotion {
            selectedCommitWeekIndex = nil
        } else {
            withAnimation(.easeOut(duration: 0.06)) {
                selectedCommitWeekIndex = nil
            }
        }
    }

    private var selectedCommitPoint: RepositoryCommitActivityPoint? {
        guard let selectedCommitWeekIndex,
              let activity = displayedCommitActivity
        else { return nil }
        let points = activity.points(in: viewModel.commitActivityRange)
        guard points.indices.contains(selectedCommitWeekIndex) else { return nil }
        return points[selectedCommitWeekIndex]
    }

    private func commitHoverTooltip(_ point: RepositoryCommitActivityPoint) -> some View {
        Text(
            verbatim: "\(fullDate(point.weekStart)) · \(String(format: String.l10n("insights.repo.contributor.commitsFormat"), locale: locale, point.commits))"
        )
        .font(interfaceScale.font(.captionSmall, weight: .medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .starcatGlassSurface(.regularMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .fixedSize()
    }

    private func commitChartAccessibilityValue(
        points: [RepositoryCommitActivityPoint]
    ) -> String {
        if let point = selectedCommitPoint {
            return "\(fullDate(point.weekStart)), \(point.commits)"
        }
        return String(
            format: String.l10n("insights.repo.commit.totalFormat"),
            locale: locale,
            points.reduce(0) { $0 + $1.commits }
        )
    }

    private var commitEmptyStateKey: LocalizedStringKey {
        switch viewModel.commitActivityState {
        case .generating:
            return "insights.repo.state.generating"
        case .failed:
            return "error.loadFailed"
        case .unavailable:
            return authSession.state.isAuthenticated
                ? "insights.repo.state.noData"
                : "insights.repo.state.loginRequired"
        default:
            return "insights.repo.state.noData"
        }
    }

    private var commitEmptyStateSystemImage: String {
        switch viewModel.commitActivityState {
        case .generating:
            return "clock.arrow.circlepath"
        case .failed:
            return "exclamationmark.triangle"
        case .unavailable:
            return authSession.state.isAuthenticated
                ? "chart.bar.xaxis"
                : "person.crop.circle.badge.exclamationmark"
        default:
            return "chart.bar.xaxis"
        }
    }

    private var displayedCommitActivity: RepositoryCommitActivity? {
        switch viewModel.commitActivityState {
        case .content(let value), .stale(let value):
            return value
        case .loading(let cached),
             .generating(let cached),
             .unavailable(let cached),
             .failed(let cached):
            return cached
        case .idle:
            return nil
        }
    }

    private var contributorSection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.contributors",
            subtitle: "insights.repo.section.contributors.subtitle",
            systemImage: "person.3.fill",
            iconColor: .purple,
            chrome: .emphasized
        ) {
            // 刷新入口收敛到活动 / Star / Commit；本块只读展示，避免一屏多个 Sync。
            VStack(alignment: .leading, spacing: 10) {
                if let insight = displayedContributors {
                    if insight.contributors.isEmpty {
                        compactEmptyState(
                            "insights.repo.state.noData",
                            systemImage: "person.3.sequence"
                        )
                    } else {
                        if let concentration = insight.concentration {
                            contributorConcentrationRow(concentration)
                        }

                        let visible = isContributorsExpanded
                            ? insight.contributors
                            : Array(insight.contributors.prefix(Self.visibleContributorLimit))
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 142), spacing: 10)],
                            alignment: .leading,
                            spacing: 10
                        ) {
                            ForEach(visible) { contributor in
                                contributorItem(contributor)
                            }
                        }

                        if insight.contributors.count > Self.visibleContributorLimit {
                            HStack {
                                Spacer(minLength: 0)
                                Button {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                                        isContributorsExpanded.toggle()
                                    }
                                } label: {
                                    Text(
                                        isContributorsExpanded
                                            ? "rag.workspace.citations.collapse"
                                            : "insights.drilldown.viewAll"
                                    )
                                    .font(interfaceScale.font(.caption, weight: .medium))
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()
                            }
                        }
                    }
                } else {
                    switch viewModel.contributorsState {
                    case .idle, .loading:
                        InsightsSectionSkeleton(kind: .contributorBlock())
                    case .unavailable:
                        compactEmptyState(
                            authSession.state.isAuthenticated
                                ? "insights.repo.state.noData"
                                : "insights.repo.state.loginRequired",
                            systemImage: "person.crop.circle.badge.exclamationmark"
                        )
                    case .generating:
                        InsightsSectionSkeleton(
                            kind: .contributorBlock(),
                            statusCaptionKey: "insights.repo.state.generating"
                        )
                    case .failed:
                        compactEmptyState(
                            "error.loadFailed",
                            systemImage: "exclamationmark.triangle"
                        )
                    case .content, .stale:
                        EmptyView()
                    }
                }
            }
        }
    }

    private func contributorConcentrationRow(
        _ concentration: RepositoryContributorConcentration
    ) -> some View {
        HStack(spacing: 8) {
            contributorConcentrationMetric(
                title: "insights.repo.contributor.topOneShare",
                value: contributorShare(concentration.topContributorShare),
                systemImage: "person.fill"
            )
            contributorConcentrationMetric(
                title: "insights.repo.contributor.topThreeShare",
                value: contributorShare(concentration.topThreeShare),
                systemImage: "person.3.fill"
            )
            contributorConcentrationMetric(
                title: "insights.repo.contributor.sampleSize",
                value: concentration.sampledContributors.formatted(.number.locale(locale)),
                systemImage: "number"
            )
        }
    }

    private func contributorConcentrationMetric(
        title: LocalizedStringKey,
        value: String,
        systemImage: String
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.purple)
            Text(title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(interfaceScale.font(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(0.55),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: value))
    }

    private func contributorShare(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    private func contributorItem(_ contributor: RepositoryContributor) -> some View {
        let destinationURL = contributorProfileURL(contributor)
        let isHovered = hoveredContributorID == contributor.id
        let avatarURL = GitHubAvatarURL.imageURL(
            from: contributor.avatarURL?.absoluteString,
            displayDiameter: 28
        )
        let content = HStack(spacing: 8) {
            KFImage(avatarURL)
                .resizable()
                // 快速切仓时取消离屏请求；已完成图片继续由 Kingfisher 内存/磁盘缓存复用。
                .cancelOnDisappear(true)
                .placeholder {
                    Text(String(contributor.login.prefix(1)).uppercased())
                        .font(interfaceScale.font(.caption, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // 低透明度强调色让 `.primary` 在明暗主题和增强对比度下都保持系统语义。
                        .background(InsightsColor.resolve(contributor.colorName).opacity(0.2))
                }
                .fade(duration: 0.15)
                .scaledToFill()
            .frame(width: 28, height: 28)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(verbatim: contributor.login)
                        .font(interfaceScale.font(.caption, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "arrow.up.right.square")
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Text(
                    String(
                        format: String.l10n("insights.repo.contributor.commitsFormat"),
                        locale: locale,
                        contributor.commits
                    )
                )
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredContributorID = contributor.id
            } else if hoveredContributorID == contributor.id {
                hoveredContributorID = nil
            }
        }

        return Button {
            NSWorkspace.shared.open(destinationURL)
        } label: {
            content
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(Text(verbatim: destinationURL.absoluteString))
        .accessibilityAddTraits(.isLink)
    }

    /// 优先 API `html_url`；旧缓存缺失时用 github.com/{login}。
    private func contributorProfileURL(_ contributor: RepositoryContributor) -> URL {
        if let profileHTMLURL = contributor.profileHTMLURL {
            return profileHTMLURL
        }
        let encoded = contributor.login.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            ?? contributor.login
        return URL(string: "https://github.com/\(encoded)")!
    }

    private var displayedContributors: RepositoryContributorsInsight? {
        switch viewModel.contributorsState {
        case .content(let value), .stale(let value):
            return value
        case .loading(let cached),
             .generating(let cached),
             .unavailable(let cached),
             .failed(let cached):
            return cached
        case .idle:
            return nil
        }
    }

    private var healthSection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.health",
            subtitle: "insights.repo.section.health.subtitle",
            systemImage: "gauge.with.dots.needle.67percent",
            iconColor: .pink,
            chrome: .emphasized
        ) {
            Group {
                switch viewModel.healthState {
                case .content(let health):
                    // 固定四维等分铺满，避免 adaptive 网格在宽屏留下右侧空白。
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(healthDimensions(from: health)) { dimension in
                            healthItem(dimension)
                        }
                    }
                case .loading, .idle:
                    InsightsSectionSkeleton(kind: .healthGrid())
                case .empty, .unavailable:
                    compactEmptyState(
                        "insights.repo.state.noData",
                        systemImage: "heart.slash"
                    )
                case .failed:
                    compactEmptyState(
                        "error.loadFailed",
                        systemImage: "exclamationmark.triangle"
                    )
                }
            }
        }
    }

    private var releaseCadenceSection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.releaseCadence",
            subtitle: "insights.repo.section.releaseCadence.subtitle",
            systemImage: "tag.fill",
            iconColor: .blue,
            chrome: .emphasized
        ) {
            switch viewModel.releaseCadenceState {
            case .content(let cadence):
                VStack(alignment: .leading, spacing: 10) {
                    releaseCadenceMetrics(cadence)
                    if let assetsRelease = latestReleaseWithAssets {
                        releaseCadenceAssetsBlock(assetsRelease)
                    }
                }
            case .empty:
                // 无 Release 也保持三枚指标卡，避免整块收成一行空态。
                releaseCadenceMetrics(nil)
            case .loading, .idle:
                InsightsSectionSkeleton(kind: .derivedPills(count: 3))
            case .unavailable:
                compactEmptyState(
                    "insights.repo.releaseCadence.authenticationRequired",
                    systemImage: "person.crop.circle.badge.exclamationmark"
                )
            case .failed:
                compactEmptyState(
                    "insights.repo.releaseCadence.loadFailed",
                    systemImage: "exclamationmark.triangle"
                )
            }
        }
    }

    /// 附件跟最新 Release 走，不跟节奏缓存绑在一起；没有上传附件时整段不占位。
    private var latestReleaseWithAssets: RepositoryReleaseInsight? {
        guard case .content(let release) = viewModel.releaseState, !release.assets.isEmpty else {
            return nil
        }
        return release
    }

    private func releaseCadenceAssetsBlock(_ release: RepositoryReleaseInsight) -> some View {
        let visibleAssets = ReleaseCadenceAssetsDisplayPolicy.visibleAssets(
            release.assets,
            expanded: isReleaseAssetsExpanded
        )
        let remaining = ReleaseCadenceAssetsDisplayPolicy.remainingCount(release.assets.count)

        return VStack(alignment: .leading, spacing: 6) {
            Text(
                verbatim: String(
                    format: String.l10n(
                        "insights.repo.releaseCadence.assets.titleFormat",
                        defaultValue: "%@ 附件"
                    ),
                    locale: locale,
                    release.tagName
                )
            )
            .font(interfaceScale.font(.caption, weight: .semibold))
            .foregroundStyle(.secondary)

            releaseCadenceAssetRows(visibleAssets)

            if remaining > 0 {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                            isReleaseAssetsExpanded.toggle()
                        }
                    } label: {
                        Group {
                            if isReleaseAssetsExpanded {
                                Text(
                                    verbatim: String.l10n(
                                        "insights.repo.releaseCadence.assets.collapse",
                                        defaultValue: "收起"
                                    )
                                )
                            } else {
                                Text(
                                    verbatim: String(
                                        format: String.l10n(
                                            "insights.repo.releaseCadence.assets.moreFormat",
                                            defaultValue: "更多（还有 %lld 个）"
                                        ),
                                        locale: locale,
                                        remaining
                                    )
                                )
                            }
                        }
                        .font(interfaceScale.font(.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func releaseCadenceAssetRows(_ assets: [ReleaseAsset]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(assets.enumerated()), id: \.element.id) { index, asset in
                ReleaseWorkspaceAssetRow(
                    build: ReleaseBuildArtifact(asset), index: index, downloads: releaseAssetDownloads, layout: .compact
                )
            }
        }
    }

    private func releaseCadenceMetrics(_ cadence: RepositoryReleaseCadenceInsight?) -> some View {
        HStack(spacing: 8) {
            releaseCadenceMetric(
                title: "insights.repo.releaseCadence.lastYear",
                value: (cadence?.releasesLastYear ?? 0).formatted(.number.locale(locale)),
                systemImage: "calendar"
            )
            releaseCadenceMetric(
                title: "insights.repo.releaseCadence.averageInterval",
                value: cadence?.averageIntervalDays.map {
                    String(
                        format: String.l10n("insights.repo.releaseCadence.daysFormat"),
                        locale: locale,
                        $0
                    )
                } ?? String.l10n("insights.repo.state.noData"),
                systemImage: "arrow.left.and.right"
            )
            releaseCadenceMetric(
                title: "insights.repo.releaseCadence.latest",
                value: cadence.map { shortDate($0.latestPublishedAt) }
                    ?? String.l10n("insights.repo.state.noData"),
                systemImage: "clock"
            )
        }
    }

    private func releaseCadenceMetric(
        title: LocalizedStringKey,
        value: String,
        systemImage: String
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(Color.blue)
            Text(title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            Text(verbatim: value)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(interfaceScale.font(.caption))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(
            Color.blue.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.blue.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: value))
    }

    private func healthItem(_ dimension: RepositoryHealthDimensionItem) -> some View {
        let tint = InsightsColor.resolve(dimension.tintName)
        // 细条 + 小号分数，弱化「表单 ProgressView」感，仍保留可读对比度。
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: dimension.systemImage)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(tint)
                    .frame(width: 14)
                Text(LocalizedStringKey(dimension.titleKey))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: "\(dimension.score)")
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                    .monospacedDigit()
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.12))
                    Capsule()
                        .fill(tint.opacity(0.85))
                        .frame(
                            width: max(
                                4,
                                proxy.size.width * CGFloat(dimension.score) / 100
                            )
                        )
                }
            }
            .frame(height: 3)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tint.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(tint.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(LocalizedStringKey(dimension.titleKey)))
        .accessibilityValue(
            Text(verbatim: dimension.score.formatted(.number.locale(locale)))
        )
    }

    private var localSignalsSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                communitySignalGroup.frame(minWidth: 248)
                securitySignalGroup.frame(minWidth: 248)
            }
            VStack(spacing: 12) {
                communitySignalGroup
                securitySignalGroup
            }
        }
    }

    private var communitySignalGroup: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.community",
            subtitle: "insights.repo.section.community.subtitle",
            systemImage: "person.2.fill",
            iconColor: .indigo,
            chrome: .emphasized
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if let community = displayedCommunity {
                    Text(
                        String(
                            format: String.l10n("insights.repo.community.healthFormat"),
                            locale: locale,
                            community.healthPercentage
                        )
                    )
                    .font(interfaceScale.font(.caption, weight: .medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                    VStack(spacing: 0) {
                        localSignalRow(
                            id: "community.readme",
                            title: "insights.repo.signal.readme",
                            isAvailable: community.hasReadme,
                            iconSource: .system("doc.text.fill"),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasReadme,
                                stored: community.readmeHTMLURL,
                                fallbackSuffix: "#readme"
                            )
                        )
                        Divider().padding(.leading, 28)
                        localSignalRow(
                            id: "community.conduct",
                            title: "insights.repo.signal.conduct",
                            isAvailable: community.hasCodeOfConduct,
                            iconSource: .system("person.2.fill"),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasCodeOfConduct,
                                stored: community.codeOfConductHTMLURL,
                                fallbackSuffix: "/community"
                            )
                        )
                        Divider().padding(.leading, 28)
                        localSignalRow(
                            id: "community.contributing",
                            title: "insights.repo.signal.contributing",
                            isAvailable: community.hasContributing,
                            iconSource: .system("hand.raised.fill"),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasContributing,
                                stored: community.contributingHTMLURL,
                                fallbackSuffix: "/community"
                            )
                        )
                        Divider().padding(.leading, 28)
                        localSignalRow(
                            id: "community.issueTemplate",
                            title: "insights.repo.signal.issueTemplate",
                            isAvailable: community.hasIssueTemplate,
                            iconSource: .system("exclamationmark.bubble.fill"),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasIssueTemplate,
                                stored: community.issueTemplateHTMLURL,
                                fallbackSuffix: "/issues/new/choose"
                            )
                        )
                        Divider().padding(.leading, 28)
                        localSignalRow(
                            id: "community.pullRequestTemplate",
                            title: "insights.repo.signal.pullRequestTemplate",
                            isAvailable: community.hasPullRequestTemplate,
                            iconSource: .system("arrow.triangle.pull"),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasPullRequestTemplate,
                                stored: community.pullRequestTemplateHTMLURL,
                                fallbackSuffix: "/compare"
                            )
                        )
                        Divider().padding(.leading, 28)
                        localSignalRow(
                            id: "community.license",
                            title: "insights.repo.signal.license",
                            isAvailable: community.hasLicense,
                            iconSource: .business(.license),
                            destinationURL: communitySignalURL(
                                isAvailable: community.hasLicense,
                                stored: community.licenseHTMLURL,
                                fallbackSuffix: "/community"
                            )
                        )
                    }
                } else {
                    switch viewModel.remoteCommunityState {
                    case .idle, .loading:
                        InsightsSectionSkeleton(kind: .signalRows(count: 6))
                    case .unavailable:
                        compactEmptyState(
                            authSession.state.isAuthenticated
                                ? "insights.repo.state.noData"
                                : "insights.repo.state.loginRequired",
                            systemImage: "person.2.slash"
                        )
                    case .generating:
                        InsightsSectionSkeleton(
                            kind: .signalRows(count: 6),
                            statusCaptionKey: "insights.repo.state.generating"
                        )
                    case .failed:
                        compactEmptyState(
                            "error.loadFailed",
                            systemImage: "exclamationmark.triangle"
                        )
                    case .content, .stale:
                        EmptyView()
                    }
                }
            }
        }
        // 「开源许可证」本地卡 chevron 的滚动目标（ViewThatFits 两个分支引用同一 var，
        // 同一时刻只安装一份，不会产生重复 id）。
        .id(InsightsSectionAnchor.community)
    }

    private var displayedCommunity: RepositoryCommunityInsight? {
        switch viewModel.remoteCommunityState {
        case .content(let value), .stale(let value):
            return value
        case .loading(let cached),
             .generating(let cached),
             .unavailable(let cached),
             .failed(let cached):
            return cached
        case .idle:
            return nil
        }
    }

    private var securitySignalGroup: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.security",
            subtitle: "insights.repo.section.security.subtitle",
            systemImage: "lock.shield.fill",
            iconColor: .red,
            chrome: .emphasized
        ) {
            VStack(spacing: 0) {
                openSSFSignalContent
                Divider().padding(.leading, 28)
                securityAdvisoriesContent
            }
        }
        // OpenSSF 本地卡 chevron 的滚动目标。
        .id(InsightsSectionAnchor.security)
    }

    @ViewBuilder
    private var openSSFSignalContent: some View {
        switch viewModel.openSSFState {
        case .content(let openSSF):
            localSignalRow(
                id: "security.openssf",
                title: "insights.repo.signal.openssf",
                statusText: String(format: "%.1f / 10", locale: locale, openSSF.score),
                statusColor: openSSF.score >= 5 ? .green : .orange,
                iconSource: .system("shield.checkered"),
                destinationURL: openSSFScorecardURL
            )
        case .loading, .idle:
            InsightsSectionSkeleton(kind: .signalRows(count: 1))
        case .empty, .unavailable:
            compactEmptyState(
                "insights.repo.state.noData",
                systemImage: "shield.slash"
            )
        case .failed:
            compactEmptyState(
                "error.loadFailed",
                systemImage: "exclamationmark.triangle"
            )
        }
    }

    @ViewBuilder
    private var securityAdvisoriesContent: some View {
        if let insight = displayedSecurityAdvisories {
            VStack(spacing: 0) {
                localSignalRow(
                    id: "security.advisories",
                    title: "insights.repo.signal.securityAdvisories",
                    statusText: insight.advisories.count.formatted(.number.locale(locale)),
                    statusColor: insight.advisories.isEmpty ? .green : .orange,
                    iconSource: .system("exclamationmark.shield.fill"),
                    destinationURL: repositorySecurityAdvisoriesURL
                )
                Divider().padding(.leading, 28)
                localSignalRow(
                    id: "security.highRiskAdvisories",
                    title: "insights.repo.signal.highRiskAdvisories",
                    statusText: insight.highOrCriticalCount.formatted(.number.locale(locale)),
                    statusColor: insight.highOrCriticalCount == 0 ? .green : .orange,
                    iconSource: .system("exclamationmark.triangle.fill"),
                    destinationURL: nil
                )
                if let latestPublishedAt = insight.latestPublishedAt {
                    Divider().padding(.leading, 28)
                    localSignalRow(
                        id: "security.latestAdvisory",
                        title: "insights.repo.signal.latestAdvisory",
                        statusText: shortDate(latestPublishedAt),
                        statusColor: .orange,
                        iconSource: .system("calendar"),
                        destinationURL: insight.advisories.first?.htmlURL
                    )
                }
                ForEach(Array(insight.advisories.prefix(Self.visibleSecurityAdvisoryLimit).enumerated()), id: \.element.id) { index, advisory in
                    Divider().padding(.leading, 28)
                    securityAdvisoryRow(advisory)
                        .listRowSurface(index: index)
                }
                if !insight.advisories.isEmpty {
                    Divider().padding(.leading, 28)
                    localSignalRow(
                        id: "security.advisories.viewAll",
                        title: "insights.drilldown.viewAll",
                        statusText: insight.advisories.count.formatted(.number.locale(locale)),
                        statusColor: .secondary,
                        iconSource: .system("list.bullet"),
                        destinationURL: repositorySecurityAdvisoriesURL
                    )
                }
            }
        } else {
            switch viewModel.securityAdvisoriesState {
            case .idle, .loading:
                InsightsSectionSkeleton(kind: .signalRows(count: 2))
            case .unavailable:
                compactEmptyState(
                    authSession.state.isAuthenticated
                        ? "insights.repo.state.noData"
                        : "insights.repo.state.loginRequired",
                    systemImage: "lock.slash"
                )
            case .generating:
                InsightsSectionSkeleton(
                    kind: .signalRows(count: 2),
                    statusCaptionKey: "insights.repo.state.generating"
                )
            case .failed:
                compactEmptyState(
                    "error.loadFailed",
                    systemImage: "exclamationmark.triangle"
                )
            case .content, .stale:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func securityAdvisoryRow(_ advisory: RepositorySecurityAdvisory) -> some View {
        let severityColor = securityAdvisorySeverityColor(advisory.severity)
        let isTappable = advisory.htmlURL != nil
        let content = HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.shield")
                .frame(width: 18)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: advisory.summary)
                    .font(interfaceScale.font(.caption, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(verbatim: securityAdvisoryMetadata(advisory))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(verbatim: securityAdvisorySeverityTitle(advisory.severity))
                .font(interfaceScale.font(.captionSmall, weight: .medium))
                .foregroundStyle(severityColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(severityColor.opacity(0.12))
                )
            if isTappable {
                Image(systemName: "arrow.up.right.square")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        if let destinationURL = advisory.htmlURL {
            Button {
                NSWorkspace.shared.open(destinationURL)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(Text(verbatim: destinationURL.absoluteString))
            .accessibilityAddTraits(.isLink)
        } else {
            content
        }
    }

    private func securityAdvisoryMetadata(_ advisory: RepositorySecurityAdvisory) -> String {
        var parts = [advisory.id]
        if let cveID = advisory.cveID, !cveID.isEmpty {
            parts.append(cveID)
        }
        parts.append(shortDate(advisory.publishedAt))
        if let publisher = advisory.publisherLogin, !publisher.isEmpty {
            parts.append("@\(publisher)")
        }
        return parts.joined(separator: " · ")
    }

    private func securityAdvisorySeverityTitle(_ severity: String) -> String {
        switch severity.lowercased() {
        case "critical":
            return String.l10n("insights.repo.securityAdvisory.severity.critical")
        case "high":
            return String.l10n("insights.repo.securityAdvisory.severity.high")
        case "medium", "moderate":
            return String.l10n("insights.repo.securityAdvisory.severity.medium")
        case "low":
            return String.l10n("insights.repo.securityAdvisory.severity.low")
        default:
            return severity.capitalized
        }
    }

    private func securityAdvisorySeverityColor(_ severity: String) -> Color {
        switch severity.lowercased() {
        case "critical": return .red
        case "high": return .orange
        case "medium", "moderate": return .orange
        default: return .secondary
        }
    }

    private var displayedSecurityAdvisories: RepositorySecurityAdvisoriesInsight? {
        viewModel.securityAdvisoriesState.visibleValue
    }

    private var repositorySecurityAdvisoriesURL: URL? {
        let base = repo.htmlUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: base + "/security/advisories")
    }

    /// Available 才可跳；优先 API `html_url`，旧缓存缺失时用仓库页约定路径。
    private func communitySignalURL(
        isAvailable: Bool,
        stored: URL?,
        fallbackSuffix: String
    ) -> URL? {
        guard isAvailable else { return nil }
        if let stored { return stored }
        let base = repo.htmlUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: base + fallbackSuffix)
    }

    /// 与详情页 OpenSSF sheet 同源 scorecard.dev 查看器。
    private var openSSFScorecardURL: URL? {
        URL(string: "https://scorecard.dev/viewer/?uri=github.com/\(repo.owner)/\(repo.name)")
    }

    private func localSignalRow(
        id: String,
        title: LocalizedStringKey,
        isAvailable: Bool,
        iconSource: BusinessIcon.Source,
        destinationURL: URL?
    ) -> some View {
        localSignalRow(
            id: id,
            title: title,
            statusText: String.l10n(
                isAvailable ? "insights.repo.signal.available" : "insights.repo.signal.missing"
            ),
            statusColor: isAvailable ? .green : .orange,
            iconSource: iconSource,
            destinationURL: destinationURL
        )
    }

    @ViewBuilder
    private func localSignalRow(
        id: String,
        title: LocalizedStringKey,
        statusText: String,
        statusColor: Color,
        iconSource: BusinessIcon.Source,
        destinationURL: URL?
    ) -> some View {
        let isTappable = destinationURL != nil
        let isHovered = hoveredLocalSignalID == id
        let content = HStack(spacing: 8) {
            BusinessIcon(source: iconSource, pointSize: (iconSource.isAsset ? 16 : 13) * interfaceScale.multiplier)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Text(title)
                    .font(interfaceScale.font(.caption))
                if isTappable {
                    Image(systemName: "arrow.up.right.square")
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: statusText)
                .font(interfaceScale.font(.captionSmall, weight: .medium))
                .foregroundStyle(statusColor)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovered && isTappable ? 0.08 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            guard isTappable else { return }
            if hovering {
                hoveredLocalSignalID = id
            } else if hoveredLocalSignalID == id {
                hoveredLocalSignalID = nil
            }
        }

        if let destinationURL {
            Button {
                NSWorkspace.shared.open(destinationURL)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(Text(verbatim: destinationURL.absoluteString))
            .accessibilityAddTraits(.isLink)
        } else {
            content
        }
    }

    /// 两个统计图共用的绘图高度，空态占位也按这个高度，避免切换范围时卡片跳高跳低。
    private static let chartPlotHeight: CGFloat = 196

    /// Star / Commit 空态：固定绘图高度 + 轻底，避免只剩一行文案或残留坐标轴标签。
    private func chartEmptyState(
        _ key: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(interfaceScale.font(size: 18, weight: .medium))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Text(key)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: Self.chartPlotHeight)
        .padding(.horizontal, 16)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(0.35),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    /// 非图表区块的轻量空态：与 chartEmptyState 同一视觉语言，但不占满图表高度。
    private func compactEmptyState(
        _ key: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Text(key)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(0.35),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    /// 区块内真正无内容时的空态；有缓存时不再叠「正在刷新/显示缓存」文案。
    private func healthDimensions(
        from health: RepositoryHealthInsight
    ) -> [RepositoryHealthDimensionItem] {
        [
            RepositoryHealthDimensionItem(
                id: "maintenance",
                titleKey: "insights.repo.health.maintenance",
                score: health.maintenanceScore,
                systemImage: "wrench.and.screwdriver.fill",
                tintName: "green"
            ),
            RepositoryHealthDimensionItem(
                id: "popularity",
                titleKey: "insights.repo.health.popularity",
                score: health.popularityScore,
                systemImage: "chart.line.uptrend.xyaxis",
                tintName: "blue"
            ),
            RepositoryHealthDimensionItem(
                id: "quality",
                titleKey: "insights.repo.health.quality",
                score: health.qualityScore,
                systemImage: "checkmark.seal.fill",
                tintName: "purple"
            ),
            RepositoryHealthDimensionItem(
                id: "security",
                titleKey: "insights.repo.health.security",
                score: health.securityScore,
                systemImage: "lock.shield.fill",
                tintName: "orange"
            )
        ]
    }

    private var timelineSection: some View {
        InsightsSectionContainer(
            title: "insights.repo.section.timeline",
            subtitle: "insights.repo.section.timeline.subtitle",
            systemImage: "clock.arrow.circlepath",
            iconColor: .cyan,
            chrome: .emphasized
        ) {
            // 时间线默认折叠；刷新交给整页 / 上游区块，避免再挂一颗 Sync。
            VStack(alignment: .leading, spacing: 8) {
                if timelineAllItems.isEmpty {
                    switch viewModel.recentActivityState {
                    case .idle, .loading:
                        InsightsSectionSkeleton(kind: .signalRows(count: 5))
                    case .unavailable:
                        compactEmptyState(
                            authSession.state.isAuthenticated
                                ? "insights.repo.state.noData"
                                : "insights.repo.state.loginRequired",
                            systemImage: "clock.badge.exclamationmark"
                        )
                    case .generating:
                        InsightsSectionSkeleton(
                            kind: .signalRows(count: 5),
                            statusCaptionKey: "insights.repo.state.generating"
                        )
                    case .failed:
                        compactEmptyState(
                            "error.loadFailed",
                            systemImage: "exclamationmark.triangle"
                        )
                    case .content, .stale:
                        compactEmptyState(
                            "insights.repo.state.noData",
                            systemImage: "clock"
                        )
                    }
                } else {
                    let visibleItems = isTimelineExpanded
                        ? timelineAllItems
                        : Array(timelineAllItems.prefix(Self.collapsedTimelineLimit))
                    VStack(spacing: 0) {
                        ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider().padding(.leading, 34)
                            }
                            timelineRow(item)
                                .listRowSurface(index: index)
                        }
                    }

                    if timelineAllItems.count > Self.collapsedTimelineLimit {
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                                    isTimelineExpanded.toggle()
                                }
                            } label: {
                                Text(
                                    isTimelineExpanded
                                        ? "rag.workspace.citations.collapse"
                                        : "insights.drilldown.viewAll"
                                )
                                .font(interfaceScale.font(.caption, weight: .medium))
                                .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                        }
                    }
                }
            }
        }
    }

    private var displayedRecentActivity: RepositoryRecentActivity? {
        switch viewModel.recentActivityState {
        case .content(let value), .stale(let value):
            return value
        case .loading(let cached),
             .generating(let cached),
             .unavailable(let cached),
             .failed(let cached):
            return cached
        case .idle:
            return nil
        }
    }

    /// 远端 PR / Issue 与本地 Release、commit activity 使用真实时间统一排序。
    private var timelineAllItems: [TimelineDisplayItem] {
        var items = displayedRecentActivity?.events.map { event in
            TimelineDisplayItem(
                id: event.id,
                title: event.title,
                detail: String(
                    format: String.l10n(
                        event.kind == .pullRequest
                            ? "insights.repo.timeline.pullRequestFormat"
                            : "insights.repo.timeline.issueFormat"
                    ),
                    locale: locale,
                    event.number
                ),
                occurredAt: event.occurredAt,
                systemImage: event.kind == .pullRequest
                    ? "arrow.triangle.pull"
                    : "record.circle",
                tintName: event.kind == .pullRequest ? "purple" : "orange",
                destinationURL: event.htmlURL
            )
        } ?? []

        if case .content(let release) = viewModel.releaseState,
           let publishedAt = release.publishedAt {
            items.append(
                TimelineDisplayItem(
                    id: "release-\(release.tagName)",
                    title: String(
                        format: String.l10n("insights.repo.timeline.releaseFormat"),
                        release.tagName
                    ),
                    detail: release.name ?? String.l10n("insights.repo.local.release"),
                    occurredAt: publishedAt,
                    systemImage: "tag.fill",
                    tintName: "blue",
                    destinationURL: release.htmlURL ?? releaseGitHubURL(tagName: release.tagName)
                )
            )
        }

        if let commitActivity = displayedCommitActivity,
           let latestPoint = commitActivity.points.last {
            let total = commitActivity.points(in: viewModel.commitActivityRange).reduce(0) {
                $0 + $1.commits
            }
            items.append(
                TimelineDisplayItem(
                    id: "commit-\(Int(latestPoint.weekStart.timeIntervalSince1970))",
                    title: String.l10n("insights.repo.timeline.commitActivity"),
                    detail: String(
                        format: String.l10n("insights.repo.commit.totalFormat"),
                        locale: locale,
                        total
                    ),
                    occurredAt: latestPoint.weekStart,
                    systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                    tintName: "green",
                    destinationURL: nil
                )
            )
        }

        return items.sorted { $0.occurredAt > $1.occurredAt }
    }

    @ViewBuilder
    private func timelineRow(_ item: TimelineDisplayItem) -> some View {
        let isTappable = item.destinationURL != nil
        let isHovered = hoveredTimelineItemID == item.id
        let content = HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.systemImage)
                .foregroundStyle(InsightsColor.resolve(item.tintName))
                .frame(width: 20)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(verbatim: item.title)
                        .font(interfaceScale.font(.caption, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    if isTappable {
                        // 可跳转明示：与 Release / Activity 外链一致，避免「点了没反应」的猜谜。
                        Image(systemName: "arrow.up.right.square")
                            .font(interfaceScale.font(.captionSmall))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                Text(verbatim: item.detail)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            // 用静态日期时间，不用 .relative「几分几秒」计时器（会一直跳秒）。
            Text(verbatim: timelineOccurredLabel(item.occurredAt))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredTimelineItemID = item.id
            } else if hoveredTimelineItemID == item.id {
                hoveredTimelineItemID = nil
            }
        }

        if let destinationURL = item.destinationURL {
            Button {
                NSWorkspace.shared.open(destinationURL)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(Text(verbatim: destinationURL.absoluteString))
            .accessibilityAddTraits(.isLink)
        } else {
            content
        }
    }

    /// 时间线右侧时间：月日 + 时分，跟随应用 Locale，避免相对计时器跳动。
    private func timelineOccurredLabel(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle()
                .month(.abbreviated)
                .day()
                .hour()
                .minute()
                .locale(locale)
        )
    }

    /// 本地 release 缺 `html_url` 时，用仓库页 + tag 兜底拼 GitHub release 链接。
    private func releaseGitHubURL(tagName: String) -> URL? {
        let base = repo.htmlUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedTag = tagName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tagName
        return URL(string: "\(base)/releases/tag/\(encodedTag)")
    }
}

/// 「本地洞察」卡片 chevron 的页内滚动锚点；id 挂在下方对应深潜区块上。
private enum InsightsSectionAnchor {
    static let releaseCadence = "insights.anchor.releaseCadence"
    static let health = "insights.anchor.health"
    static let community = "insights.anchor.community"
    static let security = "insights.anchor.security"
}

/// 活动派生指标的展示等级。纯 UI 口径：只由现有 counts 阈值派生，不回写数据层。
private enum ActivityMetricGrade {
    case excellent
    case good
    case needsAttention
    case active
    case balanced
    case draining

    var titleKey: String {
        switch self {
        case .excellent: return "insights.repo.activity.grade.excellent"
        case .good: return "insights.repo.activity.grade.good"
        case .needsAttention: return "insights.repo.activity.grade.needsAttention"
        case .active: return "insights.repo.activity.grade.active"
        case .balanced: return "insights.repo.activity.grade.balanced"
        case .draining: return "insights.repo.activity.grade.draining"
        }
    }

    var systemImage: String {
        switch self {
        case .excellent, .active: return "arrow.up"
        case .good: return "checkmark"
        case .needsAttention, .draining: return "arrow.down"
        case .balanced: return "minus"
        }
    }
}

/// 「本地洞察 / 活动概览」共用的摘要卡（原型样式）：图标 chip + 标签、左对齐大数值、
/// 可选环比 / 说明行、手绘插画与 chevron 触发器。占位判断与数值格式化由调用方完成。
private struct InsightsSummaryCard: View {
    let title: LocalizedStringKey
    let iconSource: BusinessIcon.Source
    let tint: Color
    let value: String
    let isPlaceholder: Bool
    var caption: LocalizedStringKey?
    var delta: Int?
    var motif: InsightsCardIllustrationMotif = .branchGraph
    var chevronHelpText: String?
    var onChevron: (() -> Void)?

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    /// 标题行「图标 chip(26pt) + 间距(7pt)」的总宽度：数值 / 说明行按它缩进，
    /// 让数据与标题文字对齐到同一列，而不是贴卡片左缘。
    private let contentLeadingInset: CGFloat = 26 + 7

    /// 装饰插画缩小后贴标题行右缘，不进数值行，避免和数字抢位。
    private let titleRowIllustrationSize = CGSize(width: 36, height: 26)
    /// 标题与右缘水印之间的缝；只挡文字叠字，不把图标往中间推。
    private let titleRowIllustrationGap: CGFloat = 4

    /// 本地事实卡带说明文案共三行；活动数字卡只有图标行 + 数值行。
    private var showsCaptionRow: Bool { caption != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                InsightsCardIconChip(iconSource: iconSource, tint: tint)
                Text(title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(
                        .trailing,
                        titleRowIllustrationSize.width + titleRowIllustrationGap
                    )
            }
            .font(interfaceScale.font(.caption))
            .overlay(alignment: .trailing) {
                titleRowIllustration
            }

            // 箭头跟数值同一行：活动卡只有两行，不能再为 overlay 撑出空的第三行。
            HStack(alignment: .center, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: value)
                        .font(interfaceScale.font(size: 21, weight: .semibold))
                        .foregroundStyle(isPlaceholder ? .secondary : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .monospacedDigit()
                    if let delta {
                        Text(verbatim: delta >= 0 ? "+\(delta)%" : "\(delta)%")
                            .font(interfaceScale.font(.captionSmall, weight: .medium))
                            .foregroundStyle(delta >= 0 ? .green : .red)
                            .monospacedDigit()
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                if let chevronHelpText, let onChevron {
                    InsightsCardChevronButton(helpText: chevronHelpText, action: onChevron)
                }
            }
            .padding(.leading, contentLeadingInset)

            if let caption {
                Text(caption)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.leading, contentLeadingInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Self.cardFill(tint))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(tint.opacity(0.22), lineWidth: 1)
        }
    }

    /// 标题行右缘装饰。活动卡数字更大，外层略压一档；本地卡保持线稿原透明度。
    /// 不用 `.tertiary`（颜色规范禁止）；0.72 仍能看清母题，避免再叠到看不清。
    private var titleRowIllustration: some View {
        InsightsCardIllustration(motif: motif, tint: tint)
            .frame(
                width: titleRowIllustrationSize.width,
                height: titleRowIllustrationSize.height
            )
            .opacity(titleRowIllustrationOpacity)
    }

    private var titleRowIllustrationOpacity: Double {
        if isPlaceholder { return 0.7 }
        return showsCaptionRow ? 1 : 0.72
    }

    /// 浅 tint 对角渐变：比纯色块略有层次，饱和度压低，避免营销页大渐变。
    private static func cardFill(_ tint: Color) -> LinearGradient {
        LinearGradient(
            colors: [
                tint.opacity(0.16),
                tint.opacity(0.05)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// 派生指标卡的浅 tint 渐变底 + 同色描边，与 InsightsSummaryCard 保持同一视觉语言。
private struct InsightsTintedCardBackground: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        content
            .background(
                LinearGradient(
                    colors: [
                        tint.opacity(0.16),
                        tint.opacity(0.05)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(tint.opacity(0.22), lineWidth: 1)
            }
    }
}

private extension View {
    func insightsTintedCardBackground(_ tint: Color) -> some View {
        modifier(InsightsTintedCardBackground(tint: tint))
    }
}

/// 仓库洞察 ScrollView 内容固有高度；仅用于锁定 contentSize，不参与业务状态。
private struct InsightsContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Star 趋势卡实测尺寸。屏外克隆必须跟屏幕上同一 frame，不能让 Charts 自己猜。
private struct StarHistoryCardSizeKey: PreferenceKey {
    static let defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width >= value.width, next.height >= value.height {
            value = next
        }
    }
}
