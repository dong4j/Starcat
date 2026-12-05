// 在 GRDB 事务内把云记录映射回白名单领域字段，不经过带有本地按钮副作用的仓储方法。

import Foundation
import GRDB

/// 入站依赖未就绪时返回 pending，由执行器和游标一起保留原记录；不伪造 GitHub 仓库或 Star。
/// `publicRepository` 仅来自已确认 GitHub 可见性的响应，不把已缓存的本机占位行当作授权。
enum ICloudSyncDomainStore {
    static func apply(_ mutation: ICloudSyncMutation, zone: ICloudSyncZone,
                      publicRepository: ICloudSyncProjection.PublicRepository?, now: String, in db: Database) throws -> Bool {
        guard let separator = mutation.recordName.firstIndex(of: ":") else { throw InvalidRecord() }
        let kind = String(mutation.recordName[..<separator])
        let key = String(mutation.recordName[mutation.recordName.index(after: separator)...])
        guard !key.isEmpty, (kind == "search-history") == (zone == .searchHistory) else { throw InvalidRecord() }
        if let payload = mutation.payload, payload.recordName != mutation.recordName { throw InvalidRecord() }
        guard let repoID = try repositoryID(kind: kind, key: key) else {
            switch kind {
            case "tag": return try applyTag(mutation.payload, id: key, now: now, in: db)
            case "search-history": return try applyHistory(mutation.payload, key: key, now: now, in: db)
            default: throw InvalidRecord()
            }
        }
        guard let publicRepository, publicRepository.repoID == repoID else { return false }
        let localVisibility = try Bool.fetchOne(db, sql: "SELECT is_private = 0 AND access_state = 'accessible' FROM repos WHERE id = ?", arguments: [repoID])
        if localVisibility == false { return false }
        if localVisibility == nil {
            // 只新建已核实 GitHub 父行；现有 repo metadata 和 Stars/Lists 均不改动。
            if mutation.payload == nil { return true }
            var row = publicRepository.repo
            try row.insert(db)
        }
        switch kind {
        case "repo-tag":
            let tagID = String(key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[1])
            if mutation.payload == nil {
                try db.execute(sql: "DELETE FROM repo_tags WHERE repo_id = ? AND tag_id = ?", arguments: [repoID, tagID])
            } else {
                guard try Bool.fetchOne(db, sql: "SELECT is_preset = 0 FROM tags WHERE id = ?", arguments: [tagID]) == true else { return false }
                try db.execute(sql: "INSERT OR IGNORE INTO repo_tags (repo_id, tag_id, created_at) VALUES (?, ?, ?)", arguments: [repoID, tagID, now])
            }
        case "note", "reading-status", "library-membership":
            try applyNoteField(mutation.payload, kind: kind, repoID: repoID, now: now, in: db)
        case "release-subscription", "release-notifications":
            try applyReleaseField(mutation.payload, kind: kind, repoID: repoID, now: now, in: db)
        default: throw InvalidRecord()
        }
        return true
    }

    static func repositoryID(kind: String, key: String) throws -> Int64? {
        switch kind {
        case "tag", "search-history": return nil
        case "repo-tag":
            let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty, let id = Int64(parts[0]), id > 0 else { throw InvalidRecord() }
            return id
        case "note", "reading-status", "library-membership", "release-subscription", "release-notifications":
            guard let id = Int64(key), id > 0 else { throw InvalidRecord() }
            return id
        default: throw InvalidRecord()
        }
    }

    private static func applyTag(_ payload: ICloudSyncPayload?, id: String, now: String, in db: Database) throws -> Bool {
        let old = try Tag.fetchOne(db, key: id)
        // 系统预设的本机 ID 和名称都不能被云值覆盖。
        if old?.isPreset == true { throw InvalidRecord() }
        guard case .tag(_, let name, let color, let icon, let parentID, let sortOrder) = payload else {
            guard payload == nil else { throw InvalidRecord() }
            _ = try Tag.deleteOne(db, key: id)
            return true
        }
        if let parentID {
            guard parentID != id, try Bool.fetchOne(db, sql: "SELECT is_preset = 0 FROM tags WHERE id = ?", arguments: [parentID]) == true else { return false }
        }
        var displayName = name
        var index = 2
        while try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM tags WHERE name = ? AND id <> ?)", arguments: [displayName, id]) == true {
            displayName = "\(name) (\(index))"
            index += 1
        }
        var tag = Tag(id: id, name: displayName, color: color, icon: icon, sortOrder: sortOrder,
                      isPreset: false, parentId: parentID, createdAt: old?.createdAt ?? now, updatedAt: now)
        try tag.upsert(db)
        return true
    }

    private static func applyNoteField(_ payload: ICloudSyncPayload?, kind: String, repoID: Int64, now: String, in db: Database) throws {
        if payload == nil, try RepoNote.fetchOne(db, key: repoID) == nil { return }
        try db.execute(sql: "INSERT OR IGNORE INTO repo_notes (repo_id) VALUES (?)", arguments: [repoID])
        switch payload {
        case .note(_, let body, let generated, let editedAt):
            try db.execute(sql: "UPDATE repo_notes SET content = ?, is_ai_generated = ?, edited_at = ? WHERE repo_id = ?",
                           arguments: [body, generated, editedAt, repoID])
        case .readingStatus(_, let status):
            // 不复用 updateStatus，否则收到 using 会覆盖另一条明确的入库选择。
            try db.execute(sql: "UPDATE repo_notes SET status = ? WHERE repo_id = ?", arguments: [status.rawValue, repoID])
        case .libraryMembership(_, let inLibrary):
            try db.execute(sql: "UPDATE repo_notes SET library_state = ?, library_updated_at = ? WHERE repo_id = ?",
                           arguments: [inLibrary ? "in_library" : "outside_library", now, repoID])
        case nil:
            switch kind {
            case "note": try db.execute(sql: "UPDATE repo_notes SET content = NULL, is_ai_generated = 0, edited_at = NULL WHERE repo_id = ?", arguments: [repoID])
            case "reading-status": try db.execute(sql: "UPDATE repo_notes SET status = 'unread' WHERE repo_id = ?", arguments: [repoID])
            case "library-membership": try db.execute(sql: "UPDATE repo_notes SET library_state = 'outside_library', library_updated_at = ? WHERE repo_id = ?", arguments: [now, repoID])
            default: throw InvalidRecord()
            }
        default: throw InvalidRecord()
        }
    }

    private static func applyReleaseField(_ payload: ICloudSyncPayload?, kind: String, repoID: Int64, now: String, in db: Database) throws {
        // 单独收到通知开关不能把仓库变成已订阅；本机首次轮询位置保持原样。
        try db.execute(sql: "INSERT OR IGNORE INTO release_subscriptions (repo_id, is_subscribed, created_at, modified_at) VALUES (?, 0, ?, ?)", arguments: [repoID, now, now])
        switch payload {
        case .releaseSubscription(_, let subscribed):
            try db.execute(sql: "UPDATE release_subscriptions SET is_subscribed = ? WHERE repo_id = ?", arguments: [subscribed, repoID])
        case .releaseNotifications(_, let enabled):
            try db.execute(sql: "UPDATE release_subscriptions SET notify_enabled = ? WHERE repo_id = ?", arguments: [enabled, repoID])
        case nil:
            let column = kind == "release-subscription" ? "is_subscribed" : "notify_enabled"
            try db.execute(sql: "UPDATE release_subscriptions SET \(column) = 0 WHERE repo_id = ?", arguments: [repoID])
        default: throw InvalidRecord()
        }
    }

    private static func applyHistory(_ payload: ICloudSyncPayload?, key: String, now: String, in db: Database) throws -> Bool {
        switch payload {
        case .searchHistory(let query, let count, let first, let last):
            guard !query.isEmpty, count > 0 else { throw InvalidRecord() }
            try db.execute(sql: """
                INSERT INTO search_history (id, query, query_lower, use_count, first_seen_at, last_used_at, modified_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(query_lower) DO UPDATE SET query = excluded.query,
                    use_count = excluded.use_count, first_seen_at = excluded.first_seen_at,
                    last_used_at = excluded.last_used_at, modified_at = excluded.modified_at
                """, arguments: [UUID().uuidString, query, query.lowercased(), count, first, last, now])
            let entries = try SearchHistory.fetchAll(db)
            let limit = GRDBSearchHistoryRepository.limit
            if entries.count > limit {
                let cutoffTime = Date()
                let ranked = entries.sorted { lhs, rhs in
                    let a = lhs.decayedScore(now: cutoffTime)
                    let b = rhs.decayedScore(now: cutoffTime)
                    return a == b ? lhs.queryLower < rhs.queryLower : a > b
                }
                for entry in ranked.dropFirst(limit) { _ = try SearchHistory.deleteOne(db, key: entry.id) }
            }
        case nil:
            for entry in try SearchHistory.fetchAll(db) where ICloudSyncPayload.searchKey(entry.queryLower) == key {
                _ = try SearchHistory.deleteOne(db, key: entry.id)
            }
        default: throw InvalidRecord()
        }
        return true
    }

    struct InvalidRecord: Error {}
}
