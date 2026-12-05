// 用固定设备和逻辑版本验证双向合并，不触碰真实账号和 CloudKit。

import Testing
@testable import Starcat

@Suite("iCloud 字段修订合并")
struct ICloudSyncMergeTests {
    @Test("删除胜过陈旧复扫；确认看到删除后的显式重加生效")
    func tombstonesBlockStaleResurrection() {
        let edge = ICloudSyncPayload.repoTag(repoID: 1, tagID: "fixture")
        let original = mutation(edge, on: "A", at: 1)
        let deleted = mutation(nil, key: edge.recordName, on: "A", at: 2, base: original.revision)
        let stale = mutation(edge, on: "B", at: 19)
        let readded = mutation(edge, on: "B", at: 3, base: deleted.revision)
        #expect(ICloudSyncMerge.resolve(local: stale, remote: deleted) == .acceptRemote)
        #expect(ICloudSyncMerge.resolve(local: deleted, remote: stale) == .keepLocal)
        #expect(ICloudSyncMerge.resolve(local: readded, remote: deleted) == .keepLocal)
        #expect(ICloudSyncMerge.resolve(local: deleted, remote: readded) == .acceptRemote)
    }

    @Test("正文同期保存与清空保留两版；同一正文、版本和字段分开处理")
    func notesRequireUserResolutionOnlyForDifferentBodies() {
        let base = mutation(.note(repoID: 1, body: "old", isAIGenerated: false, editedAt: nil), on: "A", at: 1)
        let left = mutation(.note(repoID: 1, body: "left", isAIGenerated: false, editedAt: "t1"), on: "A", at: 2, base: base.revision)
        let cleared = mutation(.note(repoID: 1, body: nil, isAIGenerated: false, editedAt: "t2"), on: "B", at: 2, base: base.revision)
        let same = mutation(.note(repoID: 1, body: "left", isAIGenerated: false, editedAt: "t3"), on: "B", at: 3, base: base.revision)
        #expect(ICloudSyncMerge.resolve(local: left, remote: cleared) == .keepBothNotes)
        #expect(ICloudSyncMerge.resolve(local: cleared, remote: left) == .keepBothNotes)
        #expect(ICloudSyncMerge.resolve(local: left, remote: same) == .acceptRemote)
        #expect(ICloudSyncMerge.resolve(local: left, remote: left) == .acceptRemote)
        #expect(ICloudSyncMerge.resolve(local: base, remote: cleared) == .acceptRemote)
        #expect(left.recordName != ICloudSyncPayload.readingStatus(repoID: 1, status: .read).recordName)
        #expect(left.recordName != ICloudSyncPayload.libraryMembership(repoID: 1, isInLibrary: true).recordName)
    }

    @Test("显式移出优先于同期自动入库；同号顺序不受设备时钟影响")
    func explicitActionsWinConcurrentAutomaticUpdates() {
        let explicit = mutation(.libraryMembership(repoID: 1, isInLibrary: false), on: "A", at: 2)
        let automatic = mutation(.libraryMembership(repoID: 1, isInLibrary: true), on: "B", at: 5, automatic: true)
        let explicitOther = mutation(.libraryMembership(repoID: 1, isInLibrary: true), on: "B", at: 2)
        #expect(ICloudSyncMerge.resolve(local: explicit, remote: automatic) == .keepLocal)
        #expect(ICloudSyncMerge.resolve(local: automatic, remote: explicit) == .acceptRemote)
        #expect(ICloudSyncMerge.resolve(local: explicit, remote: explicitOther) == .acceptRemote)
        #expect(ICloudSyncMerge.resolve(local: explicitOther, remote: explicit) == .keepLocal)
    }

    @Test("大小写不同的同一历史取最大次数、最早首次和最晚最近时间")
    func historiesConvergeWithoutIncrementingReplay() {
        let a = mutation(.searchHistory(query: "Swift", useCount: 8, firstSeenAt: "2026-12-01", lastUsedAt: "2026-12-02"), on: "A", at: 1)
        let b = mutation(.searchHistory(query: "SWIFT", useCount: 3, firstSeenAt: "2026-11-30", lastUsedAt: "2026-12-04"), on: "B", at: 1)
        let combined = ICloudSyncPayload.searchHistory(query: "SWIFT", useCount: 8, firstSeenAt: "2026-11-30", lastUsedAt: "2026-12-04")
        #expect(a.recordName == b.recordName)
        #expect(ICloudSyncMerge.resolve(local: a, remote: b) == .combineHistory(combined))
        #expect(ICloudSyncMerge.resolve(local: b, remote: a) == .combineHistory(combined))
        #expect(ICloudSyncMerge.resolve(local: a, remote: a) == .acceptRemote)
    }

    /// 为相同业务身份造一个确定的离线修订；时间字段不参加版本排序。
    private func mutation(_ payload: ICloudSyncPayload?, key: String = "", on device: String, at counter: UInt64,
                          base: ICloudSyncRevision? = nil, automatic: Bool = false) -> ICloudSyncMutation {
        ICloudSyncMutation(recordName: payload?.recordName ?? key,
                           revision: .init(counter: counter, deviceID: device, mutationID: "\(device)-\(counter)"),
                           base: base, isAutomatic: automatic, payload: payload)
    }
}
