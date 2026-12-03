// 无 StarcatApp 的 ZIP 回归。只生成合成仓库，复用生产解压、过滤和 XML 打包链路。
import Foundation
import OSLog
import ZIPFoundation

// 只替换日志与文案，避免引入 App 设置或数据库的初始化。
enum AppLog { static let ai = Logger(subsystem: "fixture", category: "packer") }
extension String { static func l10n(_ key: String) -> String { key } }

/// 不装配 App 存储；如果夹具错误地走向用户存储分支，立即失败。
struct RepoContextStorage {
    func write(xml: String, metadata: PackMetadata, owner: String, repo: String) throws -> (contextURL: URL, metadataURL: URL, metadata: PackMetadata, generatedAtDate: Date) {
        fatalError("fixture must not use application storage")
    }
}

@main
enum ZipContextSmoke {
    /// 普通的仓内符号链接应被过滤；损坏文件不得被解释为可用仓库。
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let source = root.appendingPathComponent("example-main")
        let fm = FileManager.default
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        let readme = source.appendingPathComponent("README.md")
        try Data("public fixture marker".utf8).write(to: readme)
        try fm.createSymbolicLink(atPath: source.appendingPathComponent("alias.md").path, withDestinationPath: "README.md")
        let zip = root.appendingPathComponent("repo.zip")
        try fm.zipItem(at: source, to: zip)
        let extractor = DefaultSourceZipExtractor(temporaryDirectory: root)
        let result = try await RepoContextPacker(extractor: extractor).pack(PackInput(zipURL: zip, owner: "fixture", repo: "example", ref: "main", commitSha: "1234567", outputBaseDir: root))
        let xml = try String(contentsOf: result.contextURL, encoding: .utf8)
        let metadata = try PackMetadataCoder.decoder.decode(PackMetadata.self, from: Data(contentsOf: result.metadataURL))
        precondition(xml.contains("public fixture marker") && metadata.skippedFiles.contains { $0.path == "alias.md" })
        try Data("not a zip".utf8).write(to: zip)
        do { _ = try await extractor.extract(zip); fatalError("invalid archive accepted") }
        catch RepoContextPackerError.zipExtractionFailed { }
        print("ZIP: context XML, skipped symlink, invalid archive passed")
    }
}
