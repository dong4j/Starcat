//
//  OpenSSFScoreRepository.swift
//  Starcat
//
//  OpenSSF Scorecard GRDB 仓库。
//
//  职责边界：
//  - 本层只做缓存读写与 TTL 候选查询，不发网络。
//  - TTL 判断统一基于 fetched_at（最近一次尝试时间），失败态也进入冷却期。
//

import Foundation
import GRDB

protocol OpenSSFScoreRepositoryProtocol: Sendable {
    func record(for repoId: Int64) async throws -> OpenSSFScoreRecord?
    func records(for repoIds: [Int64]) async throws -> [Int64: OpenSSFScoreRecord]
    func upsert(_ record: OpenSSFScoreRecord) async throws
    func staleRefreshCandidateRepos(now: Date, limit: Int) async throws -> [Repo]
    func coverageSummary() async throws -> OpenSSFScoreCoverageSummary
}

/// OpenSSF 首次补齐覆盖率。
///
/// `fetchedTotal` 统计所有已有 `open_ssf_scores` 行，包括 success / notIndexed / failure。
/// 失败态也写入 fetched_at 并进入 TTL 冷却，所以这里把它视为“已尝试”，后续由 24h poller 兜底重试。
struct OpenSSFScoreCoverageSummary: Equatable, Sendable {
    let fetchedTotal: Int
    let candidateTotal: Int
}

struct GRDBOpenSSFScoreRepository: OpenSSFScoreRepositoryProtocol, Sendable {
    private let database: any DatabaseManaging

    init(database: any DatabaseManaging) {
        self.database = database
    }

    func record(for repoId: Int64) async throws -> OpenSSFScoreRecord? {
        try await database.writer.read { db in
            try OpenSSFScoreRecord.fetchOne(db, key: repoId)
        }
    }

    func records(for repoIds: [Int64]) async throws -> [Int64: OpenSSFScoreRecord] {
        guard !repoIds.isEmpty else { return [:] }
        return try await database.writer.read { db in
            let records = try OpenSSFScoreRecord
                .filter(repoIds.contains(Column("repo_id")))
                .fetchAll(db)
            return Dictionary(uniqueKeysWithValues: records.map { ($0.repoId, $0) })
        }
    }

    func upsert(_ record: OpenSSFScoreRecord) async throws {
        try await database.writer.write { db in
            var mutable = record
            try mutable.save(db)
        }
    }

    func staleRefreshCandidateRepos(now: Date, limit: Int) async throws -> [Repo] {
        let successCutoff = ISO8601DateFormatter.shared.string(from: now.addingTimeInterval(-OpenSSFScoreRefreshPolicy.successTTL))
        let notIndexedCutoff = ISO8601DateFormatter.shared.string(from: now.addingTimeInterval(-OpenSSFScoreRefreshPolicy.notIndexedTTL))
        let failureCutoff = ISO8601DateFormatter.shared.string(from: now.addingTimeInterval(-OpenSSFScoreRefreshPolicy.failureTTL))

        return try await database.writer.read { db in
            try Repo.fetchAll(
                db,
                sql: """
                SELECT repos.*
                FROM repos
                LEFT JOIN open_ssf_scores s ON s.repo_id = repos.id
                LEFT JOIN repo_notes rn ON rn.repo_id = repos.id
                WHERE (repos.is_starred = 1 OR rn.library_state = 'in_library')
                  AND repos.access_state = 'accessible'
                  AND repos.is_private = 0
                  AND (
                    s.repo_id IS NULL
                    OR (s.fetch_status = 'success' AND s.fetched_at <= ?)
                    OR (s.fetch_status = 'notIndexed' AND s.fetched_at <= ?)
                    OR (s.fetch_status IN ('networkError', 'parseError') AND s.fetched_at <= ?)
                  )
                ORDER BY
                    CASE WHEN repos.is_starred = 1 THEN 0 ELSE 1 END,
                    COALESCE(repos.starred_at, rn.library_updated_at, repos.cached_at) DESC
                LIMIT ?
                """,
                arguments: [successCutoff, notIndexedCutoff, failureCutoff, limit]
            )
        }
    }

    func coverageSummary() async throws -> OpenSSFScoreCoverageSummary {
        try await database.writer.read { db in
            let candidateTotal = try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*)
                FROM repos
                LEFT JOIN repo_notes rn ON rn.repo_id = repos.id
                WHERE (repos.is_starred = 1 OR rn.library_state = 'in_library')
                  AND repos.access_state = 'accessible'
                  AND repos.is_private = 0
                """
            ) ?? 0
            let fetchedTotal = try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*)
                FROM repos r
                INNER JOIN open_ssf_scores s ON s.repo_id = r.id
                LEFT JOIN repo_notes rn ON rn.repo_id = r.id
                WHERE (r.is_starred = 1 OR rn.library_state = 'in_library')
                  AND r.access_state = 'accessible'
                  AND r.is_private = 0
                """
            ) ?? 0
            return OpenSSFScoreCoverageSummary(fetchedTotal: fetchedTotal, candidateTotal: candidateTotal)
        }
    }
}

enum OpenSSFScoreRefreshPolicy {
    static let successTTL: TimeInterval = 30 * 24 * 60 * 60
    static let notIndexedTTL: TimeInterval = 7 * 24 * 60 * 60
    static let failureTTL: TimeInterval = 24 * 60 * 60

    static func shouldRefresh(_ record: OpenSSFScoreRecord?, now: Date = Date(), force: Bool = false) -> Bool {
        guard !force else { return true }
        guard let record, let fetched = record.fetchedDate else { return true }

        let ttl: TimeInterval = switch record.fetchStatus {
        case .success: successTTL
        case .notIndexed: notIndexedTTL
        case .networkError, .parseError: failureTTL
        }
        return now.timeIntervalSince(fetched) >= ttl
    }
}
