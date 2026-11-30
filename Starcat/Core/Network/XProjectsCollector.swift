//
// 个人目录的两种读帖入口共用 GitHub 核验与原帖投影。
//

import Foundation

/// One explicitly requested page is the unit of work. GitHub only sees parsed repository coordinates.
struct XProjectsCollector: Sendable {
    private let github: any GitHubAPIClientProtocol
    private let authorization: XProjectsAuthorization
    private let readPublicProfile: @Sendable (String) async throws -> XProjectsPublicProfile

    init(github: any GitHubAPIClientProtocol, authorization: XProjectsAuthorization,
         readPublicProfile: @escaping @Sendable (String) async throws -> XProjectsPublicProfile = XProjectsPublicProfile.fetch) {
        self.github = github
        self.authorization = authorization
        self.readPublicProfile = readPublicProfile
    }

    /// A public account lookup also prevents a stored cursor from being reused for a reassigned handle.
    func collect(_ handle: String, progress: XProjectsTimelineProgress?, direction: XProjectsTimelineDirection) async throws -> XProjectsCollectedPage {
        let (account, timeline, previous) = try await authorization.withAccess { api, token in
            let account = try await api.publicAccount(handle, token: token)
            let previous = progress?.accountID == account.id ? progress : nil
            let sinceID = direction == .latest ? previous?.latestID : nil
            let cursor = direction == .latest ? previous?.latestCursor : previous?.historyCursor
            if direction == .older, cursor == nil { throw XProjectsFollowingError.noOlderPosts }
            let timeline = try await api.timeline(for: account, sinceID: sinceID, cursor: cursor, token: token)
            return (account, timeline, previous)
        }
        let contents = try await verify(account: account, posts: timeline.posts)
        var next = previous ?? XProjectsTimelineProgress(accountID: account.id)
        next.advance(direction, postIDs: timeline.posts.map(\.id), nextToken: timeline.nextToken,
                     foundProjects: !contents.sources.isEmpty)
        return XProjectsCollectedPage(contents: contents, progress: next, postIDs: Set(timeline.posts.map(\.id)))
    }

    /// 主页没有官方 API 游标，公开刷新只更新证据与本批状态。保留同一账号既有的 OAuth 翻页进度。
    func collectPublicProfile(
        _ handle: String, progress: XProjectsTimelineProgress?, direction: XProjectsTimelineDirection
    ) async throws -> XProjectsCollectedPage {
        guard direction == .latest else { throw XProjectsFollowingError.noOlderPosts }
        let profile = try await readPublicProfile(handle)
        let contents = try await verify(account: profile.account, posts: profile.posts)
        var next = progress.flatMap { $0.accountID == profile.account.id ? $0 : nil }
            ?? XProjectsTimelineProgress(accountID: profile.account.id)
        next.lastBatchHadProjects = !contents.sources.isEmpty
        return XProjectsCollectedPage(contents: contents, progress: next, postIDs: Set(profile.posts.map(\.id)))
    }

    /// Existing evidence remains intact if a page cannot finish GitHub verification.
    private func verify(account: XProjectsAccount, posts: [XProjectsPost]) async throws -> XProjectsPersonalContents {
        let verifiedAt = Date().ISO8601Format()
        var resolved: [String: DiscoveryRepoDTO] = [:]
        var omitted: Set<String> = []
        var repositories: [Int64: DiscoveryRepoDTO] = [:]
        var sources: [String: [Int64: XProjectsSource]] = [:]

        for post in posts {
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
                        repoID: repo.repoID, postID: post.id, authorID: account.id,
                        authorHandle: account.handle, publishedAt: post.publishedAt.ISO8601Format(),
                        url: "https://x.com/\(account.handle)/status/\(post.id)",
                        linkKind: link.kind, verifiedAt: verifiedAt
                    )
                }
            }
        }
        return XProjectsPersonalContents(
            accounts: [account], repositories: Array(repositories.values),
            sources: sources.values.flatMap { $0.values }
        )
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
