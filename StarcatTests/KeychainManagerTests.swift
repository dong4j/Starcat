//
//  KeychainManagerTests.swift
//  StarcatTests
//
//  验证加密凭据文件的读写、命名空间和缓存失效。
//

import Testing
import Foundation
@testable import Starcat

@Suite("KeychainManager")
final class KeychainManagerTests {
    private let directory: URL
    private let file: URL
    private let manager: KeychainManager

    init() throws {
        // 每个用例都有独立目录与缓存，写入和恢复出厂都不会碰到本机凭据。
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("credentials.json")
        self.directory = directory
        self.file = file
        manager = KeychainManager(credentialsFile: file)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test("ping 自检：写读一致")
    func selfCheckSucceeds() throws {
        try manager.ping()
    }

    @Test("旧版单账号 GitHub token 写读删")
    func githubTokenRoundTrip() throws {
        try manager.storeGithubToken("legacy-token")
        #expect(try KeychainManager(credentialsFile: file).loadGithubToken() == "legacy-token")
        try manager.deleteGithubToken()
        #expect(try KeychainManager(credentialsFile: file).loadGithubToken() == nil)
    }

    @Test("AI key 写读删")
    func aiKeyRoundTrip() throws {
        try manager.storeAIKey("test-ai-key")
        #expect(try manager.loadAIKey() == "test-ai-key")
        try manager.deleteAIKey()
        #expect(try manager.loadAIKey() == nil)
    }

    @Test("AI provider key 按 profile 隔离")
    func aiProviderKeyRoundTrip() throws {
        try manager.storeAIKey("key-a", forProvider: "provider-a")
        try manager.storeAIKey("key-b", forProvider: "provider-b")

        #expect(try manager.loadAIKey(forProvider: "provider-a") == "key-a")
        #expect(try manager.loadAIKey(forProvider: "provider-b") == "key-b")

        try manager.deleteAIKey(forProvider: "provider-a")
        #expect(try manager.loadAIKey(forProvider: "provider-a") == nil)
        #expect(try manager.loadAIKey(forProvider: "provider-b") == "key-b")
    }

    @Test("Service API key 按 serviceID 隔离，同名 AI key 不受影响")
    func serviceAPIKeyRoundTrip() throws {
        try manager.storeServiceAPIKey("service-key-a", forService: "service-a")
        try manager.storeServiceAPIKey("service-key-b", forService: "service-b")
        try manager.storeAIKey("ai-key-a", forProvider: "service-a")

        #expect(try manager.loadServiceAPIKey(forService: "service-a") == "service-key-a")
        #expect(try manager.loadServiceAPIKey(forService: "service-b") == "service-key-b")
        #expect(try manager.loadAIKey(forProvider: "service-a") == "ai-key-a")

        try manager.deleteServiceAPIKey(forService: "service-a")
        #expect(try manager.loadServiceAPIKey(forService: "service-a") == nil)
        #expect(try manager.loadServiceAPIKey(forService: "service-b") == "service-key-b")
        #expect(try manager.loadAIKey(forProvider: "service-a") == "ai-key-a")
    }

    @Test("当前账号令牌重复读取命中缓存，更新和删除立即生效")
    func githubTokenReadsHitProcessCache() throws {
        try manager.saveGitHubAccounts(activeVault())
        let reader = KeychainManager(credentialsFile: file)
        try #require(try reader.loadGithubToken() == "initial-token")
        #expect(try reader.loadGithubToken() == "initial-token")

        try reader.storeGithubToken("refreshed-token")
        #expect(try reader.loadGithubToken() == "refreshed-token")
        #expect(try KeychainManager(credentialsFile: file).loadGithubToken() == "refreshed-token")

        try reader.deleteGithubToken()
        #expect(try reader.loadGithubToken() == nil)
        #expect(try KeychainManager(credentialsFile: file).loadGithubToken() == nil)
        #if DEBUG
        #expect(reader.debugGithubTokenFileReadCount == 1)
        #endif
    }

    @Test("恢复出厂删除加密文件并清空 GitHub token 缓存")
    func deleteAllCredentialsInvalidatesGithubTokenCache() throws {
        try manager.saveGitHubAccounts(activeVault())
        try manager.storeAIKey("test-ai-key")
        try #require(try manager.loadGithubToken() == "initial-token")

        try manager.deleteAllCredentials()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try manager.loadGithubToken() == nil)
        #expect(try manager.loadAIKey() == nil)
    }

    private func activeVault() -> GitHubAccountVault {
        var vault = GitHubAccountVault()
        let user = GitHubUserDTO(id: 7, login: "test-account", name: nil, avatarUrl: nil)
        vault.activate(user, token: "initial-token")
        return vault
    }
}
