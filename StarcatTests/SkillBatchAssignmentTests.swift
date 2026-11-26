//
//  SkillBatchAssignmentTests.swift
//  StarcatTests
//
//  用真实临时分配验证批量范围、部分失败、取消与重试；
//  不依赖 UI 乐观状态，不触碰用户 Home。
//

import Foundation
import Testing
@testable import Starcat

@Suite("Skill 批量分配")
struct SkillBatchAssignmentTests {
    @Test("App Store 在构造批量服务时拒绝")
    func rejectsAppStore() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let assignments = try fixture.coordinator()
        #expect(throws: DistributionGateError.self) {
            _ = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .appStore))
        }
    }

    @Test("重复选择和共享物理根只形成一个计划")
    func deduplicatesSelection() async throws {
        let fixture = try await AssignmentFixture.make(shared: true)
        defer { fixture.base.remove() }
        let assignments = try fixture.coordinator()
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let target = try #require(try await assignments.targets().first)
        let rows = try await service.prepare(entryIDs: [fixture.entry.id, fixture.entry.id], action: .assign, targetIDs: [target.id])
        #expect(rows.count == 1)
        #expect(rows.first?.target?.configuredPaths.count == 2)
        #expect(try await fixture.base.store.snapshot().assignments.isEmpty)
        #expect(await service.execute(rows).first?.result?.isSuccess == true)
        #expect(try await fixture.base.store.snapshot().assignments.count == 1)
    }

    @Test("六个物理组合保留四项写入、一项已覆盖和一项外部冲突")
    func mixedPhysicalTargetsProduceCompleteResults() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let second = try await fixture.base.plan()
        let reviewSource = fixture.base.root.appendingPathComponent("incoming/review")
        try FileManager.default.copyItem(at: fixture.base.incoming, to: reviewSource)
        let manifest = Data("---\nname: review\ndescription: Review fixture.\n---\n".utf8)
        try manifest.write(to: reviewSource.appendingPathComponent("SKILL.md"))
        var review = second.entry
        review.manifestName = "review"
        let fingerprint = try await SkillFilePrimitives.fingerprint(reviewSource)
        let revision = SkillLibraryRevision(
            entryID: review.id, contentDigest: fingerprint.digest, manifestDigest: SkillFilePrimitives.digest(manifest),
            upstreamCommit: nil
        )
        let importPlan = SkillContentOperationPlan(
            source: second.source, entry: review, revision: revision, incomingDirectory: reviewSource.path, fingerprint: fingerprint,
            previousEntry: nil, previousReceipt: nil
        )
        #expect(try await fixture.base.coordinator().execute(importPlan).isSuccess)
        let cursor = RepoSkillTargetPreset.cursor.agent.directoryURL(home: fixture.home, environment: [:])
        try FileManager.default.createDirectory(at: cursor, withIntermediateDirectories: true)
        let equivalent = cursor.appendingPathComponent("sample")
        try FileManager.default.copyItem(at: fixture.content, to: equivalent)
        let collision = cursor.appendingPathComponent("review")
        try FileManager.default.copyItem(at: reviewSource, to: collision)
        let attachment = collision.appendingPathComponent("assets/data.txt")
        let modified = Data("foreign attachment".utf8)
        try modified.write(to: attachment)
        let assignments = try SkillAssignmentCoordinator(
            store: fixture.base.store, distributionGate: .init(channel: .direct), home: fixture.home,
            environment: [:], detectedPresets: [.codex, .claudeCode, .cursor]
        )
        let targets = try await assignments.targets()
        #expect(targets.count == 3)
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: .init(channel: .direct))
        let rows = try await service.prepare(
            entryIDs: [fixture.entry.id, review.id], action: .assign, targetIDs: Set(targets.map(\.id))
        )
        #expect(rows.count == 6 && rows.count(where: \.isReady) == 4)
        #expect(rows.count { $0.result?.status == .alreadySatisfied } == 1)
        #expect(rows.count { $0.result?.status == .conflict } == 1)
        let results = await service.execute(rows)
        #expect(results.count { $0.result?.status == .succeeded } == 4)
        let received = try await fixture.base.store.snapshot().assignments
        #expect(received.count == 4)
        #expect(received.allSatisfy { SkillFilePrimitives.isSymbolicLink(URL(fileURLWithPath: $0.targetPath)) })
        #expect(try Data(contentsOf: attachment) == modified)
        #expect(!SkillFilePrimitives.isSymbolicLink(equivalent))
    }

    @Test("两个同名异内容条目竞争同一个空目标时不按列表顺序覆盖")
    func rejectsAmbiguousSelections() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let second = try await fixture.base.plan(text: "different")
        #expect(try await fixture.base.coordinator().execute(second).isSuccess)
        let assignments = try fixture.coordinator()
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let target = try #require(try await assignments.targets().first)
        let rows = try await service.prepare(entryIDs: [fixture.entry.id, second.entry.id], action: .assign, targetIDs: [target.id])
        #expect(rows.count == 2 && rows.allSatisfy { $0.result?.status == .conflict })
        #expect(await service.execute(rows).allSatisfy { $0.result?.status == .conflict })
        #expect(try await fixture.base.store.snapshot().assignments.isEmpty)
    }

    @Test("外部项和无分配项保留明确失败，不能丢出结果列表")
    func retainsBlockedRows() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let external = SkillLibraryEntry(manifestName: "outside", summary: "", managementKind: .external)
        try await fixture.base.store.save(external)
        let assignments = try fixture.coordinator()
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let target = try #require(try await assignments.targets().first)
        let rows = try await service.prepare(entryIDs: [fixture.entry.id, external.id], action: .assign, targetIDs: [target.id])
        let results = await service.execute(rows)
        #expect(results.count == 2)
        #expect(results.first?.result?.isSuccess == true)
        #expect(results.last?.result?.status == .conflict)
        let absent = try await service.prepare(entryIDs: [external.id], action: .uninstall, targetIDs: [])
        #expect(absent.count == 1)
        #expect(absent.first?.result?.status == .conflict)
    }

    @Test("部分失败仅重新预检失败目标，成功项不再次提交")
    func retriesOnlyFailure() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let other = try await secondTarget(fixture)
        let assignments = try fixture.coordinator()
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let targets = try await assignments.targets()
        let rows = try await service.prepare(
            entryIDs: [fixture.entry.id], action: .assign, targetIDs: Set(targets.map(\.id))
        )
        let occupied = other.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        let completed = await service.execute(rows)
        #expect(completed.filter { $0.result?.isSuccess == true }.count == 1)
        #expect(completed.filter { $0.result?.canRetry == true }.count == 1)
        let success = try #require(completed.first { $0.result?.isSuccess == true })
        try FileManager.default.removeItem(at: occupied)
        let retry = try await service.retryPreview(completed)
        #expect(retry.filter(\.isReady).count == 1)
        #expect(retry.first { $0.id == success.id }?.result?.id == success.result?.id)
        let finished = await service.execute(retry)
        #expect(finished.allSatisfy { $0.result?.isSuccess == true })
        #expect(try await fixture.base.store.snapshot().assignments.count == 2)
    }

    @Test("取消保留当前项成功，其余项目明确 cancelled")
    func cancelsRemaining() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        _ = try await secondTarget(fixture)
        let assignments = try fixture.coordinator()
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let rows = try await service.prepare(
            entryIDs: [fixture.entry.id], action: .assign, targetIDs: Set(try await assignments.targets().map(\.id))
        )
        let task = Task {
            await service.execute(rows) { event in
                if case .finished = event { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let completed = await task.value
        #expect(completed.first?.result?.isSuccess == true)
        #expect(completed.last?.result?.status == .cancelled)
        #expect(try await fixture.base.store.snapshot().assignments.count == 1)
    }

    @Test("提交后故障保留 needsRecovery，不能进入普通失败重试")
    func excludesRecoveryFromRetry() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let assignments = try fixture.coordinator { if $0 == .afterLink { throw CocoaError(.fileWriteUnknown) } }
        let service = try SkillBatchAssignmentService(assignments: assignments, distributionGate: DistributionGate(channel: .direct))
        let rows = try await service.prepare(
            entryIDs: [fixture.entry.id], action: .assign, targetIDs: Set(try await assignments.targets().map(\.id))
        )
        let completed = await service.execute(rows)
        #expect(completed.first?.result?.status == .needsRecovery)
        #expect(try await service.retryPreview(completed).first?.isReady == false)
        #expect(SkillFilePrimitives.isSymbolicLink(fixture.target))
    }

    /// 第二个独立物理根与共享别名分别测试，避免把两种去重语义混在一起。
    private func secondTarget(_ fixture: AssignmentFixture) async throws -> URL {
        let root = fixture.home.appendingPathComponent(".claude/skills")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await fixture.base.store.save(SkillLibraryRoot(configuredPath: root.path, agentIDs: ["claudeCode"], scope: .global))
        return root
    }
}
