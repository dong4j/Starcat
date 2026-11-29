//
//  当前账号数据库内的 Gist 集合和文件缓存。缓存读取从不触发远端请求。
//

import Foundation
import GRDB

/// 分页由真实查询边界与同步覆盖状态决定。未完成的同步可以保留已有快照。
struct GistCachePage: Sendable {
    let items: [GistDocument]
    let isComplete: Bool
    let cacheHit: Bool
    let refreshedAt: Date?
    let total: Int?
    let hasMore: Bool
}

struct GistCachedDetail: Sendable {
    let document: GistDocument
    let fetchedAt: Date
}

/// writer 只存在于单个操作的账号快照中；账号切换屏障会等待旧操作退出。
struct GistCache: Sendable {
    let writer: any DatabaseWriter

    func page(
        collection: GistCollection, query: String, offset: Int, limit: Int,
        publicOnly: Bool = false, newestFirst: Bool = true
    ) async throws -> GistCachePage {
        let query = Self.searchText(query.trimmingCharacters(in: .whitespacesAndNewlines))
        return try await writer.read { db in
            let coverage = try Row.fetchOne(db, sql: """
                SELECT refreshed_at, complete FROM gist_collection_state WHERE collection = ?
                """, arguments: [collection.rawValue])
            let refreshedAt: Double? = coverage?["refreshed_at"]
            let isComplete: Bool = coverage?["complete"] ?? false
            var filter = """
                FROM gist_memberships m JOIN gist_documents d ON d.id = m.gist_id
                WHERE m.collection = ?
                """
            var args: StatementArguments = [collection.rawValue]
            if publicOnly { filter += " AND d.is_public = 1" }
            let snapshotFilter = filter
            if !query.isEmpty {
                filter += """
                     AND (instr(d.search_text, ?) > 0 OR EXISTS (
                         SELECT 1 FROM gist_file_texts f WHERE f.gist_id = d.id AND instr(f.search_text, ?) > 0
                     ))
                    """
                args += [query, query]
            }
            let total = isComplete ? try Int.fetchOne(db, sql: "SELECT COUNT(*) \(filter)", arguments: args) : nil
            let order = newestFirst ? "DESC" : "ASC"
            let rows = try Data.fetchAll(db, sql: """
                SELECT d.summary \(filter) ORDER BY d.updated_at \(order), d.id ASC LIMIT ? OFFSET ?
                """, arguments: args + [limit + 1, offset])
            var cacheHit = coverage != nil || !rows.isEmpty
            if !cacheHit, offset > 0 || !query.isEmpty {
                cacheHit = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 \(snapshotFilter))",
                                             arguments: [collection.rawValue]) ?? false
            }
            return GistCachePage(items: try rows.prefix(limit).map { try Self.decode($0) },
                                 isComplete: isComplete, cacheHit: cacheHit,
                                 refreshedAt: refreshedAt.map(Date.init(timeIntervalSince1970:)),
                                 total: total, hasMore: rows.count > limit)
        }
    }

    func detail(_ id: GistID) async throws -> GistCachedDetail? {
        try await writer.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT detail, fetched_at FROM gist_documents WHERE id = ? AND detail IS NOT NULL
                """, arguments: [id.value]) else { return nil }
            return GistCachedDetail(document: try Self.decode(row["detail"]),
                                    fetchedAt: Date(timeIntervalSince1970: row["fetched_at"]))
        }
    }

    func file(_ id: GistID, name: String, document: GistDocument) async throws -> String? {
        try await writer.read { db in
            guard let detail = try Data.fetchOne(db, sql: "SELECT detail FROM gist_documents WHERE id = ?",
                                                arguments: [id.value]),
                  try Self.decode(detail) == document.metadata else { throw GistError.conflict }
            return try String.fetchOne(db, sql: "SELECT content FROM gist_file_texts WHERE gist_id = ? AND name = ?",
                                       arguments: [id.value, name])
        }
    }

    /// 侧栏数量只反映当前账号库里已落下的成员，不要求这次同步已经完整结束。
    func count(_ collection: GistCollection) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM gist_memberships WHERE collection = ?",
                arguments: [collection.rawValue]
            ) ?? 0
        }
    }

    func isStarred(_ id: GistID) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM gist_memberships WHERE collection = 'starred' AND gist_id = ?)
                """, arguments: [id.value]) ?? false
        }
    }

    /// 每页落库后即可展示；只有完整遍历才能剔除未见的集合成员。
    func acceptPage(_ documents: [GistDocument], collection: GistCollection, syncID: UUID) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO gist_collection_state(collection, complete) VALUES (?, 0)
                ON CONFLICT(collection) DO UPDATE SET complete = 0
                """, arguments: [collection.rawValue])
            for document in documents {
                try Self.save(document, asDetail: false, in: db)
                try Self.saveMembership(collection, id: document.id, syncID: syncID, in: db)
            }
        }
    }

    func finishRefresh(_ collection: GistCollection, syncID: UUID, now: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                DELETE FROM gist_memberships WHERE collection = ? AND (sync_id IS NULL OR sync_id <> ?);
                INSERT INTO gist_collection_state(collection, complete, refreshed_at) VALUES (?, 1, ?)
                ON CONFLICT(collection) DO UPDATE SET complete = 1, refreshed_at = excluded.refreshed_at;
                """, arguments: [collection.rawValue, syncID.uuidString, collection.rawValue, now.timeIntervalSince1970])
        }
    }

    func saveDetail(_ document: GistDocument, addTo collection: GistCollection? = nil) async throws {
        try await writer.write { db in
            try Self.save(document, asDetail: true, in: db)
            if let collection { try Self.saveMembership(collection, id: document.id, syncID: nil, in: db) }
        }
    }

    /// 读取正文后若文件元数据已换版，丢弃旧响应。此检查与写入在同一事务中执行。
    func saveFile(_ text: String, named name: String, for document: GistDocument) async throws {
        try await writer.write { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT detail FROM gist_documents WHERE id = ?",
                                              arguments: [document.id]),
                  try Self.decode(data) == document.metadata
            else { throw GistError.conflict }
            try Self.saveText(text, name: name, id: document.id, in: db)
        }
    }

    func setStarred(_ starred: Bool, document: GistDocument) async throws {
        try await writer.write { db in
            try Self.save(document, asDetail: true, in: db)
            if starred {
                try Self.saveMembership(.starred, id: document.id, syncID: nil, in: db)
            } else {
                try db.execute(sql: "DELETE FROM gist_memberships WHERE collection = 'starred' AND gist_id = ?",
                               arguments: [document.id])
            }
        }
    }

    func delete(_ id: GistID) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM gist_documents WHERE id = ?", arguments: [id.value])
        }
    }

    /// 同一版本的列表结果通常省略正文、截断和历史。保留该版本详情，
    /// 而远端换版时立即清理旧文件，防止缓存搜索和复制命中过期正文。
    private static func save(_ document: GistDocument, asDetail: Bool, in db: Database) throws {
        let metadata = document.metadata
        let row = try Row.fetchOne(db, sql: "SELECT summary, detail FROM gist_documents WHERE id = ?",
                                   arguments: [document.id])
        let oldSummary: Data? = row?["summary"]
        let old = try oldSummary.map(decode)
        if let old, old.updatedAt > metadata.updatedAt {
            if asDetail { throw GistError.conflict }
            return
        }

        let oldDetail: Data? = row?["detail"]
        let oldVersion = try oldDetail.map(decode)?.version
        let sameFiles = old?.files.mapValues(\.rawUrl) == metadata.files.mapValues(\.rawUrl)
            && old?.files.mapValues(\.size) == metadata.files.mapValues(\.size)
        let keepDetail = old?.updatedAt == metadata.updatedAt && old?.description == metadata.description
            && old?.owner == metadata.owner && old?.public == metadata.public && sameFiles
            && (!asDetail || (oldVersion != nil && oldVersion == metadata.version))
        if !keepDetail {
            try db.execute(sql: "DELETE FROM gist_file_texts WHERE gist_id = ?", arguments: [metadata.id])
        }
        let search = [metadata.description ?? ""] + metadata.fileNames + metadata.files.values.compactMap(\.language)
        let encoded = try JSONEncoder().encode(metadata)
        let freshDetail: Data? = asDetail ? encoded : keepDetail ? oldDetail : nil
        let fetchedAt = asDetail ? Date().timeIntervalSince1970 : nil
        try db.execute(sql: """
            INSERT INTO gist_documents(id, is_public, updated_at, search_text, summary, detail, fetched_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET is_public = excluded.is_public, updated_at = excluded.updated_at,
              search_text = excluded.search_text, summary = excluded.summary, detail = excluded.detail,
              fetched_at = CASE WHEN excluded.detail IS NULL THEN NULL
                                ELSE COALESCE(excluded.fetched_at, gist_documents.fetched_at) END
            """, arguments: [metadata.id, metadata.public, metadata.updatedAt, searchText(search.joined(separator: "\n")),
                             encoded, freshDetail, fetchedAt])
        if asDetail {
            for (name, file) in document.files {
                if let text = file.completeText { try saveText(text, name: name, id: document.id, in: db) }
            }
        }
    }

    private static func saveText(_ text: String, name: String, id: String, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO gist_file_texts(gist_id, name, content, search_text) VALUES (?, ?, ?, ?)
            ON CONFLICT(gist_id, name) DO UPDATE SET content = excluded.content, search_text = excluded.search_text
            """, arguments: [id, name, text, searchText(text)])
    }

    private static func saveMembership(_ collection: GistCollection, id: String, syncID: UUID?, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO gist_memberships(collection, gist_id, sync_id) VALUES (?, ?, ?)
            ON CONFLICT(collection, gist_id) DO UPDATE SET sync_id = excluded.sync_id
            """, arguments: [collection.rawValue, id, syncID?.uuidString])
    }

    private static func decode(_ data: Data) throws -> GistDocument {
        try JSONDecoder().decode(GistDocument.self, from: data)
    }

    private static func searchText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
