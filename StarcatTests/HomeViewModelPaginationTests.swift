//
//  HomeViewModelPaginationTests.swift
//  StarcatTests
//
//  R-07（2026-06-15 客户端分页 + 首页边沿上屏）+ R-07.1（2026-06-16 深滚动刷新恢复）
//  端到端验证。
//
//  覆盖路径：
//  - R-07 基础：items 是 filteredSorted 的 currentPage * pageSize 切片
//  - R-07 基础：loadMoreIfNeeded 推进 currentPage 让 items 增长一页
//  - R-07 基础：loadMoreIfNeeded 在 hasMore = false 时 guard 幂等
//  - R-07 基础：loadMoreIfNeeded 走 .append 路径不 bump itemsRevision（保滚动位置）
//  - R-07.1 修复：sync 完成模拟（reloadItems(forceRefresh: true) + DB 注入更多 repo）后,
//    filteredSorted 扩张 → hasMore 必须翻 false → true。
//  中栏分页由实际视口发起；本 Suite 验证 ViewModel 的首屏及追加行为。
//

import Testing
import Foundation
import GRDB
@testable import Starcat

@MainActor
@Suite("HomeViewModel pagination (R-07 + R-07.1)")
struct HomeViewModelPaginationTests {

    /// 构造一个已 star 的 repo 行,字段尽量精简。
    /// 与 `HomeViewModelFilterSortTests.insertRepo` 同款裸 SQL 写法,避免依赖 GitHubRepoDTO。
    private func insertRepo(
        _ db: any DatabaseManaging,
        id: Int64,
        fullName: String,
        starredAt: String
    ) async throws {
        try await db.writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO repos (
                    id, owner, name, full_name, description, language,
                    stars_count, forks_count, watchers_count, topics, license,
                    homepage, html_url, clone_url, ssh_url,
                    is_private, is_fork, is_archived, is_starred,
                    pushed_at, created_at, updated_at, starred_at, cached_at
                ) VALUES (
                    ?, 'o', ?, ?, NULL, NULL,
                    0, 0, 0, NULL, NULL,
                    NULL, ?, NULL, NULL,
                    0, 0, 0, 1,
                    NULL, NULL, NULL, ?, '2026-05-30T00:00:00Z'
                )
                """,
                arguments: [
                    id,
                    fullName.split(separator: "/").last.map(String.init) ?? "n",
                    fullName,
                    "https://github.com/\(fullName)",
                    starredAt
                ]
            )
        }
    }

    private func makeSUT(
        beforeDatabasePageFetchForTesting: (@Sendable () async -> Void)? = nil,
        beforeDatabaseListCountFetchForTesting: (@Sendable () async -> Void)? = nil
    ) throws -> (HomeViewModel, any DatabaseManaging) {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            repoNoteRepository: noteRepo,
            beforeDatabasePageFetchForTesting: beforeDatabasePageFetchForTesting,
            beforeDatabaseListCountFetchForTesting: beforeDatabaseListCountFetchForTesting
        )
        return (vm, db)
    }

    /// id 越小 → starred_at 越新（保证 `fetchAllStarred()` 按 starred_at desc 排序后
    /// 前缀里 id 升序排列,便于 sliceToCurrentPage 的 itemsIdentical 短路比较断言）。
    ///
    /// 用 `9999 - id` 作为年份编码,字符串字典序与时间倒序一致——ISO 字符串前 4 位
    /// 即年份,后续字段全部相同时字典序完全取决于年份大小。SQLite 文本列按 BINARY
    /// 排序,与 Swift String 字典序一致。
    /// 上限 9998 个 id 足够本 Suite 任何场景。
    private func starredAt(forID id: Int) -> String {
        String(format: "%04d-12-31T23:59:59Z", 9999 - id)
    }

    /// 搜索 / Companion 打开详情时用的内存快照，不经过 DB。
    nonisolated private static func makeRepo(id: Int64, name: String, isStarred: Bool) -> Repo {
        Repo(
            id: id,
            owner: "o",
            name: name,
            fullName: "o/\(name)",
            description: nil,
            language: nil,
            starsCount: 2,
            forksCount: 0,
            watchersCount: 0,
            topics: nil,
            license: nil,
            homepage: nil,
            htmlUrl: "https://github.com/o/\(name)",
            cloneUrl: nil,
            sshUrl: nil,
            isPrivate: false,
            isFork: false,
            isArchived: false,
            isStarred: isStarred,
            pushedAt: nil,
            createdAt: nil,
            updatedAt: nil,
            starredAt: nil,
            cachedAt: nil
        )
    }

    // MARK: - R-07 基础行为

    @Test("外部导航重复打开同一 repo 时仍发出新的滚动请求")
    func repeatedExternalNavigationStillRequestsScroll() throws {
        let (vm, _) = try makeSUT()
        vm.selectedRepoID = 42

        vm.requestSelectedRepoScroll()
        #expect(vm.repoListScrollRequestRevision == 1)
        #expect(vm.consumeSelectedRepoScroll(revision: 1) == 42)
        #expect(vm.consumeSelectedRepoScroll(revision: 1) == nil)

        vm.requestSelectedRepoScroll()
        #expect(vm.repoListScrollRequestRevision == 2,
                "滚动请求不能依赖 selectedRepoID 变化，否则重复点击同一搜索结果不会定位")
        #expect(vm.consumeSelectedRepoScroll(revision: 1) == nil)
        #expect(vm.consumeSelectedRepoScroll(revision: 2) == 42)
    }

    @Test("我的项目关键字查询按 48/40/120 深分页追加，并且全选覆盖同一查询")
    func myProjectSearchKeepsSQLPagination() async throws {
        let (vm, database) = try makeSUT()
        for index in 1...300 {
            let name = index <= 288 ? "o/matching-app-\(index)" : "o/unrelated"
            try await insertRepo(database, id: Int64(index), fullName: name, starredAt: starredAt(forID: index))
        }
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO user_projects (
                    user_id, repo_id, affiliation, owner_login, owner_type, visibility, permission,
                    authorization_source, generation, last_seen_at, created_at, updated_at
                )
                SELECT 7, id, 'owner', owner, 'user', 'public', 'admin', 'oauth', 'g1',
                    cached_at, cached_at, cached_at FROM repos
                """)
        }
        vm.setActiveUserID(7)
        vm.selection = .myProjects
        vm.submitSearch("matching-app")
        await vm.reloadItems()
        let firstPage = vm.items.map(\.id)
        #expect(firstPage.count == HomeViewModel.initialPageSize)
        #expect(vm.visibleRepoTotalCount == 288)
        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.count == 88)
        #expect(vm.items.map(\.id).starts(with: firstPage))
        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)).count == 168)
        #expect(vm.hasMore)
        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)).count == 288)
        #expect(!vm.hasMore)
        #expect(await vm.selectionSnapshotsForCurrentQuery().count == 288)
    }

    @Test("全部仓库的搜索覆盖首屏后的窗内命中，解除范围保留搜索词")
    func starredHistorySearchUsesFullScopeAndKeepsQueryWhenRestored() async throws {
        let (vm, database) = try makeSUT()
        for id in 1...70 {
            try await insertRepo(database, id: Int64(id), fullName: "o/recent-\(id)", starredAt: "2026-03-14T00:00:00Z")
        }
        try await insertRepo(database, id: 71, fullName: "o/needle-in", starredAt: "2025-03-15T00:00:00Z")
        try await insertRepo(database, id: 72, fullName: "o/needle-out", starredAt: "2025-03-14T23:59:59Z")
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-15T12:00:00Z"))
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let window = try #require(ExploreHistoryWindow(range: .pastYear, now: now, timeZone: zone))
        vm.selection = .allStars
        await vm.applyStarredHistoryWindow(window)
        #expect(vm.visibleRepoTotalCount == 71)
        #expect(!vm.items.contains { $0.id == 71 })

        vm.submitSearch("needle")
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [71])
        #expect(vm.visibleRepoTotalCount == 1)
        let globalMatches = try await GRDBRepoRepository(database: database).searchAllLocalFTS(query: "needle")
        #expect(Set(globalMatches.map(\.id)) == [71, 72])

        await vm.applyStarredHistoryWindow(nil)
        #expect(Set(vm.items.map(\.id)) == [71, 72])
        #expect(vm.visibleRepoTotalCount == 2)
    }

    @Test("搜索打开未 Star 仓并 Star 后，详情改用列表真源而不是置顶旧快照")
    func starringPinnedSearchRepoUsesLiveListSnapshotForDetail() async throws {
        let (vm, db) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/already-starred", starredAt: starredAt(forID: 1))
        await vm.reloadItems()
        #expect(vm.items.contains(where: { $0.id == 1 }))

        let unstarredSnapshot = Self.makeRepo(id: 99, name: "from-search", isStarred: false)
        vm.pinTemporaryRepo(unstarredSnapshot)
        vm.selectedRepoID = unstarredSnapshot.id
        #expect(vm.selectedRepo?.isStarred == false,
                "仓还不在 All Stars 里时，详情应继续用搜索打开时的置顶快照")

        try await insertRepo(
            db,
            id: 99,
            fullName: "o/from-search",
            starredAt: "9999-12-31T23:59:59Z"
        )
        await vm.reloadItems(forceRefresh: true)

        #expect(vm.items.contains(where: { $0.id == 99 }),
                "Star 后该仓应进入 All Stars 首屏，列表行改画新数据")
        #expect(vm.selectedRepo?.isStarred == true,
                "详情不能继续读置顶快照的 isStarred=false，否则会出现列表实心、详情空心")
        #expect(vm.selectedRepo?.id == 99)
    }

    @Test("打开搜索前加载覆盖率：无向量时底栏为未就绪")
    func reloadSemanticIndexCoverageWithoutVectorsIsNotReady() async throws {
        let (vm, db) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/alpha", starredAt: starredAt(forID: 1))
        try await insertRepo(db, id: 2, fullName: "o/beta", starredAt: starredAt(forID: 2))

        #expect(vm.semanticIndexFooterPhase == .hidden)
        await vm.reloadSemanticIndexCoverage()
        #expect(vm.semanticIndexCoverage == SemanticIndexCoverage(indexed: 0, total: 2))
        #expect(vm.semanticIndexFooterPhase == .notReady)
    }

    @Test("DB Paging: 外部导航一次加载到深页目标")
    func externalNavigationLoadsTargetPage() async throws {
        let (vm, db) = try makeSUT()
        // 要覆盖「第 4 页」至少需要 4 * pageSize 条，
        // 目标取第 4 页中间一行（0-based index = 3*pageSize + pageSize/2）。
        let targetPage = 4
        let total = HomeViewModel.pageSize * targetPage
        let targetId = Int64((targetPage - 1) * HomeViewModel.pageSize + HomeViewModel.pageSize / 2)
        for i in 1...total {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()
        #expect(vm.items.count == HomeViewModel.initialPageSize)

        await vm.ensureRepoLoadedForExternalNavigation(repoId: targetId)

        #expect(vm.items.count == HomeViewModel.pageSize * targetPage,
                "repo \(targetId) 位于第 \(targetPage) 页，外部导航应一次准备到该页")
        #expect(vm.items.contains(where: { $0.id == targetId }))
        #expect(vm.currentPage == targetPage)
    }

    @Test("相同 query identity 的并发 reload 复用同一 generation 和 DB query")
    func duplicateReloadCoalescesIntoOneGeneration() async throws {
        let gate = FirstDatabaseFetchGate()
        let (vm, db) = try makeSUT {
            await gate.blockFirstCall()
        }
        try await insertRepo(db, id: 1, fullName: "o/r1", starredAt: starredAt(forID: 1))

        let first = Task { @MainActor in
            await vm.reloadItems(reason: .selection)
        }
        await gate.waitUntilFirstCallIsBlocked()
        let firstGeneration = vm.reloadGenerationForTesting

        let duplicate = Task { @MainActor in
            await vm.reloadItems(reason: .selection)
        }
        await Task.yield()

        #expect(vm.reloadGenerationForTesting == firstGeneration,
                "相同 identity 只能 await 现有 query，不能创建新 generation")
        await gate.resumeFirstCall()
        await first.value
        await duplicate.value

        let callCount = await gate.totalCallCount()
        #expect(callCount == 1, "coalesced reload 不能重复进入 DB query")
        #expect(vm.items.map(\.id) == [1])
    }

    @Test("旧分类查询被取消后不能覆盖新分类 generation")
    func cancelledOldSelectionCannotOverwriteNewSelection() async throws {
        let gate = FirstDatabaseFetchGate()
        let (vm, db) = try makeSUT {
            await gate.blockFirstCall()
        }
        try await insertRepo(db, id: 1, fullName: "o/swift", starredAt: starredAt(forID: 1))
        try await insertRepo(db, id: 2, fullName: "o/go", starredAt: starredAt(forID: 2))
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE repos SET language = 'Swift' WHERE id = 1")
            try database.execute(sql: "UPDATE repos SET language = 'Go' WHERE id = 2")
        }

        let oldReload = Task { @MainActor in
            await vm.reloadItems(reason: .selection)
        }
        await gate.waitUntilFirstCallIsBlocked()

        vm.selection = .language("Swift")
        let newReload = Task { @MainActor in
            await vm.reloadItems(reason: .selection)
        }
        await newReload.value
        #expect(vm.items.map(\.id) == [1], "新分类必须先正常发布")

        await gate.resumeFirstCall()
        await oldReload.value
        #expect(vm.items.map(\.id) == [1], "旧 all-stars 结果返回后不得覆盖 Swift 分类")
    }

    @Test("Star 变化后重新查询，不能复用操作前的同一在途请求")
    func starChangeInvalidatesInFlightReload() async throws {
        let gate = FirstDatabaseFetchGate()
        let (vm, db) = try makeSUT {
            await gate.blockFirstCall()
        }
        try await insertRepo(db, id: 1, fullName: "o/r1", starredAt: starredAt(forID: 1))
        let oldReload = Task { @MainActor in
            await vm.reloadItems(forceRefresh: true)
        }
        await gate.waitUntilFirstCallIsBlocked()
        let oldGeneration = vm.reloadGenerationForTesting
        try await GRDBRepoRepository(database: db).markUnstarred(repoId: 1, userID: 100)

        let refresh = Task { @MainActor in
            await vm.refreshAfterExternalStarChange()
        }
        let deadline = Date().addingTimeInterval(3)
        while vm.reloadGenerationForTesting == oldGeneration, Date() < deadline {
            await Task.yield()
        }
        #expect(vm.reloadGenerationForTesting > oldGeneration)
        await gate.resumeFirstCall()
        await oldReload.value
        await refresh.value

        #expect(await gate.totalCallCount() == 2)
        #expect(vm.items.isEmpty)
        #expect(vm.visibleRepoTotalCount == 0)
    }

    @Test("取消 Star 后切回旧分类不能恢复缓存中的仓库")
    func starChangeInvalidatesOtherCategorySnapshots() async throws {
        let (vm, db) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/r1", starredAt: starredAt(forID: 1))
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE repos SET language = 'Swift' WHERE id = 1")
        }
        await vm.reloadItems(reason: .selection)
        vm.selection = .language("Swift")
        await vm.reloadItems(reason: .selection)
        #expect(vm.items.map(\.id) == [1])

        try await GRDBRepoRepository(database: db).markUnstarred(repoId: 1, userID: 100)
        await vm.refreshAfterExternalStarChange()
        vm.selection = .allStars
        await vm.reloadItems(reason: .selection)

        #expect(vm.items.isEmpty)
        #expect(vm.visibleRepoTotalCount == 0)
    }

    @Test("DB Paging: 分类 A-B-A 命中首屏快照时同步上屏且不重复查询")
    func categoryRoundTripUsesPreparedDatabaseSnapshot() async throws {
        let counter = DatabaseFetchCounter()
        let (vm, db) = try makeSUT {
            await counter.recordFetch()
        }
        try await insertRepo(db, id: 1, fullName: "o/swift", starredAt: starredAt(forID: 1))
        try await insertRepo(db, id: 2, fullName: "o/go", starredAt: starredAt(forID: 2))
        try await db.writer.write { database in
            try database.execute(sql: "UPDATE repos SET language = 'Swift' WHERE id = 1")
            try database.execute(sql: "UPDATE repos SET language = 'Go' WHERE id = 2")
        }

        await vm.reloadItems(reason: .selection)
        vm.selection = .language("Swift")
        await vm.reloadItems(reason: .selection)
        #expect(await counter.value() == 2)

        vm.selection = .allStars
        #expect(vm.items.map(\.id) == [1, 2], "selection didSet 必须在下一帧前同步恢复 A 首屏")
        #expect(vm.hasCachedItems, "新鲜 DB snapshot 应阻止 View 层重复派发查询")

        await vm.reloadItems(reason: .selection)
        #expect(await counter.value() == 2, "显式 reload 也应在 fresh snapshot 处短路")
        #expect(vm.visibleRepoTotalCount == 2)

        vm.resetAllStateForUserSwitch()
        #expect(!vm.hasCachedItems, "账号 / 数据库切换必须硬清理 DB snapshot")
    }

    @Test("DB Paging: Health 信号只失效参与筛选或排序的快照")
    func healthSignalInvalidationIsPrecise() async throws {
        let counter = DatabaseFetchCounter()
        let (vm, db) = try makeSUT {
            await counter.recordFetch()
        }
        try await insertRepo(db, id: 1, fullName: "o/r1", starredAt: starredAt(forID: 1))

        await vm.reloadItems(reason: .selection)
        #expect(await counter.value() == 1)

        vm.healthAvailabilityFilter = .missing
        await vm.awaitPendingListReloadForTesting()
        #expect(await counter.value() == 2)

        vm.invalidateDatabaseSnapshotsForHealthSignalChange()
        await vm.reloadItems(reason: .selection)
        #expect(await counter.value() == 3, "Health 筛选快照必须在信号写入后失效")

        vm.healthAvailabilityFilter = .unknown
        await vm.awaitPendingListReloadForTesting()
        #expect(await counter.value() == 3, "不依赖 Health 的默认快照不应被连带淘汰")
    }

    @Test("DB Paging: reloadItems 后 items 是首页 pageSize 切片,全集只通过轻量 projection 获取")
    func reloadItemsSlicesToFirstPage() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }

        await vm.reloadItems()

        #expect(vm.items.count == HomeViewModel.initialPageSize, "数据库分页首屏展示 48 行")
        #expect(vm.items.map(\.id).prefix(3) == [1, 2, 3], "按 starred_at desc 排序后 id 升序在前")
        #expect(vm.filteredSorted.count == HomeViewModel.initialPageSize, "数据库分页模式下 filteredSorted 只镜像已加载行")
        #expect(vm.visibleRepoTotalCount == 100, "标题总数必须是当前查询全量,不能只显示已加载页")
        #expect(await vm.selectionSnapshotsForCurrentQuery().count == 100, "全集语义改走 id/owner/name 轻量 projection")
        #expect(vm.currentPage == 3, "48 行首屏仍以旧页大小换算为 3 页，保证定位语义不变")
        #expect(vm.hasMore == true, "100 > pageSize → 还有更多可加载")
    }

    @Test("R-07: loadMoreIfNeeded 推进 currentPage 让 items 增长一页")
    func loadMoreAdvancesItems() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()

        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.count == 88, "首屏 48 行后按小步策略追加 40 行")
        #expect(vm.visibleRepoTotalCount == 100, "append 后标题总数仍应保持当前查询全量")
        #expect(vm.currentPage == 5, "88 行按 20 行页语义换算为 5 页")
        #expect(vm.hasMore == true, "100 > 已加载条数,后续仍有更多")
    }

    @Test("DB Paging: append 复用已发布总数且不重复 COUNT")
    func loadMoreReusesPublishedTotalCount() async throws {
        let pageFetchCounter = DatabaseFetchCounter()
        let countFetchCounter = DatabaseFetchCounter()
        let (vm, db) = try makeSUT(
            beforeDatabasePageFetchForTesting: {
                await pageFetchCounter.recordFetch()
            },
            beforeDatabaseListCountFetchForTesting: {
                await countFetchCounter.recordFetch()
            }
        )
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }

        await vm.reloadItems()
        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()

        #expect(await pageFetchCounter.value() == 2, "首屏和 append 都必须查询各自 page")
        #expect(await countFetchCounter.value() == 1, "append 应复用首屏总数，避免重复 COUNT(*)")
        #expect(vm.visibleRepoTotalCount == 100)
    }

    @Test("深分页追加后选中详情命中已加载前缀索引")
    func deepSelectionUsesLoadedRepoIndex() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...200 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()

        #expect(vm.loadedRepoPosition(for: 48) == 47)
        #expect(vm.items[vm.loadedRepoPosition(for: 48)!].id == 48)
        #expect(vm.loadedRepoPosition(for: 100) == nil)

        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.count == 88)
        #expect(vm.loadedRepoPosition(for: 88) == 87)
        #expect(vm.items[vm.loadedRepoPosition(for: 88)!].id == 88)
        #expect(vm.loadedRepoPosition(for: 100) == nil)
    }

    @Test("R-07: loadMoreIfNeeded 在 hasMore = false 时幂等不动 currentPage")
    func loadMoreIdempotentWhenNoMore() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...30 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()
        vm.loadMoreIfNeeded()   // currentPage = 2, items = 30
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.count == 30)
        #expect(vm.hasMore == false, "30 not > 30")
        let pageBeforeRetry = vm.currentPage

        vm.loadMoreIfNeeded()
        vm.loadMoreIfNeeded()

        #expect(vm.currentPage == pageBeforeRetry, "guard hasMore: 不应继续推进")
        #expect(vm.items.count == 30)
    }

    @Test("R-07: loadMoreIfNeeded 走 .append 路径不 bump itemsRevision（保滚动位置）")
    func loadMoreDoesNotBumpRevision() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()
        let revisionBefore = vm.itemsRevision

        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.itemsRevision == revisionBefore,
                "数据库分页追加必须保持同一 List snapshot，避免滚动过程中整栏重建")
    }

    @Test("DB Paging: 1856 条一路滚到底能全部 offset append，且 append 不 bump itemsRevision")
    func databasePagingLoadsLargeListToEndWithStableRevision() async throws {
        let (vm, db) = try makeSUT()
        let total = 1_856
        for i in 1...total {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()
        let revisionAfterFirstPage = vm.itemsRevision

        var guardCount = 0
        while vm.hasMore {
            guardCount += 1
            #expect(guardCount < 200, "防止分页状态异常导致测试死循环")
            vm.loadMoreIfNeeded()
            await vm.awaitPendingListReloadForTesting()
        }

        #expect(vm.items.count == total, "滚到底后必须加载出全部 starred repos")
        #expect(vm.visibleRepoTotalCount == total, "1856 大数量下标题总数应等于当前查询全量")
        #expect(vm.filteredSorted.count == total,
                "DB 分页模式下 filteredSorted 镜像已加载全集")
        #expect(vm.currentPage == Int(ceil(Double(total) / Double(HomeViewModel.pageSize))))
        #expect(vm.itemsRevision == revisionAfterFirstPage,
                "后续 92 次左右 append 都不应 bump snapshot，否则 List 会持续重建并掉帧")
    }

    @Test("DB Paging: 状态角标只加载当前页和追加页,不回退到全表 statusMap")
    func databasePagingLoadsStatusMapForVisiblePagesOnly() async throws {
        let (vm, db) = try makeSUT()
        let noteRepo = GRDBRepoNoteRepository(database: db)
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        try await noteRepo.updateStatus(repoId: 25, status: .read)
        try await noteRepo.updateStatus(repoId: 95, status: .using)

        await vm.reloadItems()

        #expect(vm.statusMap[1] == .using, "首屏状态应可立即显示")
        #expect(vm.statusMap[25] == .read, "首屏 48 行内的状态应可立即显示")
        #expect(vm.statusMap[95] == nil, "远端页状态不应污染当前分页快照")

        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.statusMap[25] == .read, "追加页合并不能覆盖首屏状态")
        #expect(vm.statusMap[95] == nil, "第二页仍未包含 repo 95,状态 map 不应提前全表扩张")

        vm.loadMoreIfNeeded()
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.statusMap[95] == .using, "第三次追加到 168 行后再合并 repo 95 的状态")
    }

    // MARK: - R-07.1 修复 follow-up（2026-06-16 dong4j）

    @Test("R-07.1: sync 完成后数据扩张，保留当前页并恢复 hasMore")
    func hasMoreFlipsAfterFilteredSortedGrows() async throws {
        let (vm, db) = try makeSUT()
        // 模拟 sync 拉到 page 1（100 条）
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()

        // 模拟用户在 sync 期间滚到底,触发 loadMoreIfNeeded 直到 items 涨到 100
        var initialDrainGuard = 0
        while vm.hasMore {
            initialDrainGuard += 1
            #expect(initialDrainGuard < 20, "防止分页状态异常导致测试死循环")
            vm.loadMoreIfNeeded()
            await vm.awaitPendingListReloadForTesting()
        }
        #expect(vm.items.count == 100)
        let pageBeforeExpansion = vm.currentPage
        #expect(vm.hasMore == false, "用户已把 items 滚到 filteredSorted 末尾")

        // 模拟 sync 继续拉,DB 总数从 100 → 200
        for i in 101...200 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }

        // 模拟 sync 完成事件：HomeView .task(id: syncManager.state) 调 reloadItems(forceRefresh: true)
        await vm.reloadItems(forceRefresh: true)

        // R-07 既有 preserveScrollPosition contract：不抢用户滚动位置
        #expect(vm.currentPage == pageBeforeExpansion, "preserveScrollPosition: currentPage 不应被重置")
        #expect(vm.items.count == 100, "sliceToCurrentPage itemsIdentical short-circuit: items 切片不应抖动")
        #expect(vm.filteredSorted.count == 100, "数据库分页模式下 filteredSorted 只镜像当前累计页")
        #expect(await vm.selectionSnapshotsForCurrentQuery().count == 200, "DB 总数扩张后全集 projection 应反映 200 条")

        // R-07.1 修复 contract：filteredSorted 扩张后,hasMore 必须翻回 true。
        // 共享分页组件会重新评估进入视口的尾行，用户可以继续滚动。
        #expect(vm.hasMore == true,
                "R-07.1 contract: filteredSorted 200 > items 100,hasMore 必须翻 false→true")
    }

    @Test("R-07.1: hasMore 翻 false→true 后调 loadMoreIfNeeded,items 必须能增长一页")
    func loadMoreAfterHasMoreFlippedExtendsItems() async throws {
        let (vm, db) = try makeSUT()
        for i in 1...100 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems()
        var initialDrainGuard = 0
        while vm.hasMore {
            initialDrainGuard += 1
            #expect(initialDrainGuard < 20, "防止分页状态异常导致测试死循环")
            vm.loadMoreIfNeeded()
            await vm.awaitPendingListReloadForTesting()
        }
        #expect(vm.hasMore == false)

        // sync 期间继续拉数据 → 200 条
        for i in 101...200 {
            try await insertRepo(db, id: Int64(i), fullName: "o/r\(i)", starredAt: starredAt(forID: i))
        }
        await vm.reloadItems(forceRefresh: true)
        #expect(vm.hasMore == true)

        let page = RepoCardPaginationPage(
            identity: "stars", visibleItemCount: vm.items.count, loadedItemCount: vm.items.count, hasMore: vm.hasMore
        )
        let gate = RepoCardPaginationGate()
        gate.update(page, isLoading: false)
        #expect(!gate.claim(page, appearingIndex: 0))
        if gate.claim(page, appearingIndex: vm.items.count - 1) {
            vm.loadMoreIfNeeded()
        }
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.count == 140,
                "100 行仍在浅层窗口内，本次继续小步追加 40 行")
        #expect(vm.hasMore == true, "140 < 200，后续仍有更多可加载")
    }
}

/// 只挂起第一次 DB query；第二个不同 identity 的 query 可直接完成，用于稳定复现竞态。
private actor FirstDatabaseFetchGate {
    private var callCount = 0
    private var firstCallContinuation: CheckedContinuation<Void, Never>?
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []

    func blockFirstCall() async {
        callCount += 1
        guard callCount == 1 else { return }
        let waiters = blockedWaiters
        blockedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            firstCallContinuation = continuation
        }
    }

    func waitUntilFirstCallIsBlocked() async {
        if firstCallContinuation != nil { return }
        await withCheckedContinuation { continuation in
            blockedWaiters.append(continuation)
        }
    }

    func resumeFirstCall() {
        firstCallContinuation?.resume()
        firstCallContinuation = nil
    }

    func totalCallCount() -> Int {
        callCount
    }
}

private actor DatabaseFetchCounter {
    private var count = 0

    func recordFetch() {
        count += 1
    }

    func value() -> Int {
        count
    }
}
