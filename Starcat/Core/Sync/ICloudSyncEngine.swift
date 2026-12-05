// V199-07 本地优先推拉执行器。真实 CloudKit 和合成测试可实现同一传输契约。

import Foundation
import GRDB

/// 传输负责服务器版本检查，游标只解释成传输层不透明的 bytes。
protocol ICloudSyncTransport: Sendable {
    func pull(scope: ICloudSyncScope, zone: ICloudSyncZone, cursor: Data?) async throws -> ICloudSyncPage
    func save(_ mutation: ICloudSyncMutation, expected: ICloudSyncRevision?, scope: ICloudSyncScope, zone: ICloudSyncZone) async throws
}

struct ICloudSyncPage: Sendable {
    let records: [ICloudSyncMutation]
    let cursor: Data
    let moreComing: Bool
}

/// 一轮开始时由调用方冻结 writer 和账号。网络响应落库前再次授权，并在同一事务验证本地范围。
/// 不从会变化的 DatabaseManager 重取 writer，也不为脱离账号的异步回调写进新库。
@MainActor
final class ICloudSyncEngine {
    enum SyncError: Error { case paused, cursorExpired, tooManyPages, conflictChanged, recordChanged }

    private let transport: (any ICloudSyncTransport)?
    private let checkAccess: @MainActor (ICloudSyncScope, ICloudSyncZone) async throws -> Void
    private let repository: @MainActor (Int64) async throws -> ICloudSyncProjection.PublicRepository?
    private let deviceID: String
    private let didApply: @MainActor ([ICloudSyncLocalChange]) -> Void
    private var running = false

    init(transport: (any ICloudSyncTransport)?, deviceID: String,
         checkAccess: @escaping @MainActor (ICloudSyncScope, ICloudSyncZone) async throws -> Void,
         repository: @escaping @MainActor (Int64) async throws -> ICloudSyncProjection.PublicRepository?,
         didApply: @escaping @MainActor ([ICloudSyncLocalChange]) -> Void = { _ in }) {
        self.transport = transport
        self.deviceID = deviceID
        self.checkAccess = checkAccess
        self.repository = repository
        self.didApply = didApply
    }

    func run(scope: ICloudSyncScope, zone: ICloudSyncZone, writer: any DatabaseWriter) async throws {
        guard let transport else { throw SyncError.paused }
        guard !running else { return }
        running = true
        defer { running = false }
        try await authorize(scope, zone)
        var cursor = try await writer.write { db -> Data? in
            try SyncRun.requireActive(scope, zone, db)
            try SyncRun.prepare(scope, zone, db)
            return try SyncRun.cursor(scope, zone, db)
        }
        var didReset = false
        var complete = false
        // 不因错误立即忙循环；只有过期游标回到起点一次。删除证据、正文冲突和队列都保留。
        for _ in 0..<100 {
            try await authorize(scope, zone)
            let page: ICloudSyncPage
            do { page = try await transport.pull(scope: scope, zone: zone, cursor: cursor) }
            catch SyncError.cursorExpired where !didReset && cursor != nil {
                didReset = true
                cursor = nil
                continue
            }
            let visibility = try await verifyRepositories(page.records)
            try await authorize(scope, zone)
            let device = deviceID
            let changes = try await writer.write { db in
                try SyncRun.savePage(page, scope: scope, zone: zone, deviceID: device, verified: visibility, db: db)
            }
            try await authorize(scope, zone)
            if !changes.isEmpty { didApply(changes) }
            cursor = page.cursor
            if !page.moreComing { complete = true; break }
        }
        guard complete else { throw SyncError.tooManyPages }
        let deferred = try await writer.read { db in try SyncRun.deferred(scope, zone, db) }
        let visibility = try await verifyRepositories(deferred)
        try await authorize(scope, zone)
        let device = deviceID
        let changes = try await writer.write { db in
            try SyncRun.retryDeferred(deferred, scope: scope, zone: zone, deviceID: device, verified: visibility, db: db)
        }
        try await authorize(scope, zone)
        if !changes.isEmpty { didApply(changes) }

        let pending = try await writer.read { db in try SyncRun.outgoing(scope, zone, deviceID: device, db) }
        var needsRefresh = false
        for item in pending {
            try await authorize(scope, zone)
            if let repoID = try SyncRun.repositoryID(item.mutation), try await repository(repoID)?.repoID != repoID { continue }
            try await authorize(scope, zone)
            try await writer.read { db in try SyncRun.requireActive(scope, zone, db) }
            do { try await transport.save(item.mutation, expected: item.mutation.base, scope: scope, zone: zone) }
            catch SyncError.recordChanged { needsRefresh = true; continue }
            try await authorize(scope, zone)
            try await writer.write { db in try SyncRun.confirm(item, scope: scope, zone: zone, db: db) }
        }
        try await authorize(scope, zone)
        if needsRefresh { throw SyncError.recordChanged }
        try await writer.write { db in try SyncRun.finish(scope, zone, db) }
    }

    /// 设置界面可离线读取，不触发云请求；返回的笔记正文不进入公共 CLI/MCP 状态。
    func noteConflicts(scope: ICloudSyncScope, writer: any DatabaseWriter) async throws -> [ICloudSyncNoteConflict] {
        let device = deviceID
        return try await writer.read { db in try SyncRun.noteConflicts(scope, deviceID: device, db: db) }
    }

    /// 用户明确选择后在本机事务提交。选中的是界面见过的两个版本，不能覆盖期间的新编辑。
    func resolveNote(_ conflict: ICloudSyncNoteConflict, choice: ICloudSyncNoteConflict.Choice,
                     scope: ICloudSyncScope, writer: any DatabaseWriter) async throws {
        let device = deviceID
        let change = try await writer.write { db in
            try SyncRun.resolveNote(conflict, choice: choice, scope: scope, deviceID: device, db: db)
        }
        try Task.checkCancellation()
        didApply([change])
    }

    private func authorize(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone) async throws {
        try Task.checkCancellation()
        try await checkAccess(scope, zone)
        try Task.checkCancellation()
    }

    private func verifyRepositories(_ mutations: [ICloudSyncMutation]) async throws -> [Int64: ICloudSyncProjection.PublicRepository] {
        var output: [Int64: ICloudSyncProjection.PublicRepository] = [:]
        for id in try Set(mutations.compactMap(SyncRun.repositoryID)) {
            try Task.checkCancellation()
            output[id] = try await repository(id)
        }
        return output
    }
}

/// 事务提交后通知 App 的现有本地观察器。回放旧版本和仅待补依赖时没有领域通知。
struct ICloudSyncLocalChange: Sendable {
    let kind: String
    let payload: ICloudSyncPayload?
    let repoIDs: [Int64]
}

/// App 内部冲突详情，含正文且不提供公共接口序列化。
struct ICloudSyncNoteConflict: Equatable, Sendable {
    enum Choice: Sendable { case local, remote, merged(String) }
    let repoID: Int64
    let local: ICloudSyncMutation
    let remote: ICloudSyncMutation
}

/// 事务侧与网络侧分开；任何 page 或凭据失败均由 GRDB 回滚本页写入和游标。
private enum SyncRun {
    struct Outgoing: Sendable {
        let mutation: ICloudSyncMutation
        let kind: String
        let key: String
    }

    static func requireActive(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, _ db: Database) throws {
        try requireActiveScope(scope, db)
        guard try ICloudSyncLocalLedger.consent(for: scope, in: db).allows(zone) else { throw ICloudSyncEngine.SyncError.paused }
    }

    private static func requireActiveScope(_ scope: ICloudSyncScope, _ db: Database) throws {
        let active = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM icloud_local_business_scope WHERE github_user_id = ? AND icloud_user_key = ?)
            """, arguments: [scope.githubUserID, scope.iCloudUserKey]) == true
        guard active else { throw ICloudSyncEngine.SyncError.paused }
    }

    static func cursor(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, _ db: Database) throws -> Data? {
        try Data.fetchOne(db, sql: "SELECT change_token FROM icloud_sync_zones WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ?",
                          arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue])
    }

    static func prepare(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, _ db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO icloud_sync_zones (github_user_id, icloud_user_key, zone) VALUES (?, ?, ?)",
                       arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue])
        if try Bool.fetchOne(db, sql: "SELECT first_merge_completed FROM icloud_sync_zones WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ?",
                             arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue]) == false {
            try ICloudSyncLocalSnapshot.seed(scope: scope, zone: zone, in: db)
            // “已做初始本机扫描”而非同步成功，成功时间仅由 finish 记录。
            try db.execute(sql: "UPDATE icloud_sync_zones SET first_merge_completed = 1 WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ?",
                           arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue])
        }
    }

    static func savePage(_ page: ICloudSyncPage, scope: ICloudSyncScope, zone: ICloudSyncZone, deviceID: String,
                         verified: [Int64: ICloudSyncProjection.PublicRepository], db: Database) throws -> [ICloudSyncLocalChange] {
        let changes = try retryDeferred(page.records, scope: scope, zone: zone, deviceID: deviceID, verified: verified, db: db)
        try db.execute(sql: "UPDATE icloud_sync_zones SET change_token = ? WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ?",
                       arguments: [page.cursor, scope.githubUserID, scope.iCloudUserKey, zone.rawValue])
        return changes
    }

    static func retryDeferred(_ records: [ICloudSyncMutation], scope: ICloudSyncScope, zone: ICloudSyncZone, deviceID: String,
                              verified: [Int64: ICloudSyncProjection.PublicRepository], db: Database) throws -> [ICloudSyncLocalChange] {
        try requireActive(scope, zone, db)
        var changes: [ICloudSyncLocalChange] = []
        try db.execute(sql: "UPDATE icloud_local_business_scope SET capture_changes = 0 WHERE github_user_id = ?", arguments: [scope.githubUserID])
        for remote in records {
            let key = try parts(remote.recordName)
            guard (key.kind == "search-history") == (zone == .searchHistory),
                  remote.payload.map({ $0.recordName == remote.recordName }) ?? true,
                  remote.revision.counter < UInt64.max else { throw ICloudSyncDomainStore.InvalidRecord() }
            let previous = try existing(recordName: remote.recordName, scope: scope, zone: zone, db: db)
            if let previous, remote.revision < previous.remote.revision
                || (remote.revision == previous.remote.revision && !previous.pending) { continue }
            let local = if let previousConflict = previous?.conflict { previousConflict }
                        else { try localMutation(scope: scope, kind: key.kind, key: key.key, deviceID: deviceID, base: previous?.pending == true ? previous?.remote.base : previous?.remote.revision, db: db) }
            var conflict: ICloudSyncMutation?
            var pending = false
            var toApply = remote
            var shouldApply = true
            var clearDirty = true
            if let local {
                switch ICloudSyncMerge.resolve(local: local, remote: remote) {
                case .keepLocal: shouldApply = false; clearDirty = false
                case .acceptRemote: break
                case .keepBothNotes: conflict = local; shouldApply = false; clearDirty = false
                case .combineHistory(let payload):
                    toApply.payload = payload
                    try ICloudSyncLocalSnapshot.setHistoryPayload(payload, scope: scope, key: key.key, in: db)
                    clearDirty = false
                }
            }
            if shouldApply {
                let repoID = try repositoryID(remote)
                let evidence = repoID.flatMap { verified[$0] }
                // 必须在删除标签前捕获关系，外键级联后已无法找到需要刷新的仓库。
                let affected = if key.kind == "tag" {
                    try Int64.fetchAll(db, sql: "SELECT repo_id FROM repo_tags WHERE tag_id = ?", arguments: [key.key])
                } else { repoID.map { [$0] } ?? [] }
                pending = try !ICloudSyncDomainStore.apply(toApply, zone: zone, publicRepository: evidence, now: timestamp(), in: db)
                if !pending { changes.append(.init(kind: key.kind, payload: toApply.payload, repoIDs: affected)) }
            }
            if clearDirty, !pending, let local {
                try ICloudSyncChangeJournal.acknowledge(scope: scope, kind: key.kind, key: key.key, changeID: local.revision.mutationID, in: db)
            }
            try store(remote, pending: pending, conflict: conflict, scope: scope, zone: zone, db: db)
        }
        try db.execute(sql: "UPDATE icloud_local_business_scope SET capture_changes = 1 WHERE github_user_id = ?", arguments: [scope.githubUserID])
        return changes
    }

    static func deferred(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, _ db: Database) throws -> [ICloudSyncMutation] {
        try Data.fetchAll(db, sql: "SELECT remote_value FROM icloud_sync_received WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ? AND pending_apply = 1",
                          arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue])
            .map { try JSONDecoder().decode(ICloudSyncMutation.self, from: $0) }
    }

    static func outgoing(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, deviceID: String, _ db: Database) throws -> [Outgoing] {
        try requireActive(scope, zone, db)
        return try Row.fetchAll(db, sql: """
            SELECT kind, business_key FROM icloud_sync_dirty WHERE github_user_id = ? AND icloud_user_key = ?
            AND (kind = 'search-history') = ? ORDER BY kind, business_key
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, zone == .searchHistory]).compactMap { row in
            let kind: String = row["kind"]
            let key: String = row["business_key"]
            let previous = try existing(recordName: "\(kind):\(key)", scope: scope, zone: zone, db: db)
            guard previous?.conflict == nil, previous?.pending != true,
                  let mutation = try localMutation(scope: scope, kind: kind, key: key, deviceID: deviceID, base: previous?.remote.revision, db: db) else { return nil }
            return Outgoing(mutation: mutation, kind: kind, key: key)
        }
    }

    static func confirm(_ item: Outgoing, scope: ICloudSyncScope, zone: ICloudSyncZone, db: Database) throws {
        try requireActive(scope, zone, db)
        try store(item.mutation, pending: false, conflict: nil, scope: scope, zone: zone, db: db)
        try ICloudSyncChangeJournal.acknowledge(scope: scope, kind: item.kind, key: item.key, changeID: item.mutation.revision.mutationID, in: db)
    }

    static func finish(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone, _ db: Database) throws {
        try requireActive(scope, zone, db)
        try db.execute(sql: """
            UPDATE icloud_sync_zones SET last_success_at = ? WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ?
            AND NOT EXISTS (
                SELECT 1 FROM icloud_sync_dirty d WHERE d.github_user_id = icloud_sync_zones.github_user_id
                AND d.icloud_user_key = icloud_sync_zones.icloud_user_key AND (d.kind = 'search-history') = ?
            ) AND NOT EXISTS (
                SELECT 1 FROM icloud_sync_received r WHERE r.github_user_id = icloud_sync_zones.github_user_id
                AND r.icloud_user_key = icloud_sync_zones.icloud_user_key AND r.zone = icloud_sync_zones.zone
                AND (r.pending_apply = 1 OR r.conflict_local_value IS NOT NULL)
            )
            """, arguments: [timestamp(), scope.githubUserID, scope.iCloudUserKey, zone.rawValue, zone == .searchHistory])
    }

    static func noteConflicts(_ scope: ICloudSyncScope, deviceID: String, db: Database) throws -> [ICloudSyncNoteConflict] {
        try requireActiveScope(scope, db)
        return try String.fetchAll(db, sql: """
            SELECT record_name FROM icloud_sync_received WHERE github_user_id = ? AND icloud_user_key = ?
            AND zone = 'user-data' AND conflict_local_value IS NOT NULL ORDER BY record_name
            """, arguments: [scope.githubUserID, scope.iCloudUserKey]).compactMap { name in
            guard let versions = try existing(recordName: name, scope: scope, zone: .userData, db: db),
                  let preserved = versions.conflict, let repoID = try repositoryID(versions.remote) else { return nil }
            let local = try localMutation(scope: scope, kind: "note", key: String(repoID), deviceID: deviceID,
                                          base: preserved.base, db: db) ?? preserved
            return ICloudSyncNoteConflict(repoID: repoID, local: local, remote: versions.remote)
        }
    }

    static func resolveNote(_ conflict: ICloudSyncNoteConflict, choice: ICloudSyncNoteConflict.Choice,
                            scope: ICloudSyncScope, deviceID: String, db: Database) throws -> ICloudSyncLocalChange {
        guard try noteConflicts(scope, deviceID: deviceID, db: db).contains(conflict) else {
            throw ICloudSyncEngine.SyncError.conflictChanged
        }
        let selected: ICloudSyncPayload? = switch choice {
        case .local: conflict.local.payload
        case .remote: conflict.remote.payload
        case .merged(let body): .note(repoID: conflict.repoID, body: body.isEmpty ? nil : body, isAIGenerated: false, editedAt: timestamp())
        }
        let selectedBody: String?
        let isGenerated: Bool
        if case .note(_, let body, let generated, _) = selected {
            selectedBody = body
            isGenerated = generated && body != nil
        } else {
            selectedBody = nil
            isGenerated = false
        }
        // 绑定当前正文选择、版本比对和冲突清理，处理过程进程退出也不会丢两版。
        try db.execute(sql: "INSERT OR IGNORE INTO repo_notes (repo_id) VALUES (?)", arguments: [conflict.repoID])
        let editedAt = timestamp()
        try db.execute(sql: "UPDATE repo_notes SET content = ?, is_ai_generated = ?, edited_at = ? WHERE repo_id = ?",
                       arguments: [selectedBody, isGenerated, editedAt, conflict.repoID])
        try db.execute(sql: """
            INSERT INTO icloud_sync_dirty (github_user_id, icloud_user_key, kind, business_key, change_id, is_deleted, is_automatic)
            VALUES (?, ?, 'note', ?, ?, 0, 0)
            ON CONFLICT(github_user_id, icloud_user_key, kind, business_key) DO UPDATE SET
                change_id = excluded.change_id, is_deleted = 0, is_automatic = 0
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, String(conflict.repoID), UUID().uuidString])
        try store(conflict.remote, pending: false, conflict: nil, scope: scope, zone: .userData, db: db)
        let payload = ICloudSyncPayload.note(repoID: conflict.repoID, body: selectedBody, isAIGenerated: isGenerated, editedAt: editedAt)
        return .init(kind: "note", payload: payload, repoIDs: [conflict.repoID])
    }

    static func repositoryID(_ mutation: ICloudSyncMutation) throws -> Int64? {
        let record = try parts(mutation.recordName)
        return try ICloudSyncDomainStore.repositoryID(kind: record.kind, key: record.key)
    }

    private static func parts(_ name: String) throws -> (kind: String, key: String) {
        let values = name.split(separator: ":", maxSplits: 1)
        guard values.count == 2 else { throw ICloudSyncDomainStore.InvalidRecord() }
        return (String(values[0]), String(values[1]))
    }

    private static func localMutation(scope: ICloudSyncScope, kind: String, key: String, deviceID: String,
                                      base: ICloudSyncRevision?, db: Database) throws -> ICloudSyncMutation? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT * FROM icloud_sync_dirty WHERE github_user_id = ? AND icloud_user_key = ? AND kind = ? AND business_key = ?
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, kind, key]) else { return nil }
        let deleted: Bool = row["is_deleted"]
        let payload = try deleted ? nil : ICloudSyncLocalSnapshot.payload(kind: kind, key: key, queued: row["payload"], in: db)
        guard deleted || payload != nil else { return nil } // 缓存缺行不等于删除
        let (counter, overflow) = (base?.counter ?? 0).addingReportingOverflow(1)
        guard !overflow, counter < UInt64.max else { throw ICloudSyncDomainStore.InvalidRecord() }
        return ICloudSyncMutation(recordName: "\(kind):\(key)", revision: .init(counter: counter,
            deviceID: deviceID, mutationID: row["change_id"]), base: base, isAutomatic: row["is_automatic"], payload: payload)
    }

    private static func existing(recordName: String, scope: ICloudSyncScope, zone: ICloudSyncZone, db: Database) throws
        -> (remote: ICloudSyncMutation, pending: Bool, conflict: ICloudSyncMutation?)? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT remote_value, pending_apply, conflict_local_value FROM icloud_sync_received
            WHERE github_user_id = ? AND icloud_user_key = ? AND zone = ? AND record_name = ?
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue, recordName]) else { return nil }
        let decoder = JSONDecoder()
        let remote = try decoder.decode(ICloudSyncMutation.self, from: row["remote_value"])
        let conflict = try (row["conflict_local_value"] as Data?).map { try decoder.decode(ICloudSyncMutation.self, from: $0) }
        return (remote, row["pending_apply"], conflict)
    }

    private static func store(_ mutation: ICloudSyncMutation, pending: Bool, conflict: ICloudSyncMutation?, scope: ICloudSyncScope,
                              zone: ICloudSyncZone, db: Database) throws {
        let encoder = JSONEncoder()
        try db.execute(sql: """
            INSERT INTO icloud_sync_received (github_user_id, icloud_user_key, zone, record_name, remote_value, pending_apply, conflict_local_value)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(github_user_id, icloud_user_key, zone, record_name) DO UPDATE SET
                remote_value = excluded.remote_value, pending_apply = excluded.pending_apply, conflict_local_value = excluded.conflict_local_value
            """, arguments: [scope.githubUserID, scope.iCloudUserKey, zone.rawValue, mutation.recordName,
                             try encoder.encode(mutation), pending, try conflict.map { try encoder.encode($0) }])
    }

    private static func timestamp() -> String { ISO8601DateFormatter.shared.string(from: Date()) }
}
