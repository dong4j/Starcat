// V199-07 的事务待传账本：只记业务键与变更身份，从不在编辑线程访问 CloudKit。

import Foundation
import GRDB

/// 用 SQLite 触发器覆盖实际落库路径（UI、Companion、MCP、批量、Unstar 清理）。
/// 触发器按净字段变化记录；没有绑定范围时乃至旧库迁移时，不扫描或出队。
enum ICloudSyncChangeJournal {
    /// 迁移中的表达式与表名均为源码常量。业务值只能通过 NEW/OLD 或 SQL 参数传入。
    static func installTriggers(in db: Database) throws {
        try db.execute(sql: """
            CREATE VIEW icloud_change_capture_scope AS
                SELECT a.*, s.sync_search_history, s.is_enabled
                FROM icloud_local_business_scope a JOIN icloud_sync_scopes s USING (github_user_id, icloud_user_key)
                WHERE a.capture_changes = 1;
            """)
        let repoExists = "EXISTS (SELECT 1 FROM repos WHERE id = OLD.repo_id)"
        let visibleLocally = "EXISTS (SELECT 1 FROM repos WHERE id = NEW.repo_id AND is_private = 0 AND access_state = 'accessible')"
        let customTag = "EXISTS (SELECT 1 FROM tags WHERE id = NEW.tag_id AND is_preset = 0)"
        for (command, row, test) in [
            ("INSERT", "NEW", "NEW.is_preset = 0"),
            ("UPDATE", "NEW", "NEW.is_preset = 0 AND (NEW.name IS NOT OLD.name OR NEW.color IS NOT OLD.color OR NEW.icon IS NOT OLD.icon OR NEW.parent_id IS NOT OLD.parent_id OR NEW.sort_order IS NOT OLD.sort_order)"),
            ("DELETE", "OLD", "OLD.is_preset = 0"),
        ] {
            try trigger(db, table: "tags", command: command, kind: "tag", key: "\(row).id", when: test)
        }
        // 删除自建标签产生标签墓碑；边 DELETE 时只有仓库和标签仍在才视作主动解除。
        try trigger(db, table: "repo_tags", command: "INSERT", kind: "repo-tag", key: "NEW.repo_id || ':' || NEW.tag_id",
                    when: "\(visibleLocally) AND \(customTag)")
        try trigger(db, table: "repo_tags", command: "DELETE", kind: "repo-tag", key: "OLD.repo_id || ':' || OLD.tag_id",
                    when: "\(repoExists) AND EXISTS (SELECT 1 FROM tags WHERE id = OLD.tag_id AND is_preset = 0)")

        // 正文、阅读、入库三条独立记录。删除 repo_notes 仅在父仓库仍存在时为领域清理。
        let fields = [
            ("note", "NEW.content IS NOT NULL OR NEW.edited_at IS NOT NULL", "NEW.content IS NOT OLD.content OR NEW.is_ai_generated IS NOT OLD.is_ai_generated", "0"),
            ("reading-status", "NEW.status != 'unread'", "NEW.status IS NOT OLD.status", "automatic_reading"),
            ("library-membership", "NEW.library_state != 'outside_library' OR NEW.library_updated_at IS NOT NULL", "NEW.library_state IS NOT OLD.library_state", "automatic_membership"),
        ]
        for (kind, inserted, changed, automatic) in fields {
            try trigger(db, table: "repo_notes", command: "INSERT", kind: kind, key: "CAST(NEW.repo_id AS TEXT)",
                        when: "\(visibleLocally) AND (\(inserted))", automatic: automatic)
            try trigger(db, table: "repo_notes", command: "UPDATE", kind: kind, key: "CAST(NEW.repo_id AS TEXT)",
                        when: "\(visibleLocally) AND (\(changed))", automatic: automatic)
            let existed = inserted.replacingOccurrences(of: "NEW.", with: "OLD.")
            try trigger(db, table: "repo_notes", command: "DELETE", kind: kind, key: "CAST(OLD.repo_id AS TEXT)",
                        when: "\(repoExists) AND (\(existed))")
        }
        for (kind, field) in [("release-subscription", "is_subscribed"), ("release-notifications", "notify_enabled")] {
            try trigger(db, table: "release_subscriptions", command: "INSERT", kind: kind,
                        key: "CAST(NEW.repo_id AS TEXT)", when: visibleLocally)
            try trigger(db, table: "release_subscriptions", command: "UPDATE", kind: kind,
                        key: "CAST(NEW.repo_id AS TEXT)", when: "\(visibleLocally) AND NEW.\(field) IS NOT OLD.\(field)")
        }
    }

    /// 自动已读、首次使用联动入库仍记录实际变化，但旧设备并发显式选择优先。
    static func setAutomaticReading(_ active: Bool, in db: Database) throws {
        try db.execute(sql: "UPDATE icloud_local_business_scope SET automatic_reading = ?", arguments: [active])
    }

    static func setAutomaticMembership(_ active: Bool, in db: Database) throws {
        try db.execute(sql: "UPDATE icloud_local_business_scope SET automatic_membership = ?", arguments: [active])
    }

    /// 历史只有指定入口能触发出站；自动 50 条淘汰与本机清空不能落删除标记。
    static func recordSearch(_ query: String, deleted: Bool, in db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT is_enabled AND sync_search_history FROM icloud_change_capture_scope") == true else { return }
        // 先保留 opt-in 正文：即使紧接着被本机容量淘汰，也不能丢待传项。
        let payload = try deleted ? nil : SearchHistory.fetchOne(db, sql: "SELECT * FROM search_history WHERE query_lower = ?", arguments: [query])
            .map { try JSONEncoder().encode(ICloudSyncProjection.search($0)) }
        try db.execute(sql: """
            INSERT INTO icloud_sync_dirty (github_user_id, icloud_user_key, kind, business_key, change_id, is_deleted, is_automatic, payload)
            SELECT github_user_id, icloud_user_key, 'search-history', ?, lower(hex(randomblob(16))), ?, 0, ?
            FROM icloud_change_capture_scope WHERE is_enabled = 1 AND sync_search_history = 1
            ON CONFLICT(github_user_id, icloud_user_key, kind, business_key) DO UPDATE SET
                change_id = excluded.change_id, is_deleted = excluded.is_deleted, payload = excluded.payload;
            """, arguments: [ICloudSyncPayload.searchKey(query), deleted, payload])
    }

    /// 如果网络回执迟于一次新的本地编辑，只确认实际已发送的版本。
    static func acknowledge(scope: ICloudSyncScope, kind: String, key: String, changeID: String, in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM icloud_sync_dirty
            WHERE github_user_id = ? AND icloud_user_key = ? AND kind = ? AND business_key = ? AND change_id = ?
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, kind, key, changeID])
    }

    private static func trigger(_ db: Database, table: String, command: String, kind: String,
                                key: String, when condition: String, automatic: String = "0") throws {
        let name = "icloud_dirty_\(table)_\(kind.replacingOccurrences(of: "-", with: "_"))_\(command.lowercased())"
        try db.execute(sql: """
            CREATE TRIGGER \(name) AFTER \(command) ON \(table)
            WHEN \(condition)
            BEGIN
                INSERT INTO icloud_sync_dirty (github_user_id, icloud_user_key, kind, business_key, change_id, is_deleted, is_automatic)
                SELECT github_user_id, icloud_user_key, '\(kind)', \(key), lower(hex(randomblob(16))), \(command == "DELETE" ? 1 : 0), \(automatic)
                FROM icloud_change_capture_scope WHERE 1
                ON CONFLICT(github_user_id, icloud_user_key, kind, business_key) DO UPDATE SET
                    change_id = excluded.change_id, is_deleted = excluded.is_deleted, is_automatic = excluded.is_automatic;
            END;
            """)
    }
}
