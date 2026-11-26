//
//  SkillWorkspaceSnapshotTests.swift
//  StarcatTests
//
//  验证本机库快照的身份、筛选与选择边界。全部数据来自确定性夹具，
//  不读取本机 Agent 目录，也不创建原生窗口。
//

import Foundation
import Testing
@testable import Starcat

/// 对同名、共享与部分失败作业务断言，避免列表行为仅靠 Preview 人工发现。
@Suite("Skill 工作台快照")
@MainActor
struct SkillWorkspaceSnapshotTests {
    @Test("同名不同来源保持独立")
    func sameNameDoesNotMergeSources() {
        let model = makeModel()
        model.searchText = "release-notes"
        #expect(model.visibleItems.count == 2)
        #expect(Set(model.visibleItems.map(\.id)).count == 2)
        #expect(Set(model.visibleItems.compactMap(\.source)).count == 2)
    }

    @Test("两个外部资料库完整内容相同才合并，另一个独立实体保持可选")
    func groupsOnlyVerifiedContent() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let home = fixture.home
        let roots = [
            SkillLibraryRoot(configuredPath: home.appendingPathComponent(".cc-switch/skills").path, agentIDs: [], scope: .external),
            SkillLibraryRoot(configuredPath: home.appendingPathComponent(".config/magpie/library/skills").path, agentIDs: [], scope: .external),
            SkillLibraryRoot(configuredPath: home.appendingPathComponent(".zcode/skills").path, agentIDs: ["zcode"], scope: .global)
        ]
        for root in roots {
            let parent = URL(fileURLWithPath: root.configuredPath)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture.content, to: parent.appendingPathComponent("sample"))
        }
        let other = URL(fileURLWithPath: roots[2].configuredPath).appendingPathComponent("sample/assets/data.txt")
        try Data("different attachment".utf8).write(to: other)
        let store = fixture.base.store
        let generation = await store.beginScan()
        let scanner = try LocalSkillScanner(distributionGate: DistributionGate(channel: .direct))
        #expect(try await store.apply(await scanner.scan(.init(generationID: generation, roots: roots))))
        let snapshot = try await store.snapshot()
        let model = SkillWorkspaceViewModel()
        model.navigation = .library(.external)
        model.applySnapshot(await snapshot.workspaceItems(for: [], paths: store.paths), roots: snapshot.roots)
        #expect(model.visibleItems.count == 2)
        let same = try #require(model.visibleItems.first { !$0.externalLibraries.isEmpty })
        let copies = model.members(of: same).filter { $0.managementKind == .external }
        #expect(copies.count == 2)
        #expect(Set(copies.flatMap(\.externalLibraries)) == ["CC Switch", "Magpie"])
        let otherCopy = try #require(copies.first { $0.id != same.id })
        model.selectedIDs = [same.id]
        model.inspectMember(otherCopy.id)
        #expect(model.selectedItem?.id == otherCopy.id)
        #expect(model.selectedIDs == [same.id])
    }

    @Test("同一物理根的配置别名共用一列并保留所有 Agent")
    func physicalColumnsRetainAliases() {
        let model = SkillWorkspaceViewModel()
        let physical = "/fixtures/shared/skills"
        let target = SkillAssignmentTarget(configuredPaths: [physical], resolvedParent: physical, agentIDs: ["codex"])
        let alias = SkillLibraryRoot(
            configuredPath: "/fixtures/claude/skills", resolvedPath: physical, agentIDs: ["claudeCode"], scope: .global
        )
        model.applySnapshot([], targets: [target], roots: [alias])
        #expect(model.placementTargets.count == 1)
        #expect(Set(model.placementTargets.first?.agentIDs ?? []) == ["codex", "claudeCode"])
        #expect(model.placementTargets.first?.configuredPaths.count == 2)
    }

    @Test("库筛选使用明确所有权及诊断", arguments: [
        (SkillWorkspaceFilter.all, 4), (.managed, 2), (.external, 2), (.updates, 1), (.attention, 1)
    ])
    func libraryFilters(expected: (SkillWorkspaceFilter, Int)) {
        let model = makeModel()
        model.navigation = .library(expected.0)
        #expect(model.visibleItems.count == expected.1)
        #expect(model.filterCounts[expected.0] == expected.1)
    }

    @Test("共享根在每个相关 Agent 可见，但物理条目不重复")
    func sharedEntryHasMultipleExposures() throws {
        let model = makeModel()
        model.navigation = .agent("Codex")
        #expect(model.visibleItems.count == 2)
        model.navigation = .agent("OpenCode")
        let shared = try #require(model.visibleItems.first)
        #expect(model.visibleItems.count == 1)
        #expect(shared.locations.count == 1)
        #expect(shared.locations.first?.isShared == true)
        #expect(model.filterCounts[.all] == 4)
    }

    @Test("搜索覆盖来源并忽略大小写与变音符号")
    func searchUsesMetadataAndSource() {
        let model = makeModel()
        model.searchText = " resume "
        #expect(model.visibleItems.count == 1)
        model.searchText = "GITHUB.COM/EXAMPLE"
        #expect(model.visibleItems.count == 1)
        #expect(model.visibleItems.first?.managementKind == .external)
    }

    @Test("按 Agent 补装与分配对照区分同内容外部入口、冲突和空闲目标")
    func placementMatchesAcrossSources() async throws {
        let fixture = try await AssignmentFixture.make()
        defer { fixture.base.remove() }
        let service = try fixture.coordinator()
        let targets = try await service.targets()
        let claude = try #require(targets.first { $0.agentIDs.contains("claudeCode") })
        let target = URL(fileURLWithPath: claude.id).appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let snapshot = try await fixture.base.store.snapshot()
        let model = SkillWorkspaceViewModel()
        model.navigation = .agent("Claude Code")
        model.agentCoverage = .available
        model.applySnapshot(await snapshot.workspaceItems(for: targets, paths: fixture.base.store.paths), targets: targets)
        #expect(model.visibleItems.map(\.id) == [fixture.entry.id])
        try FileManager.default.copyItem(at: fixture.content, to: target)
        model.applySnapshot(await snapshot.workspaceItems(for: targets, paths: fixture.base.store.paths))
        model.agentCoverage = .covered
        #expect(model.visibleItems.map(\.id) == [fixture.entry.id])
        #expect(try await fixture.base.store.snapshot().assignments.isEmpty)
        try Data("different".utf8).write(to: target.appendingPathComponent("assets/data.txt"))
        model.applySnapshot(await snapshot.workspaceItems(for: targets, paths: fixture.base.store.paths))
        model.agentCoverage = .attention
        #expect(model.visibleItems.map(\.id) == [fixture.entry.id])
        model.navigation = .agent("Codex")
        model.agentCoverage = .available
        #expect(model.visibleItems.map(\.id) == [fixture.entry.id])
    }

    @Test("筛选收敛选择，屏幕外条目不进入后续批量操作")
    func filterPrunesHiddenSelection() {
        let model = makeModel()
        model.selectedIDs = Set(model.items.map(\.id))
        model.searchText = "release-notes"
        #expect(model.selectedIDs.count == 2)
        model.navigation = .library(.external)
        #expect(model.selectedIDs.count == 1)
        #expect(model.selectedItem?.managementKind == .external)
    }

    @Test("失败保留上次快照和已选条目")
    func failurePreservesSnapshot() throws {
        let model = makeModel()
        let first = try #require(model.items.first)
        model.selectedIDs = [first.id]
        model.setLoadState(.failed("Permission denied"))
        #expect(model.items.count == 4)
        #expect(model.visibleItems.count == 4)
        #expect(model.selectedItem?.id == first.id)
        #expect(model.loadState == .failed("Permission denied"))
    }

    @Test("快照重排保留身份，删除已选条目后清空详情")
    func snapshotReconcilesSelection() throws {
        let model = makeModel()
        let first = try #require(model.items.first)
        model.selectedIDs = [first.id]
        model.applySnapshot(Array(model.items.reversed()))
        #expect(model.selectedItem?.id == first.id)
        model.applySnapshot(model.items.filter { $0.id != first.id })
        #expect(model.selectedIDs.isEmpty)
        #expect(model.selectedItem == nil)
    }

    @Test("打开资料库显示名称排序后的首项，主动清空后刷新不抢回选择")
    func initialSelectionFollowsDisplayedOrder() throws {
        let model = makeModel()
        let first = try #require(model.visibleItems.first)
        #expect(model.selectedItem?.id == first.id)
        #expect(model.visibleItems.map(\.name) == model.visibleItems.map(\.name).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        })
        model.selectedIDs.removeAll()
        model.applySnapshot(Array(model.items.reversed()))
        #expect(model.selectedIDs.isEmpty)
    }

    @Test("生产模型不包含 Preview 样例")
    func productionModelStartsEmpty() {
        let model = SkillWorkspaceViewModel()
        #expect(model.items.isEmpty)
        #expect(model.visibleItems.isEmpty)
        #expect(model.agentNames.isEmpty)
        #expect(model.sources.isEmpty)
    }

    private func makeModel() -> SkillWorkspaceViewModel {
        let model = SkillWorkspaceViewModel()
        model.applySnapshot(SkillWorkspacePreviewFixtures.items())
        return model
    }
}
