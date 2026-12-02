//
// The X cache is a public, provider-scoped SQLite index. Full repo and source
// objects are decoded only for requested results.
//

import Foundation
import GRDB

struct XProjectsCatalogKey: Hashable, Sendable {
    let providerID: String
    let revision: Int64
}

struct XProjectsCatalogMetadata: Equatable, Sendable {
    let key: XProjectsCatalogKey
    let generatedAt: String
    let checkedAt: Date
    let etag: String?
    let total: Int
}

struct XProjectsSummary: Equatable, Sendable {
    let metadata: XProjectsCatalogMetadata
    let accounts: [XProjectsAccount]
    let languages: [String]
    let timelines: [String: XProjectsTimelineProgress]
    /// 每个账号名下的仓库数。同一仓库可以被多个账号提到，所以各项之和可以大于目录总数。
    let repoCountByAuthorID: [String: Int]
}

struct XProjectsQuery: Hashable, Sendable {
    /// 空集合表示该组的“全部”，集合身份不依赖点击顺序。
    var authorIDs: Set<String> = []
    var languages: Set<String> = []
    var search = ""
    /// 侧栏点了还没有目录记录的关注账号。空 `authorIDs` 仍表示全部，不能用空集合表示「这个账号没有项目」。
    var pendingHandle: String? = nil
    var historyWindow: ExploreHistoryWindow? = nil

    var hasFilters: Bool { !authorIDs.isEmpty || !languages.isEmpty || pendingHandle != nil }

    mutating func toggleAuthor(_ authorID: String) {
        pendingHandle = nil
        authorIDs.formSymmetricDifference([authorID])
    }

    mutating func toggleLanguage(_ language: String) {
        languages.formSymmetricDifference([language])
    }
}

struct XProjectsRow: Identifiable, Sendable {
    let repository: DiscoveryRepoDTO
    let authorHandle: String
    let postID: String
    let publishedAt: Date
    let sourceCount: Int
    var id: Int64 { repository.repoID }
}

struct XProjectsPage: Sendable {
    let metadata: XProjectsCatalogMetadata
    let matchedTotal: Int
    let rows: [XProjectsRow]
    let limit: Int
    let offset: Int
    var nextOffset: Int? { offset + rows.count < matchedTotal && !rows.isEmpty ? offset + rows.count : nil }
}

/// 限定后的公开目录计数；账号数逐人按仓去重，不能相加推导父计数。
struct XProjectsHistoryCounts: Sendable {
    let total: Int
    let byAuthor: [String: Int]
}

/// Actor-owned cache; every replacement clears source lists and old index entries in the same transaction.
struct XProjectsSQLiteCache {
    struct CachedSources: Sendable {
        let sources: [XProjectsSource]
        let etag: String?
    }

    private let reader: DatabaseQueue

    init(file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.add(function: DatabaseFunction("x_projects_search", argumentCount: 2, pure: true) { values in
                let text = String.fromDatabaseValue(values[0]) ?? ""
                let term = String.fromDatabaseValue(values[1]) ?? ""
                return text.localizedCaseInsensitiveContains(term)
            })
        }
        reader = try DatabaseQueue(path: file.path, configuration: configuration)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-x-projects") { db in
            try db.execute(sql: """
                CREATE TABLE snapshots (
                    provider TEXT PRIMARY KEY, revision INTEGER NOT NULL, generated_at TEXT NOT NULL,
                    checked_at REAL NOT NULL, etag TEXT, total INTEGER NOT NULL
                );
                CREATE TABLE accounts (
                    provider TEXT NOT NULL, author_id TEXT NOT NULL, handle TEXT NOT NULL,
                    PRIMARY KEY (provider, author_id)
                );
                CREATE TABLE repos (
                    provider TEXT NOT NULL, repo_id INTEGER NOT NULL, language TEXT, search_text TEXT NOT NULL,
                    source_count INTEGER NOT NULL, body BLOB NOT NULL, PRIMARY KEY (provider, repo_id)
                );
                CREATE INDEX repos_language ON repos(provider, language, repo_id);
                CREATE TABLE evidence (
                    provider TEXT NOT NULL, repo_id INTEGER NOT NULL, post_id TEXT NOT NULL, author_id TEXT NOT NULL,
                    published_at REAL NOT NULL, published_text TEXT NOT NULL, PRIMARY KEY (provider, repo_id, post_id)
                );
                CREATE INDEX evidence_latest ON evidence(provider, repo_id, published_at DESC, post_id DESC);
                CREATE INDEX evidence_author ON evidence(provider, author_id, repo_id, published_at DESC, post_id DESC);
                CREATE TABLE source_lists (
                    provider TEXT NOT NULL, repo_id INTEGER NOT NULL, etag TEXT, body BLOB NOT NULL,
                    PRIMARY KEY (provider, repo_id)
                );
                """)
        }
        migrator.registerMigration("v2-x-projects-timelines") { db in
            try db.execute(sql: "CREATE TABLE timelines (provider TEXT PRIMARY KEY, body BLOB NOT NULL)")
        }
        // 头像不是发现目录契约。旧缓存补空列，下次显式刷新再写入。
        migrator.registerMigration("v3-x-projects-avatars") { db in
            try db.execute(sql: "ALTER TABLE accounts ADD COLUMN image_url TEXT")
        }
        // 头像按 handle 另存。没有 GitHub 项目的账号不会进入目录，但侧栏仍然要显示头像。
        migrator.registerMigration("v4-x-projects-profile-images") { db in
            try db.execute(sql: """
                CREATE TABLE profile_images (
                    provider TEXT NOT NULL, handle TEXT NOT NULL, image_url TEXT NOT NULL,
                    PRIMARY KEY (provider, handle)
                )
                """)
        }
        try migrator.migrate(reader)
    }

    func saveProfileImage(providerID: String, handle: String, url: String) throws {
        try reader.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO profile_images (provider, handle, image_url) VALUES (?, ?, ?)",
                arguments: [providerID, handle, url]
            )
        }
    }

    func profileImages(providerID: String) throws -> [String: String] {
        try reader.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT handle, image_url FROM profile_images WHERE provider = ?", arguments: [providerID]
            )
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["handle"] as String, $0["image_url"] as String) })
        }
    }

    func metadata(providerID: String) throws -> XProjectsCatalogMetadata? {
        try reader.read { try Self.metadata($0, providerID: providerID) }
    }

    func summary(providerID: String) throws -> XProjectsSummary? {
        try reader.read { db in
            guard let metadata = try Self.metadata(db, providerID: providerID) else { return nil }
            let accounts = try Row.fetchAll(db, sql: """
                SELECT author_id, handle, image_url FROM accounts WHERE provider = ? ORDER BY handle COLLATE NOCASE, author_id
                """, arguments: [providerID]).map(Self.account(from:))
            let languages = try String.fetchAll(db, sql: """
                SELECT DISTINCT language FROM repos WHERE provider = ? AND language IS NOT NULL
                ORDER BY language COLLATE NOCASE, language
                """, arguments: [providerID])
            let timelines = try Data.fetchOne(db, sql: "SELECT body FROM timelines WHERE provider = ?", arguments: [providerID])
            let progress = try timelines.map { try JSONDecoder().decode([String: XProjectsTimelineProgress].self, from: $0) } ?? [:]
            let countRows = try Row.fetchAll(db, sql: """
                SELECT author_id, COUNT(DISTINCT repo_id) AS repo_count
                FROM evidence WHERE provider = ? GROUP BY author_id
                """, arguments: [providerID])
            let repoCountByAuthorID = Dictionary(uniqueKeysWithValues: countRows.map { row -> (String, Int) in
                let authorID: String = row["author_id"]
                let count: Int64 = row["repo_count"]
                return (authorID, Int(count))
            })
            return XProjectsSummary(
                metadata: metadata, accounts: accounts, languages: languages, timelines: progress,
                repoCountByAuthorID: repoCountByAuthorID
            )
        }
    }

    /// 只统计已采集证据，不能拿核验时间或未读取的 X 历史补数。
    func historyCounts(key: XProjectsCatalogKey, window: ExploreHistoryWindow) throws -> XProjectsHistoryCounts? {
        try reader.read { db in
            guard try Self.checkedMetadata(db, key: key, providerID: key.providerID) != nil else { return nil }
            let args: StatementArguments = [key.providerID, window.start.timeIntervalSince1970, window.end.timeIntervalSince1970]
            let scope = "FROM evidence WHERE provider = ? AND " + Self.historyPredicate("evidence")
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT repo_id) " + scope, arguments: args) ?? 0
            let rows = try Row.fetchAll(db, sql: "SELECT author_id, COUNT(DISTINCT repo_id) AS count " + scope + " GROUP BY author_id", arguments: args)
            let counts = Dictionary(uniqueKeysWithValues: rows.map { ($0["author_id"] as String, $0["count"] as Int) })
            return XProjectsHistoryCounts(total: total, byAuthor: counts)
        }
    }

    private static func historyPredicate(_ evidence: String) -> String {
        "\(evidence).published_at >= ? AND \(evidence).published_at < ?"
    }

    /// Match author on evidence before picking the newest row. For pagination only the current page's DTOs are decoded.
    func page(key: XProjectsCatalogKey?, providerID: String, query: XProjectsQuery, limit: Int, offset: Int, repoID: Int64?) throws -> XProjectsPage? {
        try reader.read { db in
            guard let metadata = try Self.checkedMetadata(db, key: key, providerID: providerID) else { return nil }
            // 账号还没进目录时必须给出空页。若退回「全部」，侧栏选中一个新账号会突然铺开其他账号的仓库。
            if query.pendingHandle != nil {
                return XProjectsPage(metadata: metadata, matchedTotal: 0, rows: [], limit: limit, offset: offset)
            }
            var repoWhere = "r.provider = ?"
            var repoArgs: StatementArguments = [providerID]
            if let repoID {
                repoWhere += " AND r.repo_id = ?"
                repoArgs += [repoID]
            }
            if !query.languages.isEmpty {
                let placeholders = Array(repeating: "?", count: query.languages.count).joined(separator: ",")
                repoWhere += " AND r.language IN (\(placeholders))"
                repoArgs += StatementArguments(query.languages.sorted())
            }
            if !query.search.isEmpty {
                repoWhere += " AND x_projects_search(r.search_text, ?)"
                repoArgs += [query.search]
            }
            let authorIDs = query.authorIDs.sorted()
            let authorPlaceholders = Array(repeating: "?", count: authorIDs.count).joined(separator: ",")
            // 在挑选最新原帖前限制作者，卡片作者、排序和计数才会使用同一组匹配结果。
            var evidenceWhere = authorIDs.isEmpty ? "" : " AND e.author_id IN (\(authorPlaceholders))"
            var evidenceArgs = StatementArguments(authorIDs)
            if let window = query.historyWindow {
                evidenceWhere += " AND " + Self.historyPredicate("e")
                evidenceArgs += [window.start.timeIntervalSince1970, window.end.timeIntervalSince1970]
            }
            let matched = """
                FROM repos r
                JOIN evidence e ON e.provider = r.provider AND e.repo_id = r.repo_id AND e.post_id = (
                    SELECT e.post_id FROM evidence e
                    WHERE e.provider = r.provider AND e.repo_id = r.repo_id\(evidenceWhere)
                    ORDER BY e.published_at DESC, e.post_id DESC LIMIT 1
                )
                WHERE \(repoWhere)
                """
            let args = evidenceArgs + repoArgs
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) \(matched)", arguments: args) ?? 0
            let rows = try Row.fetchAll(db, sql: """
                SELECT selected.body, selected.post_id, selected.published_at, selected.source_count, a.handle
                FROM (
                    SELECT r.body, r.provider, e.author_id, e.post_id, e.published_at, r.source_count, r.repo_id
                    \(matched)
                    ORDER BY e.published_at DESC, r.repo_id ASC
                    LIMIT ? OFFSET ?
                ) selected JOIN accounts a ON a.provider = selected.provider AND a.author_id = selected.author_id
                ORDER BY selected.published_at DESC, selected.repo_id ASC
                """, arguments: args + [limit, offset])
            let decoder = JSONDecoder()
            return try XProjectsPage(metadata: metadata, matchedTotal: total, rows: rows.map { row in
                XProjectsRow(repository: try decoder.decode(DiscoveryRepoDTO.self, from: row["body"]),
                             authorHandle: row["handle"], postID: row["post_id"],
                             publishedAt: Date(timeIntervalSince1970: row["published_at"]), sourceCount: row["source_count"])
            }, limit: limit, offset: offset)
        }
    }

    /// Personal collection has full evidence at publication time. Cursors advance with the evidence
    /// in the same transaction, so a crash or failed write cannot skip a page.
    func replace(_ catalog: XProjectsCatalog, providerID: String, etag: String?, checkedAt: Date,
                 localSources: [XProjectsSource]? = nil, timelines: [String: XProjectsTimelineProgress]? = nil) throws {
        try catalog.validate()
        let counts = Dictionary(grouping: catalog.evidenceIndex, by: \.repoID).mapValues(\.count)
        let timestamp = LinuxDoTimestampParser()
        let encoder = JSONEncoder()
        let sourceLists = Dictionary(grouping: localSources ?? [], by: \.repoID)
        if let localSources {
            let handles = Dictionary(uniqueKeysWithValues: catalog.accounts.map { ($0.id, $0.handle) })
            guard localSources.count == catalog.evidenceIndex.count,
                  Set(localSources.map(\.evidence)) == Set(catalog.evidenceIndex),
                  localSources.allSatisfy({
                      handles[$0.authorID] == $0.authorHandle && $0.safeURL != nil && timestamp.parse($0.verifiedAt) != nil
                  }) else { throw XProjectsCacheError.invalidSnapshot }
        }
        try reader.write { db in
            for sql in [
                "DELETE FROM source_lists WHERE provider = ?", "DELETE FROM evidence WHERE provider = ?",
                "DELETE FROM repos WHERE provider = ?", "DELETE FROM accounts WHERE provider = ?"
            ] {
                try db.execute(sql: sql, arguments: [providerID])
            }
            for account in catalog.accounts {
                try db.execute(sql: "INSERT INTO accounts (provider, author_id, handle, image_url) VALUES (?, ?, ?, ?)",
                               arguments: [providerID, account.id, account.handle, account.profileImageURL])
            }
            for repo in catalog.repositories {
                let search = [repo.name, repo.fullName, repo.description ?? "", repo.language ?? ""] + repo.topics
                let language: String? = repo.language.flatMap { $0.isEmpty ? nil : $0 }
                try db.execute(sql: "INSERT INTO repos VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [providerID, repo.repoID, language, search.joined(separator: "\n"), counts[repo.repoID],
                                           try encoder.encode(repo)])
            }
            for evidence in catalog.evidenceIndex {
                guard let date = timestamp.parse(evidence.publishedAt) else { throw XProjectsCacheError.invalidSnapshot }
                try db.execute(sql: "INSERT INTO evidence VALUES (?, ?, ?, ?, ?, ?)",
                               arguments: [providerID, evidence.repoID, evidence.postID, evidence.authorID,
                                           date.timeIntervalSince1970, evidence.publishedAt])
            }
            for (repoID, sources) in sourceLists {
                let sorted = sources.sorted {
                    $0.publishedAt == $1.publishedAt ? $0.postID > $1.postID : $0.publishedAt > $1.publishedAt
                }
                try db.execute(sql: "INSERT INTO source_lists VALUES (?, ?, NULL, ?)",
                               arguments: [providerID, repoID, try encoder.encode(sorted)])
            }
            try db.execute(sql: "INSERT OR REPLACE INTO snapshots VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: [providerID, catalog.revision, catalog.generatedAt, checkedAt.timeIntervalSince1970, etag, catalog.total])
            if let timelines {
                try db.execute(sql: "INSERT OR REPLACE INTO timelines VALUES (?, ?)", arguments: [providerID, try encoder.encode(timelines)])
            }
        }
    }

    /// Called only on a user-initiated personal refresh or removal, never when restoring or paging the list.
    func personalContents(providerID: String) throws -> XProjectsPersonalContents {
        try reader.read { db in
            let accounts = try Row.fetchAll(db, sql: "SELECT author_id, handle, image_url FROM accounts WHERE provider = ?",
                                            arguments: [providerID]).map(Self.account(from:))
            let decoder = JSONDecoder()
            let repositories = try Data.fetchAll(db, sql: "SELECT body FROM repos WHERE provider = ?", arguments: [providerID])
                .map { try decoder.decode(DiscoveryRepoDTO.self, from: $0) }
            let sources = try Data.fetchAll(db, sql: "SELECT body FROM source_lists WHERE provider = ?", arguments: [providerID])
                .flatMap { try decoder.decode([XProjectsSource].self, from: $0) }
            return XProjectsPersonalContents(accounts: accounts, repositories: repositories, sources: sources)
        }
    }

    func markChecked(key: XProjectsCatalogKey, etag: String?, at checkedAt: Date) throws {
        try reader.write { db in
            try db.execute(sql: "UPDATE snapshots SET checked_at = ?, etag = ? WHERE provider = ? AND revision = ?",
                           arguments: [checkedAt.timeIntervalSince1970, etag, key.providerID, key.revision])
        }
    }

    func sources(key: XProjectsCatalogKey, repoID: Int64) throws -> CachedSources? {
        try reader.read { db in
            guard try Self.checkedMetadata(db, key: key, providerID: key.providerID) != nil,
                  let row = try Row.fetchOne(db, sql: "SELECT etag, body FROM source_lists WHERE provider = ? AND repo_id = ?",
                                             arguments: [key.providerID, repoID]) else { return nil }
            return CachedSources(sources: try JSONDecoder().decode([XProjectsSource].self, from: row["body"]), etag: row["etag"])
        }
    }

    /// Enforce that source details match the complete index, not just the requested repo ID.
    func saveSources(_ payload: XProjectsSourcesPayload, key: XProjectsCatalogKey, repoID: Int64, etag: String?) throws {
        let timestamp = LinuxDoTimestampParser()
        try reader.write { db in
            let metadata = try Self.checkedMetadata(db, key: key, providerID: key.providerID)
            let indexed = try Row.fetchAll(db, sql: """
                SELECT e.post_id, e.author_id, e.published_text, a.handle
                FROM evidence e JOIN accounts a ON e.provider = a.provider AND e.author_id = a.author_id
                WHERE e.provider = ? AND e.repo_id = ?
                ORDER BY e.published_at DESC, e.post_id DESC
                """, arguments: [key.providerID, repoID])
            guard metadata?.generatedAt == payload.generatedAt, payload.revision == key.revision,
                  payload.complete, payload.repoID == repoID, !indexed.isEmpty, indexed.count == payload.sources.count,
                  zip(indexed, payload.sources).allSatisfy({ row, source in
                      source.repoID == repoID && source.postID == (row["post_id"] as String)
                          && source.authorID == (row["author_id"] as String) && source.publishedAt == (row["published_text"] as String)
                          && source.authorHandle == (row["handle"] as String) && source.safeURL != nil
                          && timestamp.parse(source.verifiedAt) != nil
                  }) else { throw XProjectsCacheError.invalidSnapshot }
            try db.execute(sql: "INSERT OR REPLACE INTO source_lists VALUES (?, ?, ?, ?)",
                           arguments: [key.providerID, repoID, etag, try JSONEncoder().encode(payload.sources)])
        }
    }

    private static func account(from row: Row) -> XProjectsAccount {
        XProjectsAccount(id: row["author_id"], handle: row["handle"], profileImageURL: row["image_url"])
    }

    private static func checkedMetadata(_ db: Database, key: XProjectsCatalogKey?, providerID: String) throws -> XProjectsCatalogMetadata? {
        let current = try metadata(db, providerID: providerID)
        if let key, current?.key != key { throw XProjectsCacheError.revisionChanged }
        return current
    }

    private static func metadata(_ db: Database, providerID: String) throws -> XProjectsCatalogMetadata? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM snapshots WHERE provider = ?", arguments: [providerID]) else { return nil }
        return XProjectsCatalogMetadata(key: XProjectsCatalogKey(providerID: providerID, revision: row["revision"]),
                                        generatedAt: row["generated_at"], checkedAt: Date(timeIntervalSince1970: row["checked_at"]),
                                        etag: row["etag"], total: row["total"])
    }
}
