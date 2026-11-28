//
// 项目探索只从作者本人的帖子提取 GitHub 链接，正文处理后丢弃。
//

import Foundation

struct XProjectsPost: Sendable {
    let id: String
    let publishedAt: Date
    let links: [Link]

    init(id: String, publishedAt: Date, text: [String], expandedURLs: [String]) {
        self.id = id
        self.publishedAt = publishedAt
        let direct = text.joined(separator: "\n").matches(of: /https?:\/\/(?:www\.)?github\.com\/[A-Za-z0-9-]+\/[^\s<>"、。]+/)
            .map { $0.output.trimmingCharacters(in: CharacterSet(charactersIn: ".,)]};!")) }
        var distinct: Set<Link> = []
        links = (expandedURLs + direct).compactMap(Link.init).filter { distinct.insert($0).inserted }
    }

    /// Use the canonical owner and repo path, never follow a user-supplied URL with credentials.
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
}
