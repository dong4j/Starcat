//
//  AnnualReportReading.swift
//  Starcat
//
//  年报七章只读取 Swift 计算好的数字与仓库证据。网页负责绘图、翻页与选择。
//

import Foundation

struct AnnualReportReading: Encodable, Sendable {
    struct Day: Encodable { let date: String; let count: Int?; let level: Int?; let weekday: Int }
    struct Group: Encodable { let name: String?; let repositories: [String] }
    struct Period: Encodable { let start, through: String; let counts: KnowledgeProfileFacts.ShareCounts; let topics: [Group] }
    struct Step: Encodable { let date: String; let action: String; let source: String }
    struct Trail: Encodable { let repository: String; let steps: [Step] }

    let year: Int
    let zone, through, classified, collectionStart: String
    let counts: KnowledgeProfileFacts.ShareCounts
    let contributions: Int?
    let activity: ContributionActivityStats?
    let restricted: Int?
    let githubFailure: String?
    let githubCoverage: String?
    let days: [Day]
    let topics, languages: [Group]
    let repositories: [String: String]
    let trails: [Trail]
    let writing, library, using: [String]
    let months, quarters: [Period]
    let interpretation: AnnualReportInterpretation?

    init(_ report: AnnualReportSnapshot) {
        let facts = report.knowledge
        year = report.key.year
        zone = report.key.timeZone.identifier
        through = min(facts.cutoff, facts.window.end.addingTimeInterval(-1)).ISO8601Format()
        classified = facts.classifiedAt.ISO8601Format()
        collectionStart = facts.localCollectionStartedAt.ISO8601Format()
        counts = facts.shareCounts
        interpretation = report.interpretation
        switch report.github {
        case let .available(source):
            contributions = source.calendar.totalContributions
            activity = source.calendar.activityStats
            restricted = source.restrictedCount
            githubFailure = nil
            githubCoverage = source.requested == source.returned ? "complete" : "partial"
            days = Self.calendarDays(source)
        case let .unavailable(reason):
            contributions = nil; activity = nil; restricted = nil; githubFailure = reason.rawValue; days = []
            githubCoverage = nil
        }
        topics = Self.groups(facts, by: .topic)
        languages = Self.groups(facts, by: .language)
        var names: [String: String] = [:]
        let evidenceIDs = Set(facts.events.map(\.repoID))
        for event in facts.events.reversed() { if let fullName = event.fullName { names[String(event.repoID)] = fullName } }
        for repo in facts.repositories where evidenceIDs.contains(repo.id) {
            if let fullName = repo.fullName { names[String(repo.id)] = fullName }
        }
        repositories = names
        writing = facts.writtenRepoIDs.sorted().map(String.init)
        library = Set(facts.events.filter { $0.action == .enteredLibrary }.map(\.repoID)).sorted().map(String.init)
        using = Set(facts.events.filter { $0.action == .startedUsing }.map(\.repoID)).sorted().map(String.init)
        trails = report.actionTrails.map { trail in
            Trail(repository: String(trail.repoID), steps: trail.events.map {
                Step(date: $0.date.ISO8601Format(), action: $0.action.rawValue, source: $0.source.rawValue)
            })
        }
        func period(_ facts: KnowledgeProfileFacts, topics: [Group]) -> Period {
            Period(start: facts.window.start.ISO8601Format(),
                   through: min(facts.cutoff, facts.window.end.addingTimeInterval(-1)).ISO8601Format(),
                   counts: facts.shareCounts, topics: topics)
        }
        months = report.periods(.month).map { period($0, topics: []) }
        quarters = report.periods(.quarter).map {
            period($0, topics: Self.groups($0, by: .topic))
        }
    }

    /// 日格日期属于 GitHub。缺日留空，真实的 0 保留；UTC 日期只用于排布格子。
    private static func calendarDays(_ source: AnnualGitHubContributions) -> [Day] {
        let format = Date.ISO8601FormatStyle().year().month().day().dateSeparator(.dash)
        let days = Dictionary(source.calendar.days.map { ($0.dayIndex, $0) }, uniquingKeysWith: { first, _ in first })
        let first = Int32(floor(source.requested.lowerBound.timeIntervalSince1970 / 86_400))
        let last = Int32(floor(source.requested.upperBound.timeIntervalSince1970 / 86_400))
        var utc = Calendar(identifier: .iso8601)
        utc.timeZone = .gmt
        return (first...last).map { index in
            let date = Date(timeIntervalSince1970: Double(index) * 86_400)
            return Day(date: days[index]?.date ?? format.format(date), count: days[index]?.contributionCount,
                       level: days[index]?.weight, weekday: utc.component(.weekday, from: date) - 1)
        }
    }

    private static func groups(_ facts: KnowledgeProfileFacts, by dimension: KnowledgeProfileFacts.Dimension) -> [Group] {
        facts.groups(by: dimension, members: .starredInPeriod).map { Group(name: $0.key, repositories: $0.value.map(String.init)) }
            .sorted {
                $0.repositories.count == $1.repositories.count ? ($0.name ?? "") < ($1.name ?? "")
                    : $0.repositories.count > $1.repositories.count
            }
    }

    func repositoryLink(_ id: String) -> RepositoryDeepLink? {
        guard let name = repositories[id], let number = Int64(id) else { return nil }
        return RepositoryDeepLink(fullName: name, repositoryID: number)
    }
}
