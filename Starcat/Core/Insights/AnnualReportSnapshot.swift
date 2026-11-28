//
//  AnnualReportSnapshot.swift
//  Starcat
//
//  年报保存生成时的证据。重开、分期统计和仓库轨迹均只使用这一份副本。
//

import Foundation

/// API 的两个端点都包含在查询内。日历保留 GitHub 给出的日期，上海自然年的首格可能属于前一个 UTC 年。
struct AnnualGitHubContributions: Codable, Sendable {
    let requested: ClosedRange<Date>
    let returned: ClosedRange<Date>
    let restrictedCount: Int
    let calendar: ContributionCalendarPayload

    static func range(window: DateInterval, cutoff: Date) throws -> ClosedRange<Date> {
        let lastSecond = min(window.end.addingTimeInterval(-1), cutoff)
        let through = Date(timeIntervalSince1970: floor(lastSecond.timeIntervalSince1970))
        guard window.start <= through else { throw KnowledgeProfileFactsProvider.QueryError.invalidPeriod }
        return window.start...through
    }
}

/// 可落盘的来源状态只保留原因。取消或切号必须终止生成，不能伪装成离线首份报告。
enum AnnualContributionFailure: String, Codable, Error {
    case offline, rateLimited, accessDenied, unavailable

    static func classify(_ error: any Error) throws -> Self {
        if error is CancellationError { throw CancellationError() }
        if let failure = error as? Self { return failure }
        if let error = error as? NetworkError {
            switch error {
            case .cancelled: throw CancellationError()
            case .rateLimited: return .rateLimited
            case .unauthorized, .clientError(statusCode: 403, message: _): return .accessDenied
            case .clientError(statusCode: 429, message: _): return .rateLimited
            case let .transport(underlying): return try classify(underlying)
            default: return .unavailable
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .networkConnectionLost: return .offline
            default: break
            }
        }
        return .unavailable
    }
}

/// 个人版报告含仓库身份，适用于本机阅读；公共封面另读 `knowledge.shareCounts`。
struct AnnualReportSnapshot: Codable, Sendable {
    struct Key: Codable, Hashable, Sendable {
        let accountID: Int64
        let year: Int
        let timeZone: TimeZone
    }

    enum GitHubSource: Codable, Sendable {
        case available(AnnualGitHubContributions)
        case unavailable(AnnualContributionFailure)
    }

    enum Period { case month, quarter }

    struct ActionTrail {
        let repoID: Int64
        let events: [KnowledgeProfileFacts.Event]
    }

    static let currentFormat = 1
    let formatVersion: Int
    let key: Key
    /// 报告组装完成的时刻。历史查询的截止与本机分类的读取时间各自保存在 knowledge 中。
    let generatedAt: Date
    let knowledge: KnowledgeProfileFacts
    let github: GitHubSource
    /// 可选字段允许继续离线打开首次交付的报告。重新生成事实后，旧解读自然失效。
    var interpretation: AnnualReportInterpretation?

    /// 按同一报告时区切月或季度。只分割年度事件，复用冻结的仓库分类和共享覆盖规则。
    func periods(_ period: Period) -> [KnowledgeProfileFacts] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = key.timeZone
        var start = knowledge.window.start
        var result: [KnowledgeProfileFacts] = []
        while start < knowledge.window.end && start <= knowledge.cutoff,
              let next = calendar.date(byAdding: .month, value: period == .month ? 1 : 3, to: start) {
            let window = DateInterval(start: start, end: min(next, knowledge.window.end))
            let events = knowledge.events.filter { $0.date >= start && $0.date < window.end }
            result.append(KnowledgeProfileFacts(
                rulesVersion: knowledge.rulesVersion, accountID: key.accountID, scope: knowledge.scope,
                window: window, timeZoneID: knowledge.timeZoneID, cutoff: knowledge.cutoff,
                classifiedAt: knowledge.classifiedAt, localCollectionStartedAt: knowledge.localCollectionStartedAt,
                localCoverage: .local(in: window, cutoff: knowledge.cutoff, collectionStartedAt: knowledge.localCollectionStartedAt),
                starCoverage: .stars(in: events), events: events, repositories: knowledge.repositories
            ))
            start = window.end
        }
        return result
    }

    /// 仅用同仓、年内、有实际日期的入库／在用／写作匹配收藏。保留重复收藏和同刻的自动入库来源。
    var actionTrails: [ActionTrail] {
        let byRepo = Dictionary(grouping: knowledge.events.reversed(), by: \.repoID)
        return byRepo.compactMap { repoID, events in
            guard let star = events.first(where: { $0.action == .star }) else { return nil }
            let steps = events.filter { $0.date >= star.date }
            guard steps.contains(where: { [.enteredLibrary, .startedUsing, .wroteNote, .editedNote].contains($0.action) })
            else { return nil }
            return ActionTrail(repoID: repoID, events: steps)
        }.sorted { $0.repoID < $1.repoID }
    }
}
