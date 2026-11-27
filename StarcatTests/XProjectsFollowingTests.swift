//
// 个人关注测试覆盖公开主页契约、本机持久化，以及 UI 和公共工具共用的写入路径。
//

import Foundation
import MCP
import Testing
@testable import Starcat

@MainActor @Suite
struct XProjectsFollowingTests {
    @Test func normalizesHandlesAndRejectsPostOrForeignLinks() {
        #expect(XProjectsContract.followingHandle(" @GeekBB \n") == "geekbb")
        #expect(XProjectsContract.followingHandle("https://www.twitter.com/GeekBB/?lang=en") == "geekbb")
        #expect(XProjectsContract.followingHandle("https://x.com/geekbb/status/123") == nil)
        #expect(XProjectsContract.followingHandle("https://x.com.example/geekbb") == nil)
        #expect(XProjectsContract.followingHandle("https://other@example.com/geekbb") == nil)
        #expect(XProjectsContract.followingHandle("@é") == nil)
    }

    @Test func parsesOriginalAndLongPostsWithoutImportingQuotedRepositories() throws {
        let profile = try XProjectsPublicProfile.parse(try html(), handle: "coder")
        #expect(profile.account == XProjectsAccount(id: "42", handle: "Coder"))
        let post = try #require(profile.posts.first)
        #expect(profile.posts.count == 1)
        #expect(post.id == "2126321838976532718")
        #expect(post.publishedAt == Date(timeIntervalSince1970: 1_778_340_000))
        #expect(post.links.map(\.lookupKey) == ["maker/long", "maker/short", "maker/bytext"])
        #expect(post.links.map(\.kind) == [.readme, .release, .repository])
    }

    @Test func distinguishesEmptyProtectedAndUnknownPage() throws {
        #expect(try XProjectsPublicProfile.parse(html(includePosts: false), handle: "coder").posts.isEmpty)
        #expect(throws: XProjectsFollowingError.protected) {
            try XProjectsPublicProfile.parse(html(protected: true), handle: "coder")
        }
        #expect(throws: XProjectsFollowingError.unavailable) {
            try XProjectsPublicProfile.parse(Data("<html>Sign in</html>".utf8), handle: "coder")
        }
        #expect(throws: XProjectsFollowingError.unavailable) {
            try XProjectsPublicProfile.parse(html(brokenEntry: true), handle: "coder")
        }
    }

    @Test func addFailureRetryRemovalAndReopenShareTheLocalCatalog() async throws {
        let fixture = try XProjectsFixtures()
        let source = FollowingProfileFixture(fixture: fixture)
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let domain = "starcat-x-following-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let remote = XProjectsFixtureAPI(fixture: fixture)
        let discovery = XProjectsRepository(api: remote, file: file.deletingLastPathComponent().appendingPathComponent("service.sqlite"))
        let following = XProjectsRepository(following: { handle in try await source.collect(handle) }, file: file)
        let store = XProjectsStore(repository: discovery, following: following, defaults: defaults)
        let operations = StarcatMCPXProjectsOperations(store: store)
        #expect(store.mode == .following)
        await store.restore()
        #expect(store.restored && store.summary == nil)
        #expect(await remote.catalogCalls == 0)

        let primary: [String: Value] = ["action": .string("add"), "account": .string("@northcode")]
        let preview = try await operations.call("update_x_projects_following", arguments: primary)
        #expect(preview.objectValue?["applied"] == .bool(false))
        #expect(store.followingHandles.isEmpty)
        #expect(await source.calls.isEmpty)

        let applied = try await operations.call("update_x_projects_following", arguments: primary.merging(["dry_run": .bool(false)]) { _, latest in latest })
        #expect(applied.objectValue?["applied"] == .bool(true))
        #expect(store.followingHandles == ["northcode"])
        await #expect(throws: XProjectsFollowingError.duplicate) { try await store.changeFollowing(.add, input: "NORTHCODE") }

        await source.setFailure(.unavailable, for: "riverbuild")
        let failedAdd = try await store.changeFollowing(.add, input: "https://x.com/riverbuild")
        #expect(failedAdd.failures["riverbuild"] == .unavailable)
        #expect(store.followingHandles == ["northcode", "riverbuild"])
        #expect(try await following.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["northcode"])

        await source.setFailure(nil, for: "riverbuild")
        try await store.changeFollowing(.refresh, input: "riverbuild")
        let cached = try #require(try await following.summary())
        #expect(cached.metadata.total == 1)
        #expect(try await following.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["riverbuild", "northcode"])
        let reopenedRepository = XProjectsRepository(following: { handle in try await source.collect(handle) }, file: file)
        let reopened = XProjectsStore(repository: discovery, following: reopenedRepository, defaults: defaults)
        await reopened.restore()
        #expect(reopened.followingHandles == store.followingHandles)
        #expect(reopened.summary == cached)
        #expect(try await reopened.repository.sources(repoID: 101, key: cached.metadata.key).count == 2)
        #expect(await source.calls == ["northcode", "riverbuild", "riverbuild"])

        await source.setFailure(.rateLimited, for: "riverbuild")
        let retry = try await reopened.changeFollowing(.refresh, input: "riverbuild")
        #expect(retry.summary == cached && retry.failures["riverbuild"] == .rateLimited)
        try await reopened.changeFollowing(.remove, input: "northcode")
        #expect(try await reopened.repository.cachedSources(repoID: 101).1?.map(\.authorHandle) == ["riverbuild"])
        await source.setFailure(.protected, for: "riverbuild")
        try await reopened.changeFollowing(.refresh, input: "riverbuild")
        #expect(reopened.summary?.metadata.total == 0)
        try await reopened.changeFollowing(.remove, input: "riverbuild")
        #expect(reopened.followingHandles.isEmpty)
        #expect(await source.calls == ["northcode", "riverbuild", "riverbuild", "riverbuild", "riverbuild"])

        reopened.changeMode(.discovery)
        #expect(try await reopened.refresh(force: false).metadata.total == 3)
        reopened.changeMode(.following)
        await reopened.restore()
        #expect(reopened.summary?.metadata.total == 0)
    }

    /// Opt-in on a connected Mac. This exercise uses the same collector and write path as clicking Add Account.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["STARCAT_X_LIVE_HANDLE"] != nil))
    func livePublicProfileThroughStore() async throws {
        let handle = try #require(ProcessInfo.processInfo.environment["STARCAT_X_LIVE_HANDLE"])
        let fixture = try XProjectsFixtures()
        let file = temporaryCache()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let domain = "starcat-x-live-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let collector = XProjectsPublicCollector(github: GitHubAPIClient())
        let local = XProjectsRepository(following: collector.collect, file: file)
        let store = XProjectsStore(repository: XProjectsRepository(api: XProjectsFixtureAPI(fixture: fixture)),
                                   following: local, defaults: defaults)
        let update = try await store.changeFollowing(.add, input: handle)
        #expect(update.failures.isEmpty)
        let summary = try #require(update.summary)
        let page = try #require(try await local.page(query: XProjectsQuery()))
        #expect(!page.rows.isEmpty && page.rows.count <= ListPaginationPolicy.repoCardPageSize)
        let first = try #require(page.rows.first)
        let sources = try await local.sources(repoID: first.id, key: summary.metadata.key)
        let original = try #require(sources.first?.safeURL)
        print("Public X profile \(handle): \(page.metadata.total) repositories, \(first.repository.fullName) from \(original)")
    }

    private func temporaryCache() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-followed-\(UUID())/following.sqlite")
    }

    private func html(includePosts: Bool = true, protected: Bool = false, brokenEntry: Bool = false) throws -> Data {
        let profile: [String: Any] = ["rest_id": "42", "core": ["screen_name": "Coder"], "privacy": ["protected": protected]]
        let post: [String: Any] = [
            "__typename": "Tweet", "rest_id": "2126321838976532718",
            "core": ["user_results": ["result": ["rest_id": "42"]]],
            "details": ["full_text": "See https://github.com/maker/bytext.", "created_at_ms": 1_778_340_000_000],
            "note_tweet": ["note_tweet_results": ["result": [
                "text": "A longer post",
                "entity_set": ["urls": [["expanded_url": "https://github.com/maker/long/blob/main/README.md"]]]
            ]]],
            "url_entities": [["expanded_url": "https://github.com/maker/short/releases/latest"]],
            "quoted_tweet_results": ["result": ["url_entities": [["expanded_url": "https://github.com/other/quoted"]]]]
        ]
        let item: [String: Any] = brokenEntry ? [:] : ["tweet_results": ["result": post]]
        let entry: [String: Any] = ["entry_id": "tweet-2126321838976532718", "content": ["content": item]]
        let instruction: [String: Any] = ["__typename": "TimelineAddEntries", "entries": includePosts ? [entry, entry] : []]
        let timeline = ["profile_user_originals_timeline": ["timeline": ["instructions": [instruction]]]]
        let scripts: [String] = try [profile, timeline].map { result in
            let payload = ["data": ["user_result_by_screen_name": ["result": result]]]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            let quoted = String(decoding: try JSONEncoder().encode(json), as: UTF8.self)
            return "<script>value:\(quoted)</script>"
        }
        return Data(scripts.joined().utf8)
    }
}

/// The profile stub keeps one shared repository in both authors' feeds, with independently failing refreshes.
private actor FollowingProfileFixture {
    let fixture: XProjectsFixtures
    private(set) var calls: [String] = []
    private var failures: [String: XProjectsFollowingError] = [:]

    init(fixture: XProjectsFixtures) { self.fixture = fixture }

    func setFailure(_ error: XProjectsFollowingError?, for handle: String) { failures[handle] = error }

    func collect(_ handle: String) throws -> XProjectsPersonalContents {
        calls.append(handle)
        if let failure = failures[handle] { throw failure }
        let accounts = fixture.catalog.accounts.filter { $0.handle == handle }
        let repositories = fixture.catalog.repositories.filter { $0.repoID == 101 }
        let sources = fixture.sources.sources.filter { $0.authorHandle == handle }
        return XProjectsPersonalContents(accounts: accounts, repositories: repositories, sources: sources)
    }
}
