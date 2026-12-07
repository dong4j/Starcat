//
//  ScreensaverRefreshCoordinatorTests.swift
//  StarcatTests
//
//  屏保发布必须单飞：设置里点安装 / 同步完成不能叠两轮 GitHub 下载。
//

import AppKit
import Foundation
import Testing
@testable import Starcat

@MainActor
@Suite("ScreensaverRefreshCoordinator")
struct ScreensaverRefreshCoordinatorTests {
    @Test("并发 publishReady 只跑一轮 enrich")
    func overlappingPublishReadyRunsOnce() async throws {
        try await withTemporaryDirectory { directory in
            let store = ScreensaverSnapshotStore(containerURL: directory)
            let cache = ScreensaverAvatarCache(containerURL: directory)
            let downloader = CountingDownloader()
            let gate = PublishGate()
            let png = Self.makePNGData(dimension: 256)
            let coordinator = ScreensaverRefreshCoordinator(
                userIDProvider: { 99 },
                isEnabled: true,
                makePublisher: {
                    ScreensaverSnapshotPublisher(
                        loadCards: {
                            [
                                AmbientCardModel(
                                    id: "owner:apple",
                                    visualKey: "owner:apple",
                                    title: "apple",
                                    artworkURLString: "https://github.com/apple.png",
                                    subtitle: nil,
                                    metadata: [:]
                                )
                            ]
                        },
                        store: store,
                        cache: cache,
                        downloader: { url in
                            await downloader.record(url)
                            await gate.waitUntilReleased()
                            return png
                        }
                    )
                },
                bypassTestHostGate: true
            )

            let first = Task { await coordinator.publishReady() }
            try await Task.sleep(for: .milliseconds(50))
            let second = Task { await coordinator.publishReady() }
            await gate.release()
            await first.value
            await second.value

            #expect(await downloader.count == 1)
            #expect(try store.load().cards.first?.imageFileName != nil)
            // 等待排队的进度回调后仍须空闲，状态面板不能在完成后留下任务。
            for _ in 0..<10 { await Task.yield() }
            #expect(coordinator.avatarProgress == nil)
        }
    }

    private actor CountingDownloader {
        private(set) var count = 0

        func record(_ url: URL) {
            count += 1
            _ = url
        }
    }

    @Test("旧账号八个在途请求即使不响应取消，新账号也能发布，旧下载不会继续排队或写回")
    func accountChangeDoesNotWaitForOldDownloads() async throws {
        try await withTemporaryDirectory { directory in
            let account = ActiveAccount()
            let gate = PublishGate()
            let store = ScreensaverSnapshotStore(containerURL: directory)
            let image = Self.makePNGData(dimension: 80)
            let coordinator = ScreensaverRefreshCoordinator(userIDProvider: { account.id }, isEnabled: true) {
                let owner = account.id
                let cards = (0..<(owner == 1 ? 24 : 1)).map { index in
                    let name = "owner-\(owner)-\(index)"
                    return AmbientCardModel(id: name, visualKey: name, title: name,
                                            artworkURLString: "https://github.com/\(name).png", subtitle: nil, metadata: [:])
                }
                return ScreensaverSnapshotPublisher(loadCards: { cards }, store: store,
                                                    cache: ScreensaverAvatarCache(containerURL: directory), downloader: { _ in
                    if owner == 1 { await gate.waitUntilReleased() }
                    return image
                })
            }
            let first = Task { await coordinator.publishReady() }
            for _ in 0..<200 {
                if await gate.calls == 8 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await gate.calls == 8)
            coordinator.beginAccountChange(to: 2)
            #expect(!store.revision().exists)
            account.id = 2
            coordinator.finishAccountChange()
            // 走真实的账号交接入口，让后台调度自己发布；旧下载仍被测试闸门挂起。
            for _ in 0..<300 {
                if (try? store.load().cards.first?.imageFileName) != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect((try? store.load())?.userID == 2)
            #expect((try? store.load().cards.first?.imageFileName) != nil)
            await gate.release()
            await first.value
            #expect(await gate.calls == 8)
            #expect(try store.load().userID == 2)
            let folder = ScreensaverSharedConfiguration.avatarsDirectoryURL(containerURL: directory)
            let images = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".png") }
            #expect(images == [ScreensaverAvatarCache.fileName(visualKey: "owner-2-0")])
        }
    }

    @MainActor private final class ActiveAccount {
        var id: Int64 = 1
    }

    private actor PublishGate {
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private(set) var calls = 0

        func waitUntilReleased() async {
            calls += 1
            if released { return }
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }

        func release() {
            released = true
            for continuation in continuations { continuation.resume() }
            continuations.removeAll()
        }
    }

    private nonisolated static func makePNGData(dimension: Int) -> Data {
        let size = NSSize(width: dimension, height: dimension)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        let tiff = image.tiffRepresentation!
        let bitmap = NSBitmapImageRep(data: tiff)!
        return bitmap.representation(using: .png, properties: [:])!
    }

    private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("starcat-screensaver-coordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }
}
