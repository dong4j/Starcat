//
//  SkillWorkspaceViewModel.swift
//  Starcat
//
//  独立 Skill 窗口的导航状态。只消费完整本机库快照，
//  窗口显式显示后才创建索引会话，不把演示条目混入生产模型。
//

import Foundation
import Observation

/// 库级筛选不使用仓库详情安装器的“待安装”等状态，避免混淆本机库与下载会话。
enum SkillWorkspaceFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case managed
    case external
    case updates
    case attention

    var id: Self { self }

    var titleKey: String {
        switch self {
        case .all: "repo.skills.list.all"
        case .managed: "skills.workspace.filter.managed"
        case .external: "skills.workspace.filter.external"
        case .updates: "skills.workspace.filter.updates"
        case .attention: "skills.workspace.filter.attention"
        }
    }

    var systemImage: String {
        switch self {
        case .all: "books.vertical"
        case .managed: "shippingbox"
        case .external: "folder"
        case .updates: "arrow.triangle.2.circlepath"
        case .attention: "exclamationmark.triangle"
        }
    }
}

/// 目录树中的库筛选、Agent 与来源互斥，避免多组选择同时生效却无法解释。
enum SkillWorkspaceNavigation: Hashable, Sendable {
    case library(SkillWorkspaceFilter)
    case agent(String)
    case source(String)
}

/// 已检测的 Agent 有空目录也能补装；未确定可写的目录只展示已发现的入口。
enum SkillAgentCoverage: String, CaseIterable, Identifiable {
    case covered, available, attention, unavailable

    var id: Self { self }
    var titleKey: String {
        switch self {
        case .covered: "skills.workspace.coverage.covered"
        case .available: "skills.workspace.coverage.available"
        case .attention: "skills.workspace.filter.attention"
        case .unavailable: "skills.assignment.noTargets"
        }
    }
}

/// 分配表按物理目录读取状态，同一 Agent 的其他目录不会遮住这里的冲突。
enum SkillPlacementState: Equatable {
    case linked, copied, external, paused, missing, conflict, available, unavailable

    var titleKey: String {
        switch self {
        case .linked: "skills.assignment.state.linked"
        case .copied: SkillAssignmentMode.copy.titleKey
        case .external: "skills.workspace.coverage.covered"
        case .paused: "skills.assignment.state.paused"
        case .missing: "skills.assignment.state.missing"
        case .conflict: "repo.skills.target.conflict"
        case .available: "skills.workspace.coverage.available"
        case .unavailable: "skills.assignment.noTargets"
        }
    }

    var symbol: String {
        switch self {
        case .linked: "link"
        case .copied: "doc.on.doc"
        case .external: "checkmark.circle"
        case .paused: "pause.circle"
        case .missing, .conflict: "exclamationmark.circle"
        case .available: "plus.circle"
        case .unavailable: "minus.circle"
        }
    }
}

/// 结果属于已确认的操作。列表重新筛选后仍可按原条目和回执恢复暂停入口。
struct SkillWorkspacePlacementResult {
    let plan: SkillAssignmentPlan
    let outcome: SkillOperationResult
}

/// 已打开的批量审核持有当时的选择，列表刷新或操作完成从筛选移走条目也能查看结果。
enum SkillWorkspaceBatch {
    case assignment([UUID], Set<String>)
    case update([UUID])
}

/// 刷新失败不代表旧条目消失；状态与条目快照分别更新。
enum SkillWorkspaceLoadState: Equatable, Sendable {
    case ready
    case loading
    case failed(String)
    case partial(String)

    var message: String? {
        switch self {
        case .failed(let message), .partial(let message): message
        case .ready, .loading: nil
        }
    }
}

/// 应用级协调器持有此会话，关闭主窗口或切换 GitHub 账号不会丢失本机导航。
@MainActor
@Observable
final class SkillWorkspaceViewModel {
    @ObservationIgnored private(set) var libraryEnvironment: SkillLibraryEnvironment?
    /// List 的单选绑定允许系统短暂清空选择；读取时回退到全部条目。
    var navigation: SkillWorkspaceNavigation? = .library(.all) {
        didSet {
            guard navigation != oldValue else { return }
            placementEntryID = nil
            chosenTab = nil
            agentCoverage = .covered
            rebuildVisibleItems()
        }
    }
    var searchText = "" {
        didSet { rebuildVisibleItems() }
    }
    var selectedIDs: Set<UUID> = []
    var agentCoverage: SkillAgentCoverage = .covered {
        didSet { rebuildVisibleItems() }
    }
    var ownershipFilter: SkillLibraryManagementKind? {
        didSet { rebuildVisibleItems() }
    }
    var sourceFilter: String? {
        didSet { rebuildVisibleItems() }
    }
    var batch: SkillWorkspaceBatch?
    var placementResult: SkillWorkspacePlacementResult?
    var chosenTab: SkillDetailTab?
    var selectedFiles: [UUID: String] = [:]
    var assignmentPreview: SkillAssignmentPlan?
    private(set) var isAssignmentBusy = false
    private(set) var assignmentError: String?
    private var chosenMemberID: UUID?
    private var groupsByEntry: [UUID: [SkillLibraryItem]] = [:]
    private var entriesByName: [String: [SkillLibraryItem]] = [:]
    private var revealEntryID: UUID?
    private var hasOpenedLibrary = false
    private(set) var placementEntryID: UUID?
    private(set) var placementRequestID: UUID?
    var importPresentation: SkillImportPresentation?
    private(set) var items: [SkillLibraryItem] = []
    private(set) var visibleItems: [SkillLibraryItem] = []
    private(set) var loadState: SkillWorkspaceLoadState = .ready
    private(set) var contentRefreshID = UUID()
    private(set) var agentNames: [String] = []
    private(set) var sources: [String] = []
    private(set) var filterCounts: [SkillWorkspaceFilter: Int] = [:]
    private(set) var targets: [SkillAssignmentTarget] = []
    private(set) var placementTargets: [SkillAssignmentTarget] = []
    private(set) var scanRoots: [SkillLibraryRoot] = []
    private(set) var observations: [UUID: [SkillAssignmentObservation]] = [:]

    var currentAgent: String? {
        if case .agent(let name) = navigation { name } else { nil }
    }

    var currentTargetIDs: Set<String> {
        guard let currentAgent else { return [] }
        return Set(targets.filter { $0.agentIDs.map(SkillAgentProfile.displayName).contains(currentAgent) }.map(\.id))
    }

    var selectedItem: SkillLibraryItem? {
        guard let selectedRow else { return nil }
        return members(of: selectedRow).first { $0.id == chosenMemberID } ?? selectedRow
    }

    var selectedRow: SkillLibraryItem? {
        guard selectedIDs.count == 1, let selectedID = selectedIDs.first else { return nil }
        return visibleItems.first { $0.id == selectedID }
    }

    func members(of item: SkillLibraryItem) -> [SkillLibraryItem] {
        groupsByEntry[item.id] ?? [item]
    }

    func inspectMember(_ id: UUID) {
        chosenMemberID = id
    }

    func otherVariants(of item: SkillLibraryItem) -> [SkillLibraryItem] {
        let included = Set(members(of: item).map(\.id))
        return representatives(of: entriesByName[item.name, default: []].filter { !included.contains($0.id) })
    }

    /// 接受完整值快照，在 UI body 外集中重建导航计数和可见列表。
    func applySnapshot(
        _ items: [SkillLibraryItem], state: SkillWorkspaceLoadState = .ready,
        targets: [SkillAssignmentTarget]? = nil, observations: [SkillAssignmentObservation]? = nil,
        roots: [SkillLibraryRoot]? = nil
    ) {
        self.items = items
        rebuildGroups()
        loadState = state
        if state != .loading { contentRefreshID = UUID() }
        if let targets { self.targets = targets }
        if let observations { self.observations = Dictionary(grouping: observations, by: \.assignment.entryID) }
        if let roots { scanRoots = roots }
        placementTargets = Self.physicalTargets(
            self.targets + self.observations.values.flatMap { $0.map(\.assignment.target) },
            roots: scanRoots
        )
        agentNames = Set(items.flatMap { $0.locations.flatMap(\.agentNames) }
                         + self.targets.flatMap { $0.agentIDs.map(SkillAgentProfile.displayName) }).sorted()
        sources = Set(items.compactMap(\.source)).union(items.flatMap(\.externalLibraries)).sorted()
        filterCounts = Dictionary(uniqueKeysWithValues: SkillWorkspaceFilter.allCases.map { filter in
            (filter, representatives(of: items.filter { matches($0, filter: filter) }).count)
        })
        rebuildVisibleItems()
        // 第一次有目录时直接展示第一项；手动清空、多选和从仓库跳转都有自己的选择语义。
        if !hasOpenedLibrary, let first = visibleItems.first {
            hasOpenedLibrary = true
            if selectedIDs.isEmpty, revealEntryID == nil, navigation == .library(.all) {
                selectedIDs = [first.id]
            }
        }
        if let revealEntryID, let item = items.first(where: { $0.id == revealEntryID }) {
            if let currentAgent { agentCoverage = coverage(of: item, for: currentAgent) }
            if let row = visibleItems.first(where: { members(of: $0).contains(where: { $0.id == revealEntryID }) }) {
                selectedIDs = [row.id]
                inspectMember(revealEntryID)
                self.revealEntryID = nil
            }
        }
    }

    func showPlacement(entryID: UUID, agent: String? = nil) {
        guard batch == nil else { return }
        navigation = agent.map(SkillWorkspaceNavigation.agent) ?? .library(.all)
        if let agent {
            agentCoverage = items.first { $0.id == entryID }.map { coverage(of: $0, for: agent) } ?? .available
        }
        searchText = ""
        ownershipFilter = nil
        sourceFilter = nil
        chosenTab = nil
        placementEntryID = entryID
        placementRequestID = UUID()
        revealEntryID = entryID
        if let row = visibleItems.first(where: { members(of: $0).contains(where: { $0.id == entryID }) }) {
            selectedIDs = [row.id]
            inspectMember(entryID)
        } else {
            selectedIDs = []
        }
        refreshLibrary()
    }

    func placement(of item: SkillLibraryItem, at target: SkillAssignmentTarget) -> SkillPlacementState {
        if let observation = observations[item.id, default: []].first(where: { $0.assignment.target.id == target.id }) {
            switch observation.state {
            case .linked: return .linked
            case .copied: return .copied
            case .paused: return .paused
            case .missing: return .missing
            case .conflict: return .conflict
            }
        }
        let locations = members(of: item).flatMap(\.locations).filter {
            Self.directory(of: $0) == target.id
        }
        if item.otherTargets[target.id] == .conflicting || locations.contains(where: { $0.state == .stale }) {
            return .conflict
        }
        if item.otherTargets[target.id] == .matching || locations.contains(where: { $0.state == .present }) {
            return .external
        }
        if locations.contains(where: { $0.state == .missing }) { return .missing }
        if targets.contains(where: { $0.id == target.id }),
           item.managementKind == .managed || item.locations.contains(where: { $0.state == .present }) {
            return .available
        }
        return .unavailable
    }

    func coverage(of item: SkillLibraryItem, for agent: String) -> SkillAgentCoverage {
        let placements = placementTargets.filter {
            $0.agentIDs.contains { SkillAgentProfile.displayName(for: $0) == agent }
        }.map { placement(of: item, at: $0) }
        let locations = members(of: item).flatMap(\.locations).filter { $0.agentNames.contains(agent) }
        let unregistered = locations.filter { location in
            !placementTargets.contains { $0.id == Self.directory(of: location) }
        }
        if placements.contains(.conflict) || placements.contains(.missing) || unregistered.contains(where: { $0.state != .present }) {
            return .attention
        }
        if placements.contains(where: { $0 == .linked || $0 == .copied || $0 == .external })
            || unregistered.contains(where: { $0.state == .present }) { return .covered }
        if placements.contains(.available) || placements.contains(.paused) { return .available }
        return .unavailable
    }

    /// 单项和结果卡使用同一个预览。准备阶段只读，确认仍由事务协调器核验现场。
    func prepareAssignment(
        itemID: UUID, action: SkillAssignmentAction, targetID: String? = nil,
        assignmentID: UUID? = nil, mode: SkillAssignmentMode? = nil
    ) async {
        guard let service = libraryEnvironment?.assignments, !isAssignmentBusy, assignmentPreview == nil else { return }
        isAssignmentBusy = true
        assignmentError = nil
        defer { isAssignmentBusy = false }
        do {
            assignmentPreview = try await service.prepare(
                entryID: itemID, action: action, targetID: targetID, assignmentID: assignmentID, mode: mode
            )
        } catch {
            assignmentError = error.localizedDescription
        }
    }

    func executeAssignment(_ plan: SkillAssignmentPlan) async {
        guard let service = libraryEnvironment?.assignments, !isAssignmentBusy,
              assignmentPreview?.id == plan.id else { return }
        isAssignmentBusy = true
        defer { isAssignmentBusy = false }
        let outcome = await service.execute(plan)
        placementResult = SkillWorkspacePlacementResult(plan: plan, outcome: outcome)
        if let current = try? await service.observations(entryID: plan.entry.id) {
            observations[plan.entry.id] = current
            rebuildVisibleItems()
        }
        assignmentPreview = nil
        refreshLibrary()
    }

    /// 不清空上次成功结果，权限失败或离线仍保留可见的诊断上下文。
    func setLoadState(_ state: SkillWorkspaceLoadState) {
        loadState = state
    }

    /// 默认模型与 Preview 不读取本机路径；仅真实 Scene 的显示生命周期调用此入口。
    func startLibrary() {
        do {
            try environment().start()
        } catch {
            setLoadState(.failed(error.localizedDescription))
        }
    }

    /// Repo、工作台和公共调用共享同一个事务队列，使用服务不自动开启监听。
    func environment() throws -> SkillLibraryEnvironment {
        if let libraryEnvironment { return libraryEnvironment }
        let environment = try SkillLibraryEnvironment(viewModel: self)
        libraryEnvironment = environment
        return environment
    }

    func stopLibrary() { libraryEnvironment?.stop() }
    func refreshLibrary() { libraryEnvironment?.refresh() }

    static func directory(of location: SkillLibraryLocationSummary) -> String {
        URL(fileURLWithPath: location.physicalEntry ?? location.path).deletingLastPathComponent().path
    }

    /// 扫描根给出只读位置，已登记目标提供可写资格。两种来源都按已解析父目录合并。
    private static func physicalTargets(
        _ writable: [SkillAssignmentTarget], roots: [SkillLibraryRoot]
    ) -> [SkillAssignmentTarget] {
        let discovered = roots.filter { !$0.agentIDs.isEmpty && $0.scope != .managed && $0.resolvedPath != nil }.map {
            SkillAssignmentTarget(
                configuredPaths: [$0.configuredPath], resolvedParent: $0.resolvedPath ?? $0.configuredPath, agentIDs: $0.agentIDs
            )
        }
        return Dictionary(grouping: writable + discovered, by: \.id).map { path, aliases in
            SkillAssignmentTarget(
                configuredPaths: Set(aliases.flatMap(\.configuredPaths)).sorted(), resolvedParent: path,
                agentIDs: Set(aliases.flatMap(\.agentIDs)).sorted()
            )
        }.sorted { ($0.names, $0.id) < ($1.names, $1.id) }
    }

    /// 聚合是展示索引。导入、更新和卸载依然接收用户选中的真实条目 UUID。
    private struct ContentKey: Hashable {
        let name: String
        let digest: String
    }

    private func rebuildGroups() {
        entriesByName = Dictionary(grouping: items, by: \.name)
        let verified = items.compactMap { item in
            item.verifiedContentDigest.map { (ContentKey(name: item.name, digest: $0), item) }
        }
        groupsByEntry = [:]
        for group in Dictionary(grouping: verified, by: \.0).values where group.count > 1 {
            let members = group.map(\.1).sorted { first, second in
                if first.managementKind != second.managementKind { return first.managementKind == .managed }
                return (first.locations.first?.path ?? "", first.id.uuidString)
                    < (second.locations.first?.path ?? "", second.id.uuidString)
            }
            for member in members { groupsByEntry[member.id] = members }
        }
    }

    private func representatives(of candidates: [SkillLibraryItem]) -> [SkillLibraryItem] {
        let available = Set(candidates.map(\.id))
        var seen: Set<UUID> = []
        return candidates.compactMap { item in
            let representative = members(of: item).first { available.contains($0.id) } ?? item
            return seen.insert(representative.id).inserted ? representative : nil
        }
    }

    /// 筛选变化后收敛选择，后续批量操作不会误处理已离开屏幕的隐藏目标。
    private func rebuildVisibleItems() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = items.filter { item in
            let matchesNavigation: Bool
            switch navigation ?? .library(.all) {
            case .library(let filter):
                matchesNavigation = matches(item, filter: filter)
            case .agent(let name):
                matchesNavigation = coverage(of: item, for: name) == agentCoverage
            case .source(let source):
                matchesNavigation = item.source == source || item.externalLibraries.contains(source)
            }
            let searchable = ([item.name, item.summary, item.source ?? ""] + item.externalLibraries).joined(separator: "\n")
            return matchesNavigation
                && (ownershipFilter == nil || item.managementKind == ownershipFilter)
                && (sourceFilter == nil || item.source == sourceFilter || item.externalLibraries.contains(sourceFilter ?? ""))
                && (query.isEmpty || searchable.range(
                of: query, options: [.caseInsensitive, .diacriticInsensitive]
            ) != nil)
        }
        visibleItems = representatives(of: candidates).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let eligible = Set(candidates.map(\.id))
        let oldSelection = selectedIDs.intersection(eligible)
        guard !oldSelection.isEmpty else { selectedIDs = []; return }
        selectedIDs = Set(visibleItems.filter { row in
            members(of: row).contains { oldSelection.contains($0.id) }
        }.map(\.id))
    }

    private func matches(_ item: SkillLibraryItem, filter: SkillWorkspaceFilter) -> Bool {
        switch filter {
        case .all: true
        case .managed: item.managementKind == .managed
        case .external: item.managementKind == .external
        case .updates: item.hasUpdate
        case .attention:
            item.diagnostic != nil || item.otherTargets.values.contains(.conflicting) || observations[item.id, default: []].contains {
                $0.state == .conflict || $0.state == .missing
            }
        }
    }
}
