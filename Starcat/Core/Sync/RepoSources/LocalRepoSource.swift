//
//  LocalRepoSource.swift
//  Starcat
//
//  R-01 RepoSource chain 第一节：从本地 SQLite 查 repo。
//
//  适用场景：Manage 详情（必命中）/ Trending / Weekly 详情页该 repo 已 star
//  （命中后展示 tags / notes / release 三段）。
//
//  已知 GitHub ID 时使用精确身份。纯路径输入按当前名称索引查找。
//

import Foundation

struct LocalRepoSource: RepoSource {
    let name = "LocalRepoSource"

    private let repository: any RepoRepositoryProtocol

    init(repository: any RepoRepositoryProtocol) {
        self.repository = repository
    }

    func tryResolve(owner: String, name: String, hint: StarcatRepoCardDTO?) async throws -> Repo? {
        if let id = hint?.ghRepoId, id > 0 { return try await repository.findById(id) }
        return try await repository.findByOwnerName(owner: owner, name: name)
    }
}
