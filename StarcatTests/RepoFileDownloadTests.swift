//
//  RepoFileDownloadTests.swift
//  StarcatTests
//
//  详情页按文件勾选下载：扁平 git tree → 嵌套节点、勾选传播、blob 落盘、路径穿越防护。
//

import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Starcat

@Suite("RepoFileTreeSessionCache")
struct RepoFileTreeSessionCacheTests {
    @Test("同提交并发请求只拉一棵树，普通重开命中缓存，强制刷新重新请求")
    func mergesRequestsAndRefreshes() async throws {
        let cache = RepoFileTreeSessionCache()
        let source = TreeRequestTestSource()
        let api = MockGitHubAPIClient()
        api.repositoryGitTreeHandler = { _, _, _ in try await source.fetch() }
        async let first = cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api, force: true)
        async let second = cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api, force: true)
        try await source.waitForCalls(1)
        // 两个调用都必须停在网络返回之前，才真正覆盖请求合并。
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.callCount == 1)
        await source.succeed()
        let results = try await (first, second)
        #expect(results.0.sha == results.1.sha)
        #expect(try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api).sha == results.0.sha)
        let refreshed = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api, force: true)
        }
        try await source.waitForCalls(2)
        await source.succeed()
        #expect(try await refreshed.value.sha != results.0.sha)
    }

    @Test("一个窗口取消不影响另一个，最后一个离开才停止请求")
    func consumerCancellation() async throws {
        let cache = RepoFileTreeSessionCache()
        let source = TreeRequestTestSource()
        let api = MockGitHubAPIClient()
        api.repositoryGitTreeHandler = { _, _, _ in try await source.fetch() }
        let first = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api, force: true)
        }
        try await source.waitForCalls(1)
        let second = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api, force: true)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.callCount == 1)
        first.cancel()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.cancelCount == 0)
        await source.succeed()
        #expect(try await second.value.sha == "tree-1")
        await #expect(throws: CancellationError.self) { try await first.value }

        let last = Task {
            try await cache.load(owner: "o", repo: "r", ref: "another", scope: "public", api: api)
        }
        try await source.waitForCalls(2)
        last.cancel()
        await #expect(throws: CancellationError.self) { try await last.value }
        #expect(await source.cancelCount == 1)
        let retry = Task {
            try await cache.load(owner: "o", repo: "r", ref: "another", scope: "public", api: api)
        }
        try await source.waitForCalls(3)
        await source.succeed()
        #expect(try await retry.value.sha == "tree-3")
    }

    @Test("切号拒绝不响应取消的迟到结果，新会话可以重试")
    func resetRejectsLateResponse() async throws {
        let cache = RepoFileTreeSessionCache()
        let source = TreeRequestTestSource(honorsCancellation: false)
        let api = MockGitHubAPIClient()
        api.repositoryGitTreeHandler = { _, _, _ in try await source.fetch() }
        let old = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "private", api: api)
        }
        try await source.waitForCalls(1)
        await cache.reset()
        await source.succeed()
        await #expect(throws: CancellationError.self) { try await old.value }
        let current = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "private", api: api)
        }
        try await source.waitForCalls(2)
        await source.succeed()
        #expect(try await current.value.sha == "tree-2")
    }

    @Test("凭据范围独立，共享失败后允许重新请求")
    func scopeIsolationAndRetry() async throws {
        let cache = RepoFileTreeSessionCache()
        let source = TreeRequestTestSource()
        let api = MockGitHubAPIClient()
        api.repositoryGitTreeHandler = { _, _, _ in try await source.fetch() }
        let publicTree = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api)
        }
        let privateTree = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "private", api: api)
        }
        try await source.waitForCalls(2)
        await source.fail()
        await #expect(throws: URLError.self) { try await publicTree.value }
        await #expect(throws: URLError.self) { try await privateTree.value }
        let retry = Task {
            try await cache.load(owner: "o", repo: "r", ref: "fixed", scope: "public", api: api)
        }
        try await source.waitForCalls(3)
        await source.succeed()
        #expect(try await retry.value.sha == "tree-3")
    }
}

/// 可控网络替身只暂停请求，不访问 GitHub；同时可模拟取消被传输层忽略。
private actor TreeRequestTestSource {
    private(set) var callCount = 0
    private(set) var cancelCount = 0
    private let honorsCancellation: Bool
    private var pending: [Int: CheckedContinuation<GitHubGitTreeDTO, Error>] = [:]

    init(honorsCancellation: Bool = true) {
        self.honorsCancellation = honorsCancellation
    }

    func fetch() async throws -> GitHubGitTreeDTO {
        callCount += 1
        let requestID = callCount
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled, honorsCancellation {
                    cancelCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    pending[requestID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel(requestID) }
        }
    }

    func waitForCalls(_ expected: Int) async throws {
        for _ in 0..<2_000 {
            if callCount >= expected { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(callCount >= expected)
    }

    func succeed() {
        let requests = pending
        pending = [:]
        for (requestID, continuation) in requests {
            continuation.resume(returning: GitHubGitTreeDTO(sha: "tree-\(requestID)", truncated: false, tree: []))
        }
    }

    func fail() {
        let requests = pending
        pending = [:]
        requests.values.forEach { $0.resume(throwing: URLError(.cannotConnectToHost)) }
    }

    private func cancel(_ requestID: Int) {
        guard honorsCancellation, let continuation = pending.removeValue(forKey: requestID) else { return }
        cancelCount += 1
        continuation.resume(throwing: CancellationError())
    }
}

@Suite("RepoFileTreeBuilder")
struct RepoFileTreeBuilderTests {

    @Test("根目录 README 按应用语言匹配，兼容常见文件名", arguments: [
        ("zh-Hans", "README_CN.md"),
        ("zh-Hans", "README_zh_CN.md"),
        ("zh-Hant", "README.zh-TW.md"),
        ("zh-Hant", "README_TW.md"),
        ("en", "readme.EN.MD"),
        ("ja", "README.ja.md"),
        ("pt-BR", "README.pt-BR.md"),
        ("pt-BR", "README.pt.md"),
    ])
    func matchesLocalizedRootReadme(localeIdentifier: String, fileName: String) {
        let roots = RepoFileTreeBuilder.build(from: [
            entry(path: "README.md", type: "blob", mode: "100644", sha: "default"),
            entry(path: fileName, type: "blob", mode: "100644", sha: "localized"),
            entry(path: "docs/" + fileName, type: "blob", mode: "100644", sha: "nested"),
        ])
        #expect(RepoFileTreeBuilder.preferredReadme(in: roots, locale: Locale(identifier: localeIdentifier))?.path == fileName)
    }

    @Test("README 回退只用根目录默认文件，不打开子目录或其它语言")
    func rootReadmeFallbackAndAbsence() {
        let entries = [
            entry(path: "docs/README.fr.md", type: "blob", mode: "100644", sha: "nested"),
            entry(path: "README_CN.md", type: "blob", mode: "100644", sha: "chinese"),
        ]
        let locale = Locale(identifier: "fr")
        #expect(RepoFileTreeBuilder.preferredReadme(in: RepoFileTreeBuilder.build(from: entries), locale: locale) == nil)
        let roots = RepoFileTreeBuilder.build(from: entries + [
            entry(path: "readme.MD", type: "blob", mode: "100644", sha: "default"),
        ])
        #expect(RepoFileTreeBuilder.preferredReadme(in: roots, locale: locale)?.path == "readme.MD")
        #expect(RepoFileTreeBuilder.preferredReadme(in: roots, locale: Locale(identifier: "zh-Hant"))?.path == "readme.MD")
    }

    @Test("扁平 tree 收成目录优先的嵌套节点，并跳过子模块和符号链接")
    func buildsNestedTreeAndSkipsSubmodules() throws {
        let entries = [
            entry(path: "README.md", type: "blob", mode: "100644", sha: "readme", size: 12),
            entry(path: "src", type: "tree", mode: "040000", sha: "srcdir"),
            entry(path: "src/main.swift", type: "blob", mode: "100644", sha: "main", size: 40),
            entry(path: "src/util.swift", type: "blob", mode: "100644", sha: "util", size: 8),
            entry(path: "vendor/lib", type: "commit", mode: "160000", sha: "sub"),
            entry(path: "link", type: "blob", mode: "120000", sha: "lnk", size: 20),
            entry(path: "secret/../passwd", type: "blob", mode: "100644", sha: "bad", size: 1),
        ]

        let roots = RepoFileTreeBuilder.build(from: entries)
        #expect(roots.map(\.name) == ["src", "README.md"])

        let src = try #require(roots.first)
        #expect(src.isDirectory)
        #expect(src.children?.map(\.name) == ["main.swift", "util.swift"])
        #expect(RepoFileTreeBuilder.descendantFilePaths(of: src) == ["src/main.swift", "src/util.swift"])
        #expect(!roots.contains { $0.name == "vendor" || $0.name == "link" || $0.name == "secret" })
    }

    @Test("搜索保留命中文件，目录名命中时留下整棵子树")
    func filtersByPath() throws {
        let roots = RepoFileTreeBuilder.build(from: [
            entry(path: "README.md", type: "blob", mode: "100644", sha: "r", size: 1),
            entry(path: "src", type: "tree", mode: "040000", sha: "d"),
            entry(path: "src/main.swift", type: "blob", mode: "100644", sha: "m", size: 1),
            entry(path: "src/util.swift", type: "blob", mode: "100644", sha: "u", size: 1),
            entry(path: "docs/guide.md", type: "blob", mode: "100644", sha: "g", size: 1),
        ])

        let files = RepoFileTreeBuilder.filtered(roots, matching: "main")
        #expect(files.map(\.name) == ["src"])
        #expect(files.first?.children?.map(\.name) == ["main.swift"])

        let folderHit = RepoFileTreeBuilder.filtered(roots, matching: "src")
        #expect(folderHit.map(\.name) == ["src"])
        #expect(folderHit.first?.children?.map(\.name) == ["main.swift", "util.swift"])
    }

    @Test("Folders 页只保留目录节点")
    func foldersOnlyDropsFiles() throws {
        let roots = RepoFileTreeBuilder.build(from: [
            entry(path: "README.md", type: "blob", mode: "100644", sha: "r", size: 1),
            entry(path: "src", type: "tree", mode: "040000", sha: "d"),
            entry(path: "src/main.swift", type: "blob", mode: "100644", sha: "m", size: 1),
            entry(path: "docs", type: "tree", mode: "040000", sha: "docs"),
            entry(path: "docs/guide.md", type: "blob", mode: "100644", sha: "g", size: 1),
        ])
        let folders = RepoFileTreeBuilder.foldersOnly(roots)
        #expect(folders.map(\.name) == ["docs", "src"])
        #expect(folders.allSatisfy { $0.isDirectory })
        #expect(folders.flatMap { $0.children ?? [] }.isEmpty)
    }

    @Test("勾选文件夹会选中全部子孙文件，再点一次清空")
    func togglingDirectorySelectsDescendants() throws {
        let roots = RepoFileTreeBuilder.build(from: [
            entry(path: "src", type: "tree", mode: "040000", sha: "d"),
            entry(path: "src/a.swift", type: "blob", mode: "100644", sha: "a", size: 1),
            entry(path: "src/b.swift", type: "blob", mode: "100644", sha: "b", size: 1),
            entry(path: "README.md", type: "blob", mode: "100644", sha: "r", size: 1),
        ])
        let src = try #require(roots.first)
        var selected: Set<String> = []

        RepoFileTreeBuilder.toggle(src, in: &selected)
        #expect(selected == ["src/a.swift", "src/b.swift"])
        #expect(RepoFileTreeBuilder.checkState(of: src, selected: selected) == .on)

        selected.insert("README.md")
        #expect(RepoFileTreeBuilder.checkState(of: src, selected: selected) == .on)

        selected.remove("src/b.swift")
        #expect(RepoFileTreeBuilder.checkState(of: src, selected: selected) == .mixed)

        RepoFileTreeBuilder.toggle(src, in: &selected)
        #expect(selected.contains("src/a.swift"))
        #expect(selected.contains("src/b.swift"))
        #expect(selected.contains("README.md"))
        #expect(RepoFileTreeBuilder.checkState(of: src, selected: selected) == .on)

        RepoFileTreeBuilder.toggle(src, in: &selected)
        #expect(!selected.contains("src/a.swift"))
        #expect(!selected.contains("src/b.swift"))
        #expect(selected.contains("README.md"))
    }

    private func entry(
        path: String,
        type: String,
        mode: String,
        sha: String,
        size: Int? = nil
    ) -> GitHubGitTreeEntryDTO {
        GitHubGitTreeEntryDTO(path: path, mode: mode, type: type, sha: sha, size: size, url: nil)
    }
}

@Suite("RepoFileTypeIcon")
struct RepoFileTypeIconTests {

    @Test("常见扩展名映射到对应类型图标，大小写不敏感")
    func mapsCommonExtensions() {
        #expect(RepoFileTypeIcon.iconSource(forFileName: "eslint.config.js") == .asset("javascript"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "main.SWIFT") == .asset("swift"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "README.md") == .business(.readme))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "logo.png") == .business(.image))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "dist.tar.gz") == .business(.fileArchive))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "alert.mp3") == .business(.audio))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "demo.mov") == .business(.video))
    }

    @Test("dotfile 取点号后的整段当扩展名，无扩展名走整名匹配")
    func mapsDotfilesAndBareNames() {
        #expect(RepoFileTypeIcon.iconSource(forFileName: ".gitignore") == .asset("git"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "Makefile") == .system("hammer.fill"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "Dockerfile") == .asset("docker"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "LICENSE") == .business(.license))
    }

    @Test("未知类型退回默认 doc 图标")
    func fallsBackToDefault() {
        #expect(RepoFileTypeIcon.iconSource(forFileName: "data.unknownext") == .business(.file))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "") == .business(.file))
    }

    @Test("特殊文档名称优先，但不能把同名源代码误识别为文档")
    func specialNamesAndCompoundExtensions() {
        #expect(RepoFileTypeIcon.iconSource(forFileName: "README.zh-CN.md") == .business(.readme))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "readme.swift") == .asset("swift"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "LICENSE.txt") == .business(.license))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "license.js") == .asset("javascript"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "CHANGELOG.md") == .business(.recentUpdate))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "todo.md") == .system("checklist"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "settings.gradle.kts") == .asset("kotlin"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "build.gradle") == .asset("gradle"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "package.json") == .asset("npm"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "file.json") == .asset("json"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "Dockerfile.md") == .asset("markdown"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: "gradle.properties") == .asset("gradle"))
        #expect(RepoFileTypeIcon.iconSource(forFileName: ".tool-versions") == .business(.general))
    }

    @MainActor
    @Test("所有引用的品牌图标都已内置在应用资源中")
    func assetsExist() {
        let assets = Set(RepoFileTypeIcon.technologyAssets.values).union(["git", "docker", "npm", "yarn", "gradle"])
        for asset in assets { #expect(NSImage(named: asset) != nil, "Missing asset: \(asset)") }
    }
}

@Suite("GitLFSPointer")
struct GitLFSPointerTests {
    @Test("标准 pointer 解析 oid 和 size")
    func parsesPointer() {
        let data = Data("""
        version https://git-lfs.github.com/spec/v1
        oid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393
        size 12345
        """.utf8)
        let pointer = GitLFSPointer.parse(data)
        #expect(pointer?.oid == "4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393")
        #expect(pointer?.size == 12345)
    }

    @Test("普通文本不是 LFS pointer")
    func rejectsPlainText() {
        #expect(GitLFSPointer.parse(Data("hello".utf8)) == nil)
        #expect(GitLFSPointer.parse(Data("version 1\noid sha256:abc\nsize 1".utf8)) == nil)
    }
}

@Suite("GitHubGitTreeDTO 解码")
struct GitHubGitTreeDTOTests {
    @Test("recursive tree 响应解码 truncated 与 blob size")
    func decodesTree() throws {
        let json = #"""
        {
            "sha": "abc123",
            "url": "https://api.github.com/repos/o/r/git/trees/abc123",
            "tree": [
                {
                    "path": "README.md",
                    "mode": "100644",
                    "type": "blob",
                    "sha": "def",
                    "size": 42,
                    "url": "https://api.github.com/repos/o/r/git/blobs/def"
                }
            ],
            "truncated": true
        }
        """#.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let dto = try decoder.decode(GitHubGitTreeDTO.self, from: json)
        #expect(dto.sha == "abc123")
        #expect(dto.truncated)
        #expect(dto.tree.count == 1)
        #expect(dto.tree[0].path == "README.md")
        #expect(dto.tree[0].size == 42)
    }
}

@Suite("RepoFileDownloader", .serialized)
struct RepoFileDownloaderTests {

    @Test("blob 200：按相对路径写入仓库子目录")
    func writesRelativePath() async throws {
        URLProtocolStub.reset()
        let payload = Data("hello files".utf8)
        URLProtocolStub.requestHandler = { request in
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, payload)
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("repo-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let downloader = RepoFileDownloader(
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: StubTokenProvider(token: "test-token")
        )
        let saved = try await downloader.download(
            owner: "octocat",
            repo: "Hello-World",
            sha: "abc",
            relativePath: "src/hello.txt",
            toRoot: root
        )
        #expect(saved.lastPathComponent == "hello.txt")
        #expect(try Data(contentsOf: saved) == payload)
        #expect(saved.path.hasSuffix("Hello-World/src/hello.txt"))
    }

    @Test("拒绝路径穿越")
    func rejectsTraversal() {
        let root = URL(fileURLWithPath: "/tmp")
        #expect(RepoFileDownloader.destinationURL(root: root, repoName: "repo", relativePath: "../secret") == nil)
        #expect(RepoFileDownloader.destinationURL(root: root, repoName: "repo/../x", relativePath: "a.swift") == nil)
        #expect(RepoFileTreeBuilder.isSafeRelativePath("src/../main.swift") == false)
    }

    @Test("blob 是 LFS pointer 时改走 batch 再写下真实内容")
    func resolvesLFSPointer() async throws {
        URLProtocolStub.reset()
        let oid = String(repeating: "ab", count: 32)
        let pointer = Data("""
        version https://git-lfs.github.com/spec/v1
        oid sha256:\(oid)
        size 5
        """.utf8)
        let payload = Data("hello".utf8)
        URLProtocolStub.requestHandler = { request in
            let url = request.url!
            if url.path.contains("/git/blobs/") {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, pointer)
            }
            if url.path.contains("/info/lfs/objects/batch") {
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.git-lfs+json")
                let json = """
                {"objects":[{"oid":"\(oid)","size":5,"actions":{"download":{"href":"https://media.example.test/lfs-object","header":{"Authorization":"RemoteAuth test"}}}}]}
                """
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }
            if url.host == "media.example.test" {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "RemoteAuth test")
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, payload)
            }
            Issue.record("unexpected URL \(url.absoluteString)")
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("repo-lfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let downloader = RepoFileDownloader(
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: StubTokenProvider(token: "test-token")
        )
        let saved = try await downloader.download(
            owner: "octocat",
            repo: "Hello-World",
            sha: "blob",
            relativePath: "weights.bin",
            toRoot: root
        )
        #expect(try Data(contentsOf: saved) == payload)
    }

    @Test("校验普通 blob 和 LFS 实物；内容变化后必须失败")
    func verifiesDownloadedContent() async throws {
        URLProtocolStub.reset()
        let payload = Data("verified content".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let pointer = Data("version https://git-lfs.github.com/spec/v1\noid sha256:\(digest)\nsize \(payload.count)\n".utf8)
        let sha = RepoFileDownloader.gitBlobSHA(pointer)
        URLProtocolStub.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, pointer)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("skill-verification-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try payload.write(to: file)
        let downloader = RepoFileDownloader(session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        #expect(try await downloader.verifyDownloadedFile(owner: "o", repo: "r", sha: RepoFileDownloader.gitBlobSHA(payload), fileURL: file))
        #expect(try await downloader.verifyDownloadedFile(owner: "o", repo: "r", sha: sha, fileURL: file))
        try Data("modified content".utf8).write(to: file)
        #expect(try await !downloader.verifyDownloadedFile(owner: "o", repo: "r", sha: sha, fileURL: file))
    }

    @Test("私仓凭据缺失时不匿名降级")
    func refusesMissingPrivateCredentials() async throws {
        URLProtocolStub.reset()
        let downloader = RepoFileDownloader(session: URLProtocolStub.ephemeralSession(), tokenProvider: RequiredFileToken())
        await #expect(throws: (any Error).self) {
            try await downloader.preview(owner: "o", repo: "private", sha: "blob", relativePath: "SKILL.md", hintedSize: nil)
        }
        #expect(URLProtocolStub.receivedRequests.isEmpty)
    }

    @Test("超过预览上限的文件不发起网络请求")
    func skipsLargePreview() async throws {
        URLProtocolStub.reset()
        URLProtocolStub.requestHandler = { request in
            Issue.record("preview should not fetch large files")
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        let downloader = RepoFileDownloader(
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: StubTokenProvider(token: "test-token")
        )
        let preview = try await downloader.preview(
            owner: "octocat",
            repo: "Hello-World",
            sha: "big",
            relativePath: "weights.bin",
            hintedSize: RepoFileDownloader.previewByteLimit + 1
        )
        #expect(preview == .tooLarge(byteCount: RepoFileDownloader.previewByteLimit + 1))
    }

    @Test("PNG 按魔数识别为图片，不被 NUL 判成 binary")
    func classifiesPNGAsImage() throws {
        let png = try #require(Self.onePixelPNG())
        let preview = RepoFileDownloader.classifyPreview(png)
        guard case .image(let data) = preview else {
            Issue.record("expected image, got \(String(describing: preview))")
            return
        }
        #expect(data == png)
    }

    @Test("含 NUL 的非图片仍是 binary")
    func classifiesNULPayloadAsBinary() {
        #expect(RepoFileDownloader.classifyPreview(Data([0x00, 0x01, 0x02, 0x03])) == .binary)
    }

    @Test("图片扩展名使用更大的预览上限")
    func imagePathUsesLargerPreviewLimit() {
        #expect(RepoFileDownloader.previewLimit(forPath: "banner.webp") == RepoFileDownloader.imagePreviewByteLimit)
        #expect(RepoFileDownloader.previewLimit(forPath: "src/main.swift") == RepoFileDownloader.previewByteLimit)
    }

    private static func onePixelPNG() -> Data? {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            return nil
        }
        return png
    }
}

/// 验证私仓下载器不会因为授权丢失而切换到匿名链路。
private struct RequiredFileToken: GitHubTokenProviding {
    var requiresAuthentication: Bool { true }
    func currentToken() async -> String? { nil }
}

@Suite("RepoFileBrowserViewModel")
@MainActor
struct RepoFileBrowserViewModelTests {
    @Test("失联仓库的文件窗口不请求目录树、分支或下载")
    func unavailableRepositorySkipsFileRequests() async throws {
        let database = try InMemoryDatabaseManager()
        try await database.insertRepoFixture(id: 123, owner: "o", name: "demo")
        let repository = GRDBRepoRepository(database: database)
        try await repository.updateAccessState(repoId: 123, state: .unavailable, reason: "404", checkedAt: .now)
        let source = try #require(try await repository.findById(123))
        let client = MockGitHubAPIClient()
        client.repoHandler = { _, _ in
            Issue.record("已确认失联的仓库不应再核验路径")
            throw NetworkError.notFound
        }
        let model = RepoFileBrowserViewModel(target: .init(repo: source), apiClient: client, source: source)
        await model.loadTree()
        await model.loadBranches()
        #expect(model.nodes.isEmpty && model.branches.isEmpty && !model.canDownload)
        #expect(model.phase == .failed(String.l10n("repo.files.error.notFound")))
    }


    @Test("首次自动阅读与下载勾选独立，刷新保留手动阅读，切分支重新选择 README",
          arguments: ["README_CN.md", "README.md"])
    func automaticallyPreviewsReadme(fileName: String) async throws {
        let mock = MockGitHubAPIClient()
        mock.repositoryGitTreeHandler = { _, _, ref in
            let readme = ref == "main" ? fileName : "README.md"
            return GitHubGitTreeDTO(sha: ref, truncated: false, tree: [
                readme, "CHANGELOG.md", "docs/README_CN.md",
            ].map { path in
                GitHubGitTreeEntryDTO(path: path, mode: "100644", type: "blob", sha: ref + path, size: 4, url: nil)
            })
        }
        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock, downloader: PreviewStubDownloader(preview: .text("# hi")),
            folderPicker: FixedFolderPicker(url: nil), treeCache: RepoFileTreeSessionCache(),
            locale: Locale(identifier: "zh-Hans")
        )
        defer { viewModel.stop() }
        await viewModel.loadTree()
        #expect(viewModel.previewedPath == fileName)
        #expect(viewModel.selectedCount == 0)
        for _ in 0..<50 {
            if viewModel.previewText != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(viewModel.previewText == "# hi")

        // 用户手动阅读与勾选后刷新，不能被默认 README 抢回选择。
        viewModel.reveal(try #require(RepoFileTreeBuilder.find(path: "CHANGELOG.md", in: viewModel.nodes)))
        viewModel.previewMode = .source
        viewModel.selectAll()
        let selected = viewModel.selectedPaths
        await viewModel.refreshTree()
        #expect(viewModel.previewedPath == "CHANGELOG.md")
        #expect(viewModel.previewMode == .source)
        #expect(viewModel.selectedPaths == selected)

        await viewModel.selectBranch("dev")
        #expect(viewModel.previewedPath == "README.md")
        #expect(viewModel.previewMode == .rendered)
        #expect(viewModel.selectedCount == 0)
    }

    @Test("只有子目录 README 时就绪但不自动预览")
    func missingRootReadmeLeavesPreviewIdle() async {
        let mock = MockGitHubAPIClient()
        mock.repositoryGitTreeHandler = { _, _, _ in
            GitHubGitTreeDTO(sha: "tree", truncated: false, tree: [
                GitHubGitTreeEntryDTO(path: "docs/README.md", mode: "100644", type: "blob", sha: "blob", size: 4, url: nil),
            ])
        }
        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock, downloader: PreviewStubDownloader(preview: .text("# hi")),
            folderPicker: FixedFolderPicker(url: nil), treeCache: RepoFileTreeSessionCache(),
            locale: Locale(identifier: "en")
        )
        await viewModel.loadTree()
        #expect(viewModel.phase == .ready)
        #expect(viewModel.previewedPath == nil)
        #expect(viewModel.preview == .idle)
        #expect(viewModel.selectedCount == 0)
    }

    @Test("Markdown 资源绑定树提交，源码切换不重新请求，过期失败回调被忽略")
    func markdownSnapshotAndModes() async throws {
        let source = "---\nname: guide\ndescription: >\n  Original metadata.\n---\n# Guide\n\n![Logo](../logo.png)"
        let mock = MockGitHubAPIClient()
        mock.repositoryLatestCommitHandler = { _, _, path, _ in
            GitHubCommitSummaryDTO(sha: path.isEmpty ? "tree-commit" : "old-file-commit",
                                   commit: GitHubCommitSummaryPayloadDTO(committer: nil, author: nil))
        }
        mock.repositoryGitTreeHandler = { _, _, ref in
            #expect(ref == "tree-commit")
            return GitHubGitTreeDTO(sha: "tree-object", truncated: false, tree: [
                GitHubGitTreeEntryDTO(path: "docs/guide.MD", mode: "100644", type: "blob",
                                     sha: "blob", size: 100, url: nil)
            ])
        }
        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "owner", name: "repo", fullName: "owner/repo", ref: "main"),
            apiClient: mock, downloader: PreviewStubDownloader(preview: .text(source)),
            folderPicker: FixedFolderPicker(url: nil), treeCache: RepoFileTreeSessionCache()
        )
        await viewModel.loadTree()
        viewModel.reveal(try #require(RepoFileTreeBuilder.find(path: "docs/guide.MD", in: viewModel.nodes)))
        for _ in 0..<100 {
            if case .ready = viewModel.markdown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .ready(let document) = viewModel.markdown else {
            Issue.record("Markdown document did not become ready")
            return
        }
        #expect(document.html.contains("https://raw.githubusercontent.com/owner/repo/tree-commit/logo.png"))
        #expect(document.html.contains("class=\"starcat-front-matter\""))
        #expect(viewModel.githubRawURL?.absoluteString.contains("/tree-commit/") == true)
        let revision = viewModel.previewRevision
        viewModel.previewMode = .source
        viewModel.previewMode = .rendered
        #expect(viewModel.previewRevision == revision)
        #expect(viewModel.markdown == .ready(document))
        viewModel.markdownFailed(documentID: "old-document")
        #expect(viewModel.markdown == .ready(document))
        viewModel.markdownFailed(documentID: document.id)
        if case .failed = viewModel.markdown {} else { Issue.record("Current failure must be surfaced") }
        #expect(viewModel.previewText == source)
        await viewModel.selectBranch("dev")
        #expect(viewModel.previewedPath == nil)
        #expect(viewModel.markdown == .idle)
    }

    @Test("loadTree 成功后可以勾选并下载到指定目录")
    func loadAndDownload() async throws {
        let mock = MockGitHubAPIClient()
        mock.repositoryGitTreeHandler = { _, _, ref in
            #expect(ref == "main")
            return GitHubGitTreeDTO(
                sha: "tree",
                truncated: false,
                tree: [
                    GitHubGitTreeEntryDTO(
                        path: "README.md",
                        mode: "100644",
                        type: "blob",
                        sha: "blob1",
                        size: 4,
                        url: nil
                    )
                ]
            )
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("repo-vm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock,
            downloader: InlineRepoFileDownloader(),
            folderPicker: FixedFolderPicker(url: root),
            treeCache: RepoFileTreeSessionCache()
        )
        await viewModel.loadTree()
        #expect(viewModel.nodes.map(\.name) == ["README.md"])

        viewModel.selectAll()
        #expect(viewModel.selectedCount == 1)
        viewModel.startDownload()
        try await waitUntilFinished(viewModel)

        if case .finished(let saved, let failed, let folder) = viewModel.phase {
            #expect(saved == 1)
            #expect(failed == 0)
            #expect(folder.lastPathComponent == "demo")
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("README.md").path))
        } else {
            Issue.record("expected finished phase, got \(String(describing: viewModel.phase))")
        }
    }

    @Test("切分支会按新 ref 重新拉树并清空勾选")
    func switchingBranchReloadsTree() async throws {
        let mock = MockGitHubAPIClient()
        mock.repositoryGitTreeHandler = { _, _, ref in
            let path = ref == "dev" ? "dev.md" : "README.md"
            return GitHubGitTreeDTO(
                sha: ref,
                truncated: false,
                tree: [
                    GitHubGitTreeEntryDTO(path: path, mode: "100644", type: "blob", sha: "s", size: 1, url: nil)
                ]
            )
        }
        mock.repositoryBranchesHandler = { _, _ in
            [GitHubRepoBranchDTO(name: "main"), GitHubRepoBranchDTO(name: "dev")]
        }

        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock,
            downloader: InlineRepoFileDownloader(),
            folderPicker: FixedFolderPicker(url: nil),
            treeCache: RepoFileTreeSessionCache()
        )
        await viewModel.loadTree()
        await viewModel.loadBranches()
        viewModel.selectAll()
        #expect(viewModel.selectedCount == 1)
        #expect(viewModel.nodes.map(\.name) == ["README.md"])

        await viewModel.selectBranch("dev")
        #expect(viewModel.currentRef == "dev")
        #expect(viewModel.nodes.map(\.name) == ["dev.md"])
        #expect(viewModel.selectedCount == 0)
        #expect(viewModel.branches == ["main", "dev"])
    }

    @Test("点文件会写入预览文本")
    func previewsSelectedFile() async throws {
        let mock = MockGitHubAPIClient()
        mock.repositoryGitTreeHandler = { _, _, _ in
            GitHubGitTreeDTO(
                sha: "tree",
                truncated: false,
                tree: [
                    GitHubGitTreeEntryDTO(
                        path: "README.md",
                        mode: "100644",
                        type: "blob",
                        sha: "blob1",
                        size: 4,
                        url: nil
                    )
                ]
            )
        }
        let viewModel = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock,
            downloader: PreviewStubDownloader(preview: .text("# hi")),
            folderPicker: FixedFolderPicker(url: nil),
            treeCache: RepoFileTreeSessionCache()
        )
        await viewModel.loadTree()
        let file = try #require(viewModel.nodes.first)
        viewModel.reveal(file)
        for _ in 0..<50 {
            if case .text = viewModel.preview { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(viewModel.previewedPath == "README.md")
        #expect(viewModel.preview == .text("# hi"))
    }

    @Test("同一仓库 ref 再次打开走缓存，刷新才重新拉树")
    func reusesCachedTreeUntilRefresh() async throws {
        let mock = MockGitHubAPIClient()
        let counter = TreeCallCounter()
        mock.repositoryGitTreeHandler = { _, _, _ in
            counter.count += 1
            return GitHubGitTreeDTO(
                sha: "tree-\(counter.count)",
                truncated: false,
                tree: [
                    GitHubGitTreeEntryDTO(
                        path: "README.md",
                        mode: "100644",
                        type: "blob",
                        sha: "blob1",
                        size: 4,
                        url: nil
                    )
                ]
            )
        }
        let cache = RepoFileTreeSessionCache()
        let first = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock,
            downloader: InlineRepoFileDownloader(),
            folderPicker: FixedFolderPicker(url: nil),
            treeCache: cache
        )
        await first.loadTree()
        #expect(counter.count == 1)

        let second = RepoFileBrowserViewModel(
            target: RepoFileBrowserTarget(owner: "o", name: "demo", fullName: "o/demo", ref: "main"),
            apiClient: mock,
            downloader: InlineRepoFileDownloader(),
            folderPicker: FixedFolderPicker(url: nil),
            treeCache: cache
        )
        await second.loadTree()
        #expect(counter.count == 1)
        #expect(second.nodes.map(\.name) == ["README.md"])

        await second.refreshTree()
        #expect(counter.count == 2)
    }

    private func waitUntilFinished(_ viewModel: RepoFileBrowserViewModel) async throws {
        for _ in 0..<50 {
            if case .finished = viewModel.phase { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("download did not finish")
    }
}

private final class TreeCallCounter: @unchecked Sendable {
    var count = 0
}

private struct FixedFolderPicker: RepoFileFolderPicking {
    let url: URL?
    @MainActor func pickFolder() -> URL? { url }
}

private struct InlineRepoFileDownloader: RepoFileDownloading {
    func download(
        owner: String,
        repo: String,
        sha: String,
        relativePath: String,
        toRoot root: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard let destination = RepoFileDownloader.destinationURL(
            root: root,
            repoName: repo,
            relativePath: relativePath
        ) else {
            throw RepoFileDownloadError.unsafePath
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("ok".utf8).write(to: destination)
        onProgress?(1)
        return destination
    }
}

private struct PreviewStubDownloader: RepoFileDownloading {
    let preview: RepoFilePreview

    func download(
        owner: String,
        repo: String,
        sha: String,
        relativePath: String,
        toRoot root: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        throw RepoFileDownloadError.emptyResponse
    }

    func preview(
        owner: String,
        repo: String,
        sha: String,
        relativePath: String,
        hintedSize: Int?
    ) async throws -> RepoFilePreview {
        preview
    }
}
