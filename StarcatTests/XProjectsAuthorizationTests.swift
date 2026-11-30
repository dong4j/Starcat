//
// Verify the X public-client OAuth and timeline contract without real credentials or paid traffic.
//

import CryptoKit
import Foundation
import Testing
@testable import Starcat

@MainActor @Suite
struct XProjectsAuthorizationTests {
    @Test func pkceAndExactCallbackAreCheckedBeforeTokenExchange() async throws {
        let fixture = XHTTPFixture()
        let api = XProjectsOfficialAPI(transport: { try await fixture.send($0) })
        let attempt = try api.beginAuthorization(clientID: " test+client\n")
        let parameters = try #require(URLComponents(url: attempt.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(attempt.authorizationURL.host == "x.com")
        #expect(parameters.first { $0.name == "client_id" }?.value == "test+client")
        #expect(parameters.first { $0.name == "redirect_uri" }?.value == "http://127.0.0.1:51793/x-oauth-callback")
        #expect(parameters.first { $0.name == "scope" }?.value == "tweet.read users.read offline.access")
        #expect(parameters.first { $0.name == "code_challenge_method" }?.value == "S256")
        let challenge = Data(SHA256.hash(data: Data(attempt.verifier.utf8))).base64URLEncodedString()
        #expect(parameters.first { $0.name == "code_challenge" }?.value == challenge)
        #expect(attempt.state != attempt.verifier)
        #expect(throws: XProjectsAuthorizationError.configuration) {
            try api.beginAuthorization(clientID: " \n ")
        }
        let redirect = XProjectsOfficialAPI.callback.absoluteString
        let wrongRoutes = [
            "http://127.0.0.1:51794/x-oauth-callback?state=\(attempt.state)&code=abc",
            "\(redirect)?state=wrong&code=abc",
            "\(redirect)?state=\(attempt.state)&state=\(attempt.state)&code=abc"
        ]
        for route in wrongRoutes {
            await #expect(throws: XProjectsAuthorizationError.invalidCallback) { try await api.exchange(URL(string: route)!, attempt: attempt) }
        }
        let denied = URL(string: "\(redirect)?state=\(attempt.state)&error=access_denied")!
        await #expect(throws: XProjectsAuthorizationError.denied) { try await api.exchange(denied, attempt: attempt) }
        #expect(throws: XProjectsAuthorizationError.expired) {
            try attempt.authorizationCode(from: denied, now: attempt.expiresAt)
        }
        #expect(await fixture.requests.isEmpty)

        await fixture.enqueue("/2/oauth2/token", XHTTPFixture.tokenReply)
        let granted = URL(string: "\(redirect)?state=\(attempt.state)&code=hello%26plus%2B")!
        let credential = try await api.exchange(granted, attempt: attempt)
        #expect(credential.accessToken == "fixture-access")
        let request = try #require(await fixture.requests.first)
        #expect(request.url?.host == "api.x.com" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let form = try #require(fields(request))
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "hello&plus+")
        #expect(form["client_id"] == "test+client")
        #expect(form["code_verifier"] == attempt.verifier)
        #expect(form["redirect_uri"] == redirect)
        #expect(form["client_secret"] == nil)
    }

    @Test func cancelIgnoresStaleBrowserCallbackAndDisconnectClearsOnlyX() async throws {
        let test = try StatusSetup()
        defer { test.cleanup() }
        try test.keychain.storeGithubToken("fixture-github")
        #expect(test.model.status == .unconfigured)
        #expect(test.model.canConnect)
        test.model.connect(clientID: "first-draft")
        #expect(test.model.status == .connecting)
        let stale = try #require(test.browser.completion)
        let staleURL = try test.browser.callback()
        test.model.cancel()
        #expect(test.model.status == .unconfigured)
        #expect(test.model.clientID.isEmpty)
        test.model.connect(clientID: " test ")
        stale(.success(staleURL))
        #expect(test.model.status == .connecting)
        #expect(try test.keychain.loadXProjectsCredential() == nil)
        await test.http.enqueue("/2/oauth2/token", XHTTPFixture.tokenReply)
        test.browser.completion?(.success(try test.browser.callback()))
        for _ in 0..<100 where test.model.isConnecting { try await Task.sleep(for: .milliseconds(5)) }
        #expect(test.model.status == .enabled)
        #expect(test.model.clientID == "test")
        #expect(try test.keychain.loadXProjectsCredential() != nil)
        #expect(await test.http.requests.compactMap { $0.url?.path } == ["/2/oauth2/token"])

        await test.http.enqueue("/2/oauth2/revoke", .init(500, "{}"))
        await test.http.enqueue("/2/oauth2/revoke", .init(200, "true"))
        await test.model.disconnect()
        #expect(test.model.status == .disconnected)
        #expect(test.model.error == .revokeFailed)
        #expect(try test.keychain.loadXProjectsCredential() == nil)
        #expect(try test.keychain.loadGithubToken() == "fixture-github")
        let reopened = XProjectsAuthorization(api: test.api, keychain: test.keychain, defaults: test.defaults)
        reopened.restore()
        #expect(reopened.status == .disconnected)
        #expect(reopened.clientID == "test")
        let revokes = await test.http.requests.filter { $0.url?.path == "/2/oauth2/revoke" }
        #expect(Set(revokes.compactMap { fields($0)?["token"] }) == ["fixture-access", "fixture-refresh"])
    }

    @Test func failedReplacementKeepsExistingConnectionAndQuotaIdentity() async throws {
        let test = try StatusSetup()
        defer { test.cleanup() }
        try test.seed(expiresAt: Date().addingTimeInterval(3600))
        test.model.restore()
        test.model.setReadingEnabled(true)

        await test.http.enqueue(AppEndpoints.XAPI.Paths.token, .init(400, "{}"))
        test.model.connect(clientID: "replacement")
        #expect(test.model.clientID == "test")
        test.browser.completion?(.success(try test.browser.callback()))
        for _ in 0..<100 where test.model.isConnecting { try await Task.sleep(for: .milliseconds(5)) }

        #expect(test.model.error == .connection)
        #expect(test.model.status == .enabled)
        #expect(test.model.clientID == "test")
        #expect(try await test.model.withAccess { _, token in token } == "old-access")
        let submitted = try #require(await test.http.requests.first)
        #expect(fields(submitted)?["client_id"] == "replacement")

        let reopened = XProjectsAuthorization(api: test.api, keychain: test.keychain, defaults: test.defaults)
        reopened.restore()
        #expect(reopened.clientID == "test")
        #expect(reopened.status == .enabled)
    }

    @Test func loopbackReportsTheSavedAuthorizationOutcome() async throws {
        let test = try StatusSetup()
        var opened: URL?
        let browser = XProjectsLoopbackAuthenticationSession {
            opened = $0
            return true
        }
        let model = XProjectsAuthorization(api: test.api, browser: browser, keychain: test.keychain, defaults: test.defaults)
        let session = URLSession(configuration: .ephemeral)
        defer {
            model.cancel()
            session.invalidateAndCancel()
            test.cleanup()
        }

        func beginCallback(clientID: String, result: URLQueryItem) async throws -> URL {
            opened = nil
            model.connect(clientID: clientID)
            for _ in 0..<100 where opened == nil && model.isConnecting { try await Task.sleep(for: .milliseconds(5)) }
            let authorizationURL = try #require(opened)
            let state = try #require(URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "state" })
            return XProjectsOfficialAPI.callback.appending(queryItems: [state, result])
        }

        let code = URLQueryItem(name: "code", value: "fixture-browser-code")
        await test.http.enqueue(AppEndpoints.XAPI.Paths.token, XHTTPFixture.tokenReply)
        let granted = try await beginCallback(clientID: "local-test", result: code)
        let wrongState = XProjectsOfficialAPI.callback.appending(queryItems: [
            URLQueryItem(name: "state", value: "wrong"), code
        ])
        let (refusedBody, refused) = try await session.data(for: URLRequest(url: wrongState, timeoutInterval: 2))
        #expect((refused as? HTTPURLResponse)?.statusCode == 400)
        #expect(String(decoding: refusedBody, as: UTF8.self).contains("data-outcome=\"failure\""))
        #expect(model.status == .connecting)
        #expect(await test.http.requests.isEmpty)

        let (successBody, success) = try await session.data(for: URLRequest(url: granted, timeoutInterval: 2))
        let html = String(decoding: successBody, as: UTF8.self)
        #expect((success as? HTTPURLResponse)?.statusCode == 200)
        #expect((success as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/html; charset=utf-8")
        #expect((success as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(html.contains("data-outcome=\"success\""))
        #expect(html.contains(String.l10n("settings.services.xPlatform.browserSuccess")))
        #expect(!html.contains("fixture-browser-code") && !html.contains("fixture-access"))
        #expect(model.status == .enabled)
        #expect(try test.keychain.loadXProjectsCredential() != nil)

        let denied = try await beginCallback(clientID: "replacement", result: .init(name: "error", value: "access_denied"))
        let (deniedBody, _) = try await session.data(for: URLRequest(url: denied, timeoutInterval: 2))
        #expect(String(decoding: deniedBody, as: UTF8.self).contains("data-outcome=\"failure\""))
        #expect(model.error == .denied)
        #expect(await test.http.requests.count == 1)

        await test.http.enqueue(AppEndpoints.XAPI.Paths.token, .init(400, "{}"))
        let rejected = try await beginCallback(clientID: "replacement", result: code)
        let (rejectedBody, _) = try await session.data(for: URLRequest(url: rejected, timeoutInterval: 2))
        #expect(String(decoding: rejectedBody, as: UTF8.self).contains("data-outcome=\"failure\""))
        #expect(model.error == .connection)
        #expect(model.clientID == "local-test" && model.status == .enabled)
        #expect(await test.http.requests.count == 2)
    }

    @Test func refreshIsLazyAndRejectedGrantStaysPausedAfterReopen() async throws {
        let test = try StatusSetup()
        defer { test.cleanup() }
        try test.seed(expiresAt: Date(timeIntervalSince1970: 1))
        test.model.restore()
        test.model.setReadingEnabled(true)
        #expect(await test.http.requests.isEmpty)
        await test.http.enqueue("/2/oauth2/token", XHTTPFixture.tokenReply)
        let token = try await test.model.withAccess { _, token in token }
        #expect(token == "fixture-access")
        let renewal = try #require(await test.http.requests.first)
        #expect(fields(renewal)?["refresh_token"] == "old-refresh")
        #expect(fields(renewal)?["grant_type"] == "refresh_token")
        #expect(fields(renewal)?["client_id"] == "test")
        let stored = try #require(try test.keychain.loadXProjectsCredential())
        let credential = try JSONDecoder().decode(XProjectsOAuthCredential.self, from: Data(stored.utf8))
        #expect(credential.refreshToken == "fixture-refresh")
        await test.http.enqueue("/2/users/by/username/coder", .init(401, "{}"))
        await #expect(throws: XProjectsFollowingError.authorizationRequired) {
            try await test.model.withAccess { api, token in try await api.publicAccount("coder", token: token) }
        }
        #expect(test.model.status == .reauthorizationRequired)
        let reopened = XProjectsAuthorization(api: test.api, keychain: test.keychain, defaults: test.defaults)
        reopened.restore()
        reopened.setReadingEnabled(true)
        #expect(reopened.status == .reauthorizationRequired)
        await #expect(throws: XProjectsFollowingError.authorizationRequired) {
            try await reopened.withAccess { api, token in try await api.publicAccount("coder", token: token) }
        }
        #expect(await test.http.requests.count == 2)
    }

    @Test func factoryResetInvalidatesInMemoryAuthorizationWithoutRemoteRequests() async throws {
        let test = try StatusSetup()
        defer { test.cleanup() }
        try test.seed(expiresAt: Date().addingTimeInterval(3600))
        test.model.restore()
        test.model.setReadingEnabled(true)
        test.model.prepareForLocalReset()
        try test.keychain.deleteAllCredentials()
        #expect(test.model.status == .unconfigured)
        #expect(test.model.clientID.isEmpty)
        await #expect(throws: XProjectsFollowingError.authorizationRequired) {
            try await test.model.withAccess { _, token in token }
        }
        #expect(await test.http.requests.isEmpty)
    }

    @Test func timelinesUsePublicAuthorAndPageBoundariesAndSurfaceQuota() async throws {
        let fixture = XHTTPFixture()
        let api = XProjectsOfficialAPI(transport: { try await fixture.send($0) })
        let lookup = "/2/users/by/username/coder"
        await fixture.enqueue(lookup, .init(200, #"{"data":{"id":"42","username":"Coder","protected":true}}"#))
        await #expect(throws: XProjectsFollowingError.protected) { try await api.publicAccount("coder", token: "fixture") }
        await fixture.enqueue(lookup, .init(200, #"{"data":{"id":"42","username":"Coder","protected":false,"profile_image_url":"https://pbs.twimg.com/profile_images/9/face_normal.jpg"}}"#))
        let account = try await api.publicAccount("coder", token: "fixture")
        #expect(account.profileImageURL == "https://pbs.twimg.com/profile_images/9/face_bigger.jpg")
        let lookupRequest = try #require(await fixture.requests.last { $0.url?.path == "/2/users/by/username/coder" })
        let lookupQuery = URLComponents(url: try #require(lookupRequest.url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(lookupQuery?.contains(URLQueryItem(name: "user.fields", value: "protected,profile_image_url")) == true)
        let route = "/2/users/42/tweets"
        await fixture.enqueue(route, .init(200, """
            {"data":[{"id":"104","author_id":"42","created_at":"2026-11-28T00:00:00Z","text":"https://t.co/abc",
                "entities":{"urls":[{"expanded_url":"https://github.com/maker/example"}]},
                "note_post":{"text":"https://github.com/maker/long."}}],
             "meta":{"result_count":1,"next_token":"next"}}
            """))
        let result = try await api.timeline(for: account, sinceID: "101", cursor: "latest", token: "fixture")
        #expect(result.posts.first?.links.map(\.lookupKey) == ["maker/example", "maker/long"])
        #expect(result.nextToken == "next")
        let request = try #require(await fixture.requests.last)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let query = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.contains(URLQueryItem(name: "max_results", value: "20")))
        #expect(query.contains(URLQueryItem(name: "since_id", value: "101")))
        #expect(query.contains(URLQueryItem(name: "pagination_token", value: "latest")))
        #expect(query.contains(URLQueryItem(name: "post.fields", value: "created_at,entities,note_post,text")))

        await fixture.enqueue(route, .init(200, #"{"meta":{"result_count":0}}"#))
        #expect(try await api.timeline(for: account, sinceID: nil, cursor: "next", token: "fixture").posts.isEmpty)
        await fixture.enqueue(route, .init(429, "{}", ["x-rate-limit-reset": "4000"]))
        await #expect(throws: XProjectsFollowingError.rateLimited(retryAt: Date(timeIntervalSince1970: 4_000))) {
            try await api.timeline(for: account, sinceID: nil, cursor: nil, token: "fixture")
        }
        await fixture.enqueue(route, .init(402, #"{"title":"CreditsDepleted"}"#))
        await #expect(throws: XProjectsFollowingError.quota) {
            try await api.timeline(for: account, sinceID: nil, cursor: nil, token: "fixture")
        }
    }

    @Test func collectorsVerifyGitHubBeforePublishingAndKeepCredentialsOutOfSources() async throws {
        let test = try StatusSetup()
        defer { test.cleanup() }
        try test.seed(expiresAt: Date().addingTimeInterval(3600))
        test.model.restore()
        test.model.setReadingEnabled(true)
        let github = MockGitHubAPIClient()
        github.repoHandler = { owner, repo in
            guard owner == "maker" else { throw NetworkError.notFound }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let body = """
                {"id":101,"name":"\(repo)","full_name":"maker/\(repo)","owner":{"id":1,"login":"maker"},
                 "html_url":"https://github.com/maker/\(repo)","stargazers_count":2,"watchers_count":2,"forks_count":0,
                 "private":\(repo == "private"),"archived":false,"fork":false}
                """
            return try decoder.decode(GitHubRepoDTO.self, from: Data(body.utf8))
        }
        await test.http.enqueue("/2/users/by/username/coder", .init(200, #"{"data":{"id":"42","username":"Coder","protected":false}}"#))
        await test.http.enqueue("/2/users/42/tweets", .init(200, """
            {"data":[{"id":"104","author_id":"42","created_at":"2026-11-28T00:00:00Z",
                      "text":"https://github.com/maker/public https://github.com/maker/private https://github.com/other/gone"}],
             "meta":{"result_count":1,"next_token":"earlier"}}
            """))
        let html = try publicProfileHTML()
        let collector = XProjectsCollector(github: github, authorization: test.model, readPublicProfile: {
            try XProjectsPublicProfile.parse(html, handle: $0)
        })
        let result = try await collector.collect("coder", progress: nil, direction: .latest)
        #expect(result.contents.repositories.map(\.fullName) == ["maker/public"])
        #expect(result.contents.sources.map(\.url) == ["https://x.com/Coder/status/104"])
        let evidence = String(decoding: try JSONEncoder().encode(result.contents.sources), as: UTF8.self)
        #expect(!evidence.contains("old-access") && !evidence.contains("old-refresh"))
        #expect(result.progress.latestID == "104" && result.progress.historyCursor == "earlier")

        let publicPage = try await collector.collectPublicProfile("coder", progress: result.progress, direction: .latest)
        #expect(publicPage.contents.repositories.map(\.fullName) == ["maker/public"])
        #expect(publicPage.contents.sources.map(\.url) == ["https://x.com/Coder/status/105"])
        #expect(publicPage.progress == result.progress)
        #expect(await test.http.requests.count == 2)
    }

    @Test func publicProfileDoesNotTreatLoginOrAnUnconfirmedAccountAsAnEmptyTimeline() throws {
        let profile = try XProjectsPublicProfile.parse(publicProfileHTML(), handle: "coder")
        #expect(profile.posts.map(\.id) == ["105"])
        #expect(profile.posts.flatMap(\.links).map(\.lookupKey) == ["maker/public", "maker/private", "other/gone"])
        #expect(throws: XProjectsFollowingError.unavailable) {
            try XProjectsPublicProfile.parse(Data("<html>Log in to X</html>".utf8), handle: "coder")
        }
        #expect(throws: XProjectsFollowingError.unavailable) {
            try XProjectsPublicProfile.parse(publicProfileHTML(), handle: "other")
        }
        #expect(throws: XProjectsFollowingError.protected) {
            try XProjectsPublicProfile.parse(publicProfileHTML(protected: true), handle: "coder")
        }
    }

    /// A separate author and timeline payload matches the previous anonymous page shape.
    private func publicProfileHTML(protected: Bool = false) throws -> Data {
        let author = """
            {"rest_id":"42","core":{"screen_name":"Coder"},"privacy":{"protected":\(protected)}}
            """
        let tweet = """
            {"entry_id":"tweet-105","content":{"itemContent":{"tweet_results":{"result":{
              "rest_id":"105","core":{"user_results":{"result":{"rest_id":"42"}}},
              "details":{"full_text":"https://github.com/maker/private https://github.com/other/gone","created_at_ms":1778340000000},
              "url_entities":[{"expanded_url":"https://github.com/maker/public/releases/latest"}],
              "quoted_tweet_results":{"result":{"url_entities":[{"expanded_url":"https://github.com/other/quoted"}]}}
            }}}}}
            """
        let timeline = """
            {"profile_user_originals_timeline":{"timeline":{"instructions":[
              {"__typename":"TimelineAddEntries","entries":[\(tweet),\(tweet)]}
            ]}}}
            """
        let scripts = try [author, timeline].map {
            let payload = """
                {"data":{"user_result_by_screen_name":{"result":\($0)}}}
                """
            return "<script>value:\(String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))</script>"
        }
        return Data(scripts.joined().utf8)
    }

    private func fields(_ request: URLRequest) -> [String: String]? {
        guard let data = request.httpBody,
              let entries = URLComponents(string: "https://example.invalid/?" + String(decoding: data, as: UTF8.self))?.queryItems else { return nil }
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.value ?? "") })
    }
}

/// The real HTTP builder runs against these deterministic, host-free responses.
private actor XHTTPFixture {
    struct Reply: Sendable {
        let status: Int
        let body: String
        let headers: [String: String]
        init(_ status: Int, _ body: String, _ headers: [String: String] = [:]) {
            self.status = status
            self.body = body
            self.headers = headers
        }
    }

    static let tokenReply = Reply(200, """
        {"access_token":"fixture-access","refresh_token":"fixture-refresh","token_type":"bearer","expires_in":7200,
         "scope":"tweet.read users.read offline.access"}
        """)
    private(set) var requests: [URLRequest] = []
    private var replies: [String: [Reply]] = [:]

    func enqueue(_ path: String, _ reply: Reply) { replies[path, default: []].append(reply) }

    func send(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        guard let url = request.url, let reply = replies[url.path]?.first else { throw URLError(.badServerResponse) }
        replies[url.path]?.removeFirst()
        return (Data(reply.body.utf8), HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!)
    }
}

/// Replays browser completion separately from HTTP completion to cover interleaved cancellation.
@MainActor
private final class XTestBrowser: XProjectsAuthorizationSession {
    private var authorizeURL: URL?
    private(set) var completion: XProjectsAuthorizationCompletion?

    func start(_ attempt: XProjectsOAuthAttempt, completion: @escaping XProjectsAuthorizationCompletion) throws {
        authorizeURL = attempt.authorizationURL
        self.completion = completion
    }

    func completeCallback(_ result: Result<Void, XProjectsAuthorizationError>) {}

    func cancel() { completion = nil }

    func callback() throws -> URL {
        let url = try #require(authorizeURL)
        let state = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" })
        return XProjectsOfficialAPI.callback.appending(queryItems: [state, URLQueryItem(name: "code", value: "code")])
    }
}

@MainActor
private struct StatusSetup {
    let http = XHTTPFixture()
    let browser = XTestBrowser()
    let keychain = InMemoryKeychain()
    let domain = "starcat-x-auth-test-\(UUID())"
    let defaults: UserDefaults
    let api: XProjectsOfficialAPI
    let model: XProjectsAuthorization

    init() throws {
        defaults = try #require(UserDefaults(suiteName: domain))
        let fixture = http
        api = XProjectsOfficialAPI(transport: { try await fixture.send($0) })
        model = XProjectsAuthorization(api: api, browser: browser, keychain: keychain, defaults: defaults)
    }

    func seed(expiresAt: Date) throws {
        let credential = XProjectsOAuthCredential(clientID: "test", accessToken: "old-access",
            refreshToken: "old-refresh", expiresAt: expiresAt)
        try keychain.storeXProjectsCredential(String(decoding: try JSONEncoder().encode(credential), as: UTF8.self))
    }

    func cleanup() { defaults.removePersistentDomain(forName: domain) }
}
