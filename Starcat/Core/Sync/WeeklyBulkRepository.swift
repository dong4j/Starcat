//
//  WeeklyBulkRepository.swift
//  Starcat
//
//  Weekly 客户端 bulk 缓存仓库（R-06.4 渐进式 SWR 双轨制核心）。
//
//  职责：
//  - 调用 `WeeklyAPI.fetchBulkRepos` 一次性拉全量 weekly 聚合数据
//  - 持久化到 `weekly_bulk_repos` / `weekly_bulk_languages` / `weekly_bulk_meta` 三表
//  - 提供 SWR 模式所需的双方法：纯读缓存（立即上屏）+ 走网络刷新（覆盖缓存）
//  - 暴露 `lastRefreshedAt` 给 ViewModel 判 6h TTL（与 TrendingRepository 同款语义）
//
//  设计约束（dong4j R-06.4）：
//  - **客户端 TTL = 6h**：TTL 判断**放在 ViewModel 层**（`WeeklyContentViewModel.bulkTTL` +
//    `WeeklyCachePolicy`），Repository 协议保持纯净。与 `TrendingRepository` 同款分层。
//  - **整批替换语义**：bulk endpoint 返回的是"当前全量快照"，本地写入走"先 DELETE 三张表
//    + 再批量 INSERT"，单 transaction 内完成；不做增量 upsert，因为 server 端语义就是全量。
//  - **网络失败 fallback**：fetchBulk 网络失败时回退到本地缓存；缓存非空就当本次结果返回，
//    否则把网络错误抛出（"离线兜底"语义，与 TrendingRepository 一致）。
//  - **languages 与 repos 同步落盘**：weekly_bulk_languages 与 weekly_bulk_repos 是同一次
//    bulk fetch 的两个副产物，必须在同一 transaction 内一起写入，避免"repos 是新的、languages
//    是旧的"分裂。
//  - **meta 表单行覆写**：weekly_bulk_meta 是 PK = "singleton" 的单行表，每次写入都
//    `save(...)` 整行覆盖即可。
//
//  与 `TrendingRepository` 的差异：
//  - trending 按 (period, language) 分桶缓存，多个并存；weekly bulk 只有一个全量 bucket，
//    所以 Repository 接口更简单（无 since/language 入参）。
//  - trending 返回 `[TrendingRepo]`，weekly 返回 `[WeeklyFeedItem] + [LanguageAggregate]`
//    两段（一次拉两个聚合，省一次网络往返）。
//

import Foundation
import GRDB

/// WeeklyBulkRepository 协议。便于测试时注入 Mock。
protocol WeeklyBulkRepositoryProtocol: Sendable {
    /// 只读取本地 bulk meta 里的 total，不加载 repos / languages。
    ///
    /// Sidebar 只需要周刊总数时走这个轻路径，避免为了一个数字把本地 bulk 明细全读出来。
    func cachedTotal() async -> Int?

    /// 纯读本地缓存，不发网络。
    ///
    /// 返回结构与 `WeeklyAPI.fetchBulkRepos` 等价；缓存为空时返回 `nil`。
    ///
    /// 解码失败的行被跳过（容错），永不抛出（DB 读失败仅记录日志后返回 nil）。
    func cachedBulk() async -> WeeklyBulkCachedSnapshot?

    /// 分页读取本地 bulk cache。
    ///
    /// Weekly 入场首屏只需要 20 条，不能为了首屏把 `weekly_bulk_repos`
    /// 全表 decode 成 `WeeklyFeedItem`。这个路径把筛选 / 排序 / 分页下推给 SQLite，
    /// 只 decode 当前页，显著降低切到 Weekly 分类时的主线程等待体感。
    func cachedPage(query: WeeklyBulkCacheQuery) async -> WeeklyBulkPageSnapshot?

    /// 走网络拉新 + 整批替换缓存 + 返回结果（含网络失败时的缓存回退标记）。
    ///
    /// - 网络成功：覆盖缓存，`source == .network`
    /// - 网络失败且本地有缓存：返回缓存，`source == .cachedFallback`（不抛错）
    /// - 网络失败且缓存为空：抛出原网络错误
    func fetchBulk() async throws -> WeeklyBulkFetchResult

    /// 读取最近一次成功 bulk 拉取的客户端时间戳。
    ///
    /// 没缓存时返回 nil；永不抛错（DB 读失败仅记录日志后返回 nil）。
    /// 用途：ViewModel 判 6h TTL；UI 显示"上次刷新 X 小时前"。
    func lastRefreshedAt() async -> Date?

    /// 清空 bulk cache（设置页"清除全部缓存"路径走这里）。
    func clearCache() async
}

/// `fetchBulk` 的回传：区分真·网络成功与「网络失败但用了本地缓存」。
///
/// 与 `DiscoveryBulkFetchResult` / `TrendingFetchResult` 同构，避免 ViewModel 把缓存回退
/// 误当成刷新成功（否则点刷新时不会出失败横条，还会把 `lastFetchedAt` 推成现在）。
struct WeeklyBulkFetchResult: Sendable {
    let bulk: WeeklyBulkResult
    let source: Source
    let fallbackErrorDescription: String?

    enum Source: Sendable, Equatable {
        case network
        case cachedFallback
    }
}

/// 缓存读出的快照——repos + languages + 元信息 1:1 反映服务端 bulk 响应。
struct WeeklyBulkCachedSnapshot: Sendable {
    let sources: [WeeklySourceDescriptor]
    let items: [WeeklyFeedItem]
    let languages: [TrendingLanguageAggregateDTO]
    let etag: String?
    let lastFetchedAt: Date
    let generatedAt: String?
    let total: Int
}

struct WeeklyBulkPageSnapshot: Sendable {
    let sources: [WeeklySourceDescriptor]
    let items: [WeeklyFeedItem]
    let etag: String?
    let lastFetchedAt: Date
    let generatedAt: String?
    let filteredTotal: Int
    let catalogTotal: Int
    var licenseOptions: [String] = []
    var knownDateCount: Int?
    var unknownDateCount: Int?
    var scopedLanguageAggregates: [TrendingLanguageAggregateDTO]?
}

struct WeeklyBulkCacheQuery: Sendable {
    let sourceCodes: Set<String>
    let coverage: WeeklySourceCoverageFilter
    let hideArchived: Bool
    let hideForks: Bool
    let starsFilter: WeeklyStarsFilter
    let pushedRecency: WeeklyPushedRecencyFilter
    let language: String
    let searchQuery: String
    let sort: WeeklyFeedSort
    let page: Int
    let pageSize: Int
    let now: Date
    var licenseFilter: RepoLicenseFilter = .all
    var hiddenSources: Set<String> = []
    var historyPreference: ExploreHistoryPreference? = nil
}

/// Weekly bulk 数据仓库实现。
actor WeeklyBulkRepository: WeeklyBulkRepositoryProtocol {

    // MARK: - Properties

    private let api: WeeklyAPI
    private let database: any DatabaseManaging

    // MARK: - Initialization

    /// - Parameters:
    ///   - api: 注入的 WeeklyAPI 实例（与 `WeeklyContentViewModel` 共享同一个 actor 实例）。
    ///   - database: 共享数据库句柄。
    init(api: WeeklyAPI, database: any DatabaseManaging) {
        self.api = api
        self.database = database
    }

    // MARK: - SWR

    func cachedTotal() async -> Int? {
        do {
            let meta = try await database.writer.read { db in
                try WeeklyBulkMetaRecord
                    .filter(Column("id") == WeeklyBulkMetaRecord.singletonID)
                    .fetchOne(db)
            }
            return meta?.total
        } catch {
            AppLog.network.warning("WeeklyBulk cachedTotal read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 仅按长期来源偏好去重计数，不能叠加中栏语言、搜索等临时筛选。
    func cachedTotal(excludingSources hiddenSources: Set<String>) async -> Int? {
        guard !hiddenSources.isEmpty else { return await cachedTotal() }
        do {
            return try await database.writer.read { db in
                guard try WeeklyBulkMetaRecord.fetchOne(db) != nil else { return nil }
                let scope = Self.sourceScope(excluding: hiddenSources)
                return try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos WHERE " + scope.sql,
                    arguments: scope.arguments
                )
            }
        } catch {
            AppLog.network.warning("WeeklyBulk source count read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 设置只需要动态来源目录，避免为了几个复选框解码整份 bulk 仓库缓存。
    func cachedSources() async -> [WeeklySourceDescriptor] {
        do {
            return try await database.writer.read { db in
                try WeeklyBulkSourceRecord.order(Column("sort_order").asc).fetchAll(db).map(\.descriptor)
            }
        } catch {
            AppLog.network.warning("WeeklyBulk source catalog read failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func cachedBulk() async -> WeeklyBulkCachedSnapshot? {
        do {
            let snapshot = try await database.writer.read { db -> WeeklyBulkCachedSnapshot? in
                guard let meta = try WeeklyBulkMetaRecord
                    .filter(Column("id") == WeeklyBulkMetaRecord.singletonID)
                    .fetchOne(db)
                else {
                    return nil
                }
                guard let lastFetchedAt = ISO8601DateFormatter.shared.date(from: meta.lastFetchedAt) else {
                    AppLog.network.warning(
                        "WeeklyBulk cachedBulk: invalid lastFetchedAt='\(meta.lastFetchedAt, privacy: .public)', treating as empty cache"
                    )
                    return nil
                }
                let repoRecords = try WeeklyBulkRepoRecord
                    .order(Column("latest_event_at").desc)
                    .fetchAll(db)
                let languageRecords = try WeeklyBulkLanguageRecord
                    .order(Column("sort_order").asc)
                    .fetchAll(db)
                let sourceRecords = try WeeklyBulkSourceRecord
                    .order(Column("sort_order").asc)
                    .fetchAll(db)

                let items = repoRecords.compactMap { $0.toDomain() }
                let languages = languageRecords.map { record in
                    TrendingLanguageAggregateDTO(
                        key: record.key,
                        label: record.label,
                        count: record.count
                    )
                }
                return WeeklyBulkCachedSnapshot(
                    sources: sourceRecords.map(\.descriptor),
                    items: items,
                    languages: languages,
                    etag: meta.etag,
                    lastFetchedAt: lastFetchedAt,
                    generatedAt: meta.generatedAt,
                    total: meta.total
                )
            }
            if let snapshot {
                AppLog.network.debug("WeeklyBulk cache hit: \(snapshot.items.count) repos / \(snapshot.languages.count) languages")
            }
            return snapshot
        } catch {
            AppLog.network.warning("WeeklyBulk cache read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func cachedPage(query: WeeklyBulkCacheQuery) async -> WeeklyBulkPageSnapshot? {
        do {
            return try await database.writer.read { db -> WeeklyBulkPageSnapshot? in
                guard let meta = try WeeklyBulkMetaRecord
                    .filter(Column("id") == WeeklyBulkMetaRecord.singletonID)
                    .fetchOne(db)
                else {
                    return nil
                }
                guard let lastFetchedAt = ISO8601DateFormatter.shared.date(from: meta.lastFetchedAt) else {
                    AppLog.network.warning(
                        "WeeklyBulk cachedPage: invalid lastFetchedAt='\(meta.lastFetchedAt, privacy: .public)', treating as empty cache"
                    )
                    return nil
                }

                let page = max(query.page, 1)
                let pageSize = max(query.pageSize, 1)
                let knownFilter = Self.makeSQLFilter(for: query, historyScope: .known)
                let knownTotal = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM weekly_bulk_repos" + knownFilter.whereSQL,
                    arguments: knownFilter.arguments
                ) ?? 0
                let unknownFilter = Self.makeSQLFilter(for: query, historyScope: .unknown)
                let unknownTotal = query.historyPreference == nil ? 0 : try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM weekly_bulk_repos" + unknownFilter.whereSQL,
                    arguments: unknownFilter.arguments
                ) ?? 0
                let usesUnknownGroup = query.historyPreference != nil && knownTotal == 0
                let effectiveFilter = usesUnknownGroup ? unknownFilter : knownFilter
                let total = usesUnknownGroup ? unknownTotal : knownTotal

                let records = try WeeklyBulkRepoRecord.fetchAll(
                    db,
                    sql: """
                    SELECT * FROM weekly_bulk_repos
                    \(effectiveFilter.whereSQL)
                    ORDER BY \(Self.orderSQL(for: query.sort))
                    LIMIT ? OFFSET ?
                    """,
                    arguments: effectiveFilter.arguments + [pageSize, (page - 1) * pageSize]
                )
                let sourceRecords = try WeeklyBulkSourceRecord
                    .order(Column("sort_order").asc)
                    .fetchAll(db)
                let languageRecords = try WeeklyBulkLanguageRecord
                    .order(Column("sort_order").asc)
                    .fetchAll(db)
                let items = records.compactMap { $0.toDomain() }
                var scopedLanguageAggregates: [TrendingLanguageAggregateDTO]?
                if let historyPreference = query.historyPreference,
                   ExploreHistoryScope.preference(historyPreference, for: .weekly) != nil {
                    let catalogLanguageQuery = Self.catalogProjection(of: query)
                    scopedLanguageAggregates = try Self.historyScopedLanguageAggregates(
                        db: db,
                        query: catalogLanguageQuery,
                        languageRecords: languageRecords
                    )
                }
                let catalogTotal: Int
                if let historyPreference = query.historyPreference,
                   ExploreHistoryScope.preference(historyPreference, for: .weekly) != nil {
                    let catalogQuery = Self.catalogProjection(of: query)
                    let catalogKnownFilter = Self.makeSQLFilter(for: catalogQuery, historyScope: .known)
                    let catalogKnown = try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos" + catalogKnownFilter.whereSQL,
                        arguments: catalogKnownFilter.arguments
                    ) ?? 0
                    if catalogKnown > 0 {
                        catalogTotal = catalogKnown
                    } else {
                        let catalogUnknownFilter = Self.makeSQLFilter(for: catalogQuery, historyScope: .unknown)
                        catalogTotal = try Int.fetchOne(
                            db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos" + catalogUnknownFilter.whereSQL,
                            arguments: catalogUnknownFilter.arguments
                        ) ?? 0
                    }
                } else {
                    let scope = Self.sourceScope(excluding: query.hiddenSources)
                    catalogTotal = query.hiddenSources.isEmpty ? meta.total : try Int.fetchOne(
                        db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos WHERE " + scope.sql,
                        arguments: scope.arguments
                    ) ?? 0
                }
                return WeeklyBulkPageSnapshot(
                    sources: sourceRecords.map(\.descriptor),
                    items: items,
                    etag: meta.etag,
                    lastFetchedAt: lastFetchedAt,
                    generatedAt: meta.generatedAt,
                    filteredTotal: total,
                    catalogTotal: catalogTotal,
                    licenseOptions: RepoLicenseFilter.options(try Row.fetchAll(db,
                        sql: "SELECT DISTINCT license_spdx FROM weekly_bulk_repos"
                    ).map { $0["license_spdx"] as String? }),
                    knownDateCount: query.historyPreference == nil ? nil : knownTotal,
                    unknownDateCount: query.historyPreference == nil ? nil : unknownTotal,
                    scopedLanguageAggregates: scopedLanguageAggregates
                )
            }
        } catch {
            AppLog.network.warning("WeeklyBulk cachedPage read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func fetchBulk() async throws -> WeeklyBulkFetchResult {
        // 第一步：拉网络
        let result: WeeklyBulkResult
        do {
            AppLog.network.info("Fetching weekly bulk")
            result = try await api.fetchBulkRepos()
        } catch {
            // 网络失败 → 离线兜底：返回缓存（非空），并标记 source 供 UI 提示。
            if let cached = await cachedBulk(), !cached.items.isEmpty {
                AppLog.network.warning("WeeklyBulk network failed, falling back to cache (\(cached.items.count) repos): \(error.localizedDescription, privacy: .public)")
                return WeeklyBulkFetchResult(
                    bulk: WeeklyBulkResult(
                        sources: cached.sources,
                        items: cached.items,
                        languages: cached.languages,
                        etag: cached.etag,
                        generatedAt: cached.generatedAt,
                        total: cached.total
                    ),
                    source: .cachedFallback,
                    fallbackErrorDescription: error.localizedDescription
                )
            }
            throw error
        }

        // 第二步：整批替换缓存（repos + languages + meta 同一 transaction）
        let now = Date()
        do {
            try await database.writer.write { db in
                try db.execute(sql: "DELETE FROM weekly_bulk_repos")
                try db.execute(sql: "DELETE FROM weekly_bulk_languages")
                try db.execute(sql: "DELETE FROM weekly_bulk_sources")

                for item in result.items {
                    let record = WeeklyBulkRepoRecord.from(item, cachedAt: now)
                    try record.insert(db)
                }
                for (index, lang) in result.languages.enumerated() {
                    let record = WeeklyBulkLanguageRecord(
                        key: lang.key,
                        label: lang.label,
                        count: lang.count,
                        sortOrder: index
                    )
                    try record.insert(db)
                }
                for source in result.sources {
                    try WeeklyBulkSourceRecord(source).insert(db)
                }

                let meta = WeeklyBulkMetaRecord(
                    id: WeeklyBulkMetaRecord.singletonID,
                    etag: result.etag,
                    lastFetchedAt: ISO8601DateFormatter.shared.string(from: now),
                    generatedAt: result.generatedAt,
                    total: result.total
                )
                // PK 已固定为 singleton，save 等价于 upsert（PK 冲突时覆写）。
                try meta.save(db)
            }
        } catch {
            AppLog.network.error("WeeklyBulk cache write failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }

        return WeeklyBulkFetchResult(
            bulk: result,
            source: .network,
            fallbackErrorDescription: nil
        )
    }

    func lastRefreshedAt() async -> Date? {
        do {
            let meta = try await database.writer.read { db in
                try WeeklyBulkMetaRecord
                    .filter(Column("id") == WeeklyBulkMetaRecord.singletonID)
                    .fetchOne(db)
            }
            guard let str = meta?.lastFetchedAt else { return nil }
            return ISO8601DateFormatter.shared.date(from: str)
        } catch {
            AppLog.network.warning("WeeklyBulk lastRefreshedAt read failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func clearCache() async {
        do {
            try await database.writer.write { db in
                try db.execute(sql: "DELETE FROM weekly_bulk_repos")
                try db.execute(sql: "DELETE FROM weekly_bulk_languages")
                try db.execute(sql: "DELETE FROM weekly_bulk_sources")
                try db.execute(sql: "DELETE FROM weekly_bulk_meta")
            }
            AppLog.network.info("WeeklyBulk cache cleared")
        } catch {
            AppLog.network.error("WeeklyBulk clearCache failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private enum WeeklyHistorySQLScope {
        case off
        case known
        case unknown
    }

    /// 侧栏 catalog 和语言计数只叠加长期来源偏好与历史范围，不继承中栏临时筛选。
    private static func catalogProjection(of query: WeeklyBulkCacheQuery) -> WeeklyBulkCacheQuery {
        WeeklyBulkCacheQuery(
            sourceCodes: [],
            coverage: .all,
            hideArchived: false,
            hideForks: false,
            starsFilter: .all,
            pushedRecency: .all,
            language: "",
            searchQuery: "",
            sort: query.sort,
            page: 1,
            pageSize: 1,
            now: query.now,
            licenseFilter: .all,
            hiddenSources: query.hiddenSources,
            historyPreference: query.historyPreference
        )
    }

    private static func makeSQLFilter(
        for query: WeeklyBulkCacheQuery,
        historyScope: WeeklyHistorySQLScope = .off
    ) -> (whereSQL: String, arguments: StatementArguments) {
        var clauses: [String] = []
        var arguments = StatementArguments()

        if !query.sourceCodes.isEmpty || !query.hiddenSources.isEmpty {
            let scope = sourceScope(including: query.sourceCodes, excluding: query.hiddenSources)
            clauses.append(scope.sql)
            _ = arguments.append(contentsOf: scope.arguments)
        }

        if let historyPreference = query.historyPreference,
           let scopedPreference = ExploreHistoryScope.preference(historyPreference, for: .weekly),
           let historyClause = historyClause(for: scopedPreference, query: query, scope: historyScope) {
            clauses.append(historyClause.sql)
            _ = arguments.append(contentsOf: historyClause.arguments)
        }

        switch query.coverage {
        case .all:
            break
        case .multipleSources:
            clauses.append("json_array_length(COALESCE(source_types_json, '[]')) >= 2")
        case .singleSource:
            clauses.append("json_array_length(COALESCE(source_types_json, '[]')) = 1")
        }

        if let license = query.licenseFilter.sqlPredicate(column: .weekly) {
            clauses.append(license.sql)
            _ = arguments.append(contentsOf: StatementArguments(license.arguments))
        }
        if query.hideArchived {
            clauses.append("is_archived = 0")
        }
        if query.hideForks {
            clauses.append("is_fork = 0")
        }
        if query.starsFilter.rawValue > 0 {
            clauses.append("stars >= ?")
            _ = arguments.append(contentsOf: [query.starsFilter.rawValue])
        }
        if query.pushedRecency.rawValue > 0,
           let cutoff = Calendar(identifier: .gregorian).date(byAdding: .day, value: -query.pushedRecency.rawValue, to: query.now) {
            clauses.append("pushed_at >= ?")
            _ = arguments.append(contentsOf: [ISO8601DateFormatter.shared.string(from: cutoff)])
        }
        if !query.language.isEmpty {
            if query.language == TrendingLanguage.uncategorizedKey {
                clauses.append("(language IS NULL OR language = '')")
            } else {
                clauses.append("lower(language) = lower(?)")
                _ = arguments.append(contentsOf: [query.language])
            }
        }
        let searchTerm = QuickSearchTextMatcher.normalized(query.searchQuery)
        if !searchTerm.isEmpty {
            // 缓存分页必须先搜索再 LIMIT，否则只会命中当前已加载页，结果会随滚动变化。
            clauses.append("""
                (lower(full_name) LIKE lower(?)
                    OR lower(COALESCE(description, '')) LIKE lower(?)
                    OR lower(COALESCE(language, '')) LIKE lower(?)
                    OR lower(COALESCE(topics_json, '')) LIKE lower(?))
                """)
            let pattern = "%\(searchTerm)%"
            _ = arguments.append(contentsOf: [pattern, pattern, pattern, pattern])
        }

        guard !clauses.isEmpty else { return ("", arguments) }
        return (" WHERE " + clauses.joined(separator: " AND "), arguments)
    }

    /// 同一条来源必须同时满足临时选择和长期偏好，EXISTS 让多来源仓库只参与一次计数和分页。
    private static func sourceScope(
        including selectedSources: Set<String> = [],
        excluding hiddenSources: Set<String>
    ) -> (sql: String, arguments: StatementArguments) {
        let codes = selectedSources.isEmpty ? hiddenSources : selectedSources.subtracting(hiddenSources)
        guard !codes.isEmpty else { return (selectedSources.isEmpty ? "1" : "0", StatementArguments()) }
        let membership = selectedSources.isEmpty ? "NOT IN" : "IN"
        let placeholders = Array(repeating: "?", count: codes.count).joined(separator: ",")
        return (
            "EXISTS (SELECT 1 FROM json_each(COALESCE(source_types_json, '[]')) WHERE value \(membership) (\(placeholders)))",
            StatementArguments(codes.sorted())
        )
    }

    /// 历史范围的侧栏语言计数必须与 catalog 徽章同一投影：只叠加长期来源偏好和时间范围。
    private static func historyScopedLanguageAggregates(
        db: Database,
        query: WeeklyBulkCacheQuery,
        languageRecords: [WeeklyBulkLanguageRecord]
    ) throws -> [TrendingLanguageAggregateDTO] {
        let knownFilter = Self.makeSQLFilter(for: query, historyScope: .known)
        let knownCount = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM weekly_bulk_repos" + knownFilter.whereSQL,
            arguments: knownFilter.arguments
        ) ?? 0
        let filter = knownCount > 0 ? knownFilter : Self.makeSQLFilter(for: query, historyScope: .unknown)
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT COALESCE(language, '') AS key, COUNT(*) AS count
            FROM weekly_bulk_repos\(filter.whereSQL)
            GROUP BY COALESCE(language, '')
            """,
            arguments: filter.arguments
        )
        let labels = Dictionary(languageRecords.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        return rows.map { row in
            let key = row["key"] as String? ?? ""
            return TrendingLanguageAggregateDTO(
                key: key,
                label: labels[key] ?? (key.isEmpty ? "Uncategorized" : key),
                count: row["count"] as Int? ?? 0
            )
        }
        .sorted { lhs, rhs in
            if lhs.key.isEmpty != rhs.key.isEmpty {
                return lhs.key.isEmpty
            }
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
        }
    }

    /// 周刊历史范围按“启用来源的最近代表事件”判断；未知组只包含没有任何可解析事件日期的行。
    private static func historyClause(
        for preference: ExploreHistoryPreference,
        query: WeeklyBulkCacheQuery,
        scope: WeeklyHistorySQLScope
    ) -> (sql: String, arguments: StatementArguments)? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let start = preference.dateRange.startDate(now: query.now, calendar: calendar),
              let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: query.now)) else {
            return nil
        }

        let selectedSources = query.sourceCodes.subtracting(query.hiddenSources)
        let excludedSources = selectedSources.isEmpty ? query.hiddenSources : []
        var sourceClauses: [String] = []
        var sourceArguments: [String] = []
        if !selectedSources.isEmpty {
            let placeholders = Array(repeating: "?", count: selectedSources.count).joined(separator: ",")
            sourceClauses.append("json_extract(je.value, '$.source_code') IN (\(placeholders))")
            sourceArguments.append(contentsOf: selectedSources.sorted())
        } else if !excludedSources.isEmpty {
            let placeholders = Array(repeating: "?", count: excludedSources.count).joined(separator: ",")
            sourceClauses.append("json_extract(je.value, '$.source_code') NOT IN (\(placeholders))")
            sourceArguments.append(contentsOf: excludedSources.sorted())
        }
        let sourceSQL = sourceClauses.isEmpty ? "" : " AND " + sourceClauses.joined(separator: " AND ")
        let datePredicate = "unixepoch(json_extract(je.value, '$.occurred_at')) IS NOT NULL"
        var historyArguments = StatementArguments(sourceArguments)
        _ = historyArguments.append(contentsOf: [start.timeIntervalSince1970, end.timeIntervalSince1970])
        switch scope {
        case .off:
            return nil
        case .known:
            return (
                """
                EXISTS (SELECT 1 FROM json_each(COALESCE(source_entries_json, '[]')) je
                        WHERE \(datePredicate)\(sourceSQL)
                          AND unixepoch(json_extract(je.value, '$.occurred_at')) >= ?
                          AND unixepoch(json_extract(je.value, '$.occurred_at')) < ?)
                """,
                historyArguments
            )
        case .unknown:
            return (
                """
                NOT EXISTS (SELECT 1 FROM json_each(COALESCE(source_entries_json, '[]')) je
                        WHERE \(datePredicate)\(sourceSQL))
                """,
                StatementArguments(sourceArguments)
            )
        }
    }

    private static func orderSQL(for sort: WeeklyFeedSort) -> String {
        let pinPrefix = """
            is_pinned DESC, CASE WHEN is_pinned THEN COALESCE(pin_position, 9223372036854775807) END ASC,
            CASE WHEN is_pinned THEN gh_repo_id END DESC,
            """ + " "
        switch sort {
        case .defaultOrder:
            return pinPrefix + "latest_event_at DESC, gh_repo_id DESC"
        case .starsDesc:
            return pinPrefix + "stars DESC, gh_repo_id DESC"
        case .starsAsc:
            return pinPrefix + "stars ASC, gh_repo_id DESC"
        case .updatedDesc:
            return pinPrefix + "COALESCE(updated_at, '') DESC, gh_repo_id DESC"
        case .updatedAsc:
            return pinPrefix + "COALESCE(updated_at, '\u{FFFD}') ASC, gh_repo_id DESC"
        case .createdDesc:
            return pinPrefix + "COALESCE(created_at, '') DESC, gh_repo_id DESC"
        case .createdAsc:
            return pinPrefix + "COALESCE(created_at, '\u{FFFD}') ASC, gh_repo_id DESC"
        case .nameAsc:
            return pinPrefix + "lower(full_name) ASC, gh_repo_id DESC"
        case .nameDesc:
            return pinPrefix + "lower(full_name) DESC, gh_repo_id DESC"
        }
    }
}
