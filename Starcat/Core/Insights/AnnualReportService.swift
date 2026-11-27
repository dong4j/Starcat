//
//  AnnualReportService.swift
//  Starcat
//
//  账号目录内的正式年报。读取没有联网副作用，只有主动生成才替换已保存的报告。
//

import Foundation

/// 串行提交报告文件，网络等待期间允许读取旧报告。账号切换或同一报告再次生成会淘汰迟到的结果。
actor AnnualReportService {
    typealias Key = AnnualReportSnapshot.Key
    typealias FetchContributions = @Sendable (Int64, ClosedRange<Date>) async throws -> AnnualGitHubContributions

    struct Generation: Sendable {
        let report: AnnualReportSnapshot
        /// 上次完整报告继续可读，调用方可单独提示本次刷新的远端失败原因。
        let retainedBecause: AnnualContributionFailure?
    }

    enum ArchiveError: Error { case missingDirectory, incompatibleReport }

    private let database: any DatabaseManaging
    private let fetch: FetchContributions
    private var session = UUID()
    private var requests: [Key: UUID] = [:]

    init(database: any DatabaseManaging, fetch: @escaping FetchContributions) {
        self.database = database
        self.fetch = fetch
    }

    /// 在数据库切换前失效，包括快速退出后再次登录同一账号的情形。
    func resetForAccountChange() {
        session = UUID()
        requests.removeAll()
    }

    /// 打开既有快照不会创建目录、查询 GitHub 或重新给仓库分类。
    func saved(_ key: Key) async throws -> AnnualReportSnapshot? {
        let identity = session
        let directory = try await Self.directory(database, accountID: key.accountID)
        guard identity == session else { throw CancellationError() }
        return try read(key, at: file(key, in: directory))
    }

    /// 列举当前账号真正落盘的年份与时区。首份报告生成前目录可以不存在。
    func savedKeys(accountID: Int64) async throws -> [Key] {
        let identity = session
        let directory = try await Self.directory(database, accountID: accountID)
        guard identity == session else { throw CancellationError() }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: .skipsHiddenFiles)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return files.compactMap { url -> Key? in
            guard url.pathExtension == "json" else { return nil }
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: "@", maxSplits: 1)
            guard parts.count == 2, let year = Int(parts[0]),
                  let zone = TimeZone(identifier: parts[1].replacingOccurrences(of: "~", with: "/")) else { return nil }
            return Key(accountID: accountID, year: year, timeZone: zone)
        }.sorted { $0.year == $1.year ? $0.timeZone.identifier < $1.timeZone.identifier : $0.year > $1.year }
    }

    /// 先冻结本机证据，再以相同起止请求 GitHub。刷新失败不可把已保存的远端数字替换成空值。
    func generate(_ key: Key, cutoff: Date = Date()) async throws -> Generation {
        let request = UUID()
        requests[key] = request
        defer { if requests[key] == request { requests[key] = nil } }
        let directory = try await Self.directory(database, accountID: key.accountID)
        let url = try file(key, in: directory)
        let facts = try await KnowledgeProfileFactsProvider(database: database).annual(
            year: key.year, timeZone: key.timeZone, accountID: key.accountID, scope: .starred, cutoff: cutoff)
        let range = try AnnualGitHubContributions.range(window: facts.window, cutoff: facts.cutoff)
        try check(request, key)
        let source: AnnualReportSnapshot.GitHubSource
        do {
            source = .available(try await fetch(key.accountID, range))
        } catch let error as KnowledgeProfileFactsProvider.QueryError {
            throw error
        } catch {
            source = .unavailable(try AnnualContributionFailure.classify(error))
        }
        _ = try await Self.directory(database, accountID: key.accountID)
        try check(request, key)
        if case let .unavailable(reason) = source, let previous = try read(key, at: url),
           case .available = previous.github {
            return Generation(report: previous, retainedBecause: reason)
        }
        let report = AnnualReportSnapshot(formatVersion: AnnualReportSnapshot.currentFormat,
                                          key: key, generatedAt: Date(), knowledge: facts, github: source)
        let data = try JSONEncoder().encode(report)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return Generation(report: report, retainedBecause: nil)
    }

    private func check(_ request: UUID, _ key: Key) throws {
        try Task.checkCancellation()
        guard requests[key] == request else { throw CancellationError() }
    }

    /// 模型调用可能跨越切号、刷新和重新选年；只允许把回复附回发起请求的那份快照。
    func interpret(_ key: Key, generatedAt: Date, locale: String,
                   generate: @Sendable (AnnualReportInterpretation.Input) async throws -> String) async throws -> AnnualReportSnapshot {
        let identity = session
        guard let report = try await saved(key), report.generatedAt == generatedAt else {
            throw AnnualReportInterpretation.Failure.snapshotChanged
        }
        let input = AnnualReportInterpretation.Input(report)
        guard !input.facts.isEmpty else { throw AnnualReportInterpretation.Failure.noEvidence }
        let response = try await generate(input)
        let result = try AnnualReportInterpretation(response: response, input: input, locale: locale)
        let directory = try await Self.directory(database, accountID: key.accountID)
        try Task.checkCancellation()
        let url = try file(key, in: directory)
        guard identity == session, var current = try read(key, at: url), current.generatedAt == generatedAt else {
            throw AnnualReportInterpretation.Failure.snapshotChanged
        }
        current.interpretation = result
        try JSONEncoder().encode(current).write(to: url, options: .atomic)
        return current
    }

    /// 跟随实际打开的账号库（包括测试的隔离目录）；不会在共享或匿名目录降级保存。
    @MainActor
    private static func directory(_ database: any DatabaseManaging, accountID: Int64) throws -> URL {
        guard database.currentUserId == accountID else { throw KnowledgeProfileFactsProvider.QueryError.accountChanged }
        guard let path = database.databasePath else { throw ArchiveError.missingDirectory }
        return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("annual-reports", isDirectory: true)
    }

    private func file(_ key: Key, in directory: URL) throws -> URL {
        guard (1...9999).contains(key.year) else { throw KnowledgeProfileFactsProvider.QueryError.invalidPeriod }
        let zone = key.timeZone.identifier.replacingOccurrences(of: "/", with: "~")
        return directory.appendingPathComponent("\(key.year)@\(zone).json")
    }

    private func read(_ key: Key, at url: URL) throws -> AnnualReportSnapshot? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let report = try JSONDecoder().decode(AnnualReportSnapshot.self, from: data)
        guard report.formatVersion == AnnualReportSnapshot.currentFormat, report.key == key,
              report.knowledge.accountID == key.accountID, report.knowledge.timeZoneID == key.timeZone.identifier
        else { throw ArchiveError.incompatibleReport }
        return report
    }
}
