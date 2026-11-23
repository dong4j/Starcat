//
//  RepoHealthServiceTests.swift
//  StarcatTests
//
//  验证 Repo Health 手动刷新与 repo 访问状态的衔接。
//

import Testing
import Foundation
@testable import Starcat

@Suite("RepoHealthService")
struct RepoHealthServiceTests {

    @Test("后台候选和覆盖率排除确认失联的 Star，同时保留知识库记录")
    @MainActor
    func unavailableReposStayOutOfBackgroundCoverage() async throws {
        let database = try InMemoryDatabaseManager()
        let repos = GRDBRepoRepository(database: database)
        let notes = GRDBRepoNoteRepository(database: database)
        try await database.insertRepoFixture(id: 1, name: "live")
        try await database.insertRepoFixture(id: 2, name: "offline")
        try await notes.updateLibraryState(repoId: 2, state: .inLibrary)
        try await repos.updateAccessState(repoId: 2, state: .unavailable, reason: "404", checkedAt: Date())

        let readmes = try await ReadmePrefetchRepository(database: database).coverageSummary()
        let health = try await GRDBRepoHealthRepository(database: database).coverageSummary()
        let scores = try await GRDBOpenSSFScoreRepository(database: database).coverageSummary()
        let lists = GRDBGitHubStarListRepository(database: database)
        #expect(try await lists.ungroupedRepoCount() == 2)
        #expect(try await lists.ungroupedRepoCount(accessibleOnly: true) == 1)
        #expect(readmes.starredTotal == 1)
        #expect(health.candidateTotal == 1)
        #expect(scores.candidateTotal == 1)
        #expect(try await repos.fetchKnowledgeRepos().map(\.id) == [2])
    }

    @Test("repo metadata 404 时标记不可访问且不改变知识库归属")
    func metadataNotFoundMarksRepoUnavailable() async throws {
        let db = try InMemoryDatabaseManager()
        let repoRepository = GRDBRepoRepository(database: db)
        let noteRepository = GRDBRepoNoteRepository(database: db)
        let releaseRepository = GRDBReleaseRepository(database: db)
        let openSSFRepository = GRDBOpenSSFScoreRepository(database: db)
        let healthRepository = GRDBRepoHealthRepository(database: db)
        let api = MockGitHubAPIClient()

        try await db.insertRepoFixture(id: 42, owner: "octo", name: "gone")
        try await noteRepository.updateLibraryState(repoId: 42, state: .inLibrary)
        api.releasesHandler = { _, _, _ in
            APIResponse(value: [], linkHeader: LinkHeader(nextPage: nil, lastPage: nil), rateLimit: .empty, statusCode: 200, etag: nil)
        }
        api.repoHandler = { _, _ in
            throw NetworkError.notFound
        }

        let access = await RepositoryAccessService(
            repository: repoRepository, accountID: { 42 }, clientForRepository: { _ in api }
        )
        let service = RepoHealthService(
            repository: healthRepository,
            releaseRepository: releaseRepository,
            openSSFRepository: openSSFRepository,
            repositoryAccess: access,
            apiClient: api
        )

        let repo = try #require(try await repoRepository.findById(42))
        _ = try await service.refreshWithLatestSignals(repo: repo)

        let saved = try #require(try await repoRepository.findById(42))
        #expect(saved.accessState == .unavailable)
        #expect(saved.accessReason != nil)
        #expect(try await noteRepository.fetchLibraryState(repoId: 42) == .inLibrary)
        #expect((try await repoRepository.fetchKnowledgeRepos()).map(\.id).contains(42))
    }
}
