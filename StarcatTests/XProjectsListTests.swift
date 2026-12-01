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

    /// The fixture resumes the original A only after B and the second A have completed.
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
