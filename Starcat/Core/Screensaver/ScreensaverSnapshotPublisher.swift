//
//  ScreensaverSnapshotPublisher.swift
//  Starcat
//
//  从当前账号 stars 拍 Owner 快照并写入屏保目录。发布必须带 userID。
//  登出由调用方 clear；已登录账号的冷启动不要先删快照，否则屏保会先空一截。
//

import Foundation
import os

/// 切号只与已经开始的本地写入交接。下载和图片解码在锁外执行，迟到的结果不能再更新共享目录。
final class ScreensaverPublication: Sendable {
    private let active = OSAllocatedUnfairLock(initialState: true)

    func invalidate() {
        active.withLock { $0 = false }
    }

    func write<Result>(_ operation: () throws -> Result) throws -> Result {
        try active.withLockUnchecked { isActive in
            guard isActive, !Task.isCancelled else { throw CancellationError() }
            return try operation()
        }
    }
}

/// 把 Ambient Owner 目录写成屏保可消费的本地快照。
struct ScreensaverSnapshotPublisher {
    typealias LoadCards = () async throws -> [AmbientCardModel]
    typealias Clock = @Sendable () -> Date

    private let loadCards: LoadCards
    private let store: ScreensaverSnapshotStore
    private let cache: ScreensaverAvatarCache
    private let downloader: ScreensaverAvatarCache.Downloader
    private let localImageSource: ScreensaverAvatarCache.LocalImageSource
    private let now: Clock

    init(
        loadCards: @escaping LoadCards,
        store: ScreensaverSnapshotStore,
        cache: ScreensaverAvatarCache,
        downloader: @escaping ScreensaverAvatarCache.Downloader,
        localImageSource: @escaping ScreensaverAvatarCache.LocalImageSource = { _ in nil },
        now: @escaping Clock = Date.init
    ) {
        self.loadCards = loadCards
        self.store = store
        self.cache = cache
        self.downloader = downloader
        self.localImageSource = localImageSource
        self.now = now
    }

    func publish(
        userID: Int64,
        publication: ScreensaverPublication = ScreensaverPublication(),
        onProgress: ScreensaverAvatarCache.ProgressHandler? = nil
    ) async throws {
        let cards = try await loadCards()
        try Task.checkCancellation()
        let previous = try? store.load()
        // 只保留同账号的旧图。新账号的名单先落盘，屏保可以边展示边补图。
        if previous?.userID != userID {
            let placeholders = cards.map {
                ScreensaverSnapshotCard(id: $0.id, visualKey: $0.visualKey, title: $0.title, imageFileName: nil)
            }
            try publication.write {
                try store.save(ScreensaverSnapshot(generatedAt: now(), userID: userID, cards: placeholders))
            }
        }
        let snapshotStore = store
        let clock = now
        let snapshotCards = try await cache.enrich(
            cards: cards,
            userID: userID,
            publication: publication,
            downloader: downloader,
            localImageSource: localImageSource,
            now: now(),
            onProgress: onProgress,
            onCheckpoint: { checkpointCards in
                try? publication.write {
                    try snapshotStore.save(ScreensaverSnapshot(generatedAt: clock(), userID: userID, cards: checkpointCards))
                }
            }
        )
        try Task.checkCancellation()
        let current = try? store.load()
        if current?.userID != userID || current?.cards != snapshotCards {
            try publication.write {
                try store.save(ScreensaverSnapshot(generatedAt: now(), userID: userID, cards: snapshotCards))
            }
        }
    }

    func removeSnapshot(unlessOwnedBy userID: Int64) throws {
        let previous = try? store.load()
        guard previous?.userID != userID else { return }
        try store.removeSnapshot()
        if let previous { try cache.retainLegacyAvatars(from: previous) }
    }

    func clear() throws {
        try store.delete()
    }

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    static func makeNetworkDownloader() -> ScreensaverAvatarCache.Downloader {
        { url in
            guard !Task.isCancelled else { return nil }
            if let data = await fetchOnce(url) { return data }
            guard !Task.isCancelled else { return nil }
            return await fetchOnce(url)
        }
    }

    private static func fetchOnce(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("StarcatScreensaver/1", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await downloadSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  data.count <= 2 * 1_024 * 1_024 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    /// 只复用 Kingfisher 里已经按屏保 URL（size/s=512）缓存、且像素够大的原图。
    static func makeLocalImageSource() -> ScreensaverAvatarCache.LocalImageSource {
        { url in
            AvatarCacheLoader.cachedImageData(for: url)
        }
    }
}
