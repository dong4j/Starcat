//
//  ScreensaverAvatarCache.swift
//  Starcat
//
//  主应用把 Owner 头像准备到屏保快照目录。.saver 不包含本文件，也不发起网络请求。
//

import AppKit
import Foundation

/// 为屏保快照准备本地头像文件，并按当前卡片集合 GC。
///
/// 关键约束：
/// - GitHub `s=512` 只缩小不放大，很多 Owner 原图只有几十到一百多 px；
/// - 能解码的图都留下，避免屏保格子永远停在字母；
/// - 已有短边 ≥ 200 的文件才跳过网络，不够大再尝试换更大的；
/// - 下载并发上限对齐 `AvatarCacheLoader`，避免上千 Owner 打爆 CDN。
struct ScreensaverAvatarCache: Sendable {
    typealias Downloader = @Sendable (URL) async -> Data?
    typealias LocalImageSource = @Sendable (URL) async -> Data?
    typealias ProgressHandler = @Sendable (Int, Int) -> Void
    typealias CheckpointHandler = @Sendable ([ScreensaverSnapshotCard]) -> Void

    private static let maximumResponseBytes = 2 * 1_024 * 1_024
    static let requestedPixelSize = 512
    /// 短边达到这个值就视为够用，不再为同一 Owner 打 GitHub。
    static let minimumReusablePixelSize = 200
    /// 上千 Owner 必须并行；8 路与导出头像加载器同一档。
    private static let downloadConcurrency = 8
    private static let failureRetryInterval: TimeInterval = 60 * 60

    let containerURL: URL

    private var directoryURL: URL {
        ScreensaverSharedConfiguration.avatarsDirectoryURL(containerURL: containerURL)
    }

    /// 每个账号只描述自己引用的公开头像。小尺寸原图同样算已取得，失败项到期后再试。
    private struct FetchRecord: Codable, Equatable {
        let source: URL?
        let hasImage: Bool
        let retryAfter: Date?

        func canReuse(source requested: URL?, fileExists: Bool, now: Date) -> Bool {
            guard source == requested, !hasImage || fileExists else { return false }
            if let retryAfter { return retryAfter > now }
            return hasImage == fileExists
        }
    }

    private typealias FetchHistory = [String: [String: FetchRecord]]
    private var historyURL: URL { directoryURL.appendingPathComponent(".fetch-history.json") }

    private struct Download: Sendable {
        let index: Int
        let source: URL
        let fileName: String
        let existingEdge: Int
    }

    init(containerURL: URL) {
        self.containerURL = containerURL
    }

    /// visualKey 映射为不可注入路径的稳定 PNG 文件名。
    static func fileName(visualKey: String) -> String {
        ScreensaverSharedConfiguration.avatarFileName(visualKey: visualKey)
    }

    /// 按账号更新头像引用，进度只涵盖联网补图。已撤销的发布不能再写文件或回收其它账号的缓存。
    func enrich(
        cards: [AmbientCardModel],
        userID: Int64,
        publication: ScreensaverPublication = ScreensaverPublication(),
        downloader: @escaping Downloader,
        localImageSource: LocalImageSource? = nil,
        now: Date = Date(),
        onProgress: ProgressHandler? = nil,
        onCheckpoint: CheckpointHandler? = nil
    ) async throws -> [ScreensaverSnapshotCard] {
        var history = loadHistory()
        let key = String(userID)
        let previous = history[key] ?? [:]
        var records: [String: FetchRecord] = [:]
        var results: [ScreensaverSnapshotCard] = []
        var pending: [Download] = []
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? [])
        try publication.write {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }

        // 先解析本地文件和应用内缓存。只有剩下的真实网络请求才进入进度分母。
        for (index, card) in cards.enumerated() {
            try Task.checkCancellation()
            let name = Self.fileName(visualKey: card.visualKey)
            let source = allowedDownloadURL(from: card.artworkURLString)
            let exists = files.contains(name)
            let prior = previous[name]
            if let prior, prior.canReuse(source: source, fileExists: exists, now: now) {
                records[name] = prior
            } else {
                let destination = directoryURL.appendingPathComponent(name)
                let existing = exists ? (try? Data(contentsOf: destination)) : nil
                let existingEdge = existing.flatMap(pixelEdge(of:)) ?? 0
                // 来源发生变化时保留旧图占位，但允许新来源较小的原图覆盖它。
                let sourceChanged = prior?.source.map { $0 != source } ?? false
                var edge = sourceChanged || prior?.retryAfter != nil ? 0 : existingEdge
                var hasImage = existingEdge > 0
                var retryAfter: Date?
                if let source, edge < Self.minimumReusablePixelSize {
                    if let local = await localImageSource?(source),
                       let localEdge = try storeImage(local, named: name, betterThan: edge, publication: publication) {
                        edge = localEdge
                        hasImage = true
                    }
                    if edge < Self.minimumReusablePixelSize {
                        pending.append(Download(index: index, source: source, fileName: name, existingEdge: edge))
                        retryAfter = .distantPast
                    }
                }
                records[name] = FetchRecord(source: source, hasImage: hasImage, retryAfter: retryAfter)
            }
            results.append(snapshotCard(card, imageFileName: records[name]?.hasImage == true ? name : nil))
        }

        func saveHistory() throws {
            guard history[key] != records else { return }
            history[key] = records
            let data = try JSONEncoder().encode(history)
            try publication.write { try data.write(to: historyURL, options: .atomic) }
        }
        // 先登记本账号的引用；即便中途切号，另一账号的 GC 也能认出已落盘的头像。
        try saveHistory()
        if !pending.isEmpty { onProgress?(0, pending.count) }
        try await withThrowingTaskGroup(of: (Download, Bool).self) { group in
            var iterator = pending.makeIterator()
            func enqueue() throws {
                try Task.checkCancellation()
                guard let next = iterator.next() else { return }
                group.addTask {
                    try Task.checkCancellation()
                    let data = await downloader(next.source)
                    try Task.checkCancellation()
                    let edge = try data.flatMap {
                        try storeImage($0, named: next.fileName, betterThan: next.existingEdge, publication: publication)
                    }
                    return (next, edge != nil)
                }
            }
            for _ in 0..<min(Self.downloadConcurrency, pending.count) { try enqueue() }
            var completed = 0
            while let (download, succeeded) = try await group.next() {
                try Task.checkCancellation()
                let hasImage = succeeded || results[download.index].imageFileName != nil
                records[download.fileName] = FetchRecord(
                    source: download.source, hasImage: hasImage,
                    retryAfter: succeeded ? nil : now.addingTimeInterval(Self.failureRetryInterval)
                )
                results[download.index] = snapshotCard(cards[download.index], imageFileName: hasImage ? download.fileName : nil)
                completed += 1
                onProgress?(completed, pending.count)
                if completed < pending.count && (completed == 1 || completed.isMultiple(of: 32)) {
                    try saveHistory()
                    onCheckpoint?(results)
                }
                try enqueue()
            }
        }
        try saveHistory()
        if previous != records || cards.isEmpty {
            let retained = Set(history.values.flatMap(\.keys))
            try prune(keeping: retained, publication: publication)
        }
        return results
    }

    private func loadHistory() -> FetchHistory {
        guard let data = try? Data(contentsOf: historyURL),
              let history = try? JSONDecoder().decode(FetchHistory.self, from: data) else { return [:] }
        return history
    }

    /// 老版本只有一份活动名单。首次跨号前记下其中已有的图片，下一账号整理缓存时仍可复用。
    func retainLegacyAvatars(from snapshot: ScreensaverSnapshot) throws {
        var history = loadHistory()
        let key = String(snapshot.userID)
        guard history[key] == nil else { return }
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? [])
        var retained: [String: FetchRecord] = [:]
        for card in snapshot.cards {
            let name = Self.fileName(visualKey: card.visualKey)
            if files.contains(name) { retained[name] = FetchRecord(source: nil, hasImage: true, retryAfter: nil) }
        }
        guard !retained.isEmpty else { return }
        history[key] = retained
        try JSONEncoder().encode(history).write(to: historyURL, options: .atomic)
    }

    private func snapshotCard(_ card: AmbientCardModel, imageFileName: String?) -> ScreensaverSnapshotCard {
        ScreensaverSnapshotCard(id: card.id, visualKey: card.visualKey, title: card.title, imageFileName: imageFileName)
    }

    /// CDN 返回较小原图也算成功，避免每次同步都重试一次永远无法放大的头像。
    private func storeImage(_ data: Data, named name: String, betterThan existing: Int,
                            publication: ScreensaverPublication) throws -> Int? {
        guard data.count <= Self.maximumResponseBytes, let png = pngData(from: data),
              let edge = pixelEdge(of: png) else { return nil }
        if edge > existing {
            // 单张写入失败沿用占位或原图，其它头像继续；撤销发布仍向上传播。
            let stored = try publication.write { (try? atomicWrite(png, to: directoryURL.appendingPathComponent(name))) != nil }
            guard stored else { return nil }
        }
        return max(existing, edge)
    }

    func clear() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func allowedDownloadURL(from rawValue: String?) -> URL? {
        guard let rawValue,
              let url = URL(string: rawValue),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil,
              let host = url.host?.lowercased(),
              host == "github.com" || host == "avatars.githubusercontent.com" else {
            return nil
        }
        // 与 App 内 RemoteAvatar 同一套 size / s 规则，避免列表 80px 的 cache key 被误当成屏保图。
        return GitHubAvatarURL.imageURL(
            from: rawValue,
            displayDiameter: CGFloat(Self.requestedPixelSize),
            displayScale: 1,
            minimumPixelSize: Self.requestedPixelSize,
            maximumPixelSize: Self.requestedPixelSize
        ) ?? url
    }

    private func pixelEdge(of data: Data) -> Int? {
        guard let image = NSImage(data: data),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return min(bitmap.pixelsWide, bitmap.pixelsHigh)
    }

    private func pngData(from data: Data) -> Data? {
        guard let image = NSImage(data: data),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func atomicWrite(_ data: Data, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        let temporaryURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporaryURL, options: [])
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(
                    destinationURL,
                    withItemAt: temporaryURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: temporaryURL, to: destinationURL)
            }
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
    }

    private func prune(keeping retainedFileNames: Set<String>, publication: ScreensaverPublication) throws {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where !retainedFileNames.contains(url.lastPathComponent) {
            // 大账号可能一次取消很多 Star，切号最多等当前这一个文件删除完。
            try publication.write { _ = try? fileManager.removeItem(at: url) }
        }
    }
}
