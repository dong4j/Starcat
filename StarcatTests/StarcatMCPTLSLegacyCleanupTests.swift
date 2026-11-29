//
//  StarcatMCPTLSLegacyCleanupTests.swift
//  StarcatTests
//
//  验证遗留 MCP TLS 证书的 DN 过滤规则；不访问真实登录钥匙串。
//

import Foundation
import Testing
@testable import Starcat

@Suite("Starcat MCP TLS Legacy Cleanup")
struct StarcatMCPTLSLegacyCleanupTests {
    @Test("只匹配旧实现生成的自签名 CN DN")
    func legacyCertificateFilter() {
        let legacyDN = Data([
            0x30, 0x16, 0x31, 0x14, 0x30, 0x12, 0x06, 0x03, 0x55, 0x04, 0x03,
            0x0c, 0x0b,
        ] + Array("Starcat MCP".utf8))

        #expect(StarcatMCPTLSLegacyCleanup.isLegacyCertificate(subject: legacyDN, issuer: legacyDN))
        #expect(!StarcatMCPTLSLegacyCleanup.isLegacyCertificate(subject: Data([0x30, 0x00]), issuer: legacyDN))
        #expect(!StarcatMCPTLSLegacyCleanup.isLegacyCertificate(subject: legacyDN, issuer: Data([0x30, 0x00])))
    }
}
