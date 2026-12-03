//
//  ExploreHistoryScopeTests.swift
//  StarcatTests
//
//  验证分类历史范围的日历边界、未知日期隔离、推荐筛选和周刊来源代表判定。
//

import Foundation
import Testing
@testable import Starcat

@Suite("分类历史范围")
struct ExploreHistoryScopeTests {
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    private func date(_ year: Int, month: Int, day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    @Test("后台计算不占用主线程，A → B → A 不接纳第一轮结果")
    @MainActor
    func latestRequestRejectsCancelledAndSameValueOlderWork() async {
        let request = ExploreHistoryRequest()
        let started = AsyncStream<Void>.makeStream()
        let unblock = DispatchSemaphore(value: 0)
        let oldA = request.begin()
        let oldest = Task {
            await request.derive(for: oldA) {
                started.continuation.finish()
                // 夹具模拟暂不能取消的解析，验证结果仍须通过发布门禁。
                _ = unblock.wait(timeout: .now() + 5)
                return false
            }
        }
        for await _ in started.stream {}
        let b = request.begin()
        let newA = request.begin()
        let skipped = await request.derive(for: b) { false }
        let newest = await request.derive(for: newA) { !Thread.isMainThread }
        unblock.signal()
        #expect(skipped == nil)
        #expect(newest == true)
        #expect(await oldest.value == nil)
    }

    @Test("旧安装选项可解码，新分类稳定标识各自独立且默认仍不限")
    func expandedCategoryPreferencesRoundTrip() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(ExploreHistoryPreference.self, from: Data(#"{"categories":["weekly","recommendations"],"dateRange":"pastYear"}"#.utf8))
        #expect(old.categories == [.weekly, .recommendations])
        #expect(ExploreHistoryScope.preference(old, for: .linuxDo) == nil)
        #expect(ExploreHistoryScope.preference(old, for: .xProjects) == nil)
        #expect(ExploreHistoryScope.preference(old, for: .allStars) == nil)
        let updated = ExploreHistoryPreference(categories: [.linuxDo, .xProjects, .allStars], dateRange: .currentYear)
        #expect(try decoder.decode(ExploreHistoryPreference.self, from: JSONEncoder().encode(updated)) == updated)
        #expect(Set(ExploreHistoryCategory.allCases.map(\.rawValue)) == ["weekly", "recommendations", "linuxDo", "xProjects", "allStars", "awesome", "dailyRadar"])
        #expect(ExploreHistoryPreference().dateRange == .unlimited)
        #expect(ExploreHistoryPreference().categories.isEmpty)
    }

    @Test("滚动一年按参考日计算并包含起日和今天，自然年从一月一日开始")
    func dateRangeBoundaries() throws {
        let now = date(2026, month: 3, day: 15)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let range = ExploreHistoryDateRange.pastYear

        #expect(range.includes(date(2025, month: 3, day: 15), now: now, calendar: calendar))
        #expect(!range.includes(date(2025, month: 3, day: 14), now: now, calendar: calendar))
        #expect(range.includes(date(2026, month: 3, day: 15), now: now, calendar: calendar))
        #expect(!range.includes(date(2026, month: 3, day: 16), now: now, calendar: calendar))
        #expect(range.includesDay("2025-03-15", now: now, calendar: calendar))

        let currentYear = ExploreHistoryDateRange.currentYear
        #expect(currentYear.includes(date(2026, month: 1, day: 1), now: now, calendar: calendar))
        #expect(!currentYear.includes(date(2025, month: 12, day: 31), now: now, calendar: calendar))
        #expect(range.startDate(now: date(2024, month: 2, day: 29), calendar: calendar) == date(2023, month: 2, day: 28))
    }

    @Test("推荐已知命中时不混入未知日期，无已知命中时未知单独成组")
    func recommendationScopeSeparatesUnknownDates() {
        let now = date(2026, month: 3, day: 15)
        let preference = ExploreHistoryPreference(
            categories: [.recommendations],
            dateRange: .pastYear
        )
        let entries = [
            recommendation(1, day: "2026-03-14"),
            recommendation(2, day: "2025-03-01"),
            recommendation(3, day: nil),
            recommendation(4, day: "not-a-date")
        ]

        let result = ExploreHistoryScope.filterRecommendations(entries, preference: preference, now: now, timeZone: timeZone)
        #expect(result.matching.map(\.id) == [1])
        #expect(result.unknownDate.map(\.id) == [3, 4])
        #expect(result.visible.map(\.id) == [1])

        let unknownOnly = ExploreHistoryScope.filterRecommendations(
            [entries[2], entries[3]], preference: preference, now: now, timeZone: timeZone
        )
        #expect(unknownOnly.visible.map(\.id) == [3, 4])
    }

    @Test("周刊按每个启用来源的最近收录判断，未知日期不代今天")
    func weeklyScopeUsesRepresentativeSourceEvents() {
        let now = date(2026, month: 3, day: 15)
        let preference = ExploreHistoryPreference(categories: [.weekly], dateRange: .pastYear)
        let items = [
            weekly(10, entries: [("weekly", "2025-06-15T00:00:00Z"), ("zread", "2025-07-20T00:00:00Z")]),
            weekly(11, entries: [("weekly", "2025-03-01T00:00:00Z"), ("zread", "2025-06-16T00:00:00Z")]),
            weekly(12, entries: [("discovery", "2025-01-01T00:00:00Z")]),
            weekly(13, entries: [], sourceTypes: ["weekly"])
        ]

        let bothSources = ExploreHistoryScope.filterWeeklyItems(
            items, preference: preference, selectedSources: ["weekly", "zread"], now: now, timeZone: timeZone
        )
        #expect(bothSources.matching.map(\.ghRepoId) == [10, 11])
        #expect(bothSources.unknownDate.map(\.ghRepoId) == [12, 13])
        #expect(bothSources.visibleCount == 2)

        let weeklyOnly = ExploreHistoryScope.filterWeeklyItems(
            items, preference: preference, selectedSources: ["weekly"], now: now, timeZone: timeZone
        )
        #expect(weeklyOnly.matching.map(\.ghRepoId) == [10])
        #expect(weeklyOnly.unknownDate.map(\.ghRepoId) == [12, 13])

        let currentYear = ExploreHistoryScope.filterWeeklyItems(
            items,
            preference: ExploreHistoryPreference(categories: [.weekly], dateRange: .currentYear),
            selectedSources: ["weekly", "zread"], now: now, timeZone: timeZone
        )
        #expect(currentYear.matching.isEmpty)
        #expect(currentYear.visible.map(\.ghRepoId) == [12, 13])
    }

    @Test("历史偏好只作用于勾选栏目并独立持久化，重置列表不清除")
    @MainActor
    func preferencePersistsAndAppliesOnlySelectedCategory() {
        let suiteName = "test.starcat.history-scope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        #expect(settings.exploreHistoryPreference == ExploreHistoryPreference())
        #expect(settings.exploreHistoryPreference.isActive == false)

        var preference = ExploreHistoryPreference(categories: [.recommendations], dateRange: .pastYear)
        settings.exploreHistoryPreference = preference
        let restored = AppSettings(defaults: defaults)
        #expect(restored.exploreHistoryPreference == preference)
        #expect(ExploreHistoryScope.preference(preference, for: .recommendations) != nil)
        #expect(ExploreHistoryScope.preference(preference, for: .weekly) == nil)
        restored.resetListPreferences(login: "dong4j")
        #expect(restored.exploreHistoryPreference == preference)

        preference.dateRange = .unlimited
        #expect(preference.isActive == false)
    }

    @Test("周刊 SQLite 分页先判来源日期，未知组仅在无已知命中时展示")
    func weeklySQLiteScopeUsesRepresentativeDatesAndUnknownFallback() async throws {
        let now = date(2026, month: 3, day: 15)
        let database = try InMemoryDatabaseManager()
        let repository = WeeklyBulkRepository(
            api: WeeklyAPI(baseURL: URL(string: "https://example.invalid")!),
            database: database
        )
        let items = [
            weekly(10, entries: [("weekly", "2025-06-15T00:00:00Z"), ("zread", "2025-07-20T00:00:00Z")]),
            weekly(11, entries: [("weekly", "2025-03-01T00:00:00Z"), ("zread", "2025-06-16T00:00:00Z")]),
            weekly(12, entries: [("discovery", "2025-01-01T00:00:00Z")]),
            weekly(13, entries: [], sourceTypes: ["weekly"])
        ]

        try await database.writer.write { db in
            for item in items {
                try WeeklyBulkRepoRecord.from(item, cachedAt: now).insert(db)
            }
            try WeeklyBulkMetaRecord(
                id: WeeklyBulkMetaRecord.singletonID,
                etag: nil,
                lastFetchedAt: ISO8601DateFormatter.shared.string(from: now),
                generatedAt: nil,
                total: items.count
            ).insert(db)
        }

        let pastYear = makeWeeklyQuery(
            preference: ExploreHistoryPreference(categories: [.weekly], dateRange: .pastYear),
            now: now
        )
        let pastYearOptional = await repository.cachedPage(query: pastYear)
        #expect(pastYearOptional != nil)
        guard let pastYearSnapshot = pastYearOptional else { return }
        #expect(pastYearSnapshot.items.map { $0.ghRepoId } == [10, 11])
        #expect(pastYearSnapshot.knownDateCount == 2)
        #expect(pastYearSnapshot.unknownDateCount == 1)
        #expect(pastYearSnapshot.filteredTotal == 2)
        #expect(pastYearSnapshot.catalogTotal == 2)
        let scopedLanguages = pastYearSnapshot.scopedLanguageAggregates ?? []
        #expect(scopedLanguages.map(\.key) == [""])
        #expect(scopedLanguages.map(\.count) == [2])

        let weeklyOnly = makeWeeklyQuery(
            preference: ExploreHistoryPreference(categories: [.weekly], dateRange: .pastYear),
            now: now,
            selectedSources: ["weekly"]
        )
        let weeklyOnlySnapshot = await repository.cachedPage(query: weeklyOnly)
        #expect(weeklyOnlySnapshot?.items.map { $0.ghRepoId } == [10])
        #expect(weeklyOnlySnapshot?.knownDateCount == 1)
        #expect(weeklyOnlySnapshot?.unknownDateCount == 1)

        let currentYear = makeWeeklyQuery(
            preference: ExploreHistoryPreference(categories: [.weekly], dateRange: .currentYear),
            now: now
        )
        let currentYearSnapshot = await repository.cachedPage(query: currentYear)
        #expect(currentYearSnapshot != nil)
        #expect(currentYearSnapshot?.items.map { $0.ghRepoId } == [13])
        #expect(currentYearSnapshot?.knownDateCount == 0)
        #expect(currentYearSnapshot?.unknownDateCount == 1)
        #expect(currentYearSnapshot?.filteredTotal == 1)
    }

    private func makeWeeklyQuery(
        preference: ExploreHistoryPreference,
        now: Date,
        selectedSources: Set<String> = []
    ) -> WeeklyBulkCacheQuery {
        WeeklyBulkCacheQuery(
            sourceCodes: selectedSources,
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
            now: now,
            historyPreference: preference
        )
    }

    private func recommendation(_ id: Int64, day: String?) -> RecommendationHistoryEntry {
        RecommendationHistoryEntry(id: id, item: nil, recommendedAt: nil,
                                   recommendedDay: day, batchID: nil, isDismissed: false)
    }

    private func weekly(
        _ id: Int64,
        entries: [(String, String)],
        sourceTypes: [String]? = nil
    ) -> WeeklyFeedItem {
        let card = StarcatRepoCardDTO(ghRepoId: id, fullName: "owner/repo\(id)", owner: "owner", repo: "repo\(id)")
        return WeeklyFeedItem(dto: WeeklyFeedRepoDTO(
            card: card,
            sourceTypes: (sourceTypes ?? entries.map { $0.0 }).map { WeeklySource(rawValue: $0) },
            firstEventAt: entries.map(\.1).min() ?? "2026-03-15T00:00:00Z",
            latestEventAt: entries.map(\.1).max() ?? "2026-03-15T00:00:00Z",
            sourceEntries: entries.map {
                WeeklySourceEntry(sourceCode: $0.0, occurredAt: $0.1, sourceURL: nil,
                                  title: nil, summary: nil, rank: nil)
            }
        ))
    }
}
