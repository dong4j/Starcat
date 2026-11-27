//
//  ReadmePrefetchRepository.swift
//  Starcat
//
//  README 后台预拉 Repository。
//
//  模块级说明：
//  - 负责从 SQLite 中挑选需要预拉的 active repo（starred 或已入库）；
//  - 负责持久化 `readme_prefetch_states` 的调度状态；
//  - 不发网络、不处理 UI 状态，保持与 `ReadmePrefetchService` 分层。
//

import Foundation
import GRDB

/// 当前 active repo（starred 或已入库）的 README 预拉覆盖情况。
struct ReadmePrefetchCoverageSummary: Equatable, Sendable {
    /// 历史字段名沿用 starredTotal，当前语义已升级为 active scope total。
    let starredTotal: Int
    let prefetchedTotal: Int

    var isAllPrefetched: Bool {
        starredTotal > 0 && prefetchedTotal >= starredTotal
    }
}

/// 当前 README 预拉剩余候选的最早重试时间。
struct ReadmePrefetchRetrySummary: Equatable, Sendable {
    let nextRetryAt: Date?
}

/// README 后台预拉持久化层。
struct ReadmePrefetchRepository: Sendable {

    private let database: any DatabaseManaging

    init(database: any DatabaseManaging) {
        self.database = database
    }

    /// 取一批当前应处理的 active repo。
    ///
    /// 排序策略：
    /// 1. 缺 HTML 的 repo 最优先，因为详情页秒开依赖它；
    /// 2. 已有 HTML 但缺 Markdown 的 repo 次之；
    /// 3. HTML 超过 soft TTL 的 repo 最后做条件刷新；
    /// 4. 同级按 starred_at / library_updated_at / cached_at 排序，保持与知识库集合口径一致。
    func fetchCandidates(
        now: Date,
        htmlStaleBefore: Date,
        limit: Int,
        respectRetryCooldown: Bool = true
    ) async throws -> [Repo] {
        let nowISO = ISO8601DateFormatter.shared.string(from: now)
        let staleISO = ISO8601DateFormatter.shared.string(from: htmlStaleBefore)
        let safeLimit = max(1, limit)
        let cooldownGate = respectRetryCooldown ? 1 : 0

        return try await database.writer.read { db in
            try Repo.fetchAll(
                db,
                sql: """
                SELECT r.*
                FROM repos r
                LEFT JOIN repo_notes rn ON rn.repo_id = r.id
                LEFT JOIN readmes rm ON rm.repo_id = r.id
                LEFT JOIN readme_contents rc ON rc.repo_id = r.id
                LEFT JOIN readme_prefetch_states ps ON ps.repo_id = r.id
                WHERE (r.is_starred = 1 OR rn.library_state = 'in_library')
                  AND r.access_state = 'accessible'
                  AND r.is_private = 0
                  AND (? = 0 OR ps.next_retry_at IS NULL OR ps.next_retry_at <= ?)
                  AND (
                        rm.repo_id IS NULL
                     OR rc.repo_id IS NULL
                     OR rm.cached_at <= ?
                  )
                ORDER BY
                  CASE WHEN rm.repo_id IS NULL THEN 0 ELSE 1 END,
                  CASE WHEN rc.repo_id IS NULL THEN 0 ELSE 1 END,
                  rm.cached_at ASC,
                  COALESCE(r.starred_at, rn.library_updated_at, r.cached_at) DESC,
                  r.id DESC
                LIMIT ?
                """,
                arguments: [cooldownGate, nowISO, staleISO, safeLimit]
            )
        }
    }

    /// 统计当前 active repo 中已被 README 预拉覆盖的数量。
    ///
    /// `fetchCandidates` 只回答“本轮还有谁需要处理”，无法区分“没有候选项”是因为全部完成、
    /// 暂无 Star，还是剩余仓库都在 retry 冷却中。设置页需要这个 summary 给出准确用户态状态。
    ///
    /// 覆盖口径包含 notFound：部分 GitHub 仓库天然没有 README，如果只把 HTML + Markdown
    /// 都存在算完成，首次预热会被这些 repo 永久卡住。notFound 仍保留在
    /// `readme_prefetch_states` 中，普通清理 README 缓存不会抹掉这个结论。
    func coverageSummary() async throws -> ReadmePrefetchCoverageSummary {
        try await database.writer.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT
                    COUNT(*) AS starred_total,
                    COALESCE(SUM(
                        CASE
                            WHEN rm.repo_id IS NOT NULL AND rc.repo_id IS NOT NULL THEN 1
                            WHEN ps.html_status = 'notFound' OR ps.markdown_status = 'notFound' THEN 1
                            ELSE 0
                        END
                    ), 0) AS prefetched_total
                FROM repos r
                LEFT JOIN repo_notes rn ON rn.repo_id = r.id
                LEFT JOIN readmes rm ON rm.repo_id = r.id
                LEFT JOIN readme_contents rc ON rc.repo_id = r.id
                LEFT JOIN readme_prefetch_states ps ON ps.repo_id = r.id
                WHERE (r.is_starred = 1 OR rn.library_state = 'in_library')
                  AND r.access_state = 'accessible'
                  AND r.is_private = 0
                """
            )

            return ReadmePrefetchCoverageSummary(
                starredTotal: row?["starred_total"] ?? 0,
                prefetchedTotal: row?["prefetched_total"] ?? 0
            )
        }
    }

    /// 查找当前未覆盖 README 候选中最早可重试时间。
    ///
    /// coordinator 在“没有可跑候选但覆盖率未满”时调用它决定暂停到什么时候。
    /// 如果返回 nil，说明没有持久化冷却时间，调用方应使用保守的短延迟兜底。
    func nextRetryForPendingCandidates(now: Date, htmlStaleBefore: Date) async throws -> Date? {
        let nowISO = ISO8601DateFormatter.shared.string(from: now)
        let staleISO = ISO8601DateFormatter.shared.string(from: htmlStaleBefore)

        return try await database.writer.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                SELECT MIN(ps.next_retry_at) AS next_retry_at
                FROM repos r
                LEFT JOIN repo_notes rn ON rn.repo_id = r.id
                LEFT JOIN readmes rm ON rm.repo_id = r.id
                LEFT JOIN readme_contents rc ON rc.repo_id = r.id
                LEFT JOIN readme_prefetch_states ps ON ps.repo_id = r.id
                WHERE (r.is_starred = 1 OR rn.library_state = 'in_library')
                  AND r.access_state = 'accessible'
                  AND r.is_private = 0
                  AND ps.next_retry_at IS NOT NULL
                  AND ps.next_retry_at > ?
                  AND (
                        rm.repo_id IS NULL
                     OR rc.repo_id IS NULL
                     OR rm.cached_at <= ?
                  )
                  AND NOT (ps.html_status = 'notFound' OR ps.markdown_status = 'notFound')
                """,
                arguments: [nowISO, staleISO]
            )
            let value: String? = row?["next_retry_at"]
            return value.flatMap { ISO8601DateFormatter.shared.date(from: $0) }
        }
    }

    /// 读取单仓库预拉状态。测试和状态面板细节排查使用。
    func state(repoId: Int64) async throws -> ReadmePrefetchStateRecord? {
        try await database.writer.read { db in
            try ReadmePrefetchStateRecord.fetchOne(db, key: repoId)
        }
    }

    /// 写入单仓库预拉结果。
    ///
    /// 成功时清掉 `next_retry_at`，失败时由 service 传入退避后的时间。这里不自己计算退避，
    /// 是为了让网络错误、404、rate limit 能在业务层按不同规则处理。
    func upsert(_ record: ReadmePrefetchStateRecord) async throws {
        try await database.writer.write { db in
            var copy = record
            try copy.upsert(db)
        }
    }
}
