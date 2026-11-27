//
// 个人目录的匿名主页读取与 GitHub 仓库核验。
//

import Foundation

/// 采集只针对明确请求的账号。独立匿名 session 避免把浏览器或 Starcat 的凭据带到 X。
struct XProjectsPublicCollector: Sendable {
    private let github: any GitHubAPIClientProtocol
    private let session: URLSession

    init(github: any GitHubAPIClientProtocol) {
        self.github = github
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    /// 转换为已有目录模型；缺失或非公开的 GitHub 仓库不入库，临时网络错误整批保留旧结果。
    func collect(_ handle: String) async throws -> XProjectsPersonalContents {
        let profile = try await readProfile(handle)
        let verifiedAt = Date().ISO8601Format()
        var resolved: [String: DiscoveryRepoDTO] = [:]
        var omitted: Set<String> = []
        var repositories: [Int64: DiscoveryRepoDTO] = [:]
        var sources: [String: [Int64: XProjectsSource]] = [:]

        for post in profile.posts {
            for link in post.links {
                try Task.checkCancellation()
                let key = link.lookupKey
                if omitted.contains(key) { continue }
                if resolved[key] == nil {
                    do {
                        let repo = try await github.repo(owner: link.owner, repo: link.repo)
                        guard !repo.isPrivate, repo.visibility == nil || repo.visibility == "public", repo.disabled != true else {
                            omitted.insert(key)
                            continue
                        }
                        resolved[key] = Self.discoveryRepo(repo)
                    } catch NetworkError.notFound {
                        omitted.insert(key)
                        continue
                    }
                }
                guard let repo = resolved[key] else { continue }
                repositories[repo.repoID] = repo
                if sources[post.id]?[repo.repoID] == nil {
                    sources[post.id, default: [:]][repo.repoID] = XProjectsSource(
                        repoID: repo.repoID, postID: post.id, authorID: profile.account.id,
                        authorHandle: profile.account.handle, publishedAt: post.publishedAt.ISO8601Format(),
                        url: "https://x.com/\(profile.account.handle)/status/\(post.id)",
                        linkKind: link.kind, verifiedAt: verifiedAt
                    )
                }
            }
        }
        return XProjectsPersonalContents(
            accounts: [profile.account], repositories: Array(repositories.values),
            sources: sources.values.flatMap { $0.values }
        )
    }

    private func readProfile(_ handle: String) async throws -> XProjectsPublicProfile {
        guard XProjectsContract.isHandle(handle), let url = URL(string: "https://x.com/\(handle)") else {
            throw XProjectsFollowingError.invalidHandle
        }
        var request = URLRequest(url: url)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == "x.com",
              http.url?.path.lowercased() == "/\(handle.lowercased())" else { throw XProjectsFollowingError.unavailable }
        if http.statusCode == 404 { throw XProjectsFollowingError.notFound }
        if http.statusCode == 429 { throw XProjectsFollowingError.rateLimited }
        guard http.statusCode == 200, http.mimeType == "text/html" else { throw XProjectsFollowingError.unavailable }
        let limit = 2 * 1024 * 1024
        guard http.expectedContentLength <= limit else { throw XProjectsFollowingError.unavailable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw XProjectsFollowingError.unavailable }
            data.append(byte)
        }
        return try XProjectsPublicProfile.parse(data, handle: handle)
    }

    private static func discoveryRepo(_ repo: GitHubRepoDTO) -> DiscoveryRepoDTO {
        DiscoveryRepoDTO(
            repoID: repo.id, fullName: repo.fullName, owner: repo.owner.login, name: repo.name,
            description: repo.description, homepage: repo.homepage, language: repo.language,
            stars: repo.stargazersCount, forks: repo.forksCount, watchers: repo.watchersCount,
            subscribers: repo.subscribersCount, openIssues: repo.openIssuesCount ?? 0, ownerAvatar: repo.owner.avatarUrl,
            defaultBranch: repo.defaultBranch, licenseSpdx: repo.license?.spdxId, topics: repo.topics ?? [], platforms: [],
            pushedAt: repo.pushedAt, updatedAt: repo.updatedAt, createdAt: repo.createdAt, isArchived: repo.archived,
            isFork: repo.fork, latestReleaseTag: nil, latestReleaseAt: nil, latestReleaseURL: nil,
            releaseDownloadCount: 0, rank: nil, score: nil, reasons: [], signals: []
        )
    }
}
