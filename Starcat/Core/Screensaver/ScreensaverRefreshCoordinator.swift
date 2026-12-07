//
//  ScreensaverRefreshCoordinator.swift
//  Starcat
//
//  Direct 主应用内屏保快照发布。测试 host 与 App Store 构建都不碰真实快照目录。
//

import Foundation
import Observation

/// 屏保头像准备进度。设置页只展示这份快照，不自己数文件。
struct ScreensaverAvatarProgress: Equatable, Sendable {
    let completed: Int
    let total: Int
}

/// Direct 主应用内屏保快照发布。测试 host 与 App Store 构建都不碰真实快照目录。
@MainActor
@Observable
final class ScreensaverRefreshCoordinator {
    private(set) var avatarProgress: ScreensaverAvatarProgress?

    private let userIDProvider: @MainActor () -> Int64?
    private let isEnabled: Bool
    private let makePublisher: () throws -> ScreensaverSnapshotPublisher
    private let bypassTestHostGate: Bool
    private var observers: [NSObjectProtocol] = []
    private var pendingRefreshTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var publication: ScreensaverPublication?
    private var isChangingAccount = false
    private var needsRefreshAfterPublish = false

    init(
        repository: any RepoRepositoryProtocol,
        userIDProvider: @escaping @MainActor () -> Int64?,
        isEnabled: Bool = DistributionChannel.current.isDirect
    ) {
        self.userIDProvider = userIDProvider
        self.isEnabled = isEnabled
        self.makePublisher = {
            let containerURL = ScreensaverSharedConfiguration.productionContainerURL()
            return ScreensaverSnapshotPublisher(
                loadCards: {
                    try await LocalAmbientCatalog(repository: repository).loadCards(scene: .owners)
                },
                store: ScreensaverSnapshotStore(containerURL: containerURL),
                cache: ScreensaverAvatarCache(containerURL: containerURL),
                downloader: ScreensaverSnapshotPublisher.makeNetworkDownloader(),
                localImageSource: ScreensaverSnapshotPublisher.makeLocalImageSource()
            )
        }
        self.bypassTestHostGate = false
    }

    /// 测试可替换发布器构造，避免访问真实快照目录。
    init(
        userIDProvider: @escaping @MainActor () -> Int64?,
        isEnabled: Bool,
        makePublisher: @escaping () throws -> ScreensaverSnapshotPublisher,
        bypassTestHostGate: Bool = true
    ) {
        self.userIDProvider = userIDProvider
        self.isEnabled = isEnabled
        self.makePublisher = makePublisher
        self.bypassTestHostGate = bypassTestHostGate
    }

    func startObserving() {
        guard observers.isEmpty, isEnabled, !TestEnvironment.isRunning else { return }
        let names: [Notification.Name] = [.repoLibraryStateDidChange, .repoAccessDidChange]
        observers = names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReadyRefresh()
                }
            }
        }
    }

    func scheduleReadyRefresh() {
        guard canPublish, !isChangingAccount, userIDProvider() != nil else { return }
        pendingRefreshTask?.cancel()
        pendingRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.publishTask != nil {
                // 下载期间又有 Stars 变化，收尾后再读取新名单；缓存命中的复核不产生下载进度。
                self.needsRefreshAfterPublish = true
            } else {
                await self.publishReady()
            }
        }
    }

    func publishReady() async {
        guard canPublish, !isChangingAccount, let userID = userIDProvider() else { return }
        if let publishTask {
            await publishTask.value
            return
        }
        let scope = ScreensaverPublication()
        publication = scope
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.performPublish(userID: userID, scope: scope)
        }
        publishTask = task
        await task.value
        guard publication === scope else { return }
        publication = nil
        publishTask = nil
        avatarProgress = nil
        if needsRefreshAfterPublish {
            needsRefreshAfterPublish = false
            scheduleReadyRefresh()
        }
    }

    private func performPublish(userID: Int64, scope: ScreensaverPublication) async {
        do {
            let publisher = try makePublisher()
            try await publisher.publish(userID: userID, publication: scope) { [weak self] completed, total in
                Task { @MainActor in
                    guard let self, self.publication === scope, self.userIDProvider() == userID,
                          completed >= (self.avatarProgress?.completed ?? 0) else { return }
                    self.avatarProgress = ScreensaverAvatarProgress(completed: completed, total: total)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            AppLog.general.error(
                "Screensaver snapshot publish failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private var canPublish: Bool { isEnabled && (bypassTestHostGate || !TestEnvironment.isRunning) }

    /// 在切库前撤销旧任务的本地写权限，调用方无需等待已经发出的 HTTP 请求。
    func beginAccountChange(to userID: Int64?) {
        guard canPublish else { return }
        isChangingAccount = true
        invalidatePublication()
        do {
            let publisher = try makePublisher()
            if let userID {
                try publisher.removeSnapshot(unlessOwnedBy: userID)
            } else {
                try publisher.clear()
            }
        } catch {
            AppLog.general.error("Screensaver account snapshot cleanup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 失败回滚也按实际生效的账号重新调度，任务由 App 持有，设置页仅观察进度。
    func finishAccountChange() {
        isChangingAccount = false
        scheduleReadyRefresh()
    }

    private func invalidatePublication() {
        pendingRefreshTask?.cancel()
        publishTask?.cancel()
        publication?.invalidate()
        publication = nil
        publishTask = nil
        needsRefreshAfterPublish = false
        avatarProgress = nil
    }

    func clear() {
        guard canPublish else { return }
        invalidatePublication()
        do {
            try makePublisher().clear()
        } catch {
            AppLog.general.error(
                "Screensaver snapshot clear failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}
