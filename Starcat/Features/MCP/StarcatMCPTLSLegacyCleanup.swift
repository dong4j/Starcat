//
//  StarcatMCPTLSLegacyCleanup.swift
//  Starcat
//
//  清理 v1.1.0～v1.9.6-beta.1 遗留在登录钥匙串中的 MCP TLS 证书。
//
//  旧实现每次启动都会用同一把私钥新签一张 `CN=Starcat MCP` 证书。证书查询却
//  依赖了系统实际不会保留的 label，导致永远不会命中并持续堆积。这里只做一次性
//  遗留数据回收：每次启动后台幂等执行，不改变现行 HTTP MCP 的任何行为。
//

import Foundation
import Security

/// 负责精确识别并删除旧 MCP TLS identity 的钥匙串遗留项。
enum StarcatMCPTLSLegacyCleanup {
    /// 旧实现生成永久私钥时使用的唯一 tag；证书 label 曾因系统覆盖而失效，因此不再依赖。
    private static let legacyKeyTag = Data("com.starcat.mcp.tls.p256.v1".utf8)

    /// `CN=Starcat MCP` 的规范化 DER Subject。旧证书的 Subject 和 Issuer 都必须是这个值，
    /// 用完整 DN 精确匹配可以避免误删只有显示名相似、但 RDN 结构不同的用户证书。
    private static let legacySubjectSequence = Data([
        0x30, 0x16, 0x31, 0x14, 0x30, 0x12, 0x06, 0x03, 0x55, 0x04, 0x03,
        0x0c, 0x0b,
    ] + Array("Starcat MCP".utf8))

    /// 从 App 启动路径调度低优先级后台清理。
    ///
    /// 测试 host 会主动连接登录钥匙串，而 ad-hoc 签名导致的 ACL 不匹配曾造成
    /// 授权弹窗挂死测试；因此启动期调用必须沿用 `TestEnvironment` 门控。
    static func schedule() {
        guard !TestEnvironment.isRunning else { return }

        Task.detached(priority: .background) {
            run()
        }
    }

    /// 执行一次清理；无遗留数据时只做最小钥匙串查询，失败留给下一次启动重试。
    static func run() {
        do {
            let deletedCount = try deleteLegacyCertificates()
            let deletedKeyCount = try deleteLegacyPrivateKeys()

            if deletedCount > 0 {
                AppLog.keychain.info("Legacy MCP TLS certificates deleted: \(deletedCount, privacy: .public)")
            }
            if deletedKeyCount > 0 {
                AppLog.keychain.info("Legacy MCP TLS private keys deleted: \(deletedKeyCount, privacy: .public)")
            }
        } catch {
            AppLog.keychain.warning("Legacy MCP TLS cleanup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 按证书引用逐一删除旧证书，返回实际命中的数量。
    private static func deleteLegacyCertificates() throws -> Int {
        // 只取引用、不传 policy：证书枚举绝不能触发 trustd 建链，否则大量同名证书
        // 会让证书路径评估组合爆炸，重现系统冻结问题。
        let query: [CFString: Any] = [
            kSecClass: kSecClassCertificate,
            kSecReturnRef: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else {
            throw StarcatMCPTLSLegacyCleanupError.security(status)
        }

        // `SecItemCopyMatching` 成功时契约上只会返回 CFArray；Swift 6 下对
        // CoreFoundation 类型再做 conditional downcast 会被判定为恒真并报错。
        let certificates = result as! [SecCertificate]
        var deletedCount = 0
        for certificate in certificates where isLegacyCertificate(certificate) {
            let deleteQuery: [CFString: Any] = [
                kSecClass: kSecClassCertificate,
                kSecValueRef: certificate,
            ]
            let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
            if deleteStatus == errSecSuccess {
                deletedCount += 1
            } else if deleteStatus != errSecItemNotFound {
                // 单张失败不中断其它证书；失败数量会在下一次启动的幂等查询中继续收敛。
                AppLog.keychain.warning("Legacy MCP TLS certificate delete failed: \(deleteStatus, privacy: .public)")
            }
        }
        return deletedCount
    }

    /// 逐个删除旧 tag 私钥，避免异常机器上残留多个同 tag 项时只收敛第一个。
    private static func deleteLegacyPrivateKeys() throws -> Int {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag: legacyKeyTag,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnRef: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else {
            throw StarcatMCPTLSLegacyCleanupError.security(status)
        }

        let privateKeys = result as! [SecKey]
        var deletedCount = 0
        for privateKey in privateKeys {
            let deleteQuery: [CFString: Any] = [
                kSecClass: kSecClassKey,
                kSecValueRef: privateKey,
            ]
            let deleteStatus = SecItemDelete(deleteQuery as CFDictionary)
            if deleteStatus == errSecSuccess {
                deletedCount += 1
            } else if deleteStatus != errSecItemNotFound {
                // ACL 可能阻止删除旧私钥；不弹 UI、不阻塞 App，下一次启动仍会重试。
                AppLog.keychain.warning("Legacy MCP TLS private key delete failed: \(deleteStatus, privacy: .public)")
            }
        }
        return deletedCount
    }

    /// 判断证书是否同时满足旧实现生成的三个特征：精确 Subject、精确 Issuer 且二者自签一致。
    static func isLegacyCertificate(_ certificate: SecCertificate) -> Bool {
        guard
            let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?,
            let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data?
        else { return false }
        return isLegacyCertificate(subject: subject, issuer: issuer)
    }

    /// 将 DN 比对拆成纯函数，便于单测验证过滤规则而不接触真实钥匙串。
    static func isLegacyCertificate(subject: Data, issuer: Data) -> Bool {
        subject == legacySubjectSequence && issuer == legacySubjectSequence
    }
}

/// 清理器专用错误，保留 Security.framework 原始状态码便于诊断。
private enum StarcatMCPTLSLegacyCleanupError: LocalizedError {
    case security(OSStatus)

    var errorDescription: String? {
        switch self {
        case .security(let status):
            return "Security.framework error: \(status)"
        }
    }
}
