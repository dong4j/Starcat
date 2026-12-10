//
//  EndToEndIntegrationTests.swift
//  StarcatTests
//
//  用临时生成的仓库 ZIP 验证 RepoContextPacker 从解压到写盘的完整链路。
//

import Foundation
import Testing
import ZIPFoundation
@testable import Starcat

@Suite("RepoContextPacker.EndToEndIntegration")
struct EndToEndIntegrationTests {

    @Test("仓库 ZIP 生成带 README 内容的 context.xml 和分级元数据")
    func endToEndFixturePipeline() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("starcat-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: directory) }

        let repository = directory.appendingPathComponent("sample-repo-main", isDirectory: true)
        let sources = repository.appendingPathComponent("Sources", isDirectory: true)
        try fileManager.createDirectory(at: sources, withIntermediateDirectories: true)
        let readmeMarker = "Starcat packer fixture README"
        try "# Example\n\n\(readmeMarker)\n".write(
            to: repository.appendingPathComponent("README.md"), atomically: true, encoding: .utf8
        )
        try "struct Example {}\n".write(
            to: sources.appendingPathComponent("Example.swift"), atomically: true, encoding: .utf8
        )

        // 保留 GitHub ZIP 的外层目录，让生产解压器识别实际项目根。
        let zipURL = directory.appendingPathComponent("sample-repo.zip")
        try fileManager.zipItem(at: repository, to: zipURL, shouldKeepParent: true)

        let input = PackInput(
            zipURL: zipURL,
            owner: "fixture",
            repo: "sample-repo",
            ref: "main",
            commitSha: "0123456789abcdef0123456789abcdef01234567",
            outputBaseDir: directory.appendingPathComponent("output", isDirectory: true),
            tokenBudget: 8000,
            tier1MaxLines: 42
        )

        let packer = try RepoContextPacker()
        let output = try await packer.pack(input)

        // ① context.xml 文件存在且可读，含 `<repository>` 根标签
        let xmlString = try String(contentsOf: output.contextURL, encoding: .utf8)
        #expect(xmlString.contains("<repository"))
        #expect(xmlString.hasSuffix("</repository>\n") || xmlString.hasSuffix("</repository>"))
        #expect(xmlString.contains(readmeMarker))

        // ② metadata.json 存在且能反序列化
        // HOM-203：PackMetadata.generatedAt 已改为 Date 类型，必须用
        // PackMetadataCoder.decoder（带 lenient ISO-8601 策略）解码，否则默认
        // JSONDecoder 不会解析 String → Date 转换，导致测试在 Date 字段处抛错。
        let metadataData = try Data(contentsOf: output.metadataURL)
        let decoded = try PackMetadataCoder.decoder.decode(PackMetadata.self, from: metadataData)
        #expect(decoded.owner == input.owner)
        #expect(decoded.repo == input.repo)
        #expect(decoded.commitSha == input.commitSha)
        #expect(decoded.tokenBudget == input.tokenBudget)

        // ③ stats 三段计数自洽：tier0 + tier1 + tier2 ≤ totalFiles（差额是 skipped）
        //    具体值会随 fixture 变化，只验证不变量（非负 / 和不超过 total）
        let stats = decoded.stats
        #expect(stats.tier0Count >= 0)
        #expect(stats.tier1Count >= 0)
        #expect(stats.tier2Count >= 0)
        #expect(stats.totalFiles >= stats.tier0Count + stats.tier1Count + stats.tier2Count,
                "totalFiles 必须 >= 三段 tier 之和（差额是 skipped）")
        #expect(stats.contextXmlBytes > 0, "context.xml 字节数应回填")

        // ④ Y2 新增字段非空（W7 + Y2 路径联调）
        #expect(decoded.tier1MaxLines == input.tier1MaxLines)
        // generationCount 走 storage 路径才有；E2E 用 outputBaseDir 直写，预期 nil
        #expect(decoded.generationCount == nil, "未走 storage 路径，generationCount 应为 nil")
    }
}
