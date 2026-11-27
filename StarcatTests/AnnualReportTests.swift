//
//  AnnualReportTests.swift
//  StarcatTests
//
//  使用隔离的磁盘账号库复验 #210 的固定样例，包含真正的归档、重开与切号。
//

import Foundation
import GRDB
import ImageIO
import MCP
import Testing
import WebKit
@testable import Starcat

@Suite("年度报告自然年取数与本机留存")
struct AnnualReportTests {
    private func instant(_ date: String) throws -> Date { try Date.ISO8601FormatStyle().parse(date) }

    private func connected(_ database: any DatabaseManaging) -> AnnualReportService {
        AnnualReportService(database: database) { _, range in
            AnnualGitHubContributions(requested: range, returned: range, restrictedCount: 0,
                                      calendar: .init(totalContributions: 0, weeks: []))
        }
    }

    /// 共享上海样例，真实磁盘留存，GitHub 网络只在测试中替换。
    private func readingFixture(_ root: URL) async throws -> (AnnualReportService, AnnualReportSnapshot, DatabaseManager) {
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        try await KnowledgeProfileFactsTests.seedAnnualFixture(in: database)
        let service = connected(database)
        let key = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: try #require(TimeZone(identifier: "Asia/Shanghai")))
        return try await (service, service.generate(key, cutoff: instant("2026-01-01T00:00:00Z")).report, database)
    }

    @Test("洞察七章读取真实快照；未知日、零日、季度主题和仓库证据可区分")
    @MainActor func bundledChapters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, report, _) = try await readingFixture(root)
        let data = AnnualReportReading(report)
        #expect(data.counts.starActions == 3 && data.counts.distinctStarredRepos == 2 && data.counts.reposWithWriting == 1)
        #expect(data.days.count == 366 && data.days.first?.date == "2024-12-31" && data.days.first?.count == nil)
        #expect(data.months[3].counts.reposWithWriting == nil && data.months[8].counts.reposWithWriting == 0)
        #expect(data.quarters[2].topics.contains { $0.name == "swift" && Set($0.repositories) == ["1", "2"] })
        #expect(data.repositoryLink("1")?.repositoryID == 1)
        let json = String(decoding: try JSONEncoder().encode(data), as: UTF8.self)
        #expect(!json.contains("secret body"))
        var actions: [String] = []
        let input = AnnualReportWebView(json: json, revision: UUID(), localeID: "en", dark: false, reduceMotion: true, scale: 1) {
            action, _ in actions.append(action)
        }
        let coordinator = input.makeCoordinator()
        let web = input.makeWebView(coordinator)
        defer { AnnualReportWebView.dismantleNSView(web, coordinator: coordinator) }
        var ready = false
        for _ in 0..<150 {
            let count = try? await web.evaluateJavaScript("document.querySelectorAll('#nav button').length") as? Int
            if count == 7 { ready = true; break }
            if actions.contains("failed") { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        try #require(ready)
        let headings = try await web.callAsyncJavaScript("""
            const titles = [];
            for (let index = 0; index < 7; ++index) {
                document.querySelectorAll('#nav button')[index].click();
                titles.push(document.querySelector('#chapter h1').textContent);
                if (index === 1 && document.querySelectorAll('.cell.unknown').length !== 366) throw Error('Unknown dates');
                if (index === 2) {
                    document.querySelector('.group').click();
                    document.querySelector('#detail-items button').click();
                    document.getElementById('close').click();
                }
                if (index === 5 || index === 6) document.querySelector('#chapter button.primary').click();
            }
            return titles;
            """, arguments: [:], in: nil, contentWorld: .page) as? [String]
        let labels = AnnualReportLabels.web
        #expect(headings == ["title","footprint","interests","journey","knowledge","reading","cover"].compactMap { labels[$0] })
        for action in ["repository", "interpret", "share"] { #expect(actions.contains(action)) }
        #expect(!actions.contains("failed"))
    }

    @Test("AI 只收到聚合与覆盖，拒绝无效引用与数字；刷新后不能挂回旧解读")
    func boundInterpretation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, report, _) = try await readingFixture(root)
        let answer = #"{"observations":[{"text":"A repository was starred again.","evidence":["starActions","distinctStarredRepos"]}]}"#
        let updated = try await service.interpret(report.key, generatedAt: report.generatedAt, locale: "en") { input in
            #expect(input.facts["starActions"] == 3 && input.facts["reposWithWriting"] == 1)
            let raw = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
            for privateValue in ["private-project","secret body","local AI","o/1","accountID"] { #expect(!raw.contains(privateValue)) }
            return answer
        }
        #expect(updated.interpretation?.observations.first?.evidence == ["starActions","distinctStarredRepos"])
        #expect(try await service.saved(report.key)?.interpretation == updated.interpretation)
        for invalid in [answer.replacingOccurrences(of: "starActions", with: "mastery"),
                        answer.replacingOccurrences(of: "again", with: "999 times"),
                        answer.replacingOccurrences(of: "again", with: "3.2 times"),
                        answer.replacingOccurrences(of: "again", with: "3%")] {
            await #expect(throws: AnnualReportInterpretation.Failure.self) {
                _ = try await service.interpret(report.key, generatedAt: report.generatedAt, locale: "en") { _ in invalid }
            }
        }
        #expect(try await service.saved(report.key)?.interpretation == updated.interpretation)
        let fresh = try await service.generate(report.key).report
        #expect(fresh.interpretation == nil)
        await #expect(throws: AnnualReportInterpretation.Failure.self) {
            _ = try await service.interpret(report.key, generatedAt: report.generatedAt, locale: "en") { _ in answer }
        }
    }

    @MainActor @Test("公开预览、PNG、JSON 与公共导出使用同一选择，不含个人字段")
    func publicCoverAndArtifacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, report, database) = try await readingFixture(root)
        let selected = AnnualReportPublicSummary(report: report, metrics: [.starActions])
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(selected)) as? [String: Any])
        #expect(Set(object.keys) == ["year","starActions","starCoverage"] && object["starActions"] as? Int == 3)
        #expect(AnnualReportPublicSummary(report: report, metrics: []).starCoverage == nil)
        let png = try AnnualReportCover.png(selected, locale: Locale(identifier: "de"))
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(props[kCGImagePropertyPixelWidth as String] as? Int == 1080)
        #expect(props[kCGImagePropertyPixelHeight as String] as? Int == 1350)
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        #expect(Set(exif.keys).isSubset(of: ["ColorSpace", "PixelXDimension", "PixelYDimension"]))
        #expect(props[kCGImagePropertyGPSDictionary as String] == nil)
        #expect(props[kCGImagePropertyIPTCDictionary as String] == nil)
        for secret in ["private-project", "local AI", "secret body"] { #expect(!props.description.contains(secret)) }
        let facade = StarcatMCPPublicFacade(database: database, signedInUserID: { 42 })
        defer { for item in facade.diagnosticExports.values { try? FileManager.default.removeItem(at: item.url) } }
        let args: [String: Value] = ["year": .int(2025), "time_zone": .string("Asia/Shanghai"), "metrics": .array([.string("starActions")])]
        let preview = try await facade.annualReportOperation("get_public_annual_report", arguments: args, service: service)
        #expect(preview.objectValue?["data"]?.objectValue?["starActions"]?.intValue == 3)
        #expect(preview.objectValue?["data"]?.objectValue?["reposWithWriting"] == nil)
        let input = try await facade.annualReportOperation("interpret_annual_report", arguments: args, service: service)
        #expect(input.objectValue?["dry_run"]?.boolValue == true)
        await #expect(throws: StarcatMCPError.self) {
            _ = try await facade.annualReportOperation("interpret_annual_report",
                arguments: args.merging(["dry_run": .bool(false)]) { _, new in new }, service: service)
        }
        let job = try await facade.annualReportOperation("export_public_annual_report", arguments:
            args.merging(["dry_run": .bool(false), "format": .string("json")]) { _, new in new }, service: service)
        let id = try #require(job.objectValue?["task_id"]?.stringValue)
        for _ in 0..<500 where facade.tasks.isActive(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try facade.tasks.status(id: id).objectValue?["state"]?.stringValue == "succeeded")
        let file = try #require(facade.diagnosticExports.values.first?.url)
        #expect(try JSONDecoder().decode(AnnualReportPublicSummary.self, from: Data(contentsOf: file)) == selected)
    }

    @Test("上海和 UTC 复用同份重复收藏样例，季度主题及有日期的行动可以追溯")
    func sharedFixture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        try await KnowledgeProfileFactsTests.seedAnnualFixture(in: database)
        let service = connected(database)
        let key = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: try #require(TimeZone(identifier: "Asia/Shanghai")))
        let cutoff = try instant("2026-01-01T00:00:00Z")
        let result = try await service.generate(key, cutoff: cutoff).report
        #expect(result.knowledge.shareCounts.starActions == 3)
        #expect(result.generatedAt >= result.knowledge.classifiedAt && result.generatedAt > cutoff)
        #expect(result.knowledge.shareCounts.distinctStarredRepos == 2)
        #expect(result.knowledge.shareCounts.reposWithWriting == 1)
        #expect(result.knowledge.localCoverage == .partial)
        let months = result.periods(.month)
        try #require(months.count == 12)
        #expect(months[3].shareCounts.reposWithWriting == nil)
        #expect(months[8].shareCounts.reposWithWriting == 0)
        let quarters = result.periods(.quarter)
        try #require(quarters.count == 4)
        #expect(quarters[2].groups(by: .topic, members: .starredInPeriod)["swift"] == [1, 2])
        #expect(result.actionTrails.map(\.repoID) == [1])
        let trail = try #require(result.actionTrails.first)
        #expect(trail.events.map(\.date) == trail.events.map(\.date).sorted())
        #expect(trail.events.contains { $0.action == .enteredLibrary && $0.source == .autoLibrary })
        guard case let .available(contributions) = result.github else { Issue.record("缺少 GitHub 结果"); return }
        #expect(contributions.requested.lowerBound == (try instant("2024-12-31T16:00:00Z")))
        #expect(contributions.requested.upperBound == (try instant("2025-12-31T15:59:59Z")))
        let utcKey = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: .gmt)
        let utc = try await service.generate(utcKey, cutoff: cutoff).report
        #expect(utc.knowledge.shareCounts.starActions == 2)
        #expect(try await service.savedKeys(accountID: 42) == [key, utcKey])
    }

    @Test("离线首份报告、成功补齐、断网重启与刷新失败保留上次完整副本")
    func diskLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        try await KnowledgeProfileFactsTests.seedAnnualFixture(in: database)
        let key = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: .gmt)
        let offline = AnnualReportService(database: database) { _, _ in throw NetworkError.transport(underlying: URLError(.notConnectedToInternet)) }
        #expect(try await offline.savedKeys(accountID: 42).isEmpty)
        #expect(try await offline.saved(key) == nil)
        let local = try await offline.generate(key)
        guard case .unavailable(.offline) = local.report.github else { Issue.record("缺少离线状态"); return }
        #expect(local.report.knowledge.writtenRepoIDs == [1])
        let complete = try await connected(database).generate(key).report
        let reopened = try DatabaseManager(userId: 42, basePathOverride: root)
        let reader = AnnualReportService(database: reopened) { _, _ in
            Issue.record("重开已存报告不应访问网络"); throw CancellationError()
        }
        try await database.writer.write { db in try db.execute(sql: "UPDATE tags SET name='changed'") }
        let saved = try #require(try await reader.saved(key))
        #expect(saved.knowledge.classifiedAt == complete.knowledge.classifiedAt)
        #expect(saved.knowledge.groups(by: .userTag, members: .current)["local AI"] == [1])
        let refreshed = try await offline.generate(key)
        #expect(refreshed.retainedBecause == .offline)
        #expect(refreshed.report.generatedAt == complete.generatedAt)
        #expect(refreshed.report.knowledge.classifiedAt == complete.knowledge.classifiedAt)
        let fresh = try await connected(database).generate(key).report
        #expect(fresh.knowledge.groups(by: .userTag, members: .current)["changed"] == [1])
    }

    @Test("闰年与当前年截止保留秒精度，未来年份不触发远端读取")
    func truncatedAndLeapYear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 1, basePathOverride: root)
        let service = connected(database)
        let key = AnnualReportSnapshot.Key(accountID: 1, year: 2024, timeZone: .gmt)
        let leapDay = try instant("2024-02-29T23:59:59Z")
        let report = try await service.generate(key, cutoff: leapDay.addingTimeInterval(0.8)).report
        guard case let .available(source) = report.github else { Issue.record("缺少贡献日期"); return }
        #expect(source.requested.upperBound == leapDay)
        #expect(report.knowledge.window.duration == 366 * 86400)
        #expect(report.periods(.month).count == 2 && report.periods(.quarter).count == 1)
        let future = AnnualReportSnapshot.Key(accountID: 1, year: 2025, timeZone: .gmt)
        let noNetwork = AnnualReportService(database: database) { _, _ in
            Issue.record("未来窗口不应发请求"); throw CancellationError()
        }
        await #expect(throws: KnowledgeProfileFactsProvider.QueryError.invalidPeriod) { try await noNetwork.generate(future, cutoff: leapDay) }
        #expect(try await noNetwork.saved(future) == nil)
        let ny = AnnualReportSnapshot.Key(accountID: 1, year: 2024, timeZone: try #require(TimeZone(identifier: "America/New_York")))
        let daylight = try await service.generate(ny, cutoff: instant("2024-04-05T00:00:00Z")).report.periods(.month)
        try #require(daylight.count == 4)
        #expect(daylight[2].window.start == (try instant("2024-03-01T05:00:00Z")))
        #expect(daylight[2].window.end == (try instant("2024-04-01T04:00:00Z")))
    }

    @MainActor
    @Test("公共入口预览不生成，执行后同一报告可分页读回")
    func publicReadAndGenerate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        try await KnowledgeProfileFactsTests.seedAnnualFixture(in: database)
        let service = connected(database)
        let tasks = StarcatMCPTaskStore()
        let facade = StarcatMCPPublicFacade(database: database, signedInUserID: { 42 }, tasks: tasks)
        let query: [String: Value] = ["year": .int(2025), "time_zone": .string("Asia/Shanghai")]
        let preview = try await facade.annualReportOperation("generate_annual_report", arguments: query, service: service)
        #expect(preview.objectValue?["dry_run"]?.boolValue == true)
        let miss = try await facade.annualReportOperation("get_annual_report", arguments: query, service: service)
        #expect(miss.objectValue?["cache_hit"]?.boolValue == false)
        let job = try await facade.annualReportOperation("generate_annual_report",
            arguments: query.merging(["dry_run": .bool(false)]) { _, new in new }, service: service)
        let id = try #require(job.objectValue?["task_id"]?.stringValue)
        for _ in 0..<500 where tasks.isActive(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try tasks.status(id: id).objectValue?["state"]?.stringValue == "succeeded")
        let result = try await facade.annualReportOperation("get_annual_report", arguments: query, service: service)
        let data = try #require(result.objectValue?["data"]?.objectValue)
        #expect(data["counts"]?.objectValue?["starActions"]?.intValue == 3)
        #expect(data["github"]?.objectValue?["total"]?.intValue == 0)
        let page = try await facade.annualReportOperation("get_annual_report",
            arguments: query.merging(["section": .string("events"), "limit": .int(1)]) { _, new in new }, service: service)
        #expect(page.objectValue?["items"]?.arrayValue?.count == 1 && page.objectValue?["next_offset"]?.intValue == 1)
        let specs = StarcatMCPPublicCatalog.specs
        #expect(specs.first { $0.name == "get_annual_report" }?.permission == "read")
        #expect(specs.first { $0.name == "generate_annual_report" }?.permission == "write")
    }

    @Test("切换账号后迟到的响应不能生成文件，重新登录原账号也不会复活旧请求")
    func switchingAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let service = AnnualReportService(database: database) { _, _ in
            entered.finish()
            for await _ in release { break }
            throw URLError(.notConnectedToInternet)
        }
        let key = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: .gmt)
        let task = Task { try await service.generate(key) }
        for await _ in started {}
        await service.resetForAccountChange()
        try await database.reopen(userId: 43)
        await #expect(throws: KnowledgeProfileFactsProvider.QueryError.accountChanged) { try await service.saved(key) }
        #expect(try await service.savedKeys(accountID: 43).isEmpty)
        try await database.reopen(userId: 42)
        gate.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await service.saved(key) == nil)
    }

    @Test("同一年两次重生成时，旧请求迟到后保留新快照")
    func overlappingRefreshes() async throws {
        actor Requests {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(userId: 42, basePathOverride: root)
        let requests = Requests()
        let (started, entered) = AsyncStream<Void>.makeStream()
        let (release, gate) = AsyncStream<Void>.makeStream()
        let service = AnnualReportService(database: database) { _, range in
            let count = await requests.next()
            if count == 1 {
                entered.finish()
                for await _ in release { break }
            }
            return .init(requested: range, returned: range, restrictedCount: 0,
                         calendar: .init(totalContributions: count, weeks: []))
        }
        let key = AnnualReportSnapshot.Key(accountID: 42, year: 2025, timeZone: .gmt)
        let older = Task { try await service.generate(key) }
        for await _ in started {}
        _ = try await service.generate(key)
        gate.finish()
        await #expect(throws: CancellationError.self) { try await older.value }
        let saved = try #require(try await service.saved(key))
        guard case let .available(source) = saved.github else { Issue.record("新快照应保留"); return }
        #expect(source.calendar.totalContributions == 2)
    }
}
