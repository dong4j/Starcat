//
//  WeeklyBulkRepositoryTests.swift
//  StarcatTests
//
//  R-06.4 客户端 bulk 缓存仓库行为级单测。
//
//  覆盖：
//  - cachedBulk 空表 → 返回 nil
//  - cachedTotal 只读 meta → 返回 total，不展开 repos/languages
//  - fetchBulk 网络成功 → 写入 DB，cachedBulk 后续命中（含 languages / meta）
//  - fetchBulk 整批替换：第二次拉到不同数据，旧行被全部清掉
//  - 网络失败 + 缓存非空 → fallback 返回缓存（不抛错）
//  - 网络失败 + 缓存空 → 抛原网络错误
//  - lastRefreshedAt 写入后返回接近当前时间的时间戳
//  - clearCache：清空三张表
//
//  设计：与 `TrendingRepositoryPersistenceTests` 同款 mock URLSession + 内存 DB。
//

import Testing
import Foundation
import GRDB
import Observation
@testable import Starcat

// MARK: - Fixture helpers

private func bulkHTTPResponse(
    _ statusCode: Int,
    _ url: URL,
    _ headers: [String: String] = [:]
) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
    )!
}

/// 构造 weekly bulk envelope wire fixture body。
///
/// 入参 repos: `(fullName, language, stars, latestEventAt)`。
/// languages 直接拍平传 `[(key, label, count)]`。
private func bulkFixtureBody(
    repos: [(String, String?, Int, String)],
    languages: [(String, String, Int)] = [],
    generatedAt: String? = "2026-06-15T12:00:00Z",
    total: Int? = nil,
    sourcesByFullName: [String: [String]] = [:],
    archivedFullNames: Set<String> = [],
    forkFullNames: Set<String> = [],
    pushedAtByFullName: [String: String] = [:],
    pinPositionsByFullName: [String: Int] = [:],
    licensesByFullName: [String: String] = [:]
) -> Data {
    // Wire payload 是**扁平**对象：card 字段（gh_repo_id / full_name / owner / ...）
    // 与 feed 字段（is_available / source_types / weekly / ...）同级，由
    // `WeeklyFeedRepoDTO.decodeCard(from:)` 显式从扁平容器解 card 字段。
    let repoDicts: [[String: Any]] = repos.enumerated().map { idx, tuple in
        let parts = tuple.0.split(separator: "/", maxSplits: 1)
        let owner = parts.count > 0 ? String(parts[0]) : ""
        let name = parts.count > 1 ? String(parts[1]) : tuple.0
        var dict: [String: Any] = [
            "gh_repo_id": Int64(2000 + idx),
            "full_name": tuple.0,
            "owner": owner,
            "repo": name,
            "stars": tuple.2,
            "forks": tuple.2 / 10,
            "watchers": tuple.2,
            "subscribers": 0,
            "topics": [],
            "is_archived": archivedFullNames.contains(tuple.0),
            "is_fork": forkFullNames.contains(tuple.0),
            "is_private": false,
            "open_issues": 0,
            "name": name,
            "is_available": true,
            "source_types": sourcesByFullName[tuple.0] ?? ["weekly"],
            "first_event_at": tuple.3,
            "latest_event_at": tuple.3,
            "source_entries": [[
                "source_code": (sourcesByFullName[tuple.0] ?? ["weekly"])[0],
                "occurred_at": tuple.3,
                "source_url": "https://example.com/source/\(idx)",
                "title": "Source \(idx)"
            ]],
            "weekly": [
                "issue_number": 100 + idx,
                "issue_url": "https://example.com/issue/\(100 + idx)"
            ]
        ]
        if let license = licensesByFullName[tuple.0] {
            dict["license_spdx"] = license
        }
        if let lang = tuple.1 {
            dict["language"] = lang
        }
        if let pushedAt = pushedAtByFullName[tuple.0] {
            dict["pushed_at"] = pushedAt
        }
        if let position = pinPositionsByFullName[tuple.0] {
            dict["is_pinned"] = true
            dict["pin_position"] = position
        }
        return dict
    }
    let langDicts: [[String: Any]] = languages.map { tuple in
        [
            "key": tuple.0,
            "label": tuple.1,
            "count": tuple.2
        ]
    }
    var meta: [String: Any] = [
        "total": total ?? repos.count
    ]
    if let generatedAt {
        meta["generated_at"] = generatedAt
    }
    let envelope: [String: Any] = [
        "schema_version": 2,
        "data": [
            "sources": [
                ["code": "weekly", "display_name_zh": "阮一峰周刊", "display_name_en": "Weekly", "icon_key": "ruanyf", "sort_order": 10, "count": repos.count],
                ["code": "hellogithub", "display_name_zh": "HelloGitHub", "display_name_en": "HelloGitHub", "icon_key": "hellogithub", "sort_order": 40, "count": 0],
                ["code": "ai_intelligence", "display_name_zh": "AI 情报", "display_name_en": "AI Intelligence", "icon_key": "ai-intelligence", "sort_order": 50, "count": 0]
            ],
            "repos": repoDicts,
            "languages": langDicts
        ],
        "meta": meta
    ]
    return try! JSONSerialization.data(withJSONObject: envelope, options: [])
}

private func isoDaysAgo(_ days: Int) -> String {
    let date = Date().addingTimeInterval(TimeInterval(-days * 24 * 60 * 60))
    return ISO8601DateFormatter().string(from: date)
}

private func allowWeeklyFilterTaskToFinish() async {
    try? await Task.sleep(nanoseconds: 50_000_000)
}

/// 等待指定查询确实发布，不用固定延时猜后台派生何时完成。
@MainActor
private func waitForWeeklyPublication(_ model: WeeklyContentViewModel, after revision: Int) async {
    let deadline = ContinuousClock.now + .seconds(3)
    while model.itemsRevision == revision, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.itemsRevision != revision)
}

/// 让 bulk 和旧分页请求独立挂起，确保测试真的跨过分页来源切换。
private struct WeeklySourceSwitchFixture: WeeklyFeedPageLoading, WeeklyBulkRepositoryProtocol {
    let oldItems: [WeeklyFeedItem]
    let fresh: WeeklyBulkResult
    let appendStarted = AsyncStream<Void>.makeStream()
    let allowAppend = AsyncStream<Void>.makeStream()
    let allowBulk = AsyncStream<Void>.makeStream()

    func cachedTotal() async -> Int? { nil }
    func cachedBulk() async -> WeeklyBulkCachedSnapshot? { nil }
    func cachedPage(query: WeeklyBulkCacheQuery) async -> WeeklyBulkPageSnapshot? { nil }
    func lastRefreshedAt() async -> Date? { nil }
    func clearCache() async {}

    func fetchRepos(query: WeeklyFeedQuery) async throws -> WeeklyFeedListResult {
        if query.page == 1 {
            return .init(items: Array(oldItems.prefix(20)), total: 40, page: 1, pageSize: 20, nextPage: 2)
        }
        appendStarted.continuation.finish()
        for await _ in allowAppend.stream {}
        return .init(items: Array(oldItems.suffix(20)), total: 40, page: 2, pageSize: 20, nextPage: nil)
    }

    func fetchBulk() async throws -> WeeklyBulkFetchResult {
        for await _ in allowBulk.stream {}
        return .init(bulk: fresh, source: .network, fallbackErrorDescription: nil)
    }
}

@Suite("WeeklyBulkRepository", .serialized)
struct WeeklyBulkRepositoryTests {

    @MainActor
    @Test("静默切到本地快照后，旧远端第二页不能覆盖列表和分页状态")
    func staleRemoteAppendCannotCrossSourceSwitch() async throws {
        func bulk(_ tag: String, count: Int) throws -> WeeklyBulkResult {
            let body = bulkFixtureBody(repos: (1...count).map {
                ("owner/\(tag)-\($0)", "Swift", count - $0, "2026-06-15T10:00:00Z")
            })
            let payload = try JSONDecoder().decode(StarcatEnvelope<WeeklyBulkDataDTO>.self, from: body).data
            return .init(sources: payload.sources, items: payload.repos.map(WeeklyFeedItem.init(dto:)),
                         languages: payload.languages, etag: tag, generatedAt: nil, total: count)
        }
        let fixture = try WeeklySourceSwitchFixture(oldItems: bulk("old", count: 40).items,
                                                    fresh: bulk("local", count: 60))
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let model = WeeklyContentViewModel(api: fixture, languageStore: WeeklyLanguageStore(api: api),
                                           bulkRepository: fixture)
        await model.loadInitialIfNeeded()
        #expect(model.dataSource == .remote)
        let append = Task { await model.loadMoreIfNeeded() }
        for await _ in fixture.appendStarted.stream {}
        let localPublished = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = model.dataSource
        } onChange: {
            localPublished.continuation.finish()
        }
        fixture.allowBulk.continuation.finish()
        for await _ in localPublished.stream {}
        fixture.allowAppend.continuation.finish()
        await append.value

        #expect(model.dataSource == .local)
        #expect(model.items.count == 20)
        #expect(model.items.allSatisfy { $0.name.hasPrefix("local-") })
        #expect(model.total == 60)
        #expect(model.hasMore)
        await model.loadMoreIfNeeded()
        #expect(model.items.count == 40)
    }

    @MainActor
    @Test("重建周刊模型后，已保存的 Hacker News 偏好在缓存首屏生效", arguments: [false, true])
    func restoredSourcePreferencesApplyOnPresentation(injectAtCreation: Bool) async throws {
        let defaults = UserDefaults(suiteName: "test.weekly.presentation.\(UUID().uuidString)")!
        defer { defaults.removeObject(forKey: AppSettings.Keys.exploreCatalogPreferences) }
        let settings = AppSettings(defaults: defaults)
        settings.exploreCatalogPreferences.hiddenWeeklySources = ["discovery"]
        let restored = AppSettings(defaults: defaults)
        let hidden = restored.exploreCatalogPreferences.hiddenWeeklySources
        #expect(hidden == ["discovery"])

        let (repository, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/hn-only", "Swift", 300, "2026-06-15T12:00:00Z"),
                    ("owner/weekly", "Swift", 200, "2026-06-15T11:00:00Z"),
                    ("owner/shared", "Swift", 100, "2026-06-15T10:00:00Z")
                ],
                sourcesByFullName: [
                    "owner/hn-only": ["discovery"],
                    "owner/shared": ["discovery", "weekly"]
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repository.fetchBulk()
        let requestCount = URLProtocolStub.receivedRequests.count
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let selection = WeeklySelectionService()
        // 同时覆盖父容器正确注入，以及入场时收到旧配置模型的路径。
        let model = WeeklyContentViewModel(
            api: api, selectionService: selection,
            languageStore: WeeklyLanguageStore(api: api), bulkRepository: repository,
            hiddenSources: injectAtCreation ? hidden : []
        )
        #expect(model.showsPresentationSkeleton)
        await model.loadForPresentation(hiddenSources: hidden)
        #expect(!model.showsPresentationSkeleton)
        #expect(model.hiddenSources == hidden)
        #expect(Set(model.items.map(\.fullName)) == ["owner/weekly", "owner/shared"])
        #expect(model.total == 2)
        #expect(selection.total == 2)
        #expect(!model.availableSourceFilters.contains(.discovery))
        #expect(!model.hasMore)
        #expect(URLProtocolStub.receivedRequests.count == requestCount, "有效缓存入场不应额外联网")
    }

    @MainActor
    @Test("返回周刊时只移除被隐藏的来源选择", arguments: [false, true])
    func sourcePreferencesResyncOnReturn(useMemorySnapshot: Bool) async throws {
        let (repository, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/hn-only", "Swift", 300, "2026-06-15T12:00:00Z"),
                    ("owner/weekly", "Swift", 200, "2026-06-15T11:00:00Z")
                ],
                sourcesByFullName: ["owner/hn-only": ["discovery"]]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repository.fetchBulk()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let selection = WeeklySelectionService()
        let model = WeeklyContentViewModel(
            api: api, selectionService: selection,
            languageStore: WeeklyLanguageStore(api: api), bulkRepository: repository
        )
        await model.loadForPresentation(hiddenSources: [])
        if useMemorySnapshot { await model.reload() }
        model.toggleSource(.discovery)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.items.map(\.fullName) == ["owner/hn-only"])
        model.toggleSource(.weekly)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 2)
        let requestCount = URLProtocolStub.receivedRequests.count

        // 不调用实时 changeHiddenSources，模拟周刊视图已卸载、父容器仍保留模型。
        await model.loadForPresentation(hiddenSources: ["discovery"])
        #expect(model.selectedSourceCodes == ["weekly"])
        #expect(model.items.map(\.fullName) == ["owner/weekly"])
        #expect(model.total == 1)
        #expect(selection.total == 1)
        #expect(!model.availableSourceFilters.contains(.discovery))
        #expect(!model.isLoading)
        model.toggleSource(.all)
        await allowWeeklyFilterTaskToFinish()
        await model.loadForPresentation(hiddenSources: [])
        #expect(model.total == 2)
        await model.loadForPresentation(hiddenSources: ["discovery"])
        #expect(model.items.map(\.fullName) == ["owner/weekly"], "再次进入不能复用全量快照")
        // SwiftUI 入场任务可能因用户立刻离开而取消，不能把复用模型留在 loading。
        let cancelledPresentation = Task { await model.loadForPresentation(hiddenSources: ["weekly"]) }
        cancelledPresentation.cancel()
        await cancelledPresentation.value
        #expect(!model.isLoading)
        await model.loadForPresentation(hiddenSources: ["weekly"])
        #expect(model.items.map(\.fullName) == ["owner/hn-only"], "取消入场后仍应能重新进入")
        #expect(URLProtocolStub.receivedRequests.count == requestCount)
    }

    @MainActor
    @Test("远端首页、回退与追加页发送有效的来源范围")
    func restoredSourcePreferencesApplyToRemoteFallback() async throws {
        let (repository, _) = try makeRepository { request in
            guard request.url?.path.hasSuffix("/bulk") != true else {
                return (bulkHTTPResponse(503, request.url!), Data())
            }
            let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "page" }?.value == "2" ? 2 : 1
            let nextPage = page == 1 ? "2" : "null"
            return (
                bulkHTTPResponse(200, request.url!),
                Data(#"{"schema_version":1,"data":[],"meta":{"page":\#(page),"page_size":30,"total":0,"next_page":\#(nextPage)}}"#.utf8)
            )
        }
        let api = WeeklyAPI(
            baseURL: URL(string: "https://weekly.test.invalid")!,
            session: URLProtocolStub.ephemeralSession()
        )
        let model = WeeklyContentViewModel(
            api: api, languageStore: WeeklyLanguageStore(api: api), bulkRepository: repository
        )
        await model.loadForPresentation(hiddenSources: ["discovery"])
        await model.reload()
        await allowWeeklyFilterTaskToFinish()
        let listRequests = URLProtocolStub.receivedRequests.filter { $0.url?.path.hasSuffix("/bulk") != true }
        #expect(listRequests.count == 2)
        for request in listRequests {
            let components = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
            let source = try #require(components.queryItems?.first { $0.name == "source" }?.value)
            #expect(Set(source.split(separator: ",").map(String.init)) == ["weekly", "zread", "hellogithub", "ai_intelligence"])
        }
        #expect(!model.availableSourceFilters.contains(.discovery))
        model.toggleSource(.weekly)
        await allowWeeklyFilterTaskToFinish()
        model.toggleSource(.zread)
        await allowWeeklyFilterTaskToFinish()
        await model.loadMoreIfNeeded()

        let multiSourcePages = URLProtocolStub.receivedRequests.compactMap { request -> String? in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard items.first(where: { $0.name == "source" })?.value == "weekly,zread" else { return nil }
            return items.first { $0.name == "page" }?.value
        }
        #expect(multiSourcePages == ["1", "2"])
    }

    @MainActor
    @Test("来源偏好在 SQLite 分页与内存筛选中一致，多来源去重且计数独立于临时筛选")
    func sourcePreferencesApplyBeforePagingAndInvalidateSnapshots() async throws {
        let names = (0..<53).map { "owner/repo\($0)" }
        let (repository, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: names.enumerated().map { ($0.element, $0.offset == 51 ? "Go" : "Swift", 1000 - $0.offset, "2026-06-15T10:00:00Z") },
                sourcesByFullName: [
                    names[50]: ["hellogithub"],
                    names[51]: ["weekly", "hellogithub"],
                    names[52]: ["future-source"]
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repository.fetchBulk()
        let hidden: Set<String> = ["weekly", "zread", "discovery", "ai_intelligence"]
        func query(_ page: Int) -> WeeklyBulkCacheQuery {
            WeeklyBulkCacheQuery(sourceCodes: [], coverage: .all, hideArchived: false, hideForks: false,
                                 starsFilter: .all, pushedRecency: .all, language: "", searchQuery: "",
                                 sort: .defaultOrder, page: page, pageSize: 2, now: Date(), hiddenSources: hidden)
        }
        let first = try #require(await repository.cachedPage(query: query(1)))
        let second = try #require(await repository.cachedPage(query: query(2)))
        #expect(first.filteredTotal == 3)
        #expect(first.catalogTotal == 3)
        #expect(first.items.count == 2)
        #expect(second.items.count == 1)
        #expect(Set((first.items + second.items).map(\.fullName)) == Set(names.suffix(3)))
        #expect(await repository.cachedTotal(excludingSources: hidden) == 3)

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let selection = WeeklySelectionService()
        let model = WeeklyContentViewModel(api: api, selectionService: selection,
                                           languageStore: WeeklyLanguageStore(api: api),
                                           bulkRepository: repository, hiddenSources: hidden)
        await model.loadInitialIfNeeded()
        #expect(model.total == 3)
        #expect(selection.total == 3)
        #expect(!model.availableSourceFilters.contains(.weekly))
        model.toggleSource(.weekly)
        #expect(model.isSourceSelected(.all), "不能通过筛选入口绕过长期偏好")
        model.toggleSource(.helloGitHub)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 2)
        #expect(selection.total == 3)
        await model.reload()
        #expect(model.total == 2, "bulk 内存路径与 SQLite 的来源范围一致")
        #expect(selection.total == 3)

        model.changeHiddenSources(to: [])
        await allowWeeklyFilterTaskToFinish()
        model.toggleSource(.all)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 53)
        model.changeHiddenSources(to: hidden)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 3, "不能复用未包含来源偏好的 prepared snapshot")
        // 让一次新范围派生先开始，再快速回到准备好的范围；取消后的 loading 不能残留。
        model.changeHiddenSources(to: hidden.union(["future-source"]))
        await Task.yield()
        model.changeHiddenSources(to: hidden)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 3)
        #expect(!model.isLoading)
        model.toggleSource(.helloGitHub)
        await allowWeeklyFilterTaskToFinish()
        model.changeHiddenSources(to: hidden.union(["hellogithub"]))
        await allowWeeklyFilterTaskToFinish()
        #expect(model.isSourceSelected(.all))
        #expect(model.items.map(\.fullName) == [names[52]], "未来新来源默认启用")
        model.changeHiddenSources(to: hidden.union(["hellogithub", "future-source"]))
        await allowWeeklyFilterTaskToFinish()
        #expect(model.items.isEmpty)
        #expect(!model.showsPresentationSkeleton)
        #expect(model.total == 0)
        #expect(selection.total == 0)
        model.resetFilters()
        #expect(model.hiddenSources == hidden.union(["hellogithub", "future-source"]))
    }

    // MARK: - 工厂

    private func makeRepository(
        handler: @escaping @Sendable (URLRequest) -> (HTTPURLResponse, Data)
    ) throws -> (WeeklyBulkRepository, any DatabaseManaging) {
        URLProtocolStub.reset()
        URLProtocolStub.requestHandler = handler
        let db = try InMemoryDatabaseManager()
        let api = WeeklyAPI(
            baseURL: URL(string: "https://weekly.test.invalid")!,
            session: URLProtocolStub.ephemeralSession()
        )
        let repo = WeeklyBulkRepository(api: api, database: db)
        return (repo, db)
    }

    // MARK: - 基础读路径

    @Test("cachedBulk: 空表返回 nil")
    func cachedEmpty() async throws {
        URLProtocolStub.reset()
        let db = try InMemoryDatabaseManager()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let repo = WeeklyBulkRepository(api: api, database: db)

        let cached = await repo.cachedBulk()
        #expect(cached == nil)
    }

    @Test("cachedTotal: 空表返回 nil")
    func cachedTotalEmpty() async throws {
        URLProtocolStub.reset()
        let db = try InMemoryDatabaseManager()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let repo = WeeklyBulkRepository(api: api, database: db)

        let total = await repo.cachedTotal()
        #expect(total == nil)
    }

    @Test("lastRefreshedAt: 空表返回 nil")
    func lastRefreshedAtEmpty() async throws {
        URLProtocolStub.reset()
        let db = try InMemoryDatabaseManager()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let repo = WeeklyBulkRepository(api: api, database: db)

        let date = await repo.lastRefreshedAt()
        #expect(date == nil)
    }

    // MARK: - fetch + cache 联动

    @Test("fetchBulk 网络成功 → 写 DB → cachedBulk 后续命中（repos / languages / meta 都落盘）")
    func fetchThenCacheHit() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/a", "Swift", 100, "2026-06-15T10:00:00Z"),
                    ("owner/b", "Go", 200, "2026-06-15T11:00:00Z")
                ],
                languages: [
                    ("Swift", "Swift", 1),
                    ("Go", "Go", 1)
                ],
                generatedAt: "2026-06-15T12:00:00Z"
            )
            return (
                bulkHTTPResponse(200, request.url!, ["ETag": "W/\"abc12345\""]),
                body
            )
        }

        let fetched = try await repo.fetchBulk()
        #expect(fetched.source == .network)
        #expect(fetched.bulk.items.count == 2)
        #expect(fetched.bulk.sources.map(\.code) == ["weekly", "hellogithub", "ai_intelligence"])
        #expect(fetched.bulk.languages.count == 2)
        #expect(fetched.bulk.etag == "W/\"abc12345\"")
        #expect(fetched.bulk.generatedAt == "2026-06-15T12:00:00Z")

        let cached = try #require(await repo.cachedBulk())
        #expect(cached.items.count == 2)
        #expect(cached.sources.map(\.code) == ["weekly", "hellogithub", "ai_intelligence"])
        #expect(cached.languages.count == 2)
        #expect(cached.etag == "W/\"abc12345\"")
        #expect(cached.generatedAt == "2026-06-15T12:00:00Z")
        // owner/b 的 latest_event_at 更晚 → 排在前面（cachedBulk 按 latest_event_at DESC 出）
        #expect(cached.items.first?.fullName == "owner/b")
        #expect(cached.items.last?.fullName == "owner/a")
        // Sidebar 预取周刊数量只需要 meta.total，不应该依赖 cachedBulk 读全量明细。
        #expect(await repo.cachedTotal() == 2)
    }

    @Test("置顶与通用来源事件写入缓存后按 pin_position 优先排序")
    func pinnedAndSourceEntriesPersist() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/newer", "Swift", 100, "2026-06-15T12:00:00Z"),
                    ("owner/pinned", "Go", 50, "2026-06-15T10:00:00Z")
                ],
                pinPositionsByFullName: ["owner/pinned": 1]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()
        let page = try #require(await repo.cachedPage(query: WeeklyBulkCacheQuery(
            sourceCodes: [],
            coverage: .all,
            hideArchived: false,
            hideForks: false,
            starsFilter: .all,
            pushedRecency: .all,
            language: "",
            searchQuery: "",
            sort: .defaultOrder,
            page: 1,
            pageSize: 20,
            now: Date()
        )))
        #expect(page.items.first?.fullName == "owner/pinned")
        #expect(page.items.first?.isPinned == true)
        #expect(page.items.first?.pinPosition == 1)
        #expect(page.items.first?.sourceEntries.first?.title == "Source 1")
    }

    @MainActor
    @Test("许可证 SQLite 分页与内存快照的计数、回切缓存一致")
    func licenseCachePagingAndMemoryAgree() async throws {
        let (repository, _) = try makeRepository { request in
            let names = (1...50).map { "owner/repo\($0)" }
            let body = bulkFixtureBody(
                repos: names.enumerated().map { ($0.element, "Swift", 1000 - $0.offset, "2026-06-15T10:00:00Z") },
                licensesByFullName: Dictionary(uniqueKeysWithValues: names.enumerated().map {
                    ($0.element, $0.offset < 25 ? "GPL-3.0" : ($0.offset == 49 ? "Apache-2.0" : "MIT License"))
                })
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repository.fetchBulk()
        let filter = RepoLicenseFilter(["MIT", "Apache-2.0"])
        func query(_ page: Int) -> WeeklyBulkCacheQuery {
            WeeklyBulkCacheQuery(sourceCodes: [], coverage: .all, hideArchived: false, hideForks: false,
                                 starsFilter: .all, pushedRecency: .all, language: "", searchQuery: "",
                                 sort: .defaultOrder, page: page, pageSize: 20, now: Date(), licenseFilter: filter)
        }
        let first = try #require(await repository.cachedPage(query: query(1)))
        let second = try #require(await repository.cachedPage(query: query(2)))
        #expect(first.filteredTotal == 25)
        #expect(first.catalogTotal == 50)
        #expect(first.items.count == 20)
        #expect(second.items.count == 5)
        #expect((first.items + second.items).allSatisfy { filter.matches($0.card.licenseSpdx) })
        #expect(first.licenseOptions.contains("gpl-3.0"))

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let model = WeeklyContentViewModel(api: api, languageStore: WeeklyLanguageStore(api: api), bulkRepository: repository)
        model.changeLicenseFilter(to: filter)
        await model.loadInitialIfNeeded()
        #expect(model.total == 25)
        #expect(model.items.map(\.id) == first.items.map(\.id))
        await model.loadMoreIfNeeded()
        #expect(model.items.count == 25)
        await model.reload()
        #expect(model.total == 25)
        model.changeLicenseFilter(to: RepoLicenseFilter(["GPL-3.0"]))
        await allowWeeklyFilterTaskToFinish()
        #expect(model.items.allSatisfy { $0.card.licenseSpdx == "GPL-3.0" })
        let derivations = model.localDerivationCountForTesting
        model.changeLicenseFilter(to: filter)
        await allowWeeklyFilterTaskToFinish()
        #expect(model.total == 25)
        #expect(model.localDerivationCountForTesting == derivations)
        #expect(model.items.map(\.id) == (first.items + second.items).map(\.id))
    }

    @MainActor
    @Test("热 SQLite 和内存 bulk 切范围无额外联网，计数、后页搜索及分页一致")
    func scopedPresentationAcrossWarmSources() async throws {
        let calendar = Calendar(identifier: .gregorian)
        let yearStart = try #require(calendar.dateInterval(of: .year, for: Date())?.start)
        let pastOnly = try #require(calendar.date(byAdding: .day, value: -1, to: yearStart))
        let thisYear = ISO8601DateFormatter().string(from: yearStart)
        let lastYear = ISO8601DateFormatter().string(from: pastOnly)
        let body = bulkFixtureBody(repos: (1...85).map { id in
            ("owner/\(id == 85 ? "needle" : "repo\(id)")", "Swift", 10, id > 50 ? lastYear : thisYear)
        })
        let (repository, _) = try makeRepository { request in (bulkHTTPResponse(200, request.url!), body) }
        _ = try await repository.fetchBulk()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let selection = WeeklySelectionService()
        let languages = WeeklyLanguageStore(api: api)
        let model = WeeklyContentViewModel(api: api, selectionService: selection, languageStore: languages,
                                           bulkRepository: repository)
        let a = ExploreHistoryPreference(categories: [.weekly], dateRange: .pastYear)
        let b = ExploreHistoryPreference(categories: [.weekly], dateRange: .currentYear)
        var expectedIDs: [Int64]?
        for inMemory in [false, true] {
            if inMemory { await model.reload() }
            let networkBaseline = URLProtocolStub.receivedRequests.count
            await model.loadForPresentation(hiddenSources: [], historyPreference: a)
            #expect(model.total == 85)
            #expect(selection.total == 85)
            #expect(languages.displayList.first?.count == 85)
            for _ in 0..<5 where model.hasMore { await model.loadMoreIfNeeded() }
            #expect(!model.hasMore)
            let ids = model.items.map(\.id)
            #expect(Set(ids).count == 85)
            if let expectedIDs { #expect(ids == expectedIDs) } else { expectedIDs = ids }

            var previous = model.itemsRevision
            model.changeQuickSearchQuery(to: "needle")
            await waitForWeeklyPublication(model, after: previous)
            #expect(model.total == 1)
            #expect(model.items.map(\.fullName) == ["owner/needle"])
            #expect(selection.total == 85)

            await model.loadForPresentation(hiddenSources: [], historyPreference: b)
            #expect(model.total == 0)
            #expect(model.items.isEmpty)
            #expect(selection.total == 50)
            #expect(languages.displayList.first?.count == 50)

            previous = model.itemsRevision
            model.changeHistoryPreference(to: a)
            model.changeHistoryPreference(to: b)
            model.changeHistoryPreference(to: a)
            await waitForWeeklyPublication(model, after: previous)
            #expect(model.total == 1)
            #expect(selection.total == 85)
            #expect(model.items.first?.fullName == "owner/needle")
            previous = model.itemsRevision
            model.changeQuickSearchQuery(to: "")
            await waitForWeeklyPublication(model, after: previous)
            #expect(model.total == 85)
            #expect(URLProtocolStub.receivedRequests.count == networkBaseline)
        }
    }

    @MainActor
    @Test("名称排序在 SQLite 和内存快照中一致")
    func nameSortMatchesSQLiteAndMemory() async throws {
        let (repository, _) = try makeRepository { request in
            let names = ["owner/a1", "owner/a-1", "owner/a_1", "owner/A", "owner/B"]
            let body = bulkFixtureBody(repos: names.map { ($0, "Swift", 20, "2026-06-15T10:00:00Z") })
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repository.fetchBulk()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let model = WeeklyContentViewModel(api: api, languageStore: WeeklyLanguageStore(api: api), bulkRepository: repository)
        await model.loadInitialIfNeeded()
        model.changeSort(to: .nameAsc)
        await allowWeeklyFilterTaskToFinish()
        let cached = model.items.map(\.fullName)
        await model.reload()
        #expect(model.items.map(\.fullName) == cached)
        #expect(cached == ["owner/A", "owner/a-1", "owner/a1", "owner/a_1", "owner/B"])
    }

    @Test("cachedPage: SQLite 分页筛选排序只返回当前页")
    func cachedPageFiltersAndSortsInSQLite() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/a", "Swift", 100, "2026-06-15T10:00:00Z"),
                    ("owner/b", "Swift", 1_500, "2026-06-15T11:00:00Z"),
                    ("owner/c", "Go", 8_000, "2026-06-15T12:00:00Z"),
                    ("owner/d", "Swift", 12_000, "2026-06-15T13:00:00Z")
                ],
                total: 4,
                sourcesByFullName: [
                    "owner/a": ["weekly"],
                    "owner/b": ["weekly", "zread"],
                    "owner/c": ["zread"],
                    "owner/d": ["weekly", "discovery"]
                ],
                archivedFullNames: ["owner/d"],
                pushedAtByFullName: [
                    "owner/a": isoDaysAgo(10),
                    "owner/b": isoDaysAgo(20),
                    "owner/c": isoDaysAgo(10),
                    "owner/d": isoDaysAgo(5)
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()

        let query = WeeklyBulkCacheQuery(
            sourceCodes: ["weekly"],
            coverage: .multipleSources,
            hideArchived: true,
            hideForks: false,
            starsFilter: .min1000,
            pushedRecency: .days30,
            language: "Swift",
            searchQuery: "",
            sort: .starsDesc,
            page: 1,
            pageSize: 1,
            now: Date()
        )

        let firstPage = try #require(await repo.cachedPage(query: query))
        #expect(firstPage.catalogTotal == 4)
        #expect(firstPage.filteredTotal == 1)
        #expect(firstPage.items.map(\.fullName) == ["owner/b"])

        let secondPage = try #require(await repo.cachedPage(query: WeeklyBulkCacheQuery(
            sourceCodes: query.sourceCodes,
            coverage: query.coverage,
            hideArchived: query.hideArchived,
            hideForks: query.hideForks,
            starsFilter: query.starsFilter,
            pushedRecency: query.pushedRecency,
            language: query.language,
            searchQuery: query.searchQuery,
            sort: query.sort,
            page: 2,
            pageSize: 1,
            now: query.now
        )))
        #expect(secondPage.items.isEmpty)

        let searchedPage = try #require(await repo.cachedPage(query: WeeklyBulkCacheQuery(
            sourceCodes: [],
            coverage: .all,
            hideArchived: false,
            hideForks: false,
            starsFilter: .all,
            pushedRecency: .all,
            language: "",
            searchQuery: "OWNER/C",
            sort: .starsDesc,
            page: 1,
            pageSize: 20,
            now: Date()
        )))
        #expect(searchedPage.filteredTotal == 1)
        #expect(searchedPage.items.map(\.fullName) == ["owner/c"])
    }

    @Test("fetchBulk 整批替换：第二次拉新数据，旧行被全部清掉")
    func fetchReplacesAll() async throws {
        let firstPayload = bulkFixtureBody(repos: [
            ("owner/a", "Swift", 100, "2026-06-15T10:00:00Z"),
            ("owner/b", "Swift", 200, "2026-06-15T11:00:00Z"),
            ("owner/c", "Swift", 300, "2026-06-15T12:00:00Z")
        ])
        let secondPayload = bulkFixtureBody(repos: [
            ("owner/x", "Swift", 999, "2026-06-15T15:00:00Z")
        ])

        let (repo, _) = try makeRepository { request in
            let isFirst = URLProtocolStub.receivedRequests.count <= 1
            let body = isFirst ? firstPayload : secondPayload
            return (bulkHTTPResponse(200, request.url!), body)
        }

        _ = try await repo.fetchBulk()
        let cachedAfterFirst = try #require(await repo.cachedBulk())
        #expect(cachedAfterFirst.items.count == 3)

        _ = try await repo.fetchBulk()
        let cachedAfterSecond = try #require(await repo.cachedBulk())
        #expect(cachedAfterSecond.items.count == 1)
        #expect(cachedAfterSecond.items.first?.fullName == "owner/x")
    }

    // MARK: - 网络失败 fallback

    @Test("fetchBulk 网络失败 + 缓存非空 → fallback 返回缓存,不抛错")
    func networkFailureFallbackToCache() async throws {
        let (repo, _) = try makeRepository { request in
            let isFirst = URLProtocolStub.receivedRequests.count <= 1
            if isFirst {
                let body = bulkFixtureBody(repos: [
                    ("owner/cached", "Swift", 100, "2026-06-15T10:00:00Z")
                ])
                return (bulkHTTPResponse(200, request.url!), body)
            } else {
                return (bulkHTTPResponse(500, request.url!), Data())
            }
        }

        _ = try await repo.fetchBulk()

        let result = try await repo.fetchBulk()
        #expect(result.source == .cachedFallback)
        #expect(result.bulk.items.count == 1)
        #expect(result.bulk.items.first?.fullName == "owner/cached")
        #expect(result.fallbackErrorDescription != nil)
    }

    @Test("fetchBulk 网络失败 + 缓存空 → 抛原网络错误")
    func networkFailureNoCacheThrows() async throws {
        let (repo, _) = try makeRepository { request in
            (bulkHTTPResponse(500, request.url!), Data())
        }

        await #expect(throws: WeeklyAPIError.self) {
            _ = try await repo.fetchBulk()
        }
    }

    // MARK: - lastRefreshedAt

    @Test("lastRefreshedAt: 写入后返回接近当前时间的时间戳")
    func lastRefreshedAtAfterFetch() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(repos: [
                ("owner/a", "Swift", 100, "2026-06-15T10:00:00Z")
            ])
            return (bulkHTTPResponse(200, request.url!), body)
        }

        let before = Date()
        _ = try await repo.fetchBulk()
        let after = Date()

        let date = try #require(await repo.lastRefreshedAt())
        #expect(date >= before.addingTimeInterval(-1))
        #expect(date <= after.addingTimeInterval(1))
    }

    // MARK: - clearCache

    @Test("clearCache: 清空四张表后 cachedBulk 返回 nil")
    func clearCacheWipesFourTables() async throws {
        let (repo, db) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [("owner/a", "Swift", 100, "2026-06-15T10:00:00Z")],
                languages: [("Swift", "Swift", 1)]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }

        _ = try await repo.fetchBulk()
        // 写入后三张表都有内容
        try await db.writer.read { db in
            let repoCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos") ?? 0
            let langCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_languages") ?? 0
            let metaCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_meta") ?? 0
            let sourceCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_sources") ?? 0
            #expect(repoCount == 1)
            #expect(langCount == 1)
            #expect(metaCount == 1)
            #expect(sourceCount == 3)
        }

        await repo.clearCache()

        try await db.writer.read { db in
            let repoCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos") ?? -1
            let langCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_languages") ?? -1
            let metaCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_meta") ?? -1
            let sourceCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM weekly_bulk_sources") ?? -1
            #expect(repoCount == 0)
            #expect(langCount == 0)
            #expect(metaCount == 0)
            #expect(sourceCount == 0)
        }

        let cached = await repo.cachedBulk()
        #expect(cached == nil)
    }

    // MARK: - WeeklyContentViewModel TTL 边界

    @MainActor
    @Test("WeeklyContentViewModel.bulkTTL: 6 小时")
    func bulkTTLValue() {
        #expect(WeeklyContentViewModel.bulkTTL == 6 * 60 * 60)
    }

    @MainActor
    @Test("SQLite 和本地快照按多来源取并集，重复点击可取消且仓库不重复")
    func localBulkFiltersBySource() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/weekly", "Swift", 300, "2026-06-15T10:00:00Z"),
                    ("owner/zread", "Go", 200, "2026-06-15T11:00:00Z"),
                    ("owner/hn", "Rust", 100, "2026-06-15T12:00:00Z"),
                    ("owner/shared", "Swift", 150, "2026-06-15T13:00:00Z")
                ],
                sourcesByFullName: [
                    "owner/weekly": ["weekly"],
                    "owner/zread": ["zread"],
                    "owner/hn": ["discovery"],
                    "owner/shared": ["weekly", "zread"]
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let viewModel = WeeklyContentViewModel(
            api: api,
            languageStore: WeeklyLanguageStore(api: api),
            bulkRepository: repo
        )

        await viewModel.loadInitialIfNeeded()
        #expect(viewModel.dataSource == .local)
        #expect(viewModel.total == 4)
        viewModel.toggleSource(.zread)
        viewModel.toggleSource(.weekly)
        await allowWeeklyFilterTaskToFinish()
        let combined = ["owner/shared", "owner/zread", "owner/weekly"]
        #expect(viewModel.selectedSourceCodes == ["weekly", "zread"])
        #expect(viewModel.items.map(\.fullName) == combined)
        #expect(viewModel.total == combined.count)

        // 主动刷新会把完整 bulk 放进会话内存，后续 source 切换走后台 prepared pipeline。
        await viewModel.reload()
        #expect(viewModel.localDerivationCountForTesting == 1)
        #expect(viewModel.items.map(\.fullName) == combined)

        let revisionBeforeB = viewModel.itemsRevision
        viewModel.toggleSource(.weekly)
        await waitForWeeklyPublication(viewModel, after: revisionBeforeB)
        #expect(viewModel.selectedSourceCodes == ["zread"])
        #expect(viewModel.items.map(\.fullName) == ["owner/shared", "owner/zread"])

        let derivationsAfterAB = viewModel.localDerivationCountForTesting
        viewModel.toggleSource(.weekly)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.items.map(\.fullName) == combined)
        #expect(viewModel.localDerivationCountForTesting == derivationsAfterAB,
                "多选 A-B-A 回切必须直接发布 prepared snapshot")

        viewModel.toggleSource(.weekly)
        viewModel.toggleSource(.zread)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.isSourceSelected(.all))
        #expect(viewModel.total == 4)
    }

    @MainActor
    @Test("WeeklyContentViewModel: 外部语言选择驱动本地列表筛选")
    func localBulkFiltersByLanguageSelection() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/swift", "Swift", 300, "2026-06-15T10:00:00Z"),
                    ("owner/go", "Go", 200, "2026-06-15T11:00:00Z"),
                    ("owner/none", nil, 100, "2026-06-15T12:00:00Z")
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let viewModel = WeeklyContentViewModel(
            api: api,
            languageStore: WeeklyLanguageStore(api: api),
            bulkRepository: repo
        )

        await viewModel.loadInitialIfNeeded()
        #expect(viewModel.total == 3)

        viewModel.changeLanguage(to: "Swift")
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 1)
        #expect(viewModel.items.map(\.fullName) == ["owner/swift"])

        viewModel.changeLanguage(to: TrendingLanguage.uncategorizedKey)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 1)
        #expect(viewModel.items.map(\.fullName) == ["owner/none"])
    }

    @MainActor
    @Test("WeeklyContentViewModel: 来源目录动态提供 HelloGitHub 与 AI 情报筛选")
    func dynamicSourceCatalogFiltersNewChannels() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/hello", "Go", 300, "2026-06-15T10:00:00Z"),
                    ("owner/ai", "Swift", 200, "2026-06-15T11:00:00Z")
                ],
                sourcesByFullName: [
                    "owner/hello": ["hellogithub"],
                    "owner/ai": ["ai_intelligence"]
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()
        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let viewModel = WeeklyContentViewModel(
            api: api,
            languageStore: WeeklyLanguageStore(api: api),
            bulkRepository: repo
        )

        await viewModel.loadInitialIfNeeded()
        #expect(viewModel.availableSourceFilters.map(\.id) == ["all", "weekly", "hellogithub", "ai_intelligence"])
        #expect(viewModel.availableSourceFilters.map(\.count) == [nil, 2, 0, 0])
        viewModel.toggleSource(.helloGitHub)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.items.map(\.fullName) == ["owner/hello"])
        viewModel.toggleSource(.aiIntelligence)
        await allowWeeklyFilterTaskToFinish()
        #expect(Set(viewModel.items.map(\.fullName)) == ["owner/hello", "owner/ai"])
        viewModel.toggleSource(.helloGitHub)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.items.map(\.fullName) == ["owner/ai"])
    }

    @MainActor
    @Test("WeeklySelectionService: total 与 selected item 独立维护")
    func selectionServiceKeepsTotalWhenSelectionClears() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [("owner/weekly", "Swift", 300, "2026-06-15T10:00:00Z")],
                total: 1
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let viewModel = WeeklyContentViewModel(
            api: api,
            languageStore: WeeklyLanguageStore(api: api),
            bulkRepository: repo
        )
        await viewModel.loadInitialIfNeeded()

        let service = WeeklySelectionService()
        service.applyTotal(viewModel.total)
        let item = try #require(viewModel.items.first)
        service.select(item)

        #expect(service.total == 1)
        #expect(service.selectedItem?.fullName == "owner/weekly")

        service.clearSelection()
        #expect(service.total == 1)
        #expect(service.selectedItem == nil)
    }

    @MainActor
    @Test("WeeklySelectionService: 未打开周刊时从 bulk meta 恢复 sidebar 数量")
    func selectionServiceRestoresCachedTotalBeforeListLoads() async throws {
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [("owner/weekly", "Swift", 300, "2026-06-15T10:00:00Z")],
                total: 4_491
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()
        let service = WeeklySelectionService()

        await service.restoreCachedTotal(from: repo)
        #expect(service.total == 4_491)

        // 列表发布的新值优先，后续启动恢复不能用旧 meta 覆盖它。
        service.applyTotal(4_500)
        await service.restoreCachedTotal(from: repo)
        #expect(service.total == 4_500)
    }

    @MainActor
    @Test("WeeklyContentViewModel: 本地 bulk 模式组合筛选收录强度 / 状态 / 热度 / 推送时间")
    func localBulkFiltersByAdvancedCriteria() async throws {
        let recentPush = isoDaysAgo(10)
        let stalePush = isoDaysAgo(400)
        let (repo, _) = try makeRepository { request in
            let body = bulkFixtureBody(
                repos: [
                    ("owner/good", "Swift", 5_000, "2026-06-15T15:00:00Z"),
                    ("owner/archived", "Swift", 5_000, "2026-06-15T14:00:00Z"),
                    ("owner/fork", "Swift", 5_000, "2026-06-15T13:00:00Z"),
                    ("owner/low", "Swift", 50, "2026-06-15T12:00:00Z"),
                    ("owner/stale", "Swift", 5_000, "2026-06-15T11:00:00Z"),
                    ("owner/single", "Swift", 5_000, "2026-06-15T10:00:00Z")
                ],
                sourcesByFullName: [
                    "owner/good": ["weekly", "zread"],
                    "owner/archived": ["weekly", "zread"],
                    "owner/fork": ["weekly", "zread"],
                    "owner/low": ["weekly", "zread"],
                    "owner/stale": ["weekly", "zread"],
                    "owner/single": ["weekly"]
                ],
                archivedFullNames: ["owner/archived"],
                forkFullNames: ["owner/fork"],
                pushedAtByFullName: [
                    "owner/good": recentPush,
                    "owner/archived": recentPush,
                    "owner/fork": recentPush,
                    "owner/low": recentPush,
                    "owner/stale": stalePush,
                    "owner/single": recentPush
                ]
            )
            return (bulkHTTPResponse(200, request.url!), body)
        }
        _ = try await repo.fetchBulk()

        let api = WeeklyAPI(baseURL: URL(string: "https://weekly.test.invalid")!)
        let viewModel = WeeklyContentViewModel(
            api: api,
            languageStore: WeeklyLanguageStore(api: api),
            bulkRepository: repo
        )

        await viewModel.loadInitialIfNeeded()
        #expect(viewModel.total == 6)

        viewModel.changeCoverage(to: .multipleSources)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 5)
        #expect(Set(viewModel.items.map(\.fullName)) == [
            "owner/good",
            "owner/archived",
            "owner/fork",
            "owner/low",
            "owner/stale"
        ])

        viewModel.changeHideArchivedRepos(to: true)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 4)
        #expect(!viewModel.items.map(\.fullName).contains("owner/archived"))

        viewModel.changeHideForkRepos(to: true)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 3)
        #expect(!viewModel.items.map(\.fullName).contains("owner/fork"))

        viewModel.changeStarsFilter(to: .min1000)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 2)
        #expect(Set(viewModel.items.map(\.fullName)) == ["owner/good", "owner/stale"])

        viewModel.changePushedRecency(to: .days90)
        await allowWeeklyFilterTaskToFinish()
        #expect(viewModel.total == 1)
        #expect(viewModel.items.map(\.fullName) == ["owner/good"])
        #expect(viewModel.selectedSort == .defaultOrder)
        #expect(viewModel.filterSummaryTitle.contains("5"))
        #expect(viewModel.filterSummaryTitle.contains("1"))
        #expect(!viewModel.filterSummaryTitle.contains(WeeklyFeedSort.defaultOrder.localizedTitle))
    }
}
