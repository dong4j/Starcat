// V199-07 本机账本、渠道权益与字段白名单回归。只使用合成记录，不实例化 CloudKit。

import Foundation
import GRDB
import Testing
@testable import Starcat

@Suite("iCloud 用户数据本机边界")
struct ICloudSyncLocalTests {
    private let instant = "2026-12-01T00:00:00Z"

    enum PreviousSchema: CaseIterable {
        case fresh, stableV24, publicV28, releaseV29, developmentV29, developmentV30
    }

    /// 用真实迁移重建旧账本，检查 V199-07 添加表的同时没有扫描或改写原业务行。
    @Test("升级六种账本，保留每个领域的合成数据且不建立云同意", arguments: PreviousSchema.allCases)
    func noLossMigration(previous: PreviousSchema) throws {
        var migrator = DatabaseMigrator()
        DatabaseMigrations.registerAll(into: &migrator)
        let dbQueue = try DatabaseQueue()
        switch previous {
        case .fresh: break
        case .stableV24: try migrator.migrate(dbQueue, upTo: "v24-github-star-list-local-overrides")
        case .publicV28: try migrator.migrate(dbQueue, upTo: "v28-release-1.9.7")
        case .releaseV29: try migrator.migrate(dbQueue, upTo: "v29-release-1.9.8")
        case .developmentV29, .developmentV30:
            // 开发迁移注册器只追加两个步骤；先建其真实依赖的 1.9.7 正式 schema。
            try migrator.migrate(dbQueue, upTo: "v28-release-1.9.7")
            var development = DatabaseMigrator()
            DatabaseMigrations.registerRelease198DevelopmentMigrationsForTesting(into: &development)
            try development.migrate(dbQueue, upTo: previous == .developmentV29 ? "v29-repository-path-reuse" : "v30-gist-cache")
        }
        if previous != .fresh {
            try dbQueue.write { db in
                try db.execute(sql: """
                    INSERT INTO repos (id, owner, name, full_name, html_url) VALUES
                        (11, 'fixture', 'one', 'fixture/one', 'https://github.com/fixture/one'),
                        (12, 'fixture', 'two', 'fixture/two', 'https://github.com/fixture/two');
                    INSERT INTO tags (id, name, created_at, updated_at) VALUES ('tag-fixture', 'Tag fixture', ?, ?);
                    INSERT INTO repo_tags (repo_id, tag_id, created_at) VALUES (11, 'tag-fixture', ?);
                    INSERT INTO repo_notes (repo_id, content, status, library_state, library_updated_at, edited_at)
                    VALUES (11, 'fixture saved note', 'using', 'outside_library', ?, ?),
                           (12, NULL, 'read', 'in_library', ?, ?);
                    INSERT INTO release_subscriptions (repo_id, is_subscribed, notify_enabled, last_known_release_id, created_at, modified_at)
                    VALUES (11, 1, 0, 5511, ?, ?);
                    INSERT INTO search_history (id, query, query_lower, last_used_at, first_seen_at, modified_at)
                    VALUES ('device-history-id', 'Fixture Query', 'fixture query', ?, ?, ?);
                    INSERT INTO saved_searches (id, name, query, created_at, updated_at)
                    VALUES ('local-saved-filter', 'Fixture Filter', '{"only_local":true}', ?, ?);
                    """, arguments: StatementArguments(Array(repeating: instant, count: 14)))
            }
        }

        try migrator.migrate(dbQueue)
        try migrator.migrate(dbQueue)
        try dbQueue.read { db in
            #expect(try migrator.appliedIdentifiers(db).contains("v30-icloud-user-data"))
            #expect(try migrator.appliedIdentifiers(db).contains("v31-icloud-unified-consent"))
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM icloud_sync_scopes") == 0)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM icloud_sync_zones") == 0)
            try db.checkForeignKeys()
            guard previous != .fresh else { return }
            let note = try #require(try RepoNote.fetchOne(db, key: 11))
            #expect(note.content == "fixture saved note")
            #expect(note.editedAt == instant)
            #expect(note.status == "using")
            #expect(note.libraryState == "outside_library")
            let cleared = try #require(try RepoNote.fetchOne(db, key: 12))
            #expect(cleared.content == nil)
            #expect(cleared.status == "read")
            #expect(cleared.libraryState == "in_library")
            // 稳定 v24 的夹具仍要经历 v28 既有的空编辑时间清理，V199-07 不改历史迁移。
            #expect(cleared.editedAt == (previous == .stableV24 ? nil : instant))
            #expect(try String.fetchOne(db, sql: "SELECT tag_id FROM repo_tags WHERE repo_id = 11") == "tag-fixture")
            let subscription = try #require(try ReleaseSubscription.fetchOne(db, key: 11))
            #expect(subscription.isSubscribed && !subscription.notifyEnabled)
            #expect(subscription.lastKnownReleaseId == 5511)
            #expect(try SearchHistory.fetchOne(db, key: "device-history-id")?.query == "Fixture Query")
            #expect(try String.fetchOne(db, sql: "SELECT query FROM saved_searches WHERE id = 'local-saved-filter'") == "{\"only_local\":true}")
        }
    }

    @Test("双开关旧库沿用主开关，只为此前暂停的历史重做存量扫描")
    func unifiedConsentMigration() throws {
        var migrator = DatabaseMigrator()
        DatabaseMigrations.registerAll(into: &migrator)
        let writer = try DatabaseQueue()
        try migrator.migrate(writer, upTo: "v30-icloud-user-data")
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO icloud_sync_scopes (github_user_id, icloud_user_key, is_enabled, sync_search_history)
                VALUES (1, 'main-only', 1, 0), (2, 'both-zones', 1, 1), (3, 'disabled', 0, 1);
                INSERT INTO icloud_local_business_scope (github_user_id, icloud_user_key)
                SELECT github_user_id, icloud_user_key FROM icloud_sync_scopes;
                INSERT INTO icloud_sync_zones (github_user_id, icloud_user_key, zone, change_token, first_merge_completed)
                SELECT github_user_id, icloud_user_key, 'user-data', X'01', 1 FROM icloud_sync_scopes
                UNION ALL
                SELECT github_user_id, icloud_user_key, 'search-history', X'02', 1 FROM icloud_sync_scopes;
                INSERT INTO icloud_sync_dirty (github_user_id, icloud_user_key, kind, business_key, change_id, is_deleted, is_automatic)
                VALUES (1, 'main-only', 'search-history', 'queued-key', 'queued-change', 1, 0);
                INSERT INTO search_history (id, query, query_lower, last_used_at, first_seen_at, modified_at)
                VALUES ('legacy-history', 'Legacy Query', 'legacy query', ?, ?, ?);
                """, arguments: [instant, instant, instant])
        }

        try migrator.migrate(writer)
        try migrator.migrate(writer)
        try writer.read { db in
            #expect(try Bool.fetchAll(db, sql: "SELECT is_enabled FROM icloud_sync_scopes ORDER BY github_user_id") == [true, true, false])
            #expect(try Bool.fetchAll(db, sql: """
                SELECT first_merge_completed FROM icloud_sync_zones WHERE zone = 'search-history' ORDER BY github_user_id
                """) == [false, true, false])
            #expect(try Bool.fetchAll(db, sql: """
                SELECT first_merge_completed FROM icloud_sync_zones WHERE zone = 'user-data' ORDER BY github_user_id
                """) == [true, true, true])
            #expect(try Data.fetchAll(db, sql: "SELECT DISTINCT change_token FROM icloud_sync_zones ORDER BY change_token") == [Data([1]), Data([2])])
            #expect(try String.fetchAll(db, sql: "SELECT change_id FROM icloud_sync_dirty") == ["queued-change"])
            #expect(try SearchHistory.fetchOne(db, key: "legacy-history")?.query == "Legacy Query")
            #expect(try !db.columns(in: "icloud_sync_scopes").contains { $0.name == "sync_search_history" })
            try db.checkForeignKeys()
        }
    }

    @Test("两类账号和两个容器各自同意，匿名拒绝且 A→B→A 保留原授权")
    func accountPairIsolation() throws {
        let writer = try InMemoryDatabaseManager().writer
        let a = try #require(ICloudSyncScope(githubUserID: 100, container: "dev-container", iCloudRecordName: "test-a"))
        let switchApple = try #require(ICloudSyncScope(githubUserID: 100, container: "dev-container", iCloudRecordName: "test-b"))
        let switchGitHub = try #require(ICloudSyncScope(githubUserID: 101, container: "dev-container", iCloudRecordName: "test-a"))
        let switchContainer = try #require(ICloudSyncScope(githubUserID: 100, container: "prod-container", iCloudRecordName: "test-a"))
        #expect(ICloudSyncScope(githubUserID: nil, container: "dev-container", iCloudRecordName: "test-a") == nil)
        #expect(!a.iCloudUserKey.contains("test-a"))

        try writer.write { db in
            #expect(try !ICloudSyncLocalLedger.isEnabled(for: a, in: db))
            try ICloudSyncLocalLedger.setEnabled(true, for: a, in: db)
            for unbound in [switchApple, switchGitHub, switchContainer] {
                #expect(try !ICloudSyncLocalLedger.isEnabled(for: unbound, in: db))
            }
            try ICloudSyncLocalLedger.setEnabled(true, for: switchApple, in: db)
            #expect(try ICloudSyncLocalLedger.isEnabled(for: a, in: db))
            try ICloudSyncLocalLedger.setEnabled(false, for: a, in: db)
            #expect(try !ICloudSyncLocalLedger.isEnabled(for: a, in: db))
            #expect(try ICloudSyncLocalLedger.isEnabled(for: switchApple, in: db))
        }
    }

    @MainActor
    @Test("只认本渠道已验证且有效的权益，回退到免费不改变其他本地入口")
    func entitlementIsSpecificToChannel() throws {
        let provider = EntitlementFixture()
        let gate = EntitlementGate(entitlementProvider: provider, userIDProvider: { 100 })
        let now = Date(timeIntervalSince1970: 1000)
        let cloudError = EntitlementGateError.requiresPro(feature: .cloudSync)
        for (channel, source, other) in [(DistributionChannel.appStore, ProEntitlement.Source.storeKit, DistributionChannel.direct),
                                         (.direct, .directLicense, .appStore)] {
            #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: channel, now: now) }
            provider.entitlement = ProEntitlement(isActive: true, productID: nil, expirationDate: now.addingTimeInterval(60),
                                                  verifiedAt: now, source: source)
            try gate.requireCloudSyncPro(for: channel, now: now)
            #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: other, now: now) }
            #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: channel, now: now.addingTimeInterval(60)) }
            provider.entitlement.verifiedAt = nil
            #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: channel, now: now) }
            provider.entitlement = .inactive
            #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: channel, now: now) }
            try gate.validateTagCreation(currentTagCount: 0)
        }
        provider.entitlement = .testEnvironment
        try gate.requirePro(.cloudSync)
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .appStore) }
        provider.entitlement.source = .debugOverride
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .appStore) }
    }

    @MainActor
    @Test("模拟 Pro 只允许 App Store Debug 连接已验签的 Development")
    func debugProRequiresSignedAppStoreDevelopment() throws {
        let provider = EntitlementFixture()
        let gate = EntitlementGate(entitlementProvider: provider, userIDProvider: { 100 })
        let cloudError = EntitlementGateError.requiresPro(feature: .cloudSync)
        let container = "iCloud.fixture"

        provider.entitlement = ProEntitlement(isActive: true, productID: "debug.starcat.pro", expirationDate: nil,
                                              verifiedAt: .now, source: .debugOverride)
        let signedDevelopment = ICloudBusinessConfiguration.matches(
            container: container, expected: "Development", signedEnvironment: "Development", signedContainers: [container]
        )
        #if DEBUG
        #expect(signedDevelopment)
        try gate.requireCloudSyncPro(for: .appStore, isSignedDevelopment: signedDevelopment)
        #else
        #expect(!signedDevelopment)
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .appStore, isSignedDevelopment: true) }
        #endif
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .appStore, isSignedDevelopment: false) }
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .direct, isSignedDevelopment: true) }
        #expect(!ICloudBusinessConfiguration.matches(
            container: container, expected: "Development", signedEnvironment: "Production", signedContainers: [container]
        ))
        #expect(!ICloudBusinessConfiguration.matches(
            container: container, expected: "Development", signedEnvironment: "Development", signedContainers: ["iCloud.other"]
        ))

        provider.entitlement = .testEnvironment
        #expect(throws: cloudError) { try gate.requireCloudSyncPro(for: .appStore, isSignedDevelopment: true) }
    }

    @Test("实际 JSON 只含领域白名单，私有、内部、身份不符或可见性未知均拒绝")
    func payloadProjection() throws {
        let tag = Tag(id: "allowed-tag", name: "Synthetic tag", color: "#123456", icon: "flag",
                      sortOrder: 2, isPreset: false, parentId: "local-preset", createdAt: instant, updatedAt: instant)
        let preset = Tag(id: "local-preset", name: "local preset", color: nil, icon: nil,
                         sortOrder: 1, isPreset: true, parentId: nil, createdAt: instant, updatedAt: instant)
        let note = RepoNote(repoId: 21, content: "Synthetic body", status: "using", libraryState: "in_library",
                            libraryUpdatedAt: instant, isAIGenerated: true, editedAt: instant)
        let release = ReleaseSubscription(repoId: 21, isSubscribed: false, notifyEnabled: true,
                                          lastKnownReleaseId: 65821, lastKnownTagName: "local-poll-only",
                                          lastPolledAt: instant, createdAt: instant, modifiedAt: instant)
        let history = SearchHistory(id: "local-search-uuid", query: "Synthetic Query", queryLower: "synthetic query",
                                    useCount: 3, lastUsedAt: instant, firstSeenAt: instant, modifiedAt: instant)
        let notePayload = try #require(ICloudSyncProjection.note(note))
        let historyPayload = ICloudSyncProjection.search(history)
        let publicRepo = try #require(ICloudSyncProjection.PublicRepository(verifiedResponse: Self.repoDTO(id: 21)))
        let otherRepo = try #require(ICloudSyncProjection.PublicRepository(verifiedResponse: Self.repoDTO(id: 22)))
        for visibility in [nil, "private", "internal", "unrecognized"] {
            let dto = Self.repoDTO(id: 21, visibility: visibility)
            #expect(ICloudSyncProjection.PublicRepository(verifiedResponse: dto) == nil)
        }
        #expect(ICloudSyncProjection.PublicRepository(verifiedResponse: Self.repoDTO(id: 21, isPrivate: true)) == nil)
        let fixtures: [(ICloudSyncPayload, String, Set<String>)] = [
            (try #require(ICloudSyncProjection.tag(tag, parent: preset)), "tag", ["id", "name", "color", "icon", "sortOrder"]),
            (try #require(ICloudSyncProjection.repoTag(repoID: 21, tag: tag)), "repoTag", ["repoID", "tagID"]),
            (notePayload, "note", ["repoID", "body", "isAIGenerated", "editedAt"]),
            (.readingStatus(repoID: 21, status: .using), "readingStatus", ["repoID", "status"]),
            (.libraryMembership(repoID: 21, isInLibrary: false), "libraryMembership", ["repoID", "isInLibrary"]),
            (ICloudSyncProjection.release(release)[0], "releaseSubscription", ["repoID", "isSubscribed"]),
            (ICloudSyncProjection.release(release)[1], "releaseNotifications", ["repoID", "notifyEnabled"]),
            (historyPayload, "searchHistory", ["query", "useCount", "firstSeenAt", "lastUsedAt"]),
        ]
        for (payload, name, fields) in fixtures {
            let data = try #require(try ICloudSyncProjection.encode(payload, syncEnabled: true, publicRepository: publicRepo))
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
            #expect(Set(json.keys) == [name])
            let value = try #require(json[name])
            #expect(Set(value.keys) == fields)
            #expect(try JSONDecoder().decode(ICloudSyncPayload.self, from: data) == payload)
            #expect(try ICloudSyncProjection.encode(payload, syncEnabled: false, publicRepository: publicRepo) == nil)
            if payload.repoID != nil {
                #expect(try ICloudSyncProjection.encode(payload, syncEnabled: true) == nil)
                #expect(try ICloudSyncProjection.encode(payload, syncEnabled: true, publicRepository: otherRepo) == nil)
            }
        }
        #expect(ICloudSyncProjection.tag(preset, parent: nil) == nil)
        #expect(ICloudSyncProjection.repoTag(repoID: 21, tag: preset) == nil)
        #expect(try ICloudSyncProjection.encode(historyPayload, syncEnabled: true) != nil)
        #expect(historyPayload.recordName == ICloudSyncPayload.searchHistory(query: "synthetic query", useCount: 9,
                                                                               firstSeenAt: instant, lastUsedAt: instant).recordName)
        #expect(!historyPayload.recordName.contains("synthetic"))
        var empty = note
        empty.content = nil
        #expect(ICloudSyncProjection.note(empty) == .note(repoID: 21, body: nil, isAIGenerated: false, editedAt: instant))
        empty.editedAt = nil
        #expect(ICloudSyncProjection.note(empty) == nil)
    }

    /// 仅生成本次白名单验证所需的仓库可见性组合；不经过 GitHub API。
    private static func repoDTO(id: Int64, visibility: String? = "public", isPrivate: Bool = false) -> GitHubRepoDTO {
        GitHubRepoDTO(id: id, name: "fixture", fullName: "synthetic/fixture",
                      owner: .init(id: 100, login: "synthetic", name: nil, avatarUrl: nil),
                      description: nil, language: nil, stargazersCount: 0, forksCount: 0, watchersCount: 0,
                      topics: nil, license: nil, homepage: nil, htmlUrl: "https://github.com/synthetic/fixture",
                      cloneUrl: nil, sshUrl: nil, isPrivate: isPrivate, fork: false, archived: false,
                      pushedAt: nil, createdAt: nil, updatedAt: nil, openIssuesCount: nil, defaultBranch: nil,
                      disabled: nil, isTemplate: nil, score: nil, visibility: visibility)
    }
}

/// 可切换来源和过期时间的本地权益替身，不碰 StoreKit/License 服务。
@MainActor
private final class EntitlementFixture: ProEntitlementProviding {
    var entitlement = ProEntitlement.inactive
}
