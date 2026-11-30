//
// 从匿名公开主页读取近期帖子。只解析响应中的预载数据，不执行页面脚本。
//

import Foundation

/// GitHub 验证与缓存由官方 API 和公开主页共用。主页只提供账号及近期帖子的投影。
struct XProjectsPublicProfile: Sendable {
    let account: XProjectsAccount
    let posts: [XProjectsPost]

    private typealias Object = [String: Any]
    private static let maximumBytes = 2 * 1024 * 1024
    private static let maximumPosts = 20

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// 仅接受原账号的 HTML 响应。登录页、拒绝访问和无法确认的 404 都保留既有目录。
    static func fetch(_ handle: String) async throws -> Self {
        guard XProjectsContract.isHandle(handle), let url = URL(string: "https://x.com/\(handle)") else {
            throw XProjectsFollowingError.invalidHandle
        }
        var request = URLRequest(url: url)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        // 仅发送网络栈名称，减少默认 User-Agent 暴露的应用信息。
        request.setValue("CFNetwork", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == "x.com",
              http.url?.path.lowercased() == "/\(handle.lowercased())" else {
            throw XProjectsFollowingError.unavailable
        }
        if http.statusCode == 429 {
            let now = Date()
            let delay = HTTPRetryAfter.seconds(from: http.value(forHTTPHeaderField: "Retry-After"), now: now)
            throw XProjectsFollowingError.rateLimited(retryAt: delay.map { now.addingTimeInterval($0) })
        }
        guard http.statusCode == 200, http.mimeType == "text/html", http.expectedContentLength <= maximumBytes else {
            throw XProjectsFollowingError.unavailable
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw XProjectsFollowingError.unavailable }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try parse(data, handle: handle)
    }

    /// 主页会分开预载账号和时间线。两者必须可识别，否则不能把拦截页或格式变更当作空列表。
    static func parse(_ data: Data, handle: String) throws -> Self {
        guard let html = String(data: data, encoding: .utf8) else { throw XProjectsFollowingError.unavailable }
        let decoder = JSONDecoder()
        var account: XProjectsAccount?
        var instructions: [Object]?
        for payload in html.matches(of: /\bvalue:\s*("\{\\\"(?:[^"\\]|\\.)*")/) {
            guard let raw = try? decoder.decode(String.self, from: Data(payload.1.utf8)),
                  let envelope = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
                  let root = path(envelope, "data", "user_result_by_screen_name", "result") as? Object else { continue }

            if let canonicalHandle = (path(root, "core", "screen_name") ?? path(root, "legacy", "screen_name")) as? String {
                guard canonicalHandle.caseInsensitiveCompare(handle) == .orderedSame else { continue }
                if let id = root["rest_id"] as? String, XProjectsContract.isID(id) {
                    if (path(root, "privacy", "protected") ?? path(root, "legacy", "protected")) as? Bool == true {
                        throw XProjectsFollowingError.protected
                    }
                    let image = (path(root, "avatar", "image_url") ?? path(root, "legacy", "profile_image_url_https")) as? String
                    account = XProjectsAccount(id: id, handle: canonicalHandle, profileImageURL: image)
                }
            }
            if let timeline = path(root, "profile_user_originals_timeline", "timeline", "instructions") as? [Object] {
                instructions = timeline
            }
        }
        guard let account, let instructions else { throw XProjectsFollowingError.unavailable }

        var recognizedTimeline = false
        var posts: [XProjectsPost] = []
        var seen: Set<String> = []
        timeline: for instruction in instructions {
            switch instruction["__typename"] as? String {
            case "TimelineAddEntries":
                guard let entries = instruction["entries"] as? [Object] else { throw XProjectsFollowingError.unavailable }
                recognizedTimeline = true
                for entry in entries {
                    guard let entryID = (entry["entry_id"] ?? entry["entryId"]) as? String,
                          entryID.hasPrefix("tweet-") else { continue }
                    let id = String(entryID.dropFirst("tweet-".count))
                    if seen.contains(id) { continue }
                    let item = (path(entry, "content", "content") ?? path(entry, "content", "itemContent")) as? Object
                    guard let result = path(item ?? [:], "tweet_results", "result") as? Object else {
                        throw XProjectsFollowingError.unavailable
                    }
                    if let post = try parsePost(result, id: id, account: account) {
                        seen.insert(id)
                        posts.append(post)
                        if posts.count == maximumPosts { break timeline }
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

    private static func parsePost(_ result: Object, id: String, account: XProjectsAccount) throws -> XProjectsPost? {
        let post = (result["tweet"] as? Object) ?? result
        if ["TweetTombstone", "TweetUnavailable"].contains(post["__typename"] as? String ?? "") { return nil }
        guard XProjectsContract.isID(id), post["rest_id"] as? String == id, let bits = UInt64(id),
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
        let text = [note["text"], path(post, "details", "full_text"), path(post, "legacy", "full_text")].compactMap { $0 as? String }
        guard text.contains(where: { !$0.isEmpty }) || urlLists.contains(where: { $0 is [Object] }) else {
            throw XProjectsFollowingError.unavailable
        }
        // Snowflake 的毫秒时间戳补足旧页面字段。下游仍使用同一个原帖与 GitHub 链接模型。
        let milliseconds = (path(post, "details", "created_at_ms") as? NSNumber)?.doubleValue
            ?? Double((bits >> 22) + 1_288_834_974_657)
        return XProjectsPost(id: id, publishedAt: Date(timeIntervalSince1970: milliseconds / 1000),
                             text: text, expandedURLs: expanded)
    }

    private static func path(_ root: Object, _ keys: String...) -> Any? {
        keys.reduce(root as Any?) { value, key in (value as? Object)?[key] }
    }
}
