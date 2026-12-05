// 首次只读取实际存量整理字段；已有待传键与删除证据优先于首次扫描。

import Foundation
import GRDB

/// 从当前活动业务表投影白名单。SQL 中的 is_private 只是廉价预筛，真正出站还要核实 GitHub。
enum ICloudSyncLocalSnapshot {
    static func seed(scope: ICloudSyncScope, zone: ICloudSyncZone, in db: Database) throws {
        let values: [ICloudSyncPayload]
        switch zone {
        case .searchHistory: values = try SearchHistory.fetchAll(db).map(ICloudSyncProjection.search)
        case .userData:
            let tags = try Tag.fetchAll(db)
            let byID = Dictionary(uniqueKeysWithValues: tags.map { ($0.id, $0) })
            var payloads = tags.compactMap { tag in ICloudSyncProjection.tag(tag, parent: tag.parentId.flatMap { byID[$0] }) }
            for edge in try RepoTag.fetchAll(db, sql: """
                SELECT t.* FROM repo_tags t JOIN repos r ON r.id = t.repo_id WHERE r.is_private = 0 AND r.access_state = 'accessible'
                """) {
                if let tag = byID[edge.tagId], let payload = ICloudSyncProjection.repoTag(repoID: edge.repoId, tag: tag) {
                    payloads.append(payload)
                }
            }
            for note in try RepoNote.fetchAll(db, sql: """
                SELECT n.* FROM repo_notes n JOIN repos r ON r.id = n.repo_id WHERE r.is_private = 0 AND r.access_state = 'accessible'
                """) {
                if let body = ICloudSyncProjection.note(note) { payloads.append(body) }
                let status = RepoStatus.parse(note.status)
                if status != .unread { payloads.append(.readingStatus(repoID: note.repoId, status: status)) }
                if note.libraryUpdatedAt != nil || LibraryState.parse(note.libraryState) == .inLibrary {
                    payloads.append(.libraryMembership(repoID: note.repoId, isInLibrary: LibraryState.parse(note.libraryState) == .inLibrary))
                }
            }
            for release in try ReleaseSubscription.fetchAll(db, sql: """
                SELECT s.* FROM release_subscriptions s JOIN repos r ON r.id = s.repo_id WHERE r.is_private = 0 AND r.access_state = 'accessible'
                """) {
                payloads += ICloudSyncProjection.release(release)
            }
            values = payloads
        }
        let encoder = JSONEncoder()
        for value in values {
            let record = value.recordName.split(separator: ":", maxSplits: 1)
            try db.execute(sql: """
                INSERT OR IGNORE INTO icloud_sync_dirty (github_user_id, icloud_user_key, kind, business_key, change_id, is_deleted, is_automatic, payload)
                VALUES (?, ?, ?, ?, ?, 0, 0, ?)
                """, arguments: [scope.githubUserID, scope.iCloudUserKey, String(record[0]), String(record[1]), UUID().uuidString,
                                 zone == .searchHistory ? try encoder.encode(value) : nil])
        }
    }

    static func payload(kind: String, key: String, queued: Data?, in db: Database) throws -> ICloudSyncPayload? {
        switch kind {
        case "tag":
            guard let tag = try Tag.fetchOne(db, key: key) else { return nil }
            let parent = try tag.parentId.flatMap { try Tag.fetchOne(db, key: $0) }
            return ICloudSyncProjection.tag(tag, parent: parent)
        case "search-history":
            return try queued.map { try JSONDecoder().decode(ICloudSyncPayload.self, from: $0) }
        default: break
        }
        guard let repoID = try ICloudSyncDomainStore.repositoryID(kind: kind, key: key),
              try Bool.fetchOne(db, sql: "SELECT is_private = 0 AND access_state = 'accessible' FROM repos WHERE id = ?", arguments: [repoID]) == true else { return nil }
        switch kind {
        case "repo-tag":
            let tagID = String(key.split(separator: ":", maxSplits: 1)[1])
            guard let tag = try Tag.fetchOne(db, key: tagID),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM repo_tags WHERE repo_id = ? AND tag_id = ?)", arguments: [repoID, tagID]) == true else { return nil }
            return ICloudSyncProjection.repoTag(repoID: repoID, tag: tag)
        case "note":
            return try RepoNote.fetchOne(db, key: repoID).flatMap(ICloudSyncProjection.note)
        case "reading-status":
            return try RepoNote.fetchOne(db, key: repoID).map { .readingStatus(repoID: repoID, status: RepoStatus.parse($0.status)) }
        case "library-membership":
            return try RepoNote.fetchOne(db, key: repoID).map { .libraryMembership(repoID: repoID, isInLibrary: LibraryState.parse($0.libraryState) == .inLibrary) }
        case "release-subscription":
            return try ReleaseSubscription.fetchOne(db, key: repoID).map { .releaseSubscription(repoID: repoID, isSubscribed: $0.isSubscribed) }
        case "release-notifications":
            return try ReleaseSubscription.fetchOne(db, key: repoID).map { .releaseNotifications(repoID: repoID, notifyEnabled: $0.notifyEnabled) }
        default: throw ICloudSyncDomainStore.InvalidRecord()
        }
    }

    static func setHistoryPayload(_ value: ICloudSyncPayload, scope: ICloudSyncScope, key: String, in db: Database) throws {
        try db.execute(sql: """
            UPDATE icloud_sync_dirty SET payload = ? WHERE github_user_id = ? AND icloud_user_key = ?
            AND kind = 'search-history' AND business_key = ?
            """, arguments: [try JSONEncoder().encode(value), scope.githubUserID, scope.iCloudUserKey, key])
    }
}
