//
//  ReleasesAPI.swift
//  Starcat
//
//  GET /repos/{owner}/{repo}/releases 端点封装（HOM-47 Release 订阅追踪）。
//
//  设计要点：
//  - 仅拉第一页（按 GitHub 默认排序，最新的在前）；订阅追踪和活动页详情先消费本地缓存
//  - perPage 由调用方控制，GitHub 上限 100。首次订阅 / 后台轮询可取满第一页，避免
//    过早丢失近期版本历史；如未来要"同步全量历史 Release"再加翻页支持。
//  - 不带 ETag/If-None-Match 条件请求：MVP 阶段保持简单；P2 可扩展
//  - 404 是预期行为（仓库无任何 Release），调用方需 catch 并退化"无 Release 占位"
//

import Foundation

extension GitHubAPIClient {

    /// 拉取一页 Releases。
    /// - Parameters:
    ///   - owner: 仓库 owner（与 GitHub URL 中的 owner 一致）
    ///   - repo: 仓库 name
    ///   - perPage: 每页条数，默认 10，上限 100（GitHub 限制）
    /// - Returns: APIResponse 包装 [GitHubReleaseDTO]，元素按 published_at desc 排序
    /// - Throws: 404 → `.notFound`（无 Release）；其它 → 同 GitHubAPIClient 通用错误
    func releases(owner: String, repo: String, perPage: Int = 100) async throws -> APIResponse<[GitHubReleaseDTO]> {
        try await releases(path: AppEndpoints.GitHubREST.Paths.repoReleases(owner: owner, repo: repo), perPage: perPage)
    }

    /// Release rows are keyed by repo ID, including after a rename or a path being reused.
    func releases(for repo: Repo, perPage: Int) async throws -> APIResponse<[GitHubReleaseDTO]> {
        try await releases(path: "/repositories/\(repo.id)/releases", perPage: perPage)
    }

    private func releases(path: String, perPage: Int) async throws -> APIResponse<[GitHubReleaseDTO]> {
        precondition(perPage >= 1 && perPage <= 100, "perPage must be in [1, 100]")
        let query: [URLQueryItem] = [
            URLQueryItem(name: "per_page", value: String(perPage)),
            URLQueryItem(name: "page", value: "1"),
        ]
        return try await get(
            path: path,
            queryItems: query
        )
    }
}
