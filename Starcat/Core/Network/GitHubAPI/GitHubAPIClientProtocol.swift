//
//  GitHubAPIClientProtocol.swift
//  Starcat
//
//  GitHub API 客户端协议层（D-02 引入）。
//
//  存在意义：把 `GitHubAPIClient` actor 抽象为协议，让 `SyncManager` / `AuthSession` /
//  `ReadmeAPI` 等调用方依赖协议而非具体 actor，从而能写"完全脱离网络"的单元测试
//  （把 Mock 实现塞到测试 target 即可）。
//
//  设计取舍：
//  - **只暴露业务端点**（starredRepos / getCurrentUser / unstar / star / readmeHTML），
//    不暴露底层 `get<T>` / `delete` / `put` / `getBytes`
//    原因：①调用方真正需要 mock 的就是业务行为；②底层 generic `get<T>` 在协议层
//    需要泛型 method + 全部业务调用都已经走业务端点封装好了；③业务端点本身已经决定了
//    path / query / accept 等，mock 时只需要给一个 Result，远比 mock 底层灵活
//  - **README 端点新建 `readmeHTML(owner:repo:ifNoneMatch:ifModifiedSince:)`** ，
//    包装原 `ReadmeAPI` 直接使用 `client.getBytes(path: "/repos/...")` 的拼路径写法。
//    实现见 `ReadmeHTMLAPI.swift`（与 StarsAPI / UserAPI 同风格按端点拆分）。
//  - `Sendable` 约束：保留 actor 自动 Sendable 的语义；调用方都是 await
//
//  Mock 落地（D-14 配套）：测试 target 写 `final class MockGitHubAPIClient: GitHubAPIClientProtocol`，
//  每个 method 用闭包 / Result 控制返回值，单测就能脱离 URLSession 完全运行。
//

import Foundation

protocol GitHubAPIClientProtocol: Sendable {
    /// 进程缓存按凭据客户端隔离；切账号还会清空缓存代际，不缓存 token 本身。
    var fileTreeCacheScope: String { get }

    // MARK: - Stars

    /// 拉取一页 starred repos。
    /// - Parameter ifNoneMatch: W4-4 C2 条件请求 ETag；命中(304) 时实现方应抛 `NetworkError.notModified(etag:)`。
    /// - Returns: APIResponse 含 [StarredRepoDTO] + LinkHeader（分页信息）+ RateLimitInfo + ETag
    func starredRepos(page: Int, perPage: Int, ifNoneMatch: String?) async throws -> APIResponse<[StarredRepoDTO]>

    /// 取消 star。
    func unstar(owner: String, repo: String) async throws

    /// 重新 star。
    func star(owner: String, repo: String) async throws

    // MARK: - User

    /// 获取当前授权用户信息（同时充当 token 健康检查 — 401 即代表 token 失效）。
    func getCurrentUser() async throws -> GitHubUserDTO

    /// 获取当前授权用户信息，可显式绕过 `URLCache`。
    ///
    /// 为什么需要这个重载：GitHub `/user` 响应带 `Cache-Control: private, max-age=60`，
    /// 用户点「刷新个人信息」后 60 秒内再点，`URLSession` 会把上一次的 200 响应直接复用，
    /// 界面看起来"刷新无效"。`forceRefresh: true` 把请求改成
    /// `.reloadIgnoringLocalCacheData`，保证手动刷新一定打到服务端。
    ///
    /// 默认实现委托给 `getCurrentUser()`，让只关心业务行为的测试 Mock 不必额外实现。
    func getCurrentUser(forceRefresh: Bool) async throws -> GitHubUserDTO

    /// 获取任意用户公开 profile（`GET /users/{login}`）。
    ///
    /// 与 `getCurrentUser` 不同：这是「别人」的资料，公开端点无需鉴权，也不含 `status`
    /// （status 是当前登录用户经 GraphQL `viewer.status` 补充的字段）。
    func getUser(login: String) async throws -> GitHubUserDTO

    /// 获取任意用户公开社交账号（`GET /users/{login}/social_accounts`）。
    func getUserSocialAccounts(login: String) async throws -> [GitHubSocialAccountDTO]

    /// 当前用户是否已关注 `login`（`GET /user/following/{login}`）。
    /// 204 = 已关注，404 = 未关注。
    func isFollowing(login: String) async throws -> Bool

    /// 关注用户（`PUT /user/following/{login}`）。
    /// 需要 `user:follow` scope；本项目 `user` 父 scope 已覆盖，无需额外授权。
    func follow(login: String) async throws

    /// 取消关注用户（`DELETE /user/following/{login}`）。
    func unfollow(login: String) async throws

    /// 获取指定用户的贡献草坪（近 1 年，GraphQL `user(login:)`）。
    ///
    /// 支持任意公开用户（`login` 可传当前用户或任意 owner）。GraphQL 返回公开贡献，
    /// 私有贡献仅本人可见。
    func contributionCalendar(login: String) async throws -> ContributionCalendarPayload

    // MARK: - Repo

    /// 获取单个仓库完整元数据（2026-06-08 引入，Weekly 详情页本地缓存未命中时回源用）。
    ///
    /// - Parameter forceRefresh: 主动刷新时跳过本地 HTTP 缓存，避免写入后读到旧计数。
    /// - Returns: 完整的 `GitHubRepoDTO`（含 description / language / stargazers_count /
    ///   topics / license / created_at / updated_at / pushed_at 等字段）。
    /// - Throws: 网络层 `NetworkError`（404 / 401 / RateLimit 等）。
    func repo(owner: String, repo: String, forceRefresh: Bool) async throws -> GitHubRepoDTO
    func repo(id: Int64, owner: String, name: String) async throws -> GitHubRepoDTO
    func repositoryReadme(
        for repo: Repo, markdown: Bool, ifNoneMatch: String?, ifModifiedSince: String?, requestTimeout: TimeInterval?
    ) async throws -> BytesResponse
    func releases(for repo: Repo, perPage: Int) async throws -> APIResponse<[GitHubReleaseDTO]>

    /// 自己的 fork：上游身份 + 默认分支 ahead/behind。
    ///
    /// parent 来自 `GET /repos`；ahead/behind 走 GraphQL `ref.compare`，避免 REST compare
    /// 把整段 files/commits 拉回来。compare 失败时仍返回 parent，计数为 nil。
    ///
    /// - Parameter restFallback: 仅首次进入详情为 true。Sync 成功后的刷新关掉它，
    ///   避免 awesome-* 这类巨大 diff 把 REST compare 打到超时，看起来像同步失败。
    func forkRelation(owner: String, repo: String, restFallback: Bool) async throws -> GitHubForkRelation

    /// `POST /repos/{owner}/{repo}/merge-upstream`。409 由 `NetworkError.clientError` 抛出。
    func mergeUpstream(owner: String, repo: String, branch: String) async throws -> GitHubMergeUpstreamResult

    /// GitHub Repository Search。返回 APIResponse 以保留 rate-limit 与分页响应头。
    func searchRepositories(
        query: GitHubRepositorySearchQuery,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<GitHubRepositorySearchDTO>

    /// 拉取单个仓库按字节统计的语言分布（详情 Hero 进入后按需加载）。
    func repositoryLanguages(owner: String, repo: String) async throws -> [String: Int]

    /// 拉取仓库在指定 ref 上的递归 git tree（详情页按文件勾选下载）。
    ///
    /// `ref` 用默认分支或 `HEAD`。截断由 DTO 的 `truncated` 表达，不在这里抛错。
    func repositoryGitTree(owner: String, repo: String, ref: String) async throws -> GitHubGitTreeDTO

    /// 截断递归树时逐级补查；调用方负责预算和完整性，禁止将 tree SHA 当作 commit SHA。
    func repositoryGitTreeLevel(owner: String, repo: String, ref: String) async throws -> GitHubGitTreeDTO

    /// 拉取仓库分支名（文件浏览器切树）。分页由实现方消化，调用方拿到完整列表。
    func repositoryBranches(owner: String, repo: String) async throws -> [GitHubRepoBranchDTO]

    /// 指定 path 的最近一次提交；没有提交时返回 nil。
    func repositoryLatestCommit(
        owner: String,
        repo: String,
        path: String,
        ref: String
    ) async throws -> GitHubCommitSummaryDTO?

    // MARK: - Readme

    /// 拉取 README（GitHub 服务端渲染的 HTML 片段）。
    /// - Parameters:
    ///   - owner / repo: 仓库 owner 与 name
    ///   - ifNoneMatch: 上次响应保存的 ETag；非空时带 If-None-Match → 304 命中本地缓存
    ///   - ifModifiedSince: 上次响应保存的 Last-Modified；与 ifNoneMatch 等效，二选一即可
    /// - Returns: 字节响应 + ETag / Last-Modified / notModified 标志
    /// - Throws: 404 / 401 / RateLimit / 5xx 等 `NetworkError`
    func readmeHTML(
        owner: String,
        repo: String,
        ifNoneMatch: String?,
        ifModifiedSince: String?,
        requestTimeout: TimeInterval?
    ) async throws -> BytesResponse

    /// 拉取 README 原始 Markdown 文本（决策 E3：按需懒补全）。
    ///
    /// 与 `readmeHTML` 并列、不替换。HTML 是 WebView 渲染主路径，Markdown 走"AI / 向量化按需补"
    /// 路径，落到 `readmes.content`。详见 `docs/3-设计/详细设计/26-向量搜索改进.md` § 3.2。
    ///
    /// - Parameters:
    ///   - owner / repo: 仓库 owner 与 name
    ///   - ifNoneMatch: 上次响应保存的 ETag；非空时带 If-None-Match → 304 命中本地缓存
    ///   - ifModifiedSince: 上次响应保存的 Last-Modified；与 ifNoneMatch 等效，二选一即可
    /// - Returns: 字节响应 + ETag / Last-Modified / notModified 标志
    /// - Throws: 404 / 401 / RateLimit / 5xx 等 `NetworkError`
    func readmeMarkdown(
        owner: String,
        repo: String,
        ifNoneMatch: String?,
        ifModifiedSince: String?,
        requestTimeout: TimeInterval?
    ) async throws -> BytesResponse

    /// 拉取仓库内指定文件的 GitHub 渲染 HTML（Contents API）。
    ///
    /// 与 `/readme` 不同：这里按 path 取任意 Markdown，用来打开语言版 / CONTRIBUTING 等。
    func repositoryFileHTML(
        owner: String,
        repo: String,
        path: String,
        ref: String,
        ifNoneMatch: String?,
        requestTimeout: TimeInterval?
    ) async throws -> BytesResponse

    // MARK: - Subscription (Watch)

    func getSubscription(owner: String, repo: String) async throws -> GitHubSubscriptionDTO
    func putSubscription(owner: String, repo: String, subscribed: Bool, ignored: Bool) async throws -> GitHubSubscriptionDTO
    func deleteSubscription(owner: String, repo: String) async throws

    // MARK: - Releases (HOM-47)

    /// 拉取一页 Releases（按 GitHub 默认排序，最新在前）。
    func releases(owner: String, repo: String, perPage: Int) async throws -> APIResponse<[GitHubReleaseDTO]>

    // MARK: - Events（Activity 公告与关注 PR-2，2026-06-16）

    /// 拉取「我关注的人/组织」最近的公开活动 feed。
    ///
    /// - Parameter ifNoneMatch: 上次响应保存的 ETag；304 命中时实现方抛
    ///   `NetworkError.notModified(etag:)`，与 Stars / Readme 端点同款契约。
    /// - Returns: `APIResponse<[GitHubEventDTO]>` —— linkHeader 永远为 `(nil, nil)`
    ///   （events 不分页，是 30 天滑动窗口）。
    func receivedEvents(
        username: String,
        perPage: Int,
        ifNoneMatch: String?
    ) async throws -> APIResponse<[GitHubEventDTO]>

    // MARK: - Notifications inbox（2026-08-19）

    /// `GET /notifications`。304 时 `notModified == true` 且 `threads` 为空，不抛 `notModified`。
    func listNotifications(
        all: Bool,
        since: String?,
        page: Int,
        perPage: Int,
        ifModifiedSince: String?
    ) async throws -> GitHubNotificationsListResponse

    /// `GET subject.url` 补全请求人 / 正文 / 官方 html_url。
    func hydrateNotificationSubject(path: String) async throws -> GitHubNotificationSubjectHydration

    /// `GET .../issues/{n}/comments`。失败由调用方忽略，正文仍可用。
    func listNotificationIssueComments(path: String) async throws -> [GitHubNotificationComment]

    /// `GET .../issues/{n}/timeline`。事件流打开时用；未知 event 由解析层丢掉。
    func listNotificationIssueTimeline(path: String) async throws -> [GitHubNotificationIssueTimelineItem]

    /// `POST .../issues/{n}/comments`。公开仓库用现有 `public_repo`；私有仓可能 404。
    func createNotificationIssueComment(path: String, body: String) async throws -> GitHubNotificationComment

    /// `PATCH .../issues/comments/{id}`。公开仓 `public_repo`；私仓 / 非作者可能 403/404。
    func updateNotificationIssueComment(path: String, body: String) async throws

    /// `PATCH .../issues/{n}` 只改 `body`。开帖人才能成功。
    func updateNotificationIssueBody(path: String, body: String) async throws

    /// `PATCH /notifications/threads/{id}` 标已读。成功含 205。
    func markNotificationThreadRead(id: String) async throws

    /// `DELETE /notifications/threads/{id}` 标 Done，从 GitHub inbox 拿掉。成功含 204。
    func markNotificationThreadDone(id: String) async throws

    /// `PATCH .../issues/{n}` 改 `state`。公开仓 `public_repo` 即可；私仓可能 404。
    func updateNotificationIssueState(path: String, state: String) async throws

    /// 把图片传到 `uploads.github.com/user-attachments/assets`，返回可写进评论 Markdown 的 URL。
    /// 未文档化；公开仓 `public_repo` 即可，私仓可能 404。
    func uploadUserAttachment(
        fileName: String,
        contentType: String,
        repositoryID: Int64,
        data: Data
    ) async throws -> URL

    // MARK: - Organization Issues（2026-08-21）

    /// 拉取当前用户在指定组织内可见的一页 Issue；实现方必须排除 Pull Request。
    func organizationIssues(
        organization: String,
        state: GitHubOrganizationIssueState,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<[GitHubOrganizationIssue]>

    // MARK: - Repo Issues（详情页 Issues 浮层，2026-11-01）

    /// 拉取单仓库一页 Issue（`sort=updated`）；实现方必须排除 Pull Request。
    func repoIssues(
        owner: String,
        repo: String,
        state: GitHubRepoIssueState,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<[GitHubRepoIssue]>

    /// `/search/issues`。`query` 由调用方拼完整限定词（`repo:` + `is:issue` 必须带上）。
    func searchIssues(
        query: String,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<GitHubRepoIssueSearchResult>

    /// `POST /repos/{owner}/{repo}/issues`。公开仓 `public_repo` 即可；私仓可能 404。
    func createRepoIssue(
        owner: String,
        repo: String,
        title: String,
        body: String?
    ) async throws -> GitHubRepoIssue

    /// 拉取 `.github/ISSUE_TEMPLATE` 下的模板原文（`.md` / `.yml`，跳过 config.yml）。
    /// 无目录（404）返回空数组；AI 按 Issue 模板生成用（2026-11-01）。
    func issueTemplates(
        owner: String,
        repo: String
    ) async throws -> [GitHubIssueTemplate]

    // MARK: - Security Advisories（Activity 公告与关注 PR-3，2026-06-17）

    /// 拉取单个仓库的 Security Advisory 列表（可能为空数组）。
    func securityAdvisories(owner: String, repo: String) async throws -> APIResponse<[GitHubSecurityAdvisoryDTO]>
}

extension GitHubAPIClientProtocol {
    func repo(owner: String, repo: String) async throws -> GitHubRepoDTO {
        try await self.repo(owner: owner, repo: repo, forceRefresh: false)
    }

    func repo(id: Int64, owner: String, name: String) async throws -> GitHubRepoDTO {
        try await repo(owner: owner, repo: name, forceRefresh: true)
    }

    func repositoryReadme(
        for repo: Repo, markdown: Bool, ifNoneMatch: String?, ifModifiedSince: String?, requestTimeout: TimeInterval?
    ) async throws -> BytesResponse {
        if markdown {
            return try await readmeMarkdown(
                owner: repo.owner, repo: repo.name, ifNoneMatch: ifNoneMatch,
                ifModifiedSince: ifModifiedSince, requestTimeout: requestTimeout
            )
        }
        return try await readmeHTML(
            owner: repo.owner, repo: repo.name, ifNoneMatch: ifNoneMatch,
            ifModifiedSince: ifModifiedSince, requestTimeout: requestTimeout
        )
    }

    func releases(for repo: Repo, perPage: Int) async throws -> APIResponse<[GitHubReleaseDTO]> {
        try await releases(owner: repo.owner, repo: repo.name, perPage: perPage)
    }

    var fileTreeCacheScope: String { String(reflecting: Self.self) }
    func repositoryGitTreeLevel(owner: String, repo: String, ref: String) async throws -> GitHubGitTreeDTO {
        throw NetworkError.clientError(statusCode: 501, message: "Non-recursive git tree is not implemented")
    }

    /// 旧的窄用途 Mock 不需要社交账号；实际调用时明确失败，避免伪造“没有链接”。
    func getUserSocialAccounts(login: String) async throws -> [GitHubSocialAccountDTO] {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "User social accounts are not implemented by this client"
        )
    }

    /// 旧 Mock 的兼容默认实现；调用语言端点时必须显式提供结果，不能伪造空分布。
    func repositoryLanguages(owner: String, repo: String) async throws -> [String: Int] {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "Repository languages are not implemented by this client"
        )
    }

    /// 旧 Mock 默认失败，避免测试在未 stub 时拿到空树当成「仓库没文件」。
    func repositoryGitTree(owner: String, repo: String, ref: String) async throws -> GitHubGitTreeDTO {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "Repository git tree is not implemented by this client"
        )
    }

    /// 旧 Mock 默认失败；分支列表不能伪造空数组，否则 UI 会以为仓库没有分支。
    func repositoryBranches(owner: String, repo: String) async throws -> [GitHubRepoBranchDTO] {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "Repository branches are not implemented by this client"
        )
    }

    func repositoryLatestCommit(
        owner: String,
        repo: String,
        path: String,
        ref: String
    ) async throws -> GitHubCommitSummaryDTO? {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "Repository commits are not implemented by this client"
        )
    }

    /// 未指定超时的既有调用保持默认 URLSession 策略；RAG 构建会显式传入短超时。
    func readmeHTML(
        owner: String,
        repo: String,
        ifNoneMatch: String?,
        ifModifiedSince: String?
    ) async throws -> BytesResponse {
        try await readmeHTML(
            owner: owner,
            repo: repo,
            ifNoneMatch: ifNoneMatch,
            ifModifiedSince: ifModifiedSince,
            requestTimeout: nil
        )
    }

    func readmeMarkdown(
        owner: String,
        repo: String,
        ifNoneMatch: String?,
        ifModifiedSince: String?
    ) async throws -> BytesResponse {
        try await readmeMarkdown(
            owner: owner,
            repo: repo,
            ifNoneMatch: ifNoneMatch,
            ifModifiedSince: ifModifiedSince,
            requestTimeout: nil
        )
    }

    func repositoryFileHTML(
        owner: String,
        repo: String,
        path: String,
        ref: String,
        ifNoneMatch: String?,
        requestTimeout: TimeInterval?
    ) async throws -> BytesResponse {
        throw NetworkError.clientError(
            statusCode: 501,
            message: "Repository file HTML is not implemented by this client"
        )
    }

    func repositoryFileHTML(
        owner: String,
        repo: String,
        path: String,
        ref: String,
        ifNoneMatch: String?
    ) async throws -> BytesResponse {
        try await repositoryFileHTML(
            owner: owner,
            repo: repo,
            path: path,
            ref: ref,
            ifNoneMatch: ifNoneMatch,
            requestTimeout: nil
        )
    }
}

// MARK: - Conformance

/// `GitHubAPIClient` actor 已经实现了所有要求的方法（在 StarsAPI / UserAPI / ReadmeHTMLAPI
/// extension 中），这里只需空 conformance 声明。
extension GitHubAPIClient: GitHubAPIClientProtocol {}

extension GitHubAPIClientProtocol {
    /// 默认实现：忽略 `forceRefresh`，退化为普通请求。
    /// 生产实现（`GitHubAPIClient`）会覆写它并真正切换 cache policy。
    func getCurrentUser(forceRefresh: Bool) async throws -> GitHubUserDTO {
        try await getCurrentUser()
    }

    /// 旧 Mock 的兼容默认实现；任何实际搜索调用都会明确失败，不会伪造空结果。
    func searchRepositories(
        query: GitHubRepositorySearchQuery,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<GitHubRepositorySearchDTO> {
        throw NetworkError.clientError(statusCode: 501, message: "Repository search is not implemented by this client")
    }

    func listNotifications(
        all: Bool,
        since: String?,
        page: Int,
        perPage: Int,
        ifModifiedSince: String?
    ) async throws -> GitHubNotificationsListResponse {
        throw NetworkError.clientError(statusCode: 501, message: "Notifications inbox is not implemented by this client")
    }

    func hydrateNotificationSubject(path: String) async throws -> GitHubNotificationSubjectHydration {
        throw NetworkError.clientError(statusCode: 501, message: "Notification subject hydration is not implemented by this client")
    }

    func listNotificationIssueComments(path: String) async throws -> [GitHubNotificationComment] {
        throw NetworkError.clientError(statusCode: 501, message: "Notification comments are not implemented by this client")
    }

    func listNotificationIssueTimeline(path: String) async throws -> [GitHubNotificationIssueTimelineItem] {
        throw NetworkError.clientError(statusCode: 501, message: "Notification issue timeline is not implemented by this client")
    }

    func createNotificationIssueComment(path: String, body: String) async throws -> GitHubNotificationComment {
        throw NetworkError.clientError(statusCode: 501, message: "Create notification comment is not implemented by this client")
    }

    func updateNotificationIssueComment(path: String, body: String) async throws {
        throw NetworkError.clientError(statusCode: 501, message: "Update notification comment is not implemented by this client")
    }

    func updateNotificationIssueBody(path: String, body: String) async throws {
        throw NetworkError.clientError(statusCode: 501, message: "Update notification issue body is not implemented by this client")
    }

    func markNotificationThreadRead(id: String) async throws {
        throw NetworkError.clientError(statusCode: 501, message: "Mark notification thread read is not implemented by this client")
    }

    func markNotificationThreadDone(id: String) async throws {
        throw NetworkError.clientError(statusCode: 501, message: "Mark notification thread done is not implemented by this client")
    }

    func updateNotificationIssueState(path: String, state: String) async throws {
        throw NetworkError.clientError(statusCode: 501, message: "Update notification issue state is not implemented by this client")
    }

    func uploadUserAttachment(
        fileName: String,
        contentType: String,
        repositoryID: Int64,
        data: Data
    ) async throws -> URL {
        throw NetworkError.clientError(statusCode: 501, message: "User attachment upload is not implemented by this client")
    }

    func organizationIssues(
        organization: String,
        state: GitHubOrganizationIssueState,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<[GitHubOrganizationIssue]> {
        throw NetworkError.clientError(statusCode: 501, message: "Organization Issues is not implemented by this client")
    }

    func repoIssues(
        owner: String,
        repo: String,
        state: GitHubRepoIssueState,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<[GitHubRepoIssue]> {
        throw NetworkError.clientError(statusCode: 501, message: "Repo Issues is not implemented by this client")
    }

    func searchIssues(
        query: String,
        page: Int,
        perPage: Int
    ) async throws -> APIResponse<GitHubRepoIssueSearchResult> {
        throw NetworkError.clientError(statusCode: 501, message: "Issue search is not implemented by this client")
    }

    func createRepoIssue(
        owner: String,
        repo: String,
        title: String,
        body: String?
    ) async throws -> GitHubRepoIssue {
        throw NetworkError.clientError(statusCode: 501, message: "Create repo issue is not implemented by this client")
    }

    func issueTemplates(
        owner: String,
        repo: String
    ) async throws -> [GitHubIssueTemplate] {
        throw NetworkError.clientError(statusCode: 501, message: "Issue templates is not implemented by this client")
    }

    func forkRelation(owner: String, repo: String, restFallback: Bool) async throws -> GitHubForkRelation {
        throw NetworkError.clientError(statusCode: 501, message: "Fork relation is not implemented by this client")
    }

    func forkRelation(owner: String, repo: String) async throws -> GitHubForkRelation {
        try await forkRelation(owner: owner, repo: repo, restFallback: true)
    }

    func mergeUpstream(owner: String, repo: String, branch: String) async throws -> GitHubMergeUpstreamResult {
        throw NetworkError.clientError(statusCode: 501, message: "Merge upstream is not implemented by this client")
    }
}
