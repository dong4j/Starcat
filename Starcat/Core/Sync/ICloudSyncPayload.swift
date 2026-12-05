// iCloud 用户数据同步的字段白名单。数据库行、缓存、GitHub 对象和设备设置均不是传输类型。

import CryptoKit
import Foundation

/// 每条记录只表达一个可独立合并的用户事实，禁止把 `RepoNote` 等数据库模型整体编码。
/// 自建标签使用原 ID，仓库使用数值 ID，搜索历史使用与 SQLite 一致的归一关键词。
enum ICloudSyncPayload: Codable, Equatable, Sendable {
    case tag(id: String, name: String, color: String?, icon: String?, parentID: String?, sortOrder: Int)
    case repoTag(repoID: Int64, tagID: String)
    case note(repoID: Int64, body: String?, isAIGenerated: Bool, editedAt: String?)
    case readingStatus(repoID: Int64, status: RepoStatus)
    case libraryMembership(repoID: Int64, isInLibrary: Bool)
    case releaseSubscription(repoID: Int64, isSubscribed: Bool)
    case releaseNotifications(repoID: Int64, notifyEnabled: Bool)
    case searchHistory(query: String, useCount: Int, firstSeenAt: String, lastUsedAt: String)

    var zone: ICloudSyncZone {
        if case .searchHistory = self { return .searchHistory }
        return .userData
    }

    /// 先导出稳定身份，再编码其值。删除无需保存旧正文或关键词作为墓碑数据。
    var recordName: String {
        switch self {
        case .tag(let id, _, _, _, _, _): "tag:\(id)"
        case .repoTag(let repoID, let tagID): "repo-tag:\(repoID):\(tagID)"
        case .note(let repoID, _, _, _): "note:\(repoID)"
        case .readingStatus(let repoID, _): "reading-status:\(repoID)"
        case .libraryMembership(let repoID, _): "library-membership:\(repoID)"
        case .releaseSubscription(let repoID, _): "release-subscription:\(repoID)"
        case .releaseNotifications(let repoID, _): "release-notifications:\(repoID)"
        case .searchHistory(let query, _, _, _): "search-history:" + Self.searchKey(query)
        }
    }

    /// 删除历史时只留稳定键，不追加关键词正文。
    static func searchKey(_ query: String) -> String {
        SHA256.hash(data: Data(query.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var repoID: Int64? {
        switch self {
        case .tag, .searchHistory: nil
        case .repoTag(let id, _), .note(let id, _, _, _), .readingStatus(let id, _),
             .libraryMembership(let id, _), .releaseSubscription(let id, _), .releaseNotifications(let id, _): id
        }
    }
}

/// 出站投影在 Swift 领域边界做，不从 SQLite 复制通用字典，也不从旧缓存默认为公开。
/// 仓库数据需调用方提供与数值 ID 一致的 GitHub 公开证据；`.internal` 同样不准发送。
enum ICloudSyncProjection {
    struct PublicRepository: Sendable {
        let repo: Repo
        var repoID: Int64 { repo.id }

        /// 不从 `Repo` 构造：本机占位行也可能表现为 `is_private = 0`。
        init?(verifiedResponse response: GitHubRepoDTO) {
            guard response.id > 0, response.visibility == "public", !response.isPrivate else { return nil }
            repo = GRDBRepoRepository.repoFromDTO(response, starredAt: nil,
                cachedAt: ISO8601DateFormatter.shared.string(from: Date()), isStarred: false)
        }
    }

    static func tag(_ tag: Tag, parent: Tag?) -> ICloudSyncPayload? {
        guard !tag.isPreset else { return nil }
        let parentID = parent.flatMap { !$0.isPreset && $0.id == tag.parentId ? $0.id : nil }
        return .tag(id: tag.id, name: tag.name, color: tag.color, icon: tag.icon,
                    parentID: parentID, sortOrder: tag.sortOrder)
    }

    static func repoTag(repoID: Int64, tag: Tag) -> ICloudSyncPayload? {
        guard !tag.isPreset else { return nil }
        return .repoTag(repoID: repoID, tagID: tag.id)
    }

    /// 非空正文即使没有历史编辑时间也可参与首次合并；带编辑时间的空值是一次清空。
    /// 状态占位行和已被旧版本清除编辑时间的空行不能作为删除证据。
    static func note(_ note: RepoNote) -> ICloudSyncPayload? {
        let isBlank = note.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        guard !isBlank || note.editedAt != nil else { return nil }
        return .note(repoID: note.repoId, body: isBlank ? nil : note.content,
                     isAIGenerated: !isBlank && note.isAIGenerated, editedAt: note.editedAt)
    }

    /// Release 轮询会更改同一行的 `modified_at`，因此版本由用户选择事务另行推进。
    static func release(_ subscription: ReleaseSubscription) -> [ICloudSyncPayload] {
        [
            .releaseSubscription(repoID: subscription.repoId, isSubscribed: subscription.isSubscribed),
            .releaseNotifications(repoID: subscription.repoId, notifyEnabled: subscription.notifyEnabled),
        ]
    }

    static func search(_ history: SearchHistory) -> ICloudSyncPayload {
        .searchHistory(query: history.query, useCount: history.useCount,
                       firstSeenAt: history.firstSeenAt, lastUsedAt: history.lastUsedAt)
    }

    /// 编码前再次判定同意及仓库可见性，防止落盘待传记录绕过最新授权或隐私范围。
    static func encode(_ payload: ICloudSyncPayload, consent: ICloudSyncConsent,
                       publicRepository: PublicRepository? = nil) throws -> Data? {
        guard consent.allows(payload.zone) else { return nil }
        if let repoID = payload.repoID {
            guard publicRepository?.repoID == repoID else { return nil }
        }
        return try JSONEncoder().encode(payload)
    }
}
