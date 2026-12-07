//
//  GitHubAccountVault.swift
//  Starcat
//
//  GitHub 账号列表与当前凭据共用一次加密写入。账号 ID 不随 GitHub 用户名变化。
//

import Foundation

/// 设置页可以读取的账号摘要。凭据只留在加密存储和登录流程中。
struct SavedGitHubAccount: Codable, Equatable, Identifiable, Sendable {
    let id: Int64
    let login: String
    let name: String?
    let avatarURL: String?
    let avatarVersion: String?

    init(_ user: GitHubUserDTO) {
        id = user.id
        login = user.login
        name = user.name
        avatarURL = user.avatarUrl
        avatarVersion = user.updatedAt
    }

    var displayName: String {
        name.flatMap { $0.isEmpty ? nil : $0 } ?? login
    }

    var cachedUser: GitHubUserDTO {
        GitHubUserDTO(id: id, login: login, name: name, avatarUrl: avatarURL, updatedAt: avatarVersion)
    }
}

/// 活跃指针、资料摘要和各账号令牌保存在同一个加密文件条目中。
struct GitHubAccountVault: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let account: SavedGitHubAccount
        var token: String?
    }

    var activeID: Int64?
    var entries: [Int64: Entry] = [:]

    var activeToken: String? {
        activeID.flatMap { entries[$0]?.token }
    }

    mutating func activate(_ user: GitHubUserDTO, token: String) {
        entries[user.id] = Entry(account: SavedGitHubAccount(user), token: token)
        activeID = user.id
    }

    mutating func expire(_ id: Int64) {
        entries[id]?.token = nil
        if activeID == id { activeID = nil }
    }

    mutating func signOut(_ id: Int64?) {
        if let id { entries.removeValue(forKey: id) }
        activeID = nil
    }
}
