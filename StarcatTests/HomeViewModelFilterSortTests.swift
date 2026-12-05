//
//  HomeViewModelFilterSortTests.swift
//  StarcatTests
//
//  W4-4 D1/D2：HomeViewModel 排序 + 过滤(Archived/Fork)的端到端验证。
//
//  覆盖路径:
//  - reloadItems 后 items 已按 sortOption 排序
//  - sortOption 改变 → applyView 立即更新 items（不重 fetch）
//  - hideArchived / hideForks 改变 → 立即过滤
//  - 过滤掉选中行 → selectedRepoID 自动清空
//

import Testing
import Foundation
import GRDB
@testable import Starcat

@MainActor
@Suite("HomeViewModel filter+sort (D1+D2)")
struct HomeViewModelFilterSortTests {

    /// 构造一组带 isArchived / isFork / stars / starredAt 控制的 fixture,
    /// 供本 Suite 多个 case 复用。直接走 SQL,避免依赖 GitHubRepoDTO 整套结构。
    private func insertRepo(
        _ db: any DatabaseManaging,
        id: Int64,
        fullName: String,
        stars: Int,
        starredAt: String,
        language: String? = nil,
        isArchived: Bool = false,
        isFork: Bool = false,
        isStarred: Bool = true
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
                    ?, 'o', ?, ?, NULL, ?,
                    ?, 0, 0, NULL, NULL,
                    NULL, ?, NULL, NULL,
                    0, ?, ?, ?,
                    NULL, NULL, NULL, ?, '2026-05-30T00:00:00Z'
                )
                """,
                arguments: [
                    id,
                    fullName.split(separator: "/").last.map(String.init) ?? "n",
                    fullName,
                    language,
                    stars,
                    "https://github.com/\(fullName)",
                    isFork,
                    isArchived,
                    isStarred,
                    starredAt
                ]
            )
        }
    }

    private func makeSUT(wikiRoot: URL? = nil) throws -> (HomeViewModel, any DatabaseManaging, GRDBRepoNoteRepository) {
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
            wikiAvailabilityRootForTesting: wikiRoot
        )
        return (vm, db, noteRepo)
    }

    private func makeStarList(id: String, name: String, position: Int) -> GitHubStarListRemoteRecord {
        GitHubStarListRemoteRecord(
            id: id,
            name: name,
            description: nil,
            isPrivate: false,
            position: position,
            createdAt: nil,
            updatedAt: nil
        )
    }

    @Test("今日 Star 计数独立于筛选，跨天和时区变化后重新计算")
    func dailyStarCountsFollowCalendarInsteadOfListFilters() async throws {
        let (vm, db, _) = try makeSUT()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-08T12:00:00+08:00"))
        try await insertRepo(db, id: 1, fullName: "o/today", stars: 10,
                             starredAt: "2026-11-07T17:00:00Z", isFork: true)
        try await insertRepo(db, id: 2, fullName: "o/yesterday", stars: 20,
                             starredAt: "2026-11-07T15:59:59Z")
        try await insertRepo(db, id: 3, fullName: "o/tomorrow", stars: 30,
                             starredAt: "2026-11-08T16:00:00Z")
        try await insertRepo(db, id: 4, fullName: "o/unstarred", stars: 40,
                             starredAt: "2026-11-08T01:00:00Z", isStarred: false)
        try await insertRepo(db, id: 5, fullName: "o/early-morning", stars: 50,
                             starredAt: "2026-11-07T18:00:00Z")
        vm.hideForks = true
        vm.searchQuery = "no-matching-repository"
        await vm.refreshStarCounts(now: now, calendar: calendar)
        #expect(vm.totalCount == 4)
        #expect(vm.todayStarCount == 2, "被筛掉的 Fork 仍应计入账号的今日 Star")

        // 改成 UTC 后，两条本地凌晨记录归到前一天，id=3 则落在 UTC 当天。
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        await vm.refreshStarCounts(now: now, calendar: calendar)
        #expect(vm.todayStarCount == 1)

        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: now))
        await vm.refreshStarCounts(now: tomorrow, calendar: calendar)
        #expect(vm.todayStarCount == 1)
        let dayAfter = try #require(calendar.date(byAdding: .day, value: 2, to: now))
        await vm.refreshStarCounts(now: dayAfter, calendar: calendar)
        #expect(vm.todayStarCount == 0)
    }

    @Test("今日 Star 计数随应用内刷新与同步侧栏刷新变化，重复刷新不累加")
    func dailyStarCountsRefreshAfterWrites() async throws {
        let (vm, db, _) = try makeSUT()
        let now = Date()
        let timestamp = ISO8601DateFormatter().string(from: now)
        let repo = GRDBRepoRepository(database: db)
        await vm.refreshSidebar()
        #expect(vm.todayStarCount == 0)

        try await insertRepo(db, id: 1, fullName: "o/in-app", stars: 1, starredAt: timestamp)
        await vm.refreshStarCounts()
        #expect(vm.totalCount == 1 && vm.todayStarCount == 1)

        try await insertRepo(db, id: 2, fullName: "o/external-sync", stars: 2, starredAt: timestamp)
        await vm.refreshSidebar()
        await vm.refreshSidebar()
        #expect(vm.totalCount == 2 && vm.todayStarCount == 2)

        try await repo.markUnstarred(repoId: 1, userID: 100)
        await vm.refreshStarCounts()
        #expect(vm.totalCount == 1 && vm.todayStarCount == 1)

        vm.resetAllStateForUserSwitch()
        #expect(vm.totalCount == 0 && vm.todayStarCount == 0)
    }

    @Test("已取消的 Star 统计任务不得把结果发布到新账号")
    func cancelledStarCountRefreshDoesNotPublish() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/old-account", stars: 1,
                             starredAt: ISO8601DateFormatter().string(from: Date()))
        let refresh = Task { await vm.refreshStarCounts() }
        refresh.cancel()
        await refresh.value
        #expect(vm.totalCount == 0 && vm.todayStarCount == 0)
    }

    @Test("许可证全局状态在数据库与内存列表回切一致，重置不保留旧缓存")
    func licenseGlobalStateAndReset() async throws {
        let (vm, db, _) = try makeSUT()
        for id in 1...3 {
            try await insertRepo(db, id: Int64(id), fullName: "license/repo\(id)", stars: id,
                                 starredAt: "2026-05-01T00:00:00Z", language: "Swift")
        }
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE repos SET license = 'MIT' WHERE id = 1")
            try db.execute(sql: "UPDATE repos SET license = 'Apache-2.0' WHERE id = 2")
        }
        await vm.reloadItems()
        vm.licenseFilter = RepoLicenseFilter(["MIT", "Apache-2.0"])
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)) == [1, 2])
        #expect(vm.hasActiveFilter)
        #expect(vm.persistentGlobalFilterState.licenseFilter == vm.licenseFilter)
        vm.licenseFilter = RepoLicenseFilter([RepoLicenseFilter.unknownKey])
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [3])
        vm.licenseFilter = RepoLicenseFilter(["MIT", "Apache-2.0"])
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)) == [1, 2])
        vm.resetAllFilters()
        await vm.awaitPendingListReloadForTesting()
        #expect(!vm.licenseFilter.isActive)
        #expect(Set(vm.items.map(\.id)) == [1, 2, 3])
    }

    @Test("许可证候选在连续筛选和清空期间保持稳定，过期计数仍不可用")
    func licenseOptionsSurviveFilterCountInvalidation() async throws {
        let (vm, db, _) = try makeSUT()
        for id in 1...3 {
            try await insertRepo(db, id: Int64(id), fullName: "license/option\(id)", stars: id,
                                 starredAt: "2026-05-01T00:00:00Z")
        }
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE repos SET license = 'MIT' WHERE id = 1")
            try db.execute(sql: "UPDATE repos SET license = 'Apache-2.0' WHERE id = 2")
        }
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        let options = vm.sidebarLicenseOptions
        #expect(options == RepoLicenseFilter.options(["MIT", "Apache-2.0", nil]))

        // 在异步统计尚未返回的同一主线程片段内连续切换，重现原来的“先清空再补回”。
        let selections: [([String], Int)] = [(["MIT"], 1), (["MIT", "Apache-2.0"], 2), (["LicenseRef-NoMatch"], 0), ([], 3)]
        for (values, expectedCount) in selections {
            vm.setGlobalFilterFromUser(\.licenseFilter, to: RepoLicenseFilter(values))
            if !values.isEmpty { #expect(vm.sidebarFacetCounts == nil) }
            #expect(vm.sidebarLicenseOptions == options)
            await vm.awaitPendingListReloadForTesting()
            #expect(vm.sidebarLicenseOptions == options)
            await vm.refreshSidebarFacetCounts()
            #expect(vm.sidebarLicenseOptions == options)
            #expect(vm.sidebarFacetCounts != nil)
            #expect(vm.visibleRepoTotalCount == expectedCount)
        }
        #expect(Set(vm.items.map(\.id)) == [1, 2, 3])
    }

    @Test("许可证候选不泄漏到新分类、搜索或真实数据版本")
    func licenseOptionsRejectDifferentSources() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "license/source", stars: 1,
                             starredAt: "2026-05-01T00:00:00Z")
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE repos SET license = 'MIT' WHERE id = 1")
        }
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarLicenseOptions.contains("mit"))

        vm.searchQuery = "different"
        #expect(vm.sidebarLicenseOptions.isEmpty)
        vm.searchQuery = ""
        #expect(vm.sidebarLicenseOptions.contains("mit"))

        vm.selectSidebarFromUser(.library)
        #expect(vm.sidebarLicenseOptions.isEmpty)
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        #expect(!vm.sidebarLicenseOptions.contains("mit"))

        vm.selectSidebarFromUser(.allStars)
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE repos SET license = 'Apache-2.0' WHERE id = 1")
        }
        await vm.reloadItems(forceRefresh: true)
        #expect(vm.sidebarLicenseOptions.isEmpty)
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarLicenseOptions.contains("apache-2.0"))
        #expect(!vm.sidebarLicenseOptions.contains("mit"))
    }

    // MARK: - D1 排序

    /// 同时包含未 Star 知识库、多标签仓库、库外仓库和无语言仓库，防止计数退回全局 Stars。
    private func makeFacetSUT(wikiRoot: URL? = nil) async throws -> (HomeViewModel, any DatabaseManaging) {
        let (vm, db, notes) = try makeSUT(wikiRoot: wikiRoot)
        let tagRepo = GRDBTagRepository(database: db)
        let assignments = GRDBRepoTagRepository(database: db)
        let suffix = UUID().uuidString
        for (id, language) in [(1, "Swift"), (2, "Rust"), (3, "Swift"), (4, "Swift"), (5, "")] {
            try await insertRepo(
                db, id: Int64(id), fullName: "o/facet-\(id)-\(suffix)", stars: 0,
                starredAt: "2026-05-01T00:00:00Z", language: language.isEmpty ? nil : language,
                isStarred: id != 1
            )
            if id != 4 { try await notes.updateLibraryState(repoId: Int64(id), state: .inLibrary) }
        }
        for id in ["mac", "tool"] { try await tagRepo.create(.fixture(id: id)) }
        for (repoID, tagID) in [(1, "mac"), (2, "mac"), (2, "tool"), (3, "tool"), (4, "tool")] {
            try await assignments.addTag(repoId: Int64(repoID), tagId: tagID)
        }
        vm.interestedLanguages = ["Swift", "Rust"]
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebar()
        vm.selectSidebarFromUser(.library)
        await vm.awaitPendingListReloadForTesting()
        return (vm, db)
    }

    @Test("侧栏分面：标签和语言可按任意顺序叠加，保留知识库范围与未 Star 仓库")
    func sidebarFacetsKeepScopeAndExcludeTheirOwnFilter() async throws {
        let (vm, _) = try await makeFacetSUT()
        for languageFirst in [false, true] {
            vm.clearSelectedTags()
            vm.clearSidebarLanguageFilter()
            if languageFirst { vm.toggleLanguageFilterFromUser(.language("Swift")) }
            vm.toggleSelectedTag("mac")
            if !languageFirst { vm.toggleLanguageFilterFromUser(.language("Swift")) }
            await vm.awaitPendingListReloadForTesting()
            await vm.refreshSidebarFacetCounts()

            #expect(vm.selection == .library)
            #expect(vm.items.map(\.id) == [1])
            #expect(vm.sidebarFacetCounts?.languageTotal == 2)
            #expect(vm.sidebarFacetCounts?.languages == [
                LanguageStat(language: "Rust", count: 1), LanguageStat(language: "Swift", count: 1)
            ])
            #expect(vm.sidebarFacetCounts?.tags == ["mac": 1, "tool": 1])
        }

        vm.toggleSelectedTag("tool")
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(Set(vm.items.map(\.id)) == [1, 3], "标签之间是 OR，且库外的 4 不应混入")
        #expect(vm.sidebarFacetCounts?.languageTotal == 3)

        vm.clearSidebarLanguageFilter()
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.selectedTagIds == ["mac", "tool"])
        #expect(Set(vm.items.map(\.id)) == [1, 2, 3])
    }

    @Test("勾选标签保留有效计数，语言和基础分类变化仍使旧计数失效")
    func sidebarTagCountsStayStableWhileTogglingTags() async throws {
        let (vm, _) = try await makeFacetSUT()
        await vm.refreshSidebarFacetCounts()
        let counts = try #require(vm.sidebarTagCounts)
        let widthBounds = vm.sidebarTagCountUpperBounds
        #expect(widthBounds == ["mac": 2, "tool": 3], "宽度上界包含未 Star 和当前分类外的本地关联")

        for tagID in ["mac", "tool", "mac", "tool"] {
            vm.toggleSelectedTag(tagID)
            #expect(vm.sidebarTagCounts == counts, "异步刷新开始前也不能闪回占位")
            await vm.awaitPendingListReloadForTesting()
            #expect(vm.sidebarTagCounts == counts, "等待计数返回期间保持有效数字")
            await vm.refreshSidebarFacetCounts()
            #expect(vm.sidebarTagCounts == counts)
            #expect(vm.sidebarTagCountUpperBounds == widthBounds)
        }

        vm.toggleLanguageFilterFromUser(.language("Swift"))
        #expect(vm.sidebarTagCounts == nil, "语言改变会改变标签计数，不能复用")
        #expect(vm.sidebarTagCountUpperBounds == widthBounds, "失效占位沿用相同布局宽度")
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarTagCounts == ["mac": 1, "tool": 1])

        vm.selectSidebarFromUser(.allStars)
        #expect(vm.sidebarTagCounts == nil)
        #expect(vm.sidebarTagCountUpperBounds == widthBounds)
        await vm.awaitPendingListReloadForTesting()
    }

    @Test("切换侧栏语言保留有效语言计数，标签和基础分类变化仍使旧计数失效")
    func sidebarLanguageCountsStayStableWhileTogglingLanguages() async throws {
        let (vm, _) = try await makeFacetSUT()
        await vm.refreshSidebarFacetCounts()
        let stats = try #require(vm.sidebarLanguageStats)
        #expect(vm.sidebarLanguageTotal == 4)

        for filter in [RepoLanguageFilter.language("Swift"), .language("Rust"), .language("Rust")] {
            vm.toggleLanguageFilterFromUser(filter)
            #expect(vm.sidebarLanguageStats == stats, "异步刷新开始前也不能闪回横杠")
            await vm.awaitPendingListReloadForTesting()
            #expect(vm.sidebarLanguageStats == stats, "等待标签计数返回期间保持有效语言数字")
            await vm.refreshSidebarFacetCounts()
            #expect(vm.sidebarLanguageStats == stats)
        }

        vm.toggleSelectedTag("mac")
        #expect(vm.sidebarLanguageStats == nil, "标签改变会真实改变语言计数，不能复用")
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarLanguageTotal == 2)

        vm.selectSidebarFromUser(.allStars)
        #expect(vm.sidebarLanguageStats == nil, "基础分类变化后不能展示上一分类的语言计数")
        await vm.awaitPendingListReloadForTesting()
    }

    @Test("内存筛选路径切换侧栏语言也保留有效语言计数")
    func sidebarLanguageCountsStayStableInMemoryScope() async throws {
        let (vm, _) = try await makeFacetSUT()
        vm.selectSidebarFromUser(.smartCollection(.using))
        await vm.awaitPendingListReloadForTesting()
        // 单测没有 SidebarView 的 `.task(id:)` 驱动，切换分类后显式补齐真实列表加载。
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        let stats = try #require(vm.sidebarLanguageStats)
        let countQuery = vm.sidebarFacetQuery.languageCountQuery

        vm.toggleLanguageFilterFromUser(.language("Swift"))
        #expect(vm.sidebarLanguageStats == stats, "筛选动作开始时不能闪回横杠")
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.sidebarFacetQuery.languageCountQuery == countQuery)
        #expect(vm.sidebarLanguageStats == stats, "内存列表重算后仍应复用同一组语言计数")
    }

    @Test("智能集合选中后标签计数可用；缓存命中回写不能冲成占位符")
    func smartCollectionSidebarTagCountsSurviveCacheHitReload() async throws {
        let (vm, _) = try await makeFacetSUT()
        // insertRepo 的 topics 为 NULL → topicsArray 空 → 命中 needsReview。
        vm.selectSidebarFromUser(.smartCollection(.needsReview))
        await vm.awaitPendingListReloadForTesting()
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()

        let counts = try #require(vm.sidebarTagCounts)
        #expect(!counts.isEmpty, "需要复查集合内应能统计到标签数字，不能是 nil 占位")

        // 未过期缓存命中会 loadFromCache → applyView no-op / 相同 ID rawItems 回写；
        // 这些路径不得再抬高 derivedRevision，否则侧栏会一直停在「—」。
        await vm.reloadItems()
        #expect(vm.sidebarTagCounts == counts, "缓存命中回写后不得把标签数字冲成 —")
    }

    @Test("主导航和 GitHub 分组清理局部筛选，保留全局条件；无标签范围只禁用标签筛选")
    func sidebarNavigationResetsOnlyLocalFilters() async throws {
        let (vm, _) = try await makeFacetSUT()
        vm.setCategorizedLanguageFiltersFromUser(["Swift", "Rust"])
        vm.setGlobalFilterFromUser(\.hideArchived, to: true)
        for target in [SidebarItem.untagged, .githubStarList("list-1"), .githubStarListUngrouped, .allStars] {
            vm.selectedTagIds = ["mac"]
            vm.repoLanguageFilter = .language("Swift")
            vm.toggleTemporaryLanguageFilterFromDetail("Rust")
            vm.selectSidebarFromUser(target)
            #expect(vm.selectedTagIds.isEmpty)
            #expect(vm.repoLanguageFilter == .all)
            #expect(vm.temporaryGlobalFilterSession == nil)
            #expect(Set(vm.globalFilterLanguages) == ["Swift", "Rust"])
            #expect(vm.hideArchived)
        }
        vm.selectSidebarFromUser(.untagged)
        vm.toggleSelectedTag("mac")
        #expect(vm.selectedTagIds.isEmpty)
        vm.clearLanguageFiltersFromUser()
        await vm.awaitPendingListReloadForTesting()
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.items.map(\.id) == [5])
        #expect(vm.sidebarFacetCounts?.languageTotal == 1)
        #expect(vm.sidebarFacetCounts?.tags.isEmpty == true)
        #expect(vm.sidebarTagCounts == ["mac": 1, "tool": 3], "未分类置灰时仍展示全账号 Star 标签总量")

        vm.selectSidebarFromUser(.smartCollection(.noTags))
        #expect(!vm.canFilterByTags)
        #expect(vm.sidebarTagCounts == ["mac": 1, "tool": 3], "无标签智能集合沿用相同展示口径")

        vm.selectSidebarFromUser(.smartCollectionsHome)
        #expect(!vm.canFilterByTags, "智能集合首页尚未选卡片，标签只展示不筛选")
        #expect(vm.sidebarTagCounts == ["mac": 1, "tool": 3], "首页置灰时仍展示全账号 Star 标签总量，不能空墙")
        vm.toggleSelectedTag("mac")
        #expect(vm.selectedTagIds.isEmpty)
    }

    @Test("全局语言只清理互斥的局部语言，全部语言不清全局条件")
    func globalLanguagesReconcileLocalLanguage() async throws {
        let (vm, _) = try await makeFacetSUT()
        vm.toggleLanguageFilterFromUser(.language("Swift"))
        vm.setCategorizedLanguageFiltersFromUser(["Swift", "Rust"])
        #expect(vm.repoLanguageFilter == .language("Swift"))
        #expect(vm.languageFilterTitles.count == 2)
        #expect(vm.languageFilterTitles[0].contains("Rust"))
        #expect(vm.languageFilterTitles[1].contains("Swift"))
        vm.setCategorizedLanguageFiltersFromUser(["Rust"])
        #expect(vm.repoLanguageFilter == .all)
        vm.toggleLanguageFilterFromUser(.uncategorized)
        vm.setCategorizedLanguageFiltersFromUser(["Swift"])
        #expect(vm.repoLanguageFilter == .all)
        vm.toggleLanguageFilterFromUser(.other)
        vm.setCategorizedLanguageFiltersFromUser(["Go"])
        #expect(vm.repoLanguageFilter == .other)
        vm.clearSidebarLanguageFilter()
        #expect(vm.globalFilterLanguages == ["Go"])
        vm.toggleLanguageFilterFromUser(.language("Go"))
        vm.clearLanguageFiltersFromUser()
        #expect(vm.repoLanguageFilter == .language("Go"))
        await vm.awaitPendingListReloadForTesting()
    }

    @Test("侧栏计数独立于分页；查询变化立即丢弃旧数字，取消请求不能发布")
    func sidebarFacetCountsCoverAllPagesAndRejectObsoleteQueries() async throws {
        let (vm, db, _) = try makeSUT()
        let total = HomeViewModel.pageSize + 15
        for id in 1...total {
            try await insertRepo(db, id: Int64(id), fullName: "o/page-\(id)", stars: 0,
                                 starredAt: "2026-05-01T00:00:00Z", language: "Swift")
        }
        await vm.reloadItems()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.items.count == min(total, HomeViewModel.initialPageSize))
        #expect(vm.sidebarFacetCounts?.languageTotal == total)

        vm.setCategorizedLanguageFiltersFromUser(["Rust"])
        #expect(vm.sidebarFacetCounts == nil, "新查询不得展示 Swift 的旧计数")
        let cancelled = Task { await vm.refreshSidebarFacetCounts() }
        cancelled.cancel()
        await cancelled.value
        #expect(vm.sidebarFacetCounts == nil)
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarFacetCounts?.languageTotal == 0)
        #expect(vm.items.isEmpty)

        vm.clearLanguageFiltersFromUser()
        let obsolete = Task { await vm.refreshSidebarFacetCounts() }
        await Task.yield()
        vm.selectSidebarFromUser(.library)
        await obsolete.value
        #expect(vm.sidebarFacetCounts == nil, "已经返回的旧快照也不能用于新分类")
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarFacetCounts?.languageTotal == 0)
    }

    @Test("Wiki 内存回退与数据库分页保持相同的分面口径，并继续叠加全局语言")
    func sidebarFacetsPreserveWikiFallbackAndGlobalLanguage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-facets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (vm, db) = try await makeFacetSUT(wikiRoot: root)
        vm.toggleSelectedTag("mac")
        vm.toggleLanguageFilterFromUser(.language("Swift"))
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        let databaseCounts = vm.sidebarFacetCounts

        // 没有探测记录是 unknown，不能混入「已确认无 Wiki」；使用独立目录验证这条约束。
        vm.setGlobalFilterFromUser(\.wikiAvailabilityFilter, to: .missing)
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarFacetCounts?.languageTotal == 0)
        #expect(vm.items.isEmpty)

        let cache = DiskWikiCache(rootOverride: root)
        for repo in try await GRDBRepoRepository(database: db).fetchKnowledgeRepos() {
            let item = WikiStatusItem(
                source: .deepWiki, status: .notIndexed,
                url: try #require(URL(string: "https://deepwiki.com/\(repo.owner)/\(repo.name)")),
                probeMethod: "GET", httpStatus: 404, matchedSignals: nil
            )
            try cache.save(snapshot: WikiCacheSnapshot(
                owner: repo.owner, repo: repo.name, probedAt: Date(),
                nextProbeAt: WikiCacheSnapshot.computeNextProbeAt(items: [item]), items: [item]
            ))
        }
        await vm.reloadItems(forceRefresh: true)
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarFacetCounts == databaseCounts)
        #expect(vm.items.map(\.id) == [1])

        vm.setCategorizedLanguageFiltersFromUser(["Swift"])
        await vm.awaitPendingListReloadForTesting()
        await vm.refreshSidebarFacetCounts()
        #expect(vm.sidebarFacetCounts?.languages == [LanguageStat(language: "Swift", count: 1)])
        #expect(vm.sidebarFacetCounts?.tags == ["mac": 1, "tool": 1])
    }

    @Test("D1: reloadItems 后按默认 starredAtDesc 排序")
    func defaultSortAfterReload() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/aaa", stars: 100, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/zzz", stars: 1, starredAt: "2026-05-30T00:00:00Z")

        await vm.reloadItems()

        #expect(vm.items.map(\.id) == [2, 1], "默认 starredAtDesc → 最近 star 在前")
    }

    @Test("Repo Pin: DB 分页加载持久状态，取消后恢复当前排序")
    func repoPinReordersDatabasePagedList() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/older", stars: 1, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/newer", stars: 1, starredAt: "2026-05-30T00:00:00Z")
        try await db.writer.write { db in
            try db.execute(
                sql: "INSERT INTO repo_pins (repo_id, pinned_at) VALUES (?, ?)",
                arguments: [Int64(1), 100.0]
            )
        }
        await vm.reloadItems()
        #expect(vm.isRepoPinned(1))
        #expect(vm.items.map(\.id) == [1, 2])

        try await vm.setRepoPinned(repoId: 1, pinned: false)
        #expect(!vm.isRepoPinned(1))
        #expect(vm.items.map(\.id) == [2, 1])

        try await vm.setRepoPinned(repoId: 1, pinned: true)
        #expect(vm.items.map(\.id) == [1, 2])
    }

    @Test("Repo Pin: 匿名库切到用户库后重新加载持久状态")
    func repoPinReloadsAfterDatabaseScopeChange() async throws {
        let (vm, db, _) = try makeSUT()

        // 先模拟冷启动阶段读取匿名库：此时 Pin 表为空，但 ViewModel 会记住“已加载”。
        await vm.reloadItems()
        #expect(!vm.isRepoPinned(1))

        // AuthSession 恢复成功后，DatabaseManager 会把同一组 Repository 切到用户库。
        try await db.reopen(userId: 42)
        try await insertRepo(db, id: 1, fullName: "o/older", stars: 1, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/newer", stars: 1, starredAt: "2026-05-30T00:00:00Z")
        try await db.writer.write { db in
            try db.execute(
                sql: "INSERT INTO repo_pins (repo_id, pinned_at) VALUES (?, ?)",
                arguments: [Int64(1), 100.0]
            )
        }

        vm.invalidateRepoPinsForDatabaseChange()
        await vm.reloadItems(forceRefresh: true)

        #expect(vm.isRepoPinned(1))
        #expect(vm.items.map(\.id) == [1, 2])
    }

    @Test("Repo Pin: Smart Collection 内存路径也立即按置顶排序")
    func repoPinReordersSmartCollection() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/older", stars: 1, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/newer", stars: 1, starredAt: "2026-05-30T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        try await noteRepo.updateStatus(repoId: 2, status: .using)
        vm.selectSidebar(.smartCollection(.using))
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [2, 1])

        try await vm.setRepoPinned(repoId: 1, pinned: true)

        #expect(vm.isRepoPinned(1))
        #expect(vm.items.map(\.id) == [1, 2])
    }

    @Test("Repo Pin: 关键词搜索期间不重排搜索结果")
    func repoPinDoesNotOverrideKeywordSearchOrder() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/common-older", stars: 1, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/common-newer", stars: 1, starredAt: "2026-05-30T00:00:00Z")
        await vm.reloadItems()
        try await vm.setRepoPinned(repoId: 1, pinned: true)
        #expect(vm.items.map(\.id) == [1, 2])

        vm.submitSearch("common")
        await vm.reloadItems(forceRefresh: true)

        #expect(vm.items.map(\.id) == [2, 1], "搜索期间应继续使用原有搜索/排序规则，不应用 Pin 分组")
    }

    @Test("D1: sortOption 改成 starsDesc → 通过数据库分页重查当前页")
    func switchSortReorders() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/aaa", stars: 100, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/zzz", stars: 1, starredAt: "2026-05-30T00:00:00Z")
        await vm.reloadItems()
        let revisionAfterReload = vm.itemsRevision

        vm.sortOption = .starsDesc
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.map(\.id) == [1, 2], "starsDesc: 100 stars 在前")
        #expect(vm.itemsRevision == revisionAfterReload + 1, "排序切换应发布新的列表快照版本，避免 SwiftUI 对旧 List 做大规模 move diff")
    }

    @Test("DB Paging: 未过期 snapshot 命中时普通 reload 跳过 DB，forceRefresh 才重查")
    func cacheHitSkipsDatabaseUntilForced() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/old", stars: 1, starredAt: "2026-05-01T00:00:00Z")
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [1])

        try await insertRepo(db, id: 2, fullName: "o/new", stars: 1, starredAt: "2026-05-02T00:00:00Z")

        // 数据库分页首屏 snapshot 是普通 reload / 切回分类的事实源；
        // 同步完成、标签变更等真实写库路径必须传 forceRefresh: true。
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [1], "未 forceRefresh 时不应绕过未过期 snapshot 重查 DB")

        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.map(\.id) == [2, 1])
    }

    // MARK: - D2 过滤

    @Test("D2: hideArchived = true → 隐藏 archived 仓库")
    func hideArchivedFilters() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z", isArchived: true)
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z", isArchived: false)
        await vm.reloadItems()
        #expect(vm.items.count == 2)

        vm.hideArchived = true
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.map(\.id) == [2])
    }

    @Test("D2: hideForks = true → 隐藏 fork 仓库")
    func hideForksFilters() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/x", stars: 0, starredAt: "2026-05-01T00:00:00Z", isFork: true)
        try await insertRepo(db, id: 2, fullName: "o/y", stars: 0, starredAt: "2026-05-02T00:00:00Z", isFork: false)
        await vm.reloadItems()

        vm.hideForks = true
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.map(\.id) == [2])
    }

    @Test("D2: 同时 hideArchived + hideForks → 两类都隐藏")
    func bothFiltersStack() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/normal", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/archived", stars: 0, starredAt: "2026-05-02T00:00:00Z", isArchived: true)
        try await insertRepo(db, id: 3, fullName: "o/forked", stars: 0, starredAt: "2026-05-03T00:00:00Z", isFork: true)
        await vm.reloadItems()

        vm.hideArchived = true
        vm.hideForks = true
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.map(\.id) == [1])
        #expect(vm.hasActiveFilter)
    }

    @Test("临时全局筛选覆盖当前列表但不改持久值，切分类或用户接管后失效")
    func temporaryGlobalFilterSessionLifecycle() async throws {
        let (vm, _, _) = try makeSUT()
        vm.hideArchived = true

        var temporary = GlobalRepoFilterState.neutral
        temporary.statusFilter = .unread
        vm.applyTemporaryGlobalFilters(
            temporary,
            requestID: UUID(),
            anchorSelection: .library,
            returnPage: .insights
        )

        #expect(vm.persistentGlobalFilterState.hideArchived)
        #expect(!vm.effectiveGlobalFilterState.hideArchived)
        #expect(vm.effectiveGlobalFilterState.statusFilter == .unread)
        #expect(vm.temporaryGlobalFilterSession?.returnPage == .insights)

        vm.clearTemporaryGlobalFiltersIfNeeded(for: .library)
        #expect(vm.temporaryGlobalFilterSession != nil)

        vm.clearTemporaryGlobalFiltersIfNeeded(for: .allStars)
        #expect(vm.temporaryGlobalFilterSession == nil)
        #expect(vm.effectiveGlobalFilterState.hideArchived)

        vm.applyTemporaryGlobalFilters(
            temporary,
            requestID: UUID(),
            anchorSelection: .allStars
        )
        vm.setGlobalFilterFromUser(\.starFilter, to: .starred)

        #expect(vm.temporaryGlobalFilterSession == nil)
        #expect(vm.persistentGlobalFilterState.hideArchived)
        #expect(vm.persistentGlobalFilterState.starFilter == .starred)
        #expect(vm.effectiveGlobalFilterState.statusFilter == nil)
        await vm.awaitPendingListReloadForTesting()
    }

    @Test("详情语言点击只叠加当前分类临时筛选，再点一次或离开分类后恢复")
    func detailLanguageFilterIsTemporaryAndScopedToSelection() async throws {
        let (vm, _, _) = try makeSUT()
        vm.hideArchived = true

        vm.toggleTemporaryLanguageFilterFromDetail(" Swift ")

        #expect(vm.persistentGlobalFilterState.hideArchived)
        #expect(vm.persistentGlobalFilterState.repoLanguageFilter == .all)
        #expect(vm.effectiveGlobalFilterState.hideArchived)
        #expect(vm.effectiveGlobalFilterState.repoLanguageFilter == .language("Swift"))
        #expect(vm.temporaryGlobalFilterSession?.anchorSelection == vm.selection)

        vm.toggleTemporaryLanguageFilterFromDetail("Swift")
        #expect(vm.temporaryGlobalFilterSession == nil)
        #expect(vm.effectiveGlobalFilterState.repoLanguageFilter == .all)

        vm.toggleTemporaryLanguageFilterFromDetail("Rust")
        vm.clearTemporaryGlobalFiltersIfNeeded(for: .library)
        #expect(vm.temporaryGlobalFilterSession == nil)
        #expect(vm.effectiveGlobalFilterState.repoLanguageFilter == .all)
        await vm.awaitPendingListReloadForTesting()
    }

    @Test("PR-2: Manage 知识库筛选支持全部 / 已入库 / 未入库并可组合")
    func libraryFilterStacksWithManageFilters() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/outside-normal", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/in-library", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(
            db,
            id: 3,
            fullName: "o/outside-fork",
            stars: 0,
            starredAt: "2026-05-03T00:00:00Z",
            isFork: true
        )
        try await noteRepo.updateLibraryState(repoId: 2, state: .inLibrary)

        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.map(\.id) == [3, 2, 1])

        vm.libraryFilter = .inLibrary
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [2])

        vm.libraryFilter = .outsideLibrary
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [3, 1])

        vm.hideForks = true
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [1])

        vm.libraryFilter = .all
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [2, 1])
    }

    @Test("Sidebar 知识库基础分类直接展示已入库 repo")
    func sidebarLibrarySelectionUsesLibraryScope() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/starred-library", stars: 5, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(
            db,
            id: 2,
            fullName: "o/library-only",
            stars: 8,
            starredAt: "2026-05-02T00:00:00Z",
            isStarred: false
        )
        try await insertRepo(db, id: 3, fullName: "o/starred-outside", stars: 13, starredAt: "2026-05-03T00:00:00Z")
        try await noteRepo.updateLibraryState(repoId: 1, state: .inLibrary)
        try await noteRepo.updateLibraryState(repoId: 2, state: .inLibrary)

        vm.selection = .library
        // 进入知识库会同步切换默认排序，并派发一次数据库分页重载；必须等待该动作，
        // 不能再并发手动 reload，否则后创建的排序任务会取消测试自己的查询。
        await vm.awaitPendingListReloadForTesting()

        #expect(Set(vm.items.map(\.id)) == [1, 2])
        #expect(vm.visibleRepoTotalCount == 2)

        vm.starFilter = .unstarred
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [2])
        #expect(vm.visibleRepoTotalCount == 1)

        vm.starFilter = .starred
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [1])

        vm.starFilter = .all
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)) == [1, 2])
    }

    @Test("语言筛选叠加全部仓库、未分类和知识库，不替换基础范围")
    func languageFilterStacksWithPrimaryManageScopes() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        let tagRepo = GRDBTagRepository(database: db)
        let repoTagRepo = GRDBRepoTagRepository(database: db)

        try await insertRepo(
            db,
            id: 1,
            fullName: "o/java-untagged",
            stars: 10,
            starredAt: "2026-05-01T00:00:00Z",
            language: "Java"
        )
        try await insertRepo(
            db,
            id: 2,
            fullName: "o/java-tagged",
            stars: 20,
            starredAt: "2026-05-02T00:00:00Z",
            language: "Java"
        )
        try await insertRepo(
            db,
            id: 3,
            fullName: "o/swift-untagged",
            stars: 30,
            starredAt: "2026-05-03T00:00:00Z",
            language: "Swift"
        )
        try await insertRepo(
            db,
            id: 4,
            fullName: "o/java-library-only",
            stars: 40,
            starredAt: "2026-05-04T00:00:00Z",
            language: "Java",
            isStarred: false
        )
        try await insertRepo(
            db,
            id: 5,
            fullName: "o/swift-library-only",
            stars: 50,
            starredAt: "2026-05-05T00:00:00Z",
            language: "Swift",
            isStarred: false
        )
        try await tagRepo.create(.fixture(id: "tagged"))
        try await repoTagRepo.addTag(repoId: 2, tagId: "tagged")
        try await noteRepo.updateLibraryState(repoId: 4, state: .inLibrary)
        try await noteRepo.updateLibraryState(repoId: 5, state: .inLibrary)

        vm.selection = .allStars
        vm.setCategorizedLanguageFiltersFromUser(["Java"])
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)) == [1, 2])
        #expect(vm.selection == .allStars)

        vm.selection = .untagged
        // 生产 UI 由 `.task(id: selection)` 在分类变化后触发查询；单测直接写 selection
        // 不会经过 View。先排空知识库排序等 selection 派生动作，再显式模拟这次重载，
        // 避免派生任务与测试重载争抢同一个 generation。
        await vm.awaitPendingListReloadForTesting()
        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.map(\.id) == [1])
        #expect(vm.effectiveGlobalFilterState.globalFilterLanguages == ["Java"])

        vm.selection = .library
        await vm.awaitPendingListReloadForTesting()
        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.map(\.id) == [4])
        #expect(vm.effectiveGlobalFilterState.globalFilterLanguages == ["Java"])

        vm.clearLanguageFiltersFromUser()
        await vm.awaitPendingListReloadForTesting()
        #expect(Set(vm.items.map(\.id)) == [4, 5])
    }

    @Test("D2: 过滤掉当前选中行 → selectedRepoID 自动清空")
    func filterClearsSelectionWhenItemHidden() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/x", stars: 0, starredAt: "2026-05-01T00:00:00Z", isArchived: true)
        try await insertRepo(db, id: 2, fullName: "o/y", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        await vm.reloadItems()
        vm.selectedRepoID = 1

        vm.hideArchived = true
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.selectedRepoID == nil, "选中的 archived repo 被过滤后应清空 selection")
    }

    @Test("D2: 切回 hideArchived = false → 之前被隐藏的恢复显示")
    func toggleFilterOff() async throws {
        let (vm, db, _) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/x", stars: 0, starredAt: "2026-05-01T00:00:00Z", isArchived: true)
        try await insertRepo(db, id: 2, fullName: "o/y", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        await vm.reloadItems()
        vm.hideArchived = true
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.count == 1)

        vm.hideArchived = false
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.count == 2)
        #expect(vm.hasActiveFilter == false)
    }

    // MARK: - D3 状态过滤

    @Test("D3: 按 .using 过滤,仅显式标记 using 的 repo 通过")
    func statusFilterUsing() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/c", stars: 0, starredAt: "2026-05-03T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        try await noteRepo.updateStatus(repoId: 2, status: .read)
        // repo 3 无 note → implicit unread
        await vm.reloadItems()

        vm.statusFilter = .using
        await vm.awaitPendingListReloadForTesting()

        #expect(vm.items.map(\.id) == [1])
        #expect(vm.hasActiveFilter)
    }

    @Test("Smart Collections: .using 仅展示显式标记正在使用的 repo")
    func smartCollectionUsing() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/c", stars: 0, starredAt: "2026-05-03T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        try await noteRepo.updateStatus(repoId: 2, status: .read)
        try await noteRepo.updateStatus(repoId: 3, status: .using)

        vm.selectSidebar(.smartCollection(.using))
        await vm.reloadItems(forceRefresh: true)

        // Smart Collection 复用 repo_notes 的显式 using 状态；无 note / read 不应混入。
        #expect(vm.items.map(\.id) == [3, 1])
    }

    @Test("Smart Collections: .library 包含未 star 已入库 repo,Manage 默认不混入")
    func smartCollectionLibraryIncludesUnstarredLibraryRepos() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(
            db,
            id: 1,
            fullName: "o/starred-library",
            stars: 0,
            starredAt: "2026-05-03T00:00:00Z",
            language: "Swift"
        )
        try await insertRepo(
            db,
            id: 2,
            fullName: "o/starred-outside",
            stars: 0,
            starredAt: "2026-05-02T00:00:00Z",
            language: "Rust"
        )
        try await insertRepo(
            db,
            id: 3,
            fullName: "o/library-only",
            stars: 0,
            starredAt: "2026-05-01T00:00:00Z",
            language: "TypeScript",
            isStarred: false
        )
        try await noteRepo.updateLibraryState(repoId: 1, state: .inLibrary)
        try await noteRepo.updateLibraryState(repoId: 3, state: .inLibrary)

        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.map(\.id) == [1, 2], "Manage 默认仍是 starred 管理视图")

        vm.selectSidebar(.smartCollection(.library))
        await vm.awaitPendingListReloadForTesting()

        #expect(Set(vm.items.map(\.id)) == [1, 3])
        #expect(vm.items.map(\.id).contains(2) == false)

        vm.repoLanguageFilter = .language("TypeScript")
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [3])

        vm.repoLanguageFilter = .language("Swift")
        await vm.awaitPendingListReloadForTesting()
        #expect(vm.items.map(\.id) == [1])
    }

    @Test("Smart Collections: 未入库 Stars 仅展示已 star 且未加入知识库的 repo")
    func smartCollectionOutsideLibraryStars() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(
            db,
            id: 1,
            fullName: "o/starred-library",
            stars: 0,
            starredAt: "2026-05-03T00:00:00Z"
        )
        try await insertRepo(
            db,
            id: 2,
            fullName: "o/starred-outside",
            stars: 0,
            starredAt: "2026-05-02T00:00:00Z"
        )
        try await insertRepo(
            db,
            id: 3,
            fullName: "o/library-only",
            stars: 0,
            starredAt: "2026-05-01T00:00:00Z",
            isStarred: false
        )
        try await noteRepo.updateLibraryState(repoId: 1, state: .inLibrary)
        try await noteRepo.updateLibraryState(repoId: 3, state: .inLibrary)

        vm.selectSidebar(.smartCollection(.outsideLibraryStars))
        await vm.reloadItems(forceRefresh: true)

        #expect(vm.items.map(\.id) == [2])
    }

    @Test("PR-5: 知识库集合内搜索使用 knowledge FTS 范围")
    func librarySearchUsesKnowledgeFTSScope() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(
            db,
            id: 1,
            fullName: "o/starred-only",
            stars: 0,
            starredAt: "2026-05-03T00:00:00Z"
        )
        try await insertRepo(
            db,
            id: 2,
            fullName: "o/knowledge-target",
            stars: 0,
            starredAt: "2026-05-02T00:00:00Z",
            isStarred: false
        )
        try await noteRepo.updateLibraryState(repoId: 2, state: .inLibrary)

        vm.selectSidebar(.smartCollection(.library))
        await vm.awaitPendingListReloadForTesting()
        vm.submitSearch("knowledge")
        await vm.reloadItems(forceRefresh: true)

        #expect(vm.items.map(\.id) == [2])
    }

    @Test("D3: 按 .unread 过滤包含 implicit unread(无 note)与 explicit unread")
    func statusFilterUnreadIncludesImplicit() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-03T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/c", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 2, status: .unread)
        try await noteRepo.updateStatus(repoId: 3, status: .using)
        // repo 1 无 note(implicit unread)
        await vm.reloadItems()

        vm.statusFilter = .unread
        await vm.awaitPendingListReloadForTesting()

        #expect(Set(vm.items.map(\.id)) == [1, 2], "implicit unread(1) + explicit unread(2) 都应通过")
    }

    @Test("D3: statusFilter = nil → 不做状态过滤")
    func statusFilterNilPassesAll() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        await vm.reloadItems()

        vm.statusFilter = nil

        #expect(vm.items.count == 2)
    }

    // MARK: - v2 readStatus 角标支持（2026-06-12）

    @Test("readStatus(for:): reloadItems 后 status 正确反映到 dict 中")
    func readStatusReflectsDatabase() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/b", stars: 0, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/c", stars: 0, starredAt: "2026-05-03T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .using)
        try await noteRepo.updateStatus(repoId: 2, status: .read)
        // repo 3 无 note → implicit unread

        await vm.reloadItems()

        #expect(vm.readStatus(for: 1) == .using)
        #expect(vm.readStatus(for: 2) == .read)
        #expect(vm.readStatus(for: 3) == .unread, "implicit unread: 未在 repo_notes 写过的 repo 默认 unread")
    }

    @Test("observeRepoStatusChanges: NotificationCenter post 后 readStatus 即时刷新")
    func notificationDrivesStatusMapUpdate() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(db, id: 1, fullName: "o/a", stars: 0, starredAt: "2026-05-01T00:00:00Z")
        try await noteRepo.updateStatus(repoId: 1, status: .unread)
        await vm.reloadItems()
        #expect(vm.readStatus(for: 1) == .unread)

        // 启动 observer task；后续 post 后异步消费 + 更新 dict。
        let task = Task { await vm.observeRepoStatusChanges() }
        // 让 observer 进入 await stream 状态（避免在 post 之前 stream 还没建好导致丢消息）
        try await Task.sleep(nanoseconds: 50_000_000)  // 50ms

        NotificationCenter.default.post(
            name: .repoStatusDidChange,
            object: nil,
            userInfo: ["repoId": Int64(1), "status": RepoStatus.using.rawValue]
        )

        // 等待 observer 消费通知（异步 + main actor hop）
        try await pollUntil(timeout: 1.0) { vm.readStatus(for: 1) == .using }
        #expect(vm.readStatus(for: 1) == .using)

        // 兜底：取消 observer task，避免 leak
        task.cancel()
    }

    @Test("observeRepoLibraryStateChanges: 入库事件驱动知识库列表自动刷新")
    func notificationDrivesLibraryListRefresh() async throws {
        let (vm, db, noteRepo) = try makeSUT()
        try await insertRepo(
            db,
            id: 1,
            fullName: "o/library-candidate",
            stars: 0,
            starredAt: "2026-05-01T00:00:00Z",
            isStarred: false
        )

        vm.selection = .library
        await vm.reloadItems(forceRefresh: true)
        #expect(vm.items.isEmpty)
        #expect(vm.libraryCount == 0)

        let task = Task { await vm.observeRepoLibraryStateChanges() }
        try await Task.sleep(nanoseconds: 50_000_000)

        try await noteRepo.updateLibraryState(repoId: 1, state: .inLibrary)

        try await pollUntil(timeout: 1.0) { vm.items.map(\.id) == [1] && vm.libraryCount == 1 }
        #expect(vm.items.map(\.id) == [1])
        #expect(vm.libraryCount == 1)

        task.cancel()
    }

    // MARK: - 用户智能集合：countRepos 与列表 filter 一致

    @Test("用户智能集合含 healthScoreMin 时，列表条数与 countRepos 一致")
    func userSmartCollectionListMatchesCountRepos() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let healthRepo = GRDBRepoHealthRepository(database: db)
        let smartRepo = GRDBSmartCollectionRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/low", stars: 10, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/mid", stars: 20, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/high", stars: 30, starredAt: "2026-05-03T00:00:00Z")

        let now = "2026-06-21T12:00:00.000Z"
        let stale = "2026-07-21T12:00:00.000Z"
        for (repoId, score) in [(Int64(1), 40.0), (Int64(2), 75.0), (Int64(3), 95.0)] {
            try await healthRepo.upsert(
                RepoHealthSnapshot(
                    repoId: repoId,
                    overallScore: score,
                    grade: "B",
                    maintenanceScore: score,
                    popularityScore: score,
                    qualityScore: score,
                    securityScore: score,
                    payloadJSON: "{}",
                    computedAt: now,
                    staleAfter: stale,
                    fetchStatus: .success,
                    lastError: nil
                )
            )
        }

        let rule = SmartCollectionRule(
            scope: .allStars,
            query: nil,
            searchModeRaw: SmartSearchMode.keyword.rawValue,
            statusRaw: nil,
            selectedTagIDs: [],
            hideArchived: false,
            hideForks: false,
            sortRaw: RepoSortOption.starredAtDesc.rawValue,
            healthScoreMin: 60
        )
        try await smartRepo.create(
            UserSmartCollection(
                id: "health-test",
                name: "Health 60+",
                icon: "line.3.horizontal.decrease.circle",
                color: nil,
                ruleJSON: try SmartCollectionRule.encode(rule),
                sortOrder: 0,
                createdAt: now,
                updatedAt: now
            )
        )

        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            repoNoteRepository: noteRepo,
            repoHealthRepository: healthRepo,
            smartCollectionRepository: smartRepo
        )

        let expectedCount = try await vm.countRepos(matching: rule)
        #expect(expectedCount == 2)

        await vm.refreshSidebar()
        vm.selectSidebar(.userSmartCollection("health-test"))
        await vm.reloadItems()

        #expect(vm.items.map(\.id) == [3, 2], "healthScoreMin=60 应保留 mid/high，且按 starredAtDesc 排序")
        #expect(vm.items.count == expectedCount)
    }

    /// 构造批量计数对拍规则；默认全量 allStars 无过滤。
    private func makeRule(
        scope: SmartCollectionRule.Scope = .allStars,
        healthScoreMin: Int? = nil
    ) -> SmartCollectionRule {
        SmartCollectionRule(
            scope: scope,
            query: nil,
            searchModeRaw: SmartSearchMode.keyword.rawValue,
            statusRaw: nil,
            selectedTagIDs: [],
            hideArchived: false,
            hideForks: false,
            sortRaw: RepoSortOption.starredAtDesc.rawValue,
            healthScoreMin: healthScoreMin
        )
    }

    @Test("批量 countRepos 与逐条计数一致；完全相同的规则同批只求值一次")
    func batchCountReposMatchesPerRuleCounts() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let healthRepo = GRDBRepoHealthRepository(database: db)
        let smartRepo = GRDBSmartCollectionRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/low", stars: 10, starredAt: "2026-05-01T00:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/mid", stars: 20, starredAt: "2026-05-02T00:00:00Z")
        try await insertRepo(db, id: 3, fullName: "o/high", stars: 30, starredAt: "2026-05-03T00:00:00Z")
        try await insertRepo(db, id: 4, fullName: "o/bare", stars: 40, starredAt: "2026-05-04T00:00:00Z")

        let now = "2026-06-21T12:00:00.000Z"
        let stale = "2026-07-21T12:00:00.000Z"
        for (repoId, score) in [(Int64(1), 40.0), (Int64(2), 75.0), (Int64(3), 95.0)] {
            try await healthRepo.upsert(
                RepoHealthSnapshot(
                    repoId: repoId,
                    overallScore: score,
                    grade: "B",
                    maintenanceScore: score,
                    popularityScore: score,
                    qualityScore: score,
                    securityScore: score,
                    payloadJSON: "{}",
                    computedAt: now,
                    staleAfter: stale,
                    fetchStatus: .success,
                    lastError: nil
                )
            )
        }

        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            repoNoteRepository: noteRepo,
            repoHealthRepository: healthRepo,
            smartCollectionRepository: smartRepo
        )

        // 规则矩阵：② 与 ① 完全相同（同批应去重复用）；③ 触发 health 上下文
        // 共享；④ 不同 scope 候选。无 tag / 笔记数据时 ① 与 ④ 语义上都命中全部 4 仓。
        let rules = [
            makeRule(),
            makeRule(),
            makeRule(healthScoreMin: 60),
            makeRule(scope: .untagged)
        ]
        let batchCounts = await vm.countRepos(matching: rules)
        var perRule: [Int] = []
        for rule in rules {
            perRule.append(try await vm.countRepos(matching: rule))
        }

        #expect(batchCounts == perRule)
        #expect(batchCounts[0] == 4)
        #expect(batchCounts[2] == 2, "healthScoreMin=60 应只保留 mid/high")
        #expect(batchCounts[3] == batchCounts[0])
    }

    @Test("refreshSidebar: 加载 GitHub Stars List 与未分组计数")
    func refreshSidebarLoadsGitHubStarLists() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let listRepo = GRDBGitHubStarListRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/one", stars: 1, starredAt: "2026-06-26T02:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/two", stars: 1, starredAt: "2026-06-26T01:00:00Z")
        try await listRepo.replaceRemoteSnapshot(
            lists: [
                GitHubStarListRemoteRecord(
                    id: "list-1",
                    name: "Tools",
                    description: nil,
                    isPrivate: false,
                    position: 0,
                    createdAt: nil,
                    updatedAt: nil
                )
            ],
            memberships: [
                GitHubStarListRemoteMembership(listId: "list-1", repoFullName: "o/one")
            ],
            syncedAt: Date(timeIntervalSince1970: 0)
        )

        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            githubStarListRepository: listRepo,
            repoNoteRepository: noteRepo
        )

        await vm.refreshSidebar()

        #expect(vm.githubStarLists.map(\.id) == ["list-1"])
        #expect(vm.githubStarListCounts["list-1"] == 1)
        #expect(vm.githubStarListUngroupedCount == 1)
    }

    @Test("GitHub Lists 窄刷新更新 membership 投影与计数")
    func refreshGitHubStarListDataUpdatesMembershipProjection() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let listRepo = GRDBGitHubStarListRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/one", stars: 1, starredAt: "2026-06-26T02:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/two", stars: 1, starredAt: "2026-06-26T01:00:00Z")
        try await listRepo.replaceRemoteSnapshot(
            lists: [
                GitHubStarListRemoteRecord(
                    id: "list-1",
                    name: "Tools",
                    description: nil,
                    isPrivate: false,
                    position: 0,
                    createdAt: nil,
                    updatedAt: nil
                )
            ],
            memberships: [
                GitHubStarListRemoteMembership(listId: "list-1", repoFullName: "o/one")
            ],
            syncedAt: Date(timeIntervalSince1970: 0)
        )
        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            githubStarListRepository: listRepo,
            repoNoteRepository: noteRepo
        )
        await vm.refreshSidebar()

        try await listRepo.setListIds(forRepo: 2, listIds: ["list-1"])
        await vm.refreshGitHubStarListData(reloadCurrentList: false)

        #expect(vm.githubStarListCounts["list-1"] == 2)
        #expect(vm.githubStarListUngroupedCount == 0)
        #expect(vm.githubStarListIDsByRepo[2] == ["list-1"])
    }

    @Test("GitHub Stars List: 冷切换不会在新分类下展示旧行")
    func githubStarListColdSwitchRemovesPreviousRows() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let listRepo = GRDBGitHubStarListRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/one", stars: 1, starredAt: "2026-06-26T02:00:00Z")
        try await listRepo.replaceRemoteSnapshot(
            lists: [makeStarList(id: "list-1", name: "Tools", position: 0)],
            memberships: [GitHubStarListRemoteMembership(listId: "list-1", repoFullName: "o/one")],
            syncedAt: Date(timeIntervalSince1970: 0)
        )

        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            githubStarListRepository: listRepo,
            repoNoteRepository: noteRepo
        )
        await vm.refreshSidebar()
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [1])

        vm.selectSidebar(.githubStarList("list-1"))

        #expect(vm.isLoading)
        #expect(vm.items.isEmpty)
        #expect(vm.hasMore == false)
        await vm.reloadItems()
        #expect(vm.isLoading == false)
        #expect(vm.items.map(\.id) == [1])
    }

    @Test("GitHub Stars List: 切到已知空分组立即清空旧列表")
    func githubStarListKnownEmptyClearsVisibleItems() async throws {
        let db = try InMemoryDatabaseManager()
        let repo = GRDBRepoRepository(database: db)
        let tagRepo = GRDBTagRepository(database: db)
        let rtRepo = GRDBRepoTagRepository(database: db)
        let noteRepo = GRDBRepoNoteRepository(database: db)
        let listRepo = GRDBGitHubStarListRepository(database: db)

        try await insertRepo(db, id: 1, fullName: "o/one", stars: 1, starredAt: "2026-06-26T02:00:00Z")
        try await insertRepo(db, id: 2, fullName: "o/two", stars: 1, starredAt: "2026-06-26T01:00:00Z")
        try await listRepo.replaceRemoteSnapshot(
            lists: [
                makeStarList(id: "list-filled", name: "Filled", position: 0),
                makeStarList(id: "list-empty", name: "Empty", position: 1),
                makeStarList(id: "list-cold", name: "Cold", position: 2),
            ],
            memberships: [
                GitHubStarListRemoteMembership(listId: "list-filled", repoFullName: "o/one"),
                GitHubStarListRemoteMembership(listId: "list-cold", repoFullName: "o/two"),
            ],
            syncedAt: Date(timeIntervalSince1970: 0)
        )

        let vm = HomeViewModel(
            repository: repo,
            tagRepository: tagRepo,
            repoTagRepository: rtRepo,
            githubStarListRepository: listRepo,
            repoNoteRepository: noteRepo
        )
        await vm.refreshSidebar()
        vm.selectSidebar(.githubStarList("list-filled"))
        await vm.reloadItems()
        #expect(vm.items.map(\.id) == [1])
        let revisionAfterFilledList = vm.itemsRevision

        vm.selectSidebar(.githubStarList("list-empty"))

        #expect(vm.isKnownEmptyGitHubStarListSelection == true)
        #expect(vm.items.isEmpty)
        #expect(vm.isLoading == false)
        #expect(vm.hasMore == false)
        #expect(vm.itemsRevision == revisionAfterFilledList + 1)

        // 切回已访问过的有数据分组：eager DB snapshot 同步恢复列表，
        // 不再清空再走 switch-loading 占位（那条路径只留给「无 snapshot」首次进入）。
        vm.selectSidebar(.githubStarList("list-filled"))
        #expect(vm.isLoading == false)
        #expect(vm.items.map(\.id) == [1])

        // 再经空分组切到从未访问过的有数据分组：无 snapshot → switch-loading + 保持空列表。
        vm.selectSidebar(.githubStarList("list-empty"))
        #expect(vm.items.isEmpty)

        vm.selectSidebar(.githubStarList("list-cold"))
        #expect(vm.isLoading)
        #expect(vm.items.isEmpty)

        await vm.reloadItems()

        #expect(vm.isLoading == false)
        #expect(vm.items.map(\.id) == [2])
    }

    /// 周期性检查条件，最多等待 `timeout` 秒；条件成立立即返回。
    /// 用于异步状态更新的等待，避免硬编码 sleep。
    ///
    /// 本 Suite 是 `@MainActor`，condition closure 与本方法都在 main actor 上下文执行。
    private func pollUntil(
        timeout: TimeInterval,
        interval: TimeInterval = 0.02,
        condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }
}

// MARK: - W4-4 D2：AppSettings 过滤偏好持久化

@MainActor
@Suite("AppSettings filter prefs (D2)")
struct AppSettingsFilterTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "test.starcat.appsettings.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suiteName)!
        d.removePersistentDomain(forName: suiteName)
        return d
    }

    @Test("D2: 默认 hideArchived = false, hideForks = false")
    func defaults() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.hideArchived == false)
        #expect(s.hideForks == false)
    }

    @Test("D2: 设置后重新读取保持值")
    func persists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.hideArchived = true
        s1.hideForks = true
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.hideArchived == true)
        #expect(s2.hideForks == true)
    }

    // MARK: - D3：statusFilter 持久化

    @Test("D3: 默认 statusFilter = nil(全部)")
    func statusDefault() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.statusFilter == nil)
    }

    @Test("D3: 设置 statusFilter 后重新读取保持")
    func statusPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.statusFilter = .using
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.statusFilter == .using)
    }

    @Test("D3: 设置 nil 后重新读取也是 nil(清空)")
    func statusNilPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.statusFilter = .read
        s1.statusFilter = nil
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.statusFilter == nil)
    }

    @Test("PR-2: 默认 libraryFilter = .all")
    func libraryFilterDefault() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.libraryFilter == .all)
    }

    @Test("PR-2: 设置 libraryFilter 后重新读取保持")
    func libraryFilterPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.libraryFilter = .inLibrary
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.libraryFilter == .inLibrary)
    }

    @Test("PR-2: 设置 repoLanguageFilter 后重新读取保持")
    func repoLanguageFilterPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.repoLanguageFilter = .language("Swift")
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.repoLanguageFilter == .language("Swift"))

        s1.repoLanguageFilter = .uncategorized
        let s3 = AppSettings(defaults: defaults)
        #expect(s3.repoLanguageFilter == .uncategorized)
    }
}
