//
// X Projects owns its public cache separately from the account database.
//

import Foundation

/// The actor shares pending refreshes by provider without blocking cache reads while the network is suspended.
actor XProjectsRepository {
    static let freshness: TimeInterval = 30 * 60
    private static let followingProviderID = "x-projects-following"
    typealias CollectPage = @Sendable (String, XProjectsTimelineProgress?, XProjectsTimelineDirection) async throws -> XProjectsCollectedPage

    private enum Origin {
        case discovery(any XProjectsAPI)
        case following(official: CollectPage, publicProfile: CollectPage?)
    }

    nonisolated let supportsPublicProfile: Bool
    private let origin: Origin
    private let file: URL
    private let now: @Sendable () -> Date
    private var sqlite: XProjectsSQLiteCache?
    private var refreshes: [String: Task<XProjectsSummary, Error>] = [:]
    private var sourceRequests: [SourceKey: Task<[XProjectsSource], Error>] = [:]

    private struct SourceKey: Hashable {
        let catalog: XProjectsCatalogKey
        let repoID: Int64
    }

    init(api: any XProjectsAPI, file: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        origin = .discovery(api)
        supportsPublicProfile = false
        self.file = file ?? Self.cacheURL("cache.sqlite")
        self.now = now
    }

    init(following: @escaping CollectPage, publicProfile: CollectPage? = nil,
         file: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        origin = .following(official: following, publicProfile: publicProfile)
        supportsPublicProfile = publicProfile != nil
        self.file = file ?? Self.cacheURL("following.sqlite")
        self.now = now
    }

    private static func cacheURL(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppConstants.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("x-projects-v1", isDirectory: true).appendingPathComponent(name)
    }

    func providerIdentity() async -> String {
        if case .discovery(let api) = origin { return await api.xProjectsProviderIdentity() }
        return Self.followingProviderID
    }

    /// 只保存公开头像。没有仓库的关注账号不会进目录，侧栏仍要按 handle 找到这张图。
    func saveProfileImage(handle: String, url: String) async throws {
        guard case .following = origin,
              let handle = XProjectsContract.followingHandle(handle),
              let url = XProjectsAccount.acceptedProfileImageURL(url),
              let cache = try database(create: true) else { return }
        try cache.saveProfileImage(providerID: Self.followingProviderID, handle: handle, url: url)
    }

    func profileImages() async -> [String: String] {
        guard case .following = origin, let cache = try? database() else { return [:] }
        return (try? cache.profileImages(providerID: Self.followingProviderID)) ?? [:]
    }

    func summary() async throws -> XProjectsSummary? {
        let providerID = await providerIdentity()
        return try database()?.summary(providerID: providerID)
    }

    func page(
        key: XProjectsCatalogKey? = nil, query: XProjectsQuery, limit: Int = ListPaginationPolicy.repoCardPageSize,
        offset: Int = 0, repoID: Int64? = nil
    ) async throws -> XProjectsPage? {
        let providerID = await providerIdentity()
        try checkProvider(key, current: providerID)
        try Task.checkCancellation()
        return try database()?.page(key: key, providerID: providerID, query: query, limit: limit, offset: offset, repoID: repoID)
    }

    func historyCounts(key: XProjectsCatalogKey, window: ExploreHistoryWindow) async throws -> XProjectsHistoryCounts? {
        let providerID = await providerIdentity()
        try checkProvider(key, current: providerID)
        try Task.checkCancellation()
        return try database()?.historyCounts(key: key, window: window)
    }

    func cachedSources(repoID: Int64, key: XProjectsCatalogKey? = nil) async throws -> (XProjectsCatalogMetadata?, [XProjectsSource]?) {
        let providerID = await providerIdentity()
        try checkProvider(key, current: providerID)
        guard let cache = try database(), let metadata = try cache.metadata(providerID: providerID) else { return (nil, nil) }
        let sources = try cache.sources(key: key ?? metadata.key, repoID: repoID)
        return (metadata, sources?.sources)
    }

    /// A successful 304 must have a cached body. Valid replacement and metadata become visible together.
    func refresh(force: Bool = false) async throws -> XProjectsSummary {
        guard case .discovery(let api) = origin else { throw XProjectsCacheError.missingCachedBody }
        let providerID = await providerIdentity()
        try Task.checkCancellation()
        if let pending = refreshes[providerID] { return try await pending.value }
        let previous = try database()?.metadata(providerID: providerID)
        if !force, let previous, now().timeIntervalSince(previous.checkedAt) < Self.freshness,
           let cached = try database()?.summary(providerID: providerID) { return cached }
        let pending = Task { try await self.fetchCatalog(api: api, providerID: providerID, previous: previous) }
        refreshes[providerID] = pending
        defer { refreshes[providerID] = nil }
        return try await pending.value
    }

    /// The Store serializes personal writes. Commit each page before contacting the next account,
    /// so even a cancelled batch can resume from the last successfully verified page.
    func readFollowing(
        _ requested: [String], direction: XProjectsTimelineDirection, source: XProjectsFollowingSource
    ) async throws -> XProjectsFollowingUpdate {
        guard case .following(let official, let publicProfile) = origin,
              let collect = source == .officialAPI ? official : publicProfile else {
            throw XProjectsFollowingError.unavailable
        }
        let provider = Self.followingProviderID
        var contents = try database()?.personalContents(providerID: provider) ?? XProjectsPersonalContents()
        var current = try database()?.summary(providerID: provider)
        var timelines = current?.timelines ?? [:]
        if direction == .older, source != .officialAPI || requested.first.flatMap({ timelines[$0]?.historyCursor }) == nil {
            throw XProjectsFollowingError.noOlderPosts
        }
        var failures: [String: XProjectsFollowingError] = [:]
        for handle in requested {
            try Task.checkCancellation()
            let page: XProjectsCollectedPage
            do {
                page = try await collect(handle, timelines[handle], direction)
            } catch {
                try Task.checkCancellation()
                let failure: XProjectsFollowingError
                if case NetworkError.rateLimited(let delay) = error {
                    failure = .rateLimited(retryAt: now().addingTimeInterval(delay))
                } else {
                    failure = (error as? XProjectsFollowingError) ?? .unavailable
                }
                failures[handle] = failure
                if failure == .protected || failure == .notFound {
                    if Self.remove(handle, contents: &contents, timelines: &timelines) {
                        current = try saveFollowing(contents, timelines: timelines, previous: current)
                    }
                }
                if failure.stopsBatch { break }
                continue
            }
            try Task.checkCancellation()
            guard page.contents.accounts.count == 1, let account = page.contents.accounts.first,
                  account.handle.lowercased() == handle, page.progress.accountID == account.id else {
                throw XProjectsCacheError.invalidSnapshot
            }
            Self.merge(page, account: account, into: &contents, timelines: &timelines)
            timelines[handle] = page.progress
            current = try saveFollowing(contents, timelines: timelines, previous: current)
        }
        return XProjectsFollowingUpdate(summary: current, failures: failures)
    }

    func removeFollowing(_ handle: String) throws -> XProjectsFollowingUpdate {
        guard case .following = origin else { throw XProjectsFollowingError.unavailable }
        let provider = Self.followingProviderID
        var current = try database()?.summary(providerID: provider)
        var timelines = current?.timelines ?? [:]
        var contents = try database()?.personalContents(providerID: provider) ?? XProjectsPersonalContents()
        if Self.remove(handle, contents: &contents, timelines: &timelines) {
            current = try saveFollowing(contents, timelines: timelines, previous: current)
        }
        return XProjectsFollowingUpdate(summary: current, failures: [:])
    }

    /// Preserve old evidence on all unread posts. An ID change invalidates only the replaced author,
    /// while a case-only handle change keeps their previous posts and updates those links.
    private static func merge(_ page: XProjectsCollectedPage, account: XProjectsAccount, into contents: inout XProjectsPersonalContents,
                              timelines: inout [String: XProjectsTimelineProgress]) {
        let handle = account.handle.lowercased()
        let previousAccount = contents.accounts.first { $0.id == account.id }
        if let oldHandle = previousAccount?.handle, oldHandle.lowercased() != handle {
            timelines.removeValue(forKey: oldHandle.lowercased())
        }
        let displaced = Set(contents.accounts.filter { $0.handle.lowercased() == handle && $0.id != account.id }.map(\.id))
        contents.accounts.removeAll { $0.id == account.id || displaced.contains($0.id) }
        contents.accounts.append(XProjectsAccount(id: account.id, handle: account.handle,
            profileImageURL: account.profileImageURL ?? previousAccount?.profileImageURL))
        contents.sources = contents.sources.compactMap { source in
            if displaced.contains(source.authorID) { return nil }
            guard source.authorID == account.id else { return source }
            guard !page.postIDs.contains(source.postID) else { return nil }
            if source.authorHandle == account.handle { return source }
            return XProjectsSource(repoID: source.repoID, postID: source.postID, authorID: source.authorID,
                                   authorHandle: account.handle, publishedAt: source.publishedAt,
                                   url: "https://x.com/\(account.handle)/status/\(source.postID)",
                                   linkKind: source.linkKind, verifiedAt: source.verifiedAt)
        }
        contents.sources += page.contents.sources
        contents.repositories += page.contents.repositories
        pruneRepositories(in: &contents)
    }

    private static func remove(_ handle: String, contents: inout XProjectsPersonalContents,
                               timelines: inout [String: XProjectsTimelineProgress]) -> Bool {
        let removed = Set(contents.accounts.filter { $0.handle.lowercased() == handle }.map(\.id))
        let hadTimeline = timelines.removeValue(forKey: handle) != nil
        guard hadTimeline || !removed.isEmpty else { return false }
        contents.accounts.removeAll { removed.contains($0.id) }
        contents.sources.removeAll { removed.contains($0.authorID) }
        pruneRepositories(in: &contents)
        return true
    }

    private static func pruneRepositories(in contents: inout XProjectsPersonalContents) {
        let used = Set(contents.sources.map(\.repoID))
        let repositories = Dictionary(
            contents.repositories.filter { used.contains($0.repoID) }.map { ($0.repoID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        contents.repositories = repositories.values.sorted { $0.repoID < $1.repoID }
    }

    private func saveFollowing(_ contents: XProjectsPersonalContents, timelines: [String: XProjectsTimelineProgress],
                               previous: XProjectsSummary?) throws -> XProjectsSummary {
        try Task.checkCancellation()
        let date = now()
        let catalog = XProjectsCatalog(
            revision: (previous?.metadata.key.revision ?? 0) + 1, generatedAt: date.ISO8601Format(), complete: true,
            total: contents.repositories.count, accounts: contents.accounts,
            repositories: contents.repositories, evidenceIndex: contents.sources.map(\.evidence)
        )
        let provider = Self.followingProviderID
        guard let cache = try database(create: true) else { throw XProjectsCacheError.missingCachedBody }
        try cache.replace(catalog, providerID: provider, etag: nil, checkedAt: date, localSources: contents.sources, timelines: timelines)
        guard let summary = try cache.summary(providerID: provider) else { throw XProjectsCacheError.missingCachedBody }
        return summary
    }

    /// Source reads remain local until a user opens the popover or explicitly retries it.
    func sources(repoID: Int64, key: XProjectsCatalogKey) async throws -> [XProjectsSource] {
        let providerID = await providerIdentity()
        try checkProvider(key, current: providerID)
        try Task.checkCancellation()
        guard let cache = try database(), let metadata = try cache.metadata(providerID: providerID),
              metadata.key == key else { throw XProjectsCacheError.revisionChanged }
        if let cached = try cache.sources(key: key, repoID: repoID) { return cached.sources }
        guard case .discovery(let api) = origin else { throw XProjectsCacheError.missingCachedBody }
        let request = SourceKey(catalog: key, repoID: repoID)
        if let pending = sourceRequests[request] { return try await pending.value }
        let pending = Task { try await self.fetchSources(request, api: api) }
        sourceRequests[request] = pending
        defer { sourceRequests[request] = nil }
        return try await pending.value
    }

    private func fetchCatalog(api: any XProjectsAPI, providerID: String, previous: XProjectsCatalogMetadata?) async throws -> XProjectsSummary {
        let response = try await api.fetchXProjectsCatalog(providerID: providerID, ifNoneMatch: previous?.etag)
        guard await providerIdentity() == providerID else { throw CancellationError() }
        guard let cache = try database(create: response.payload != nil) else { throw XProjectsCacheError.missingCachedBody }
        if let catalog = response.payload {
            if let previous, catalog.revision < previous.key.revision { throw XProjectsCacheError.obsoleteRevision }
            if let previous, catalog.revision == previous.key.revision {
                try catalog.validate()
                guard previous.generatedAt == catalog.generatedAt, previous.total == catalog.total,
                      previous.etag == nil || previous.etag == response.etag else {
                    throw XProjectsCacheError.invalidSnapshot
                }
                try cache.markChecked(key: previous.key, etag: response.etag, at: now())
            } else {
                try cache.replace(catalog, providerID: providerID, etag: response.etag, checkedAt: now())
            }
        } else {
            guard let previous, previous.etag != nil else { throw XProjectsCacheError.missingCachedBody }
            try cache.markChecked(key: previous.key, etag: response.etag ?? previous.etag, at: now())
        }
        guard let summary = try cache.summary(providerID: providerID) else { throw XProjectsCacheError.missingCachedBody }
        return summary
    }

    private func fetchSources(_ request: SourceKey, api: any XProjectsAPI) async throws -> [XProjectsSource] {
        let key = request.catalog
        let result = try await api.fetchXProjectsSources(repoID: request.repoID, revision: key.revision,
                                                        providerID: key.providerID, ifNoneMatch: nil)
        try checkProvider(key, current: await providerIdentity())
        guard let cache = try database() else { throw XProjectsCacheError.missingCachedBody }
        guard let payload = result.payload else { throw XProjectsCacheError.missingCachedBody }
        try cache.saveSources(payload, key: key, repoID: request.repoID, etag: result.etag)
        return payload.sources
    }

    private func checkProvider(_ key: XProjectsCatalogKey?, current: String) throws {
        if let key, key.providerID != current { throw XProjectsCacheError.revisionChanged }
    }

    private func database(create: Bool = false) throws -> XProjectsSQLiteCache? {
        if let sqlite { return sqlite }
        guard create || FileManager.default.fileExists(atPath: file.path) else { return nil }
        let cache = try XProjectsSQLiteCache(file: file)
        sqlite = cache
        return cache
    }
}
