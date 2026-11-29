//
// Repository contract regression uses only checked-in catalog and source fixtures.
//

import Foundation
import MCP
import Testing
@testable import Starcat

@Suite struct XProjectsRepositoryTests {
    /// 走实际的设置校验与 Discovery HTTP 客户端，防止模拟响应通过测试却无法在 App 保存。
    @MainActor @Test("X 本机验收服务可测试并保存，目录中的每个仓库可读取原帖")
    func localFixtureSupportsSettingsAndSources() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let key = UUID().uuidString
        let server = Process()
        let output = Pipe()
        // 测试宿主有 App Sandbox，需直接使用当前 Xcode 的解释器，系统 python3 会转调 xcrun。
        let developerDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "/Applications/Xcode.app/Contents/Developer"
        server.executableURL = URL(fileURLWithPath: developerDir).appendingPathComponent("usr/bin/python3")
        server.arguments = [root.appendingPathComponent("scripts/serve-x-fixture.py").path, "--port", "0", "--api-key", key]
        server.standardOutput = output
        try server.run()
        defer { if server.isRunning { server.terminate() } }

        var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        let firstLine = try await lines.next(isolation: #isolation)
        let address = try #require(firstLine?.split(separator: " ").last)
        let url = try #require(URL(string: String(address)))
        let checker = ServiceHealthChecker()
        #expect(await checker.check(service: .discovery, baseURL: url, apiKey: nil) == .unauthorized(statusCode: 401))

        let settings = ServiceConnectionSettingsModel(service: .discovery)
        settings.draftURL = url.absoluteString
        let probe: ServiceConnectionSettingsModel.Probe = { service, address, candidate in
            await checker.check(service: service, baseURL: address, apiKey: candidate)
        }
        settings.draftAPIKey = "incorrect"
        await settings.testConnection(savesOnSuccess: true, probe: probe) { _, _ in
            Issue.record("错误 Key 不应保存")
        }
        #expect(settings.test.result == .unauthorized(statusCode: 401))

        settings.draftAPIKey = key
        var savedURL: URL?
        var savedKey: String?
        await settings.testConnection(savesOnSuccess: true, probe: probe) { url, key in
            savedURL = url
            savedKey = key
        }
        #expect(settings.test.result == .ok(statusCode: 200, version: "fixture"))
        #expect(savedURL == url && savedKey == key)

        let cache = temporaryCache()
        defer { try? FileManager.default.removeItem(at: cache.deletingLastPathComponent()) }
        let api = DiscoveryAPI(baseURL: try #require(savedURL), apiKey: savedKey)
        let repository = XProjectsRepository(api: api, file: cache)
        let summary = try await repository.refresh(force: true)
        let page = try #require(try await repository.page(query: XProjectsQuery()))
        #expect(page.rows.map(\.id) == [101, 102, 103])
        for row in page.rows {
            let sources = try await repository.sources(repoID: row.id, key: summary.metadata.key)
            #expect(sources.count == row.sourceCount && !sources.isEmpty)
        }
    }

    @Test func filtersByLatestMatchingEvidenceAndKeepsAllSources() async throws {
        let fixture = try XProjectsFixtures()
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let api = XProjectsFixtureAPI(fixture: fixture)
        let repository = XProjectsRepository(api: api, file: file)

        #expect(try await repository.summary() == nil)
        #expect(try await repository.page(query: XProjectsQuery()) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let summary = try await repository.refresh(force: true)
        #expect(summary.repoCountByAuthorID == ["801": 2, "802": 1, "803": 2])
        let all = try #require(try await repository.page(query: XProjectsQuery()))
        #expect(all.rows.map(\.id) == [101, 102, 103])
        #expect(all.rows.first?.authorHandle == "riverbuild")

        let filter = XProjectsQuery(authorIDs: ["801"], languages: ["JavaScript"])
        let first = try #require(try await repository.page(key: summary.metadata.key, query: filter, limit: 1))
        #expect(first.rows.map(\.id) == [102])
        #expect(first.matchedTotal == 2)
        #expect(first.nextOffset == 1)
        let second = try #require(try await repository.page(key: summary.metadata.key, query: filter, limit: 1, offset: 1))
        #expect(second.rows.map(\.id) == [101])
        #expect(second.rows.first?.postID == "9007199254741017")
        #expect(second.rows.first?.sourceCount == 3)
        #expect(second.nextOffset == nil)
        #expect(try await repository.page(query: XProjectsQuery(authorIDs: ["801"], languages: ["TypeScript"]))?.matchedTotal == 0)
        #expect(try await repository.page(query: XProjectsQuery(search: "WALLPAPER"))?.rows.map(\.id) == [102])
        let pending = try #require(try await repository.page(query: XProjectsQuery(pendingHandle: "missing")))
        #expect(pending.matchedTotal == 0)
        #expect(pending.rows.isEmpty)
        #expect(try await repository.cachedSources(repoID: 101).1 == nil)
        #expect(await api.sourceCalls == 0)
        let sources = try await repository.sources(repoID: 101, key: summary.metadata.key)
        #expect(sources.map(\.authorHandle) == ["riverbuild", "northcode", "devstrand"])

        let reopened = XProjectsRepository(api: api, file: file)
        #expect(try await reopened.cachedSources(repoID: 101).1 == sources)
        #expect(try await reopened.page(query: filter)?.rows.map(\.id) == [102, 101])
        #expect(await api.sourceCalls == 1)
    }

    @Test("两组可独立取消选择，分页使用最新命中的原帖")
    func multiAuthorAndLanguageFilters() async throws {
        let fixture = try XProjectsFixtures()
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let repository = XProjectsRepository(api: XProjectsFixtureAPI(fixture: fixture), file: file)
        let key = try await repository.refresh(force: true).metadata.key
        var filter = XProjectsQuery()
        filter.toggleAuthor("801")
        filter.toggleAuthor("803")
        filter.toggleLanguage("JavaScript")
        filter.toggleLanguage("TypeScript")

        let first = try #require(try await repository.page(key: key, query: filter, limit: 2))
        #expect(first.rows.map(\.id) == [102, 103])
        #expect(first.rows.map(\.authorHandle) == ["northcode", "devstrand"])
        #expect(first.matchedTotal == 3)
        let offset = try #require(first.nextOffset)
        let last = try #require(try await repository.page(key: key, query: filter, limit: 2, offset: offset))
        #expect(last.rows.map(\.id) == [101])
        #expect(last.rows.first?.postID == "9007199254741017")
        #expect(last.rows.first?.sourceCount == 3)
        #expect(last.nextOffset == nil)

        filter.toggleLanguage("JavaScript")
        #expect(filter.authorIDs == ["801", "803"])
        #expect(try await repository.page(key: key, query: filter)?.rows.map(\.id) == [103])
        filter.toggleAuthor("803")
        #expect(try await repository.page(key: key, query: filter)?.matchedTotal == 0)

        filter.toggleAuthor("801")
        #expect(try await repository.page(key: key, query: filter)?.rows.map(\.id) == [103])
        filter.toggleLanguage("TypeScript")
        #expect(!filter.hasFilters)
        #expect(try await repository.page(key: key, query: filter)?.rows.map(\.id) == [101, 102, 103])
    }

    @Test func notModifiedAndFailuresPreserveCacheUntilCompleteReplacement() async throws {
        let fixture = try XProjectsFixtures()
        let api = XProjectsFixtureAPI(fixture: fixture)
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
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

    /// Exercise the production registry, unique write switch and two actual Go client transports.
    @MainActor @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: TagGraphTransportTests.binary.path)))
    func realCLIAndMCPShareTheAppQuery() async throws {
        let fixture = try XProjectsFixtures()
        let api = XProjectsFixtureAPI(fixture: fixture)
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let repository = XProjectsRepository(api: api, file: file)
        let store = XProjectsStore(repository: repository)
        let summary = try await store.refresh(force: true)
        _ = try await repository.sources(repoID: 101, key: summary.metadata.key)
        let database = try InMemoryDatabaseManager()
        let reads = StarcatMCPPublicFacade(database: database, signedInUserID: { nil },
                                           xProjects: StarcatMCPXProjectsOperations(store: store))
        let names: Set<String> = ["starcat.get_x_projects_catalog", "starcat.list_x_projects", "starcat.get_x_project_sources",
                                  "starcat.refresh_x_projects_catalog"]
        let runtime = try await StarcatMCPRuntimeTests.makeRuntime(allowedToolNames: names, allowWrites: false,
                                                                   database: database, publicCapabilities: reads)
        let token = UUID().uuidString
        let server = StarcatMCPLoopbackHTTPServer(port: 0, runtime: runtime) { request in
            request.path == "/mcp" && request.header("Authorization") == "Bearer \(token)" ? nil : .unauthorized
        }
        let port = try await server.startAndWaitUntilReady()
        defer { server.stop(); Task { await runtime.shutdown() } }
        let appRows = try #require(try await repository.page(
            query: XProjectsQuery(authorIDs: ["801"], languages: ["JavaScript"])
        )).rows
        for stdio in [false, true] {
            let catalog = try await TagGraphTransportTests.call("get_x_projects_catalog", [:], stdio: stdio, port: port, token: token)
            let catalogToken = try #require(catalog["data"]?.objectValue?["catalog_token"]?.stringValue)
            var ids: [Int64] = []
            for offset in 0...1 {
                let page = try await TagGraphTransportTests.call("list_x_projects", [
                    "catalog_token": catalogToken, "author_id": "801", "language": "JavaScript", "limit": 1, "offset": offset
                ], stdio: stdio, port: port, token: token)
                #expect(page["network_used"] == .bool(false))
                #expect(page["matched_total"] == .int(2))
                #expect(page["next_offset"] == (offset == 0 ? .int(1) : .null))
                let row = try #require(page["items"]?.arrayValue?.first?.objectValue)
                #expect(row["matched_post_id"] == .string(appRows[offset].postID))
                ids.append(Int64(try #require(row["repo_id"]?.intValue)))
            }
            #expect(ids == appRows.map(\.id))
            let sources = try await TagGraphTransportTests.call("get_x_project_sources", ["repo_id": 101, "catalog_token": catalogToken],
                                                                 stdio: stdio, port: port, token: token)
            #expect(sources["sources"]?.arrayValue?.count == 3)
        }
        _ = await runtime.handle(StarcatMCPRuntimeTests.request(id: 1, method: "initialize", params: StarcatMCPRuntimeTests.initializeParams()))
        _ = await runtime.handle(StarcatMCPRuntimeTests.notification(method: "notifications/initialized"))
        let denied = try await TagGraphPublicReadTests.call("refresh_x_projects_catalog", ["dry_run": false], on: runtime)
        #expect(denied["code"] == .string("WRITE_DISABLED") || denied["error"]?.objectValue?["code"] == .string("WRITE_DISABLED"))
        #expect(await api.catalogCalls == 1)
        #expect(await api.sourceCalls == 1)
    }

    /// A cache miss and a write preview stay local even when the user allows writes.
    @MainActor @Test func publicPreviewAndRevisionPinning() async throws {
        let api = XProjectsFixtureAPI(fixture: try XProjectsFixtures())
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = XProjectsStore(repository: XProjectsRepository(api: api, file: file))
        let database = try InMemoryDatabaseManager()
        let facade = StarcatMCPPublicFacade(database: database, signedInUserID: { nil },
                                           xProjects: StarcatMCPXProjectsOperations(store: store))
        let runtime = try await StarcatMCPRuntimeTests.makeRuntime(allowWrites: true, database: database, publicCapabilities: facade)
        defer { Task { await runtime.shutdown() } }
        _ = await runtime.handle(StarcatMCPRuntimeTests.request(id: 1, method: "initialize", params: StarcatMCPRuntimeTests.initializeParams()))
        _ = await runtime.handle(StarcatMCPRuntimeTests.notification(method: "notifications/initialized"))

        let uncached = try await TagGraphPublicReadTests.call("list_x_projects", [:], on: runtime)
        #expect(uncached["cache_hit"] == .bool(false) && uncached["total"] == .null)
        let preview = try await TagGraphPublicReadTests.call("refresh_x_projects_catalog", [:], on: runtime)
        #expect(preview["dry_run"] == .bool(true) && preview["applied"] == .bool(false))
        #expect(await api.catalogCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        let applied = try await TagGraphPublicReadTests.call("refresh_x_projects_catalog", ["dry_run": false], on: runtime)
        #expect(applied["applied"] == .bool(true))
        let oldToken = try #require(applied["data"]?.objectValue?["catalog_token"]?.stringValue)
        let sources = try await TagGraphPublicReadTests.call("get_x_project_sources", ["repo_id": 101], on: runtime)
        #expect(sources["cache_hit"] == .bool(false) && sources["sources"] == .null)
        #expect(await api.sourceCalls == 0)

        await api.setMode(.empty)
        _ = try await TagGraphPublicReadTests.call("refresh_x_projects_catalog", ["dry_run": false], on: runtime)
        let stale = try await TagGraphPublicReadTests.call("list_x_projects", ["catalog_token": oldToken, "offset": 1], on: runtime)
        #expect(stale["code"] == .string("X_PROJECTS_REVISION_CHANGED"))
        let empty = try await TagGraphPublicReadTests.call("list_x_projects", [:], on: runtime)
        #expect(empty["cache_hit"] == .bool(true) && empty["total"] == .int(0))
        #expect(await api.catalogCalls == 2)
    }

    private func temporaryCache() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-projects-\(UUID())/cache.sqlite")
    }
}

struct XProjectsFixtures: Sendable {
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

actor XProjectsFixtureAPI: XProjectsAPI {
    enum Mode { case sample, notModified, offline, empty }
    let fixture: XProjectsFixtures
    var mode = Mode.sample
    var provider = "fixture"
    var lastETag: String?
    var sourceCalls = 0
    var catalogCalls = 0

    init(fixture: XProjectsFixtures) { self.fixture = fixture }

    func setMode(_ mode: Mode) { self.mode = mode }
    func switchProvider() { provider = "other-fixture" }
    func xProjectsProviderIdentity() -> String { provider }
    func fetchXProjectsCatalog(providerID: String, ifNoneMatch: String?) async throws -> XProjectsHTTPResult<XProjectsCatalog> {
        lastETag = ifNoneMatch
        catalogCalls += 1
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
