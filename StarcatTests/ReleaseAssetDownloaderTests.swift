//
//  ReleaseAssetDownloaderTests.swift
//  StarcatTests
//
//  HOM-47：Release 资产应用内下载单测。
//

import Foundation
import Synchronization
import Testing
@testable import Starcat

@Suite("ReleaseAssetDownloader", .serialized)
struct ReleaseAssetDownloaderTests {

    private func makeDownloader(token: String? = "test-token") -> ReleaseAssetDownloader {
        ReleaseAssetDownloader(
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: StubTokenProvider(token: token)
        )
    }

    private func sampleAsset(
        name: String = "app.zip",
        browser: String = "https://github.com/octocat/Hello-World/releases/download/v1/app.zip",
        api: String? = "https://api.github.com/repos/octocat/Hello-World/releases/assets/42"
    ) -> ReleaseAsset {
        ReleaseAsset(
            id: 42,
            name: name,
            contentType: "application/zip",
            size: 4,
            browserDownloadUrl: browser,
            apiUrl: api,
            downloadCount: 0,
            createdAt: nil
        )
    }

    @Test("browser URL 200：写入目标文件")
    func downloadViaBrowserURL() async throws {
        URLProtocolStub.reset()
        let payload = Data([0x50, 0x4B, 0x03, 0x04])
        URLProtocolStub.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, payload)
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("release-download-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }

        let downloader = makeDownloader()
        try await downloader.download(asset: sampleAsset(), to: destination)

        let saved = try Data(contentsOf: destination)
        #expect(saved == payload)
        #expect(URLProtocolStub.receivedRequests.count == 1)
        #expect(URLProtocolStub.receivedRequests[0].value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    }

    @Test("自动保存返回实际编号路径并保留同名文件和复合扩展名")
    func downloadsKeepExistingFiles() async throws {
        URLProtocolStub.reset()
        let payload = Data("new build".utf8)
        URLProtocolStub.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, payload)
        }

        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let original = directory.appendingPathComponent("app.tar.gz")
        let existingLink = directory.appendingPathComponent("app (1).tar.gz")
        let missing = directory.appendingPathComponent("missing")
        let oldPayload = Data("previous build".utf8)
        try oldPayload.write(to: original)
        try manager.createSymbolicLink(at: existingLink, withDestinationURL: missing)

        let downloader = makeDownloader()
        let asset = sampleAsset(name: "app.tar.gz")
        let first = try await downloader.downloadToDownloads(asset: asset, directory: directory)
        let second = try await downloader.downloadToDownloads(asset: asset, directory: directory)

        #expect(first.lastPathComponent == "app (2).tar.gz")
        #expect(second.lastPathComponent == "app (3).tar.gz")
        #expect(try Data(contentsOf: original) == oldPayload)
        #expect(try Data(contentsOf: first) == payload)
        #expect(try Data(contentsOf: second) == payload)
        #expect(try manager.destinationOfSymbolicLink(atPath: existingLink.path) == missing.path)
        #expect(try manager.contentsOfDirectory(atPath: directory.path).count == 4)
    }

    @Test("自动保存拒绝带路径分隔符的资源名称")
    func downloadsRejectPathComponents() async {
        let downloader = makeDownloader()
        await #expect(throws: ReleaseAssetDownloadError.moveFailed) {
            try await downloader.downloadToDownloads(asset: sampleAsset(name: "../app.zip"))
        }
    }

    @Test("browser 403 时 fallback 到 API URL + octet-stream Accept")
    func fallbackToAPIURL() async throws {
        URLProtocolStub.reset()
        let payload = Data("ok".utf8)
        let callCounter = LockedCallCounter()
        URLProtocolStub.requestHandler = { request in
            let callIndex = callCounter.next()
            let status = callIndex == 1 ? 403 : 200
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, callIndex == 1 ? Data() : payload)
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("release-download-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }

        let downloader = makeDownloader()
        try await downloader.download(asset: sampleAsset(), to: destination)

        #expect(callCounter.value == 2)
        #expect(URLProtocolStub.receivedRequests.count == 2)
        #expect(
            URLProtocolStub.receivedRequests[1].value(forHTTPHeaderField: "Accept") == "application/octet-stream"
        )
        let saved = try Data(contentsOf: destination)
        #expect(saved == payload)
    }

    @Test("全部数据源失败时抛错")
    func allSourcesFail() async {
        URLProtocolStub.reset()
        URLProtocolStub.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 404,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("release-download-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }

        let downloader = makeDownloader()
        await #expect(throws: ReleaseAssetDownloadError.self) {
            try await downloader.download(asset: sampleAsset(), to: destination)
        }
    }

    @Test("下载过程通过 onProgress 回传 0...1")
    func reportsProgress() async throws {
        URLProtocolStub.reset()
        let payload = Data(repeating: 0x41, count: 8_192)
        URLProtocolStub.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(payload.count)"]
            )!
            return (response, payload)
        }

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("release-download-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }

        let progressBox = LockedProgressBox()
        let downloader = makeDownloader()
        try await downloader.download(asset: sampleAsset(), to: destination) { fraction in
            progressBox.record(fraction)
        }

        #expect(progressBox.values.contains { $0 >= 0 })
        #expect(progressBox.values.last == 1)
        let saved = try Data(contentsOf: destination)
        #expect(saved == payload)
    }

    @Test("取消在途请求会停止传输，保留原文件且不再请求备用地址")
    func cancelInFlight() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingReleaseDownloadProtocol.self]
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let downloader = ReleaseAssetDownloader(session: session, tokenProvider: StubTokenProvider(token: nil))
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let existing = Data("previous build".utf8)
        try existing.write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }

        PendingReleaseDownloadProtocol.events.withLock { $0 = [] }
        let asset = sampleAsset()
        let transfer = Task { try await downloader.download(asset: asset, to: destination) }
        defer { transfer.cancel() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while PendingReleaseDownloadProtocol.events.withLock({ $0.isEmpty }) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(PendingReleaseDownloadProtocol.events.withLock { $0 } == ["start"])
        transfer.cancel()
        await #expect(throws: CancellationError.self) { try await transfer.value }
        #expect(PendingReleaseDownloadProtocol.events.withLock { $0 } == ["start", "stop"])
        #expect(try Data(contentsOf: destination) == existing)
    }
}

/// 保持请求在途，记录 URLSession 实际调用的停止事件，区别于只复位界面的取消。
private final class PendingReleaseDownloadProtocol: URLProtocol, @unchecked Sendable {
    static let events = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.events.withLock { $0.append("start") } }
    override func stopLoading() { Self.events.withLock { $0.append("stop") } }
}

private final class LockedProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Double] = []

    var values: [Double] {
        lock.withLock { recorded }
    }

    func record(_ value: Double) {
        lock.withLock { recorded.append(value) }
    }
}

private final class LockedCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
