// 同 GitHub 下更换 iCloud 的合成回归：领域仓储、FTS、外部 ID 回读和重建入口共用活动作用域。

import Foundation
import GRDB
import Testing
@testable import Starcat

@Suite("同一 GitHub 的本机 iCloud 整理资料切换")
struct ICloudLocalBusinessScopeTests {
    private let githubID: Int64 = 17
    private let repoID: Int64 = 101
    private let timestamp = "2026-12-04T00:00:00Z"

    @Test("A→B→A：不同账号复用仓库时正文和私有索引互不串联，人工改写和排除可恢复")
    func sameRepoInTwoScopes() async throws {
        let manager = try InMemoryDatabaseManager(userId: githubID)
        let notes = GRDBRepoNoteRepository(database: manager)
        let tags = GRDBRepoTagRepository(database: manager)
        let chunks = GRDBRAGChunkRepository(database: manager)
        let a = try #require(ICloudSyncScope(githubUserID: githubID, container: "fixture", iCloudRecordName: "scope-a"))
        let b = try #require(ICloudSyncScope(githubUserID: githubID, container: "fixture", iCloudRecordName: "scope-b"))

        try await manager.writer.write { db in
            try db.execute(sql: """
                INSERT INTO repos (id, owner, name, full_name, html_url, is_starred)
                VALUES (?, 'fixture', 'same', 'fixture/same', 'https://github.com/fixture/same', 1);
                INSERT INTO tags (id, name, is_preset, created_at, updated_at) VALUES ('preset', 'System preset', 1, ?, ?);
                INSERT INTO tags (id, name, created_at, updated_at) VALUES ('a-tag', 'alocaltagmarker', ?, ?);
                INSERT INTO repo_tags (repo_id, tag_id, created_at) VALUES (?, 'a-tag', ?), (?, 'preset', ?);
                """, arguments: [repoID, timestamp, timestamp, timestamp, timestamp, repoID, timestamp, repoID, timestamp])
            try ICloudLocalBusinessScope.activate(a, startingData: .current, currentGitHubID: githubID, in: db)
        }
        try await notes.updateContent(repoId: repoID, content: "alocalnotemarker")
        try await notes.updateLibraryState(repoId: repoID, state: .inLibrary)
        let repo = try await manager.writer.read { db in try #require(try Repo.fetchOne(db, key: repoID)) }
        let aDraft = try await build(repo, notes: notes, tags: tags)
        _ = try await chunks.replaceSource(repoId: repoID, source: .notes, drafts: aDraft.notes)
        _ = try await chunks.replaceSource(repoId: repoID, source: .metadata, drafts: aDraft.metadata)
        _ = try await chunks.replaceSource(repoId: repoID, source: .readme, drafts: aDraft.readme)
        let aChunks = try await chunks.fetchKnowledgeChunks(repoId: repoID)
        let aNote = try #require(aChunks.first(where: { $0.source == .notes }))
        let aMeta = try #require(aChunks.first(where: { $0.source == .metadata }))
        let aNoteID = try #require(aNote.id)
        let aMetaID = try #require(aMeta.id)
        try await chunks.saveKnowledgeChunkOverride(id: aNoteID, title: "A edited", sectionPath: "Notes", content: "amanualeditmarker")
        try await chunks.setKnowledgeChunkExcluded(id: aNoteID, isExcluded: true)
        #expect(try await chunks.keywordSearch(query: "alocaltagmarker", repoIDs: [repoID], limit: 10).count == 1)
        try await manager.writer.write { db in
            try db.execute(sql: """
                INSERT INTO rag_conversations (id, title, created_at, updated_at) VALUES ('existing-case', 'existing', ?, ?);
                INSERT INTO rag_messages (id, conversation_id, role, content, created_at)
                VALUES ('existing-message', 'existing-case', 'assistant', 'local conversation', ?);
                INSERT INTO rag_message_citations (id, message_id, chunk_id, repo_id, repo_full_name, source, rank, score)
                VALUES ('existing-citation', 'existing-message', ?, ?, 'fixture/same', 'notes', 1, 0.8);
                """, arguments: [timestamp, timestamp, timestamp, aNoteID, repoID])
            try ICloudLocalBusinessScope.activate(b, startingData: .savedOrEmpty, currentGitHubID: githubID, in: db)
        }
        #expect(try await notes.find(repoId: repoID) == nil)
        #expect(try await tags.fetchTags(forRepo: repoID).map(\.id) == ["preset"])
        try await notes.updateLibraryState(repoId: repoID, state: .inLibrary)
        #expect(try await chunks.fetchChunks(ids: [aNoteID, aMetaID]).isEmpty)
        #expect(try await chunks.keywordSearch(query: "alocaltagmarker", repoIDs: [repoID], limit: 10).isEmpty)
        try await chunks.restoreKnowledgeChunk(id: aNoteID) // 迟到的旧分片操作不能动归档。

        try await notes.updateContent(repoId: repoID, content: "blocalnotemarker")
        let bDraft = try await build(repo, notes: notes, tags: tags)
        #expect(bDraft.all.allSatisfy { !$0.content.contains("alocal") && !$0.content.contains("amanualeditmarker") })
        _ = try await chunks.replaceSource(repoId: repoID, source: .notes, drafts: bDraft.notes)
        _ = try await chunks.replaceSource(repoId: repoID, source: .metadata, drafts: bDraft.metadata)
        #expect(try await chunks.keywordSearch(query: "blocalnotemarker", repoIDs: [repoID], limit: 10).count == 1)
        #expect(try await chunks.keywordSearch(query: "publicreadmemarker", repoIDs: [repoID], limit: 10).count == 1)

        try await manager.writer.write { db in
            try ICloudLocalBusinessScope.activate(a, startingData: .savedOrEmpty, currentGitHubID: githubID, in: db)
        }
        #expect(try await notes.find(repoId: repoID)?.content == "alocalnotemarker")
        #expect(try await chunks.keywordSearch(query: "blocalnotemarker", repoIDs: [repoID], limit: 10).isEmpty)
        let restoredDraft = try await build(repo, notes: notes, tags: tags)
        _ = try await chunks.replaceSource(repoId: repoID, source: .notes, drafts: restoredDraft.notes)
        _ = try await chunks.replaceSource(repoId: repoID, source: .metadata, drafts: restoredDraft.metadata)
        let managed = try await chunks.fetchManagedKnowledgeChunks(repoId: repoID, limit: 20, offset: 0)
        let restored = try #require(managed.chunks.first(where: { $0.id == aNoteID }))
        #expect(restored.chunk.content == "amanualeditmarker")
        #expect(restored.isExcluded && restored.hasOverride)
        try await manager.writer.read { db in
            #expect(try Int64.fetchOne(db, sql: "SELECT chunk_id FROM rag_message_citations WHERE id = 'existing-citation'") == aNoteID)
            #expect(try String.fetchOne(db, sql: "SELECT content FROM rag_messages WHERE id = 'existing-message'") == "local conversation")
            #expect(try Bool.fetchOne(db, sql: "SELECT is_starred FROM repos WHERE id = ?", arguments: [repoID]) == true)
            try db.checkForeignKeys()
        }
    }

    /// 使用生产输入模型和纯本机构建器，不调用 embedding、外部检索或 GitHub。
    private func build(_ repo: Repo, notes: GRDBRepoNoteRepository, tags: GRDBRepoTagRepository) async throws -> RAGChunkBuildOutput {
        let note = try await notes.find(repoId: repo.id)
        let names = try await tags.fetchTags(forRepo: repo.id).map(\.name)
        return RAGChunkBuilder().build(.init(repo: repo, readme: "# Public fixture\n\npublicreadmemarker", note: note,
                                             summaryText: nil, summarySourceID: "", tags: names))
    }
}
