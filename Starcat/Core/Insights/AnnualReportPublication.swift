//
//  AnnualReportPublication.swift
//  Starcat
//
//  年报公开封面和模型输入各自从冻结数字构造，个人仓库、标签和笔记不进入这两个边界。
//

import Foundation

/// 预览、PNG、JSON 和外部工具共用这三个可选指标。未知数值在 JSON 中省略。
struct AnnualReportPublicSummary: Codable, Equatable, Sendable {
    enum Metric: String, CaseIterable, Sendable { case starActions, distinctStarredRepos, reposWithWriting }

    let year: Int
    let starActions: Int?
    let distinctStarredRepos: Int?
    let reposWithWriting: Int?
    let starCoverage: String?
    let localCoverage: String?

    init(report: AnnualReportSnapshot, metrics: Set<Metric>) {
        let counts = report.knowledge.shareCounts
        year = report.key.year
        starActions = metrics.contains(.starActions) ? counts.starActions : nil
        distinctStarredRepos = metrics.contains(.distinctStarredRepos) ? counts.distinctStarredRepos : nil
        reposWithWriting = metrics.contains(.reposWithWriting) ? counts.reposWithWriting : nil
        starCoverage = metrics.isDisjoint(with: [.starActions, .distinctStarredRepos]) ? nil : counts.starCoverage.rawValue
        localCoverage = metrics.contains(.reposWithWriting) ? counts.localCoverage.rawValue : nil
    }

    func value(for metric: Metric) -> Int? {
        switch metric {
        case .starActions: starActions
        case .distinctStarredRepos: distinctStarredRepos
        case .reposWithWriting: reposWithWriting
        }
    }
}

/// 模型只接收有来源的数字和时间范围。回复必须能还原到同一快照的事实编号。
struct AnnualReportInterpretation: Codable, Equatable, Sendable {
    struct Observation: Codable, Equatable, Sendable {
        let text: String
        let evidence: [String]
    }

    struct Input: Encodable, Sendable {
        let year: Int
        let timeZone: String
        let through: String
        let starCoverage: String
        let localCoverage: String
        let facts: [String: Int]

        init(_ report: AnnualReportSnapshot) {
            let counts = report.knowledge.shareCounts
            year = report.key.year
            timeZone = report.key.timeZone.identifier
            through = min(report.knowledge.cutoff, report.knowledge.window.end.addingTimeInterval(-1)).ISO8601Format()
            starCoverage = counts.starCoverage.rawValue
            localCoverage = counts.localCoverage.rawValue
            var values: [String: Int] = [:]
            values["starActions"] = counts.starActions
            values["distinctStarredRepos"] = counts.distinctStarredRepos
            values["reposWithWriting"] = counts.reposWithWriting
            if case let .available(source) = report.github {
                values["contributions"] = source.calendar.totalContributions
            }
            facts = values
        }
    }

    enum Failure: Error { case noEvidence, invalidResponse, snapshotChanged }
    let locale: String
    let observations: [Observation]

    /// 引用与数字同时校验。无法联系模型、未知编号或未经证实的数字均保留已有离线摘要。
    init(response: String, input: Input, locale: String) throws {
        struct Answer: Decodable { let observations: [Observation] }
        let answer = try JSONDecoder().decode(Answer.self, from: Data(response.utf8))
        guard (1...3).contains(answer.observations.count) else { throw Failure.invalidResponse }
        for item in answer.observations {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowed = Set(item.evidence.compactMap { input.facts[$0] })
            guard !text.isEmpty, text.count <= 400, !item.evidence.isEmpty,
                  item.evidence.allSatisfy({ input.facts[$0] != nil }),
                  text.matches(of: /[-+−]?\d+(?:[.,٫٬]\d+)*(?:\s*[%％‰])?/).allSatisfy({
                      Int($0.output).map(allowed.contains) == true
                  }) else {
                throw Failure.invalidResponse
            }
        }
        self.locale = locale
        observations = answer.observations
    }
}
