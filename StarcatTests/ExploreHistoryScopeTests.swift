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
            weekly(13, entries: [])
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

    private func recommendation(_ id: Int64, day: String?) -> RecommendationHistoryEntry {
        RecommendationHistoryEntry(id: id, item: nil, recommendedAt: nil,
                                   recommendedDay: day, batchID: nil, isDismissed: false)
    }

    private func weekly(_ id: Int64, entries: [(String, String)]) -> WeeklyFeedItem {
        let card = StarcatRepoCardDTO(ghRepoId: id, fullName: "owner/repo\(id)", owner: "owner", repo: "repo\(id)")
        return WeeklyFeedItem(dto: WeeklyFeedRepoDTO(
            card: card,
            sourceTypes: entries.map { WeeklySource(rawValue: $0.0) },
            firstEventAt: entries.map(\.1).min() ?? "2026-03-15T00:00:00Z",
            latestEventAt: entries.map(\.1).max() ?? "2026-03-15T00:00:00Z",
            sourceEntries: entries.map {
                WeeklySourceEntry(sourceCode: $0.0, occurredAt: $0.1, sourceURL: nil,
                                  title: nil, summary: nil, rank: nil)
            }
        ))
    }
}
