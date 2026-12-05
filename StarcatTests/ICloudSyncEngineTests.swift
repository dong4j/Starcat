// 两个真实 GRDB 领域仓储与合成传输的 V199-07 推拉回归，不实例化 CloudKit。

import Foundation
import GRDB
import Testing
@testable import Starcat

@MainActor
@Suite("iCloud 业务推拉模拟")
struct ICloudSyncEngineTests {
    @Test("两个非空库取并集，空库加入不覆盖；离线补传和删除防复活")
    func firstMergeAndOfflineDeletion() async throws {
        let scope = try makeScope()
        let cloud = MemoryTransport()
        let a = try makeDatabase(scope)
        let b = try makeDatabase(scope)
        let empty = try makeDatabase(scope, includeRepos: false)
        let notesA = GRDBRepoNoteRepository(database: a)
        let notesB = GRDBRepoNoteRepository(database: b)
        let aTags = GRDBTagRepository(database: a)
        let bTags = GRDBTagRepository(database: b)
        let aEdges = GRDBRepoTagRepository(database: a)
        try await aTags.create(tag("t-a"))
        try await bTags.create(tag("t-b"))
        try await aEdges.addTag(repoId: 10, tagId: "t-a")
        try await GRDBRepoTagRepository(database: b).addTag(repoId: 10, tagId: "t-b")
        try await notesA.updateContent(repoId: 10, content: "from synthetic A")
        try await notesB.updateContent(repoId: 11, content: "from synthetic B")
        let ae = engine(cloud, device: "A")
        let be = engine(cloud, device: "B")
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        try await be.run(scope: scope, zone: .userData, writer: b.writer)
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        try await engine(cloud, device: "C").run(scope: scope, zone: .userData, writer: empty.writer)
        #expect(try await notesA.find(repoId: 11)?.content == "from synthetic B")
        #expect(try await notesB.find(repoId: 10)?.content == "from synthetic A")
        #expect(try await GRDBRepoNoteRepository(database: empty).find(repoId: 10)?.content == "from synthetic A")
        #expect(try await aEdges.fetchTagIds(forRepo: 10).sorted() == ["t-a", "t-b"])
        let bothTags = try await aTags.fetchAll()
        #expect(Set(bothTags.map(\.name)).count == 2)

        await cloud.setOffline(true)
        try await aEdges.removeTag(repoId: 10, tagId: "t-a")
        await #expect(throws: MemoryTransport.Failure.offline) { try await ae.run(scope: scope, zone: .userData, writer: a.writer) }
        #expect(try await aEdges.fetchTagIds(forRepo: 10) == ["t-b"])
        await cloud.setOffline(false)
        await cloud.loseNextReceipt()
        await #expect(throws: MemoryTransport.Failure.offline) { try await ae.run(scope: scope, zone: .userData, writer: a.writer) }
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        #expect(await cloud.saveCount("repo-tag:10:t-a") == 2) // 创建 + 删除，不重复保存
        try await be.run(scope: scope, zone: .userData, writer: b.writer)
        try await engine(cloud, device: "C").run(scope: scope, zone: .userData, writer: empty.writer)
        #expect(try await GRDBRepoTagRepository(database: b).fetchTagIds(forRepo: 10) == ["t-b"])
        #expect(try await GRDBRepoTagRepository(database: empty).fetchTagIds(forRepo: 10) == ["t-b"])
    }

    @Test("同期正文分歧持久保留；阅读和入库继续独立应用")
    func bodyConflictDoesNotBlockOtherFields() async throws {
        let scope = try makeScope()
        let cloud = MemoryTransport()
        let a = try makeDatabase(scope)
        let b = try makeDatabase(scope)
        let notesA = GRDBRepoNoteRepository(database: a)
        let notesB = GRDBRepoNoteRepository(database: b)
        let ae = engine(cloud, device: "A")
        let be = engine(cloud, device: "B")
        try await notesA.updateContent(repoId: 10, content: "synthetic baseline")
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        try await be.run(scope: scope, zone: .userData, writer: b.writer)

        try await notesA.updateContent(repoId: 10, content: "synthetic local A")
        try await notesB.updateContent(repoId: 10, content: nil)
        try await notesB.updateStatus(repoId: 10, status: .using)
        try await notesB.updateLibraryState(repoId: 10, state: .outsideLibrary)
        try await be.run(scope: scope, zone: .userData, writer: b.writer)
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        let noteA = try #require(try await notesA.find(repoId: 10))
        #expect(noteA.content == "synthetic local A")
        #expect(noteA.status == "using" && noteA.libraryState == "outside_library")
        let alternatives = try await a.writer.read { db -> [ICloudSyncMutation] in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT remote_value, conflict_local_value FROM icloud_sync_received WHERE record_name = 'note:10'"))
            return try ["remote_value", "conflict_local_value"].map { column in try JSONDecoder().decode(ICloudSyncMutation.self, from: row[column]) }
        }
        guard case .note(_, nil, _, _) = alternatives[0].payload,
              case .note(_, "synthetic local A", _, _) = alternatives[1].payload else {
            Issue.record("未持久化两份正文"); return
        }
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        #expect(await cloud.saveCount("note:10") == 2)
        let conflicts = try await ae.noteConflicts(scope: scope, writer: a.writer)
        let conflict = try #require(conflicts.first)
        try await notesA.updateContent(repoId: 10, content: "synthetic newer edit")
        await #expect(throws: ICloudSyncEngine.SyncError.conflictChanged) {
            try await ae.resolveNote(conflict, choice: .remote, scope: scope, writer: a.writer)
        }
        // 已保存两版正文的本机库即使在缺云配置的版本中也能审阅和保存决定。
        let offline = ICloudSyncEngine(transport: nil, deviceID: "A", checkAccess: { _, _ in }, repository: { _ in nil })
        let refreshed = try await offline.noteConflicts(scope: scope, writer: a.writer)
        try await offline.resolveNote(try #require(refreshed.first), choice: .merged("synthetic merged"), scope: scope, writer: a.writer)
        try await ae.run(scope: scope, zone: .userData, writer: a.writer)
        try await be.run(scope: scope, zone: .userData, writer: b.writer)
        #expect(try await notesB.find(repoId: 10)?.content == "synthetic merged")
        #expect(try await ae.noteConflicts(scope: scope, writer: a.writer).isEmpty)
        #expect(await cloud.saveCount("note:10") == 3)
    }

    @Test("单条服务器版本冲突不阻塞其它记录；重试保留并补传该条")
    func partialConditionalWrite() async throws {
        let scope = try makeScope()
        let cloud = MemoryTransport()
        let database = try makeDatabase(scope)
        let tags = GRDBTagRepository(database: database)
        try await tags.create(tag("a-first"))
        var second = tag("b-second")
        second.name = "Second synthetic name"
        try await tags.create(second)
        await cloud.rejectOnce("tag:a-first")
        let localEngine = engine(cloud, device: "A")
        await #expect(throws: ICloudSyncEngine.SyncError.recordChanged) {
            try await localEngine.run(scope: scope, zone: .userData, writer: database.writer)
        }
        #expect(await cloud.saveCount("tag:a-first") == 0)
        #expect(await cloud.saveCount("tag:b-second") == 1)
        let pending = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT business_key FROM icloud_sync_dirty")
        }
        #expect(pending == ["a-first"])
        try await localEngine.run(scope: scope, zone: .userData, writer: database.writer)
        #expect(await cloud.saveCount("tag:a-first") == 1)
        #expect(await cloud.saveCount("tag:b-second") == 1)
    }

    private func makeScope() throws -> ICloudSyncScope {
        try #require(ICloudSyncScope(githubUserID: 1, container: "fixture", iCloudRecordName: "test-account"))
    }

    /// 测试库预装 GitHub 仓库父行，源数据从正常仓储写入。
    private func makeDatabase(_ scope: ICloudSyncScope, includeRepos: Bool = true) throws -> InMemoryDatabaseManager {
        let database = try InMemoryDatabaseManager(userId: 1)
        try database.writer.write { db in
            if includeRepos {
                try db.execute(sql: """
                    INSERT INTO repos (id, owner, name, full_name, html_url) VALUES
                        (10, 'fixture', 'a', 'fixture/a', 'https://github.com/fixture/a'),
                        (11, 'fixture', 'b', 'fixture/b', 'https://github.com/fixture/b');
                    """)
            }
            try ICloudLocalBusinessScope.activate(scope, startingData: .current, currentGitHubID: 1, in: db)
            try ICloudSyncLocalLedger.saveConsent(.init(isEnabled: true), for: scope, in: db)
        }
        return database
    }

    private func engine(_ cloud: MemoryTransport, device: String) -> ICloudSyncEngine {
        ICloudSyncEngine(transport: cloud, deviceID: device, checkAccess: { _, _ in }, repository: { id in
            let dto = GitHubRepoDTO(id: id, name: "fixture-\(id)", fullName: "synthetic/fixture-\(id)",
                owner: .init(id: 1, login: "synthetic", name: nil, avatarUrl: nil), description: nil, language: nil,
                stargazersCount: 0, forksCount: 0, watchersCount: 0, topics: nil, license: nil, homepage: nil,
                htmlUrl: "https://github.com/synthetic/fixture", cloneUrl: nil, sshUrl: nil, isPrivate: false,
                fork: false, archived: false, pushedAt: nil, createdAt: nil, updatedAt: nil, openIssuesCount: nil,
                defaultBranch: nil, disabled: nil, isTemplate: nil, score: nil, visibility: "public")
            return ICloudSyncProjection.PublicRepository(verifiedResponse: dto)
        })
    }

    private func tag(_ id: String) -> Starcat.Tag {
        Starcat.Tag(id: id, name: "Same synthetic name", color: nil, icon: nil, sortOrder: 0,
            isPreset: false, parentId: nil, createdAt: "fixture", updatedAt: "fixture")
    }
}

/// 分页接近区域增量流：游标指向事件位置，条件保存拒绝不匹配的已知服务器版本。
private actor MemoryTransport: ICloudSyncTransport {
    enum Failure: Error, Equatable { case offline, wrongVersion }
    private var changes: [ICloudSyncMutation] = []
    private var current: [String: ICloudSyncMutation] = [:]
    private var offline = false
    private var dropReceipt = false
    private var rejectRecordName: String?

    func setOffline(_ value: Bool) { offline = value }
    func loseNextReceipt() { dropReceipt = true }
    func rejectOnce(_ name: String) { rejectRecordName = name }
    func saveCount(_ key: String) -> Int { changes.filter { $0.recordName == key }.count }

    func pull(scope: ICloudSyncScope, zone: ICloudSyncZone, cursor: Data?) async throws -> ICloudSyncPage {
        guard !offline else { throw Failure.offline }
        let index = cursor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let end = min(changes.count, index + 2)
        return ICloudSyncPage(records: Array(changes[index..<end]), cursor: Data(String(end).utf8), moreComing: end < changes.count)
    }

    func save(_ mutation: ICloudSyncMutation, expected: ICloudSyncRevision?, scope: ICloudSyncScope, zone: ICloudSyncZone) async throws {
        guard !offline else { throw Failure.offline }
        if rejectRecordName == mutation.recordName {
            rejectRecordName = nil
            throw ICloudSyncEngine.SyncError.recordChanged
        }
        if current[mutation.recordName]?.revision == mutation.revision { return }
        guard current[mutation.recordName]?.revision == expected else { throw Failure.wrongVersion }
        current[mutation.recordName] = mutation
        changes.append(mutation)
        if dropReceipt { dropReceipt = false; throw Failure.offline }
    }
}
