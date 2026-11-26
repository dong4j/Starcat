//
//  RepoSkillInstaller.swift
//  Starcat
//
//  复用 blob 下载器，在目标卷暂存完整目录后一次发布。失败不暴露半成品、不执行内容。
//

import Foundation

/// 本机 receipt 与实际文件逐项核对；跨目标工具和路径独立，文件被修改后恢复为冲突。
actor RepoSkillInstaller {
    enum Existing: Equatable, Sendable { case missing, installed, matched, conflict }

    private struct Receipt: Codable {
        let repositoryID: Int64
        let directory: String
        let commitSHA: String
        let files: [String: String]
    }

    private static let receiptName = ".starcat-install.json"
    private let downloader: any RepoFileDownloading

    init(downloader: any RepoFileDownloading) { self.downloader = downloader }

    /// 旧仓库安装把回执放在 Skill 内。仅当其记录与全部实际文件吻合才可在内容比较中略去。
    static func hasVerifiedReceipt(in directory: URL, members: [SkillFileFingerprint]) -> Bool {
        guard members.contains(where: { $0.path == receiptName && $0.kind == .file }),
              let receipt = readReceipt(in: directory) else { return false }
        let files = members.filter { $0.kind == .file && $0.path != receiptName }
        return files.count == receipt.files.count && files.allSatisfy { receipt.files[$0.path] == $0.digest }
    }

    private static func readReceipt(in directory: URL) -> Receipt? {
        let url = directory.appendingPathComponent(receiptName)
        guard let metadata = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              metadata.isRegularFile == true, metadata.isSymbolicLink == false,
              let size = metadata.fileSize, size <= 2_097_152,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }

    /// “已安装”必须包含相同来源、提交和文件内容，不能只判断同名文件夹是否存在。
    func existing(_ skill: RepoSkill, destination: RepoSkillDestination) throws -> Existing {
        guard SkillFrontmatter.isValidName(skill.name),
              skill.files.allSatisfy({ RepoFileTreeBuilder.isSafeRelativePath($0.path) && $0.path != Self.receiptName })
        else { throw RepoSkillError.invalidManifest }
        let folder = destination.url.appendingPathComponent(skill.name, isDirectory: true)
        guard SkillFilePrimitives.exists(folder) else { return .missing }
        if !SkillFilePrimitives.isSymbolicLink(folder),
           let receipt = Self.readReceipt(in: folder),
           receipt.repositoryID == skill.repositoryID, receipt.directory == skill.directory,
           receipt.commitSHA == skill.commitSHA,
           Set(receipt.files.keys) == Set(skill.files.map(\.path)),
           try verifyFiles(at: folder, hashes: receipt.files, skill: skill) {
            return .installed
        }
        return try matchesSource(skill, directory: folder) ? .matched : .conflict
    }

    /// 只读核对整棵 Git 文件树；相同内容可算覆盖，外部入口仍没有卸载回执。
    func matchesSource(_ skill: RepoSkill, directory: URL) throws -> Bool {
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        guard skill.installationIssue == nil, !skill.files.isEmpty,
              skill.files.allSatisfy({ RepoFileTreeBuilder.isSafeRelativePath($0.path) }),
              !SkillFilePrimitives.isSymbolicLink(resolved)
        else { return false }
        return try verifyFiles(at: resolved, hashes: nil, skill: skill)
    }

    /// 卸载前复用完整来源与内容核对；同名外部目录、本地修改和 Skill 软链接都不能被误删。
    /// 校验到删除之间没有 await，取消只在操作开始前生效，已完成删除仍报告成功。
    func uninstall(_ skill: RepoSkill, destination: RepoSkillDestination) throws {
        guard SkillFrontmatter.isValidName(skill.name) else { throw RepoSkillError.invalidManifest }
        guard !SkillAgentProfile.isExternalLibrary(destination.url) else { throw RepoSkillError.conflict }
        try Task.checkCancellation()
        switch try existing(skill, destination: destination) {
        case .missing: return
        case .conflict, .matched: throw RepoSkillError.conflict
        case .installed:
            try FileManager.default.removeItem(at: destination.url.appendingPathComponent(skill.name, isDirectory: true))
        }
    }

    /// 同名替换只在显式确认后发生，发布失败回滚旧目录。取消点只在事务发布之前。
    func install(
        _ skill: RepoSkill, repo: Repo, destination: RepoSkillDestination, replacing: Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard skill.installationIssue == nil, !skill.files.isEmpty,
              SkillFrontmatter.isValidName(skill.name),
              skill.files.contains(where: { $0.path == "SKILL.md" }),
              skill.files.allSatisfy({ RepoFileTreeBuilder.isSafeRelativePath($0.path) && $0.path != Self.receiptName })
        else { throw RepoSkillError.unsupportedFiles }
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = destination.url
        guard !SkillAgentProfile.isExternalLibrary(root) else { throw RepoSkillError.conflict }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // 目标根目录允许工具自身使用软链接；真正发布位置以解析后的目录为准。
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let destination = resolvedRoot.appendingPathComponent(skill.name, isDirectory: true)
        let paths = SkillStagingPaths(parent: resolvedRoot)
        let stage = paths.stage
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        let downloadRoot = stage.appendingPathComponent("download", isDirectory: true)
        let payload = paths.payload
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        var hashes: [String: String] = [:]
        for (index, file) in skill.files.enumerated() {
            try Task.checkCancellation()
            let count = Double(skill.files.count)
            let url = try await downloader.download(
                owner: repo.owner, repo: repo.name, sha: file.sha, relativePath: file.path,
                toRoot: downloadRoot, onProgress: { fraction in
                    onProgress((Double(index) + fraction) / count)
                }
            )
            try Task.checkCancellation()
            let installedFile = payload.appendingPathComponent(file.path)
            try fm.createDirectory(at: installedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: url, to: installedFile)
            try fm.setAttributes([.posixPermissions: file.mode == "100755" ? 0o755 : 0o644], ofItemAtPath: installedFile.path)
            let bytes = try Data(contentsOf: installedFile, options: .mappedIfSafe)
            guard try await downloader.verifyDownloadedFile(
                owner: repo.owner, repo: repo.name, sha: file.sha, fileURL: installedFile
            ) else { throw RepoSkillError.verification }
            hashes[file.path] = SkillFilePrimitives.digest(bytes)
            onProgress(Double(index + 1) / count)
        }
        let receipt = Receipt(
            repositoryID: skill.repositoryID, directory: skill.directory, commitSHA: skill.commitSHA, files: hashes
        )
        try JSONEncoder().encode(receipt).write(to: payload.appendingPathComponent(Self.receiptName), options: .atomic)
        guard try verifyFiles(at: payload, hashes: hashes, skill: skill) else { throw RepoSkillError.verification }
        try Task.checkCancellation()
        guard !SkillFilePrimitives.isSymbolicLink(destination) else { throw RepoSkillError.conflict }
        let hadPrevious = try SkillFilePrimitives.publish(
            paths: paths, destination: destination, replacing: replacing
        )
        if hadPrevious { try? fm.removeItem(at: paths.backup) }
    }

    private func verifyFiles(at directory: URL, hashes: [String: String]?, skill: RepoSkill) throws -> Bool {
        let fm = FileManager.default
        var enumerationFailed = false
        guard let enumerator = fm.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            errorHandler: { _, _ in enumerationFailed = true; return false }
        ) else {
            return false
        }
        var actual: Set<String> = []
        var receiptHashes = hashes
        let expectedDirectories = Set(skill.files.flatMap { file in
            let parts = file.path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        })
        let basePath = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { return false }
            // 空目录及特殊文件同样属于用户数据，旧安装回执没有授权递归删除它们。
            let absolutePath = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard absolutePath.hasPrefix(basePath) else { return false }
            let path = String(absolutePath.dropFirst(basePath.count))
            if values.isDirectory == true {
                guard expectedDirectories.contains(path) else { return false }
            } else if values.isRegularFile == true {
                if path == Self.receiptName {
                    // 外部目录可能保留上一提交的 Starcat 回执。核对它与文件相符后，仍须比对本次 Git 树。
                    if receiptHashes == nil {
                        guard let receipt = Self.readReceipt(in: directory) else { return false }
                        receiptHashes = receipt.files
                    }
                } else {
                    actual.insert(path)
                }
            } else { return false }
        }
        guard !enumerationFailed, actual == Set(skill.files.map(\.path)) else { return false }
        if let receiptHashes, Set(receiptHashes.keys) != actual { return false }
        var bytesRead: Int64 = 0
        for file in skill.files {
            try Task.checkCancellation()
            let url = directory.appendingPathComponent(file.path)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            if (file.mode == "100755") != (mode & 0o111 != 0) { return false }
            bytesRead += (attributes[.size] as? NSNumber)?.int64Value ?? 0
            guard bytesRead <= 67_108_864 else { return false }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if let receiptHashes, SkillFilePrimitives.digest(data) != receiptHashes[file.path] { return false }
            if hashes == nil, RepoFileDownloader.gitBlobSHA(data) != file.sha { return false }
        }
        return true
    }

}
