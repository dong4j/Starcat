// 不依赖 CloudKit 的字段合并规则；同一规则适用于首次快照、增量拉取和服务端版本冲突。

import Foundation

/// 逻辑版本不是设备时间。读到远端版本后分配下一序号，同序号使用稳定客户端 ID 排序。
struct ICloudSyncRevision: Codable, Equatable, Comparable, Sendable {
    var counter: UInt64
    var deviceID: String
    var mutationID: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.counter, lhs.deviceID, lhs.mutationID) < (rhs.counter, rhs.deviceID, rhs.mutationID)
    }
}

/// 一条业务字段修订。相同 recordName 可分别出现在两个私有 zone 之外的本机账本，
/// 传输使用当前组合命名空间，不把本机账本或版本以前的正文作为字段发送。
struct ICloudSyncMutation: Codable, Equatable, Sendable {
    var recordName: String
    var revision: ICloudSyncRevision
    var base: ICloudSyncRevision?
    var isAutomatic = false
    /// nil 表示删除；`.note(... body: nil ...)` 表示要保留编辑身份的主动清空。
    var payload: ICloudSyncPayload?
}

/// merge 始终只比较同一个业务身份，缺失远端不能推导删除。
/// 冲突结果不写任选一版；应持久化两版与所见版本后，由用户明确选择。
enum ICloudSyncMerge {
    enum Decision: Equatable, Sendable {
        case keepLocal
        case acceptRemote
        case keepBothNotes
        /// 历史的计数和时间取并集，由调用方在两个源修订之上提交新版本。
        case combineHistory(ICloudSyncPayload)
    }

    static func resolve(local: ICloudSyncMutation, remote: ICloudSyncMutation) -> Decision {
        precondition(local.recordName == remote.recordName)
        if local.revision == remote.revision { return .acceptRemote }
        if local.base == remote.revision { return .keepLocal }
        if remote.base == local.revision { return .acceptRemote }

        // 与墓碑并发的本机旧写入（含首次扫描）不能复活。确认看到删除后重新创建应携带基线。
        // 笔记被 Unstar 清理时与另一端的正文编辑冲突，不能因为同一条边删除抹掉正文。
        if local.recordName.hasPrefix("note:"), !sameNoteBody(local.payload, remote.payload) {
            return .keepBothNotes
        }
        if local.payload == nil, remote.payload != nil { return .keepLocal }
        if remote.payload == nil, local.payload != nil { return .acceptRemote }
        // 自动已读和联动入库都不能压过真正并发的显式选择。
        if local.isAutomatic != remote.isAutomatic { return local.isAutomatic ? .acceptRemote : .keepLocal }

        let remoteWins = local.revision < remote.revision
        if case .searchHistory(let localQuery, let localCount, let localFirst, let localLast) = local.payload,
           case .searchHistory(let remoteQuery, let remoteCount, let remoteFirst, let remoteLast) = remote.payload {
            let last = max(localLast, remoteLast)
            let query = localLast == remoteLast ? (remoteWins ? remoteQuery : localQuery) : (last == remoteLast ? remoteQuery : localQuery)
            let merged = ICloudSyncPayload.searchHistory(query: query, useCount: max(localCount, remoteCount),
                                                        firstSeenAt: min(localFirst, remoteFirst), lastUsedAt: last)
            if merged == remote.payload { return .acceptRemote }
            if merged == local.payload { return .keepLocal }
            return .combineHistory(merged)
        }
        return remoteWins ? .acceptRemote : .keepLocal
    }

    /// 编辑时间和来源是版本说明而非正文。相同正文不会因为两台电脑的时钟或 AI 标记不同产生伪冲突。
    private static func sameNoteBody(_ lhs: ICloudSyncPayload?, _ rhs: ICloudSyncPayload?) -> Bool {
        if lhs == rhs { return true }
        guard case .note(_, let leftBody, _, _) = lhs,
              case .note(_, let rightBody, _, _) = rhs else { return false }
        return leftBody == rightBody
    }
}
