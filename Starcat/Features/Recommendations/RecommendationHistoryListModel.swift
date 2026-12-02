//
//  RecommendationHistoryListModel.swift
//  Starcat
//
//  窗口会话内保存历史查询、选择与本地分页，不把历史塞入星标管理集合。
//

import Foundation
import Observation

/// 完整历史用于去重，列表只发布当前页；来源/查询变化时重置分页，反馈刷新保留已加载范围。
@MainActor
@Observable
final class RecommendationHistoryListModel {
    var search = ""
    var filter: RecommendationHistoryFilter = .all
    var dateScope: RecommendationHistoryDateScope = .all
    var selectedID: Int64?
    private(set) var filtered: [RecommendationHistoryEntry] = []
    /// 当前页只在数据或分页变化时重建；每行读取分页计数不能再次复制整页数组。
    private(set) var rows: [RecommendationHistoryEntry] = []
    private(set) var visibleLimit = ListPaginationPolicy.repoCardPageSize
    private(set) var revision = 0
    private(set) var paginationIdentity = UUID()
    private var scope = ""
    private var lastQuery = ""
    private var pageWindows = RepoCardPageWindows<String>()
    private var didPrepareHistory = false
    private let request = ExploreHistoryRequest()
    private var filteredIDs: [Int64] = []
    private var entriesByID: [Int64: RecommendationHistoryEntry] = [:]
    private(set) var dates: RecommendationHistoryDates?
    private(set) var catalogCount: Int?
    private(set) var isPreparing = false

    var hasMore: Bool { visibleLimit < filtered.count }
    var publishedQuery: String { lastQuery }
    var selectedEntry: RecommendationHistoryEntry? { selectedID.flatMap { entriesByID[$0] } }

    private struct Projection: Sendable {
        let dates: RecommendationHistoryDates
        let catalogCount: Int
        let matches: [RecommendationHistoryEntry]
        let rows: [RecommendationHistoryEntry]
        let ids: [Int64]
        let entriesByID: [Int64: RecommendationHistoryEntry]
        let changedOrder: Bool
    }

    func hasPreparedHistory(for scope: String) -> Bool {
        self.scope == scope && didPrepareHistory
    }

    /// 切账号即清查询和选择；不让旧详情留到新库返回后才消失。
    func activate(scope: String) {
        guard self.scope != scope else { return }
        request.begin()
        self.scope = scope
        search = ""
        filter = .all
        dateScope = .all
        selectedID = nil
        filtered = []
        rows = []
        visibleLimit = ListPaginationPolicy.repoCardPageSize
        lastQuery = ""
        pageWindows = RepoCardPageWindows()
        didPrepareHistory = false
        filteredIDs = []
        entriesByID = [:]
        dates = nil
        catalogCount = nil
        isPreparing = false
        paginationIdentity = UUID()
        revision &+= 1
    }

    /// 日期摘要与分类搜索基于同一份账号快照；视图不再各自扫描历史。
    func rebuild(
        entries: [RecommendationHistoryEntry],
        starredIDs: Set<Int64>,
        historyPreference: ExploreHistoryPreference? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current,
        isCurrent: () -> Bool = { true }
    ) async {
        guard !Task.isCancelled else { return }
        let token = request.begin()
        let previousIDs = filteredIDs
        let query = QuickSearchTextMatcher.normalized(search)
        let preference = historyPreference.flatMap { ExploreHistoryScope.preference($0, for: .recommendations) }
        let dateScope = self.dateScope
        let filter = self.filter
        let scopeIdentity = preference?.dateRange.rawValue ?? "off"
        let identity = "\(scopeIdentity)|\(dateScope.identity)|\(filter.rawValue)|\(query)"
        let limit = lastQuery == identity ? visibleLimit : pageWindows[identity]
        isPreparing = true
        defer { if request.owns(token) { isPreparing = false } }
        guard let projection = await request.derive(for: token, {
            let scopedEntries = preference.map {
                ExploreHistoryScope.filterRecommendations(entries, preference: $0, now: now, timeZone: timeZone).visible
            } ?? entries
            let dates = RecommendationHistoryDates(entries: scopedEntries, now: now, timeZone: timeZone)
            var matches: [RecommendationHistoryEntry] = []
            var ids: [Int64] = []
            var index: [Int64: RecommendationHistoryEntry] = [:]
            for (offset, entry) in scopedEntries.enumerated() {
                if offset.isMultiple(of: 64), Task.isCancelled { break }
                guard dateScope.includes(entry, timeZone: timeZone),
                      filter == .all || entry.feedback(starredIDs: starredIDs) == filter else { continue }
                if !query.isEmpty {
                    let text = [entry.item?.fullName, entry.item?.description, entry.item?.language, String(entry.id)]
                        .compactMap { $0 }.joined(separator: " ")
                    guard text.localizedStandardContains(query) else { continue }
                }
                matches.append(entry)
                ids.append(entry.id)
                index[entry.id] = entry
            }
            return Projection(dates: dates, catalogCount: scopedEntries.count, matches: matches,
                              rows: Array(matches.prefix(limit)), ids: ids, entriesByID: index,
                              changedOrder: previousIDs != ids)
        }), isCurrent() else { return }

        if lastQuery != identity {
            visibleLimit = limit
            lastQuery = identity
            paginationIdentity = UUID()
        }
        dates = projection.dates
        catalogCount = projection.catalogCount
        filtered = projection.matches
        filteredIDs = projection.ids
        entriesByID = projection.entriesByID
        if let selectedID, entriesByID[selectedID] == nil { self.selectedID = nil }
        if projection.changedOrder { revision &+= 1 }
        // ID 相同也可能更新简介或反馈，不能只按 ID 变化刷新页面内容。
        rows = projection.rows
        didPrepareHistory = true
    }

    /// 追加当前筛选的下一页，保留选择和分页身份。
    func loadMore() {
        guard hasMore, !isPreparing else { return }
        let nextRows = filtered.dropFirst(rows.count).prefix(ListPaginationPolicy.repoCardPageSize)
        visibleLimit += ListPaginationPolicy.repoCardPageSize
        pageWindows.remember(visibleLimit, for: lastQuery)
        rows.append(contentsOf: nextRows)
    }
}
