// iCloud 用户数据同步的本机身份、同意与区域账本。
// 不读取系统账号，也不发起云请求；由调用方提供已核实的账号与当前用户库。

import CryptoKit
import Foundation
import GRDB

/// iCloud 私有库隔离 Apple 用户；本机账本还必须带上 GitHub ID 与容器。
/// 不保存 CloudKit 返回的原始用户标识，也不把指纹作为业务字段上传。
struct ICloudSyncScope: Equatable, Sendable {
    let githubUserID: Int64
    let iCloudUserKey: String

    fileprivate init(githubUserID: Int64, localKey: String) {
        self.githubUserID = githubUserID
        iCloudUserKey = localKey
    }

    init?(githubUserID: Int64?, container: String, iCloudRecordName: String) {
        guard let githubUserID, githubUserID > 0, !container.isEmpty, !iCloudRecordName.isEmpty else { return nil }
        self.githubUserID = githubUserID
        iCloudUserKey = SHA256.hash(data: Data("\(container.utf8.count):\(container)\(iCloudRecordName)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// 两区共用同步开关，各自保留读写进度。
enum ICloudSyncZone: String, Sendable {
    case userData = "user-data"
    case searchHistory = "search-history"
}

/// 存储操作接受当前事务的 `Database`。切库后不能从新 writer 继续使用旧请求的账本。
enum ICloudSyncLocalLedger {
    static func activeScope(githubUserID: Int64, in db: Database) throws -> ICloudSyncScope? {
        try String.fetchOne(db, sql: "SELECT icloud_user_key FROM icloud_local_business_scope WHERE github_user_id = ?",
                            arguments: [githubUserID]).map { .init(githubUserID: githubUserID, localKey: $0) }
    }

    /// 当前组合的脱敏摘要。两区均成功过才有整轮同步时间。
    static func status(githubUserID: Int64, phase: ICloudSyncStatus.Phase, canSync: Bool, in db: Database) throws -> ICloudSyncStatus {
        guard let scope = try activeScope(githubUserID: githubUserID, in: db) else {
            return .init(phase: phase == .idle ? .disabled : phase)
        }
        let enabled = try isEnabled(for: scope, in: db)
        var effective = phase
        if phase == .idle || phase == .disabled {
            effective = !enabled ? .disabled : (canSync ? .idle : .requiresPro)
        }
        let pending = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM icloud_sync_dirty WHERE github_user_id = ? AND icloud_user_key = ?
            """, arguments: [githubUserID, scope.iCloudUserKey]) ?? 0
        let received = try Row.fetchOne(db, sql: """
            SELECT COUNT(CASE WHEN pending_apply = 1 THEN 1 END) AS pending,
                   COUNT(conflict_local_value) AS conflicts FROM icloud_sync_received
            WHERE github_user_id = ? AND icloud_user_key = ?
            """, arguments: [githubUserID, scope.iCloudUserKey])
        let last = try String.fetchOne(db, sql: """
            SELECT MIN(last_success_at) FROM icloud_sync_zones
            WHERE github_user_id = ? AND icloud_user_key = ?
            HAVING COUNT(last_success_at) = 2
            """, arguments: [githubUserID, scope.iCloudUserKey])
        let deferred: Int = received?["pending"] ?? 0
        return .init(phase: effective, enabled: enabled,
                     pendingCount: pending + deferred, conflictCount: received?["conflicts"] ?? 0, lastSuccess: last)
    }

    static func isEnabled(for scope: ICloudSyncScope, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT is_enabled FROM icloud_sync_scopes
            WHERE github_user_id = ? AND icloud_user_key = ?
            """, arguments: [scope.githubUserID, scope.iCloudUserKey]) == true
    }

    /// 渠道导入使用新的客户端同意和游标；身份绑定只用于保全复制来的本地资料。
    static func resetImportedConsent(in db: Database) throws {
        guard try db.tableExists("icloud_sync_scopes") else { return }
        try db.execute(sql: """
            UPDATE icloud_sync_scopes SET is_enabled = 0;
            DELETE FROM icloud_sync_zones;
            DELETE FROM icloud_sync_dirty;
            """)
    }

    /// 仅在 App 的显式同意路径设置；默认读取不会隐式创建或授权任何组合。
    static func setEnabled(_ enabled: Bool, for scope: ICloudSyncScope, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO icloud_sync_scopes (github_user_id, icloud_user_key, is_enabled)
            VALUES (?, ?, ?)
            ON CONFLICT(github_user_id, icloud_user_key) DO UPDATE SET is_enabled = excluded.is_enabled
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, enabled])
        if !enabled {
            // 暂停期间不采集历史待传项，恢复后用首次扫描拾取现存关键词。
            try db.execute(sql: """
                UPDATE icloud_sync_zones SET first_merge_completed = 0
                WHERE github_user_id = ? AND icloud_user_key = ? AND zone = 'search-history'
                """, arguments: [scope.githubUserID, scope.iCloudUserKey])
        }
    }
}
