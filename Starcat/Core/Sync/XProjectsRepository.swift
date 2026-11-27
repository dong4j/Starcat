//
// X Projects owns its public cache separately from the account database.
//

import Foundation

/// The actor shares pending refreshes by provider without blocking cache reads while the network is suspended.
actor XProjectsRepository {
    static let freshness: TimeInterval = 30 * 60

    private let api: any XProjectsAPI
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
        self.api = api
        self.file = file ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppConstants.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("x-projects-v1/cache.sqlite")
        self.now = now
    }

    func providerIdentity() async -> String { await api.xProjectsProviderIdentity() }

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
        let providerID = await providerIdentity()
        try Task.checkCancellation()
        if let pending = refreshes[providerID] { return try await pending.value }
        let previous = try database()?.metadata(providerID: providerID)
        if !force, let previous, now().timeIntervalSince(previous.checkedAt) < Self.freshness,
           let cached = try database()?.summary(providerID: providerID) { return cached }
        let pending = Task { try await self.fetchCatalog(providerID: providerID, previous: previous) }
        refreshes[providerID] = pending
        defer { refreshes[providerID] = nil }
        return try await pending.value
    }

    /// Source reads remain local until a user opens the popover or explicitly retries it.
    func sources(repoID: Int64, key: XProjectsCatalogKey) async throws -> [XProjectsSource] {
        let providerID = await providerIdentity()
        try checkProvider(key, current: providerID)
        try Task.checkCancellation()
        guard let cache = try database(), let metadata = try cache.metadata(providerID: providerID),
              metadata.key == key else { throw XProjectsCacheError.revisionChanged }
        if let cached = try cache.sources(key: key, repoID: repoID) { return cached.sources }
        let request = SourceKey(catalog: key, repoID: repoID)
        if let pending = sourceRequests[request] { return try await pending.value }
        let pending = Task { try await self.fetchSources(request) }
        sourceRequests[request] = pending
        defer { sourceRequests[request] = nil }
        return try await pending.value
    }

    private func fetchCatalog(providerID: String, previous: XProjectsCatalogMetadata?) async throws -> XProjectsSummary {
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

    private func fetchSources(_ request: SourceKey) async throws -> [XProjectsSource] {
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
