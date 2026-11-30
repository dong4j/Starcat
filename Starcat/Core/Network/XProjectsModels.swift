//
// X Projects uses Discovery repository metadata with a separate, minimal evidence index.
//

import Foundation

/// Both operations are authenticated Discovery reads, not X collection triggers.
enum XProjectsResource: Sendable {
    case catalog
    case sources(repoID: Int64, revision: Int64)

    var path: String {
        switch self {
        case .catalog: "api/v1/discovery/x-projects/bulk"
        case .sources(let repoID, _): "api/v1/discovery/x-projects/repos/\(repoID)/sources"
        }
    }

    var queryItems: [URLQueryItem] {
        switch self {
        case .catalog: []
        case .sources(_, let revision): [URLQueryItem(name: "revision", value: String(revision))]
        }
    }
}

struct XProjectsAccount: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let handle: String
    /// 公开头像。发现目录没有这个字段；个人刷新沿用同一次用户查询写入。
    let profileImageURL: String?

    init(id: String, handle: String, profileImageURL: String? = nil) {
        self.id = id
        self.handle = handle
        self.profileImageURL = Self.acceptedProfileImageURL(profileImageURL)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            handle: try container.decode(String.self, forKey: .handle),
            profileImageURL: try container.decodeIfPresent(String.self, forKey: .profileImageURL)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(handle, forKey: .handle)
        try container.encodeIfPresent(profileImageURL, forKey: .profileImageURL)
    }

    /// 自定义头像在 `pbs.twimg.com`。没有换过头像的账号返回 `abs.twimg.com` 上的默认图。
    /// 只收这两类地址，并尽量换成 `_bigger`，侧栏小圆图才够清晰。
    static func acceptedProfileImageURL(_ raw: String?) -> String? {
        guard let raw, var components = URLComponents(string: raw),
              components.scheme == "https",
              components.user == nil, components.password == nil, components.port == nil,
              !components.path.contains(".."),
              let host = components.host?.lowercased() else { return nil }
        let custom = host == "pbs.twimg.com" && components.path.hasPrefix("/profile_images/")
        let fallback = host == "abs.twimg.com" && components.path.hasPrefix("/sticky/default_profile_images/")
        guard custom || fallback else { return nil }
        if let range = components.path.range(of: "_normal.", options: .backwards) {
            components.path.replaceSubrange(range, with: "_bigger.")
        }
        return components.url?.absoluteString
    }

    private enum CodingKeys: String, CodingKey {
        case id, handle
        case profileImageURL = "profile_image_url"
    }
}

/// IDs stay strings so X Snowflakes round-trip through JSON/SQLite/CLI without precision loss.
struct XProjectsEvidence: Codable, Hashable, Sendable {
    let repoID: Int64
    let postID: String
    let authorID: String
    let publishedAt: String

    enum CodingKeys: String, CodingKey {
        case repoID = "repo_id", postID = "post_id", authorID = "author_id", publishedAt = "published_at"
    }
}

enum XProjectsLinkKind: String, Codable, Sendable {
    case repository, readme, release, subpage
}

struct XProjectsSource: Codable, Hashable, Identifiable, Sendable {
    let repoID: Int64
    let postID: String
    let authorID: String
    let authorHandle: String
    let publishedAt: String
    let url: String
    let linkKind: XProjectsLinkKind
    let verifiedAt: String

    var id: String { postID }
    var evidence: XProjectsEvidence {
        XProjectsEvidence(repoID: repoID, postID: postID, authorID: authorID, publishedAt: publishedAt)
    }

    /// Never navigate to a supplied host or unverified path.
    var safeURL: URL? {
        guard XProjectsContract.isHandle(authorHandle), XProjectsContract.isID(postID),
              url == "https://x.com/\(authorHandle)/status/\(postID)" else { return nil }
        return URL(string: url)
    }

    enum CodingKeys: String, CodingKey {
        case url, repoID = "repo_id", postID = "post_id", authorID = "author_id", authorHandle = "author_handle"
        case publishedAt = "published_at", linkKind = "link_kind", verifiedAt = "verified_at"
    }
}

struct XProjectsCatalog: Codable, Sendable {
    let revision: Int64
    let generatedAt: String
    let complete: Bool
    let total: Int
    let accounts: [XProjectsAccount]
    let repositories: [DiscoveryRepoDTO]
    let evidenceIndex: [XProjectsEvidence]

    enum CodingKeys: String, CodingKey {
        case revision, complete, total, accounts, repositories
        case generatedAt = "generated_at", evidenceIndex = "evidence_index"
    }

    /// Missing/duplicated relations are invalid, not explicit source withdrawals.
    func validate() throws {
        let timestamp = LinuxDoTimestampParser()
        let accountIDs = Set(accounts.map(\.id))
        let repoIDs = Set(repositories.map(\.repoID))
        guard complete, revision > 0, timestamp.parse(generatedAt) != nil,
              total == repositories.count, repoIDs.count == total,
              accountIDs.count == accounts.count,
              accounts.allSatisfy({ XProjectsContract.isID($0.id) && XProjectsContract.isHandle($0.handle) }),
              repositories.allSatisfy({
                  $0.repoID > 0 && !$0.owner.isEmpty && !$0.name.isEmpty && $0.fullName == "\($0.owner)/\($0.name)"
              }) else { throw XProjectsCacheError.invalidSnapshot }

        var byRepo: [Int64: Set<String>] = [:]
        var byPost: [String: XProjectsEvidence] = [:]
        for evidence in evidenceIndex {
            guard repoIDs.contains(evidence.repoID), accountIDs.contains(evidence.authorID),
                  XProjectsContract.isID(evidence.postID), timestamp.parse(evidence.publishedAt) != nil,
                  byRepo[evidence.repoID, default: []].insert(evidence.postID).inserted else {
                throw XProjectsCacheError.invalidSnapshot
            }
            if let previous = byPost[evidence.postID],
               previous.authorID != evidence.authorID || previous.publishedAt != evidence.publishedAt {
                throw XProjectsCacheError.invalidSnapshot
            }
            byPost[evidence.postID] = evidence
        }
        guard byRepo.count == total else { throw XProjectsCacheError.invalidSnapshot }
    }
}

struct XProjectsSourcesPayload: Codable, Sendable {
    let revision: Int64
    let generatedAt: String
    let complete: Bool
    let repoID: Int64
    let sources: [XProjectsSource]

    enum CodingKeys: String, CodingKey {
        case revision, complete, sources, generatedAt = "generated_at", repoID = "repo_id"
    }
}

enum XProjectsContract {
    static let maximumBodyBytes = 16 * 1024 * 1024

    /// Accept pasted profile URLs or handles, and persist one case-insensitive identity.
    static func followingHandle(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: String
        if let url = URLComponents(string: trimmed), let host = url.host?.lowercased(),
           ["x.com", "www.x.com", "twitter.com", "www.twitter.com"].contains(host),
           url.scheme == "https" || url.scheme == "http", url.user == nil, url.password == nil, url.port == nil {
            let parts = url.percentEncodedPath.split(separator: "/")
            guard parts.count == 1, let handle = parts[0].removingPercentEncoding else { return nil }
            candidate = handle
        } else {
            candidate = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        }
        return isHandle(candidate) ? candidate.lowercased() : nil
    }

    static func isID(_ value: String) -> Bool {
        (1...19).contains(value.utf8.count) && value.utf8.first != 48 && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func isHandle(_ value: String) -> Bool {
        (1...15).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95
        }
    }
}

enum XProjectsCacheError: Error, Equatable {
    case invalidSnapshot, missingCachedBody, obsoleteRevision, revisionChanged
}

/// Personal following is local to the Mac. These outcomes keep absent accounts and transient failures distinct.
enum XProjectsFollowingError: Error, Equatable, Sendable {
    case invalidHandle, duplicate, notFollowed, noAccounts, busy, notFound, protected, unavailable
    case authorizationRequired, paused, quota, noOlderPosts
    case rateLimited(retryAt: Date?)

    var code: String {
        switch self {
        case .invalidHandle: "invalidHandle"
        case .duplicate: "duplicate"
        case .notFollowed: "notFollowed"
        case .noAccounts: "noAccounts"
        case .busy: "busy"
        case .notFound: "notFound"
        case .protected: "protected"
        case .unavailable: "unavailable"
        case .authorizationRequired: "authorizationRequired"
        case .paused: "paused"
        case .quota: "quota"
        case .noOlderPosts: "noOlderPosts"
        case .rateLimited: "rateLimited"
        }
    }

    var retryAt: Date? {
        if case .rateLimited(let date) = self { return date }
        return nil
    }

    /// A rejected grant or app-wide spending limit applies to the rest of this explicit batch.
    var stopsBatch: Bool {
        switch self {
        case .authorizationRequired, .paused, .quota, .rateLimited: true
        default: false
        }
    }
}

struct XProjectsPersonalContents: Sendable {
    var accounts: [XProjectsAccount] = []
    var repositories: [DiscoveryRepoDTO] = []
    var sources: [XProjectsSource] = []
}

struct XProjectsFollowingUpdate: Sendable {
    let summary: XProjectsSummary?
    let failures: [String: XProjectsFollowingError]
}

enum XProjectsTimelineDirection: Equatable, Sendable {
    case latest, older
}

/// The source is chosen once per batch so a connection change cannot mix readers or cursors.
enum XProjectsFollowingSource: String, Sendable {
    case officialAPI = "official_api"
    case publicProfile = "public_profile"
}

/// The first page splits into history and latest. A new high-water mark is only committed after
/// all pages in its latest interval are read, so a failure cannot skip an unread batch of posts.
struct XProjectsTimelineProgress: Codable, Equatable, Sendable {
    let accountID: String
    var didReadFirstPage = false
    var latestID: String?
    var latestCursor: String?
    var pendingNewestID: String?
    var historyCursor: String?
    var lastBatchHadProjects = false

    mutating func advance(_ direction: XProjectsTimelineDirection, postIDs: [String], nextToken: String?, foundProjects: Bool) {
        lastBatchHadProjects = foundProjects
        let newest = postIDs.compactMap(UInt64.init).max().map(String.init)
        switch direction {
        case .older:
            historyCursor = nextToken
        case .latest:
            if !didReadFirstPage {
                didReadFirstPage = true
                latestID = newest
                historyCursor = nextToken
            } else {
                if pendingNewestID == nil { pendingNewestID = newest }
                latestCursor = nextToken
                if nextToken == nil {
                    latestID = pendingNewestID ?? latestID
                    pendingNewestID = nil
                }
            }
        }
    }
}

struct XProjectsCollectedPage: Sendable {
    let contents: XProjectsPersonalContents
    let progress: XProjectsTimelineProgress
    let postIDs: Set<String>
}

struct XProjectsHTTPResult<Value: Sendable>: Sendable {
    let payload: Value?
    let etag: String?
}

protocol XProjectsAPI: Sendable {
    func xProjectsProviderIdentity() async -> String
    func fetchXProjectsCatalog(providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsCatalog>
    func fetchXProjectsSources(repoID: Int64, revision: Int64, providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsSourcesPayload>
}
