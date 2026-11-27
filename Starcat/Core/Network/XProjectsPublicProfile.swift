//
// 将公开 X 主页已返回的时间线投影为帖子与 GitHub 链接。只解析数据，不执行网页脚本。
//

import Foundation

/// 缓存只保留仓库和来源字段，正文与账户资料在解析后丢弃。
struct XProjectsPublicProfile: Sendable {
    struct Post: Sendable {
        let id: String
        let publishedAt: Date
        let links: [Link]
    }

    struct Link: Hashable, Sendable {
        let owner: String
        let repo: String
        let kind: XProjectsLinkKind

        var lookupKey: String { "\(owner)/\(repo)".lowercased() }

        init?(_ raw: String) {
            guard let url = URLComponents(string: raw),
                  url.scheme == "https" || url.scheme == "http",
                  let host = url.host?.lowercased(), host == "github.com" || host == "www.github.com",
                  url.user == nil, url.password == nil, url.port == nil else { return nil }
            let parts = url.percentEncodedPath.split(separator: "/")
            guard parts.count >= 2,
                  parts[0].range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil,
                  !Self.siteRoutes.contains(parts[0].lowercased()),
                  let name = parts[1].removingPercentEncoding,
                  name.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil else { return nil }
            let repository = name.hasSuffix(".git") ? String(name.dropLast(4)) : name
            guard !repository.isEmpty, repository != ".", repository != ".." else { return nil }
            owner = String(parts[0])
            repo = repository
            if parts.count == 2 {
                kind = .repository
            } else if parts[2] == "releases" {
                kind = .release
            } else if parts.last?.lowercased().hasPrefix("readme") == true {
                kind = .readme
            } else {
                kind = .subpage
            }
        }

        private static let siteRoutes: Set<String> = [
            "apps", "collections", "features", "marketplace", "orgs", "search", "sponsors", "topics", "users"
        ]
    }

    let account: XProjectsAccount
    let posts: [Post]

    private typealias Object = [String: Any]

    /// The public page currently serializes separate profile and timeline responses. Require both so
    /// a login wall, interstitial, or changed format cannot erase a successful previous refresh.
    static func parse(_ data: Data, handle: String) throws -> Self {
        guard let html = String(data: data, encoding: .utf8) else { throw XProjectsFollowingError.unavailable }
        let payloads = html.matches(of: /\bvalue:\s*("\{\\\"(?:[^"\\]|\\.)*")/)
        let decoder = JSONDecoder()
        var account: XProjectsAccount?
        var instructions: [Object]?
        for payload in payloads {
            guard let raw = try? decoder.decode(String.self, from: Data(payload.1.utf8)),
                  let envelope = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
                  let root = path(envelope, "data", "user_result_by_screen_name", "result") as? Object else { continue }

            if let id = root["rest_id"] as? String, XProjectsContract.isID(id),
               let canonicalHandle = (path(root, "core", "screen_name") ?? path(root, "legacy", "screen_name")) as? String,
               canonicalHandle.lowercased() == handle.lowercased() {
                if (path(root, "privacy", "protected") ?? path(root, "legacy", "protected")) as? Bool == true {
                    throw XProjectsFollowingError.protected
                }
                account = XProjectsAccount(id: id, handle: canonicalHandle)
            }
            if let timeline = path(root, "profile_user_originals_timeline", "timeline", "instructions") as? [Object] {
                instructions = timeline
            }
        }
        guard let account, let instructions else { throw XProjectsFollowingError.unavailable }

        var recognizedTimeline = false
        var posts: [Post] = []
        var seen: Set<String> = []
        for instruction in instructions {
            switch instruction["__typename"] as? String {
            case "TimelineAddEntries":
                guard let entries = instruction["entries"] as? [Object] else { throw XProjectsFollowingError.unavailable }
                recognizedTimeline = true
                for entry in entries {
                    guard let entryID = (entry["entry_id"] ?? entry["entryId"]) as? String,
                          entryID.hasPrefix("tweet-") else { continue }
                    let id = String(entryID.dropFirst("tweet-".count))
                    let item = (path(entry, "content", "content") ?? path(entry, "content", "itemContent")) as? Object
                    guard let result = path(item ?? [:], "tweet_results", "result") as? Object else {
                        throw XProjectsFollowingError.unavailable
                    }
                    if let post = try parsePost(result, id: id, account: account), seen.insert(id).inserted {
                        posts.append(post)
                    }
                }
            case "TimelineTerminateTimeline":
                recognizedTimeline = true
            default:
                break
            }
        }
        guard recognizedTimeline else { throw XProjectsFollowingError.unavailable }
        return Self(account: account, posts: posts)
    }

    private static func parsePost(_ result: Object, id: String, account: XProjectsAccount) throws -> Post? {
        let post = (result["tweet"] as? Object) ?? result
        if ["TweetTombstone", "TweetUnavailable"].contains(post["__typename"] as? String ?? "") { return nil }
        guard XProjectsContract.isID(id), post["rest_id"] as? String == id,
              let author = path(post, "core", "user_results", "result", "rest_id") as? String else {
            throw XProjectsFollowingError.unavailable
        }
        guard author == account.id, path(post, "legacy", "retweeted_status_result") == nil,
              path(post, "legacy", "in_reply_to_status_id_str") as? String == nil,
              post["retweeted_status_results"] == nil else { return nil }
        let note = path(post, "note_tweet", "note_tweet_results", "result") as? Object ?? [:]
        let urlLists = [
            path(note, "entity_set", "urls"),
            post["url_entities"],
            path(post, "legacy", "entities", "urls")
        ]
        let expanded = urlLists.compactMap { $0 as? [Object] }.flatMap { entities in
            entities.compactMap { $0["expanded_url"] as? String }
        }
        let visibleText = [note["text"], path(post, "details", "full_text"), path(post, "legacy", "full_text")]
            .compactMap { $0 as? String }.joined(separator: "\n")
        guard !visibleText.isEmpty || urlLists.contains(where: { $0 is [Object] }) else {
            throw XProjectsFollowingError.unavailable
        }
        let direct = visibleText.matches(of: /https?:\/\/(?:www\.)?github\.com\/[A-Za-z0-9-]+\/[^\s<>"、。]+/)
            .map { $0.output.trimmingCharacters(in: CharacterSet(charactersIn: ".,)]};!")) }
        var distinct: Set<Link> = []
        let links = (expanded + direct).compactMap(Link.init).filter { distinct.insert($0).inserted }
        guard let bits = UInt64(id) else { throw XProjectsFollowingError.unavailable }
        let milliseconds = (path(post, "details", "created_at_ms") as? NSNumber)?.doubleValue
            ?? Double((bits >> 22) + 1_288_834_974_657)
        return Post(id: id, publishedAt: Date(timeIntervalSince1970: milliseconds / 1000), links: links)
    }

    private static func path(_ root: Object, _ keys: String...) -> Any? {
        keys.reduce(root as Any?) { value, key in (value as? Object)?[key] }
    }
}
