//
// 本机关注、每页原帖合并，以及 CLI/MCP 付费读取前的显式确认。
//

import Foundation
import GRDB
import MCP
import Testing
@testable import Starcat

@MainActor @Suite
struct XProjectsFollowingTests {
    @Test func normalizesProfileURLsAndExtractsOnlyGitHubRepoLinks() {
        #expect(XProjectsContract.followingHandle(" @GeekBB \n") == "geekbb")
        #expect(XProjectsContract.followingHandle("https://www.twitter.com/GeekBB/?lang=en") == "geekbb")
        #expect(XProjectsContract.followingHandle("https://x.com/geekbb/status/123") == nil)
        #expect(XProjectsContract.followingHandle("https://x.com.example/geekbb") == nil)
        #expect(XProjectsContract.followingHandle("@é") == nil)
        #expect(XProjectsAccount.acceptedProfileImageURL(
            "https://pbs.twimg.com/profile_images/9/face_normal.jpg"
        ) == "https://pbs.twimg.com/profile_images/9/face_bigger.jpg")
        #expect(XProjectsAccount.acceptedProfileImageURL(
            "https://abs.twimg.com/sticky/default_profile_images/default_profile_normal.png"
        ) == "https://abs.twimg.com/sticky/default_profile_images/default_profile_bigger.png")
        #expect(XProjectsAccount.acceptedProfileImageURL("https://abs.twimg.com/other/a.png") == nil)
        #expect(XProjectsAccount.acceptedProfileImageURL("https://evil.example/a.jpg") == nil)
        #expect(XProjectsAccount.acceptedProfileImageURL("http://pbs.twimg.com/profile_images/9/face_normal.jpg") == nil)
        let post = XProjectsPost(id: "42", publishedAt: Date(), text: ["See https://github.com/maker/bytext."],
                                 expandedURLs: ["https://github.com/maker/long/blob/main/README.md",
                                                "https://github.com/maker/short/releases/latest",
                                                "https://github.com.evil.example/maker/no",
                                                "https://example.com/https://github.com/maker/no"])
        #expect(post.links.map(\.lookupKey) == ["maker/long", "maker/short", "maker/bytext"])
        #expect(post.links.map(\.kind) == [.readme, .release, .repository])
    }

    @Test func profileImageIsStoredForAnAccountWithoutRepositories() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let repository = XProjectsRepository(
            following: { _, _, _ in throw XProjectsFollowingError.unavailable }, file: test.file
        )
        try await repository.saveProfileImage(
            handle: "@Quiet", url: "https://pbs.twimg.com/profile_images/9/face_normal.jpg"
        )
        try await repository.saveProfileImage(handle: "quiet", url: "https://evil.example/a.jpg")
        #expect(await repository.profileImages() == ["quiet": "https://pbs.twimg.com/profile_images/9/face_bigger.jpg"])

        let store = test.makeStore()
        await store.restore()
        #expect(store.profileImageURL(for: "quiet") == "https://pbs.twimg.com/profile_images/9/face_bigger.jpg")
        #expect(store.summary == nil)
    }

    @Test func localActionsAndPublicPreviewsSpendNoXCredits() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let store = test.makeStore()
        let tools = StarcatMCPXProjectsOperations(store: store)
        let tasks = StarcatMCPTaskStore()
        await store.restore()
        let primary: [String: Value] = ["action": .string("add"), "account": .string("@northcode")]
        let preview = try await tools.call("update_x_projects_following", arguments: primary, tasks: tasks)
        #expect(preview.objectValue?["applied"] == .bool(false))
        #expect(store.followingHandles.isEmpty)
        let applied = try await tools.call("update_x_projects_following",
            arguments: primary.merging(["dry_run": .bool(false)]) { _, value in value }, tasks: tasks)
        #expect(applied.objectValue?["network_used"] == .bool(false))
        #expect(store.followingHandles == ["northcode"])
        #expect(store.summary == nil)
        let refreshPreview = try await tools.call("refresh_x_projects_catalog", arguments: [:], tasks: tasks)
        #expect(refreshPreview.objectValue?["requires_allow_x_api"] == .bool(true))
        #expect(refreshPreview.objectValue?["x_api_quota"] == .string("starcat"))
        await #expect(throws: StarcatMCPError.self) {
            try await tools.call("refresh_x_projects_catalog", arguments: ["dry_run": .bool(false)], tasks: tasks)
        }
        await #expect(throws: StarcatMCPError.self) {
            try await tools.call("update_x_projects_following",
                arguments: ["dry_run": .bool(false), "action": .string("refresh"), "account": .string("northcode")], tasks: tasks)
        }
        let status = try await tools.call("list_x_projects_following", arguments: [:], tasks: tasks)
        #expect(status.objectValue?["authorization_status"] == .string("enabled"))
        #expect(status.objectValue?["network_used"] == .bool(false))
        #expect(await test.source.calls.isEmpty)

        let queued = try await tools.call("refresh_x_projects_catalog",
            arguments: ["dry_run": .bool(false), "allow_x_api": .bool(true)], tasks: tasks)
        let id = try #require(queued.objectValue?["task_id"]?.stringValue)
        let finished = try await waitForResult(tasks, id: id)
        #expect(finished.objectValue?["result"]?.objectValue?["applied"] == .bool(true))
        #expect(await test.source.calls.map(\.handle) == ["northcode"])

        store.setFollowingReadingEnabled(false)
        await #expect(throws: XProjectsFollowingError.paused) { try await store.changeFollowing(.refresh, input: "northcode") }
        #expect(await test.source.calls.count == 1)
        #expect(try await store.repository.cachedSources(repoID: 101).1?.count == 1)
        try await store.changeFollowing(.remove, input: "northcode")
        #expect(try await store.repository.cachedSources(repoID: 101).1 == nil)
        #expect(await test.source.calls.count == 1)
    }

    @Test func sameRepositoryRetainsAllAuthorsAndHistoryAcrossFailureAndReopen() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let store = test.makeStore()
        try await store.changeFollowing(.add, input: "northcode")
        try await store.changeFollowing(.add, input: "riverbuild")

        await test.source.setFailure(.unavailable, for: "riverbuild")
        let partial = try await store.refresh(force: true)
        #expect(store.followingFailures["riverbuild"] == .unavailable)
        #expect(partial.timelines["northcode"]?.historyCursor == "history")
        #expect(try await store.repository.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["northcode"])

        await test.source.setFailure(nil, for: "riverbuild")
        try await store.changeFollowing(.refresh, input: "riverbuild")
        let ready = try #require(store.summary)
        #expect(ready.metadata.total == 1)
        #expect(try await store.repository.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["riverbuild", "northcode"])

        let reopened = test.makeStore()
        await reopened.restore()
        #expect(reopened.followingHandles == store.followingHandles)
        #expect(reopened.summary == ready)
        let retryAt = Date(timeIntervalSince1970: 4_000)
        await test.source.setFailure(.rateLimited(retryAt: retryAt), for: "northcode")
        let failed = try await reopened.changeFollowing(.older, input: "northcode")
        #expect(failed.summary == ready)
        #expect(failed.failures["northcode"]?.retryAt == retryAt)

        await test.source.setFailure(nil, for: "northcode")
        try await reopened.changeFollowing(.older, input: "northcode")
        #expect(reopened.summary?.timelines["northcode"]?.historyCursor == nil)
        #expect(try await reopened.repository.cachedSources(repoID: 101).1?.count == 3)
        let attempts = await test.source.calls.filter { $0.direction == .older }
        #expect(attempts.map(\.progress?.historyCursor) == ["history", "history"])
        await #expect(throws: XProjectsFollowingError.noOlderPosts) {
            try await reopened.changeFollowing(.older, input: "northcode")
        }
        #expect(await test.source.calls.filter { $0.direction == .older }.count == 2)

        await test.source.setFailure(.protected, for: "northcode")
        try await reopened.changeFollowing(.refresh, input: "northcode")
        #expect(reopened.followingHandles.contains("northcode"))
        #expect(reopened.summary?.timelines["northcode"] == nil)
        #expect(try await reopened.repository.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["riverbuild"])
    }

    @Test func publicRefreshWorksWithoutClientIDAndLeavesOfficialHistoryIntact() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let publicSource = FollowingTimelineFixture(fixture: test.fixture)
        let reader: XProjectsRepository.CollectPage = { handle, progress, direction in
            let page = try await publicSource.collect(handle, progress: progress, direction: direction)
            return XProjectsCollectedPage(contents: page.contents,
                progress: progress ?? XProjectsTimelineProgress(accountID: page.progress.accountID),
                postIDs: page.postIDs)
        }
        let unconfigured = XProjectsAuthorization(keychain: InMemoryKeychain(), defaults: test.defaults)
        let store = test.makeStore(publicProfile: reader, authorization: unconfigured)
        try await store.changeFollowing(.add, input: "https://x.com/northcode")
        #expect(unconfigured.clientID.isEmpty)
        #expect(await publicSource.calls.isEmpty)
        let tools = StarcatMCPXProjectsOperations(store: store)
        let preview = try await tools.call("refresh_x_projects_catalog", arguments: [:], tasks: StarcatMCPTaskStore())
        #expect(preview.objectValue?["x_read_source"] == .string("public_profile"))
        #expect(preview.objectValue?["x_api_quota"] == .null)
        #expect(preview.objectValue?["requires_allow_x_api"] == .bool(true))

        let publicSummary = try await store.refresh(force: true)
        #expect(publicSummary.metadata.total == 1)
        #expect(publicSummary.timelines["northcode"]?.didReadFirstPage == false)
        #expect(await test.source.calls.isEmpty)
        await #expect(throws: XProjectsFollowingError.noOlderPosts) {
            try await store.changeFollowing(.older, input: "northcode")
        }

        let connected = test.makeStore(publicProfile: reader)
        await connected.restore()
        let officialSummary = try await connected.refresh(force: true)
        #expect(officialSummary.timelines["northcode"]?.historyCursor == "history")
        #expect(await publicSource.calls.count == 1)
        connected.setFollowingReadingEnabled(false)
        let paused = try await connected.refresh(force: true)
        #expect(paused.timelines == officialSummary.timelines)
        #expect(await publicSource.calls.count == 2)

        await publicSource.setFailure(.unavailable, for: "northcode")
        let failed = try await connected.changeFollowing(.refresh, input: "northcode")
        #expect(failed.summary == paused)
        #expect(failed.failures["northcode"] == .unavailable)
        connected.setFollowingReadingEnabled(true)
        try await connected.changeFollowing(.older, input: "northcode")
        #expect(await test.source.calls.map(\.direction) == [.latest, .older])
        #expect(try await connected.repository.cachedSources(repoID: 101).1?.count == 2)
    }

    @Test func latestOnlyAdvancesHighWaterAfterEntireInterval() {
        var progress = XProjectsTimelineProgress(accountID: "42")
        progress.advance(.latest, postIDs: ["100", "99"], nextToken: "history", foundProjects: true)
        progress.advance(.latest, postIDs: ["120", "119"], nextToken: "latest", foundProjects: false)
        #expect(progress.latestID == "100")
        #expect(progress.pendingNewestID == "120")
        progress.advance(.older, postIDs: ["98"], nextToken: nil, foundProjects: true)
        #expect(progress.latestCursor == "latest")
        progress.advance(.latest, postIDs: ["110"], nextToken: nil, foundProjects: false)
        #expect(progress.latestID == "120")
        #expect(progress.latestCursor == nil && progress.pendingNewestID == nil && progress.historyCursor == nil)

        var emptyFirst = XProjectsTimelineProgress(accountID: "42")
        emptyFirst.advance(.latest, postIDs: [], nextToken: "initial-history", foundProjects: false)
        emptyFirst.advance(.older, postIDs: [], nextToken: "after-empty", foundProjects: false)
        emptyFirst.advance(.latest, postIDs: ["90"], nextToken: nil, foundProjects: false)
        #expect(emptyFirst.latestID == "90")
        #expect(emptyFirst.historyCursor == "after-empty")
    }

    @Test func pausingCancelsInflightReadAndPreservesFollowing() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let store = test.makeStore()
        try await store.changeFollowing(.add, input: "northcode")
        try await store.changeFollowing(.add, input: "riverbuild")
        await test.source.delayNextRead()
        let task = Task { try await store.refresh(force: true) }
        for _ in 0..<100 {
            if await !test.source.calls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await test.source.calls.count == 1)
        store.setFollowingReadingEnabled(false)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(store.authorization?.status == .paused)
        #expect(store.followingHandles == ["northcode", "riverbuild"])
        #expect(store.summary == nil && !store.refreshing && !store.followingBusy)
        #expect(await test.source.calls.count == 1)
    }

    @Test func oldCachedSourcesSurviveMigrationWithoutAuthorization() async throws {
        let test = try FollowingSetup()
        defer { test.cleanup() }
        let contents = await test.source.contentsFor("northcode")
        let catalog = XProjectsCatalog(revision: 1, generatedAt: "2026-11-28T01:00:00Z", complete: true, total: 1,
            accounts: contents.accounts, repositories: contents.repositories, evidenceIndex: contents.sources.map(\.evidence))
        try XProjectsSQLiteCache(file: test.file).replace(catalog, providerID: "x-projects-following", etag: nil,
            checkedAt: Date(), localSources: contents.sources)
        try await DatabaseQueue(path: test.file.path).write { db in
            try db.execute(sql: "DROP TABLE timelines")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v2-x-projects-timelines'")
        }
        let store = test.makeStore()
        store.setFollowingReadingEnabled(false)
        await store.restore()
        #expect(store.summary?.metadata.total == 1)
        #expect(store.summary?.timelines.isEmpty == true)
        #expect(try await store.repository.cachedSources(repoID: 101).1 == contents.sources)
        #expect(await test.source.calls.isEmpty)
    }

    private func waitForResult(_ tasks: StarcatMCPTaskStore, id: String) async throws -> Value {
        for _ in 0..<100 where tasks.isActive(id: id) { try await Task.sleep(for: .milliseconds(5)) }
        return try tasks.result(id: id)
    }
}

/// Isolates each worktree test from the real account database, X credentials, and paid endpoints.
@MainActor
private struct FollowingSetup {
    let fixture: XProjectsFixtures
    let source: FollowingTimelineFixture
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-test-\(UUID())/following.sqlite")
    let domain = "starcat-x-test-\(UUID())"
    let defaults: UserDefaults
    let authorization: XProjectsAuthorization

    init() throws {
        fixture = try XProjectsFixtures()
        source = FollowingTimelineFixture(fixture: fixture)
        defaults = try #require(UserDefaults(suiteName: domain))
        let api = XProjectsOfficialAPI(transport: { _ in throw URLError(.badServerResponse) })
        let keychain = InMemoryKeychain()
        let credential = XProjectsOAuthCredential(clientID: "test-client", accessToken: "fixture-access",
            refreshToken: "fixture-refresh", expiresAt: Date().addingTimeInterval(3600))
        try keychain.storeXProjectsCredential(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self))
        authorization = XProjectsAuthorization(api: api, keychain: keychain, defaults: defaults)
        authorization.restore()
        authorization.setReadingEnabled(true)
    }

    func makeStore(publicProfile: XProjectsRepository.CollectPage? = nil,
                   authorization override: XProjectsAuthorization? = nil) -> XProjectsStore {
        let timeline = source
        return XProjectsStore(repository: XProjectsRepository(api: XProjectsFixtureAPI(fixture: fixture)),
            following: XProjectsRepository(following: timeline.collect, publicProfile: publicProfile, file: file),
            authorization: override ?? authorization, defaults: defaults)
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }
}

/// Two accounts share one GitHub repo and can fail independently. History returns a distinct post.
private actor FollowingTimelineFixture {
    struct Request: Sendable {
        let handle: String
        let progress: XProjectsTimelineProgress?
        let direction: XProjectsTimelineDirection
    }

    let fixture: XProjectsFixtures
    private(set) var calls: [Request] = []
    private var failures: [String: XProjectsFollowingError] = [:]
    private var delayed = false

    init(fixture: XProjectsFixtures) { self.fixture = fixture }
    func setFailure(_ error: XProjectsFollowingError?, for handle: String) { failures[handle] = error }
    func delayNextRead() { delayed = true }

    func collect(_ handle: String, progress: XProjectsTimelineProgress?, direction: XProjectsTimelineDirection) async throws -> XProjectsCollectedPage {
        calls.append(Request(handle: handle, progress: progress, direction: direction))
        if delayed {
            delayed = false
            try await Task.sleep(for: .seconds(3))
        }
        if let failure = failures[handle] { throw failure }
        var contents = contentsFor(handle)
        if direction == .older, let source = contents.sources.first {
            contents.sources = [XProjectsSource(repoID: source.repoID, postID: "10", authorID: source.authorID,
                authorHandle: source.authorHandle, publishedAt: "2024-01-01T00:00:00Z",
                url: "https://x.com/\(source.authorHandle)/status/10", linkKind: .repository, verifiedAt: source.verifiedAt)]
        }
        let account = try #require(contents.accounts.first)
        var next = progress ?? XProjectsTimelineProgress(accountID: account.id)
        let posts = contents.sources.map(\.postID)
        next.advance(direction, postIDs: posts, nextToken: progress?.didReadFirstPage == true ? nil : "history",
                     foundProjects: !posts.isEmpty)
        return XProjectsCollectedPage(contents: contents, progress: next, postIDs: Set(posts))
    }

    func contentsFor(_ handle: String) -> XProjectsPersonalContents {
        XProjectsPersonalContents(
            accounts: fixture.catalog.accounts.filter { $0.handle == handle },
            repositories: fixture.catalog.repositories.filter { $0.repoID == 101 },
            sources: Array(fixture.sources.sources.filter { $0.authorHandle == handle }.prefix(1))
        )
    }
}
