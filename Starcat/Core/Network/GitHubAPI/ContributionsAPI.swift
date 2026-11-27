//
//  ContributionsAPI.swift
//  Starcat
//
//  GitHub 用户贡献草坪（contribution calendar）拉取端点封装。
//  HOM-PROFILE 2026-06-05 引入。
//
//  设计动机：
//  - 贡献草坪数据只能通过 GraphQL `user.contributionsCollection.contributionCalendar`
//    获取，GitHub REST API 不暴露。这是 GitHub 官方端点，不算第三方依赖。
//  - 我们不引入 Apollo 等 GraphQL 客户端框架；本端点只查询一个 schema，
//    手写 query 字符串 + 普通 Decodable 解码足够。
//  - 用 `GitHubAPIClient.graphql(query:variables:)` 通用方法承载（见同目录 `GitHubAPIClient.swift`）。
//
//  数据形态（示例响应）：
//  ```json
//  {
//    "user": {
//      "contributionsCollection": {
//        "contributionCalendar": {
//          "totalContributions": 1234,
//          "weeks": [
//            {
//              "contributionDays": [
//                { "date": "2025-06-08", "contributionCount": 3, "contributionLevel": "FIRST_QUARTILE", "weekday": 0 },
//                ...
//              ]
//            },
//            ...
//          ]
//        }
//      }
//    }
//  }
//  ```
//
//  关键约束：
//  - GitHub 草坪默认返回 53 周 × 7 天（往前推近 1 年）。如需自定义时间窗，可加 `from`/`to` 变量。
//  - `contributionLevel` 是 GitHub 官方分级（NONE / FIRST_QUARTILE / SECOND_QUARTILE /
//    THIRD_QUARTILE / FOURTH_QUARTILE），UI 按此映射 5 档绿色块。
//  - GraphQL token 鉴权与 REST 共用（同一 OAuth scope）；OAuth Device Flow 的
//    `read:user` scope 已足够读取本人贡献草坪。
//

import Foundation

extension GitHubAPIClient {

    /// 获取指定用户的贡献草坪（近 1 年）。
    ///
    /// - Parameter login: GitHub 登录名（不含 `@`）；通常传当前登录用户 `user.login`，
    ///   但理论上传任意公开用户名都可（GraphQL 返回公开贡献，私有贡献仅自己可见）。
    /// - Returns: 贡献草坪结构（含总数 + 53 周快照）。
    /// - Throws: `NetworkError`；token 失效 → 401 → 触发集中式登出回调。
    func contributionCalendar(login: String) async throws -> ContributionCalendarPayload {
        struct Response: Decodable {
            let user: UserNode?
            struct UserNode: Decodable { let contributionsCollection: ContributionCollectionDTO }
        }
        let resp = try await graphql(
            query: """
            query($login: String!) {
              user(login: $login) { contributionsCollection { \(Self.calendarFields) } }
            }
            """, variables: ["login": login], as: Response.self
        )
        guard let collection = resp.user?.contributionsCollection else {
            throw NetworkError.notFound
        }
        return collection.calendar
    }

    /// 年报属于当前账号。核对 viewer 的数值 ID 后才允许把返回的贡献写进该账号的报告。
    func annualContributions(accountID: Int64, range: ClosedRange<Date>) async throws -> AnnualGitHubContributions {
        struct Response: Decodable {
            let viewer: Viewer
            struct Viewer: Decodable {
                let databaseId: Int64
                let contributionsCollection: ContributionCollectionDTO
            }
        }
        let response = try await graphql(
            query: """
            query($from: DateTime!, $to: DateTime!) {
              viewer {
                databaseId
                contributionsCollection(from: $from, to: $to) {
                  startedAt endedAt restrictedContributionsCount
                  \(Self.calendarFields)
                }
              }
            }
            """,
            variables: ["from": range.lowerBound.ISO8601Format(), "to": range.upperBound.ISO8601Format()],
            as: Response.self,
            classifyErrors: { errors in
                if errors.contains(where: { $0.type == "RATE_LIMITED" }) { return AnnualContributionFailure.rateLimited }
                if errors.contains(where: { $0.type == "FORBIDDEN" }) { return AnnualContributionFailure.accessDenied }
                return nil
            }
        )
        guard response.viewer.databaseId == accountID else { throw KnowledgeProfileFactsProvider.QueryError.accountChanged }
        let collection = response.viewer.contributionsCollection
        guard let started = collection.startedAt.flatMap({ try? Date.ISO8601FormatStyle().parse($0) }),
              let ended = collection.endedAt.flatMap({ try? Date.ISO8601FormatStyle().parse($0) }),
              started <= ended, range.contains(started), range.contains(ended),
              let restricted = collection.restrictedContributionsCount else { throw NetworkError.invalidResponse }
        return AnnualGitHubContributions(
            requested: range, returned: started...ended, restrictedCount: restricted, calendar: collection.calendar
        )
    }

    /// 侧栏沿用 GitHub 默认窗口，年报显式指定窗口。两者读取相同的日期标签与五类计数。
    private static let calendarFields = """
    totalCommitContributions totalIssueContributions totalPullRequestContributions
    totalPullRequestReviewContributions totalRepositoryContributions
    contributionCalendar {
      totalContributions
      weeks { contributionDays { date contributionCount contributionLevel weekday } }
    }
    """

    private struct ContributionCollectionDTO: Decodable {
        let totalCommitContributions, totalIssueContributions, totalPullRequestContributions: Int
        let totalPullRequestReviewContributions, totalRepositoryContributions: Int
        let startedAt, endedAt: String?
        let restrictedContributionsCount: Int?
        let contributionCalendar: CalendarNode

        struct CalendarNode: Decodable {
            let totalContributions: Int
            let weeks: [ContributionWeek]
        }

        var calendar: ContributionCalendarPayload {
            .init(totalContributions: contributionCalendar.totalContributions, weeks: contributionCalendar.weeks,
                  activityStats: .init(commits: totalCommitContributions, issues: totalIssueContributions,
                                       pullRequests: totalPullRequestContributions, reviews: totalPullRequestReviewContributions,
                                       repositories: totalRepositoryContributions))
        }
    }

    static let contributionActivityBatchSize = 14

    /// 每个别名只查一天。分小批串行查询，避免把整段日期压进同一请求触发 GitHub 的资源限制。
    func contributionDayActivities(
        login: String, dates: [String]
    ) async throws -> [String: ContributionDayActivity] {
        precondition((1...Self.contributionActivityBatchSize).contains(dates.count))
        var variables = ["login": login]
        var arguments = ["$login: String!"]
        var selections: [String] = []
        for (index, date) in dates.enumerated() {
            arguments.append(contentsOf: ["$from\(index): DateTime!", "$to\(index): DateTime!"])
            // `to` 包含端点，用次日零点会串入下一天的数据。
            variables["from\(index)"] = "\(date)T00:00:00Z"
            variables["to\(index)"] = "\(date)T23:59:59Z"
            selections.append("""
            day\(index): contributionsCollection(from: $from\(index), to: $to\(index)) { ...DailyActivity }
            """)
        }
        let query = """
        query(\(arguments.joined(separator: ", "))) {
          user(login: $login) {
            \(selections.joined(separator: "\n    "))
          }
        }
        fragment DailyActivity on ContributionsCollection {
          totalCommitContributions
          totalPullRequestContributions
          totalPullRequestReviewContributions
          totalIssueContributions
          contributionCalendar {
            weeks { contributionDays { date contributionCount } }
          }
        }
        """
        struct Response: Decodable {
            let user: [String: Collection?]?
            struct Collection: Decodable {
                let totalCommitContributions: Int32
                let totalPullRequestContributions: Int32
                let totalPullRequestReviewContributions: Int32
                let totalIssueContributions: Int32
                let contributionCalendar: CalendarNode
            }
            struct CalendarNode: Decodable {
                let weeks: [Week]
            }
            struct Week: Decodable {
                let contributionDays: [Day]
            }
            struct Day: Decodable {
                let date: String
                let contributionCount: Int32
            }
        }

        let response = try await graphql(
            query: query, variables: variables, as: Response.self, allowPartialData: true
        )
        guard let collections = response.user else { throw NetworkError.notFound }
        var activities: [String: ContributionDayActivity] = [:]
        for (index, date) in dates.enumerated() {
            guard let collection = collections["day\(index)"] ?? nil else { continue }
            let days = collection.contributionCalendar.weeks.flatMap(\.contributionDays)
            // 服务端部分失败或返回错日时，仍保留同批中能核对日期的结果。
            guard days.count == 1, let day = days.first, day.date == date else { continue }
            activities[date] = ContributionDayActivity(
                calendarCount: day.contributionCount,
                commits: collection.totalCommitContributions,
                pullRequests: collection.totalPullRequestContributions,
                reviews: collection.totalPullRequestReviewContributions,
                issues: collection.totalIssueContributions
            )
        }
        guard !activities.isEmpty else { throw NetworkError.invalidResponse }
        return activities
    }
}

// MARK: - DTO

/// 草坪总数可以包含不可见或不在四类内的活动，因此分类占比只使用四类合计。
struct ContributionDayActivity: Equatable, Sendable {
    let calendarCount: Int32
    let commits: Int32
    let pullRequests: Int32
    let reviews: Int32
    let issues: Int32

    private var classifiedCount: Int { Int(commits) + Int(pullRequests) + Int(reviews) + Int(issues) }
    var unclassifiedCount: Int { max(0, Int(calendarCount) - classifiedCount) }

    func share(of count: Int32) -> Double {
        classifiedCount > 0 ? Double(count) / Double(classifiedCount) : 0
    }

    static let empty = Self(calendarCount: 0, commits: 0, pullRequests: 0, reviews: 0, issues: 0)
}

/// 贡献草坪根节点（GraphQL `ContributionCalendar` 类型）。
///
/// 直接对应 GraphQL schema 字段；不做命名转换（GraphQL 字段已是 camelCase）。
/// 但因 `GitHubAPIClient` 的 decoder 全局开了 `convertFromSnakeCase`，
/// camelCase 字段名会被反向转成 snake_case 查找——对纯 camelCase 字段无影响，
/// 但需注意：若新增字段含全小写复合词（如 `htmlurl`），decoder 仍按 snake_case 规则解析。
///
/// 同时支持 GraphQL 的周对象和磁盘的紧凑快照。日期用 UTC 日序号存储，
/// 界面、动画与明细预取共享同一个连续数组。
struct ContributionCalendarPayload: Codable, Equatable, Sendable {
    /// 四个标量保留接口语义。未返回的日期不占元素，返回的零贡献日照常存储。
    struct Day: Codable, Equatable, Sendable {
        let dayIndex: Int32
        private let count: UInt32
        private let grade: UInt8
        private let weekdayValue: UInt8

        var contributionCount: Int { Int(count) }
        var contributionLevel: ContributionLevel { ContributionLevel.allCases[Int(grade)] }
        var weekday: Int { Int(weekdayValue) }
        var weight: Int { Int(grade) }
        var calendarDate: Date { Date(timeIntervalSince1970: Double(dayIndex) * 86_400) }
        var date: String { Self.dateFormat.format(calendarDate) }

        private static let dateFormat = Date.ISO8601FormatStyle().year().month().day().dateSeparator(.dash)

        init?(_ day: ContributionDay) {
            guard let index = Self.index(for: day.date),
                  let count = UInt32(exactly: day.contributionCount),
                  (0..<7).contains(day.weekday),
                  let grade = ContributionLevel.allCases.firstIndex(of: day.contributionLevel)
            else { return nil }
            dayIndex = index
            self.count = count
            self.grade = UInt8(grade)
            weekdayValue = UInt8(day.weekday)
        }

        static func index(for date: String) -> Int32? {
            guard let parsed = parseDate(date) else { return nil }
            return Int32(exactly: parsed.timeIntervalSince1970 / 86_400)
        }

        static func parseDate(_ value: String) -> Date? {
            try? dateFormat.parse(value)
        }

        /// 保存数值元组，避免为每一天重复写入字段名、日期字符串和等级字符串。
        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            dayIndex = try values.decode(Int32.self)
            count = try values.decode(UInt32.self)
            grade = try values.decode(UInt8.self)
            weekdayValue = try values.decode(UInt8.self)
            guard values.isAtEnd, grade < ContributionLevel.allCases.count, weekdayValue < 7 else {
                throw DecodingError.dataCorruptedError(in: values, debugDescription: "Invalid contribution day")
            }
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(dayIndex)
            try values.encode(count)
            try values.encode(grade)
            try values.encode(weekdayValue)
        }
    }

    let totalContributions: Int
    let days: [Day]
    /// 每周结束位置（不含末尾），相邻的相同值表示接口返回了一个空周。
    private let weekEnds: [Int]
    /// 同一时间窗口内的五类贡献统计，供桌面 Widget 的雷达图使用。
    let activityStats: ContributionActivityStats

    var weekCount: Int { weekEnds.count }
    var maximumCount: Int { days.lazy.map(\.contributionCount).max() ?? 0 }

    init(
        totalContributions: Int,
        weeks: [ContributionWeek],
        activityStats: ContributionActivityStats = .empty
    ) {
        self.totalContributions = max(0, totalContributions)
        var days: [Day] = []
        var weekEnds: [Int] = []
        for week in weeks {
            days.append(contentsOf: week.contributionDays.lazy.compactMap(Day.init))
            weekEnds.append(days.count)
        }
        self.days = days
        self.weekEnds = weekEnds
        self.activityStats = activityStats
    }

    func dayIndices(inWeek week: Int) -> Range<Int> {
        let start = week == 0 ? 0 : weekEnds[week - 1]
        return start..<weekEnds[week]
    }

    private enum CodingKeys: String, CodingKey {
        case totalContributions
        case days
        case weekEnds
        case weeks
        case activityStats
    }

    /// 旧版只有周对象，部分版本还缺少五维合计。一次读取即可转换为当前内存格式。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let total = try container.decode(Int.self, forKey: .totalContributions)
        let stats = try container.decodeIfPresent(ContributionActivityStats.self, forKey: .activityStats) ?? .empty
        if container.contains(.days) {
            let days = try container.decode([Day].self, forKey: .days)
            let weekEnds = try container.decode([Int].self, forKey: .weekEnds)
            var start = 0
            for end in weekEnds {
                guard end >= start, end <= days.count else {
                    throw DecodingError.dataCorruptedError(forKey: .weekEnds, in: container, debugDescription: "Invalid week boundary")
                }
                start = end
            }
            guard start == days.count else {
                throw DecodingError.dataCorruptedError(forKey: .weekEnds, in: container, debugDescription: "Incomplete week boundaries")
            }
            self.init(totalContributions: total, days: days, weekEnds: weekEnds, activityStats: stats)
        } else {
            self.init(totalContributions: total, weeks: try container.decode([ContributionWeek].self, forKey: .weeks), activityStats: stats)
        }
    }

    private init(totalContributions: Int, days: [Day], weekEnds: [Int], activityStats: ContributionActivityStats) {
        self.totalContributions = max(0, totalContributions)
        self.days = days
        self.weekEnds = weekEnds
        self.activityStats = activityStats
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(totalContributions, forKey: .totalContributions)
        try container.encode(days, forKey: .days)
        try container.encode(weekEnds, forKey: .weekEnds)
        try container.encode(activityStats, forKey: .activityStats)
    }
}

/// GitHub `ContributionsCollection` 在同一时间窗口内提供的五类活动统计。
struct ContributionActivityStats: Codable, Equatable, Sendable {
    let commits: Int
    let issues: Int
    let pullRequests: Int
    let reviews: Int
    let repositories: Int

    init(
        commits: Int,
        issues: Int,
        pullRequests: Int,
        reviews: Int,
        repositories: Int
    ) {
        self.commits = max(0, commits)
        self.issues = max(0, issues)
        self.pullRequests = max(0, pullRequests)
        self.reviews = max(0, reviews)
        self.repositories = max(0, repositories)
    }

    static let empty = ContributionActivityStats(
        commits: 0,
        issues: 0,
        pullRequests: 0,
        reviews: 0,
        repositories: 0
    )
}

/// 一周（7 天）。
struct ContributionWeek: Codable, Equatable, Sendable {
    let contributionDays: [ContributionDay]
}

/// 单天贡献数据。
struct ContributionDay: Codable, Equatable, Sendable {
    /// ISO8601 日期（`YYYY-MM-DD`），用于 tooltip 显示。
    let date: String
    /// 日历总数可能包含权限受限或不在四类明细内的贡献。
    let contributionCount: Int
    /// GitHub 官方分级（5 档），UI 按此映射颜色深浅。
    let contributionLevel: ContributionLevel
    /// 一周中的第几天，0=Sunday ~ 6=Saturday。
    let weekday: Int
}

/// 贡献分级（与 GitHub `ContributionLevel` enum 一一对应）。
///
/// 渲染时按分级取颜色，而非按 count 自己分桶——保证与 GitHub 主页视觉完全一致。
/// 解码用 `RawValue: String`，未知值（GitHub 未来扩展）回落到 `.none`。
enum ContributionLevel: String, CaseIterable, Codable, Equatable, Sendable {
    case none = "NONE"
    case firstQuartile = "FIRST_QUARTILE"
    case secondQuartile = "SECOND_QUARTILE"
    case thirdQuartile = "THIRD_QUARTILE"
    case fourthQuartile = "FOURTH_QUARTILE"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ContributionLevel(rawValue: raw) ?? .none
    }
}
