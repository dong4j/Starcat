//
//  KeychainManager.swift
//  Starcat
//
//  安全存储门面 —— 自 2026-06-01 起已改为「本地加密文件存储」，不再使用 macOS Keychain。
//
//  为什么不再用 Keychain：
//  - ad-hoc 签名（Xcode dev 期默认）+ App Sandbox 下，系统会反复弹「输入开机密码」授权框。
//
//  现在的存储介质：
//  - 单个加密文件 `credentials.json`，与数据库同目录。
//
//  安全约束：
//  - ⚠️ 使用 CryptoKit (AES-GCM) 进行本地加密。密钥派生自硬件 UUID。
//  - 仍然保留 KeychainManager 命名以兼容现有代码。
//

import Foundation

/// 安全存储错误。
enum KeychainError: Error, LocalizedError {
    case writeFailed(underlying: Error)
    case readFailed(underlying: Error)
    case deleteFailed(underlying: Error)
    case encryptionFailed(underlying: Error)
    case decryptionFailed(underlying: Error)
    case selfCheckMismatch

    var errorDescription: String? {
        switch self {
        case .writeFailed(let error):
            return String(format: String.l10n("keychain.error.writeFailedFormat"), error.localizedDescription)
        case .readFailed(let error):
            return String(format: String.l10n("keychain.error.readFailedFormat"), error.localizedDescription)
        case .deleteFailed(let error):
            return String(format: String.l10n("keychain.error.deleteFailedFormat"), error.localizedDescription)
        case .encryptionFailed(let error):
            return String(format: String.l10n("keychain.error.encryptionFailedFormat"), error.localizedDescription)
        case .decryptionFailed(let error):
            return String(format: String.l10n("keychain.error.decryptionFailedFormat"), error.localizedDescription)
        case .selfCheckMismatch:
            return String.l10n("keychain.error.selfCheckMismatch")
        }
    }
}

/// 安全存储门面协议。
protocol KeychainManaging: Sendable {
    func storeGithubToken(_ token: String) throws
    func loadGithubToken() throws -> String?
    func deleteGithubToken() throws
    func loadGitHubAccounts() throws -> GitHubAccountVault
    func saveGitHubAccounts(_ vault: GitHubAccountVault) throws
    func storeProjectAccessCredential(_ credentialJSON: String, userID: Int64?) throws
    func loadProjectAccessCredential(userID: Int64?) throws -> String?
    func deleteProjectAccessCredential(userID: Int64?) throws
    func migrateProjectAccessCredential(_ credentialJSON: String, userID: Int64) throws
    func storeXProjectsCredential(_ credentialJSON: String) throws
    func loadXProjectsCredential() throws -> String?
    func deleteXProjectsCredential() throws

    func storeAIKey(_ key: String) throws
    func loadAIKey() throws -> String?
    func deleteAIKey() throws
    func storeAIKey(_ key: String, forProvider providerID: String) throws
    func loadAIKey(forProvider providerID: String) throws -> String?
    func deleteAIKey(forProvider providerID: String) throws

    // R-01 v1.2 新增（2026-06-10）：自建后端服务 API Key（trending / weekly / sharing / wiki）。
    // BYOK 模式下用户在「设置 → 服务」Tab 填的 Key 走加密本地文件持久化，
    // 与 GitHub Token / AI Key 同等安全级别（AES-GCM）。
    //
    // serviceID 参数：用 `ThirdPartyService.rawValue`（"trending" / "weekly" / "sharing" / "wiki"），
    // 调用方负责传字符串 ID（避免 KeychainManaging 反向依赖业务枚举类型）。
    func storeServiceAPIKey(_ key: String, forService serviceID: String) throws
    func loadServiceAPIKey(forService serviceID: String) throws -> String?
    func deleteServiceAPIKey(forService serviceID: String) throws

    /// 清空 Starcat 本机加密凭据文件中的全部条目。
    ///
    /// 只用于“清空所有数据 / 本地恢复出厂”这类明确的 destructive 操作。
    /// 不要在普通登出里调用：登出只删 GitHub token，AI Key / 服务 Key 等配置
    /// 应继续保留；恢复出厂才需要把这些本机配置一并抹掉。
    func deleteAllCredentials() throws

    func ping() throws
}

/// 默认实现：本地加密文件存储。
final class KeychainManager: KeychainManaging, @unchecked Sendable {

    static let shared = KeychainManager()

    private enum Account {
        static let githubToken = "github_access_token"
        static let githubAccounts = "github_accounts"
        /// GitHub App user token 与现有 OAuth token 必须物理分 account 保存，
        /// 避免项目授权撤销或刷新失败触发现有登录自动登出。
        static let projectAccessCredential = "github_app_user_credential"
        static func projectAccessCredential(userID: Int64?) -> String {
            userID.map { "\(projectAccessCredential)::\($0)" } ?? projectAccessCredential
        }
        static let xProjectsCredential = "x_projects_user_credential"
        static let aiKey = "ai_api_key"
        static let selfCheck = "self_check_canary"
        static func aiKey(providerID: String) -> String {
            "ai_api_key::\(providerID)"
        }

        /// R-01 v1.2：自建后端服务 API Key 命名空间（与 aiKey 解耦，避免 ID 冲突）。
        ///
        /// 形如 `service_api_key::trending` / `service_api_key::weekly` / `service_api_key::sharing` /
        /// `service_api_key::wiki`。
        static func serviceAPIKey(serviceID: String) -> String {
            "service_api_key::\(serviceID)"
        }
    }

    private static let selfCheckCanary = "hello-secure-store"
    private static let credentialsFileName = "credentials.json"

    private let credentialsFileOverride: URL?
    private let lock = NSLock()

    // MARK: - GitHub token 进程内缓存（全仓性能专项 P2-3）
    //
    // 为什么：GitHubAPIClient 的 KeychainTokenProvider 每个请求都调 loadGithubToken()，
    // README 图片代理等路径同样高频。此前每次调用都会 loadAllLocked()（读文件 +
    // AES-GCM 解密 + JSON 解码），高流量网络期间是纯重复开销。
    // 用 `String??` 表达三态：
    // - nil                 → 尚未从文件加载（冷启动）
    // - .some(nil)          → 已确认当前没有 token（缺失也缓存，避免反复读文件）
    // - .some(.some(token)) → 命中
    // 失效路径（关键约束：换号 / 登出必须立刻生效，所以不用 TTL）：
    // - storeGithubToken / deleteGithubToken 走 setValue 写穿缓存
    // - deleteAllCredentials 恢复出厂时清空缓存
    // 只缓存 github token 这一个热点账号；AI Key / 服务 Key 等低频路径维持逐次读文件。
    private var cachedGithubToken: String?? = nil

    #if DEBUG
    /// DEBUG 专用：统计 github token 读路径真正落到加密文件的次数（缓存 miss 数）。
    /// 仅供单测断言"读走缓存、写穿失效"用；Release 不参与编译，零开销。
    private(set) var debugGithubTokenFileReadCount = 0
    #endif

    private init() {
        credentialsFileOverride = nil
    }

    /// 让测试在独立文件上执行真实加密读写及恢复出厂，避免碰到正在使用的凭据。
    init(credentialsFile: URL) {
        credentialsFileOverride = credentialsFile
    }

    private func credentialsFileURL() throws -> URL {
        if let credentialsFileOverride { return credentialsFileOverride }
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw KeychainError.writeFailed(underlying: CocoaError(.fileNoSuchFile))
        }
        let dir = appSupport.appendingPathComponent(AppConstants.bundleIdentifier, isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent(Self.credentialsFileName)
    }

    private func readAllLocked() throws -> [String: String] {
        let url = try credentialsFileURL()
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        }

        // 1. 尝试解密
        var finalData = data
        do {
            finalData = try CryptoManager.shared.decrypt(data)
        } catch {
            // 如果解密失败，尝试作为明文解析（处理 D-16 之前的旧数据）
            AppLog.keychain.info("loadAll: decrypt failed, trying as plain JSON (migration)")
        }

        // 2. 解析 JSON
        do {
            return try JSONDecoder().decode([String: String].self, from: finalData)
        } catch {
            AppLog.keychain.error("loadAll: decode failed: \(error.localizedDescription, privacy: .public)")
            DiagnosticLogStore.record(
                level: .critical,
                visibility: .issue,
                category: "secure-storage",
                operation: "credentials.decode",
                message: "Encrypted credentials file could not be decoded",
                summary: .credentialsUnavailable,
                impact: .dataRisk,
                underlying: DiagnosticEvent.summarize(error), error: error
            )
            throw KeychainError.readFailed(underlying: error)
        }
    }

    private func loadAllLocked() -> [String: String] {
        (try? readAllLocked()) ?? [:]
    }

    private func saveAllLocked(_ dict: [String: String]) throws {
        do {
            let url = try credentialsFileURL()
            let plainData = try JSONEncoder().encodeSorted(dict)

            // 1. 加密数据
            let encryptedData = try CryptoManager.shared.encrypt(plainData)

            // 2. 原子写入
            try encryptedData.write(to: url, options: [.atomic])

            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

            var mutableURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableURL.setResourceValues(values)
        } catch {
            DiagnosticLogStore.record(
                level: .error,
                visibility: .issue,
                category: "secure-storage",
                operation: "credentials.write",
                message: "Encrypted credentials could not be persisted",
                summary: .credentialsUnavailable,
                impact: .dataRisk,
                underlying: DiagnosticEvent.summarize(error), error: error
            )
            if error is KeychainError {
                throw error
            }
            throw KeychainError.writeFailed(underlying: error)
        }
    }

    private func setValue(_ value: String?, forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var dict = try readAllLocked()
        if let value, !value.isEmpty {
            dict[account] = value
        } else {
            dict.removeValue(forKey: account)
        }
        try saveAllLocked(dict)
    }

    private func value(forAccount account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let v = loadAllLocked()[account]
        return (v?.isEmpty == false) ? v : nil
    }

    func storeGithubToken(_ token: String) throws {
        try updateActiveGitHubToken(token.isEmpty ? nil : token)
        AppLog.keychain.info("storeGithubToken: encrypted file write ok")
    }

    func loadGithubToken() throws -> String? {
        // P2-3：先查进程内缓存，miss 才读加密文件。必须直接加锁并调 loadAllLocked()，
        // 不能复用 value(forAccount:) —— NSLock 不可重入，嵌套加锁会死锁。
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedGithubToken {
            AppLog.keychain.info("loadGithubToken: \(cached == nil ? "miss" : "hit", privacy: .public) (cached)")
            return cached
        }
        #if DEBUG
        debugGithubTokenFileReadCount += 1
        #endif
        let values = try readAllLocked()
        let token = if let vault = try decodeGitHubAccounts(values) {
            vault.activeToken
        } else {
            values[Account.githubToken]
        }
        // 空串与缺失等价（与 value(forAccount:) 的归一化语义一致），缓存"确认缺失"态。
        let normalized = (token?.isEmpty == false) ? token : nil
        cachedGithubToken = .some(normalized)
        AppLog.keychain.info("loadGithubToken: \(normalized == nil ? "miss" : "hit", privacy: .public)")
        return normalized
    }

    func deleteGithubToken() throws {
        try updateActiveGitHubToken(nil)
        AppLog.keychain.info("deleteGithubToken: local file removed")
    }

    /// 新版本只在首次验证已有登录时读取旧字段。成功提交账号列表后原子删除旧字段。
    func loadGitHubAccounts() throws -> GitHubAccountVault {
        lock.lock()
        defer { lock.unlock() }
        return try decodeGitHubAccounts(readAllLocked()) ?? GitHubAccountVault()
    }

    func saveGitHubAccounts(_ vault: GitHubAccountVault) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveGitHubAccountsLocked(vault, values: readAllLocked())
    }

    private func decodeGitHubAccounts(_ values: [String: String]) throws -> GitHubAccountVault? {
        guard let encoded = values[Account.githubAccounts] else { return nil }
        do {
            return try JSONDecoder().decode(GitHubAccountVault.self, from: Data(encoded.utf8))
        } catch {
            throw KeychainError.readFailed(underlying: error)
        }
    }

    private func saveGitHubAccountsLocked(_ vault: GitHubAccountVault, values: [String: String]) throws {
        var values = values
        values[Account.githubAccounts] = String(decoding: try JSONEncoder().encode(vault), as: UTF8.self)
        values.removeValue(forKey: Account.githubToken)
        try saveAllLocked(values)
        cachedGithubToken = .some(vault.activeToken)
    }

    /// Gist 授权只更换当前账号令牌。原生登录前的旧字段留给一次性迁移。
    private func updateActiveGitHubToken(_ token: String?) throws {
        lock.lock()
        defer { lock.unlock() }
        var values = try readAllLocked()
        if var vault = try decodeGitHubAccounts(values) {
            if let id = vault.activeID {
                if let token {
                    vault.entries[id]?.token = token
                } else {
                    vault.expire(id)
                }
            }
            try saveGitHubAccountsLocked(vault, values: values)
        } else {
            values[Account.githubToken] = token
            try saveAllLocked(values)
            cachedGithubToken = .some(token)
        }
    }

    func storeProjectAccessCredential(_ credentialJSON: String, userID: Int64?) throws {
        try setValue(credentialJSON, forAccount: Account.projectAccessCredential(userID: userID))
        AppLog.keychain.info("Project access credential stored securely")
    }

    func loadProjectAccessCredential(userID: Int64?) throws -> String? {
        try lock.withLock {
            try readAllLocked()[Account.projectAccessCredential(userID: userID)]
        }
    }

    func deleteProjectAccessCredential(userID: Int64?) throws {
        try setValue(nil, forAccount: Account.projectAccessCredential(userID: userID))
        AppLog.keychain.info("Project access credential removed")
    }

    /// 只有调用方验证过 GitHub 数值身份后才迁移；期间新完成的授权优先于旧字段。
    func migrateProjectAccessCredential(_ credentialJSON: String, userID: Int64) throws {
        try lock.withLock {
            var values = try readAllLocked()
            let account = Account.projectAccessCredential(userID: userID)
            if values[account] == nil { values[account] = credentialJSON }
            values.removeValue(forKey: Account.projectAccessCredential)
            try saveAllLocked(values)
        }
    }

    /// The X grant is stored independently so revocation cannot affect GitHub or custom service keys.
    func storeXProjectsCredential(_ credentialJSON: String) throws {
        try setValue(credentialJSON, forAccount: Account.xProjectsCredential)
    }

    func loadXProjectsCredential() throws -> String? {
        value(forAccount: Account.xProjectsCredential)
    }

    func deleteXProjectsCredential() throws {
        try setValue(nil, forAccount: Account.xProjectsCredential)
    }

    func storeAIKey(_ key: String) throws {
        try setValue(key, forAccount: Account.aiKey)
        AppLog.keychain.info("AI key stored securely")
    }

    func loadAIKey() throws -> String? {
        value(forAccount: Account.aiKey)
    }

    func deleteAIKey() throws {
        try setValue(nil, forAccount: Account.aiKey)
        AppLog.keychain.info("AI key removed")
    }

    func storeAIKey(_ key: String, forProvider providerID: String) throws {
        try setValue(key, forAccount: Account.aiKey(providerID: providerID))
        AppLog.keychain.info("AI provider key stored securely")
    }

    /// 设置页与公共操作共用相同的空值、清理和安全保存语义；调用方不能读取或回显密钥。
    func persistAIProviderKey(_ rawKey: String, providerID: String, allowsEmpty: Bool) throws {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && !allowsEmpty { throw AIClientError.missingAPIKey }
        if trimmed.isEmpty { try deleteAIKey(forProvider: providerID) }
        else { try storeAIKey(trimmed, forProvider: providerID) }
    }

    func loadAIKey(forProvider providerID: String) throws -> String? {
        // 迁移兼容：如果新 profile 维度还没有 Key，回退读取旧版全局 AI Key。
        value(forAccount: Account.aiKey(providerID: providerID)) ?? value(forAccount: Account.aiKey)
    }

    func deleteAIKey(forProvider providerID: String) throws {
        try setValue(nil, forAccount: Account.aiKey(providerID: providerID))
        AppLog.keychain.info("AI provider key removed")
    }

    // MARK: - R-01 自建后端服务 API Key（trending / weekly / sharing / wiki）

    func storeServiceAPIKey(_ key: String, forService serviceID: String) throws {
        try setValue(key, forAccount: Account.serviceAPIKey(serviceID: serviceID))
        AppLog.keychain.info("Service API key stored: \(serviceID, privacy: .public)")
    }

    func loadServiceAPIKey(forService serviceID: String) throws -> String? {
        value(forAccount: Account.serviceAPIKey(serviceID: serviceID))
    }

    func deleteServiceAPIKey(forService serviceID: String) throws {
        try setValue(nil, forAccount: Account.serviceAPIKey(serviceID: serviceID))
        AppLog.keychain.info("Service API key removed: \(serviceID, privacy: .public)")
    }

    func deleteAllCredentials() throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            let url = try credentialsFileURL()
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            // 恢复出厂已抹掉整个凭据文件，github token 缓存同步置为"确认缺失"，
            // 避免后续 load 返回已被删除的旧 token。
            cachedGithubToken = .some(nil)
            AppLog.keychain.info("All local credentials removed")
        } catch {
            DiagnosticLogStore.record(
                level: .error,
                visibility: .issue,
                category: "secure-storage",
                operation: "credentials.deleteAll",
                message: "Encrypted credentials file could not be deleted",
                summary: .dataCleanupFailed,
                impact: .dataRisk,
                underlying: DiagnosticEvent.summarize(error), error: error
            )
            if error is KeychainError {
                throw error
            }
            throw KeychainError.deleteFailed(underlying: error)
        }
    }

    func ping() throws {
        let canary = Self.selfCheckCanary
        try setValue(canary, forAccount: Account.selfCheck)

        let readBack = value(forAccount: Account.selfCheck)
        guard readBack == canary else {
            AppLog.keychain.error("Secure store self-check mismatch")
            DiagnosticLogStore.record(
                level: .critical,
                visibility: .issue,
                category: "secure-storage",
                operation: "credentials.selfCheck",
                message: "Secure storage self-check returned mismatched data",
                summary: .credentialsUnavailable,
                impact: .dataRisk
            )
            throw KeychainError.selfCheckMismatch
        }

        try? setValue(nil, forAccount: Account.selfCheck)
        AppLog.keychain.info("Secure store self-check ok")
    }
}

// MARK: - JSONEncoder 排序辅助

private extension JSONEncoder {
    /// 输出按 key 排序的 JSON，便于人工查看与 diff 稳定。
    func encodeSorted(_ value: [String: String]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(value)
    }
}
