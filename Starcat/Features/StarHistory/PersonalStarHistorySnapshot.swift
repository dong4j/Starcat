// 当前账户仍在星标中的仓库快照，供时间轴、画布和近期项目共用。
import Foundation

/// 同一份已排序快照定义仓库出场次序、时间轴和计数。未知日期只计入总数。
struct PersonalStarHistorySnapshot: Sendable {
    struct Entry: Identifiable, Sendable {
        let repo: Repo
        let date: Date
        let position: Double
        var id: String { String(repo.id) }

        /// 向下取整后用 + 表示还有余量，避免把 1,999 显示成已满 2K。
        func compactStars(locale: Locale) -> String {
            let count = repo.starsCount
            let unit: (divisor: Int, suffix: String)
            switch count {
            case 1_000_000_000...: unit = (1_000_000_000, "B")
            case 1_000_000...: unit = (1_000_000, "M")
            case 1_000...: unit = (1_000, "K")
            default: return count.formatted(.number.locale(locale))
            }
            let whole = (count / unit.divisor).formatted(.number.locale(locale))
            return whole + unit.suffix + (count.isMultiple(of: unit.divisor) ? "" : "+")
        }
    }

    let entries: [Entry]
    let totalCount: Int
    let bars: [Int]
    let calendar: Calendar
    private let dayCounts: [Date: Int]

    var undatedCount: Int { totalCount - entries.count }

    /// 日期解析、排序和分桶也在并发执行器完成，主线程只接收可直接展示的快照。
    @concurrent
    static func load(from repository: any RepoRepositoryProtocol, calendar: Calendar) async throws -> Self {
        let repos = try await repository.fetchAllStarred()
        try Task.checkCancellation()
        return Self(repos: repos, calendar: calendar)
    }

    init(repos: [Repo], calendar: Calendar) {
        self.calendar = calendar
        totalCount = repos.count
        // 旧记录可能没有小数秒或没有日期。每份快照复用两个局部 formatter。
        let fractional = ISO8601DateFormatter.shared
        let standard = ISO8601DateFormatter()
        let dated = repos.compactMap { repo -> (repo: Repo, date: Date)? in
            guard let raw = repo.starredAt,
                  let date = fractional.date(from: raw) ?? standard.date(from: raw) else { return nil }
            return (repo, date)
        }.sorted {
            $0.date == $1.date ? $0.repo.id < $1.repo.id : $0.date < $1.date
        }

        let start = dated.first?.date ?? .distantPast
        let span = dated.last?.date.timeIntervalSince(start) ?? 0
        var bars = Array(repeating: 0, count: 100)
        var dayCounts: [Date: Int] = [:]
        entries = dated.map { item in
            let position = span > 0 ? item.date.timeIntervalSince(start) / span : 0
            bars[min(bars.count - 1, Int(position * Double(bars.count)))] += 1
            dayCounts[calendar.startOfDay(for: item.date), default: 0] += 1
            return Entry(repo: item.repo, date: item.date, position: position)
        }
        self.bars = bars
        self.dayCounts = dayCounts
    }

    /// 进度线性对应真实时间，同一位置在播放和手动定位时产生同一个日期。
    func date(at position: Double) -> Date? {
        guard let start = entries.first?.date, let end = entries.last?.date else { return nil }
        return start.addingTimeInterval(end.timeIntervalSince(start) * position)
    }

    func count(on date: Date) -> Int {
        dayCounts[calendar.startOfDay(for: date), default: 0]
    }

    /// 只检索能在图谱中定位的条目。回车默认命中最贴合输入的仓库。
    func search(_ input: String) -> [Entry] {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        return entries.compactMap { entry -> (entry: Entry, rank: Int)? in
            let name = entry.repo.name.lowercased()
            let path = entry.repo.fullName.lowercased()
            if name == query || path == query { return (entry, 0) }
            if name.hasPrefix(query) || path.hasPrefix(query) { return (entry, 1) }
            if path.contains(query) { return (entry, 2) }
            return nil
        }.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let order = lhs.entry.repo.fullName.localizedStandardCompare(rhs.entry.repo.fullName)
            if order == .orderedSame { return lhs.entry.repo.id < rhs.entry.repo.id }
            return order == .orderedAscending
        }.map(\.entry)
    }
}
