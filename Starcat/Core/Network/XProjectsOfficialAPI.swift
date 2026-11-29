//
// X 官方 API 的公开客户端授权与公开时间线请求。X 凭据只用于固定的 X API 域名。
//

import CryptoKit
import Foundation
import Security

struct XProjectsOAuthCredential: Codable, Sendable {
    let clientID: String
    let accessToken: String
    let refreshToken: String
    let expiresAt: Date
}

enum XProjectsAuthorizationError: Error, Equatable {
    case configuration, callbackUnavailable, invalidCallback, expired, denied, connection, storage, revokeFailed
}

/// Each browser session owns its verifier and state. Validation happens before the one-time code leaves the Mac.
struct XProjectsOAuthAttempt: Sendable {
    let authorizationURL: URL
    let callback: URL
    let clientID: String
    let verifier: String
    let state: String
    let expiresAt: Date

    func authorizationCode(from url: URL, now: Date) throws -> String {
        guard now < expiresAt else { throw XProjectsAuthorizationError.expired }
        guard let received = URLComponents(url: url, resolvingAgainstBaseURL: false),
              received.fragment == nil, let parameters = received.queryItems,
              Set(parameters.map(\.name)).count == parameters.count else {
            throw XProjectsAuthorizationError.invalidCallback
        }
        var destination = received
        destination.query = nil
        let values = Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.value ?? "") })
        guard destination.url == callback, values["state"] == state else {
            throw XProjectsAuthorizationError.invalidCallback
        }
        if values["error"] == "access_denied" { throw XProjectsAuthorizationError.denied }
        guard values["error"] == nil, let code = values["code"], !code.isEmpty else {
            throw XProjectsAuthorizationError.invalidCallback
        }
        return code
    }
}

/// Unauthenticated OAuth exchanges and authenticated reads share a cookie-free transport without redirects.
struct XProjectsOfficialAPI: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    // X matches the registered redirect URI exactly, including the port.
    static let callback = URL(string: "http://127.0.0.1:51793/x-oauth-callback")!
    static let scopes = ["tweet.read", "users.read", "offline.access"]
    static let authorizationTimeout: TimeInterval = 10 * 60
    static let pageSize = 20
    private let transport: Transport
    private let now: @Sendable () -> Date

    init(transport: Transport? = nil, now: @escaping @Sendable () -> Date = Date.init) {
        if let transport {
            self.transport = transport
        } else {
            let session = Self.makeSession()
            self.transport = { try await session.data(for: $0) }
        }
        self.now = now
    }

    static func normalizedClientID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isWhitespace) else { return nil }
        return value
    }

    func beginAuthorization(clientID input: String) throws -> XProjectsOAuthAttempt {
        guard let clientID = Self.normalizedClientID(input) else { throw XProjectsAuthorizationError.configuration }
        let state = try Self.randomValue()
        let verifier = try Self.randomValue()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
        var components = URLComponents(url: AppEndpoints.XAPI.authorizationURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = Self.form([
            "response_type": "code", "client_id": clientID, "redirect_uri": Self.callback.absoluteString,
            "scope": Self.scopes.joined(separator: " "), "state": state,
            "code_challenge": challenge, "code_challenge_method": "S256"
        ])
        guard let url = components.url else { throw XProjectsAuthorizationError.configuration }
        return XProjectsOAuthAttempt(authorizationURL: url, callback: Self.callback, clientID: clientID, verifier: verifier,
                                     state: state, expiresAt: now().addingTimeInterval(Self.authorizationTimeout))
    }

    func exchange(_ callback: URL, attempt: XProjectsOAuthAttempt) async throws -> XProjectsOAuthCredential {
        let code = try attempt.authorizationCode(from: callback, now: now())
        return try await token(clientID: attempt.clientID, fields: [
            "grant_type": "authorization_code", "code": code,
            "redirect_uri": attempt.callback.absoluteString, "code_verifier": attempt.verifier
        ])
    }

    func refresh(_ credential: XProjectsOAuthCredential) async throws -> XProjectsOAuthCredential {
        try await token(clientID: credential.clientID, fields: [
            "grant_type": "refresh_token", "refresh_token": credential.refreshToken
        ])
    }

    func revoke(_ credential: XProjectsOAuthCredential) async throws {
        async let refreshRevoked = revoke(token: credential.refreshToken, clientID: credential.clientID)
        async let accessRevoked = revoke(token: credential.accessToken, clientID: credential.clientID)
        let results = await (refreshRevoked, accessRevoked)
        guard results.0, results.1 else { throw XProjectsAuthorizationError.revokeFailed }
    }

    /// A user-context token may have access to protected accounts. Only explicitly public authors enter this cache.
    func publicAccount(_ handle: String, token: String) async throws -> XProjectsAccount {
        guard XProjectsContract.isHandle(handle) else { throw XProjectsFollowingError.invalidHandle }
        let result: Envelope<User, EmptyMeta> = try await read(
            AppEndpoints.XAPI.Paths.userByUsername(handle),
            query: ["user.fields": "protected,profile_image_url"], token: token
        )
        guard let user = result.data, XProjectsContract.isID(user.id),
              user.username.lowercased() == handle.lowercased() else { throw XProjectsFollowingError.unavailable }
        guard !user.protected else { throw XProjectsFollowingError.protected }
        return XProjectsAccount(id: user.id, handle: user.username, profileImageURL: user.profileImageUrl)
    }

    /// Exactly one page per explicit action. Latest and history each pass their own upstream cursor.
    func timeline(for account: XProjectsAccount, sinceID: String?, cursor: String?, token: String) async throws -> Timeline {
        guard XProjectsContract.isID(account.id) else { throw XProjectsFollowingError.unavailable }
        var query = [
            "max_results": "\(Self.pageSize)", "exclude": "retweets,replies",
            "post.fields": "created_at,entities,note_post,text"
        ]
        query["since_id"] = sinceID
        query["pagination_token"] = cursor
        let result: Envelope<[Post], TimelineMeta> = try await read(
            AppEndpoints.XAPI.Paths.userPosts(account.id), query: query, token: token
        )
        guard let meta = result.meta, meta.resultCount == (result.data?.count ?? 0),
              (0...Self.pageSize).contains(meta.resultCount),
              meta.nextToken == nil || (meta.nextToken != cursor && meta.nextToken?.isEmpty == false) else {
            throw XProjectsFollowingError.unavailable
        }
        let dates = LinuxDoTimestampParser()
        let posts = try (result.data ?? []).map { post in
            guard XProjectsContract.isID(post.id), post.authorId == nil || post.authorId == account.id,
                  let publishedAt = dates.parse(post.createdAt) else { throw XProjectsFollowingError.unavailable }
            let expanded = (post.notePost?.entities?.urls ?? []) + (post.entities?.urls ?? [])
            return XProjectsPost(id: post.id, publishedAt: publishedAt, text: [post.notePost?.text, post.text].compactMap { $0 },
                                 expandedURLs: expanded.compactMap(\.expandedUrl))
        }
        return Timeline(posts: posts, nextToken: meta.nextToken)
    }

    struct Timeline: Sendable {
        let posts: [XProjectsPost]
        let nextToken: String?
    }

    private struct TimelineMeta: Decodable {
        let resultCount: Int
        let nextToken: String?
    }

    private struct User: Decodable {
        let id: String
        let username: String
        let protected: Bool
        /// `convertFromSnakeCase` 会把 `profile_image_url` 收成 `profileImageUrl`，不是 `profileImageURL`。
        let profileImageUrl: String?
    }

    private struct Post: Decodable {
        struct Entities: Decodable {
            struct Link: Decodable {
                let expandedUrl: String?
            }
            let urls: [Link]?
        }
        struct Note: Decodable {
            let text: String?
            let entities: Entities?
        }
        let id: String
        let authorId: String?
        let createdAt: String
        let text: String?
        let entities: Entities?
        let notePost: Note?
    }

    private struct EmptyMeta: Decodable {}

    private struct Envelope<Payload: Decodable, Meta: Decodable>: Decodable {
        let data: Payload?
        let meta: Meta?
        let errors: [Problem]?
    }

    private struct Problem: Decodable {
        let type: String?
        let title: String?
        let error: String?
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String
        let expiresIn: Int
        let tokenType: String
        let scope: String?
    }

    private func token(clientID: String, fields: [String: String]) async throws -> XProjectsOAuthCredential {
        let request = formRequest(AppEndpoints.XAPI.Paths.token, fields: fields.merging(["client_id": clientID]) { value, _ in value })
        let (data, http) = try await send(request)
        let problem = try? Self.decoder().decode(Problem.self, from: data)
        if problem?.error == "invalid_grant" { throw XProjectsFollowingError.authorizationRequired }
        guard http.statusCode == 200, let body = try? Self.decoder().decode(TokenResponse.self, from: data),
              !body.accessToken.isEmpty, !body.refreshToken.isEmpty, body.expiresIn > 0,
              body.tokenType.lowercased() == "bearer",
              body.scope.map({ Set($0.split(separator: " ").map(String.init)).isSuperset(of: Self.scopes) }) != false else {
            throw XProjectsAuthorizationError.connection
        }
        return XProjectsOAuthCredential(clientID: clientID, accessToken: body.accessToken, refreshToken: body.refreshToken,
                                        expiresAt: now().addingTimeInterval(TimeInterval(body.expiresIn)))
    }

    private func revoke(token: String, clientID: String) async -> Bool {
        let request = formRequest(AppEndpoints.XAPI.Paths.revoke, fields: ["token": token, "client_id": clientID])
        guard let (data, http) = try? await send(request), (200..<300).contains(http.statusCode) else { return false }
        return data.isEmpty || (try? JSONDecoder().decode(Bool.self, from: data)) == true
    }

    private func read<Payload: Decodable, Meta: Decodable>(_ path: String, query: [String: String],
                                                           token: String) async throws -> Envelope<Payload, Meta> {
        let url = AppEndpoints.XAPI.url(path).appending(queryItems: query.sorted(by: { $0.key < $1.key }).map {
            URLQueryItem(name: $0.key, value: $0.value)
        })
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, http) = try await send(request)
        let decoder = Self.decoder()
        let payload = try? decoder.decode(Envelope<Payload, Meta>.self, from: data)
        let problem = payload?.errors?.first ?? (try? decoder.decode(Problem.self, from: data))
        let reason = "\(problem?.type ?? "") \(problem?.title ?? "")".lowercased()
        if http.statusCode == 402 || reason.contains("usage-capped") || reason.contains("usagecap") || reason.contains("credit") {
            throw XProjectsFollowingError.quota
        }
        if http.statusCode == 401 { throw XProjectsFollowingError.authorizationRequired }
        if http.statusCode == 429 {
            let reset = http.value(forHTTPHeaderField: "x-rate-limit-reset").flatMap(Double.init)
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            throw XProjectsFollowingError.rateLimited(retryAt: reset.map(Date.init(timeIntervalSince1970:))
                ?? retryAfter.map { now().addingTimeInterval($0) })
        }
        if path.hasPrefix(AppEndpoints.XAPI.Paths.userLookupRoot), http.statusCode == 404 || reason.contains("resource-not-found") {
            throw XProjectsFollowingError.notFound
        }
        guard http.statusCode == 200, let payload, payload.errors?.isEmpty != false else {
            throw XProjectsFollowingError.unavailable
        }
        return payload
    }

    private func formRequest(_ path: String, fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: AppEndpoints.XAPI.url(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form(fields).utf8)
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response) = try await transport(request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw XProjectsFollowingError.unavailable }
        return (data, http)
    }

    private static func form(_ fields: [String: String]) -> String {
        let characters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: characters) ?? "")"
        }.joined(separator: "&")
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static func randomValue() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw XProjectsAuthorizationError.connection
        }
        return Data(bytes).base64URLEncodedString()
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
