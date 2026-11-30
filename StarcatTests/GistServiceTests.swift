//
//  Gist 账号缓存、写入回读、公共权限与编辑工作区的本地验收夹具。
//

import AppKit
import Foundation
import GRDB
import MCP
import Testing
import os
@testable import Starcat

/// 独立 HTTP 状态和数据库。所有响应使用测试专用 ID 和正文，不访问真实 GitHub。
@MainActor
@Suite("Gist 本地闭环 fixture")
struct GistServiceTests {
    nonisolated private static let firstID = "abc001"
    nonisolated private static let otherID = "abc002"

    @Test("整页完成才剔除缺席成员，搜索只命中本地资料")
    func refreshAndSearch() async throws {
        let scenario = OSAllocatedUnfairLock(initialState: 0)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let first = Self.document(id: Self.firstID, description: "Café")
        let other = Self.document(id: Self.otherID, owner: 7, isPublic: true)
        let api = GistFixtureProtocol.api { request in
            requests.withLock { $0 += 1 }
            switch request.url?.path {
            case "/user": return Self.user()
            case "/gists":
                let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "page" }?.value
                if page == "1" {
                    return (200, ["Link": #"<https://api.github.com/gists?page=2>; rel="next""#], try Self.encode([first]))
                }
                if scenario.withLock({ $0 }) == 0 { return (200, [:], try Self.encode([other])) }
                if scenario.withLock({ $0 }) == 1 { return (503, [:], Data()) }
                return (200, [:], try Self.encode([GistDocument]()))
            case "/gists/\(Self.firstID)":
                return (200, [:], try Self.encode(first))
            default: return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        let before = try await service.cachedPage(.mine)
        #expect(before.total == nil && before.items.isEmpty && !before.isComplete)
        #expect(requests.withLock { $0 } == 0)
        try await service.refresh(.mine)
        let page = try await service.cachedPage(.mine, limit: 1)
        #expect(page.total == 2 && page.items.count == 1 && page.hasMore && page.refreshedAt != nil)
        let id = try GistID(Self.firstID)
        let detail = try await service.detail(id)
        #expect(try await service.file("demo.swift", in: detail) == " fixture\n")
        let count = requests.withLock { $0 }
        #expect(try await service.cachedPage(.mine, query: "CAFE").items.map(\.id) == [Self.firstID])
        #expect(try await service.cachedPage(.mine, query: "fixture").items.map(\.id) == [Self.firstID])
        #expect(requests.withLock { $0 } == count)

        scenario.withLock { $0 = 1 }
        await #expect(throws: GistError.network) { try await service.refresh(.mine) }
        let partial = try await service.cachedPage(.mine)
        #expect(partial.total == nil && partial.refreshedAt != nil && partial.items.count == 2)
        let noMatch = try await service.cachedPage(.mine, query: "missing fixture", publicOnly: true)
        #expect(noMatch.cacheHit && noMatch.items.isEmpty && noMatch.total == nil)
        scenario.withLock { $0 = 2 }
        try await service.refresh(.mine)
        let complete = try await service.cachedPage(.mine)
        #expect(complete.total == 1 && complete.items.map(\.id) == [Self.firstID])
        #expect(try await service.cachedFile("demo.swift", in: detail) == " fixture\n")
    }

    @Test("侧栏数量读取本地成员，空库和未完成同步都给出整数")
    func cachedCountReadsMemberships() async throws {
        let db = try InMemoryDatabaseManager(userId: 7)
        let api = GistFixtureProtocol.api { _ in (404, [:], Data()) }
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        #expect(try await service.cachedCount(.mine) == 0)

        let cache = GistCache(writer: db.writer)
        try await cache.acceptPage(
            [Self.document(id: Self.firstID), Self.document(id: Self.otherID)],
            collection: .mine, syncID: UUID()
        )
        #expect(try await service.cachedCount(.mine) == 2)
        let page = try await service.cachedPage(.mine)
        #expect(page.total == nil && page.items.count == 2)

        let signedOut = GistService(database: db, api: api) { nil }
        await #expect(throws: GistError.notSignedIn) { try await signedOut.cachedCount(.mine) }
    }

    @Test("中栏从缓存分批读取卡片，换查询后从首批开始", arguments: GistCollection.allCases, [36, 56])
    func middleListPagination(collection: GistCollection, count: Int) async throws {
        let db = try InMemoryDatabaseManager(userId: 7)
        let cache = GistCache(writer: db.writer)
        let ids = (0..<count).map { String(1000 + $0) }
        let syncID = UUID()
        try await cache.acceptPage(ids.map { Self.document(id: $0) }, collection: collection, syncID: syncID)
        try await cache.finishRefresh(collection, syncID: syncID)
        let api = GistFixtureProtocol.api { _ in
            Issue.record("中栏读取完整缓存时发出了网络请求")
            throw URLError(.notConnectedToInternet)
        }
        let workspace = GistWorkspace(service: GistService(database: db, api: api) { GistAPITests.credential })
        workspace.switchCollection(collection)
        let key = workspace.listKey
        let pageSize = ListPaginationPolicy.repoCardPageSize

        await workspace.loadList(key, autoSelect: false)
        #expect(workspace.total == count)
        #expect(workspace.rows.count == pageSize)
        #expect(workspace.hasMore)

        await workspace.append(key)
        let nextCount = min(count, 2 * pageSize)
        #expect(workspace.rows.map(\.id) == Array(ids.prefix(nextCount)))
        #expect(workspace.hasMore == (nextCount < count))
        await workspace.loadList(key, autoSelect: false)
        #expect(workspace.rows.count == nextCount)
        await workspace.append(key)
        #expect(workspace.rows.map(\.id) == ids)
        #expect(!workspace.hasMore)

        workspace.query = "demo.swift"
        await workspace.loadList(workspace.listKey, autoSelect: false)
        #expect(workspace.total == count)
        #expect(workspace.rows.map(\.id) == Array(ids.prefix(pageSize)))
    }

    @Test("A→B→A 的独立磁盘库，晚到详情不可越过切号屏障")
    func accountBoundary() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let db = try DatabaseManager(userId: 7, basePathOverride: base)
        let submitted = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let first = Self.document(id: Self.firstID)
        let other = Self.document(id: Self.otherID)
        let api = GistFixtureProtocol.api { request in
            switch request.url?.path {
            case "/user": return Self.user()
            case "/gists": return (200, [:], try Self.encode([first]))
            case "/gists/\(Self.otherID)":
                submitted.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 3)
                return (200, [:], try Self.encode(other))
            default: return (404, [:], Data())
            }
        }
        let credential = OSAllocatedUnfairLock(initialState: GistAPITests.credential)
        let service = GistService(database: db, api: api) { credential.withLock { $0 } }
        try await service.refresh(.mine)
        let oldID = try GistID(Self.otherID)
        let oldRequest = Task { try await service.detail(oldID) }
        try await Self.waitUntil { submitted.withLock { $0 } }
        let barrier = Task { await service.prepareForAccountChange() }
        try await Self.waitUntil { service.isChangingAccount }
        release.signal()
        await barrier.value
        switch await oldRequest.result {
        case .success: Issue.record("旧账号详情越过了切号屏障")
        case .failure(let error): #expect(error is CancellationError || error as? GistError == .accountChanged)
        }
        try await db.reopen(userId: 8)
        credential.withLock { $0 = GistCredential(accountID: 8, token: "fixture-account-b") }
        service.finishAccountChange(succeeded: true)
        #expect(try await service.cachedPage(.mine).items.isEmpty)
        #expect(try await service.cachedDetail(oldID) == nil)

        await service.prepareForAccountChange()
        try await db.reopen(userId: 7)
        credential.withLock { $0 = GistAPITests.credential }
        service.finishAccountChange(succeeded: true)
        #expect(try await service.cachedPage(.mine).items.map(\.id) == [Self.firstID])
        #expect(try await service.cachedDetail(oldID) == nil)
    }

    @Test("加载完整正文只更新搜索索引，保留中栏集合和选中项")
    func fileLoadRetainsList() async throws {
        let document = Self.document(id: Self.firstID, fileTruncated: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GistWorkspaceRawFixture.self]
        let session = URLSession(configuration: configuration)
        let api = GistAPI(
            client: GitHubAPIClient(baseURL: try #require(URL(string: "https://workspace.fixture")), session: session),
            rawSession: session
        )
        let db = try InMemoryDatabaseManager(userId: 7)
        let workspace = GistWorkspace(service: GistService(database: db, api: api) { GistAPITests.credential })
        await workspace.activate(credentialRevision: 0)
        await workspace.loadList(workspace.listKey, autoSelect: true)
        await workspace.loadDetail(workspace.detailKey)
        let listKey = workspace.listKey
        await workspace.loadList(listKey, autoSelect: false)
        #expect(workspace.rows.map(\.id) == [Self.firstID, Self.otherID])
        await workspace.loadFile(workspace.fileKey, fetch: true)
        #expect(workspace.fileText == "fixture raw\n")
        #expect(workspace.listKey == listKey && workspace.matchesList)
        #expect(workspace.loadedFirstPage && workspace.rows.map(\.id) == [Self.firstID, Self.otherID])
        #expect(workspace.selectedID == Self.firstID)
        let detailKey = workspace.detailKey
        workspace.selectListItem(Self.firstID)
        #expect(workspace.detailKey == detailKey && workspace.fileText == "fixture raw\n")
        #expect(workspace.canEdit(document))
        #expect(!workspace.canEdit(Self.document(id: Self.firstID, truncated: true)))
        workspace.query = "fixture raw"
        await workspace.loadList(workspace.listKey, autoSelect: false)
        #expect(workspace.rows.map(\.id) == [Self.firstID])
    }

    @Test("Hero 随列表选择立即交接，详情和搜索各自更新")
    func heroUsesSelectionBeforeDetail() async throws {
        let first = Self.document(id: Self.firstID, description: "first")
        let other = Self.document(id: Self.otherID, description: "other")
        let updated = Self.document(id: Self.firstID, description: "updated", version: "second")
        let api = GistFixtureProtocol.api { request in
            switch request.url?.path {
            case "/user": return Self.user()
            case "/gists/\(Self.firstID)": return (200, [:], try Self.encode(updated))
            default: return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        try await GistCache(writer: db.writer).acceptPage([first, other], collection: .mine, syncID: UUID())
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        let workspace = GistWorkspace(service: service)

        await workspace.loadList(workspace.listKey, autoSelect: true)
        #expect(workspace.heroDocument == first.metadata && workspace.fileKey.document == nil)
        workspace.selectListItem(other.id)
        #expect(workspace.heroDocument == other.metadata && workspace.fileKey.document == nil)
        let otherKey = workspace.detailKey
        workspace.selectListItem(first.id)
        await workspace.loadDetail(otherKey)
        #expect(workspace.heroDocument == first.metadata && workspace.fileKey.document == nil)

        workspace.query = "no matching gist"
        await workspace.loadList(workspace.listKey, autoSelect: true)
        #expect(workspace.rows.isEmpty && workspace.heroDocument == first.metadata)
        await workspace.loadDetail(workspace.detailKey)
        #expect(workspace.heroDocument == updated.metadata)

        await service.prepareForAccountChange()
        #expect(workspace.heroDocument == nil)
    }

    @Test("显式刷新保留加载失败时的右栏，详情确认新版本后换正文")
    func refreshSelectedDetail() async throws {
        let old = Self.document(id: Self.firstID)
        let new = Self.document(id: Self.firstID, description: "remote edit", version: "second", text: "new fixture\n")
        let stage = OSAllocatedUnfairLock(initialState: 0)
        let api = GistFixtureProtocol.api { request in
            let state = stage.withLock { $0 }
            switch request.url?.path {
            case "/user": return Self.user()
            case "/gists": return (200, [:], try Self.encode([state == 0 ? old : new]))
            case "/gists/\(Self.firstID)":
                if state == 1 { return (503, [:], Data()) }
                return (200, [:], try Self.encode(state == 0 ? old : new))
            default: return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let workspace = GistWorkspace(service: GistService(database: db, api: api) { GistAPITests.credential })
        await workspace.activate(credentialRevision: 0)
        await workspace.loadList(workspace.listKey, autoSelect: true)
        await workspace.loadDetail(workspace.detailKey)
        await workspace.loadFile(workspace.fileKey)
        let previous = workspace.detailKey
        #expect(workspace.fileText == " fixture\n")

        stage.withLock { $0 = 1 }
        await workspace.refresh()
        #expect(workspace.detailKey != previous)
        await workspace.loadFile(workspace.fileKey)
        await workspace.loadDetail(workspace.detailKey)
        #expect(workspace.detailError == .network)
        #expect(workspace.fileText == " fixture\n" && workspace.resolvedFile == workspace.fileKey)

        stage.withLock { $0 = 2 }
        await workspace.refresh()
        let revalidated = workspace.detailKey
        await workspace.loadDetail(revalidated)
        await workspace.loadFile(workspace.fileKey)
        #expect(workspace.detailKey == revalidated && workspace.selectedID == Self.firstID)
        #expect(workspace.detailError == nil && workspace.document?.version == "second")
        #expect(workspace.fileText == "new fixture\n")
    }

    @Test("删除后采用请求前的相邻项，列表先重载也保留选择")
    func deleteKeepsNeighbour() async throws {
        let first = Self.document(id: Self.firstID)
        let other = Self.document(id: Self.otherID)
        let pending = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let api = GistFixtureProtocol.api { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/user"): return Self.user()
            case ("GET", "/gists"): return (200, [:], try Self.encode([first, other]))
            case ("GET", "/gists/\(Self.firstID)"): return (200, [:], try Self.encode(first))
            case ("DELETE", "/gists/\(Self.firstID)"):
                pending.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 3)
                return (204, [:], Data())
            default: return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let workspace = GistWorkspace(service: GistService(database: db, api: api) { GistAPITests.credential })
        await workspace.activate(credentialRevision: 0)
        await workspace.loadList(workspace.listKey, autoSelect: true)
        #expect(workspace.selectedID == Self.firstID)
        let deletion = Task { await workspace.delete(first) }
        try await Self.waitUntil { pending.withLock { $0 } }

        // 模拟列表已读到缓存里的删除结果，早于删除调用方恢复执行。
        try await GistCache(writer: db.writer).delete(try GistID(Self.firstID))
        await workspace.loadList(workspace.listKey, autoSelect: false)
        #expect(workspace.rows.map(\.id) == [Self.otherID])
        release.signal()
        await deletion.value
        #expect(workspace.selectedID == Self.otherID)
    }

    @Test("Secret 创建、原名差量、描述更新、缓存换版、删除和他人 Star")
    func mutations() async throws {
        let created = Self.document(id: Self.firstID, description: "new item", names: ["demo.swift", "drop.txt"])
        let updated = Self.document(id: Self.firstID, description: "modified", names: ["renamed.swift", "extra.txt"], version: "second")
        let other = Self.document(id: Self.otherID, owner: 19, isPublic: true)
        let publicDocument = Self.document(id: "abc003", isPublic: true)
        let state = OSAllocatedUnfairLock(initialState: FixtureState())
        let api = GistFixtureProtocol.api { request in
            let path = request.url?.path ?? ""
            switch (request.httpMethod, path) {
            case ("GET", "/user"): return Self.user()
            case ("POST", "/gists"):
                let body = try Self.body(request)
                let publicValue = try #require(body["public"] as? Bool)
                #expect((body["files"] as? [String: Any])?.count == (publicValue ? 1 : 2))
                return (201, [:], try Self.encode(publicValue ? publicDocument : created))
            case ("GET", "/gists/\(Self.firstID)"):
                return try state.withLock { state in
                    state.deleted ? (404, [:], Data()) : (200, [:], try Self.encode(state.patched ? updated : created))
                }
            case ("PATCH", "/gists/\(Self.firstID)"):
                let body = try Self.body(request)
                let files = try #require(body["files"] as? [String: Any])
                #expect(body["public"] == nil)
                #expect(body["description"] as? String == "modified")
                #expect((files["demo.swift"] as? [String: String])?["filename"] == "renamed.swift")
                #expect(files["drop.txt"] is NSNull)
                #expect((files["extra.txt"] as? [String: String])?["content"] == "extra")
                state.withLock { $0.patched = true }
                return (200, [:], try Self.encode(updated))
            case ("DELETE", "/gists/\(Self.firstID)"):
                state.withLock { $0.deleted = true }
                return (204, [:], Data())
            case ("GET", "/gists/\(Self.otherID)"):
                return (200, [:], try Self.encode(other))
            case ("GET", "/gists/\(Self.otherID)/star"):
                return (state.withLock { $0.starred } ? 204 : 404, [:], Data())
            case ("PUT", "/gists/\(Self.otherID)/star"):
                state.withLock { $0.starred = true }
                return (204, [:], Data())
            case ("DELETE", "/gists/\(Self.otherID)/star"):
                state.withLock { $0.starred = false }
                return (204, [:], Data())
            default:
                Issue.record("不应发出该 fixture 请求")
                return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        let settings = AppSettings(defaults: try #require(UserDefaults(suiteName: "test.gist.mutations.\(UUID())")))
        let tools = StarcatMCPGistOperations(service: service, settings: settings, tasks: StarcatMCPTaskStore())
        settings.mcpAllowWrites = true
        let create = try Self.spec("create_gist")
        let createdValue = try await tools.call(create, arguments: [
            "description": .string("new item"),
            "files": .array([.object(["name": .string("demo.swift"), "content": .string(" fixture\n")]),
                             .object(["name": .string("drop.txt"), "content": .string("drop")])])
        ])
        #expect(createdValue.objectValue?["public"]?.boolValue == false)
        let id = try GistID(Self.firstID)
        let cached = try await service.cachedDetail(id)
        let createdResult = try #require(cached?.document)
        #expect(createdResult.id == Self.firstID && !createdResult.public)
        #expect(try await service.cachedPage(.mine).items.map(\.id) == [Self.firstID])
        let firstRevision = try #require(createdResult.editRevision)
        let updateValue = try await tools.call(Self.spec("update_gist"), arguments: [
            "gist_id": .string(Self.firstID), "revision": .string(firstRevision), "description": .string("modified"),
            "files": .array([
                .object(["action": .string("change"), "original_name": .string("demo.swift"),
                         "name": .string("renamed.swift"), "content": .string("changed")]),
                .object(["action": .string("remove"), "original_name": .string("drop.txt")]),
                .object(["action": .string("add"), "name": .string("extra.txt"), "content": .string("extra")])
            ])
        ])
        #expect(updateValue.objectValue?["updated"]?.boolValue == true)
        #expect(try await service.cachedDetail(id)?.document.fileNames == ["extra.txt", "renamed.swift"])
        #expect(try await service.cachedDetail(id)?.document.description == "modified")
        await #expect(throws: GistError.conflict) { _ = try await service.cachedFile("demo.swift", in: createdResult) }
        await #expect(throws: GistError.conflict) {
            _ = try await service.update(id, version: firstRevision, description: "stale", edits: [])
        }
        let deletedValue = try await tools.call(Self.spec("delete_gist"), arguments: ["gist_id": .string(Self.firstID)])
        #expect(deletedValue.objectValue?["deleted"]?.boolValue == true)
        #expect(try await service.cachedPage(.mine).items.isEmpty)
        #expect(try await service.cachedDetail(id) == nil)
        let otherID = try GistID(Self.otherID)
        await #expect(throws: GistError.notOwner) { try await service.delete(otherID) }
        let setStar = try Self.spec("set_gist_star")
        let starred = try await tools.call(setStar, arguments: ["gist_id": .string(Self.otherID), "starred": .bool(true)])
        #expect(starred.objectValue?["starred"]?.boolValue == true)
        let readStar = try await tools.call(Self.spec("get_gist_star"), arguments: ["gist_id": .string(Self.otherID)])
        #expect(readStar.objectValue?["starred"]?.boolValue == true)
        #expect(try await service.cachedPage(.starred).items.map(\.id) == [Self.otherID])
        let unstarred = try await tools.call(setStar, arguments: ["gist_id": .string(Self.otherID), "starred": .bool(false)])
        #expect(unstarred.objectValue?["starred"]?.boolValue == false)
        #expect(try await service.cachedPage(.starred).items.isEmpty)
        #expect(try await service.cachedDetail(otherID)?.document.id == Self.otherID)
        let publicValue = try await tools.call(create, arguments: [
            "public": .bool(true), "files": .array([.object(["name": .string("demo.swift"), "content": .string(" fixture\n")])])
        ])
        #expect(publicValue.objectValue?["public"]?.boolValue == true)
        #expect(try await service.cachedPage(.mine, publicOnly: true).items.map(\.id) == [publicDocument.id])
    }

    @Test("并行写入被拦截，PATCH 超时只回读一次且保留实际远端快照", arguments: [true, false])
    func uncertainPatch(remoteApplied: Bool) async throws {
        let original = Self.document(id: Self.firstID)
        let updated = Self.document(id: Self.firstID, description: "remote change", version: "second")
        let patchCalls = OSAllocatedUnfairLock(initialState: 0)
        let detailCalls = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let api = GistFixtureProtocol.api { request in
            switch request.httpMethod {
            case "GET" where request.url?.path == "/user":
                return Self.user()
            case "GET":
                detailCalls.withLock { $0 += 1 }
                let changed = patchCalls.withLock { $0 } > 0 && remoteApplied
                return (200, [:], try Self.encode(changed ? updated : original))
            case "PATCH":
                patchCalls.withLock { $0 += 1 }
                _ = release.wait(timeout: .now() + 3)
                throw URLError(.timedOut)
            default:
                Issue.record("不应发出并发 DELETE")
                return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        let id = try GistID(Self.firstID)
        let version = try #require(original.editRevision)
        let patch = Task { try await service.update(id, version: version, description: "remote change", edits: []) }
        try await Self.waitUntil { patchCalls.withLock { $0 } > 0 }
        await #expect(throws: GistError.busy) { try await service.delete(id) }
        release.signal()
        if remoteApplied {
            #expect(try await patch.value == updated.metadata)
        } else {
            await #expect(throws: GistError.uncertainChange) { _ = try await patch.value }
        }
        #expect(patchCalls.withLock { $0 } == 1)
        #expect(detailCalls.withLock { $0 } == 2)
        #expect(try await service.cachedDetail(id)?.document == (remoteApplied ? updated : original).metadata)
    }

    @Test("创建超时不重发，公共列表无 Secret，公共写入用统一开关")
    func publicContract() async throws {
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let posts = OSAllocatedUnfairLock(initialState: 0)
        let secret = Self.document(id: Self.firstID, description: "private fixture")
        let visible = Self.document(id: Self.otherID, isPublic: true, description: "public fixture")
        let api = GistFixtureProtocol.api { request in
            requests.withLock { $0 += 1 }
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/user"): return Self.user()
            case ("GET", "/gists"): return (200, [:], try Self.encode([secret, visible]))
            case ("POST", "/gists"):
                posts.withLock { $0 += 1 }
                throw URLError(.timedOut)
            case ("GET", "/gists/\(Self.firstID)"):
                return (200, [:], try Self.encode(secret))
            default:
                return (404, [:], Data())
            }
        }
        let db = try InMemoryDatabaseManager(userId: 7)
        let service = GistService(database: db, api: api) { GistAPITests.credential }
        let settings = AppSettings(defaults: try #require(UserDefaults(suiteName: "test.gist.public.\(UUID())")))
        let tasks = StarcatMCPTaskStore()
        let tools = StarcatMCPGistOperations(service: service, settings: settings, tasks: tasks)
        let refresh = try Self.spec("refresh_gists")
        do {
            _ = try await tools.call(refresh, arguments: ["collection": .string("mine")])
            Issue.record("写关闭仍开始刷新")
        } catch let error as StarcatPublicCapabilityError {
            #expect(error.code == "WRITE_DISABLED")
        }
        let list = try Self.spec("list_gists")
        let missing = try await tools.call(list, arguments: [:])
        #expect(missing.objectValue?["cache_hit"]?.boolValue == false)
        #expect(requests.withLock { $0 } == 0)

        settings.mcpAllowWrites = true
        let refreshTask = try await tools.call(refresh, arguments: ["collection": .string("mine")])
        let taskID = try #require(refreshTask.objectValue?["task_id"]?.stringValue)
        try await Self.waitUntil { !tasks.isActive(id: taskID) }
        #expect(try tasks.status(id: taskID).objectValue?["state"]?.stringValue == "succeeded")
        let count = requests.withLock { $0 }
        let page = try await tools.call(list, arguments: ["query": .string("fixture")])
        let rows = try #require(page.objectValue?["items"]?.arrayValue)
        #expect(rows.count == 1 && rows.first?.objectValue?["id"]?.stringValue == Self.otherID)
        #expect(rows.first?.objectValue?["description"] == nil)
        #expect(requests.withLock { $0 } == count)

        let detail = try Self.spec("get_gist")
        let explicit = try await tools.call(detail, arguments: ["gist_id": .string(Self.firstID), "file": .string("demo.swift")])
        #expect(explicit.objectValue?["file"]?.objectValue?["content"]?.stringValue == " fixture\n")
        await #expect(throws: GistError.uncertainCreate) {
            _ = try await service.create(description: "", isPublic: false, files: [.init(name: "demo.swift", content: "demo")])
        }
        #expect(posts.withLock { $0 } == 1)
        #expect(try await service.cachedPage(.mine).items.count == 2)
    }

    @Test("创建信息传入编辑工作区，校验文件名后才修改草稿")
    func editorDraft() async throws {
        let db = try InMemoryDatabaseManager(userId: 7)
        let api = GistFixtureProtocol.api { _ in (404, [:], Data()) }
        let workspace = GistWorkspace(service: GistService(database: db, api: api) { GistAPITests.credential })
        let details = GistCreationDetails(description: "Draft", fileName: "Demo.swift")
        let editor = GistEditorSession(source: .new(details), workspace: workspace)
        let first = editor.selection
        #expect(!editor.isPublic && editor.hasChanges)
        #expect(editor.description == "Draft" && editor.selectedFile?.name == "Demo.swift")
        #expect(GistEditorSession(source: .new(.init(fileName: "demo.json", isPublic: true)),
                                  workspace: workspace).isPublic)

        editor.editText(first, text: " original\n")
        #expect(throws: GistError.invalidName) { try editor.addFile(named: "folder/demo.swift") }
        #expect(throws: GistError.duplicateName) { try editor.addFile(named: "demo.swift") }
        #expect(editor.files.count == 1 && editor.selection == first)

        try editor.addFile(named: "config.conf")
        let second = editor.selection
        #expect(throws: GistError.duplicateName) { try editor.rename(second, to: "demo.swift") }
        #expect(editor.selectedFile?.name == "config.conf")
        try editor.rename(second, to: "config.json")
        #expect(editor.selection == second && editor.selectedFile?.name == "config.json")
        editor.removeSelected()
        #expect(editor.selection == first && editor.files.first?.text == " original\n")
        editor.requestClose()
        #expect(editor.isConfirmingDiscard)
    }

    @Test("后缀优先着色，只有合法 JSON 才能识别为无后缀备份")
    func fileSyntaxAndJSONValidation() {
        #expect(GistFileSyntax.resolve(fileName: "Demo.JAVA", language: "Swift", text: "") == .java)
        #expect(GistFileSyntax.resolve(fileName: "max.lua", language: nil, text: "") == .lua)
        #expect(GistFileSyntax.resolve(fileName: "surge.conf", language: nil, text: "") == .configuration)

        let compact = #"{"z":9007199254740993,"a":"中文 \u0041 \"quote\"","list":[{},[],true,1.20e+03],"z":-0}"#
        #expect(GistFileSyntax.resolve(fileName: "Sub-Store", language: nil, text: compact) == .json)
        #expect(GistFileSyntax.resolve(fileName: "Sub-Store", language: nil, text: #"["comma before } ,}"]"#) == .json)
        #expect(GistFileSyntax.resolve(fileName: "notes.txt", language: nil, text: compact) == nil)
        #expect(GistFileSyntax.resolve(fileName: "Sub-Store", language: nil, text: #"{"a":1,}"#) == nil)
        #expect(GistFileSyntax.resolve(fileName: "Sub-Store", language: nil, text: "[1, \n]") == nil)
        #expect(GistFileSyntax.resolve(fileName: "Sub-Store", language: nil, text: "{not JSON}") == nil)
    }

    @Test("Java、Lua 和配置文件在 AppKit 存储中实际着色")
    func codeHighlighting() throws {
        let examples = [
            ("Demo.java", "public record Demo() {}", "record"),
            ("demo.lua", "local count = 42", "local"),
            ("surge.conf", "[General]\nloglevel = notify", "[General]")
        ]
        for (name, text, token) in examples {
            let syntax = try #require(GistFileSyntax.resolve(fileName: name, language: nil, text: text))
            let storage = NSTextStorage(string: text)
            syntax.apply(to: storage)
            let tokenRange = (text as NSString).range(of: token)
            #expect((storage.attribute(.foregroundColor, at: tokenRange.location, effectiveRange: nil) as? NSColor) == .systemPurple)
            #expect(storage.string == text)
        }
    }

    @Test("v29 现有记录原位迁移，Gist 表只由 v30 创建")
    func migration() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        DatabaseMigrations.registerAll(into: &migrator)
        try migrator.migrate(queue, upTo: "v28-release-1.9.7")
        var developmentMigrator = DatabaseMigrator()
        DatabaseMigrations.registerRelease198DevelopmentMigrationsForTesting(into: &developmentMigrator)
        try developmentMigrator.migrate(queue, upTo: "v29-repository-path-reuse")
        try queue.write { database in
            #expect(try !database.tableExists("gist_documents"))
            try database.execute(sql: """
                INSERT INTO tags(id, name, color, created_at, updated_at)
                VALUES ('fixture-id', 'fixture', '#112233', '2026-11-27', '2026-11-27')
                """)
        }
        try migrator.migrate(queue)
        try queue.read { database in
            let hasGists = try database.tableExists("gist_documents")
            let tag = try String.fetchOne(database, sql: "SELECT name FROM tags")
            #expect(hasGists)
            #expect(tag == "fixture")
        }
    }

    private struct FixtureState: Sendable {
        var patched = false
        var deleted = false
        var starred = false
    }

    /// Fixture 状态可以从 URLProtocol 的非主线程同步读取。
    nonisolated private static func document(
        id: String, owner: Int64 = 7, isPublic: Bool = false, description: String = "test data",
        names: [String] = ["demo.swift"], version: String = "first", truncated: Bool = false,
        fileTruncated: Bool = false, text: String = " fixture\n"
    ) -> GistDocument {
        GistDocument(id: id, description: description, public: isPublic,
                     owner: .init(id: owner, login: "fixture"), updatedAt: "2026-11-27T02:00:00Z",
                     truncated: truncated, files: Dictionary(uniqueKeysWithValues: names.map { name in
                        if fileTruncated {
                            let url = "https://gist.githubusercontent.com/fixture/\(id)/raw/revision/\(name)"
                            return (name, GistFile(type: "text/plain", language: "Swift", rawUrl: url, size: 12,
                                                   truncated: true, content: "fixture", encoding: nil))
                        }
                        let content = name == "extra.txt" ? "extra" : text
                        return (name, GistFile(type: "text/plain", language: "Swift", rawUrl: nil, size: content.utf8.count,
                                               truncated: false, content: content, encoding: nil))
                     }), history: [.init(version: version)])
    }

    nonisolated private static func user() -> (Int, [String: String], Data) {
        (200, ["X-OAuth-Scopes": "user,public_repo,gist"], Data(#"{"id":7}"#.utf8))
    }

    nonisolated private static func encode(_ payload: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(payload)
    }

    nonisolated private static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func spec(_ name: String) throws -> StarcatMCPPublicSpec {
        try #require(StarcatMCPPublicCatalog.gistSpecs.first { $0.name == name })
    }

    static func waitUntil(_ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while !predicate() && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate())
    }

    /// 正文请求必须保留 GitHub 可信主机名；在本 session 注入完整响应，禁止真实网络访问。
    private final class GistWorkspaceRawFixture: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            do {
                let url = try #require(request.url)
                let gistID = GistServiceTests.firstID
                let document = GistServiceTests.document(id: gistID, fileTruncated: true)
                let status: Int
                let headers: [String: String]
                let data: Data
                switch url.path {
                case "/user":
                    (status, headers, data) = GistServiceTests.user()
                case "/gists":
                    let other = GistServiceTests.document(id: GistServiceTests.otherID, isPublic: true)
                    (status, headers, data) = (200, [:], try GistServiceTests.encode([document, other]))
                case "/gists/\(gistID)":
                    (status, headers, data) = (200, [:], try GistServiceTests.encode(document))
                case "/fixture/\(gistID)/raw/revision/demo.swift":
                    #expect(url.host == "gist.githubusercontent.com")
                    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                    (status, headers, data) = (200, [:], Data("fixture raw\n".utf8))
                default:
                    (status, headers, data) = (404, [:], Data())
                }
                let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }
}
