//
//  GitHub Gist REST 合约与安全正文读取。所有请求绑定调用发起时的账号凭据。
//

import Foundation

/// 用于所有渠道的 Gist 标识。只接受 GitHub 链接或十六进制 ID，避免拼接任意请求路径。
struct GistID: Hashable, Sendable {
    let value: String

    init(_ input: String) throws {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier: String
        if let url = URL(string: input), url.scheme != nil {
            guard Self.isHTTPS(url, host: "gist.github.com") else { throw GistError.invalidID }
            let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
            guard (1...2).contains(parts.count), let last = parts.last else { throw GistError.invalidID }
            identifier = String(last)
        } else {
            identifier = input
        }
        guard (1...64).contains(identifier.utf8.count),
              identifier.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw GistError.invalidID }
        value = identifier.lowercased()
    }

    var url: URL { URL(string: "https://gist.github.com/\(value)")! }
    var path: String { "/gists/\(value)" }

    /// API 下发的 raw URL 只能读该 Gist 的文件，且不携带 OAuth/PAT 或 Cookie。
    func rawURL(_ input: String?) -> URL? {
        guard let input, let url = URL(string: input),
              Self.isHTTPS(url, host: "gist.githubusercontent.com")
        else { return nil }
        let path = url.path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.count >= 4, path[1].lowercased() == value, path[2] == "raw" else { return nil }
        return url
    }

    private static func isHTTPS(_ url: URL, host: String) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == host
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }
}

/// 区分可直接核验的 OAuth/Classic scope 与只能由实际接口裁决的细粒度凭据。
struct GistCredential: Equatable, Sendable {
    let accountID: Int64
    let token: String

    var isPAT: Bool { token.hasPrefix("ghp_") || token.hasPrefix("github_pat_") }
    var isFineGrained: Bool { token.hasPrefix("github_pat_") }
}

enum GistPermission: Equatable, Sendable {
    case granted
    case missingScope
    case serverChecked
}

struct GistIdentity: Sendable {
    let id: Int64
    let scopes: Set<String>?

    /// 缺响应头或使用细粒度权限时，读取成功无法证明拥有写权限。
    func permission(for credential: GistCredential) -> GistPermission {
        guard !credential.isFineGrained, let scopes else { return .serverChecked }
        return scopes.contains("gist") ? .granted : .missingScope
    }
}

enum GistCollection: String, CaseIterable, Sendable {
    case mine, starred

    var path: String { self == .mine ? "/gists" : "/gists/starred" }
}

/// 列表元数据和详情共用 GitHub 的对象模型，落库前剥离正文和历史。
struct GistDocument: Codable, Equatable, Sendable, Identifiable {
    struct Owner: Codable, Equatable, Sendable {
        let id: Int64
        let login: String
    }

    struct Revision: Codable, Equatable, Sendable {
        let version: String
    }

    let id: String
    let description: String?
    let `public`: Bool
    let owner: Owner?
    let updatedAt: String
    let truncated: Bool?
    var files: [String: GistFile]
    let history: [Revision]?

    var version: String? { history?.first?.version }
    var fileNames: [String] { files.keys.sorted() }
    var title: String {
        if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return description
        }
        return fileNames.first ?? "Gist"
    }
    var date: Date? { try? Date(updatedAt, strategy: .iso8601) }
    var url: URL? { (try? GistID(id))?.url }

    var metadata: Self {
        Self(id: id, description: description, public: `public`, owner: owner, updatedAt: updatedAt,
             truncated: truncated, files: files.mapValues(\.metadata), history: history.map { Array($0.prefix(1)) })
    }
}

/// 保留原始 URL 和截断标记，直到真正读取成功才允许正文参与复制或搜索。
struct GistFile: Codable, Equatable, Sendable {
    let type: String?
    let language: String?
    let rawUrl: String?
    let size: Int?
    let truncated: Bool?
    let content: String?
    let encoding: String?

    var metadata: Self {
        Self(type: type, language: language, rawUrl: rawUrl, size: size, truncated: truncated,
             content: nil, encoding: encoding)
    }

    var supportsText: Bool {
        let mime = type?.lowercased() ?? ""
        return encoding?.lowercased() != "base64"
            && !["image/", "audio/", "video/", "font/"].contains { mime.hasPrefix($0) }
            && !["application/octet-stream", "application/pdf", "application/zip"].contains(mime)
    }

    var completeText: String? {
        guard truncated != true, supportsText, let content, acceptsText(content) else { return nil }
        return content
    }

    func acceptsText(_ text: String) -> Bool {
        let count = text.utf8.count
        return count <= GistAPI.fileByteLimit && (size == nil || count == size)
            && !text.utf8.contains(0)
    }
}

/// 请求和领域边界只向上层传稳定错误类型，避免回显路径、GitHub 错误正文或本机资料。
enum GistError: Error, Equatable, Sendable {
    case invalidID, invalidResponse, unavailable, network, forbidden, missingScope, expired
    case accountChanged, notSignedIn, notOwner, busy, conflict, incomplete, fileUnavailable
    case invalidName, duplicateName, emptyFiles, fileTooLarge
    case rejected, localStorage, uncertainCreate, uncertainChange
    case rateLimited(TimeInterval)
}

/// 同域也可返回 30x。Gist REST 和 raw 均拒绝跳转，避免重放写入或向其它地址发送凭据。
final class GistNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// 单页及单个对象操作。缓存更新和所有权决策由共享 Gist 服务执行。
struct GistAPI: Sendable {
    /// GitHub 详情只内联单文件的前 1 MiB，完整 raw 内容可读取到 10 MiB。
    static let fileByteLimit = 10 * 1_024 * 1_024

    private let client: GitHubAPIClient
    private let rawSession: URLSession

    init(client: GitHubAPIClient? = nil, rawSession: URLSession? = nil) {
        if let client {
            self.client = client
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            self.client = GitHubAPIClient(session: URLSession(configuration: configuration))
        }
        self.rawSession = rawSession ?? URLSession(configuration: .ephemeral)
    }

    /// `/user` 的数字 ID 绑定账号。响应中的 scopes 才是已授予的权限。
    func identity(_ credential: GistCredential) async throws -> GistIdentity {
        struct User: Decodable { let id: Int64 }
        let (data, response) = try await request(path: "/user", credential: credential)
        let user = try decode(User.self, data)
        guard user.id == credential.accountID else { throw GistError.accountChanged }
        let scopes = response.value(forHTTPHeaderField: "X-OAuth-Scopes").map {
            Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        return GistIdentity(id: user.id, scopes: scopes)
    }

    func list(_ collection: GistCollection, page: Int, credential: GistCredential) async throws
        -> (documents: [GistDocument], next: Int?) {
        let (data, response) = try await request(
            path: collection.path, credential: credential,
            query: [.init(name: "per_page", value: "100"), .init(name: "page", value: String(page))]
        )
        let documents = try decode([GistDocument].self, data)
        guard documents.allSatisfy({ (try? GistID($0.id))?.value == $0.id }) else { throw GistError.invalidResponse }
        let header = response.value(forHTTPHeaderField: "Link")
        let next = LinkHeader.parse(header).nextPage
        guard next.map({ $0 == page + 1 }) ?? (header?.contains("rel=\"next\"") != true) else {
            throw GistError.invalidResponse
        }
        return (documents, next)
    }

    func detail(_ id: GistID, credential: GistCredential) async throws -> GistDocument {
        try await document(path: id.path, credential: credential, expectedID: id)
    }

    func create(_ payload: some Encodable & Sendable, credential: GistCredential) async throws -> GistDocument {
        try await document(method: "POST", path: "/gists", credential: credential, body: JSONEncoder().encode(payload))
    }

    func update(_ id: GistID, payload: some Encodable & Sendable, credential: GistCredential) async throws -> GistDocument {
        try await document(method: "PATCH", path: id.path, credential: credential,
                           body: JSONEncoder().encode(payload), expectedID: id)
    }

    func delete(_ id: GistID, credential: GistCredential) async throws {
        _ = try await request(method: "DELETE", path: id.path, credential: credential)
    }

    /// 仅在调用方已确认详情可访问时，404 才表示当前账号未 Star。
    func isStarred(_ id: GistID, credential: GistCredential) async throws -> Bool {
        do {
            _ = try await request(path: "\(id.path)/star", credential: credential)
            return true
        } catch GistError.unavailable {
            return false
        }
    }

    func setStarred(_ starred: Bool, id: GistID, credential: GistCredential) async throws {
        _ = try await request(method: starred ? "PUT" : "DELETE", path: "\(id.path)/star", credential: credential)
    }

    /// 按字节限制传输，并用 GitHub 报告的大小核验正文。拒绝部分响应和非 UTF-8 文件。
    func fileText(_ file: GistFile, id: GistID) async throws -> String {
        if let text = file.completeText { return text }
        guard file.supportsText, let url = id.rawURL(file.rawUrl) else { throw GistError.fileUnavailable }
        guard file.size.map({ (0...Self.fileByteLimit).contains($0) }) != false else { throw GistError.fileTooLarge }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        do {
            let (bytes, response) = try await rawSession.bytes(for: request, delegate: GistNoRedirect())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url
            else { throw GistError.fileUnavailable }
            guard response.expectedContentLength <= Self.fileByteLimit else { throw GistError.fileTooLarge }
            var data = Data()
            if let size = file.size { data.reserveCapacity(size) }
            for try await byte in bytes {
                guard data.count < Self.fileByteLimit else { throw GistError.fileTooLarge }
                data.append(byte)
            }
            guard let text = String(data: data, encoding: .utf8), file.acceptsText(text)
            else { throw GistError.fileUnavailable }
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as GistError {
            throw error
        } catch {
            throw GistError.fileUnavailable
        }
    }

    private func document(
        method: String = "GET", path: String, credential: GistCredential,
        body: Data? = nil, expectedID: GistID? = nil
    ) async throws -> GistDocument {
        let (data, _) = try await request(method: method, path: path, credential: credential, body: body)
        let document = try decode(GistDocument.self, data)
        guard let id = try? GistID(document.id), id.value == document.id,
              expectedID == nil || id == expectedID else { throw GistError.invalidResponse }
        return document
    }

    /// 401、限流与无权限彼此独立。错误正文只用于辨认 GitHub 的 secondary rate limit。
    private func request(
        method: String = "GET", path: String, credential: GistCredential,
        query: [URLQueryItem] = [], body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response) = try await client.gistRequest(
            method: method, path: path, query: query, body: body, token: credential.token
        )
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        let rate = RateLimitInfo.parse(response)
        let resetDelay = rate.isExhausted ? rate.retryAfter() : 0
        let rateDelay = retryAfter ?? (resetDelay > 0 ? resetDelay : 60)
        switch response.statusCode {
        case 200...299:
            return (data, response)
        case 401:
            throw GistError.expired
        case 429:
            throw GistError.rateLimited(rateDelay)
        case 403:
            struct Message: Decodable { let message: String }
            let isRateLimited = (try? decode(Message.self, data))?.message.localizedCaseInsensitiveContains("rate limit") == true
            if rate.isExhausted || retryAfter != nil || isRateLimited {
                throw GistError.rateLimited(rateDelay)
            }
            throw GistError.forbidden
        case 404, 410:
            throw GistError.unavailable
        case 400...499:
            throw GistError.rejected
        case 500...599:
            throw GistError.network
        default:
            throw GistError.invalidResponse
        }
    }

    private func decode<Result: Decodable>(_ type: Result.Type, _ data: Data) throws -> Result {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(type, from: data) }
        catch { throw GistError.invalidResponse }
    }
}
