//
//  Gist REST 与候选凭据验证的本地 fixture。所有 HTTP 请求均由测试 URLProtocol 拦截。
//

import Foundation
import Testing
@testable import Starcat

/// 使用测试专用 scheme provider，避免与 GitHubAPIClientTests 的全局 stub 共享状态。
final class GistFixtureProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])

    static func api(handler: @escaping Handler) -> GistAPI {
        let host = "\(UUID().uuidString.lowercased()).fixture"
        handlers.withLock { $0[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        let session = URLSession(configuration: configuration)
        return GistAPI(client: GitHubAPIClient(baseURL: URL(string: "https://\(host)")!, session: session))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try #require(request.url)
            let handler = try #require(Self.handlers.withLock { $0[url.host ?? ""] })
            var captured = request
            if let stream = request.httpBodyStream, request.httpBody == nil {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count < 0 { throw URLError(.cannotDecodeRawData) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                captured.httpBody = data
            }
            let (status, headers, body) = try handler(captured)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

import os

/// 模拟 GitHub 在详情内截断但允许从 raw 读取的文件，无需真实账号或网络。
private final class GistLargeRawFixture: URLProtocol, @unchecked Sendable {
    static let content = String(repeating: "a", count: 1_048_577)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "gist.githubusercontent.com",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!request.httpShouldHandleCookies)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.content.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Gist REST 与授权 fixture")
struct GistAPITests {
    static let credential = GistCredential(accountID: 7, token: "gho_fixture")

    @Test("核对认证账号和实际授权，不把缺少响应头当成已授权")
    func identity() async throws {
        let api = GistFixtureProtocol.api { request in
            #expect(request.url?.path == "/user")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer gho_fixture")
            return (200, ["X-OAuth-Scopes": " user, public_repo, gist "], Data(#"{"id":7}"#.utf8))
        }
        let identity = try await api.identity(Self.credential)
        #expect(identity.permission(for: Self.credential) == .granted)
        #expect(identity.permission(for: .init(accountID: 7, token: "github_pat_fixture")) == .serverChecked)
        #expect(GistIdentity(id: 7, scopes: ["user"]).permission(for: Self.credential) == .missingScope)
        #expect(GistIdentity(id: 7, scopes: nil).permission(for: Self.credential) == .serverChecked)
        await #expect(throws: GistError.accountChanged) {
            _ = try await api.identity(.init(accountID: 17, token: Self.credential.token))
        }
    }

    @Test("401、403、限流与不可访问使用独立状态")
    func errors() async throws {
        let examples: [(Int, [String: String], String, GistError)] = [
            (401, [:], "", .expired),
            (403, ["X-RateLimit-Remaining": "1"], #"{"message":"Forbidden"}"#, .forbidden),
            (403, ["X-RateLimit-Remaining": "0"], "", .rateLimited(60)),
            (403, ["X-RateLimit-Remaining": "12"], #"{"message":"You have exceeded a secondary rate limit"}"#,
             .rateLimited(60)),
            (403, ["Retry-After": "18"], "", .rateLimited(18)),
            (429, ["Retry-After": "24"], "", .rateLimited(24)),
            (404, [:], "", .unavailable),
        ]
        let identifier = try GistID("123")
        for (status, headers, body, error) in examples {
            let api = GistFixtureProtocol.api { _ in (status, headers, Data(body.utf8)) }
            await #expect(throws: error) { _ = try await api.detail(identifier, credential: Self.credential) }
        }
    }

    @Test("分页取 Link，空结果仍与未同步区别")
    func pagination() async throws {
        let api = GistFixtureProtocol.api { request in
            #expect(request.url?.path == "/gists/starred")
            let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "page" })?.value
            let headers = page == "1" ? ["Link": #"<https://api.github.com/gists/starred?page=2>; rel="next""#] : [:]
            return (200, headers, Data("[]".utf8))
        }
        let first = try await api.list(.starred, page: 1, credential: Self.credential)
        let last = try await api.list(.starred, page: 2, credential: Self.credential)
        #expect(first.next == 2)
        #expect(last.next == nil && last.documents.isEmpty)
    }

    @Test("只接受规范 Gist 链接、ID 与同 Gist 的可信 raw 地址")
    func linksAndPartialText() throws {
        let id = try GistID("https://gist.github.com/fixture/ABC123#file-demo")
        #expect(id.value == "abc123")
        #expect(throws: GistError.invalidID) { try GistID("https://gist.github.com.evil.test/abc123") }
        #expect(throws: GistError.invalidID) { try GistID("https://gist.github.com/user/abc123/revisions") }
        #expect(id.rawURL("https://gist.githubusercontent.com/fixture/abc123/raw/version/demo") != nil)
        #expect(id.rawURL("https://gist.githubusercontent.com/fixture/def456/raw/version/demo") == nil)
        #expect(id.rawURL("https://gist.githubusercontent.com:9443/fixture/abc123/raw/version/demo") == nil)
        let partial = GistFile(type: "text/plain", language: nil, rawUrl: nil, size: 5,
                               truncated: true, content: "12", encoding: nil)
        #expect(partial.completeText == nil)
        #expect(!partial.acceptsText("hello\0"))
        #expect(partial.acceptsText("hello"))
    }

    @Test("超过 GitHub 内联阈值的文本可完整读取，超过 raw 上限的文件引导到原页")
    func largeTruncatedFile() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GistLargeRawFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = GistAPI(rawSession: session)
        let id = try GistID("abc123")
        let raw = "https://gist.githubusercontent.com/fixture/abc123/raw/revision/large.txt"
        let file = GistFile(type: "text/plain", language: nil, rawUrl: raw, size: 1_048_577,
                            truncated: true, content: "partial", encoding: nil)
        let text = try await api.fileText(file, id: id)
        #expect(text == GistLargeRawFixture.content)
        let oversized = GistFile(type: "text/plain", language: nil, rawUrl: raw, size: 10 * 1_024 * 1_024 + 1,
                                 truncated: true, content: nil, encoding: nil)
        await #expect(throws: GistError.fileTooLarge) { _ = try await api.fileText(oversized, id: id) }
    }
}
