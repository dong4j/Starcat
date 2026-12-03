//
//  ExploreHistoryScope.swift
//  Starcat
//
//  分类历史浏览的长期范围模型。范围只作用于用户勾选的栏目，并把周刊的
//  多来源仓库按“符合来源筛选的最近代表收录”判断；未知日期单独分组，避免被误算成今天。
//

import Foundation

/// 首版接入历史范围的探索栏目。子项（来源、语言、日期）继承父栏目，不单独保存。
enum ExploreHistoryCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case recommendations
    case weekly
    case linuxDo
    case xProjects
    case allStars
    case awesome
    case dailyRadar

    var id: String { rawValue }
}

/// 分类历史的时间范围。日期按本地公历自然日计算，起日和今天都包含。
enum ExploreHistoryDateRange: String, Codable, CaseIterable, Sendable {
    case unlimited
    case pastYear
    case currentYear

    /// 本地自然日起点；传入明确日历是为了测试跨时区和固定参考日。
    func startDate(now: Date, calendar: Calendar) -> Date? {
        switch self {
        case .unlimited:
            return nil
        case .pastYear:
            let today = calendar.startOfDay(for: now)
            if calendar.component(.month, from: today) == 2, calendar.component(.day, from: today) == 29 {
                let previousDay = calendar.date(byAdding: .day, value: -1, to: today) ?? today
                return calendar.date(byAdding: .year, value: -1, to: previousDay)
            }
            return calendar.date(byAdding: .year, value: -1, to: today)
        case .currentYear:
            var components = calendar.dateComponents([.year], from: now)
            components.month = 1
            components.day = 1
            return calendar.date(from: components)
        }
    }

    /// 已知时间是否落在范围内。上界是明天零点，避免当天晚些时间或时区偏移被排除。
    func includes(_ date: Date, now: Date, calendar: Calendar) -> Bool {
        guard let start = startDate(now: now, calendar: calendar),
              let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else {
            return true
        }
        return date >= calendar.startOfDay(for: start) && date < end
    }

    /// 推荐使用首次展示日分组；有效 day 是业务事实，不重新从今天推算。
    func includesDay(_ day: String, now: Date, calendar: Calendar) -> Bool {
        guard let date = RecommendationHistoryDates.date(day, timeZone: calendar.timeZone) else {
            return false
        }
        return includes(date, now: now, calendar: calendar)
    }
}

/// 用户保存的分类历史范围。空栏目表示不限；时间范围只在至少勾选一个栏目时生效。
struct ExploreHistoryPreference: Codable, Equatable, Sendable {
    var categories: Set<ExploreHistoryCategory> = []
    var dateRange: ExploreHistoryDateRange = .unlimited

    var isActive: Bool {
        !categories.isEmpty && dateRange != .unlimited
    }

    /// 列表查询身份必须包含范围，否则改偏好后旧分页窗口会冒充新条件结果。
    var identity: String {
        "\(dateRange.rawValue)|\(categories.map(\.rawValue).sorted().joined(separator: ","))"
    }
}

/// 单次查询使用固定的本地自然日边界；Hashable 值同时用作分页和摘要身份。
struct ExploreHistoryWindow: Hashable, Sendable {
    let start: Date
    let end: Date

    init?(range: ExploreHistoryDateRange?, now: Date = Date(), timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let start = range?.startDate(now: now, calendar: calendar),
              let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return nil }
        self.start = start
        self.end = end
    }

    /// Stars 使用记录上的 Star 时间；日期缺失不改写，解除范围仍可读取原行。
    func containsStar(_ date: String?) -> Bool {
        guard let date = ISO8601DateFormatter.githubDate(from: date) else { return false }
        return date >= start && date < end
    }
}

/// 周刊与推荐共用的请求门禁；各分类自行决定读取来源和如何一次发布列表、计数。
@MainActor
final class ExploreHistoryRequest {
    private var revision: UInt64 = 0
    private var cancelWork: (() -> Void)?

    /// 请求变化时立即失效。只比对筛选值无法区分 A → B → A 的两次 A。
    @discardableResult
    func begin() -> UInt64 {
        cancelWork?()
        cancelWork = nil
        revision &+= 1
        return revision
    }

    func owns(_ request: UInt64) -> Bool { request == revision }

    /// 只传值快照，不让脱离 MainActor 的闭包读取 Observable 或修改界面。
    func derive<Result: Sendable>(
        for request: UInt64, _ work: @escaping @Sendable () -> Result
    ) async -> Result? {
        guard owns(request), !Task.isCancelled else { return nil }
        let worker = Task.detached(priority: .userInitiated) { work() }
        cancelWork = { worker.cancel() }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard owns(request) else { return nil }
        cancelWork = nil
        return Task.isCancelled ? nil : result
    }
}

/// 对一批条目套用范围后的结果。已知命中与未知日期始终分开，未知只在无已知命中时展示。
struct ExploreHistoryScopeResult<Value> {
    let matching: [Value]
    let unknownDate: [Value]

    /// 无已知命中时把未知日期作为单组返回；有已知命中时不让未知项混入主列表。
    var visible: [Value] {
        matching.isEmpty ? unknownDate : matching
    }

    var visibleCount: Int { visible.count }
}

/// 纯函数范围判定，供推荐内存分支、周刊内存分支和侧栏计数共用。
enum ExploreHistoryScope {
    /// 只在父栏目被勾选且范围非“不限”时返回限制；未勾选栏目保持原有完整语义。
    static func preference(
        _ saved: ExploreHistoryPreference,
        for category: ExploreHistoryCategory
    ) -> ExploreHistoryPreference? {
        guard saved.isActive, saved.categories.contains(category) else { return nil }
        return saved
    }

    /// 推荐使用账号内首次展示日；缺失或非法 day 才视为未知日期。
    static func filterRecommendations(
        _ entries: [RecommendationHistoryEntry],
        preference: ExploreHistoryPreference,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ExploreHistoryScopeResult<RecommendationHistoryEntry> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var matching: [RecommendationHistoryEntry] = []
        var unknown: [RecommendationHistoryEntry] = []
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 64), Task.isCancelled { break }
            guard let day = entry.historyDay(timeZone: timeZone) else {
                unknown.append(entry)
                continue
            }
            if preference.dateRange.includesDay(day, now: now, calendar: calendar) {
                matching.append(entry)
            }
        }
        return ExploreHistoryScopeResult(matching: matching, unknownDate: unknown)
    }

    /// 周刊一行可有多来源事件；只检查符合长期来源偏好的最近代表收录。
    /// 任何启用来源命中都保留整行，从而维持“一仓一行”的产品语义。
    static func filterWeeklyItems(
        _ items: [WeeklyFeedItem],
        preference: ExploreHistoryPreference,
        hiddenSources: Set<String> = [],
        selectedSources: Set<String> = [],
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ExploreHistoryScopeResult<WeeklyFeedItem> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var matching: [WeeklyFeedItem] = []
        var unknown: [WeeklyFeedItem] = []
        // 解析器只在本次同步计算内复用，既保留两种既有 ISO 8601 格式，也不跨线程共享。
        let fractional = ISO8601DateFormatter.shared
        let fallback = ISO8601DateFormatter()
        fallback.formatOptions = [.withInternetDateTime]
        let start = preference.dateRange.startDate(now: now, calendar: calendar).map { calendar.startOfDay(for: $0) }
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        for (index, item) in items.enumerated() {
            if index.isMultiple(of: 64), Task.isCancelled { break }
            // 设置隐藏来源是长期边界；列表内临时来源筛选是父栏目下的子条件，两者都要生效。
            let sourceEntries = item.sourceEntries.lazy.filter { entry in
                !hiddenSources.contains(entry.source.rawValue)
                    && (selectedSources.isEmpty || selectedSources.contains(entry.source.rawValue))
            }
            let representativeDate = sourceEntries
                .compactMap { fractional.date(from: $0.occurredAt) ?? fallback.date(from: $0.occurredAt) }
                .max()
            guard let representativeDate else {
                unknown.append(item)
                continue
            }
            if let start, let end, !(representativeDate >= start && representativeDate < end) { continue }
            matching.append(item)
        }
        return ExploreHistoryScopeResult(matching: matching, unknownDate: unknown)
    }
}
