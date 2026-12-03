//
// X01–X13 list tests exercise real SQLite filtering and controlled late responses.
//

import Foundation
import Testing
@testable import Starcat

@MainActor @Suite
struct XProjectsListTests {
    @Test func largeCatalogKeepsSelectionAndRestoresTheAccountWindow() async throws {
        let fixture = try XProjectsFixtures()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-list-\(UUID())/cache.sqlite")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let repoCount = 2_000
        let repos = (1...repoCount).map { number -> DiscoveryRepoDTO in
            let fullName = "fixture/r\(number)"
            let body = fixture.catalog.repositories[0]
            return DiscoveryRepoDTO(repoID: Int64(number), fullName: fullName, owner: "fixture", name: "r\(number)",
                                    description: nil, homepage: nil, language: "Swift", stars: number, forks: 0, watchers: 0,
                                    subscribers: 0, openIssues: 0, ownerAvatar: nil, defaultBranch: "main", licenseSpdx: nil,
                                    topics: [], platforms: [], pushedAt: nil, updatedAt: nil, createdAt: nil,
                                    isArchived: false, isFork: false, latestReleaseTag: nil, latestReleaseAt: nil, latestReleaseURL: nil,
                                    releaseDownloadCount: 0, rank: nil, score: nil, reasons: body.reasons, signals: body.signals)
        }
        let stamp = fixture.catalog.generatedAt
        let evidence = repos.flatMap { repo in
            [1, 2].map { suffix in
                XProjectsEvidence(repoID: repo.repoID, postID: "\(repo.repoID)\(suffix)", authorID: "801", publishedAt: stamp)
            }
        }
        let catalog = XProjectsCatalog(revision: 1, generatedAt: stamp, complete: true, total: repoCount,
                                       accounts: [XProjectsAccount(
                                        id: "801", handle: "northcode",
                                        profileImageURL: "https://pbs.twimg.com/profile_images/9/face_normal.jpg"
                                       )], repositories: repos,
                                       evidenceIndex: evidence)
        let database = try XProjectsSQLiteCache(file: file)
        try database.replace(catalog, providerID: "fixture", etag: "v1", checkedAt: .now)
        #expect(try database.summary(providerID: "fixture")?.accounts.first?.profileImageURL
            == "https://pbs.twimg.com/profile_images/9/face_bigger.jpg")
        #expect(try database.personalContents(providerID: "fixture").accounts.first?.profileImageURL
            == "https://pbs.twimg.com/profile_images/9/face_bigger.jpg")
        let api = XProjectsFixtureAPI(fixture: fixture)
        let repo = XProjectsRepository(api: api, file: file)
        let request = XProjectsListRequest(key: XProjectsCatalogKey(providerID: "fixture", revision: 1), query: XProjectsQuery())
        let model = XProjectsListModel()
        let positions = RepoCardScrollPositions()
        func show(_ requested: XProjectsListRequest) async {
            model.query = requested.query
            let limit = positions.visibleLimit(for: requested.presentationQuery, scope: 0)
            await model.update(requested, visibleLimit: limit, openFirst: true) { limit, selectedID in
                try await repo.page(key: requested.key, query: requested.query, limit: limit, repoID: selectedID)
            }
        }
        let start = ContinuousClock.now
        await show(request)
        let elapsed = start.duration(to: .now)
        print("X projects first page: \(repoCount) repos, \(evidence.count) evidence rows, \(model.rows.count) repository DTOs, \(elapsed)")
        #expect(model.rows.map(\.id) == (1...20).map(Int64.init))
        #expect(model.matchedTotal == repoCount)
        #expect(model.rows.first?.postID == "12")
        #expect(model.rows.first?.sourceCount == 2)
        #expect(model.selected?.id == 1)
        #expect(model.nextOffset == 20)
        model.select(try #require(model.rows.last))
        await model.append(request) { try await repo.page(key: request.key, query: request.query, offset: $0) }
        #expect(model.rows.map(\.id) == (1...40).map(Int64.init))
        #expect(model.selected?.id == 20)
        await model.append(request) { try await repo.page(key: request.key, query: request.query, offset: $0) }
        model.select(try #require(model.rows.last))
        positions.rememberWindow(model.rows.count, for: "0:\(request.presentationQuery)")
        let account = XProjectsListRequest(key: request.key, query: XProjectsQuery(authorIDs: ["801"]))
        await show(account)
        #expect(model.rows.count == 20)
        await show(request)
        #expect(model.rows.map(\.id) == (1...60).map(Int64.init))
        #expect(model.nextOffset == 60)
        #expect(model.selected?.id == 60)
        let refreshed = XProjectsListRequest(key: .init(providerID: "fixture", revision: 2), query: request.query)
        #expect(refreshed.presentationQuery == request.presentationQuery)
        #expect(await api.catalogCalls == 0)
    }

    @Test func historyWindowFiltersEvidenceBeforeChoosingRepresentativeAndCounting() async throws {
        let fixture = try XProjectsFixtures()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-history-\(UUID())/cache.sqlite")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let source = fixture.catalog
        let item = try #require(source.repositories.first)
        let author = try #require(source.accounts.first)
        let evidence = [("2025-03-14T23:59:59Z", "901"), ("2025-03-15T00:00:00Z", "902"),
                        ("2026-03-16T00:00:00Z", "903")].map {
            XProjectsEvidence(repoID: item.repoID, postID: $0.1, authorID: author.id, publishedAt: $0.0)
        }
        let catalog = XProjectsCatalog(revision: 1, generatedAt: source.generatedAt, complete: true, total: 1,
                                       accounts: [author], repositories: [item], evidenceIndex: evidence)
        let cache = try XProjectsSQLiteCache(file: file)
        try cache.replace(catalog, providerID: "fixture", etag: "v1", checkedAt: .now)
        let key = XProjectsCatalogKey(providerID: "fixture", revision: 1)
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-15T12:00:00Z"))
        let rolling = try #require(ExploreHistoryWindow(range: .pastYear, now: now, timeZone: zone))
        let year = try #require(ExploreHistoryWindow(range: .currentYear, now: now, timeZone: zone))
        let counts = try #require(try cache.historyCounts(key: key, window: rolling))
        #expect(counts.total == 1)
        #expect(counts.byAuthor[author.id] == 1)
        let windowed = try #require(try cache.page(key: key, providerID: "fixture",
            query: .init(authorIDs: [author.id], search: item.fullName, historyWindow: rolling), limit: 20, offset: 0, repoID: nil))
        #expect(windowed.matchedTotal == 1)
        #expect(windowed.rows.map(\.postID) == ["902"])
        #expect(try cache.historyCounts(key: key, window: year)?.total == 0)
        let full = try cache.page(key: key, providerID: "fixture", query: .init(), limit: 20, offset: 0, repoID: nil)
        #expect(full?.rows.map(\.postID) == ["903"])
    }

    @Test func sidebarAccountSelectsOneFollowedAccountAndKeepsLanguage() {
        let accounts = [
            XProjectsAccount(id: "801", handle: "northcode"),
            XProjectsAccount(id: "803", handle: "devstrand")
        ]
        let following = ["northcode", "devstrand", "newcomer"]
        let model = XProjectsListModel()
        model.query.languages = ["Swift"]

        model.selectSidebarAccount("Northcode", accounts: accounts)
        #expect(model.query.authorIDs == ["801"])
        #expect(model.query.pendingHandle == nil)
        #expect(model.query.languages == ["Swift"])
        #expect(model.sidebarScope(accounts: accounts, following: following) == .handle("northcode"))

        model.selectSidebarAccount("newcomer", accounts: accounts)
        #expect(model.query.authorIDs.isEmpty)
        #expect(model.query.pendingHandle == "newcomer")
        #expect(model.sidebarScope(accounts: accounts, following: following) == .handle("newcomer"))

        model.adoptAccounts(accounts + [XProjectsAccount(id: "804", handle: "newcomer")])
        #expect(model.query.pendingHandle == nil)
        #expect(model.query.authorIDs == ["804"])

        model.query.authorIDs = ["801", "803"]
        #expect(model.sidebarScope(accounts: accounts, following: following) == .multiple)

        model.selectSidebarAccount(nil, accounts: accounts)
        #expect(model.query.authorIDs.isEmpty)
        #expect(model.query.pendingHandle == nil)
        #expect(model.query.languages == ["Swift"])

        model.selectSidebarAccount("newcomer", accounts: accounts)
        model.reconcileFollowing(["northcode"], accounts: accounts)
        #expect(model.query.pendingHandle == nil)
        #expect(model.sidebarScope(accounts: accounts, following: ["northcode"]) == .all)
    }

    @Test func returningToARejectsLatePageAndPreservesLatestSelection() async throws {
        let fixture = try XProjectsFixtures()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-race-\(UUID())/cache.sqlite")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let repo = XProjectsRepository(api: XProjectsFixtureAPI(fixture: fixture), file: file)
        let key = try await repo.refresh(force: true).metadata.key
        let all = XProjectsListRequest(key: key, query: XProjectsQuery())
        let filtered = XProjectsListRequest(
            key: key, query: XProjectsQuery(authorIDs: ["801", "803"], languages: ["JavaScript", "TypeScript"])
        )
        let allPage = try #require(try await repo.page(key: key, query: all.query))
        let filteredPage = try #require(try await repo.page(key: key, query: filtered.query))
        let model = XProjectsListModel()
        let gate = LoadingGate()
        let late = Task {
            await model.update(all, visibleLimit: 20, openFirst: true) { _, _ in
                await gate.hold()
                return allPage
            }
        }
        await gate.waitForStart()
        model.query = filtered.query
        await model.update(filtered, visibleLimit: 20, openFirst: true) { _, _ in filteredPage }
        #expect(model.selected?.id == 102)
        model.query = all.query
        await model.update(all, visibleLimit: 20, openFirst: false) { _, _ in allPage }
        model.select(try #require(allPage.rows.last))
        gate.release()
        await late.value
        #expect(model.request == all)
        #expect(model.selected?.id == 103)
        #expect(model.rows.map(\.id) == [101, 102, 103])
        #expect(!model.loading)
    }

    @Test func returningToDisplayedHistoryWindowInvalidatesPendingPage() async throws {
        let fixture = try XProjectsFixtures()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("starcat-x-window-race-\(UUID())/cache.sqlite")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let repo = XProjectsRepository(api: XProjectsFixtureAPI(fixture: fixture), file: file)
        let key = try await repo.refresh(force: true).metadata.key
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-15T12:00:00Z"))
        let window = try #require(ExploreHistoryWindow(range: .currentYear, now: now))
        let all = XProjectsListRequest(key: key, query: .init())
        let limited = XProjectsListRequest(key: key, query: .init(historyWindow: window))
        let allPage = try #require(try await repo.page(key: key, query: all.query))
        let limitedPage = try #require(try await repo.page(key: key, query: limited.query))
        let model = XProjectsListModel()
        let gate = LoadingGate()
        await model.update(all, visibleLimit: 20, openFirst: true) { _, _ in allPage }
        let pending = Task {
            await model.update(limited, visibleLimit: 20, openFirst: true) { _, _ in
                await gate.hold()
                return limitedPage
            }
        }
        await gate.waitForStart()
        // A 仍是当前可见页。恢复 A 只需使未完成的 B 失效，不应重新读页。
        await model.update(all, visibleLimit: 20, openFirst: true) { _, _ in
            Issue.record("Returning to the visible window reloaded its page")
            return allPage
        }
        gate.release()
        await pending.value
        #expect(model.request == all)
        #expect(model.matchedTotal == allPage.matchedTotal)
        #expect(model.failedRequest == nil)
        #expect(!model.loading)
    }

    /// The fixture resumes a pending request only after the replacement request completes.
    @MainActor private final class LoadingGate {
        private var started = false
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?

        func hold() async {
            started = true
            startWaiter?.resume()
            startWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitForStart() async {
            if !started { await withCheckedContinuation { startWaiter = $0 } }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }
}
