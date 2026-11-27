//
// Public tools project X Projects results from the same repository used by SwiftUI.
//

import CryptoKit
import Foundation
import MCP

/// The facade gates writes; network and persistence use the same Store as the App.
@MainActor
struct StarcatMCPXProjectsOperations {
    let store: XProjectsStore

    func call(_ name: String, arguments: [String: Value]) async throws -> Value {
        let repository = store.repository
        do {
            switch name {
            case "get_x_projects_catalog":
                let summary = try await repository.summary()
                return cached(try summary.map(summaryValue))
            case "list_x_projects":
                return try await listPage(arguments)
            case "get_x_project_sources":
                guard let id = arguments["repo_id"]?.intValue, id > 0 else {
                    throw StarcatMCPError.invalidArguments("arguments.repo_id: must be positive")
                }
                let key = try await pinnedKey(arguments["catalog_token"]?.stringValue)
                let (metadata, sources) = try await repository.cachedSources(repoID: Int64(id), key: key)
                return .object([
                    "cache_hit": .bool(sources != nil), "network_used": .bool(false),
                    "catalog": metadata.map(metadataValue) ?? .null,
                    "repo_id": .int(id), "sources": try sources.map(StarcatMCPJSON.value) ?? .null
                ])
            case "refresh_x_projects_catalog":
                if arguments["dry_run"]?.boolValue != false {
                    return .object([
                        "operation": .string(name), "dry_run": .bool(true), "applied": .bool(false),
                        "source": .string(store.mode.rawValue),
                        "target": cached(try await repository.summary().map(summaryValue))
                    ])
                }
                let fresh = try await store.refresh(force: true)
                return .object([
                    "operation": .string(name), "applied": .bool(true), "network_used": .bool(true),
                    "source": .string(store.mode.rawValue),
                    "failed_accounts": failureValue(store.mode == .following ? store.followingFailures : [:]),
                    "data": try summaryValue(fresh)
                ])
            case "list_x_projects_following":
                return .object([
                    "source": .string(store.mode.rawValue), "network_used": .bool(false),
                    "accounts": .array(store.followingHandles.map(Value.string)),
                    "failed_accounts": failureValue(store.followingFailures)
                ])
            case "update_x_projects_following":
                return try await changeFollowing(arguments)
            default:
                throw StarcatMCPError.unsupported("Unknown X Projects operation.")
            }
        } catch XProjectsCacheError.revisionChanged {
            throw StarcatPublicCapabilityError(code: "X_PROJECTS_REVISION_CHANGED",
                message: "Restart from the current cached catalog before continuing pagination.")
        } catch let error as XProjectsFollowingError {
            let code: String
            switch error {
            case .invalidHandle, .duplicate, .notFollowed, .noAccounts: code = "INVALID_ARGUMENTS"
            case .busy: code = "X_PROJECTS_REFRESH_IN_PROGRESS"
            default: code = "X_PROJECTS_SOURCE_UNAVAILABLE"
            }
            throw StarcatPublicCapabilityError(code: code, message: error.rawValue)
        }
    }

    private func changeFollowing(_ arguments: [String: Value]) async throws -> Value {
        guard let action = arguments["action"]?.stringValue.flatMap(XProjectsFollowingAction.init(rawValue:)),
              let input = arguments["account"]?.stringValue else {
            throw StarcatMCPError.invalidArguments("arguments.action and arguments.account are required.")
        }
        let target = try store.followingTarget(action, input: input)
        if arguments["dry_run"]?.boolValue != false {
            return .object(["dry_run": .bool(true), "applied": .bool(false), "account": .string(target),
                            "action": .string(action.rawValue), "network_used": .bool(false)])
        }
        let update = try await store.changeFollowing(action, input: target)
        return .object([
            "dry_run": .bool(false), "applied": .bool(true), "action": .string(action.rawValue), "account": .string(target),
            "network_used": .bool(action != .remove), "failed_accounts": failureValue(update.failures),
            "catalog": try update.summary.map(summaryValue) ?? .null
        ])
    }

    private func failureValue(_ failures: [String: XProjectsFollowingError]) -> Value {
        .object(failures.mapValues { .string($0.rawValue) })
    }

    private func listPage(_ arguments: [String: Value]) async throws -> Value {
        let limit = arguments["limit"]?.intValue ?? ListPaginationPolicy.repoCardPageSize
        let offset = arguments["offset"]?.intValue ?? 0
        let author = arguments["author_id"]?.stringValue
        let language = arguments["language"]?.stringValue
        let token = arguments["catalog_token"]?.stringValue
        guard (1...ListPaginationPolicy.repoCardPageSize).contains(limit), offset >= 0 else {
            throw StarcatMCPError.invalidArguments("arguments.limit or arguments.offset: out of range")
        }
        if let author, !XProjectsContract.isID(author) {
            throw StarcatMCPError.invalidArguments("arguments.author_id: expected a decimal X user ID string")
        }
        if offset > 0, token == nil {
            throw StarcatMCPError.invalidArguments("arguments.catalog_token: required when offset is greater than zero")
        }
        let search = QuickSearchTextMatcher.normalized(arguments["query"]?.stringValue ?? "")
        let query = XProjectsQuery(authorID: author, language: language, search: search)
        let key = try await pinnedKey(token)
        let page = try await store.repository.page(key: key, query: query, limit: limit, offset: offset)
        return .object([
            "cache_hit": .bool(page != nil), "network_used": .bool(false),
            "catalog": page.map { metadataValue($0.metadata) } ?? .null,
            "total": page.map { .int($0.metadata.total) } ?? .null,
            "matched_total": page.map { .int($0.matchedTotal) } ?? .null,
            "items": .array(page?.rows.map(rowValue) ?? []),
            "limit": .int(limit), "offset": .int(offset), "has_more": .bool(page?.nextOffset != nil),
            "next_offset": page?.nextOffset.map(Value.int) ?? .null
        ])
    }

    private func pinnedKey(_ expected: String?) async throws -> XProjectsCatalogKey? {
        guard let expected else { return nil }
        guard let key = try await store.repository.summary()?.metadata.key, token(for: key) == expected else {
            throw XProjectsCacheError.revisionChanged
        }
        return key
    }

    private func cached(_ value: Value?) -> Value {
        .object(["cache_hit": .bool(value != nil), "network_used": .bool(false), "data": value ?? .null])
    }

    private func summaryValue(_ summary: XProjectsSummary) throws -> Value {
        var fields = metadataValue(summary.metadata).objectValue ?? [:]
        fields["accounts"] = try StarcatMCPJSON.value(summary.accounts)
        fields["languages"] = .array(summary.languages.map(Value.string))
        return .object(fields)
    }

    private func metadataValue(_ metadata: XProjectsCatalogMetadata) -> Value {
        .object([
            "revision": .int(Int(metadata.key.revision)), "catalog_token": .string(token(for: metadata.key)),
            "generated_at": .string(metadata.generatedAt), "checked_at": .string(metadata.checkedAt.ISO8601Format()),
            "total": .int(metadata.total)
        ])
    }

    private func token(for key: XProjectsCatalogKey) -> String {
        SHA256.hash(data: Data("starcat:x-projects:\(key.providerID):\(key.revision)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func rowValue(_ row: XProjectsRow) -> Value {
        let repo = row.repository
        return .object([
            "repo_id": .int(Int(row.id)), "full_name": .string(repo.fullName),
            "description": repo.description.map(Value.string) ?? .null, "language": repo.language.map(Value.string) ?? .null,
            "github_stars": .int(repo.stars), "forks": .int(repo.forks),
            "url": .string(GitHubURLs.repo(owner: repo.owner, repo: repo.name).absoluteString),
            "source_count": .int(row.sourceCount), "matched_post_id": .string(row.postID),
            "matched_author_handle": .string(row.authorHandle), "matched_published_at": .string(row.publishedAt.ISO8601Format())
        ])
    }
}
