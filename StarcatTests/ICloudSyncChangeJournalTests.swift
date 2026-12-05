// V199-07 待传写入回归：调用现有本机仓储，不调用真实 CloudKit、GitHub 或购买渠道。

import Foundation
import GRDB
import Testing
@testable import Starcat

@Suite("iCloud 本地领域写入和待传同事务")
struct ICloudSyncChangeJournalTests {
    private enum Interruption: Error { case aborted }

    @Test("正文、阅读、入库独立；撤销事务及旧回执不会产生丢失或重复修改")
    func domainChangesAndAcknowledgement() async throws {
        let (db, scope) = try makeStore()
        let notes = GRDBRepoNoteRepository(database: db)
        let release = GRDBReleaseSubscriptionRepository(database: db)
        let edges = GRDBRepoTagRepository(database: db)
        let history = GRDBSearchHistoryRepository(database: db)
        await #expect(throws: Interruption.aborted) {
            try await db.writer.write { connection in
                try connection.execute(sql: "INSERT INTO tags (id, name, created_at, updated_at) VALUES ('aborted', 'Aborted', 'fixture', 'fixture')")
                throw Interruption.aborted
            }
        }
        #expect(try await rows(db).isEmpty)
        try await edges.setTags(repoId: 10, tagIds: ["tag"])
        let initial = try await rows(db)
        #expect(initial.map(\.kind) == ["repo-tag"])
        try await edges.setTags(repoId: 10, tagIds: ["tag", "tag"])
        #expect(try await rows(db) == initial)
        try await edges.removeTag(repoId: 10, tagId: "tag")
        try await notes.markAsReadIfNeeded(repoId: 10)
        try await notes.updateStatus(repoId: 10, status: .using)
        try await notes.updateContent(repoId: 10, content: "synthetic first")
        let before = try await rows(db)
        let note = try #require(before.first(where: { $0.kind == "note" }))
        #expect(before.first(where: { $0.kind == "repo-tag" })?.deleted == true)
        #expect(before.first(where: { $0.kind == "reading-status" })?.automatic == false)
        #expect(before.first(where: { $0.kind == "library-membership" })?.automatic == true)
        try await notes.updateLibraryState(repoId: 10, state: .outsideLibrary)
        try await notes.updateContent(repoId: 10, content: "synthetic second")
        try await db.writer.write { connection in
            try ICloudSyncChangeJournal.acknowledge(scope: scope, kind: note.kind, key: note.key, changeID: note.changeID, in: connection)
        }
        let after = try await rows(db)
        #expect(after.first(where: { $0.kind == "note" })?.changeID != note.changeID)
        #expect(after.first(where: { $0.kind == "library-membership" })?.automatic == false)
        try await release.subscribe(repoId: 10, primingReleaseId: nil, primingTagName: nil)
        let subscribed = try await rows(db)
        try await release.updatePollCursor(repoId: 10, latestReleaseId: 42, latestTagName: "local-only", polledAt: Date())
        #expect(try await rows(db) == subscribed)
        try await notes.updateContent(repoId: 11, content: "irrelevant private note")
        try await history.record("history remains local")
        #expect(try await rows(db) == subscribed)
    }

    @Test("独立同意后历史关键词入队，容量淘汰不产生墓碑；主动单删创建脱敏墓碑")
    func searchDeletionOnlyWhenExplicit() async throws {
        let (db, scope) = try makeStore()
        let history = GRDBSearchHistoryRepository(database: db)
        try await db.writer.write { connection in
            try ICloudSyncLocalLedger.saveConsent(.init(isEnabled: true, syncSearchHistory: true), for: scope, in: connection)
        }
        for index in 0..<51 { try await history.record("Synthetic Search \(index)") }
        let visible = try await history.fetchAll()
        #expect(visible.count == 50)
        let queued = try await rows(db)
        #expect(queued.count == 51 && queued.allSatisfy { !$0.deleted && $0.payload != nil })
        let key = try #require(visible.first?.queryLower)
        try await history.remove(query: key)
        let deleted = try await rows(db).filter(\.deleted)
        #expect(deleted.map(\.key) == [ICloudSyncPayload.searchKey(key)])
        #expect(deleted.first?.payload == nil)
        try await history.clearAll()
        #expect(try await rows(db).filter(\.deleted) == deleted)
    }

    /// 先写测试库业务行再绑定；升级和首次同意本身不应触发待传写入。
    private func makeStore() throws -> (InMemoryDatabaseManager, ICloudSyncScope) {
        let db = try InMemoryDatabaseManager(userId: 1)
        let scope = try #require(ICloudSyncScope(githubUserID: 1, container: "fixture", iCloudRecordName: "a"))
        try db.writer.write { connection in
            try connection.execute(sql: """
                INSERT INTO repos (id, owner, name, full_name, html_url, is_private) VALUES
                    (10, 'fixture', 'public', 'fixture/public', 'https://github.com/fixture/public', 0),
                    (11, 'fixture', 'private', 'fixture/private', 'https://github.com/fixture/private', 1);
                INSERT INTO tags (id, name, created_at, updated_at) VALUES ('tag', 'Fixture', 'fixture', 'fixture');
                """)
            try ICloudLocalBusinessScope.activate(scope, startingData: .current, currentGitHubID: 1, in: connection)
        }
        return (db, scope)
    }

    private struct Entry: Equatable, Sendable {
        let kind: String
        let key: String
        let changeID: String
        let deleted: Bool
        let automatic: Bool
        let payload: Data?
    }

    private func rows(_ db: InMemoryDatabaseManager) async throws -> [Entry] {
        try await db.writer.read { connection in
            try Row.fetchAll(connection, sql: "SELECT * FROM icloud_sync_dirty ORDER BY kind, business_key").map { row in
                Entry(kind: row["kind"], key: row["business_key"], changeID: row["change_id"], deleted: row["is_deleted"],
                      automatic: row["is_automatic"], payload: row["payload"])
            }
        }
    }
}
