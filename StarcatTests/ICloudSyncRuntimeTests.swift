// 合成身份、私有区传输与 GRDB 账本覆盖应用同步生命周期和公共重试。

import CloudKit
import Foundation
import GRDB
import Testing
@testable import Starcat

@MainActor
@Suite("iCloud 生命周期与公共边界")
struct ICloudSyncRuntimeTests {
    @Test("默认关闭、匿名、无签名、无本渠道 Pro 均不请求云身份或业务区")
    func gatesBeforeNetwork() async throws {
        let fixture = try Fixture()
        await #expect(throws: ICloudSyncRuntime.Failure.disabled) { try await fixture.runtime.retry() }
        let before = try await fixture.runtime.readStatus()
        #expect(!before.enabled)
        #expect(fixture.githubChecks == 0 && fixture.appleChecks == 0)
        try await fixture.bind()
        fixture.pro = false
        await #expect(throws: ICloudSyncRuntime.Failure.requiresPro) { try await fixture.runtime.retry() }
        fixture.pro = true
        fixture.githubID = nil
        await #expect(throws: ICloudSyncRuntime.Failure.signedOut) { try await fixture.runtime.retry() }
        fixture.githubID = 1
        let unsigned = fixture.makeRuntime(configured: false)
        await #expect(throws: ICloudSyncRuntime.Failure.setupUnavailable) { try await unsigned.retry() }
        #expect(fixture.githubChecks == 0 && fixture.appleChecks == 0)
        #expect(await fixture.transport.calls.isEmpty)
    }

    @Test("开启失败暴露 Pro 原因，重新校验后只接受当前账号的确认")
    func enableRequiresProAndCurrentConfirmation() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime
        let originalRevision = runtime.accountRevision
        fixture.pro = false
        await #expect(throws: ICloudSyncRuntime.Failure.requiresPro) {
            try await runtime.enable(startingData: .current, confirmedAt: originalRevision)
        }
        #expect(runtime.status.phase == .requiresPro && !runtime.status.enabled)
        #expect(fixture.githubChecks == 0 && fixture.appleChecks == 0)

        await runtime.beginAccountChange()
        runtime.finishAccountChange()
        fixture.pro = true
        await #expect(throws: CancellationError.self) {
            try await runtime.enable(startingData: .current, confirmedAt: originalRevision)
        }
        #expect(!runtime.status.enabled)
        #expect(fixture.githubChecks == 0 && fixture.appleChecks == 0)
        try await runtime.enable(startingData: .current, confirmedAt: runtime.accountRevision)
        #expect(runtime.status.enabled)
    }

    #if DEBUG
    @Test("切换模拟 Pro 不覆盖已经验证的 StoreKit 权益")
    func keepsVerifiedStoreKitEntitlementWhenTogglingDebugPro() async throws {
        let verified = ProEntitlement(isActive: true, productID: ProProductID.yearly.rawValue,
                                      expirationDate: Date().addingTimeInterval(3600), verifiedAt: Date(), source: .storeKit)
        let (manager, defaultsDomain) = try makeSubscriptionManager { verified }
        defer { UserDefaults.standard.removePersistentDomain(forName: defaultsDomain) }

        await manager.refreshEntitlements()
        try #require(manager.entitlement == verified)
        manager.applyDebugProOverride(active: true)
        #expect(manager.entitlement == verified)
        manager.applyDebugProOverride(active: false)
        #expect(manager.entitlement == verified)
    }
    #endif

    @Test("商品目录为空时，首次开启等待 StoreKit，并在必要时补查一次", arguments: [true, false])
    func firstEnableReadsStoreKitWithoutProducts(firstReadIsActive: Bool) async throws {
        let fixture = try Fixture()
        let verified = ProEntitlement(isActive: true, productID: ProProductID.yearly.rawValue,
                                      expirationDate: Date().addingTimeInterval(3600), verifiedAt: Date(), source: .storeKit)
        var reads = 0
        var releaseFirstRead = false
        var preparing = false
        let (manager, defaultsDomain) = try makeSubscriptionManager {
            reads += 1
            if reads == 1 {
                try? await waitUntil { releaseFirstRead }
                return firstReadIsActive ? verified : .inactive
            }
            return verified
        }
        defer {
            releaseFirstRead = true
            UserDefaults.standard.removePersistentDomain(forName: defaultsDomain)
        }
        #if DEBUG
        manager.applyDebugProOverride(active: true)
        #expect(manager.entitlement.source == .debugOverride)
        #endif
        let gate = EntitlementGate(entitlementProvider: manager, userIDProvider: { fixture.githubID })
        let runtime = fixture.makeRuntime(hasCloudPro: { (try? gate.requireCloudSyncPro(for: .appStore)) != nil },
                                          refreshCloudProBeforeEnable: {
            preparing = true
            await manager.refreshEntitlementsIfNeeded()
        })

        let startup = Task { await manager.refreshEntitlements() }
        try await waitUntil { reads == 1 }
        let confirmedEnable = Task { try await runtime.enable(startingData: .current, confirmedAt: runtime.accountRevision) }
        try await waitUntil { preparing }
        #expect(!runtime.status.enabled && fixture.githubChecks == 0 && fixture.appleChecks == 0)

        releaseFirstRead = true
        await startup.value
        try await confirmedEnable.value
        #expect(manager.products.isEmpty && manager.entitlement == verified)
        #expect(runtime.status.enabled)
        #expect(reads == (firstReadIsActive ? 1 : 2))
    }

    @Test("等待 StoreKit 期间切换账号，旧确认不会开启同步")
    func accountSwitchInvalidatesEnableWaitingForStoreKit() async throws {
        let fixture = try Fixture()
        var preparing = false
        var releaseRead = false
        defer { releaseRead = true }
        let runtime = fixture.makeRuntime(refreshCloudProBeforeEnable: {
            preparing = true
            try? await waitUntil { releaseRead }
        })
        let originalRevision = runtime.accountRevision
        let confirmedEnable = Task { try await runtime.enable(startingData: .current, confirmedAt: originalRevision) }
        try await waitUntil { preparing }

        await runtime.beginAccountChange()
        try await fixture.database.reopen(userId: 2)
        fixture.githubID = 2
        runtime.finishAccountChange()
        releaseRead = true

        await #expect(throws: CancellationError.self) { try await confirmedEnable.value }
        #expect(!runtime.status.enabled && fixture.githubChecks == 0 && fixture.appleChecks == 0)
    }

    @Test("开启弹窗和后台状态共享 GitHub、Pro、iCloud 和连接错误分类")
    func failuresHaveSpecificPhases() {
        #expect(ICloudSyncRuntime.failurePhase(for: NetworkError.unauthorized) == .signedOut)
        #expect(ICloudSyncRuntime.failurePhase(for: EntitlementGateError.requiresPro(feature: .cloudSync)) == .requiresPro)
        #expect(ICloudSyncRuntime.failurePhase(for: CKError(.notAuthenticated)) == .accountUnavailable)
        #expect(ICloudSyncRuntime.failurePhase(for: CKError(.quotaExceeded)) == .quota)
        #expect(ICloudSyncRuntime.failurePhase(for: URLError(.notConnectedToInternet)) == .offline)
    }

    @Test("已开启的同步在启动取回 Pro 权益后自动续传")
    func resumesSyncWhenEntitlementBecomesAvailable() async throws {
        let fixture = try Fixture()
        try await fixture.bind()
        fixture.pro = false
        await #expect(throws: ICloudSyncRuntime.Failure.requiresPro) { try await fixture.runtime.retry() }
        #expect(fixture.runtime.status.phase == .requiresPro && fixture.runtime.status.enabled)
        #expect(await fixture.transport.calls.isEmpty)

        fixture.pro = true
        await fixture.runtime.entitlementChanged()
        try await waitUntil { fixture.runtime.status.phase == .idle && fixture.runtime.status.lastSuccess != nil }
        #expect(await fixture.transport.userPulls == 1)
    }

    @Test("一次确认推拉搜索历史，关闭停止两区，恢复后同步新增的本机历史")
    func lifecycleAndUnifiedConsent() async throws {
        let fixture = try Fixture()
        let runtime = fixture.runtime
        let history = GRDBSearchHistoryRepository(database: fixture.database)
        let localQuery = "synthetic history before enabling"
        let remoteQuery = "synthetic history from another Mac"
        try await history.record(localQuery)
        await fixture.transport.stageRemoteHistory(remoteQuery)

        #expect(try await !runtime.hasLocalScope())
        #expect(try await !runtime.readStatus().enabled)
        #expect(await fixture.transport.calls.isEmpty)
        #expect(fixture.appleChecks == 0)
        try await runtime.enable(startingData: .current, confirmedAt: runtime.accountRevision)
        try await waitUntil { runtime.status.lastSuccess != nil && runtime.status.phase == .idle }
        #expect(Set(try await history.fetchAll().map(\.query)) == [localQuery, remoteQuery])
        #expect(await fixture.transport.historyUploads == ["search-history:\(ICloudSyncPayload.searchKey(localQuery))"])

        let first = await fixture.transport.userPulls
        runtime.authenticatedSessionChanged()
        try await waitUntil { await fixture.transport.userPulls > first }
        let historyBeforeForeground = await fixture.transport.historyCalls
        runtime.wake()
        try await waitUntil { await fixture.transport.historyCalls > historyBeforeForeground }

        await fixture.transport.setFailure(.quotaExceeded)
        await #expect(throws: CKError.self) { try await runtime.retry() }
        #expect(runtime.status.phase == .quota)
        #expect(runtime.status.lastSuccess != nil)
        runtime.networkChanged(reachable: false)
        await fixture.transport.setFailure(nil)
        runtime.networkChanged(reachable: true)
        try await waitUntil { runtime.status.phase == .idle }

        try await runtime.disable()
        #expect(runtime.status.phase == .disabled && !runtime.status.enabled)
        let callsBeforePause = await fixture.transport.calls
        let identityReads = fixture.appleChecks
        let queryWhilePaused = "synthetic history while paused"
        try await history.record(queryWhilePaused)
        await #expect(throws: ICloudSyncRuntime.Failure.disabled) { try await runtime.retry() }
        #expect(fixture.appleChecks == identityReads)
        #expect(await fixture.transport.calls == callsBeforePause)

        try await runtime.enable(startingData: .savedOrEmpty, confirmedAt: runtime.accountRevision)
        let pausedRecord = "search-history:\(ICloudSyncPayload.searchKey(queryWhilePaused))"
        try await waitUntil { await fixture.transport.historyUploads.contains(pausedRecord) }
        try await waitUntil { runtime.status.phase == .idle && runtime.status.pendingCount == 0 }
    }

    @Test("切库前等待忽略取消的回执，旧页及游标均不提交")
    func lateOldAccountReceiptIsDiscarded() async throws {
        let fixture = try Fixture()
        try await fixture.bind()
        let oldWriter = fixture.database.writer
        await fixture.transport.holdNextPage()
        let run = Task { try await fixture.runtime.retry() }
        try await waitUntil { await fixture.transport.hasHeldPage }
        let switchAccount = Task {
            await fixture.runtime.beginAccountChange()
            try await fixture.database.reopen(userId: 2)
            fixture.githubID = 2
            fixture.runtime.finishAccountChange()
        }
        try await waitUntil { fixture.runtime.accountRevision == 1 }
        #expect(fixture.database.currentUserId == 1)
        await #expect(throws: CancellationError.self) { try await fixture.runtime.retry() }
        await fixture.transport.releaseHeldPage()
        try await switchAccount.value
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(fixture.database.currentUserId == 2)
        let oldRows = try await oldWriter.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM icloud_sync_received") }
        let oldCursor = try await oldWriter.read { db in try Data.fetchOne(db, sql: "SELECT change_token FROM icloud_sync_zones") }
        let newRows = try await fixture.database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM icloud_sync_received") }
        #expect(oldRows == 0 && oldCursor == nil && newRows == 0)
    }

    @Test("逐条确认后在同一轮显示待同步数，完成时立即显示最终值")
    func pendingCountUpdatesDuringSync() async throws {
        let fixture = try Fixture()
        try await fixture.bind()
        let runtime = fixture.runtime
        let tags = GRDBTagRepository(database: fixture.database)
        for tagID in ["first-tag", "second-tag"] {
            try await tags.create(Starcat.Tag(id: tagID, name: tagID, color: nil, icon: nil, sortOrder: 0,
                                             isPreset: false, parentId: nil, createdAt: "fixture", updatedAt: "fixture"))
        }
        #expect(try await runtime.readStatus().pendingCount == 2)

        await fixture.transport.holdSaveAfterFirst()
        let run = Task { try await runtime.retry() }
        await #expect(throws: Never.self) {
            // 第二条上传暂停时，引擎已将第一条的回执提交到账本。
            try await waitUntil { await fixture.transport.hasHeldSave }
            try await waitUntil { runtime.status.phase == .syncing && runtime.status.pendingCount == 1 }
        }
        await fixture.transport.releaseHeldSave()
        try await run.value
        #expect(runtime.status.phase == .idle && runtime.status.pendingCount == 0)
    }

    @Test("iCloud 切号不触碰旧队列；公共预览只读、显式重试返回任务句柄")
    func appleAccountAndPublicRetry() async throws {
        let fixture = try Fixture()
        try await fixture.bind()
        let tags = GRDBTagRepository(database: fixture.database)
        try await tags.create(Starcat.Tag(id: "local-fixture", name: "Not public status", color: nil, icon: nil, sortOrder: 0,
                                         isPreset: false, parentId: nil, createdAt: "fixture", updatedAt: "fixture"))
        fixture.appleID = "icloud-test-B"
        await #expect(throws: ICloudSyncRuntime.Failure.accountChanged) { try await fixture.runtime.retry() }
        #expect(await fixture.transport.calls.isEmpty)
        #expect(fixture.runtime.status.pendingCount == 1)
        let tasks = StarcatMCPTaskStore()
        let api = StarcatMCPPublicFacade(database: fixture.database, signedInUserID: { fixture.githubID }, tasks: tasks)
        let name = "retry_icloud_sync"
        let status = try await api.iCloudSyncOperation("get_icloud_sync_status", dryRun: true, runtime: fixture.runtime)
        #expect(status.objectValue?["pending_count"]?.intValue == 1)
        #expect(status.objectValue?["phase"]?.stringValue == "accountChanged")
        #expect(status.objectValue?["history_enabled"] == status.objectValue?["enabled"])
        let json = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        #expect(!json.contains("icloud-test") && !json.contains("local-fixture") && !json.contains("Not public status"))
        _ = try await api.iCloudSyncOperation(name, dryRun: true, runtime: fixture.runtime)
        #expect(!tasks.hasActive(kind: name))
        #expect(await fixture.transport.calls.isEmpty)
        await #expect(throws: StarcatPublicCapabilityError.self) {
            _ = try await api.iCloudSyncOperation(name, dryRun: false, runtime: fixture.runtime)
        }

        fixture.appleID = "icloud-test-A"
        try await fixture.runtime.retry()
        let job = try await api.iCloudSyncOperation(name, dryRun: false, runtime: fixture.runtime)
        let id = try #require(job.objectValue?["task_id"]?.stringValue)
        try await waitUntil { !tasks.isActive(id: id) }
        let finished = try tasks.status(id: id)
        #expect(finished.objectValue?["state"]?.stringValue == "succeeded")
    }

    @Test("CloudKit 的服务端冷却时长阻止重复重试，配额与断网状态保留上次成功")
    func serverCooldown() async throws {
        let fixture = try Fixture()
        try await fixture.bind()
        try await fixture.runtime.retry()
        let success = fixture.runtime.status.lastSuccess
        await fixture.transport.setFailure(.requestRateLimited, retryAfter: 120)
        await #expect(throws: CKError.self) { try await fixture.runtime.retry() }
        let calls = await fixture.transport.userPulls
        #expect(fixture.runtime.status.phase == .offline && fixture.runtime.status.lastSuccess == success)
        await #expect(throws: ICloudSyncRuntime.Failure.deferred) { try await fixture.runtime.retry() }
        #expect(await fixture.transport.userPulls == calls)
    }

    /// 合成回调在 App 所有的独立 Task 中完成，轮询只用于等测试的可观察条件。
    private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw FixtureFailure.timedOut }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    /// 只替换 StoreKit 读取，实际权益状态机与本机设置镜像仍走生产路径。
    private func makeSubscriptionManager(
        read: @escaping @MainActor () async -> ProEntitlement
    ) throws -> (SubscriptionManager, String) {
        let defaultsDomain = "ICloudSyncRuntimeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsDomain))
        let settings = AppSettings(defaults: defaults, keychain: InMemoryKeychain())
        return (SubscriptionManager(settings: settings, startTransactionListener: false, readCurrentEntitlement: read), defaultsDomain)
    }
}

private enum FixtureFailure: Error { case timedOut }

/// 所有认证状态可由测试单独变更，签名检查由 fixture 是否提供传输替代。
@MainActor
private final class Fixture {
    let database: InMemoryDatabaseManager
    let transport = RuntimeTransport()
    var pro = true
    var githubID: Int64? = 1
    var appleID = "icloud-test-A"
    var githubChecks = 0
    var appleChecks = 0
    lazy var runtime = makeRuntime()

    init() throws { database = try InMemoryDatabaseManager(userId: 1) }

    func bind() async throws {
        let scope = try #require(ICloudSyncScope(githubUserID: 1, container: "fixture", iCloudRecordName: appleID))
        try await database.writer.write { db in
            try ICloudLocalBusinessScope.activateAndEnable(scope, startingData: .current, currentGitHubID: 1, in: db)
        }
    }

    func makeRuntime(configured: Bool = true, hasCloudPro: (@MainActor () -> Bool)? = nil,
                     refreshCloudProBeforeEnable: @escaping @MainActor () async -> Void = {}) -> ICloudSyncRuntime {
        // Fixture 结束后，App 拥有的唤醒仍可能在排队；与生产装配一样用弱引用结束回调。
        let client = ICloudSyncRuntime.Client(identity: { [weak self] id in
            guard let self else { throw CancellationError() }
            self.appleChecks += 1
            return try #require(ICloudSyncScope(githubUserID: id, container: "fixture", iCloudRecordName: self.appleID))
        }, transport: transport, isDevelopment: false)
        return .init(database: database, client: configured ? client : nil,
            currentGitHubID: { [weak self] in self?.githubID }, verifyGitHubID: { [weak self] in
                guard let self else { throw CancellationError() }
                self.githubChecks += 1
                return try #require(self.githubID)
            }, hasCloudPro: hasCloudPro ?? { [weak self] in self?.pro == true },
            refreshCloudProBeforeEnable: refreshCloudProBeforeEnable, repository: { _ in nil }, activate: { [database] scope, startingData in
                let id = database.currentUserId
                try await database.writer.write { db in
                    try ICloudLocalBusinessScope.activateAndEnable(scope, startingData: startingData, currentGitHubID: id, in: db)
                }
            }, deviceID: { "fixture-device" })
    }
}

/// 回调可故意忽略取消，证明引擎在提交真实事务前重新检查边界。
private actor RuntimeTransport: ICloudSyncTransport {
    private(set) var calls: [ICloudSyncZone] = []
    private(set) var userPulls = 0
    private(set) var historyUploads: [String] = []
    var historyCalls: Int { calls.filter { $0 == .searchHistory }.count }
    var hasHeldPage: Bool { heldPage != nil }
    var hasHeldSave: Bool { heldSave != nil }
    private var failure: CKError.Code?
    private var retryAfter: Double?
    private var remoteHistory: ICloudSyncMutation?
    private var hold = false
    private var heldPage: CheckedContinuation<Void, Never>?
    private var shouldHoldSecondSave = false
    private var saveCount = 0
    private var heldSave: CheckedContinuation<Void, Never>?

    func setFailure(_ code: CKError.Code?, retryAfter: Double? = nil) {
        failure = code
        self.retryAfter = retryAfter
    }
    func holdNextPage() { hold = true }
    func releaseHeldPage() { heldPage?.resume(); heldPage = nil }

    func stageRemoteHistory(_ query: String) {
        let stamp = "2026-12-10T00:00:00Z"
        let payload = ICloudSyncPayload.searchHistory(query: query, useCount: 1, firstSeenAt: stamp, lastUsedAt: stamp)
        remoteHistory = .init(recordName: payload.recordName,
                              revision: .init(counter: 1, deviceID: "origin", mutationID: "history-1"),
                              base: nil, isAutomatic: false, payload: payload)
    }

    func holdSaveAfterFirst() { shouldHoldSecondSave = true }

    func releaseHeldSave() {
        shouldHoldSecondSave = false
        heldSave?.resume()
        heldSave = nil
    }

    func pull(scope: ICloudSyncScope, zone: ICloudSyncZone, cursor: Data?) async throws -> ICloudSyncPage {
        calls.append(zone)
        if zone == .userData { userPulls += 1 }
        if let failure {
            let info = retryAfter.map { [CKErrorRetryAfterKey: $0] } ?? [:]
            throw CKError(failure, userInfo: info)
        }
        if hold {
            hold = false
            await withCheckedContinuation { heldPage = $0 }
            let tag = ICloudSyncPayload.tag(id: "late-tag", name: "synthetic old account", color: nil, icon: nil, parentID: nil, sortOrder: 0)
            return .init(records: [.init(recordName: tag.recordName, revision: .init(counter: 1, deviceID: "origin", mutationID: "late-1"),
                                          base: nil, isAutomatic: false, payload: tag)], cursor: Data([7]), moreComing: false)
        }
        if zone == .searchHistory, let remoteHistory {
            self.remoteHistory = nil
            return .init(records: [remoteHistory], cursor: Data([1]), moreComing: false)
        }
        return .init(records: [], cursor: Data([1]), moreComing: false)
    }

    func save(_ mutation: ICloudSyncMutation, expected: ICloudSyncRevision?, scope: ICloudSyncScope, zone: ICloudSyncZone) async throws {
        calls.append(zone)
        if zone == .searchHistory { historyUploads.append(mutation.recordName) }
        saveCount += 1
        if shouldHoldSecondSave, saveCount == 2 {
            await withCheckedContinuation { heldSave = $0 }
        }
    }
}
