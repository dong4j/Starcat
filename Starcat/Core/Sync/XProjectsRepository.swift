//
// X Projects owns its public cache separately from the account database.
//

import Foundation

/// The actor shares pending refreshes by provider without blocking cache reads while the network is suspended.
actor XProjectsRepository {
    static let freshness: TimeInterval = 30 * 60
    private static let followingProviderID = "x-projects-following"

    private enum Origin {
        case discovery(any XProjectsAPI)
        case following(@Sendable (String) async throws -> XProjectsPersonalContents)
    }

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
        self.file = file ?? Self.cacheURL("cache.sqlite")
        self.now = now
    }

    init(following: @escaping @Sendable (String) async throws -> XProjectsPersonalContents,
         file: URL? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        origin = .following(following)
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

    /// UI and CLI share one writer in XProjectsStore. Refresh just the requested accounts and keep the
    /// rest of the revision intact. A confirmed protection change is distinct from a transient fetch error.
    func updateFollowing(handles: [String], fetching requested: [String]) async throws -> XProjectsFollowingUpdate {
        guard case .following(let collect) = origin else { throw XProjectsFollowingError.unavailable }
        let provider = Self.followingProviderID
        let original = try database()?.personalContents(providerID: provider) ?? XProjectsPersonalContents()
        let previous = try database()?.metadata(providerID: provider)
        let selected = Set(handles)
        var accounts = original.accounts.filter { selected.contains($0.handle.lowercased()) }
        var removed = Set(original.accounts.filter { !selected.contains($0.handle.lowercased()) }.map(\.id))
        var newContents = XProjectsPersonalContents()
        var failures: [String: XProjectsFollowingError] = [:]
        for handle in requested where selected.contains(handle) {
            try Task.checkCancellation()
            do {
                let hydrated = try await collect(handle)
                guard hydrated.accounts.count == 1, let account = hydrated.accounts.first,
                      account.handle.lowercased() == handle else { throw XProjectsCacheError.invalidSnapshot }
                let replaced = accounts.filter {
                    $0.handle.lowercased() == handle || $0.id == account.id
                }
                removed.formUnion(replaced.map(\.id))
                accounts.removeAll { $0.handle.lowercased() == handle || $0.id == account.id }
                newContents.accounts += hydrated.accounts
                newContents.repositories += hydrated.repositories
                newContents.sources += hydrated.sources
            } catch {
                try Task.checkCancellation()
                let failure: XProjectsFollowingError
                if case NetworkError.rateLimited = error {
                    failure = .rateLimited
                } else {
                    failure = (error as? XProjectsFollowingError) ?? .unavailable
                }
                failures[handle] = failure
                if failure == .protected {
                    removed.formUnion(accounts.filter { $0.handle.lowercased() == handle }.map(\.id))
                    accounts.removeAll { $0.handle.lowercased() == handle }
                }
            }
        }
        try Task.checkCancellation()
        if newContents.accounts.isEmpty, removed.isEmpty {
            return XProjectsFollowingUpdate(summary: try database()?.summary(providerID: provider), failures: failures)
        }

        let sources = original.sources.filter { !removed.contains($0.authorID) } + newContents.sources
        let used = Set(sources.map(\.repoID))
        let repositories = Dictionary(
            (original.repositories + newContents.repositories).filter { used.contains($0.repoID) }.map { ($0.repoID, $0) },
            uniquingKeysWith: { _, latest in latest }
        ).values.sorted { $0.repoID < $1.repoID }
        let date = now()
        let catalog = XProjectsCatalog(
            revision: (previous?.key.revision ?? 0) + 1, generatedAt: date.ISO8601Format(), complete: true,
            total: repositories.count, accounts: accounts + newContents.accounts,
            repositories: repositories, evidenceIndex: sources.map(\.evidence)
        )
        let cache = try database(create: true)
        try cache?.replace(catalog, providerID: provider, etag: nil, checkedAt: date, localSources: sources)
        return XProjectsFollowingUpdate(summary: try cache?.summary(providerID: provider), failures: failures)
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
