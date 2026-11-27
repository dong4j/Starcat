//
//  ReadmeHTMLAPI.swift
//  Starcat
//
//  GET /repos/{owner}/{repo}/readme 端点封装（D-02 引入）。
//
//  - Accept: `application/vnd.github.html` → 返回 GitHub 服务端渲染好的 HTML 片段
//    （拒绝 `application/vnd.github.raw` 原始 markdown，理由见 `ReadmeAPI.swift` 头注释）
//  - 支持 If-None-Match / If-Modified-Since 条件请求（304 触发本地缓存命中）
//
//  本文件存在的意义（与 StarsAPI / UserAPI 同风格按端点拆分）：
//  把"业务端点"从底层 `client.getBytes(path:...)` 拼路径写法抽出来，让协议层（D-02
//  `GitHubAPIClientProtocol`）能以业务语义暴露，而非泄漏 path / accept 等实现细节。
//

import Foundation

extension GitHubAPIClient {

    /// Use the stable ID when attaching content to an existing local repository row.
    func repositoryReadme(
        for repo: Repo, markdown: Bool, ifNoneMatch: String?, ifModifiedSince: String?, requestTimeout: TimeInterval?
    ) async throws -> BytesResponse {
        try await getBytes(
            path: "/repositories/\(repo.id)/readme",
            accept: markdown ? "application/vnd.github.raw" : "application/vnd.github.html",
            ifNoneMatch: ifNoneMatch, ifModifiedSince: ifModifiedSince, requestTimeout: requestTimeout
        )
    }

    /// 拉取 README HTML 片段。
    /// 详细 doc 见 `GitHubAPIClientProtocol.readmeHTML(...)`。
    func readmeHTML(
        owner: String,
        repo: String,
        ifNoneMatch: String? = nil,
        ifModifiedSince: String? = nil,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BytesResponse {
        try await getBytes(
            path: AppEndpoints.GitHubREST.Paths.repoReadme(owner: owner, repo: repo),
            accept: "application/vnd.github.html",
            ifNoneMatch: ifNoneMatch,
            ifModifiedSince: ifModifiedSince,
            requestTimeout: requestTimeout
        )
    }

    /// 拉取 README 原始 Markdown 文本。
    /// 详细 doc 见 `GitHubAPIClientProtocol.readmeMarkdown(...)`。
    ///
    /// Accept = `application/vnd.github.raw`，与 HTML 路径同 URL 但 mime 不同，
    /// GitHub 内部分支返回未渲染的原文。
    func readmeMarkdown(
        owner: String,
        repo: String,
        ifNoneMatch: String? = nil,
        ifModifiedSince: String? = nil,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BytesResponse {
        try await getBytes(
            path: AppEndpoints.GitHubREST.Paths.repoReadme(owner: owner, repo: repo),
            accept: "application/vnd.github.raw",
            ifNoneMatch: ifNoneMatch,
            ifModifiedSince: ifModifiedSince,
            requestTimeout: requestTimeout
        )
    }

    /// 拉取指定 path 的 GitHub 渲染 HTML。
    ///
    /// 走 Contents API 而不是 `/readme`：后者只返回 GitHub 认定的默认 README，
    /// 根目录 `README.zh-CN.md` 必须按 path 取。
    func repositoryFileHTML(
        owner: String,
        repo: String,
        path: String,
        ref: String,
        ifNoneMatch: String? = nil,
        requestTimeout: TimeInterval? = nil
    ) async throws -> BytesResponse {
        try await getBytes(
            path: AppEndpoints.GitHubREST.Paths.repoContents(owner: owner, repo: repo, path: path),
            accept: "application/vnd.github.html",
            queryItems: [URLQueryItem(name: "ref", value: ref)],
            ifNoneMatch: ifNoneMatch,
            requestTimeout: requestTimeout
        )
    }
}
