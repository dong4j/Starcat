// V199-07 的 CloudKit 私有区传输。测试只装配合成传输，不执行此 adapter。

import CloudKit
import Foundation
import Security

/// 配置必须显式来自经批准的业务构建，并与运行进程真实签入的权限一致。
/// Debug 指向 Development 容器；Release 暂未配置，探针签名不代表业务 schema 已部署。
enum ICloudBusinessConfiguration {
    @MainActor static func liveClient(bundle: Bundle = .main) -> ICloudSyncRuntime.Client? {
        guard !TestEnvironment.isRunning, let task = SecTaskCreateFromSelf(nil),
              let container = bundle.object(forInfoDictionaryKey: "STARCAT_ICLOUD_BUSINESS_CONTAINER") as? String,
              let expected = bundle.object(forInfoDictionaryKey: "STARCAT_ICLOUD_BUSINESS_ENVIRONMENT") as? String else { return nil }
        func entitlement(_ key: String) -> CFTypeRef? {
            SecTaskCopyValueForEntitlement(task, key as CFString, nil)
        }
        guard (entitlement("com.apple.developer.icloud-services") as? [String])?.contains("CloudKit") == true,
              let containers = entitlement("com.apple.developer.icloud-container-identifiers") as? [String],
              let environment = entitlement("com.apple.developer.icloud-container-environment") as? String,
              matches(container: container, expected: expected, signedEnvironment: environment, signedContainers: containers) else { return nil }
        let adapter = ICloudKitBusinessTransport(containerID: container)
        return .init(identity: { try await adapter.identity(for: $0) }, transport: adapter, isDevelopment: environment == "Development")
    }

    static func matches(container: String, expected: String, signedEnvironment: String, signedContainers: [String]) -> Bool {
        guard container.hasPrefix("iCloud."), ["Development", "Production"].contains(expected) else { return false }
        #if !DEBUG
        guard expected == "Production" else { return false }
        #endif
        return expected == signedEnvironment && signedContainers.contains(container)
    }
}

/// 仅处理确认后的业务修订，不读取 SQLite，不送设备设置、归档或冲突另一版。
/// 每次请求前重新取得 iCloud 用户身份，避免 CKCurrentUserDefaultName 在换号后指向新私有库。
actor ICloudKitBusinessTransport: ICloudSyncTransport {
    enum Failure: Error {
        case unavailableAccount, changedAccount, incompatibleRecord
    }

    private let container: CKContainer
    private let containerID: String
    private static let recordType = "StarcatUserDataV1"
    private static let revisionField = "revisionEnvelope"

    init(containerID: String) {
        self.containerID = containerID
        container = CKContainer(identifier: containerID)
    }

    func pull(scope: ICloudSyncScope, zone: ICloudSyncZone, cursor: Data?) async throws -> ICloudSyncPage {
        let database = try await verifiedDatabase(scope)
        let zoneID = Self.zoneID(scope, zone)
        let token = try cursor.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        do {
            let page = try await pull(database, zoneID: zoneID, since: token)
            _ = try await verifiedDatabase(scope)
            return page
        } catch let error as CKError where error.code == .changeTokenExpired {
            throw ICloudSyncEngine.SyncError.cursorExpired
        } catch let error as CKError where error.code == .zoneNotFound && cursor == nil {
            // 只有执行器的明确同意路径才会调用此方法；不注册业务 schema、也不删除已有区。
            let active = try await verifiedDatabase(scope)
            let results = try await active.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            guard let receipt = results.saveResults[zoneID] else { throw Failure.incompatibleRecord }
            _ = try receipt.get()
            let verified = try await verifiedDatabase(scope)
            let page = try await pull(verified, zoneID: zoneID, since: nil)
            _ = try await verifiedDatabase(scope)
            return page
        }
    }

    func save(_ mutation: ICloudSyncMutation, expected: ICloudSyncRevision?, scope: ICloudSyncScope, zone: ICloudSyncZone) async throws {
        let database = try await verifiedDatabase(scope)
        let id = CKRecord.ID(recordName: mutation.recordName, zoneID: Self.zoneID(scope, zone))
        let record: CKRecord
        do {
            let existing = try await database.record(for: id)
            let server = try Self.decode(existing)
            if server.revision == mutation.revision {
                _ = try await verifiedDatabase(scope)
                return
            }
            guard server.revision == expected else { throw ICloudSyncEngine.SyncError.recordChanged }
            record = existing
        } catch let error as CKError where error.code == .unknownItem {
            guard expected == nil else { throw ICloudSyncEngine.SyncError.recordChanged }
            record = CKRecord(recordType: Self.recordType, recordID: id)
        }
        // 删除是没有正文的业务修订，不使用 CloudKit 物理删除；游标失效后仍可读取墓碑。
        record[Self.revisionField] = try JSONEncoder().encode(mutation)
        let active = try await verifiedDatabase(scope)
        let receipts = try await active.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
        guard let receipt = receipts.saveResults[id] else { throw Failure.incompatibleRecord }
        do { _ = try receipt.get() }
        catch let error as CKError where error.code == .serverRecordChanged { throw ICloudSyncEngine.SyncError.recordChanged }
        _ = try await verifiedDatabase(scope)
    }

    func identity(for githubID: Int64) async throws -> ICloudSyncScope {
        try Task.checkCancellation()
        guard try await container.accountStatus() == .available else { throw Failure.unavailableAccount }
        let recordID = try await container.userRecordID()
        try Task.checkCancellation()
        guard let scope = ICloudSyncScope(githubUserID: githubID, container: containerID, iCloudRecordName: recordID.recordName) else {
            throw Failure.unavailableAccount
        }
        return scope
    }

    private func verifiedDatabase(_ requestedScope: ICloudSyncScope) async throws -> CKDatabase {
        guard try await identity(for: requestedScope.githubUserID) == requestedScope else { throw Failure.changedAccount }
        try Task.checkCancellation()
        return container.privateCloudDatabase
    }

    private func pull(_ database: CKDatabase, zoneID: CKRecordZone.ID, since token: CKServerChangeToken?) async throws -> ICloudSyncPage {
        let result = try await database.recordZoneChanges(inZoneWith: zoneID, since: token,
                                                          desiredKeys: [Self.revisionField], resultsLimit: 100)
        // 意外物理删除无法推断删除所见版本；保留游标前的数据并报告不相容变更。
        guard result.deletions.isEmpty else { throw Failure.incompatibleRecord }
        let values = try result.modificationResultsByID.values.map { try Self.decode($0.get().record) }
        let cursor = try NSKeyedArchiver.archivedData(withRootObject: result.changeToken, requiringSecureCoding: true)
        return ICloudSyncPage(records: values, cursor: cursor, moreComing: result.moreComing)
    }

    private static func decode(_ record: CKRecord) throws -> ICloudSyncMutation {
        guard record.recordType == recordType, let data = record[revisionField] as? Data else { throw Failure.incompatibleRecord }
        let value = try JSONDecoder().decode(ICloudSyncMutation.self, from: data)
        guard value.recordName == record.recordID.recordName else { throw Failure.incompatibleRecord }
        return value
    }

    private static func zoneID(_ scope: ICloudSyncScope, _ zone: ICloudSyncZone) -> CKRecordZone.ID {
        // CKCurrentUserDefaultName 随系统账号重绑定。区名也绑定 iCloud 指纹，旧请求不会打到
        // 新账号已有的同 GitHub 区域，即便账号刚好在预检与请求之间变化。
        CKRecordZone.ID(zoneName: "starcat-v1-\(scope.githubUserID)-\(scope.iCloudUserKey)-\(zone.rawValue)", ownerName: CKCurrentUserDefaultName)
    }
}
