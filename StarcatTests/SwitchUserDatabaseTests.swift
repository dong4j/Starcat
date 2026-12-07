//
//  SwitchUserDatabaseTests.swift
//  StarcatTests
//
//  2026-06-12 多账号 DB 隔离单元测试。
//
//  覆盖范围（与 plan §7 对齐）：
//  - `InMemoryDatabaseManager.reopen`：切换到不同 userId 后旧库数据不可见
//  - 真磁盘 `DatabaseManager(userId:basePathOverride:)`：跨切换持久化（A→B→A 数据还在）
//  - `userId == nil` 走 `users/_anonymous` 路径，Migration 跑通
//  - `_meta.json` 元信息文件写到 user 目录
//  - `AuthSession` 4 个钩子点（signIn 路径 / restore 路径 / signOut / invalidateSession）
//    都触发 `onUserSessionChanged` 且参数符合预期
//
//  设计取舍：
//  - 不打网络（用 MockGitHubAPIClient）
//  - 真磁盘测试用 tmpDir，测试结束清理；不污染开发者本地 Application Support
//  - 测试方法标 @MainActor —— DatabaseManager.reopen 是 @MainActor func
//

import Testing
import Foundation
import GRDB
@testable import Starcat

@Suite("Multi-account DB switch")
struct SwitchUserDatabaseTests {

    // MARK: - In-memory: 切换后旧数据不可见

    @Test("InMemoryDatabaseManager: reopen 后旧库数据不可见")
    @MainActor
    func inMemorySwitchEmptyAfterReopen() async throws {
        let db = try InMemoryDatabaseManager(userId: 12345)
        #expect(db.currentUserId == 12345)

        let repo = Self.makeRepoRecord(id: 100, name: "starcat")
        try await db.writer.write { conn in
            var repoCopy = repo
            try repoCopy.save(conn)
        }
        let countBefore = try await db.writer.read { conn in
            try Repo.fetchCount(conn)
        }
        #expect(countBefore == 1)

        try await db.reopen(userId: 67890)
        #expect(db.currentUserId == 67890)

        let countAfter = try await db.writer.read { conn in
            try Repo.fetchCount(conn)
        }
        #expect(countAfter == 0)
    }

    @Test("InMemoryDatabaseManager: reopen 到相同 userId 是 no-op")
    @MainActor
    func inMemoryReopenSameUserIsNoop() async throws {
        let db = try InMemoryDatabaseManager(userId: 12345)
        let repo = Self.makeRepoRecord(id: 100, name: "starcat")
        try await db.writer.write { conn in
            var repoCopy = repo
            try repoCopy.save(conn)
        }
        try await db.reopen(userId: 12345)
        let count = try await db.writer.read { conn in
            try Repo.fetchCount(conn)
        }
        #expect(count == 1, "same userId reopen 不应清掉数据")
    }

    // MARK: - 真磁盘：跨切换持久化

    @Test("DatabaseManager: A→B→A 切回数据仍在（持久化语义）")
    @MainActor
    func diskPersistsAcrossSwitch() async throws {
        let tmpRoot = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let db = try DatabaseManager(userId: 12345, basePathOverride: tmpRoot)
        #expect(db.currentUserId == 12345)
        #expect(db.databasePath?.contains("/users/12345/") == true)

        let repoA = Self.makeRepoRecord(id: 100, name: "a_repo")
        try await db.writer.write { conn in
            var repoCopy = repoA
            try repoCopy.save(conn)
        }

        try await db.reopen(userId: 67890)
        #expect(db.currentUserId == 67890)
        #expect(db.databasePath?.contains("/users/67890/") == true)

        let countOnB = try await db.writer.read { conn in
            try Repo.fetchCount(conn)
        }
        #expect(countOnB == 0, "切到 B 后不应看到 A 的数据")

        let repoB = Self.makeRepoRecord(id: 200, name: "b_repo")
        try await db.writer.write { conn in
            var repoCopy = repoB
            try repoCopy.save(conn)
        }

        try await db.reopen(userId: 12345)
        let aRepos = try await db.writer.read { conn in
            try Repo.fetchAll(conn)
        }
        #expect(aRepos.count == 1)
        #expect(aRepos.first?.id == 100)
    }

    @Test("DatabaseManager: libraryState/notes/status 按账号隔离且切回可恢复")
    @MainActor
    func libraryStateAndPrivateDataAreIsolatedPerUser() async throws {
        let tmpRoot = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let db = try DatabaseManager(userId: 12345, basePathOverride: tmpRoot)
        let repoA = Self.makeRepoRecord(id: 100, name: "shared_repo")
        try await db.writer.write { conn in
            var copy = repoA
            try copy.save(conn)
        }
        var noteRepo = GRDBRepoNoteRepository(database: db)
        try await noteRepo.updateLibraryState(repoId: 100, state: .inLibrary)
        try await noteRepo.updateContent(repoId: 100, content: "A 的笔记")
        try await noteRepo.updateStatus(repoId: 100, status: .using)
        let noteA = try #require(try await noteRepo.find(repoId: 100))
        let aLibraryUpdatedAt = try #require(noteA.libraryUpdatedAt)

        try await db.reopen(userId: 67890)
        noteRepo = GRDBRepoNoteRepository(database: db)
        let repoB = Self.makeRepoRecord(id: 100, name: "shared_repo")
        try await db.writer.write { conn in
            var copy = repoB
            try copy.save(conn)
        }
        #expect(try await noteRepo.fetchLibraryState(repoId: 100) == .outsideLibrary)
        try await noteRepo.updateContent(repoId: 100, content: "B 的笔记")
        try await noteRepo.updateStatus(repoId: 100, status: .read)
        let noteB = try #require(try await noteRepo.find(repoId: 100))
        #expect(noteB.libraryState == LibraryState.outsideLibrary.rawValue)
        #expect(noteB.libraryUpdatedAt == nil)

        try await db.reopen(userId: nil)
        noteRepo = GRDBRepoNoteRepository(database: db)
        #expect(try await noteRepo.find(repoId: 100) == nil)
        #expect(try await noteRepo.fetchLibraryState(repoId: 100) == .outsideLibrary)

        try await db.reopen(userId: 12345)
        noteRepo = GRDBRepoNoteRepository(database: db)
        let restoredA = try #require(try await noteRepo.find(repoId: 100))
        #expect(restoredA.content == "A 的笔记")
        #expect(restoredA.status == RepoStatus.using.rawValue)
        #expect(restoredA.libraryState == LibraryState.inLibrary.rawValue)
        #expect(restoredA.libraryUpdatedAt == aLibraryUpdatedAt)

        try await db.reopen(userId: 67890)
        noteRepo = GRDBRepoNoteRepository(database: db)
        let restoredB = try #require(try await noteRepo.find(repoId: 100))
        #expect(restoredB.content == "B 的笔记")
        #expect(restoredB.status == RepoStatus.read.rawValue)
        #expect(restoredB.libraryState == LibraryState.outsideLibrary.rawValue)
        #expect(restoredB.libraryUpdatedAt == nil)
    }

    // MARK: - Anonymous fallback

    @Test("DatabaseManager: userId=nil 走 _anonymous 目录，Migration 跑通可读写")
    @MainActor
    func anonymousFallback() async throws {
        let tmpRoot = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let db = try DatabaseManager(userId: nil, basePathOverride: tmpRoot)
        #expect(db.currentUserId == nil)
        #expect(db.databasePath?.contains("/users/_anonymous/") == true)

        let repo = Self.makeRepoRecord(id: 999, name: "anon")
        try await db.writer.write { conn in
            var repoCopy = repo
            try repoCopy.save(conn)
        }
        let count = try await db.writer.read { conn in
            try Repo.fetchCount(conn)
        }
        #expect(count == 1)
    }

    @Test("DatabaseManager: 登录用户目录下应有 _meta.json")
    @MainActor
    func writesUserMetaFile() async throws {
        let tmpRoot = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        _ = try DatabaseManager(userId: 12345, basePathOverride: tmpRoot)
        let metaURL = tmpRoot
            .appendingPathComponent(AppConstants.usersDirectoryName)
            .appendingPathComponent("12345")
            .appendingPathComponent(AppConstants.userMetaFileName)
        #expect(FileManager.default.fileExists(atPath: metaURL.path))
    }

    @Test("DatabaseManager: anonymous 目录不写 _meta.json（避免噪音）")
    @MainActor
    func anonymousDoesNotWriteMeta() async throws {
        let tmpRoot = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        _ = try DatabaseManager(userId: nil, basePathOverride: tmpRoot)
        let metaURL = tmpRoot
            .appendingPathComponent(AppConstants.usersDirectoryName)
            .appendingPathComponent(AppConstants.anonymousUserDirectoryName)
            .appendingPathComponent(AppConstants.userMetaFileName)
        #expect(!FileManager.default.fileExists(atPath: metaURL.path))
    }

    // MARK: - AuthSession 钩子点

    @Test("AuthSession 缓存恢复先切账户数据库再发布登录态")
    @MainActor
    func cachedSessionSwitchesDatabaseBeforeAuthentication() async {
        let session = Self.makeAuthSession()
        let user = Self.makeMockUser(id: 12345)
        var stateSeenWhileSwitching: AuthState?

        session.onUserSessionChanged = { userID, persist, publish in
            #expect(userID == user.id)
            stateSeenWhileSwitching = session.state
            try persist()
            publish()
        }

        await session.activateCachedSession(user)

        #expect(stateSeenWhileSwitching == .unauthenticated)
        #expect(session.state == .authenticated(user: user))
    }

    @Test("P2-4: 切库已生效（同账号）时验证成功路径跳过第二次回调")
    @MainActor
    func verificationSkipsSecondSwitchForSameAccount() async {
        let session = Self.makeAuthSession()
        let user = Self.makeMockUser(id: 12345)
        var captured: [Int64?] = []
        session.onUserSessionChanged = { userID, persist, publish in
            captured.append(userID)
            try persist()
            publish()
        }

        // 模拟缓存激活后 DB 已在该账号上（AppDependencies 注入 currentUserId）
        session.activeDatabaseUserID = { user.id }
        await session.activateCachedSession(user)

        #expect(captured.isEmpty)
        #expect(session.activeDatabaseUserID?() == user.id)
    }

    @Test("P2-4: 未注入 / 切库失败 / 换号时验证成功路径照常触发回调")
    @MainActor
    func verificationStillSwitchesWhenDatabaseNotOnAccount() async {
        let session = Self.makeAuthSession()
        let user = Self.makeMockUser(id: 12345)
        var captured: [Int64?] = []
        session.onUserSessionChanged = { userID, persist, publish in
            captured.append(userID)
            try persist()
            publish()
        }

        // 未注入（测试夹具/旧装配方）→ 保持原有无条件切换
        await session.activateCachedSession(user)
        #expect(captured == [user.id])

        // 首次切库失败：currentUserId 仍停留在匿名(nil) → 照常重试完整回调
        session.activeDatabaseUserID = { nil }
        captured.removeAll()
        await session.activateCachedSession(user)
        #expect(captured == [user.id])

        // 验证返回不同账号（换号边界）→ 必须切换
        session.activeDatabaseUserID = { 999 }
        captured.removeAll()
        await session.activateCachedSession(user)
        #expect(captured == [user.id])
    }

    @Test("AuthSession.signOut → onUserSessionChanged(nil) 被触发")
    @MainActor
    func signOutFiresUserSessionChangedWithNil() async throws {
        let session = Self.makeAuthSession()
        // 直接构造 authenticated 状态，跳过完整 OAuth 流程
        session.state = .authenticated(user: Self.makeMockUser(id: 12345))

        var captured: [Int64?] = []
        session.onUserSessionChanged = { userId, persist, publish in
            captured.append(userId)
            try persist()
            publish()
        }

        await session.signOut()
        #expect(captured == [nil])
        #expect(session.state == .unauthenticated)
    }

    @Test("AuthSession.invalidateSession → onUserSessionChanged(nil) 被触发")
    @MainActor
    func invalidateSessionFiresUserSessionChangedWithNil() async throws {
        let session = Self.makeAuthSession()
        session.state = .authenticated(user: Self.makeMockUser(id: 12345))

        var captured: [Int64?] = []
        session.onUserSessionChanged = { userId, persist, publish in
            captured.append(userId)
            try persist()
            publish()
        }

        await session.invalidateSession()
        #expect(captured == [nil])
        #expect(session.state == .unauthenticated)
    }

    @Test("旧令牌迁移后可 A → B → A，A 的 Gist 补权和本地数据随账号保留")
    @MainActor
    func switchesSavedAccountsAndIgnoresPreviousUnauthorizedResponse() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: nil, basePathOverride: root)
        let keychain = InMemoryKeychain()
        try keychain.storeGithubToken("account-one")
        let session = Self.makeAccountSession(database: database, keychain: keychain) { token in
            Self.makeMockUser(id: token == "account-two" ? 2 : 1)
        }
        await session.restoreStoredSession()
        #expect(try keychain.loadGitHubAccounts().activeID == 1)
        let repo = Self.makeRepoRecord(id: 100, name: "first-account")
        try await database.writer.write { connection in
            var record = repo
            try record.save(connection)
        }
        let firstOverview = try await database.writer.read { try AccountOverviewCounts.fetch(in: $0) }
        #expect(firstOverview.starred == 1)
        let original = try #require(session.currentGistCredential())
        try session.replaceGistCredential(
            "account-one-updated", expected: original, identity: GistIdentity(id: 1, scopes: ["gist"])
        )

        session.requestAccountLogin()
        await session.signInWithPAT("account-two")
        #expect(database.currentUserId == 2)
        #expect(session.state.user?.id == 2)
        #expect(try await database.writer.read { try Repo.fetchCount($0) } == 0)
        #expect(try await database.writer.read { try AccountOverviewCounts.fetch(in: $0) } == AccountOverviewCounts(
            starred: 0, knowledgeRepositories: 0, notedRepositories: 0, customTags: 0
        ))
        await session.invalidateSession(requestToken: "account-one-updated")
        #expect(session.state.user?.id == 2)
        #expect(try keychain.loadGithubToken() == "account-two")

        await session.switchAccount(to: 1)
        #expect(database.currentUserId == 1)
        #expect(session.savedAccounts.map(\.id) == [1, 2])
        #expect(try keychain.loadGithubToken() == "account-one-updated")
        #expect(try await database.writer.read { try Repo.fetchCount($0) } == 1)
        #expect(try await database.writer.read { try AccountOverviewCounts.fetch(in: $0) } == firstOverview)
    }

    @Test("切库或加密持久化失败时，原账号和旧库仍然可用")
    @MainActor
    func failedAccountActivationPreservesPreviousSession() async throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: nil, basePathOverride: root)
        let keychain = InMemoryKeychain()
        let session = Self.makeAccountSession(database: database, keychain: keychain) { token in
            Self.makeMockUser(id: token == "account-two" ? 2 : 1)
        }
        await session.signInWithPAT("account-one")

        let secondFile = try DatabaseManager.databaseFileURL(userId: 2, basePathOverride: root)
        try FileManager.default.createDirectory(at: secondFile, withIntermediateDirectories: true)
        session.requestAccountLogin()
        await session.signInWithPAT("account-two")
        #expect(session.lastError != nil)
        #expect(database.currentUserId == 1)
        #expect(session.state.user?.id == 1)
        #expect(try keychain.loadGithubToken() == "account-one")

        try FileManager.default.removeItem(at: secondFile)
        keychain.rejectsGitHubAccountWrites = true
        await session.signInWithPAT("account-two")
        #expect(session.lastError != nil)
        #expect(database.currentUserId == 1)
        #expect(session.state.user?.id == 1)
        #expect(try keychain.loadGithubToken() == "account-one")
        #expect(session.savedAccounts.map(\.id) == [1])
    }

    @Test("候选令牌过期仅标记目标账号，续期只能绑定预期 GitHub 身份")
    @MainActor
    func expiredCredentialDoesNotChangeActiveAccount() async throws {
        let database = try InMemoryDatabaseManager()
        let keychain = InMemoryKeychain()
        var vault = GitHubAccountVault()
        vault.activate(Self.makeMockUser(id: 2), token: "expired")
        vault.activate(Self.makeMockUser(id: 1), token: "account-one")
        try keychain.saveGitHubAccounts(vault)
        let session = Self.makeAccountSession(database: database, keychain: keychain) { token in
            if token == "expired" { throw NetworkError.unauthorized }
            return Self.makeMockUser(id: token == "second-renewed" ? 2 : 1)
        }
        await session.restoreStoredSession()
        await session.switchAccount(to: 2)
        let expiredAccount = try #require(session.savedAccounts.first { $0.id == 2 })
        #expect(session.needsReauthorization(expiredAccount))
        #expect(session.state.user?.id == 1)

        session.requestAccountLogin(expectedID: 2)
        await session.signInWithPAT("wrong-account")
        #expect(session.lastError as? AccountSessionError == .differentAccount)
        #expect(try keychain.loadGithubToken() == "account-one")
        await session.signInWithPAT("second-renewed")
        #expect(session.state.user?.id == 2)
        #expect(!session.needsReauthorization(expiredAccount))
    }

    @Test("取消候选登录后丢弃迟到的身份校验结果")
    @MainActor
    func cancelledCandidateLeavesCurrentSessionUntouched() async throws {
        let database = try InMemoryDatabaseManager()
        let keychain = InMemoryKeychain()
        let started = AsyncStream<Void>.makeStream()
        let verification = AsyncStream<GitHubUserDTO>.makeStream()
        let session = Self.makeAccountSession(database: database, keychain: keychain) { token in
            if token == "account-one" { return Self.makeMockUser(id: 1) }
            started.continuation.yield()
            var iterator = verification.stream.makeAsyncIterator()
            guard let candidate = await iterator.next() else { throw CancellationError() }
            return candidate
        }
        await session.signInWithPAT("account-one")
        session.requestAccountLogin()
        let login = Task { await session.signInWithPAT("account-two") }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()
        session.cancelSignIn()
        verification.continuation.yield(Self.makeMockUser(id: 2))
        verification.continuation.finish()
        await login.value
        #expect(database.currentUserId == 1)
        #expect(session.state.user?.id == 1)
        #expect(try keychain.loadGithubToken() == "account-one")
    }

    // MARK: - Helpers

    @MainActor
    private static func makeAuthSession() -> AuthSession {
        AuthSession(
            oauthService: MockGithubOAuthService(simulatedDelay: 0),
            apiClient: MockGitHubAPIClient(),
            keychain: InMemoryKeychain()
        )
    }

    @MainActor
    private static func makeAccountSession(
        database: any DatabaseManaging,
        keychain: InMemoryKeychain,
        verify: @escaping @MainActor (String) async throws -> GitHubUserDTO
    ) -> AuthSession {
        let session = AuthSession(
            oauthService: MockGithubOAuthService(simulatedDelay: 0),
            apiClient: MockGitHubAPIClient(),
            keychain: keychain,
            distributionGate: DistributionGate(channel: .direct),
            verifyCredential: verify
        )
        session.activeDatabaseUserID = { database.currentUserId }
        session.onUserSessionChanged = { userID, persist, publish in
            try database.activateUserDatabase(userId: userID, beforeActivation: persist)
            publish()
        }
        return session
    }

    private static func makeMockUser(id: Int64) -> GitHubUserDTO {
        GitHubUserDTO(
            id: id,
            login: "user\(id)",
            name: nil,
            avatarUrl: nil,
            publicRepos: nil,
            followers: nil,
            following: nil,
            bio: nil,
            company: nil,
            location: nil,
            email: nil,
            blog: nil,
            twitterUsername: nil,
            htmlUrl: nil
        )
    }

    private static func makeRepoRecord(id: Int64, name: String) -> Repo {
        Repo(
            id: id,
            owner: "owner",
            name: name,
            fullName: "owner/\(name)",
            description: nil,
            language: "Swift",
            starsCount: 0,
            forksCount: 0,
            watchersCount: 0,
            topics: nil,
            license: nil,
            homepage: nil,
            htmlUrl: "https://github.com/owner/\(name)",
            cloneUrl: nil,
            sshUrl: nil,
            isPrivate: false,
            isFork: false,
            isArchived: false,
            isStarred: true,
            pushedAt: nil,
            createdAt: nil,
            updatedAt: nil,
            starredAt: nil,
            cachedAt: nil
        )
    }

    private static func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarcatDBTest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
