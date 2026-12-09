// App、设置和公共入口共用的 iCloud 生命周期与权限边界。

import CloudKit
import Foundation
import GRDB
import Network
import Observation

/// 可向 CLI/MCP 公开的本机状态：没有账号标识、记录键、关键词、笔记正文或原始错误。
struct ICloudSyncStatus: Codable, Equatable, Sendable {
    enum Phase: String, Codable, CaseIterable, Sendable {
        case unavailable, signedOut, disabled, requiresPro, checking, accountUnavailable, accountChanged
        case idle, syncing, offline, quota, failed

        /// 设置与后台任务面板共用状态文案，保持阻塞原因一致。
        var titleKey: String { "settings.icloud.status.\(rawValue)" }
    }

    enum CodingKeys: String, CodingKey {
        case phase, enabled, historyEnabled = "history_enabled", pendingCount = "pending_count"
        case conflictCount = "conflict_count", lastSuccess = "last_success"
    }
    var phase: Phase
    var enabled = false
    var historyEnabled = false
    var pendingCount = 0
    var conflictCount = 0
    var lastSuccess: String?
}

/// 只在已同意、双身份匹配且权益有效时创建业务任务。网络回调冻结实际 writer；取消先失效再等退出。
@MainActor
@Observable
final class ICloudSyncRuntime {
    struct Client {
        let identity: @MainActor (Int64) async throws -> ICloudSyncScope
        let transport: any ICloudSyncTransport
        let isDevelopment: Bool
    }
    enum EnableAction {
        case sync(ICloudLocalBusinessScope.StartingData)
        case searchHistory
    }
    enum Failure: Error, Equatable { case setupUnavailable, signedOut, requiresPro, disabled, accountChanged, deferred }

    private let database: any DatabaseManaging
    private let client: Client?
    private let currentGitHubID: @MainActor () -> Int64?
    private let verifyGitHubID: @MainActor () async throws -> Int64
    private let hasCloudPro: @MainActor () -> Bool
    private let refreshCloudProBeforeEnable: @MainActor () async -> Void
    private let repository: @MainActor (Int64) async throws -> ICloudSyncProjection.PublicRepository?
    private let activate: @MainActor (ICloudSyncScope, ICloudLocalBusinessScope.StartingData) async throws -> Void
    private let deviceID: @MainActor () -> String
    private let didApply: @MainActor ([ICloudSyncLocalChange]) -> Void

    @ObservationIgnored private var engine: ICloudSyncEngine?
    @ObservationIgnored private var running: Task<Void, Error>?
    @ObservationIgnored private var wakeUp: Task<Void, Never>?
    @ObservationIgnored private var changing: Task<Void, Error>?
    @ObservationIgnored private var dirtyObserver: (any DatabaseCancellable)?
    @ObservationIgnored private var observedDirty: Set<String>?
    @ObservationIgnored private var observerRevision = 0
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var accountChanges = 0
    @ObservationIgnored private var shouldRunAgain = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var activity: NSBackgroundActivityScheduler?
    @ObservationIgnored private var nextServerAttempt: ContinuousClock.Instant?
    @ObservationIgnored private var accountObserver: (any NSObjectProtocol)?
    private var accountBarrier: Bool { stopped || accountChanges > 0 }
    private(set) var status: ICloudSyncStatus
    private(set) var isChangingConsent = false
    private(set) var accountRevision = 0

    init(database: any DatabaseManaging, client: Client?, currentGitHubID: @escaping @MainActor () -> Int64?,
         verifyGitHubID: @escaping @MainActor () async throws -> Int64, hasCloudPro: @escaping @MainActor () -> Bool,
         refreshCloudProBeforeEnable: @escaping @MainActor () async -> Void = {},
         repository: @escaping @MainActor (Int64) async throws -> ICloudSyncProjection.PublicRepository?,
         activate: @escaping @MainActor (ICloudSyncScope, ICloudLocalBusinessScope.StartingData) async throws -> Void,
         deviceID: @escaping @MainActor () -> String,
         didApply: @escaping @MainActor ([ICloudSyncLocalChange]) -> Void = { _ in }) {
        self.database = database
        self.client = client
        self.currentGitHubID = currentGitHubID
        self.verifyGitHubID = verifyGitHubID
        self.hasCloudPro = hasCloudPro
        self.refreshCloudProBeforeEnable = refreshCloudProBeforeEnable
        self.repository = repository
        self.activate = activate
        self.deviceID = deviceID
        self.didApply = didApply
        status = .init(phase: client == nil ? .unavailable : .disabled)
    }

    var canConfigure: Bool { client != nil && currentGitHubID() != nil && !accountBarrier }

    /// 只有业务配置验签通过才监听系统事件。网络监听仅在可达状态改变时发信号。
    func startObservingSystem() {
        guard client != nil, !stopped, networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        let queue = DispatchQueue(label: "ink.starcat.icloud-sync.network")
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkChanged(reachable: reachable) }
        }
        monitor.start(queue: queue)
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 通知到达时先挡住回执，避免等异步任务调度才开始作废旧请求。
                self.markAccountChanging()
                Task { @MainActor in
                    await self.waitForAccountWork()
                    self.finishAccountChange()
                }
            }
        }
        // 补偿长时间留在前台或未收到远端变更提示的设备，由系统择机调度。
        let activity = NSBackgroundActivityScheduler(identifier: "\(AppConstants.bundleIdentifier).icloudUserDataSync")
        activity.repeats = true
        activity.interval = 15 * 60
        activity.tolerance = 5 * 60
        activity.qualityOfService = .utility
        activity.schedule { [weak self] completion in
            Task { @MainActor in
                try? await self?.retry()
                completion(.finished)
            }
        }
        self.activity = activity
        wake()
    }

    @ObservationIgnored private var networkReachable: Bool?

    func networkChanged(reachable: Bool) {
        let wasReachable = networkReachable
        networkReachable = reachable
        if reachable, wasReachable == false { wake() }
    }

    func stopObservingSystem() {
        stopped = true
        invalidate()
        changing?.cancel()
        dirtyObserver?.cancel()
        networkMonitor?.cancel()
        networkMonitor = nil
        activity?.invalidate()
        activity = nil
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        accountObserver = nil
    }

    /// 启动、再次前台、成功认证、网络恢复和待传变动共用一个可取消的入口。
    /// 短促连续触发被合并；取消者不会在等待中重新提交旧账号任务。
    func wake(after delay: Duration = .zero) {
        guard !accountBarrier, !isChangingConsent else { return }
        wakeUp?.cancel()
        wakeUp = Task { [weak self] in
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                try Task.checkCancellation()
                guard let self else { return }
                if self.running != nil { self.shouldRunAgain = true; return }
                try await self.retry()
            } catch { /* 快照给出稳定原因；异步信号不弹窗。 */ }
        }
    }

    /// 必须在 GitHub 切库、系统 iCloud 账号变更和退出前唤醒屏障。
    func beginAccountChange() async {
        markAccountChanging()
        await waitForAccountWork()
    }

    private func markAccountChanging() {
        accountChanges += 1
        accountRevision &+= 1
        nextServerAttempt = nil
        status = .init(phase: client == nil ? .unavailable : .checking)
        dirtyObserver?.cancel()
        dirtyObserver = nil
        observerRevision &+= 1
        changing?.cancel()
        invalidate()
    }

    private func waitForAccountWork() async {
        _ = await running?.result
        _ = await changing?.result
    }

    func finishAccountChange() {
        accountChanges -= 1
        if !accountBarrier { authenticatedSessionChanged() }
    }

    func authenticatedSessionChanged() {
        dirtyObserver?.cancel()
        dirtyObserver = nil
        guard client != nil, !accountBarrier else { return }
        guard let id = currentGitHubID(), database.currentUserId == id else {
            status = .init(phase: .signedOut)
            return
        }
        // 一个仓库事务产生多个 dirty 键也只唤醒一次；回执只移除 ID，不能触发同步循环。
        observedDirty = nil
        observerRevision &+= 1
        let observation = observerRevision
        dirtyObserver = ValueObservation.tracking { db in
            try Set(String.fetchAll(db, sql: """
                SELECT d.change_id FROM icloud_sync_dirty d
                JOIN icloud_local_business_scope a USING (github_user_id, icloud_user_key)
                JOIN icloud_sync_scopes s USING (github_user_id, icloud_user_key)
                WHERE d.github_user_id = ? AND s.is_enabled = 1 AND (d.kind != 'search-history' OR s.sync_search_history = 1)
                """, arguments: [id]))
        }.removeDuplicates().start(in: database.writer, scheduling: .async(onQueue: .main), onError: { _ in }, onChange: { [weak self] now in
            MainActor.assumeIsolated {
                guard let self, !self.accountBarrier, self.observerRevision == observation,
                      self.currentGitHubID() == id, self.database.currentUserId == id else { return }
                let hasNewChanges = self.observedDirty.map { !now.isSubset(of: $0) } ?? false
                self.observedDirty = now
                if hasNewChanges { self.wake(after: .seconds(2)) }
            }
        })
        wake()
    }

    func entitlementChanged() async {
        if !hasCloudPro() {
            changing?.cancel()
            await cancelAndWait()
            _ = await changing?.result
        }
        wake()
    }

    func invalidate() {
        generation &+= 1
        shouldRunAgain = false
        wakeUp?.cancel()
        wakeUp = nil
        running?.cancel()
    }

    private func cancelAndWait() async {
        invalidate()
        _ = await running?.result
    }

    /// 手动重试只执行已经同意的范围；调用者取消不会绕过 App 持有的账号屏障。
    func retry() async throws {
        try Task.checkCancellation()
        guard !accountBarrier, changing == nil else { throw CancellationError() }
        if let running { return try await running.value }
        let request = generation
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.running = nil
                if self.shouldRunAgain {
                    self.shouldRunAgain = false
                    self.wake()
                }
            }
            try await self.runWithBackoff(request: request)
        }
        running = task
        try await task.value
    }

    /// 同意操作由 App 持有，账号屏障要等待它与推拉一同退出。
    private func changeConsent(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        guard changing == nil, !accountBarrier else { throw CancellationError() }
        isChangingConsent = true
        let task = Task { @MainActor in
            defer {
                self.changing = nil
                self.isChangingConsent = false
            }
            try await operation()
        }
        changing = task
        try await task.value
    }

    func disable() async throws { try await changeConsent { try await self.performDisable() } }

    /// 商店权益读取不持有切库屏障。实际写入前再核对原确认所属账号。
    func enable(_ action: EnableAction, confirmedAt revision: Int) async throws {
        try Task.checkCancellation()
        guard revision == accountRevision, !accountBarrier else { throw CancellationError() }
        if canConfigure { await refreshCloudProBeforeEnable() }
        try Task.checkCancellation()
        try await changeConsent {
            guard self.accountRevision == revision else { throw CancellationError() }
            switch action {
            case .sync(let startingData):
                try await self.performEnable(startingData: startingData)
            case .searchHistory:
                try await self.performSetHistoryEnabled(true)
            }
        }
        wake()
    }

    func disableHistory() async throws {
        try await changeConsent { try await self.performSetHistoryEnabled(false) }
        wake()
    }

    /// 关闭不查询 iCloud，也不删除云端资料。由于写入先取消再等确认，旧回执不会冲掉关闭选择。
    private func performDisable() async throws {
        let (id, writer) = try captureDatabase()
        await cancelAndWait()
        let request = generation
        try requireCurrent(id, request)
        try await writer.write { db in
            guard let scope = try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) else { return }
            var consent = try ICloudSyncLocalLedger.consent(for: scope, in: db)
            consent.isEnabled = false
            try ICloudSyncLocalLedger.saveConsent(consent, for: scope, in: db)
        }
        try requireCurrent(id, request)
        status = try await readStatus(phase: .disabled)
    }

    /// 只有 App 的显式确认入口调用。本机已保有另一套整理资料时，选择原资料复用或空白开始。
    private func performEnable(startingData: ICloudLocalBusinessScope.StartingData) async throws {
        let (id, _) = try captureDatabase()
        await cancelAndWait()
        let request = generation
        do {
            try requireCurrent(id, request)
            let scope = try await requireIdentity(id: id, request: request)
            // 装配方在同一个写事务内调整本机作用域和主开关。
            try await activate(scope, startingData)
            try requireCurrent(id, request)
            status = try await readStatus(phase: .idle)
        } catch {
            if request == generation { try? await publish(error) }
            throw error
        }
    }

    /// 主开关不含关键词同意。切历史开关不清理云数据；重新开启重新拾取本机现有历史。
    private func performSetHistoryEnabled(_ enabled: Bool) async throws {
        let (id, writer) = try captureDatabase()
        await cancelAndWait()
        let request = generation
        try requireCurrent(id, request)
        let scope: ICloudSyncScope?
        if enabled { scope = try await requireIdentity(id: id, request: request) }
        else { scope = try await writer.read { db in try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) } }
        guard let scope else { throw Failure.disabled }
        try requireCurrent(id, request)
        try await writer.write { db in
            guard try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) == scope else { throw Failure.accountChanged }
            var consent = try ICloudSyncLocalLedger.consent(for: scope, in: db)
            guard consent.isEnabled || !enabled else { throw Failure.disabled }
            if consent.syncSearchHistory != enabled {
                consent.syncSearchHistory = enabled
                try ICloudSyncLocalLedger.saveConsent(consent, for: scope, in: db)
                if enabled {
                    try db.execute(sql: """
                        UPDATE icloud_sync_zones SET first_merge_completed = 0
                        WHERE github_user_id = ? AND icloud_user_key = ? AND zone = 'search-history'
                        """, arguments: [id, scope.iCloudUserKey])
                }
            }
        }
        try requireCurrent(id, request)
        status = try await readStatus(phase: .idle)
    }

    /// 设置初次使用只提供保留现有资料，其后才允许恢复旧组合或以空白开始。
    func hasLocalScope() async throws -> Bool {
        let (id, writer) = try captureDatabase()
        let request = generation
        let scope = try await writer.read { db in try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) }
        try requireCurrent(id, request)
        return scope != nil
    }

    /// 公共接口只读该统计，不触发系统账户查询、云拉取或冲突正文读取。
    func readStatus(phase: ICloudSyncStatus.Phase? = nil) async throws -> ICloudSyncStatus {
        guard let id = currentGitHubID(), database.currentUserId == id, !accountBarrier else {
            return .init(phase: client == nil ? .unavailable : .signedOut)
        }
        let request = generation
        let chosen = phase ?? status.phase
        let configured = client != nil
        let allowed = hasCloudPro()
        let result = try await database.writer.read { db in
            try ICloudSyncLocalLedger.status(githubUserID: id, phase: configured ? chosen : .unavailable,
                                             canSync: configured && allowed, in: db)
        }
        guard request == generation, currentGitHubID() == id, database.currentUserId == id, !accountBarrier else { throw CancellationError() }
        return result
    }

    func noteConflicts() async throws -> [ICloudSyncNoteConflict] {
        let (id, writer) = try captureDatabase()
        let request = generation
        guard let scope = try await writer.read({ db in try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) }) else { return [] }
        try requireCurrent(id, request)
        let values = try await makeEngine().noteConflicts(scope: scope, writer: writer)
        try requireCurrent(id, request)
        return values
    }

    func resolveNote(_ conflict: ICloudSyncNoteConflict, choice: ICloudSyncNoteConflict.Choice) async throws {
        try await changeConsent { try await self.performResolveNote(conflict, choice: choice) }
        wake()
    }

    private func performResolveNote(_ conflict: ICloudSyncNoteConflict, choice: ICloudSyncNoteConflict.Choice) async throws {
        let (id, writer) = try captureDatabase()
        await cancelAndWait()
        let request = generation
        guard let scope = try await writer.read({ db in try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) }) else { throw Failure.disabled }
        try requireCurrent(id, request)
        try await makeEngine().resolveNote(conflict, choice: choice, scope: scope, writer: writer)
        try requireCurrent(id, request)
        status = try await readStatus(phase: .idle)
    }

    /// 同一轮最多追加一次短退避；更长的服务端等待由后续唤醒处理，手动重试也遵守冷却时间。
    private func runWithBackoff(request: UInt64) async throws {
        if let nextServerAttempt, nextServerAttempt > .now { throw Failure.deferred }
        do { try await run(request: request) }
        catch {
            guard request == generation, let delay = retryDelay(error), delay <= 30 else { throw error }
            try await Task.sleep(for: .seconds(delay))
            try await run(request: request)
        }
    }

    private func retryDelay(_ error: any Error) -> Double? {
        if let delay = Self.serverDelay(error) { return max(2, delay) }
        if status.phase == .offline { return 2 }
        if case ICloudSyncEngine.SyncError.recordChanged = error { return 2 }
        return nil
    }

    private static func serverDelay(_ error: any Error) -> Double? {
        if case NetworkError.rateLimited(let delay) = error { return delay }
        guard let cloud = error as? CKError,
              [.serviceUnavailable, .requestRateLimited, .zoneBusy, .networkFailure, .networkUnavailable].contains(cloud.code)
        else { return nil }
        return (cloud.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
    }

    private func run(request: UInt64) async throws {
        do {
            guard client != nil else { throw Failure.setupUnavailable }
            let (id, writer) = try captureDatabase()
            let local = try await writer.read { db -> (ICloudSyncScope, ICloudSyncConsent)? in
                guard let scope = try ICloudSyncLocalLedger.activeScope(githubUserID: id, in: db) else { return nil }
                return (scope, try ICloudSyncLocalLedger.consent(for: scope, in: db))
            }
            try requireCurrent(id, request)
            guard let (scope, consent) = local, consent.isEnabled else { throw Failure.disabled }
            status = try await readStatus(phase: .checking)
            let verified = try await requireIdentity(id: id, request: request)
            guard scope == verified else { throw Failure.accountChanged }
            let engine = makeEngine()
            status = try await readStatus(phase: .syncing)
            do {
                // 推拉结束时先取消并等待采样，避免旧读数覆盖随后发布的最终状态。
                async let _: Void = refreshPendingCount(id: id, request: request)
                try await engine.run(scope: scope, zone: .userData, writer: writer)
                try requireCurrent(id, request)
                if consent.syncSearchHistory { try await engine.run(scope: scope, zone: .searchHistory, writer: writer) }
            }
            try requireCurrent(id, request)
            status = try await readStatus(phase: .idle)
            nextServerAttempt = nil
        } catch {
            guard request == generation, !Task.isCancelled, !accountBarrier else { throw CancellationError() }
            if let delay = Self.serverDelay(error), delay.isFinite, delay > 0 {
                nextServerAttempt = .now + .seconds(delay)
            }
            try? await publish(error)
            throw error
        }
    }

    /// 队列表是 WITHOUT ROWID，GRDB 观察无法收到逐条回执通知。按秒读账本可合并密集变化。
    private func refreshPendingCount(id: Int64, request: UInt64) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(1))
                try requireCurrent(id, request)
                // 读数暂不可用时保留已显示的值，下一次采样再试。
                guard let snapshot = try? await readStatus() else { continue }
                try requireCurrent(id, request)
                guard status.phase == .syncing else { return }
                if snapshot.pendingCount != status.pendingCount {
                    status.pendingCount = snapshot.pendingCount
                }
            } catch {
                return
            }
        }
    }

    /// 本机保留的两版笔记在当前构建缺少云配置时也可处理。网络入口仍须先通过配置门控。
    private func makeEngine() -> ICloudSyncEngine {
        if let engine { return engine }
        let new = ICloudSyncEngine(transport: client?.transport, deviceID: deviceID(), checkAccess: { [weak self] scope, _ in
            guard let self else { throw CancellationError() }
            try self.requireGitHub(scope.githubUserID)
            guard self.hasCloudPro() else { throw Failure.requiresPro }
        }, repository: repository, didApply: didApply)
        engine = new
        return new
    }

    private func captureDatabase() throws -> (Int64, any DatabaseWriter) {
        guard let id = currentGitHubID() else { throw Failure.signedOut }
        try requireGitHub(id)
        return (id, database.writer)
    }

    private func requireGitHub(_ id: Int64) throws {
        try Task.checkCancellation()
        guard !accountBarrier, currentGitHubID() == id, database.currentUserId == id else { throw Failure.signedOut }
    }

    private func requireCurrent(_ id: Int64, _ request: UInt64) throws {
        try requireGitHub(id)
        guard generation == request else { throw CancellationError() }
    }

    private func requireIdentity(id: Int64, request: UInt64) async throws -> ICloudSyncScope {
        guard let client else { throw Failure.setupUnavailable }
        guard hasCloudPro() else { throw Failure.requiresPro }
        // 从缓存恢复的 GitHub profile 不能当作已验证会话。
        guard try await verifyGitHubID() == id else { throw Failure.signedOut }
        try requireCurrent(id, request)
        guard hasCloudPro() else { throw Failure.requiresPro }
        let scope = try await client.identity(id)
        try requireCurrent(id, request)
        guard hasCloudPro() else { throw Failure.requiresPro }
        return scope
    }

    /// 设置弹窗和后台状态共享分类。弹窗以本次错误为准，避免读取其他任务留下的状态。
    static func failurePhase(for error: any Error) -> ICloudSyncStatus.Phase {
        switch error {
        case Failure.setupUnavailable: .unavailable
        case Failure.disabled, ICloudSyncEngine.SyncError.paused: .disabled
        case Failure.signedOut, NetworkError.unauthorized: .signedOut
        case Failure.requiresPro, EntitlementGateError.requiresPro(feature: .cloudSync): .requiresPro
        case Failure.accountChanged, ICloudKitBusinessTransport.Failure.changedAccount: .accountChanged
        case ICloudKitBusinessTransport.Failure.unavailableAccount: .accountUnavailable
        case let cloud as CKError where cloud.code == .notAuthenticated: .accountUnavailable
        case let cloud as CKError where cloud.code == .quotaExceeded: .quota
        case let cloud as CKError where [.networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy].contains(cloud.code): .offline
        case NetworkError.rateLimited: .offline
        case NetworkError.transport(let cause) where Self.isOffline(cause): .offline
        case let url as URLError where Self.isOffline(url): .offline
        default: .failed
        }
    }

    private func publish(_ error: any Error) async throws {
        status = try await readStatus(phase: Self.failurePhase(for: error))
    }

    private static func isOffline(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost].contains(error.code)
    }
}
