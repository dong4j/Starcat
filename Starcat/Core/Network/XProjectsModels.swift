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
enum XProjectsFollowingError: String, Error, Sendable {
    case invalidHandle, duplicate, notFollowed, noAccounts, busy, notFound, protected, rateLimited, unavailable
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

struct XProjectsHTTPResult<Value: Sendable>: Sendable {
    let payload: Value?
    let etag: String?
}

protocol XProjectsAPI: Sendable {
    func xProjectsProviderIdentity() async -> String
    func fetchXProjectsCatalog(providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsCatalog>
    func fetchXProjectsSources(repoID: Int64, revision: Int64, providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsSourcesPayload>
}
