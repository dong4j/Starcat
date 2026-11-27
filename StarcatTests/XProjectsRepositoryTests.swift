//
// Repository contract regression uses only checked-in catalog and source fixtures.
//

import Foundation
import Testing
@testable import Starcat

@Suite struct XProjectsRepositoryTests {
    @Test func filtersByLatestMatchingEvidenceAndKeepsAllSources() async throws {
        let fixture = try XProjectsFixtures()
        let file = temporaryCache()
        let api = XProjectsFixtureAPI(fixture: fixture)
        let repository = XProjectsRepository(api: api, file: file)

        #expect(try await repository.summary() == nil)
        #expect(try await repository.page(query: XProjectsQuery()) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let summary = try await repository.refresh(force: true)
        let all = try #require(try await repository.page(query: XProjectsQuery()))
        #expect(all.rows.map(\.id) == [101, 102, 103])
        #expect(all.rows.first?.authorHandle == "riverbuild")

        let filter = XProjectsQuery(authorID: "801", language: "JavaScript")
        let first = try #require(try await repository.page(key: summary.metadata.key, query: filter, limit: 1))
        #expect(first.rows.map(\.id) == [102])
        #expect(first.matchedTotal == 2)
        #expect(first.nextOffset == 1)
        let second = try #require(try await repository.page(key: summary.metadata.key, query: filter, limit: 1, offset: 1))
        #expect(second.rows.map(\.id) == [101])
        #expect(second.rows.first?.postID == "9007199254741017")
        #expect(second.rows.first?.sourceCount == 3)
        #expect(second.nextOffset == nil)
        #expect(try await repository.page(query: XProjectsQuery(authorID: "801", language: "TypeScript"))?.matchedTotal == 0)
        #expect(try await repository.page(query: XProjectsQuery(search: "WALLPAPER"))?.rows.map(\.id) == [102])
        #expect(try await repository.cachedSources(repoID: 101).1 == nil)
        #expect(await api.sourceCalls == 0)
        let sources = try await repository.sources(repoID: 101, key: summary.metadata.key)
        #expect(sources.map(\.authorHandle) == ["riverbuild", "northcode", "devstrand"])

        let reopened = XProjectsRepository(api: api, file: file)
        #expect(try await reopened.cachedSources(repoID: 101).1 == sources)
        #expect(try await reopened.page(query: filter)?.rows.map(\.id) == [102, 101])
        #expect(await api.sourceCalls == 1)
    }

    @Test func notModifiedAndFailuresPreserveCacheUntilCompleteReplacement() async throws {
        let fixture = try XProjectsFixtures()
        let api = XProjectsFixtureAPI(fixture: fixture)
        let file = temporaryCache()
        let first = XProjectsRepository(api: api, file: file, now: { Date(timeIntervalSince1970: 1) })
        let initial = try await first.refresh(force: true)
        _ = try await first.sources(repoID: 101, key: initial.metadata.key)

        let reopened = XProjectsRepository(api: api, file: file, now: { Date(timeIntervalSince1970: 2) })
        await api.setMode(.notModified)
        let validated = try await reopened.refresh(force: true)
        #expect(validated.metadata.generatedAt == initial.metadata.generatedAt)
        #expect(validated.metadata.checkedAt > initial.metadata.checkedAt)
        #expect(await api.lastETag == "fixture-v1")

        await api.setMode(.offline)
        await #expect(throws: URLError.self) { try await reopened.refresh(force: true) }
        #expect(try await reopened.summary() == validated)
        await api.setMode(.empty)
        let empty = try await reopened.refresh(force: true)
        #expect(empty.metadata.total == 0)
        #expect(try await reopened.page(query: XProjectsQuery())?.matchedTotal == 0)
        await #expect(throws: XProjectsCacheError.revisionChanged) {
            try await reopened.cachedSources(repoID: 101, key: validated.metadata.key)
        }
        #expect(try await reopened.cachedSources(repoID: 101).1 == nil)
        await api.switchProvider()
        #expect(try await reopened.summary() == nil)
    }

    private func temporaryCache() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-projects-\(UUID())/cache.sqlite")
    }
}

private struct XProjectsFixtures: Sendable {
    let catalog: XProjectsCatalog
    let sources: XProjectsSourcesPayload

    init() throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/2-产品/需求讨论/X探索入口/fixtures")
        let decoder = JSONDecoder()
        catalog = try decoder.decode(StarcatEnvelope<XProjectsCatalog>.self,
                                     from: Data(contentsOf: directory.appendingPathComponent("catalog.json"))).data
        sources = try decoder.decode(StarcatEnvelope<XProjectsSourcesPayload>.self,
                                     from: Data(contentsOf: directory.appendingPathComponent("sources-101.json"))).data
    }
}

private actor XProjectsFixtureAPI: XProjectsAPI {
    enum Mode { case sample, notModified, offline, empty }
    let fixture: XProjectsFixtures
    var mode = Mode.sample
    var provider = "fixture"
    var lastETag: String?
    var sourceCalls = 0

    init(fixture: XProjectsFixtures) { self.fixture = fixture }

    func setMode(_ mode: Mode) { self.mode = mode }
    func switchProvider() { provider = "other-fixture" }
    func xProjectsProviderIdentity() -> String { provider }
    func fetchXProjectsCatalog(providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsCatalog> {
        lastETag = ifNoneMatch
        switch mode {
        case .sample:
            return XProjectsHTTPResult(payload: fixture.catalog, etag: "fixture-v1")
        case .notModified:
            return XProjectsHTTPResult(payload: nil, etag: ifNoneMatch)
        case .offline:
            throw URLError(.notConnectedToInternet)
        case .empty:
            let empty = XProjectsCatalog(revision: 2, generatedAt: "2026-11-27T05:00:00Z", complete: true,
                                         total: 0, accounts: [], repositories: [], evidenceIndex: [])
            return XProjectsHTTPResult(payload: empty, etag: "fixture-v2")
        }
    }

    func fetchXProjectsSources(repoID: Int64, revision: Int64, providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsSourcesPayload> {
        sourceCalls += 1
        return XProjectsHTTPResult(payload: fixture.sources, etag: "fixture-sources")
    }
}
