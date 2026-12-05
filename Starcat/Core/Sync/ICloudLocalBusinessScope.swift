// V199-07 的本机 GitHub + iCloud 整理资料切换。
// 数据库仍由 GitHub 账号拥有；只有整理资料与其私有索引投影切换，归档不上云。

import Foundation
import GRDB

/// 调用必须在当前 GitHub 库的写事务内，并在应用停止旧范围的索引工作后执行。
/// 活动组合复用既有业务表，停用组合只保存一份归档，不改变 Stars、Lists 或其他查询的业务契约。
enum ICloudLocalBusinessScope {
    enum StartingData: Equatable, Sendable {
        /// 首次绑定现有资料，或显式许可将一份现有整理资料作为新组合的起点。
        case current
        /// 返回已绑定组合时恢复归档；未绑定的新组合从空白整理资料开始。
        case savedOrEmpty
    }

    enum ChangeError: Error {
        case mismatchedGitHubAccount
        case missingInitialConsent
    }

    /// 同意和活动组合必须同时提交，取消期间不能留下只切范围却未记录选择的库。
    static func activateAndEnable(_ scope: ICloudSyncScope, startingData: StartingData,
                                  currentGitHubID: Int64?, in db: Database) throws {
        try activate(scope, startingData: startingData, currentGitHubID: currentGitHubID, in: db)
        var consent = try ICloudSyncLocalLedger.consent(for: scope, in: db)
        consent.isEnabled = true
        try ICloudSyncLocalLedger.saveConsent(consent, for: scope, in: db)
    }

    static func activate(_ scope: ICloudSyncScope, startingData: StartingData,
                         currentGitHubID: Int64?, in db: Database) throws {
        let githubID = scope.githubUserID
        let key = scope.iCloudUserKey
        guard currentGitHubID == githubID else { throw ChangeError.mismatchedGitHubAccount }
        let previousKey = try String.fetchOne(db, sql: """
            SELECT icloud_user_key FROM icloud_local_business_scope WHERE github_user_id = ?
            """, arguments: [githubID])
        guard previousKey != key else { return }
        // 旧库尚无归属，不能在首次绑定时用空快照覆盖已有用户资料。
        guard previousKey != nil || startingData == .current else { throw ChangeError.missingInitialConsent }
        try db.execute(sql: """
            INSERT OR IGNORE INTO icloud_sync_scopes (github_user_id, icloud_user_key) VALUES (?, ?)
            """, arguments: [githubID, key])

        if let previousKey {
            // 归档恢复不是用户新编辑，删除／重插不得给旧组合伪造云变更。
            try db.execute(sql: "UPDATE icloud_local_business_scope SET capture_changes = 0 WHERE github_user_id = ?", arguments: [githubID])
            let current = try Snapshot.capture(db)
            try db.execute(sql: """
                INSERT INTO icloud_local_business_archive (github_user_id, icloud_user_key, snapshot)
                VALUES (?, ?, ?)
                """, arguments: [githubID, previousKey, JSONEncoder().encode(current)])
            try parkPrivateProjections(githubID: githubID, key: previousKey, in: db)

            let saved = try Data.fetchOne(db, sql: """
                SELECT snapshot FROM icloud_local_business_archive WHERE github_user_id = ? AND icloud_user_key = ?
                """, arguments: [githubID, key])
            let target = try saved.map { try JSONDecoder().decode(Snapshot.self, from: $0) }
                ?? (startingData == .current ? current.withoutRAGRemovalChoices() : Snapshot())
            try target.install(in: db)
            try db.execute(sql: """
                DELETE FROM icloud_local_business_archive WHERE github_user_id = ? AND icloud_user_key = ?
                """, arguments: [githubID, key])
            try restorePrivateProjections(githubID: githubID, key: key, in: db)
        }

        try db.execute(sql: """
            INSERT INTO icloud_local_business_scope (github_user_id, icloud_user_key) VALUES (?, ?)
            ON CONFLICT(github_user_id) DO UPDATE SET icloud_user_key = excluded.icloud_user_key, capture_changes = 1
            """, arguments: [githubID, key])
    }

    /// 索引正文和人工改写／排除不复制到新组合。停用时暂让出 source 身份，但不删除分片，
    /// 因为会话引用和人工覆盖仍依赖原分片主键。外部检索回来的 ID 也必须通过活动视图水合。
    private static func parkPrivateProjections(githubID: Int64, key: String, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO icloud_local_inactive_rag_chunks (chunk_id, github_user_id, icloud_user_key, original_source_id)
            SELECT id, ?, ?, source_id FROM rag_active_chunks WHERE source IN ('notes', 'metadata');
            UPDATE rag_chunks SET source_id = 'icloud-inactive:' || id, embedding_claim_id = NULL
            WHERE id IN (
                SELECT chunk_id FROM icloud_local_inactive_rag_chunks WHERE github_user_id = ? AND icloud_user_key = ?
            );
            """, arguments: [githubID, key, githubID, key])
    }

    private static func restorePrivateProjections(githubID: Int64, key: String, in db: Database) throws {
        try db.execute(sql: """
            UPDATE rag_chunks SET source_id = (
                SELECT original_source_id FROM icloud_local_inactive_rag_chunks WHERE chunk_id = rag_chunks.id
            ) WHERE id IN (
                SELECT chunk_id FROM icloud_local_inactive_rag_chunks WHERE github_user_id = ? AND icloud_user_key = ?
            );
            DELETE FROM icloud_local_inactive_rag_chunks WHERE github_user_id = ? AND icloud_user_key = ?;
            """, arguments: [githubID, key, githubID, key])
    }

    /// 本机存储模型有意区别于云白名单；保留用户原始行状态和属于这台 Mac 的 Release 游标。
    private struct Snapshot: Codable {
        var tags: [Tag] = []
        var repoTags: [RepoTag] = []
        var notes: [RepoNote] = []
        var releaseSubscriptions: [ReleaseSubscription] = []
        var searchHistory: [SearchHistory] = []
        var removedProjections: [RemovedProjection] = []

        static func capture(_ db: Database) throws -> Self {
            try Self(
                tags: Tag.fetchAll(db, sql: "SELECT * FROM tags WHERE is_preset = 0"),
                repoTags: RepoTag.fetchAll(db, sql: "SELECT rt.* FROM repo_tags rt JOIN tags t ON t.id = rt.tag_id WHERE t.is_preset = 0"),
                notes: RepoNote.fetchAll(db),
                releaseSubscriptions: ReleaseSubscription.fetchAll(db),
                searchHistory: SearchHistory.fetchAll(db),
                removedProjections: RemovedProjection.fetchAll(db, sql: """
                    SELECT repo_id, source, source_id, chunk_key, removed_at FROM rag_chunk_tombstones
                    WHERE source IN ('notes', 'metadata')
                    """)
            )
        }

        func withoutRAGRemovalChoices() -> Self {
            var copy = self
            copy.removedProjections = []
            return copy
        }

        func install(in db: Database) throws {
            // 父标签可能在快照中排在子标签之后，事务提交前 SQLite 仍会检查最终的外键状态。
            try db.execute(sql: """
                PRAGMA defer_foreign_keys = ON;
                DELETE FROM tags WHERE is_preset = 0;
                DELETE FROM repo_notes;
                DELETE FROM release_subscriptions;
                DELETE FROM search_history;
                DELETE FROM rag_chunk_tombstones WHERE source IN ('notes', 'metadata');
                """)
            for var row in tags { try row.insert(db) }
            for var row in repoTags { try row.insert(db) }
            for var row in notes { try row.insert(db) }
            for var row in releaseSubscriptions { try row.insert(db) }
            for var row in searchHistory { try row.insert(db) }
            for var row in removedProjections { try row.insert(db) }
        }
    }

    /// 永久删除的笔记分片在切回原组合后仍不能被重建复活。
    private struct RemovedProjection: Codable, FetchableRecord, MutablePersistableRecord {
        static let databaseTableName = "rag_chunk_tombstones"
        var repo_id: Int64
        var source: String
        var source_id: String
        var chunk_key: String
        var removed_at: String
    }
}
