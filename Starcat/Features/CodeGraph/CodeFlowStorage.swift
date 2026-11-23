//
//  CodeFlowStorage.swift
//  Starcat
//
//  CodeFlow 本地产物存储：负责输出目录授权、metadata 持久化、项目扫描与删除。
//  共享 GitHub ZIP 不属于 CodeFlow 产物，始终留在 App Container，由 Runner 管理。
//

import AppKit
import Foundation
import Observation

struct CodeFlowBranch: Codable, Equatable, Identifiable, Sendable {
    let name: String
    let commitSHA: String

    var id: String { name }
    var shortSHA: String { String(commitSHA.prefix(7)) }
}

struct CodeFlowExecutionStep: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        case succeeded
        case handedOff
    }

    let id: String
    let status: Status
    let durationMilliseconds: Int?
    let summary: String
}

struct CodeFlowMetadata: Codable, Equatable, Sendable {
    struct Repository: Codable, Equatable, Sendable {
        let githubID: Int64
        let owner: String
        let name: String
        let fullName: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case githubID = "githubId"
            case owner, name, fullName
            case htmlURL = "htmlUrl"
        }
    }

    struct Artifact: Codable, Equatable, Sendable {
        let page: String
        let pageBytes: Int64
        let sourceArchiveBytes: Int64
        let sourceArchiveKey: String
    }

    struct Generation: Codable, Equatable, Sendable {
        let generatedAt: Date
        let generationCount: Int
        let lastDurationMilliseconds: Int
    }

    struct SourceRevision: Codable, Equatable, Sendable {
        let branch: String
        let commitSHA: String
        let commitURL: String

        var shortSHA: String { String(commitSHA.prefix(7)) }
    }

    struct Execution: Codable, Equatable, Sendable {
        let startedAt: Date
        let finishedAt: Date
        let steps: [CodeFlowExecutionStep]
    }

    struct Generator: Codable, Equatable, Sendable {
        let codeFlowCommit: String
        let integrationVersion: Int
    }

    let schemaVersion: Int
    let repository: Repository
    let artifact: Artifact
    let generation: Generation
    let sourceRevision: SourceRevision
    let lastExecution: Execution
    let generator: Generator
}

struct CodeFlowStoredProject: Identifiable, Equatable, Sendable {
    let directoryURL: URL
    let pageURL: URL
    let metadata: CodeFlowMetadata

    var id: String { metadata.repository.fullName }
    var totalBytes: Int64 { metadata.artifact.pageBytes + metadataFileBytes }

    private var metadataFileBytes: Int64 {
        let url = directoryURL.appendingPathComponent("metadata.json")
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}

/// HOM-203：CodeFlow 产物根目录的汇总缓存（落盘为 `<root>/.starcat-summary.json`）。
///
/// 与 `RepoContextSummary` 同款设计——UI 渲染 4 列汇总用，per-project metadata.json
/// 仍是真源。CodeFlow 项目数通常远少于 RepoContext，但保持对称便于 UI 复用且
/// 防止集成 Tab 同样进入 O(n) 扫描卡顿。
struct CodeFlowSummary: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let projectCount: Int
    let totalBytes: Int64
    let totalGenerationCount: Int
    let latestGeneratedAt: Date?
    let updatedAt: Date

    static let currentSchemaVersion: Int = 1
    static let filename: String = ".starcat-summary.json"

    static let empty: CodeFlowSummary = .init(
        schemaVersion: currentSchemaVersion,
        projectCount: 0,
        totalBytes: 0,
        totalGenerationCount: 0,
        latestGeneratedAt: nil,
        updatedAt: .distantPast
    )

    func withUpdatedAt(_ date: Date) -> CodeFlowSummary {
        .init(
            schemaVersion: schemaVersion,
            projectCount: projectCount,
            totalBytes: totalBytes,
            totalGenerationCount: totalGenerationCount,
            latestGeneratedAt: latestGeneratedAt,
            updatedAt: date
        )
    }
}

enum CodeFlowStorageError: LocalizedError {
    case outputDirectoryUnavailable
    case invalidBookmark

    var errorDescription: String? {
        switch self {
        case .outputDirectoryUnavailable:
            return String.l10n("codeFlow.storage.error.outputDirectoryUnavailable")
        case .invalidBookmark:
            return String.l10n("codeFlow.storage.error.invalidBookmark")
        }
    }
}

/// 文件系统是 CodeFlow 生成物的单一真源；本类型不建立数据库镜像。
@MainActor
@Observable
final class CodeFlowStorage {
    /// bookmark 授权目录与实际 `codeflow` 输出根必须分离，避免系统解析 bookmark 时
    /// 回退到父目录后，扫描和 UI 路径仍停留在默认值或错误父目录。
    private struct ResolvedOutputRoot {
        let url: URL
        let securityScopeURL: URL?
    }

    static let shared = CodeFlowStorage()

    private static let bookmarkKey = "settings.codeflow.outputDirectoryBookmark.v1"
    private let fileManager: FileManager
    private let defaults: UserDefaults
    private let fixedRootURL: URL?

    /// HOM-203：UI 渲染唯一来源（与 `RepoContextStorage.summary` 对称）。
    /// nil 表示尚未加载，首次进入设置页时由 `reload()` 触发加载。
    private(set) var summary: CodeFlowSummary?
    private(set) var lastErrorMessage: String?
    private var directoryConfigurationRevision: Int = 0

    init(
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard,
        fixedRootURL: URL? = nil
    ) {
        self.fileManager = fileManager
        self.defaults = defaults
        self.fixedRootURL = fixedRootURL
    }

    var hasCustomOutputDirectory: Bool {
        _ = directoryConfigurationRevision
        return fixedRootURL == nil && defaults.data(forKey: Self.bookmarkKey) != nil
    }

    var outputDirectoryDisplayPath: String {
        _ = directoryConfigurationRevision
        return (try? resolveOutputRoot().url.path) ?? String.l10n("storage.outputDirectory.bookmarkExpired")
    }

    var totalBytes: Int64 { summary?.totalBytes ?? 0 }

    var totalGenerationCount: Int { summary?.totalGenerationCount ?? 0 }

    var latestGeneratedAt: Date? { summary?.latestGeneratedAt }

    var projectCount: Int { summary?.projectCount ?? 0 }

    /// 保存用户通过 NSOpenPanel 主动选择的目录，并把当前 CodeFlow 项目迁移过去。
    ///
    /// 用户通常会给多个集成选择同一个父目录，因此这里强制把 CodeFlow 产物隔离到
    /// `codeflow` 子目录；如果用户已经选中该目录则不重复追加。
    ///
    /// 先复制全部项目，确认成功后再删除源目录，避免迁移中断导致现有图谱丢失。
    func setCustomOutputDirectory(_ url: URL) throws {
        let didStart = url.startAccessingSecurityScopedResource()
        guard didStart else { throw CodeFlowStorageError.outputDirectoryUnavailable }
        defer { url.stopAccessingSecurityScopedResource() }

        let outputRoot = Self.customOutputRoot(for: url)
        try fileManager.createDirectory(at: outputRoot, withIntermediateDirectories: true)
        // 保存用户真正授权的目录；恢复时再派生 codeflow 子目录。
        let data = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let source = try resolveOutputRoot()
        // 当前仍持有用户所选父目录的 security scope，迁移时无需对子目录重复申请。
        try migrateProjects(
            from: source,
            to: ResolvedOutputRoot(url: outputRoot, securityScopeURL: nil)
        )
        defaults.set(data, forKey: Self.bookmarkKey)
        directoryConfigurationRevision += 1
        reload()
    }

    /// 将用户选择的父目录规范化为 CodeFlow 独占根目录。
    static func customOutputRoot(for selectedURL: URL) -> URL {
        guard selectedURL.lastPathComponent.lowercased() != "codeflow" else {
            return selectedURL
        }
        return selectedURL.appendingPathComponent("codeflow", isDirectory: true)
    }

    /// 恢复默认目录也属于目录切换，必须先把当前自定义目录中的项目迁回容器。
    func resetOutputDirectory() throws {
        let source = try resolveOutputRoot()
        let destination = ResolvedOutputRoot(url: try defaultOutputRoot(), securityScopeURL: nil)
        try migrateProjects(from: source, to: destination)
        defaults.removeObject(forKey: Self.bookmarkKey)
        directoryConfigurationRevision += 1
        reload()
    }

    /// HOM-203：与 RepoContextStorage 同款 summary 优先策略。
    /// summary 文件存在 + schemaVersion 匹配 + 一级目录数偏差 ≤ 阈值 → O(1) 命中；
    /// 否则降级 `rebuildSummaryOnDisk`（O(n) 扫子目录 + 重写 summary）。
    func reload() {
        do {
            try withOutputRoot { root in
                try loadOrRebuildSummary(root: root)
            }
            lastErrorMessage = nil
        } catch {
            summary = .empty
            lastErrorMessage = error.localizedDescription
        }
    }

    /// 强制完整重扫 + 重写 summary。手工调试 / 故障排查用，业务路径走 `reload()`。
    func rebuildSummary() {
        do {
            try withOutputRoot { root in
                try rebuildSummaryOnDisk(root: root)
            }
            lastErrorMessage = nil
        } catch {
            summary = .empty
            lastErrorMessage = error.localizedDescription
        }
    }

    func existingProject(owner: String, name: String, repositoryID: Int64? = nil) throws -> CodeFlowStoredProject? {
        try withOutputRoot { root in
            let directory = try identityDirectory(root: root, owner: owner, name: name, repositoryID: repositoryID)
            let project = try loadProject(directory: directory)
            guard repositoryID == nil || project?.metadata.repository.githubID == repositoryID else { return nil }
            return project
        }
    }

    func write(pageHTML: String, metadata: CodeFlowMetadata, owner: String, name: String) throws -> CodeFlowStoredProject {
        try withOutputRoot { root in
            let directory = try identityDirectory(root: root, owner: owner, name: name, repositoryID: metadata.repository.githubID)
            // HOM-203：写入前先取旧项目快照（如果有），用于 summary 增量推算。
            let existing = try? loadProject(directory: directory)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

            let pageURL = directory.appendingPathComponent("index.html")
            let metadataURL = directory.appendingPathComponent("metadata.json")
            try pageHTML.write(to: pageURL, atomically: true, encoding: .utf8)

            let encoder = Self.metadataEncoder
            try encoder.encode(metadata).write(to: metadataURL, options: .atomic)

            guard let project = try loadProject(directory: directory) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            updateSummaryAfterWrite(root: root, newProject: project, oldProject: existing)
            return project
        }
    }

    func updateMetadata(_ metadata: CodeFlowMetadata, owner: String, name: String) throws -> CodeFlowStoredProject {
        try withOutputRoot { root in
            let directory = try identityDirectory(root: root, owner: owner, name: name, repositoryID: metadata.repository.githubID)
            let metadataURL = directory.appendingPathComponent("metadata.json")
            let existing = try? loadProject(directory: directory)
            let encoder = Self.metadataEncoder
            try encoder.encode(metadata).write(to: metadataURL, options: .atomic)
            guard let project = try loadProject(directory: directory) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            updateSummaryAfterWrite(root: root, newProject: project, oldProject: existing)
            return project
        }
    }

    func deleteProject(owner: String, name: String, repositoryID: Int64? = nil) throws {
        try withOutputRoot { root in
            let directory = try identityDirectory(root: root, owner: owner, name: name, repositoryID: repositoryID)
            let removed = try? loadProject(directory: directory)
            guard repositoryID == nil || removed?.metadata.repository.githubID == repositoryID else { return }
            if fileManager.fileExists(atPath: directory.path) {
                try fileManager.removeItem(at: directory)
            }
            updateSummaryAfterDelete(root: root, removed: removed)
        }
    }

    /// 只删除项目子目录，保留用户主动选择的输出根目录本身。
    func deleteAllProjects() throws {
        try withOutputRoot { root in
            // 用户可能直接选择 Documents 等已有目录，绝不能删除未知子目录。
            // 只删除能解析出有效 index.html + metadata.json 的 CodeFlow 项目。
            let knownProjects = try scanProjects(root: root)
            for project in knownProjects {
                try fileManager.removeItem(at: project.directoryURL)
                let ownerDirectory = project.directoryURL.deletingLastPathComponent()
                if (try? fileManager.contentsOfDirectory(atPath: ownerDirectory.path).isEmpty) == true {
                    try? fileManager.removeItem(at: ownerDirectory)
                }
            }
            writeSummary(.empty.withUpdatedAt(.now), root: root)
            summary = .empty.withUpdatedAt(.now)
        }
    }

    /// 共享的 metadata encoder（与 `loadProject` decoder 对称）。
    private static let metadataEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    func outputRootURL() throws -> URL {
        try resolveOutputRoot().url
    }

    /// 打开页面和 Finder 都必须在 security scope 有效期间发给 Launch Services。
    func openPage(_ pageURL: URL) throws -> Bool {
        try withOutputRoot { _ in NSWorkspace.shared.open(pageURL) }
    }

    func revealPage(_ pageURL: URL) throws {
        try withOutputRoot { _ in NSWorkspace.shared.activateFileViewerSelecting([pageURL]) }
    }

    func revealOutputRoot() throws {
        try withOutputRoot { root in
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            NSWorkspace.shared.open(root)
        }
    }

    // MARK: - Summary 缓存（HOM-203）

    /// 与 `RepoContextStorage.loadOrRebuildSummary` 同款策略：summary 命中走 O(1)，
    /// 否则降级 rebuild。
    private func loadOrRebuildSummary(root: URL) throws {
        guard fileManager.fileExists(atPath: root.path) else {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            let empty = CodeFlowSummary.empty.withUpdatedAt(.now)
            writeSummary(empty, root: root)
            summary = empty
            return
        }
        if let cached = readSummary(root: root) {
            if cached.schemaVersion != CodeFlowSummary.currentSchemaVersion {
                try rebuildSummaryOnDisk(root: root)
                return
            }
            let approximate = try approximateProjectCount(root: root)
            let drift = abs(approximate - cached.projectCount)
            let tolerance = max(10, cached.projectCount / 10)
            if drift <= tolerance {
                summary = cached
                return
            }
        }
        try rebuildSummaryOnDisk(root: root)
    }

    private func rebuildSummaryOnDisk(root: URL) throws {
        let scanned = try scanProjects(root: root)
        let computed = CodeFlowSummary(
            schemaVersion: CodeFlowSummary.currentSchemaVersion,
            projectCount: scanned.count,
            totalBytes: scanned.reduce(0) { $0 + $1.totalBytes },
            totalGenerationCount: scanned.reduce(0) { $0 + $1.metadata.generation.generationCount },
            latestGeneratedAt: scanned.map(\.metadata.generation.generatedAt).max(),
            updatedAt: .now
        )
        writeSummary(computed, root: root)
        summary = computed
    }

    /// 与 RepoContext 同款：summary 缺失时退化到全量重建（重建结果包含本次写入）。
    private func updateSummaryAfterWrite(
        root: URL,
        newProject: CodeFlowStoredProject,
        oldProject: CodeFlowStoredProject?
    ) {
        guard let base = summary ?? readSummary(root: root) else {
            try? rebuildSummaryOnDisk(root: root)
            return
        }
        let projectCount = base.projectCount + (oldProject == nil ? 1 : 0)
        let totalBytes = base.totalBytes + (newProject.totalBytes - (oldProject?.totalBytes ?? 0))
        // CodeFlow 的 generationCount 语义：单个项目的累计生成次数，整体汇总按
        // 各项目当前 generationCount 求和。重 pack（已有项目）总和增量是
        // `new - old`；新建则是 `+ new`。
        let countDelta = newProject.metadata.generation.generationCount
            - (oldProject?.metadata.generation.generationCount ?? 0)
        let totalGenerationCount = max(0, base.totalGenerationCount + countDelta)
        let latestGeneratedAt: Date? = {
            let candidate = newProject.metadata.generation.generatedAt
            if let existing = base.latestGeneratedAt {
                return max(existing, candidate)
            }
            return candidate
        }()
        let updated = CodeFlowSummary(
            schemaVersion: CodeFlowSummary.currentSchemaVersion,
            projectCount: projectCount,
            totalBytes: totalBytes,
            totalGenerationCount: totalGenerationCount,
            latestGeneratedAt: latestGeneratedAt,
            updatedAt: .now
        )
        writeSummary(updated, root: root)
        summary = updated
    }

    private func updateSummaryAfterDelete(
        root: URL,
        removed: CodeFlowStoredProject?
    ) {
        guard let removed else {
            summary = (summary ?? .empty).withUpdatedAt(.now)
            return
        }
        guard let base = summary ?? readSummary(root: root) else {
            try? rebuildSummaryOnDisk(root: root)
            return
        }
        let nextCount = max(0, base.projectCount - 1)
        let nextBytes = max(0, base.totalBytes - removed.totalBytes)
        let nextGen = max(0, base.totalGenerationCount - removed.metadata.generation.generationCount)
        let nextLatest: Date? = {
            if nextCount == 0 { return nil }
            return base.latestGeneratedAt
        }()
        let updated = CodeFlowSummary(
            schemaVersion: CodeFlowSummary.currentSchemaVersion,
            projectCount: nextCount,
            totalBytes: nextBytes,
            totalGenerationCount: nextGen,
            latestGeneratedAt: nextLatest,
            updatedAt: .now
        )
        writeSummary(updated, root: root)
        summary = updated
    }

    private func readSummary(root: URL) -> CodeFlowSummary? {
        let url = root.appendingPathComponent(CodeFlowSummary.filename, isDirectory: false)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CodeFlowSummary.self, from: data)
    }

    private func writeSummary(_ summary: CodeFlowSummary, root: URL) {
        let url = root.appendingPathComponent(CodeFlowSummary.filename, isDirectory: false)
        do {
            let data = try Self.metadataEncoder.encode(summary)
            try data.write(to: url, options: .atomic)
        } catch {
            // best-effort：缓存写失败不应阻止真源（per-project metadata.json）。
            // CodeFlow 没有专用 logger，落到 stderr。
            FileHandle.standardError.write(Data("[CodeFlowStorage] summary write failed: \(error.localizedDescription)\n".utf8))
        }
    }

    private func approximateProjectCount(root: URL) throws -> Int {
        let owners = try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        var count = 0
        for owner in owners where (try? owner.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let repos = try fileManager.contentsOfDirectory(
                at: owner,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            count += repos.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }.count
        }
        return count
    }

    private func withOutputRoot<T>(_ operation: (URL) throws -> T) throws -> T {
        let resolved = try resolveOutputRoot()
        return try withResolvedRoot(resolved, operation)
    }

    private func withResolvedRoot<T>(
        _ resolved: ResolvedOutputRoot,
        _ operation: (URL) throws -> T
    ) throws -> T {
        let didStart = resolved.securityScopeURL?.startAccessingSecurityScopedResource() ?? false
        // 只记录真实访问时的授权结果，既不重新请求权限，也不保存目录路径。
        DiagnosticContext.current?.capture(DiagnosticEvent(
            level: resolved.securityScopeURL != nil && !didStart ? .warning : .info,
            category: "fileAccess", operation: "codeFlow", message: "Directory access observed",
            fields: ["scopeRequired": .boolean(resolved.securityScopeURL != nil),
                     "scopeStarted": .boolean(didStart)]))
        if resolved.securityScopeURL != nil && !didStart {
            throw CodeFlowStorageError.outputDirectoryUnavailable
        }
        defer {
            if didStart { resolved.securityScopeURL?.stopAccessingSecurityScopedResource() }
        }
        return try operation(resolved.url)
    }

    /// 只迁移能够识别的 CodeFlow 项目；目标冲突时以当前目录版本覆盖。
    func migrateProjects(
        from source: (url: URL, requiresSecurityScope: Bool),
        to destination: (url: URL, requiresSecurityScope: Bool)
    ) throws {
        try migrateProjects(
            from: ResolvedOutputRoot(
                url: source.url,
                securityScopeURL: source.requiresSecurityScope ? source.url : nil
            ),
            to: ResolvedOutputRoot(
                url: destination.url,
                securityScopeURL: destination.requiresSecurityScope ? destination.url : nil
            )
        )
    }

    private func migrateProjects(
        from source: ResolvedOutputRoot,
        to destination: ResolvedOutputRoot
    ) throws {
        guard source.url.standardizedFileURL != destination.url.standardizedFileURL else { return }

        try withResolvedRoot(source) { sourceRoot in
            try withResolvedRoot(destination) { destinationRoot in
                try fileManager.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
                let sourceProjects = try scanProjects(root: sourceRoot)
                var copiedDirectories: [URL] = []

                do {
                    for project in sourceProjects {
                        let target = try identityDirectory(
                            root: destinationRoot,
                            owner: project.directoryURL.deletingLastPathComponent().lastPathComponent,
                            name: project.directoryURL.lastPathComponent,
                            repositoryID: project.metadata.repository.githubID
                        )
                        let temporary = target
                            .deletingLastPathComponent()
                            .appendingPathComponent(".\(project.metadata.repository.name).migration-\(UUID().uuidString)")
                        try fileManager.createDirectory(at: temporary.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fileManager.copyItem(at: project.directoryURL, to: temporary)
                        if fileManager.fileExists(atPath: target.path) {
                            try fileManager.removeItem(at: target)
                        }
                        try fileManager.moveItem(at: temporary, to: target)
                        copiedDirectories.append(target)
                    }
                } catch {
                    // 源目录尚未删除；清理本轮已经复制的目标，保持切换前状态。
                    for directory in copiedDirectories { try? fileManager.removeItem(at: directory) }
                    throw error
                }

                // 目标已完整复制后，源清理由 best-effort 完成。即使某个旧文件被外部进程
                // 占用，也不能让 bookmark 停留在旧目录，否则已复制的新目录反而失去授权。
                for project in sourceProjects {
                    try? fileManager.removeItem(at: project.directoryURL)
                    let ownerDirectory = project.directoryURL.deletingLastPathComponent()
                    if (try? fileManager.contentsOfDirectory(atPath: ownerDirectory.path).isEmpty) == true {
                        try? fileManager.removeItem(at: ownerDirectory)
                    }
                }
                // HOM-203：源端 summary 也清掉，避免下次切回时被旧缓存误导。
                let sourceSummary = sourceRoot.appendingPathComponent(CodeFlowSummary.filename, isDirectory: false)
                try? fileManager.removeItem(at: sourceSummary)
            }
        }
    }

    private func resolveOutputRoot() throws -> ResolvedOutputRoot {
        if let fixedRootURL {
            return ResolvedOutputRoot(url: fixedRootURL, securityScopeURL: nil)
        }

        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else {
            return ResolvedOutputRoot(url: try defaultOutputRoot(), securityScopeURL: nil)
        }

        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw CodeFlowStorageError.invalidBookmark
        }
        guard fileManager.fileExists(atPath: url.path) else {
            throw CodeFlowStorageError.outputDirectoryUnavailable
        }
        if isStale {
            let refreshed = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(refreshed, forKey: Self.bookmarkKey)
        }
        return ResolvedOutputRoot(
            url: Self.customOutputRoot(for: url),
            securityScopeURL: url
        )
    }

    private func defaultOutputRoot() throws -> URL {
        try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Starcat/codeflow", isDirectory: true)
    }

    private func projectDirectory(root: URL, owner: String, name: String) -> URL {
        root.appendingPathComponent(owner, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Keep the familiar directory for the first identity at a path. A reused name
    /// receives its own directory so it cannot replace another repo's offline result.
    private func identityDirectory(root: URL, owner: String, name: String, repositoryID: Int64?) throws -> URL {
        let legacy = projectDirectory(root: root, owner: owner, name: name)
        guard let repositoryID, repositoryID > 0 else { return legacy }
        let alternate = legacy.deletingLastPathComponent().appendingPathComponent("\(name)~\(repositoryID)", isDirectory: true)
        if fileManager.fileExists(atPath: alternate.path) { return alternate }
        if let old = try loadProject(directory: legacy), old.metadata.repository.githubID != repositoryID {
            return alternate
        }
        return legacy
    }

    private func scanProjects(root: URL) throws -> [CodeFlowStoredProject] {
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        var result: [CodeFlowStoredProject] = []
        let owners = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        for owner in owners where (try? owner.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let repositories = try fileManager.contentsOfDirectory(at: owner, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            for repository in repositories where (try? repository.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                // 单个 metadata 损坏不应让整个数据管理页失效；该目录不会进入删除范围。
                do {
                    if let project = try loadProject(directory: repository) {
                        result.append(project)
                    }
                } catch {
                    continue
                }
            }
        }
        return result.sorted { $0.metadata.generation.generatedAt > $1.metadata.generation.generatedAt }
    }

    private func loadProject(directory: URL) throws -> CodeFlowStoredProject? {
        let pageURL = directory.appendingPathComponent("index.html")
        let metadataURL = directory.appendingPathComponent("metadata.json")
        let pageSize = (try? pageURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileManager.fileExists(atPath: pageURL.path),
              fileManager.fileExists(atPath: metadataURL.path),
              pageSize > 0 else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(CodeFlowMetadata.self, from: Data(contentsOf: metadataURL))
        return CodeFlowStoredProject(directoryURL: directory, pageURL: pageURL, metadata: metadata)
    }
}
