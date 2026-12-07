//
//  GitHubAPIClientTests.swift
//  StarcatTests
//
//  GitHubAPIClient 网络路径分支单测（D-14）。
//
//  覆盖目标：
//  - `perform<T>`（GET + JSON 解码路径）：200 / 401 / 403 rateLimited / 403 client error /
//    404 / 500 / 200+invalid JSON / transport error
//  - `performNoBody`（DELETE / PUT 路径，D-03 引入）：200 / 404
//  - `performBytes`（README 字节路径）：200 + headers / 304 notModified / 404
//  - 业务端点封装：starredRepos 解析 Link 头 / 注入 Accept + Authorization
//  - 管理员 / 协作者端点：stargazers 解析 starred_at、分页和隐私最小 DTO
//
//  测试基础设施：
//  - `URLProtocolStub`（同目录新建）：拦截 URLSession 请求并返回测试响应
//  - `StubTokenProvider`：固定 token 不碰 Keychain
//  - Suite 用 `.serialized` 串行化，避免共享 URLProtocolStub 静态状态
//

import Testing
import Foundation
@testable import Starcat

// MARK: - File-level helpers

/// 构造 HTTPURLResponse 的便利函数（文件级，闭包内直接调用不需 capture self）。
/// Swift 闭包 capture list 会丢 default value，所以 helper 必须是 top-level function。
private func httpResponse(
    _ statusCode: Int,
    _ url: URL,
    _ headers: [String: String] = [:]
) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: headers
    )!
}

private struct GraphQLMutationPayload: Decodable {
    let createUserList: CreatedList

    struct CreatedList: Decodable {
        let list: List
    }

    struct List: Decodable {
        let id: String
    }
}

/// 模拟 GitHub 在本地过期时间之前撤销 access token，并在 401 后轮换成功。
private actor RotatingTokenProvider: GitHubTokenProviding {
    nonisolated let requiresAuthentication = true
    private var token: String?
    private let refreshedToken: String?
    private var refreshCallCount = 0

    init(token: String?, refreshedToken: String?) {
        self.token = token
        self.refreshedToken = refreshedToken
    }

    func currentToken() async -> String? { token }

    func refreshedTokenAfterUnauthorized(rejectedToken: String) async -> String? {
        refreshCallCount += 1
        token = refreshedToken
        return refreshedToken
    }

    func recordedRefreshCallCount() -> Int { refreshCallCount }
}

/// 私有项目 client 缺少凭据时必须本地失败，不能匿名探测仓库是否存在。
private struct MissingRequiredTokenProvider: GitHubTokenProviding {
    let requiresAuthentication = true
    func currentToken() async -> String? { nil }
}

@Suite("GitHubAPIClient 网络路径分支", .serialized)
struct GitHubAPIClientTests {

    // MARK: - Helpers

    private let baseURL = URL(string: "https://api.test.invalid")!

    private func makeClient(token: String? = "test-token") -> GitHubAPIClient {
        URLProtocolStub.reset()
        return GitHubAPIClient(
            baseURL: baseURL,
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: StubTokenProvider(token: token)
        )
    }

    private func makeClient(
        tokenProvider: any GitHubTokenProviding
    ) -> GitHubAPIClient {
        URLProtocolStub.reset()
        return GitHubAPIClient(
            baseURL: baseURL,
            session: URLProtocolStub.ephemeralSession(),
            tokenProvider: tokenProvider
        )
    }

    @Test("README 字节请求使用调用方指定的超时")
    func readmeRequestUsesSpecifiedTimeout() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            (httpResponse(200, request.url!), Data("# README".utf8))
        }

        _ = try await client.readmeMarkdown(
            owner: "owner",
            repo: "repo",
            requestTimeout: 15
        )

        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(request.timeoutInterval == 15)
    }

    // MARK: - perform<T> 成功路径

    @Test("get<T>: 200 + valid JSON → 解码成功 + Bearer 注入")
    func get200Success() async throws {
        let client = makeClient(token: "abc123")
        URLProtocolStub.requestHandler = { request in
            let body = #"{"id":42,"login":"alice"}"#.data(using: .utf8)!
            let response = httpResponse(200, request.url!, [:])
            return (response, body)
        }

        let user = try await client.getCurrentUser()
        #expect(user.id == 42)
        #expect(user.login == "alice")

        // 验证 Bearer 头注入
        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer abc123")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(req.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    }

    @Test("get<T>: token 为 nil → 不注入 Authorization")
    func get200NoToken() async throws {
        let client = makeClient(token: nil)
        URLProtocolStub.requestHandler = { request in
            let body = #"{"id":1,"login":"anon"}"#.data(using: .utf8)!
            return (httpResponse(200, request.url!), body)
        }

        _ = try await client.getCurrentUser()
        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("getCurrentUser: REST 用户资料后补 GraphQL viewer.status")
    func getCurrentUserMergesGraphQLStatus() async throws {
        let client = makeClient(token: "status-token")
        URLProtocolStub.requestHandler = { request in
            switch request.url?.path {
            case "/user":
                let body = #"{"id":42,"login":"alice","avatar_url":"https://avatars.example/alice.png","updated_at":"2026-07-30T12:34:56Z"}"#.data(using: .utf8)!
                return (httpResponse(200, request.url!), body)
            case "/graphql":
                let body = """
                {
                  "data": {
                    "viewer": {
                      "status": {
                        "emoji": "face_blowing_a_kiss",
                        "emojiHTML": "<g-emoji class=\\"g-emoji\\" alias=\\"face_blowing_a_kiss\\">😘</g-emoji>",
                        "message": "Shipping Starcat",
                        "expiresAt": null,
                        "indicatesLimitedAvailability": false,
                        "updatedAt": "2026-07-02T12:00:00Z"
                      }
                    }
                  }
                }
                """.data(using: .utf8)!
                return (httpResponse(200, request.url!), body)
            case "/users/alice/orgs":
                let body = #"[{"id":101,"login":"example-org","avatar_url":"https://avatars.example/org.png","description":"Example organization"}]"#.data(using: .utf8)!
                return (httpResponse(200, request.url!), body)
            default:
                throw URLError(.badURL)
            }
        }

        let user = try await client.getCurrentUser()

        #expect(user.status?.emoji == "face_blowing_a_kiss")
        #expect(user.status?.displayEmoji == "😘")
        #expect(user.status?.message == "Shipping Starcat")
        #expect(user.activeStatus?.displayEmoji == "😘")
        #expect(user.updatedAt == "2026-07-30T12:34:56Z")
        #expect(user.organizations?.first?.login == "example-org")
        #expect(user.organizations?.first?.avatarUrl == "https://avatars.example/org.png")
        #expect(user.organizations?.first?.description == "Example organization")
        #expect(URLProtocolStub.receivedRequests.map { $0.url?.path } == ["/user", "/graphql", "/users/alice/orgs"])
        let graphQLRequest = try #require(URLProtocolStub.receivedRequests.first { $0.url?.path == "/graphql" })
        #expect(graphQLRequest.httpMethod == "POST")
        #expect(graphQLRequest.value(forHTTPHeaderField: "Authorization") == "Bearer status-token")
        #expect(graphQLRequest.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test("getCurrentUser(forceRefresh: true) 必须绕过 URLCache")
    func getCurrentUserForceRefreshBypassesURLCache() async throws {
        let client = makeClient(token: "force-token")
        URLProtocolStub.requestHandler = { request in
            switch request.url?.path {
            case "/user":
                let body = #"{"id":42,"login":"alice","followers":55}"#.data(using: .utf8)!
                return (httpResponse(200, request.url!), body)
            case "/graphql":
                let body = #"{"data":{"viewer":{"status":null}}}"#.data(using: .utf8)!
                return (httpResponse(200, request.url!), body)
            case "/users/alice/orgs":
                return (httpResponse(200, request.url!), Data("[]".utf8))
            default:
                throw URLError(.badURL)
            }
        }

        // 必须走协议 existential 调用：生产侧 `UserProfileService` 持有的是
        // `any GitHubAPIClientProtocol`。若协议扩展的默认实现赢过 actor 的真实实现，
        // cache policy 会被静默丢弃，这里就是唯一能发现该回归的地方。
        let protocolClient: any GitHubAPIClientProtocol = client
        let user = try await protocolClient.getCurrentUser(forceRefresh: true)

        #expect(user.followers == 55)
        let profileRequest = try #require(URLProtocolStub.receivedRequests.first)
        #expect(profileRequest.url?.path == "/user")
        // GitHub `/user` 带 60 秒 max-age；强制刷新必须显式忽略本地缓存，
        // 否则用户连点两次会拿到同一份旧响应。
        #expect(profileRequest.cachePolicy == .reloadIgnoringLocalCacheData)
        let organizationsRequest = try #require(URLProtocolStub.receivedRequests.last)
        #expect(organizationsRequest.url?.path == "/users/alice/orgs")
        #expect(organizationsRequest.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(user.organizations == [])
    }

    /// 组织列表必须按 Link 指定的页码继续，并把强制刷新传到每一页。
    @Test("公开组织完整分页且沿用刷新策略", arguments: [false, true])
    func userOrganizationsFollowPagination(forceRefresh: Bool) async throws {
        let client = makeClient(token: nil)
        URLProtocolStub.requestHandler = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let page = query.first { $0.name == "page" }?.value
            let headers = page == "1"
                ? ["Link": #"<https://api.test.invalid/users/alice/orgs?page=3&per_page=100>; rel="next""#]
                : [:]
            let body = page == "1"
                ? #"[{"id":1,"login":"first-org","avatar_url":null,"description":null}]"#
                : #"[{"id":2,"login":"last-org","avatar_url":null,"description":null}]"#
            return (httpResponse(200, request.url!, headers), Data(body.utf8))
        }

        let organizations = try await client.getUserOrganizations(login: "alice", forceRefresh: forceRefresh)

        #expect(organizations.map(\.login) == ["first-org", "last-org"])
        let requests = URLProtocolStub.receivedRequests
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.url?.path == "/users/alice/orgs")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.cachePolicy == (forceRefresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy))
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(query.contains(URLQueryItem(name: "per_page", value: "100")))
        }
        #expect(requests.last?.url?.query?.contains("page=3") == true)
    }

    /// 两项补充资料各自降级，任一请求失败都不能丢掉另一项或 REST 身份资料。
    @Test("组织和状态接口相互独立地降级", arguments: [false, true])
    func userProfileSupplementFailuresAreIndependent(statusFails: Bool) async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            switch request.url?.path {
            case "/user":
                return (httpResponse(200, request.url!), Data(#"{"id":42,"login":"alice"}"#.utf8))
            case "/graphql":
                let body = #"{"data":{"viewer":{"status":{"emoji":"wave","message":"Hello","expiresAt":null,"indicatesLimitedAvailability":false,"updatedAt":"2026-11-14T00:00:00Z"}}}}"#
                return (httpResponse(statusFails ? 500 : 200, request.url!), Data(body.utf8))
            case "/users/alice/orgs":
                let body = #"[{"id":101,"login":"example-org","avatar_url":null,"description":null}]"#
                return (httpResponse(statusFails ? 200 : 500, request.url!), Data(body.utf8))
            default:
                throw URLError(.badURL)
            }
        }

        let user = try await client.getCurrentUser()

        #expect(user.id == 42)
        #expect(user.login == "alice")
        #expect(user.status?.message == (statusFails ? nil : "Hello"))
        #expect(user.organizations?.map(\.login) == (statusFails ? ["example-org"] : nil))
    }

    /// 公开列表和授权列表都必须完整分页，组织 ID 去重后仍包含非公开成员关系。
    @Test("账户组织合并公开和非公开列表", arguments: [false, true])
    func profileOrganizationsMergeAllPages(forceRefresh: Bool) async throws {
        let client = makeClient(token: "org-token")
        URLProtocolStub.requestHandler = { request in
            let isPublic = request.url?.path == "/users/alice/orgs"
            let isFirst = request.url?.query?.contains("page=1&") == true
            let headers = isFirst && !isPublic
                ? ["Link": #"<https://api.test.invalid/user/orgs?page=3>; rel="next""#] : [:]
            let body = isPublic ? #"[{"id":1,"login":"public-org"}]"#
                : (isFirst ? #"[{"id":1,"login":"public-org"},{"id":2,"login":"private-org"}]"#
                    : #"[{"id":3,"login":"another-private-org"}]"#)
            return (httpResponse(200, request.url!, headers), Data(body.utf8))
        }
        let result = try await client.getProfileOrganizations(login: "alice", forceRefresh: forceRefresh)
        #expect(result.organizations.map(\.id) == [1, 2, 3])
        #expect(!result.accessLimited)
        let requests = URLProtocolStub.receivedRequests
        #expect(requests.count == 3)
        #expect(requests.last?.url?.query?.contains("page=3") == true)
        for request in requests {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer org-token")
            #expect(request.cachePolicy == (forceRefresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy))
        }
    }

    /// 权限不足和 SSO 部分结果都要保留公开组织，并明确标记可见范围可能不完整。
    @Test("组织权限限制保留公开结果", arguments: [403, 200])
    func profileOrganizationsReportLimitedAccess(statusCode: Int) async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            if request.url?.path == "/users/alice/orgs" {
                return (httpResponse(200, request.url!), Data(#"[{"id":1,"login":"public-org"}]"#.utf8))
            }
            let body = statusCode == 403 ? #"{"message":"Resource protected by organization restrictions"}"#
                : #"[{"id":2,"login":"authorized-org"}]"#
            return (
                httpResponse(statusCode, request.url!, [
                    "X-GitHub-SSO": "partial-results; organizations=99", "X-RateLimit-Remaining": "100"
                ]),
                Data(body.utf8)
            )
        }
        let result = try await client.getProfileOrganizations(login: "alice", forceRefresh: false)
        #expect(result.accessLimited)
        #expect(result.organizations.first?.login == "public-org")
        #expect(result.organizations.count == (statusCode == 403 ? 1 : 2))
    }

    /// Sponsors 的两个方向分别分页；GitHub union 中的用户和组织都需要解码。
    @Test("Sponsors 两个方向完整分页")
    func profileSponsorsFollowBothConnections() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let requestBody = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let query = requestBody["query"] as! String
            let variables = requestBody["variables"] as? [String: String]
            let isSponsors = query.contains("accounts: sponsors(")
            let isFirst = variables?["after"] == nil
            let accountID = isSponsors ? (isFirst ? "user-1" : "org-2") : "maintainer-3"
            let hasNextPage = isSponsors && isFirst
            let body = """
            {"data":{"viewer":{"hasSponsorsListing":true,"accounts":{
              "nodes":[null,{"id":"\(accountID)","login":"\(accountID)","avatarUrl":null}],
              "pageInfo":{"hasNextPage":\(hasNextPage),"endCursor":\(hasNextPage ? "\"cursor-1\"" : "null")}
            }}}}
            """
            return (httpResponse(200, request.url!), Data(body.utf8))
        }
        let result = try await client.getProfileSponsors()
        #expect(result.hasSponsorsListing)
        #expect(result.sponsors.map(\.id) == ["user-1", "org-2"])
        #expect(result.sponsoring.map(\.id) == ["maintainer-3"])
        #expect(URLProtocolStub.receivedRequests.count == 3)
    }

    @Test("贡献批量查询用 UTC 日区间，并保留部分成功的日期明细")
    func contributionDayActivitiesUseCalendarDates() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let body = """
            {"data":{"user":{"day2":null,"day1":{
                "totalCommitContributions":1,"totalPullRequestContributions":0,
                "totalPullRequestReviewContributions":0,"totalIssueContributions":0,
                "contributionCalendar":{"weeks":[{"contributionDays":[{"date":"2027-01-01","contributionCount":1}]}]}
            },"day0":{
                "totalCommitContributions":55,"totalPullRequestContributions":3,
                "totalPullRequestReviewContributions":2,"totalIssueContributions":2,
                "contributionCalendar":{"weeks":[{"contributionDays":[{"date":"2026-12-31","contributionCount":65}]}]}
            }}},"errors":[{"message":"One day could not be resolved","path":["user","day2"]}]}
            """
            return (httpResponse(200, request.url!), Data(body.utf8))
        }

        let result = try await client.contributionDayActivities(
            login: "alice", dates: ["2026-12-31", "2026-12-30", "2026-12-29"]
        )
        #expect(result.count == 1)
        let activity = try #require(result["2026-12-31"])
        #expect(activity == ContributionDayActivity(calendarCount: 65, commits: 55, pullRequests: 3, reviews: 2, issues: 2))
        #expect(activity.unclassifiedCount == 3)

        let requests = URLProtocolStub.receivedRequests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/graphql")
        let body = try #require(request.httpBody)
        let requestJSON = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let query = try #require(requestJSON["query"] as? String)
        #expect(query.contains("day0: contributionsCollection(from: $from0, to: $to0)"))
        #expect(query.contains("day1: contributionsCollection(from: $from1, to: $to1)"))
        #expect(requestJSON["variables"] as? [String: String] == [
            "login": "alice",
            "from0": "2026-12-31T00:00:00Z", "to0": "2026-12-31T23:59:59Z",
            "from1": "2026-12-30T00:00:00Z", "to1": "2026-12-30T23:59:59Z",
            "from2": "2026-12-29T00:00:00Z", "to2": "2026-12-29T23:59:59Z"
        ])
    }

    @Test("批量查询无匹配日期时返回失败，避免显示错日明细")
    func contributionDayActivityRejectsWrongDate() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let body = """
            {"data":{"user":{"day0":{
                "totalCommitContributions":1,"totalPullRequestContributions":0,
                "totalPullRequestReviewContributions":0,"totalIssueContributions":0,
                "contributionCalendar":{"weeks":[{"contributionDays":[{"date":"2027-01-01","contributionCount":1}]}]}
            }}}}
            """
            return (httpResponse(200, request.url!), Data(body.utf8))
        }
        await #expect(throws: NetworkError.self) {
            try await client.contributionDayActivities(login: "alice", dates: ["2026-12-31"])
        }
    }

    @Test("旧草坪首读恢复时间戳并自动压缩，迁移写入失败时保留旧缓存", arguments: [false, true])
    @MainActor
    func legacyContributionCalendarCache(failWrite: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(component: suite)
        let file = directory.appending(component: "alice.calendar.cache")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        if failWrite {
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        }
        let fetchedAt = Date().timeIntervalSince1970
        let key = "contribution.calendar.alice"
        let oldJSON = Data("""
        {"fetchedAt":\(fetchedAt),"payload":{"totalContributions":0,"weeks":[
          {"contributionDays":[{"date":"2026-12-29","contributionCount":0,"contributionLevel":"NONE","weekday":2},
            {"date":"2026-12-31","contributionCount":0,"contributionLevel":"NONE","weekday":4}]}
        ]}}
        """.utf8)
        defaults.set(oldJSON, forKey: key)
        let service = ContributionService(apiClient: makeClient(), defaults: defaults, cacheDirectory: directory)
        service.load(login: "Alice")
        let payload = try #require(service.payload)
        #expect(service.lastFetchedAt == Date(timeIntervalSince1970: fetchedAt))
        #expect(!service.isPrefetchingDayActivity)
        #expect(payload.days.map(\.date) == ["2026-12-29", "2026-12-31"])
        #expect(payload.activityStats == .empty)
        if failWrite {
            #expect(defaults.data(forKey: key) == oldJSON)
            try FileManager.default.removeItem(at: file)
        } else {
            #expect(defaults.data(forKey: key) == nil)
        }

        let restarted = ContributionService(apiClient: makeClient(), defaults: defaults, cacheDirectory: directory)
        restarted.load(login: "alice")
        #expect(restarted.payload == payload)
        #expect(restarted.lastFetchedAt == service.lastFetchedAt)
        #expect(defaults.data(forKey: key) == nil)
        let stored = try Data(contentsOf: file)
        #expect(CacheJSONCodec.isCompressed(stored))
        #expect(stored.count < oldJSON.count)
        restarted.reset(login: "Alice")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("预拉优先近期活跃日，保留成功批次，重启与扩展范围只补缺")
    @MainActor
    func contributionActivityPrefetchAndRestore() async throws {
        let client = makeClient()
        let defaultsName = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        let directory = URL.temporaryDirectory.appending(component: defaultsName)
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }

        let older = contributionFixtureDay("2026-10-01")
        let pending = contributionFixtureDay("2026-12-16")
        let changed = contributionFixtureDay("2026-12-18", count: 5)
        let zero = contributionFixtureDay("2026-12-30", count: 0)
        let latest = contributionFixtureDay("2026-12-31")
        let days = [older] + (15...31).map { dayOfMonth in
            contributionFixtureDay("2026-12-\(dayOfMonth)", count: dayOfMonth == 30 ? 0 : 4)
        }

        stubContributionRequests(days: days, failingOn: pending.date)
        let first = ContributionService(apiClient: client, defaults: defaults, cacheDirectory: directory)
        first.load(login: "Alice")
        try await waitForContributionPrefetch(first)
        #expect(first.cachedDayActivity(login: "alice", day: latest)?.reviews == 1)
        #expect(first.cachedDayActivity(login: "alice", day: zero) == .empty)
        #expect(first.cachedDayActivity(login: "alice", day: pending) == nil)
        #expect(first.cachedDayActivity(login: "alice", day: older) == nil)
        #expect(first.cachedDayActivity(login: "alice", day: changed) == nil)
        try #require(URLProtocolStub.receivedRequests.count == 3)
        let firstVariables = try contributionVariables(URLProtocolStub.receivedRequests[1])
        #expect(firstVariables["from0"] == "2026-12-31T00:00:00Z")
        #expect(firstVariables["from1"] == "2026-12-29T00:00:00Z")
        #expect(firstVariables["from13"] == "2026-12-17T00:00:00Z")
        #expect(firstVariables["from14"] == nil)

        stubContributionRequests(days: days)
        let restarted = ContributionService(apiClient: client, defaults: defaults, cacheDirectory: directory)
        restarted.load(login: "alice")
        #expect(restarted.cachedDayActivity(login: "alice", day: latest)?.pullRequests == 1)
        #expect(restarted.cachedDayActivity(login: "bob", day: latest) == nil)
        try await waitForContributionPrefetch(restarted)
        #expect(restarted.cachedDayActivity(login: "alice", day: pending)?.issues == 1)
        try #require(URLProtocolStub.receivedRequests.count == 4)
        #expect(try contributionVariables(URLProtocolStub.receivedRequests[3])["from0"] == "2026-12-16T00:00:00Z")

        restarted.load(login: "alice", activityRange: .year)
        try await waitForContributionPrefetch(restarted)
        #expect(restarted.cachedDayActivity(login: "alice", day: older)?.commits == 1)
        #expect(URLProtocolStub.receivedRequests.count == 5)

        stubContributionRequests(days: days.map { $0.date == changed.date ? changed : $0 })
        restarted.load(login: "alice", force: true)
        try await waitForContributionPrefetch(restarted)
        #expect(restarted.cachedDayActivity(login: "alice", day: changed)?.commits == 2)
        try #require(URLProtocolStub.receivedRequests.count == 7)
        let refreshed = try contributionVariables(URLProtocolStub.receivedRequests[6])
        #expect(refreshed["from0"] == "2026-12-31T00:00:00Z")
        #expect(refreshed["from1"] == "2026-12-29T00:00:00Z")
        #expect(refreshed["from2"] == "2026-12-18T00:00:00Z")
        #expect(refreshed["from3"] == nil)

        restarted.load(login: "bob")
        #expect(restarted.cachedDayActivity(login: "alice", day: latest) == nil)
        #expect(restarted.cachedDayActivity(login: "bob", day: latest) == nil)
        try await waitForContributionPrefetch(restarted)
        #expect(restarted.cachedDayActivity(login: "bob", day: latest)?.issues == 1)
        let bobFile = directory.appending(component: "bob.json.zlib")
        #expect(FileManager.default.fileExists(atPath: bobFile.path))
        restarted.reset(login: "Bob")
        #expect(!FileManager.default.fileExists(atPath: bobFile.path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(component: "alice.json.zlib").path))
        #expect(restarted.cachedDayActivity(login: "bob", day: latest) == nil)
    }

    @MainActor
    private func waitForContributionPrefetch(_ service: ContributionService) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while service.isPrefetchingDayActivity, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!service.isPrefetchingDayActivity)
    }

    @Test("年度贡献按双含窗口请求，保留 GitHub 边界日期、真实零日和受限计数")
    func annualContributionWindow() async throws {
        let client = makeClient()
        let start = try Date.ISO8601FormatStyle().parse("2024-12-31T16:00:00Z")
        let end = try Date.ISO8601FormatStyle().parse("2025-12-31T15:59:59Z")
        var collection = try contributionCollection([
            contributionFixtureDay("2024-12-31", count: 0), contributionFixtureDay("2025-12-31", count: 9)
        ])
        collection["startedAt"] = start.ISO8601Format()
        collection["endedAt"] = end.ISO8601Format()
        collection["restrictedContributionsCount"] = 3
        let fixture = try JSONSerialization.data(withJSONObject: ["data": ["viewer": [
            "databaseId": 42, "contributionsCollection": collection
        ]]])
        URLProtocolStub.requestHandler = { request in (httpResponse(200, request.url!), fixture) }
        let annual = try await client.annualContributions(accountID: 42, range: start...end)
        #expect(annual.requested == start...end && annual.returned == annual.requested)
        #expect(annual.restrictedCount == 3 && annual.calendar.totalContributions == 9)
        #expect(annual.calendar.days.map(\.date) == ["2024-12-31", "2025-12-31"])
        #expect(annual.calendar.days.map(\.contributionCount) == [0, 9])
        #expect(annual.calendar.activityStats == .init(commits: 6, issues: 1, pullRequests: 1, reviews: 1, repositories: 0))
        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(try contributionVariables(request) == ["from": start.ISO8601Format(), "to": end.ISO8601Format()])
        let bytes = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect((body["query"] as? String)?.contains("contributionsCollection(from: $from, to: $to)") == true)
        await #expect(throws: KnowledgeProfileFactsProvider.QueryError.accountChanged) {
            try await client.annualContributions(accountID: 99, range: start...end)
        }
        await #expect(throws: NetworkError.self) {
            try await client.annualContributions(accountID: 42, range: start...start.addingTimeInterval(86400))
        }
    }

    @Test("GraphQL HTTP 200 也能区分权限和限流", arguments: ["FORBIDDEN", "RATE_LIMITED"])
    func annualContributionSourceErrors(_ type: String) async throws {
        let client = makeClient()
        let fixture = try JSONSerialization.data(withJSONObject: ["errors": [["type": type, "message": "Unavailable"]]])
        URLProtocolStub.requestHandler = { request in (httpResponse(200, request.url!), fixture) }
        let date = Date()
        let reason: AnnualContributionFailure = type == "FORBIDDEN" ? .accessDenied : .rateLimited
        await #expect(throws: reason) { try await client.annualContributions(accountID: 42, range: date...date) }
    }

    private func contributionFixtureDay(_ date: String, count: Int = 4) -> ContributionDay {
        ContributionDay(date: date, contributionCount: count, contributionLevel: .firstQuartile, weekday: 0)
    }

    private func contributionVariables(_ request: URLRequest) throws -> [String: String] {
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try #require(json["variables"] as? [String: String])
    }

    /// 使用真实查询变量生成响应，零值日被预拉或日期串位时会直接失败。
    private func stubContributionRequests(days: [ContributionDay], failingOn failureDate: String? = nil) {
        let byDate = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0) })
        URLProtocolStub.requestHandler = { request in
            let variables = try contributionVariables(request)
            let user: [String: Any]
            if variables["from0"] == nil {
                user = ["contributionsCollection": try contributionCollection(days)]
            } else {
                var aliases: [String: Any] = [:]
                while let from = variables["from\(aliases.count)"] {
                    let date = String(from.prefix(10))
                    if date == failureDate {
                        return (httpResponse(200, request.url!), Data(#"{"data":null,"errors":[{"message":"Unavailable"}]}"#.utf8))
                    }
                    let day = try #require(byDate[date])
                    try #require(day.contributionCount > 0)
                    aliases["day\(aliases.count)"] = try contributionCollection([day])
                }
                user = aliases
            }
            let data = try JSONSerialization.data(withJSONObject: ["data": ["user": user]])
            return (httpResponse(200, request.url!), data)
        }
    }

    private func contributionCollection(_ days: [ContributionDay]) throws -> [String: Any] {
        let weeks = [ContributionWeek(contributionDays: days)]
        let total = days.reduce(0) { $0 + $1.contributionCount }
        return [
            "totalCommitContributions": max(0, total - 3),
            "totalPullRequestContributions": 1, "totalPullRequestReviewContributions": 1,
            "totalIssueContributions": 1, "totalRepositoryContributions": 0,
            "contributionCalendar": [
                "totalContributions": total,
                "weeks": try JSONSerialization.jsonObject(with: JSONEncoder().encode(weeks))
            ]
        ]
    }

    /// 网页抓取必须保持匿名，且把强制刷新策略传到 HTML 请求。
    @Test("成就网页不携带 API Token")
    func achievementsPageIsAnonymous() async throws {
        URLProtocolStub.reset()
        #expect(GitHubAchievementsClient.anonymousSession.configuration.httpCookieStorage == nil)
        #expect(!GitHubAchievementsClient.anonymousSession.configuration.httpShouldSetCookies)
        URLProtocolStub.requestHandler = { request in
            let html = """
            <meta content="profiles_achievements"><turbo-frame id="user-profile-frame"></turbo-frame>
            """
            return (httpResponse(200, request.url!), Data(html.utf8))
        }
        let result = try await GitHubAchievementsClient.fetch(
            login: "alice", forceRefresh: true, session: URLProtocolStub.ephemeralSession()
        )
        #expect(result.isEmpty)
        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(request.url?.host == "github.com")
        #expect(request.url?.query == "tab=achievements")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("getUserSocialAccounts: 使用公开用户端点并解码 X 与通用链接")
    func getUserSocialAccountsDecodesPublicLinks() async throws {
        let client = makeClient(token: nil)
        URLProtocolStub.requestHandler = { request in
            let json = """
            [
              {"provider":"twitter","url":"https://x.com/AdrianPunk115"},
              {"provider":"generic","url":"https://web.telegram.org/k/"}
            ]
            """
            let body = Data(json.utf8)
            return (httpResponse(200, request.url!), body)
        }

        let accounts = try await client.getUserSocialAccounts(login: "adrianpunk")

        #expect(accounts == [
            GitHubSocialAccountDTO(provider: "twitter", url: "https://x.com/AdrianPunk115"),
            GitHubSocialAccountDTO(provider: "generic", url: "https://web.telegram.org/k/"),
        ])
        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(request.url?.path == "/users/adrianpunk/social_accounts")
    }

    @Test("securityAdvisories: summary 缺失时用 description 降级，避免整批解析失败")
    func securityAdvisoriesMissingSummaryFallback() async throws {
        let client = makeClient(token: "abc123")
        URLProtocolStub.requestHandler = { request in
            let body = """
            [
              {
                "ghsa_id": "GHSA-abcd-1234-efgh",
                "description": "Detailed advisory body.",
                "html_url": "https://github.com/example/repo/security/advisories/GHSA-abcd-1234-efgh",
                "published_at": "2026-06-20T00:00:00Z",
                "severity": "high"
              }
            ]
            """.data(using: .utf8)!
            return (httpResponse(200, request.url!), body)
        }

        let response = try await client.securityAdvisories(owner: "example", repo: "repo")

        let advisory = try #require(response.value.first)
        #expect(advisory.ghsaId == "GHSA-abcd-1234-efgh")
        #expect(advisory.summary == "Detailed advisory body.")
        #expect(advisory.severity == "high")

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.url?.path == "/repos/example/repo/security-advisories")
        let queryItems = URLComponents(url: try #require(req.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(queryItems.contains(URLQueryItem(name: "state", value: "published")))
        #expect(queryItems.contains(URLQueryItem(name: "per_page", value: "100")))
    }

    // MARK: - perform<T> 错误路径

    @Test("get<T>: 401 → NetworkError.unauthorized")
    func get401Unauthorized() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(401, request.url!), Data())
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 unauthorized 但成功返回")
        } catch NetworkError.unauthorized {
            // 通过
        } catch {
            Issue.record("期望 unauthorized，实际: \(error)")
        }
    }

    @Test("get<T>: 401 后刷新 token 并重试原请求一次")
    func get401RefreshesTokenAndRetries() async throws {
        let provider = RotatingTokenProvider(token: "expired", refreshedToken: "fresh")
        let client = makeClient(tokenProvider: provider)
        URLProtocolStub.requestHandler = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer expired" {
                return (httpResponse(401, request.url!), Data())
            }
            let body = #"{"id":42,"login":"alice"}"#.data(using: .utf8)!
            return (httpResponse(200, request.url!), body)
        }

        let response: APIResponse<GitHubUserDTO> = try await client.get(path: "/user")
        let user = response.value

        #expect(user.login == "alice")
        #expect(URLProtocolStub.receivedRequests.count == 2)
        #expect(
            URLProtocolStub.receivedRequests.last?
                .value(forHTTPHeaderField: "Authorization") == "Bearer fresh"
        )
        let refreshCallCount = await provider.recordedRefreshCallCount()
        #expect(refreshCallCount == 1)
    }

    @Test("get<T>: 403 + remaining=0 + 消息含'rate limit' → NetworkError.rateLimited")
    func get403RateLimited() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            // 真实 GitHub rate limit 响应会包含 "rate limit" 关键词
            let body = #"{"message":"You have exceeded a secondary rate limit. Please wait before retrying."}"#.data(using: .utf8)!
            let response = httpResponse(403, request.url!, [
                "X-RateLimit-Limit": "5000",
                "X-RateLimit-Remaining": "0",
                "X-RateLimit-Reset": "\(Int(Date().addingTimeInterval(60).timeIntervalSince1970))"
            ])
            return (response, body)
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 rateLimited 但成功返回")
        } catch let NetworkError.rateLimited(retryAfter) {
            #expect(retryAfter > 0)
        } catch {
            Issue.record("期望 rateLimited，实际: \(error)")
        }
    }

    @Test("get<T>: 403 + remaining=0 + 消息不含'rate limit' → NetworkError.unauthorized")
    func get403UnauthorizedWithoutRateLimitMessage() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            // 未登录/无效 token 时 GitHub 返回 403 + remaining=0，但消息是 "Forbidden"
            let body = #"{"message":"Forbidden"}"#.data(using: .utf8)!
            let response = httpResponse(403, request.url!, [
                "X-RateLimit-Limit": "5000",
                "X-RateLimit-Remaining": "0",
                "X-RateLimit-Reset": "\(Int(Date().addingTimeInterval(60).timeIntervalSince1970))"
            ])
            return (response, body)
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 unauthorized 但成功返回")
        } catch NetworkError.unauthorized {
            // 通过
        } catch {
            Issue.record("期望 unauthorized，实际: \(error)")
        }
    }

    @Test("get<T>: 403 + remaining>0 → NetworkError.clientError(403)")
    func get403ClientError() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let body = #"{"message":"forbidden by ACL"}"#.data(using: .utf8)!
            let response = httpResponse(403, request.url!, [
                "X-RateLimit-Remaining": "1000"
            ])
            return (response, body)
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 clientError 但成功返回")
        } catch let NetworkError.clientError(statusCode, message) {
            #expect(statusCode == 403)
            #expect(message == "forbidden by ACL")
        } catch {
            Issue.record("期望 clientError(403)，实际: \(error)")
        }
    }

    @Test("get<T>: 404 → NetworkError.notFound")
    func get404NotFound() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(404, request.url!), Data())
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 notFound 但成功返回")
        } catch NetworkError.notFound {
            // 通过
        } catch {
            Issue.record("期望 notFound，实际: \(error)")
        }
    }

    @Test("get<T>: 500 → NetworkError.serverError(500)")
    func get500ServerError() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(503, request.url!), Data())
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 serverError 但成功返回")
        } catch let NetworkError.serverError(statusCode) {
            #expect(statusCode == 503)
        } catch {
            Issue.record("期望 serverError(503)，实际: \(error)")
        }
    }

    @Test("get<T>: 200 但 JSON 无法解码 → NetworkError.decodingError")
    func get200DecodingError() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            // 缺少必填字段 id / login
            let body = #"{"foo":"bar"}"#.data(using: .utf8)!
            return (httpResponse(200, request.url!), body)
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 decodingError 但成功返回")
        } catch NetworkError.decodingError {
            // 通过
        } catch {
            Issue.record("期望 decodingError，实际: \(error)")
        }
    }

    @Test("graphql<T>: partial data + errors → 优先抛 GitHub errors message")
    func graphqlPartialDataErrorsPreferredOverDecodingError() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let body = """
            {
              "data": {
                "createUserList": null
              },
              "errors": [
                {
                  "type": "UNPROCESSABLE",
                  "path": ["createUserList"],
                  "locations": [{ "line": 2, "column": 3 }],
                  "message": "Name has already been taken"
                }
              ]
            }
            """.data(using: .utf8)!
            return (httpResponse(200, request.url!), body)
        }

        do {
            _ = try await client.graphql(
                query: "mutation { createUserList(input: { name: \"test\" }) { list { id } } }",
                as: GraphQLMutationPayload.self
            )
            Issue.record("期望抛 clientError 但成功返回")
        } catch let NetworkError.clientError(statusCode, message) {
            #expect(statusCode == 400)
            #expect(message == "Name has already been taken")
        } catch {
            Issue.record("期望 clientError，实际: \(error)")
        }
    }

    @Test("get<T>: transport error → NetworkError.transport")
    func getTransportError() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { _ in
            throw URLError(.notConnectedToInternet)
        }

        do {
            _ = try await client.getCurrentUser()
            Issue.record("期望抛 transport 但成功返回")
        } catch NetworkError.transport {
            // 通过
        } catch {
            Issue.record("期望 transport，实际: \(error)")
        }
    }

    // MARK: - performNoBody（DELETE / PUT，D-03 引入）

    @Test("unstar: 204 → 无 body 正常返回（performNoBody 200~ 路径）")
    func unstar204Success() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(204, request.url!), Data())
        }

        try await client.unstar(owner: "alice", repo: "foo")

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.httpMethod == "DELETE")
        #expect(req.url?.path == "/user/starred/alice/foo")
    }

    @Test("unstar: 404 → NetworkError.notFound（performNoBody 错误路径）")
    func unstar404NotFound() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(404, request.url!), Data())
        }

        do {
            try await client.unstar(owner: "alice", repo: "missing")
            Issue.record("期望抛 notFound 但成功返回")
        } catch NetworkError.notFound {
            // 通过
        } catch {
            Issue.record("期望 notFound，实际: \(error)")
        }
    }

    @Test("star: 204 → PUT 正常返回")
    func star204Success() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(204, request.url!), Data())
        }

        try await client.star(owner: "alice", repo: "foo")

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.httpMethod == "PUT")
    }

    // MARK: - performBytes（README 字节路径）

    @Test("readmeHTML: 200 → BytesResponse(data, etag, lastModified)")
    func readmeHTML200() async throws {
        let client = makeClient()
        let html = "<h1>Hello</h1>".data(using: .utf8)!
        URLProtocolStub.requestHandler = { request in
            let response = httpResponse(200, request.url!, [
                "ETag": "\"abc123\"",
                "Last-Modified": "Sat, 30 May 2026 12:00:00 GMT"
            ])
            return (response, html)
        }

        let bytes = try await client.readmeHTML(owner: "alice", repo: "foo")
        #expect(bytes.statusCode == 200)
        #expect(bytes.notModified == false)
        #expect(bytes.data == html)
        #expect(bytes.etag == "\"abc123\"")
        #expect(bytes.lastModified == "Sat, 30 May 2026 12:00:00 GMT")

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.url?.path == "/repos/alice/foo/readme")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/vnd.github.html")
    }

    @Test("私有 README: 401 后刷新 token 并重试原请求")
    func privateReadme401RefreshesTokenAndRetries() async throws {
        let provider = RotatingTokenProvider(token: "expired", refreshedToken: "fresh")
        let client = makeClient(tokenProvider: provider)
        let html = Data("<h1>Private</h1>".utf8)
        URLProtocolStub.requestHandler = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer expired" {
                return (httpResponse(401, request.url!), Data())
            }
            return (httpResponse(200, request.url!), html)
        }

        let response = try await client.readmeHTML(owner: "alice", repo: "private")

        #expect(response.data == html)
        #expect(URLProtocolStub.receivedRequests.count == 2)
        #expect(
            URLProtocolStub.receivedRequests.last?
                .value(forHTTPHeaderField: "Authorization") == "Bearer fresh"
        )
        let refreshCallCount = await provider.recordedRefreshCallCount()
        #expect(refreshCallCount == 1)
    }

    @Test("私有 README: 缺少项目 token 时禁止匿名请求")
    func privateReadmeMissingTokenNeverRequestsAnonymously() async throws {
        let client = makeClient(tokenProvider: MissingRequiredTokenProvider())
        URLProtocolStub.requestHandler = { request in
            Issue.record("私有请求不应在缺少 Authorization 时出站：\(request)")
            return (httpResponse(404, request.url!), Data())
        }

        do {
            _ = try await client.readmeHTML(owner: "alice", repo: "private")
            Issue.record("期望抛 unauthorized 但成功返回")
        } catch NetworkError.unauthorized {
            // 本地阻断即通过，不能让 GitHub 的匿名 404 污染 README 缓存语义。
        } catch {
            Issue.record("期望 unauthorized，实际：\(error)")
        }

        #expect(URLProtocolStub.receivedRequests.isEmpty)
    }

    @Test("readmeHTML: 304 → BytesResponse(notModified: true) 不抛错")
    func readmeHTML304NotModified() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(304, request.url!, ["ETag": "\"abc\""]), Data())
        }

        let bytes = try await client.readmeHTML(
            owner: "alice", repo: "foo",
            ifNoneMatch: "\"abc\""
        )
        #expect(bytes.statusCode == 304)
        #expect(bytes.notModified == true)
        #expect(bytes.data.isEmpty)

        // If-None-Match 头被注入
        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.value(forHTTPHeaderField: "If-None-Match") == "\"abc\"")
    }

    @Test("readmeHTML: 404 → NetworkError.notFound")
    func readmeHTML404() async throws {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(404, request.url!), Data())
        }

        do {
            _ = try await client.readmeHTML(owner: "alice", repo: "no-readme")
            Issue.record("期望抛 notFound 但成功返回")
        } catch NetworkError.notFound {
            // 通过
        } catch {
            Issue.record("期望 notFound，实际: \(error)")
        }
    }

    @Test("readmeHTML: 注入 If-Modified-Since 头")
    func readmeHTMLIfModifiedSince() async throws {
        let client = makeClient()
        let lastMod = "Sat, 30 May 2026 12:00:00 GMT"
        URLProtocolStub.requestHandler = { request in
            return (httpResponse(200, request.url!), Data())
        }

        _ = try await client.readmeHTML(
            owner: "alice", repo: "foo",
            ifModifiedSince: lastMod
        )

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.value(forHTTPHeaderField: "If-Modified-Since") == lastMod)
        #expect(req.value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    // MARK: - 业务端点封装：starredRepos

    @Test("starredRepos: 200 + JSON → 解析 + Link 头 + Accept=star+json")
    func starredRepos200WithLink() async throws {
        let client = makeClient()
        let json = """
        [
          {
            "starred_at": "2026-05-30T00:00:00Z",
            "repo": {
              "id": 1, "name": "foo", "full_name": "alice/foo",
              "owner": {"id": 10, "login": "alice"},
              "description": null, "language": "Swift",
              "stargazers_count": 100, "forks_count": 5, "watchers_count": 7,
              "topics": null, "license": null, "homepage": null,
              "html_url": "https://github.com/alice/foo",
              "clone_url": null, "ssh_url": null,
              "private": false, "fork": false, "archived": false,
              "pushed_at": null, "created_at": null, "updated_at": null
            }
          }
        ]
        """.data(using: .utf8)!

        URLProtocolStub.requestHandler = { request in
            let response = httpResponse(200, request.url!, [
                "Link": "<https://api.test.invalid/user/starred?page=2>; rel=\"next\", <https://api.test.invalid/user/starred?page=10>; rel=\"last\""
            ])
            return (response, json)
        }

        let result = try await client.starredRepos(page: 1, perPage: 100, ifNoneMatch: nil)
        #expect(result.value.count == 1)
        #expect(result.value.first?.repo.fullName == "alice/foo")
        #expect(result.linkHeader.lastPage == 10)
        #expect(result.linkHeader.nextPage == 2)

        let req = try #require(URLProtocolStub.receivedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/vnd.github.star+json")
        #expect(req.cachePolicy == .reloadIgnoringLocalCacheData)
        // query 参数
        let comps = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        let queryItems = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(queryItems["page"] == "1")
        #expect(queryItems["per_page"] == "100")
    }

    @Test("旧 token 在读取、设置及删除关注时均提示补权限", arguments: [403, 404])
    func watchSubscriptionRequiresNotificationsScope(status: Int) async {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let response = httpResponse(status, request.url!, [
                "X-OAuth-Scopes": "public_repo, user",
                "X-Accepted-OAuth-Scopes": "notifications, repo",
                "X-RateLimit-Remaining": "4980"
            ])
            return (response, Data())
        }

        await #expect(throws: GitHubWatchSubscriptionError.missingNotificationsScope) {
            _ = try await client.getSubscription(owner: "alice", repo: "foo")
        }
        await #expect(throws: GitHubWatchSubscriptionError.missingNotificationsScope) {
            _ = try await client.putSubscription(owner: "alice", repo: "foo", subscribed: true, ignored: false)
        }
        await #expect(throws: GitHubWatchSubscriptionError.missingNotificationsScope) {
            try await client.deleteSubscription(owner: "alice", repo: "foo")
        }
        #expect(URLProtocolStub.receivedRequests.compactMap(\.httpMethod) == ["GET", "PUT", "DELETE"])
    }

    @Test("通知权限足够时，GET 关注状态的 404 仍保持原语义", arguments: ["public_repo, notifications", "repo"])
    func watchSubscriptionNotFoundWithRequiredScope(scopes: String) async {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            (httpResponse(404, request.url!, ["X-OAuth-Scopes": scopes]), Data())
        }

        await #expect {
            _ = try await client.getSubscription(owner: "alice", repo: "foo")
        } throws: { error in
            if case NetworkError.notFound = error { return true }
            return false
        }
    }

    @Test("订阅限流保留限流错误，即使 token 没有通知 scope")
    func watchSubscriptionRateLimitIsNotMissingScope() async {
        let client = makeClient()
        URLProtocolStub.requestHandler = { request in
            let response = httpResponse(403, request.url!, [
                "X-OAuth-Scopes": "public_repo",
                "X-RateLimit-Remaining": "0"
            ])
            return (response, Data(#"{"message":"API rate limit exceeded"}"#.utf8))
        }

        await #expect {
            try await client.deleteSubscription(owner: "alice", repo: "foo")
        } throws: { error in
            if case NetworkError.rateLimited = error { return true }
            return false
        }
    }

    @Test("主动刷新仓库资料绕过本地 HTTP 缓存", arguments: [false, true])
    func repoMetadataRefreshRespectsCachePolicy(forceRefresh: Bool) async throws {
        let client = makeClient()
        let json = """
        {
          "id": 1, "name": "foo", "full_name": "alice/foo",
          "owner": {"id": 10, "login": "alice"},
          "stargazers_count": 100, "forks_count": 5, "watchers_count": 100,
          "subscribers_count": 7, "html_url": "https://github.com/alice/foo",
          "private": false, "fork": false, "archived": false
        }
        """
        URLProtocolStub.requestHandler = { request in
            (httpResponse(200, request.url!), Data(json.utf8))
        }

        let repo = try await client.repo(owner: "alice", repo: "foo", forceRefresh: forceRefresh)
        #expect(repo.subscribersCount == 7)
        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(request.url?.path == "/repos/alice/foo")
        #expect(request.cachePolicy == (forceRefresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy))
    }

    @Test("仓库资料区分 Discussions 开启、关闭和未知", arguments: [true, false, nil] as [Bool?])
    func repoMetadataDecodesDiscussionAvailability(expected: Bool?) async throws {
        let client = makeClient()
        let discussionsField = expected.map { ", \"has_discussions\": \($0)" } ?? ""
        let json = """
        {
          "id": 1, "name": "foo", "full_name": "alice/foo",
          "owner": {"id": 10, "login": "alice"},
          "stargazers_count": 100, "forks_count": 5, "watchers_count": 100,
          "html_url": "https://github.com/alice/foo",
          "private": false, "fork": false, "archived": false\(discussionsField)
        }
        """
        URLProtocolStub.requestHandler = { request in
            (httpResponse(200, request.url!), Data(json.utf8))
        }

        let repo = try await client.repo(owner: "alice", repo: "foo")
        #expect(repo.hasDiscussions == expected)
    }

    @Test("stargazers: 解析 starred_at、分页并使用专用 Accept")
    func stargazersDecodeTimestampAndPagination() async throws {
        let client = makeClient()
        let json = """
        [
          {
            "starred_at": "2026-07-01T08:30:00Z",
            "user": {
              "login": "private-user-name",
              "id": 42
            }
          }
        ]
        """.data(using: .utf8)!

        URLProtocolStub.requestHandler = { request in
            let response = httpResponse(200, request.url!, [
                "Link": "<https://api.test.invalid/repos/alice/foo/stargazers?page=2&per_page=100>; rel=\"next\""
            ])
            return (response, json)
        }

        let result = try await client.stargazers(
            owner: "alice",
            repo: "foo",
            page: 1,
            perPage: 100
        )

        #expect(result.value == [
            GitHubStargazerDTO(starredAt: "2026-07-01T08:30:00Z")
        ])
        #expect(result.linkHeader.nextPage == 2)

        let request = try #require(URLProtocolStub.receivedRequests.first)
        #expect(request.url?.path == "/repos/alice/foo/stargazers")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.star+json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")

        let requestURL = try #require(request.url)
        let components = try #require(
            URLComponents(url: requestURL, resolvingAgainstBaseURL: false)
        )
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) }
        )
        #expect(query["page"] == "1")
        #expect(query["per_page"] == "100")
    }
}
