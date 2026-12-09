//
//  RepoSkillSession.swift
//  Starcat
//
//  多目录安装会话：队列以 Skill 与目录的组合计数，安装状态以真实文件校验为准。
//

import AppKit
import Foundation
import Observation

/// 来源、目录与选择在批次开始时冻结，取消或切账号后不再发布后续目录。
@MainActor
@Observable
final class RepoSkillSession {
    enum Phase { case ready, running, finished, cancelled }
    enum Status { case waiting, covered, blocked, copying, succeeded, failed, cancelled }
    enum Operation { case install, uninstall }

    /// 同一个 Skill 的各目录独立完成、失败或重试，避免一处成功掩盖另一处失败。
    @Observable
    final class Item: Identifiable {
        let skill: RepoSkill
        let destination: RepoSkillDestination
        let operation: Operation
        var status: Status = .waiting
        var progress = 0.0
        var error: String?
        let id: String

        init(skill: RepoSkill, destination: RepoSkillDestination, operation: Operation = .install) {
            self.skill = skill
            self.destination = destination
            self.operation = operation
            self.id = skill.id + "|" + destination.id
        }
    }

    /// 分组只在队列成员改变时建立，单项下载进度由 Item 自己发布。
    struct ItemGroup: Identifiable {
        let skill: RepoSkill
        let items: [Item]
        var id: String { skill.id }
    }

    struct DestinationCheck {
        var installed: Set<String> = []
        var removable: Set<String> = []
        var assignments: [String: SkillAssignment] = [:]
        var conflicts: Set<String> = []
        var errors: [String: String] = [:]
        var error: String? { errors.values.first }
    }

    let repo: Repo
    @ObservationIgnored let readingCache = RepoSkillReadingCache()
    private let store: RepoSkillStore
    private let installer: RepoSkillInstaller
    private let exporter: RepoSkillExporter
    @ObservationIgnored private let libraryProvider: (() throws -> SkillLibraryEnvironment)?
    private let accountRevision: UInt64
    @ObservationIgnored private let defaults: UserDefaults
    private(set) var destinations: [RepoSkillDestination]
    private(set) var agentTargets: [RepoSkillAgentTarget] = []
    private(set) var selectedDestinationIDs: Set<String> = []
    private(set) var checks: [String: DestinationCheck] = [:]
    private(set) var scan: RepoSkillScan?
    private(set) var error: String?
    private(set) var exportingID: String?
    private(set) var exportProgress = 0.0
    var exportError: String?
    var exportNotice: String?
    var exportFileURL: URL?
    private(set) var isLoading = false
    private(set) var isCheckingDestination = false
    private(set) var selectedIDs: Set<String> = []
    private(set) var phase = Phase.ready
    private(set) var queue: [Item] = []
    private(set) var replacements: Set<String> = []
    private(set) var skipped: Set<String> = []
    private(set) var installedIDs: Set<String> = []
    private(set) var selectedDestinations: [RepoSkillDestination] = []
    private(set) var pendingSkills: [RepoSkill] = []
    private(set) var plannedItems: [Item] = []
    private(set) var conflicts: [Item] = []
    private var ambiguousItems: Set<String> = []
    var hasDuplicateNames: Bool { !ambiguousItems.isEmpty }
    private(set) var reviewItems: [Item] = []
    var plannedGroups: [ItemGroup] { Self.group(plannedItems) }
    private(set) var reviewGroups: [ItemGroup] = []
    private(set) var resultItems: [Item] = []
    private(set) var resultGroups: [ItemGroup] = []
    private(set) var coverageCounts: [String: Int] = [:]
    private(set) var libraryEntries: [String: UUID] = [:]
    private(set) var librariesBySkill: [String: [String]] = [:]
    @ObservationIgnored private var externalCopies: [String: [SkillRepositoryLocalCopy]] = [:]
    var installMode: SkillAssignmentMode = .link
    private(set) var activeSkillIDs: Set<String> = []
    private(set) var previewSkillID: String?
    /// 列表只随目录覆盖或扫描成员变化更新，下载进度不使搜索结果失效。
    private(set) var listRevision: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var exportPanel: NSSavePanel?
    @ObservationIgnored private var destinationRevision: UInt64 = 0
    @ObservationIgnored private var scopedURLs: [String: URL] = [:]
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var hasAppliedSingleSkillDefault = false
    @ObservationIgnored private var directoriesPrepared: Bool
    private var isManualScan = false

    private static let selectedKey = "skills.install.destinations.selected"
    private static let bookmarksKey = "skills.install.destinations.bookmarks"

    /// 测试可注入临时目录与独立 defaults，绝不写入使用者的真实工具目录或偏好。
    init(repo: Repo, store: RepoSkillStore, destinations: [RepoSkillDestination]? = nil,
         defaults: UserDefaults = .standard, libraryProvider: (() throws -> SkillLibraryEnvironment)? = nil) {
        self.repo = repo
        self.store = store
        self.accountRevision = store.accountRevision
        self.installer = RepoSkillInstaller(downloader: store.downloader(for: repo))
        self.exporter = RepoSkillExporter(downloader: store.downloader(for: repo))
        self.libraryProvider = libraryProvider
        self.defaults = defaults
        self.destinations = destinations ?? []
        self.directoriesPrepared = destinations != nil
        self.agentTargets = (destinations ?? []).compactMap { destination in
            destination.preset.map { RepoSkillAgentTarget(preset: $0, destinationID: destination.id, applicationPath: nil) }
        }
        restoreSelection()
        rebuildCoverage()
    }

    var skills: [RepoSkill] { scan?.skills ?? [] }
    /// 顶栏仅为手动重新检测显示计数；首次自动加载不挤占阅读区或标题空间。
    var scanProgressText: String? {
        guard isLoading, isManualScan, let scan else { return nil }
        let checked = scan.manifestChecked ?? scan.skills.count
        let total = scan.manifestTotal ?? max(scan.skills.count, checked)
        return String(format: String.l10n("repo.skills.scan.progress"), checked, total)
    }
    var isExport: Bool {
        !DistributionChannel.current.isDirect
            || (!selectedDestinations.isEmpty && selectedDestinations.allSatisfy { $0.preset == nil })
    }
    var isInstalling: Bool { phase == .running }
    var isUninstalling: Bool { queue.first?.operation == .uninstall }
    var hasFailures: Bool { queue.contains { $0.status == .failed } }
    var supportsInstallMode: Bool { libraryProvider != nil && !isExport }
    var readyItems: [Item] {
        let blocked = Set(conflicts.map(\.id))
        return plannedItems.filter {
            !blocked.contains($0.id) && checks[$0.destination.id]?.errors[$0.skill.id] == nil
        }
    }
    var canStart: Bool {
        guard !isClosed, store.accountRevision == accountRevision, !store.isChangingAccount,
              !isInstalling, !isLoading, !isCheckingDestination, scan != nil else { return false }
        if isUninstalling { return queue.contains { $0.status == .failed || $0.status == .cancelled } }
        return !executableItems.isEmpty
            && selectedDestinations.allSatisfy { checks[$0.id] != nil }
    }
    private var executableItems: [Item] {
        let retryable = Set(queue.filter { $0.status == .failed || $0.status == .cancelled }.map(\.id))
        if (phase == .finished && hasFailures) || phase == .cancelled {
            return readyItems.filter { retryable.contains($0.id) }
        }
        return readyItems
    }
    var displayedQueue: [Item] { phase == .ready ? reviewItems : resultItems }
    var displayedGroups: [ItemGroup] { phase == .ready ? reviewGroups : resultGroups }
    var canReview: Bool { isInstalling || !displayedQueue.isEmpty || !activeSkillIDs.isEmpty }
    var hasUnwrittenResults: Bool { resultItems.contains { $0.status == .blocked } }

    func agentNames(at destinationID: String) -> String {
        agentTargets.filter { $0.destinationID == destinationID }.map {
            $0.preset == .agents ? String.l10n("repo.skills.target.agents") : $0.preset.agent.name
        }.joined(separator: " · ")
    }

    func coverage(of skillID: String) -> Int {
        coverageCounts[skillID, default: 0]
    }

    /// 单项默认选中；集合保持按需选择，重新扫描会清除不再存在的 Skill。
    func load(force: Bool = false) async {
        guard !isClosed, store.accountRevision == accountRevision, !isInstalling, !isLoading else { return }
        isManualScan = force
        isLoading = true
        let loading = Task { [weak self] in
            guard let self else { return }
            await self.loadScan(force: force)
        }
        scanTask = loading
        await withTaskCancellationHandler {
            await loading.value
        } onCancel: {
            loading.cancel()
        }
        scanTask = nil
        isLoading = false
        isManualScan = false
    }

    /// 会话持有扫描任务，手动刷新产生的非结构化入口也能在关窗时取消订阅。
    private func loadScan(force: Bool) async {
        error = nil
        if force { hasAppliedSingleSkillDefault = false }
        do {
            await prepareDirectories()
            try Task.checkCancellation()
            guard !isClosed else { return }
            let result = try await store.detect(repo, force: force) { [weak self] partial in
                // 首个有效 Skill 到达即进入窗口；集合未查完前不自动默认勾选。
                self?.applyScan(partial, isPartial: true)
            }
            try Task.checkCancellation()
            guard !isClosed else { return }
            applyScan(result, isPartial: false)
            await checkDestinations()
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    /// 预览与安装固定同一提交，账号切换后拒绝迟到的读取结果。
    func preview(file: RepoSkillFile, skill: RepoSkill) async throws -> RepoFilePreview {
        guard !isClosed, store.accountRevision == accountRevision, !store.isChangingAccount else { throw CancellationError() }
        let value = try await store.downloader(for: repo).preview(
            owner: repo.owner, repo: repo.name, sha: file.sha,
            relativePath: skill.directory + file.path, hintedSize: file.size
        )
        try Task.checkCancellation()
        guard !isClosed, store.accountRevision == accountRevision, !store.isChangingAccount else { throw CancellationError() }
        return value
    }

    /// 保存面板只授权当前文件；关窗或切号会取消下载，发布前再次核对会话。
    func save(file: RepoSkillFile, skill: RepoSkill) {
        save(skill: skill, file: file)
    }

    /// 目录下载与安装分离，只导出当前 Skill 的文件树，不写安装记录。
    func save(skill: RepoSkill) {
        save(skill: skill, file: nil)
    }

    private func save(skill: RepoSkill, file: RepoSkillFile?) {
        guard exportingID == nil, !isClosed, !store.isChangingAccount,
              store.accountRevision == accountRevision else { return }
        let exportID = "\(skill.id)|\(file?.path ?? "/")"
        exportingID = exportID
        exportProgress = 0
        exportError = nil
        exportNotice = nil
        exportFileURL = nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file?.name ?? "\(skill.name).zip"
        panel.canCreateDirectories = true
        exportPanel = panel
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { self.exportingID = nil; self.exportTask = nil; self.exportPanel = nil }
            guard !Task.isCancelled, !self.isClosed else { return }
            let response = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0) }
            }
            guard response == .OK, let destination = panel.url, !Task.isCancelled else { return }
            let scoped = destination.startAccessingSecurityScopedResource()
            defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
            do {
                // 进度回调可能晚于导出任务；外层也必须弱引用，不能让回调延长会话寿命。
                let onProgress: @Sendable (Double) -> Void = { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.exportingID == exportID else { return }
                        self.exportProgress = progress
                    }
                }
                let artifact: URL
                if let file {
                    artifact = try await self.exporter.export(file: file, skill: skill, repo: self.repo, onProgress: onProgress)
                } else {
                    artifact = try await self.exporter.export(skill: skill, repo: self.repo, onProgress: onProgress)
                }
                defer { try? FileManager.default.removeItem(at: artifact) }
                try Task.checkCancellation()
                guard !self.isClosed, self.store.accountRevision == self.accountRevision,
                      !self.store.isChangingAccount else { throw CancellationError() }
                try await self.exporter.save(artifact, to: destination)
                let toast = ReleaseAssetDownloadToastSupport.successMessage(forFileURL: destination)
                self.exportFileURL = toast.fileURL
                self.exportNotice = toast.message
            } catch {
                if !Task.isCancelled, !(error is CancellationError) {
                    self.exportError = String.l10n("repo.files.downloadFailed")
                }
            }
        }
    }

    func refreshDestination() async {
        guard !isClosed, !isInstalling, directoriesPrepared, !isLoading else { return }
        await checkDestinations()
    }

    func toggleDestination(_ id: String) {
        guard !isInstalling, directoriesPrepared else { return }
        if selectedDestinationIDs.contains(id) { selectedDestinationIDs.remove(id) } else { selectedDestinationIDs.insert(id) }
        destinationsChanged()
    }

    func selectAllDestinations(_ selected: Bool) {
        guard !isInstalling, directoriesPrepared else { return }
        selectedDestinationIDs = selected ? Set(destinations.map(\.id)) : []
        destinationsChanged()
    }

    /// 阅读对象为尚未勾选 Skill 的预检提供默认值。
    func focusSkill(_ id: String?) {
        guard previewSkillID != id else { return }
        previewSkillID = id
        rebuildPlan()
    }

    func isInstalled(at destinationID: String) -> Bool {
        !activeSkillIDs.isEmpty && activeSkillIDs.isSubset(of: checks[destinationID]?.installed ?? [])
    }

    func canUninstall(at destinationID: String) -> Bool {
        !isClosed && store.accountRevision == accountRevision && !store.isChangingAccount
            && directoriesPrepared && !isInstalling && !isLoading && !isCheckingDestination
            && !(checks[destinationID]?.removable.isDisjoint(with: activeSkillIDs) ?? true)
    }

    /// 菜单只解除此目录的自有入口。保留勾选范围，回读才能反映部分卸载后的覆盖数。
    func uninstallAgent(_ destinationID: String) {
        guard canUninstall(at: destinationID),
              let destination = destinations.first(where: { $0.id == destinationID }) else { return }
        let owned = checks[destinationID]?.removable ?? []
        let selected = activeSkillIDs.intersection(owned)
        resetPlan()
        run(skills.filter { selected.contains($0.id) }.map {
            Item(skill: $0, destination: destination, operation: .uninstall)
        })
    }

    func canReplace(_ item: Item) -> Bool {
        !ambiguousItems.contains(item.id) && (libraryProvider == nil || item.destination.preset == nil)
    }

    /// 打开安装预检时，列表没有勾选则采用当前阅读项，之后的确认只作用于已显示行。
    func selectPreviewIfNeeded() {
        guard selectedIDs.isEmpty, !isInstalling, let previewSkillID else { return }
        selectedIDs = [previewSkillID]
        resetPlan()
    }

    /// 未自动检测到的工具允许显式加入，菜单选择只添加批量目标，不提前创建或写入工具目录。
    func addAgent(_ preset: RepoSkillTargetPreset) async {
        guard DistributionChannel.current.isDirect, !isInstalling, directoriesPrepared,
              !agentTargets.contains(where: { $0.preset == preset }) else { return }
        let destination = await Self.resolveDirectory(preset.defaultURL, preset: preset)
        guard !isClosed, !isInstalling, store.accountRevision == accountRevision else { return }
        if !destinations.contains(where: { $0.id == destination.id }) { destinations.append(destination) }
        agentTargets.append(RepoSkillAgentTarget(preset: preset, destinationID: destination.id, applicationPath: nil))
        selectedDestinationIDs.insert(destination.id)
        destinationsChanged()
    }

    /// 系统选择器是沙盒目录授权的唯一入口；书签保留原始 URL，不用解析后的 URL 替代授权。
    func chooseDirectory() {
        guard !isInstalling, directoriesPrepared else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            Task { @MainActor in await self?.addDirectory(url) }
        }
    }

    /// 同一目录再次加入只勾选已有条目，不生成重复安装任务。
    func addDirectory(_ url: URL) async {
        guard !isInstalling, directoriesPrepared else { return }
        let destination = await Self.resolveDirectory(url)
        guard !isClosed, !isInstalling, store.accountRevision == accountRevision else { return }
        if !destinations.contains(where: { $0.id == destination.id }) {
            destinations.append(destination)
            if url.startAccessingSecurityScopedResource() { scopedURLs[destination.id] = url }
            persistDirectories()
        }
        selectedDestinationIDs.insert(destination.id)
        destinationsChanged()
    }

    func removeDirectory(_ id: String) {
        guard !isInstalling, destinations.contains(where: { $0.id == id && $0.preset == nil }) else { return }
        destinations.removeAll { $0.id == id }
        selectedDestinationIDs.remove(id)
        scopedURLs.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
        persistDirectories()
        destinationsChanged()
    }

    func toggleSelection(_ id: String) {
        guard !isInstalling else { return }
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
        resetPlan()
    }

    func selectAll(_ selected: Bool) {
        guard !isInstalling else { return }
        selectedIDs = selected ? Set(skills.filter { $0.installationIssue == nil }.map(\.id)) : []
        resetPlan()
    }

    /// 跳过与替换均只作用于当前「Skill × 目录」，不改变其它目录的决策。
    func resolveConflict(_ id: String, replacing: Bool) {
        guard !isInstalling else { return }
        if replacing {
            guard let item = conflicts.first(where: { $0.id == id }), canReplace(item) else { return }
            replacements.insert(id)
        } else { skipped.insert(id) }
        resetPlan()
    }

    /// 批次冻结目录；部分失败只重试失败组合，取消后继续只发布尚未完成的目录。
    func start() {
        guard canStart else { return }
        // 卸载的失败/取消重试沿用原操作；不能使用安装计划把刚删掉的文件重新装回去。
        if isUninstalling, phase == .cancelled || hasFailures {
            run(queue.filter { $0.status == .failed || $0.status == .cancelled })
            return
        }
        let items = executableItems
        guard !items.isEmpty else { return }
        run(items)
    }

    /// 安装与卸载共用冻结批次、账号屏障、取消和逐项结果；只有成功操作才改变磁盘覆盖状态。
    private func run(_ items: [Item]) {
        guard !items.isEmpty else { return }
        let isRetry = (phase == .finished && hasFailures) || phase == .cancelled
        let retryIDs = Set(items.map(\.id))
        if isRetry {
            let existing = Set(queue.map(\.id))
            for item in queue where retryIDs.contains(item.id) {
                item.status = .waiting
                item.progress = 0
                item.error = nil
            }
            queue += items.filter { !existing.contains($0.id) }
        } else {
            queue = items
            resultItems = items.first?.operation == .uninstall ? items : reviewItems
        }
        // 已覆盖和保留原文件的行跟随本批结果，不被下一轮目录核对替换。
        let executed = Dictionary(uniqueKeysWithValues: queue.map { ($0.id, $0) })
        let reviewed = Set(resultItems.map(\.id))
        resultItems = resultItems.map { executed[$0.id] ?? $0 } + queue.filter { !reviewed.contains($0.id) }
        resultGroups = Self.group(resultItems)
        let revision = destinationRevision
        let installationID = UUID()
        let mode = installMode
        phase = .running
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.store.finishInstallation(id: installationID) }
            let library = try? self.libraryProvider?()
            for item in items {
                if Task.isCancelled { break }
                self.update(item.id, status: .copying)
                let itemID = item.id
                do {
                    var status = Status.succeeded
                    switch item.operation {
                    case .install:
                        if self.libraryProvider != nil, item.destination.preset != nil {
                            guard let library else { throw SkillOperationError.recovery }
                            let result = try await library.repositoryDeployment.install(
                                .init(repo: self.repo, skill: item.skill), destination: item.destination,
                                mode: mode, installer: self.installer, localCopies: self.externalCopies[item.skill.id] ?? []
                            )
                            guard result.result.isSuccess else {
                                if result.result.status == .cancelled { throw CancellationError() }
                                throw result.result.status == .conflict ? SkillOperationError.ownership : SkillOperationError.recovery
                            }
                            if result.result.status == .alreadySatisfied { status = .covered }
                            if let entryID = result.entryID {
                                self.libraryEntries[item.skill.id] = entryID
                                self.librariesBySkill[item.skill.id] = Array(Set(
                                    self.librariesBySkill[item.skill.id, default: []] + ["Starcat"]
                                )).sorted()
                            }
                        } else {
                            try await self.installer.install(
                                item.skill, repo: self.repo, destination: item.destination,
                                replacing: self.replacements.contains(item.id),
                                onProgress: { [weak self] progress in
                                    Task { @MainActor in
                                        guard let self, self.isInstalling, self.destinationRevision == revision,
                                              let index = self.queue.firstIndex(where: { $0.id == itemID }),
                                              self.queue[index].status == .copying else { return }
                                        self.queue[index].progress = progress
                                    }
                                }
                            )
                            self.checks[item.destination.id, default: DestinationCheck()].removable.insert(item.skill.id)
                        }
                        self.checks[item.destination.id, default: DestinationCheck()].installed.insert(item.skill.id)
                    case .uninstall:
                        if let assignment = self.checks[item.destination.id]?.assignments[item.skill.id], let library {
                            let result = try await library.repositoryDeployment.uninstall(assignment)
                            guard result.isSuccess else { throw RepoSkillError.conflict }
                        } else {
                            try await self.installer.uninstall(item.skill, destination: item.destination)
                        }
                        self.checks[item.destination.id]?.installed.remove(item.skill.id)
                        self.checks[item.destination.id]?.removable.remove(item.skill.id)
                        self.checks[item.destination.id]?.assignments.removeValue(forKey: item.skill.id)
                    }
                    // 同卷发布已完成就保留成功事实，不让稍后到达的取消信号把它改成失败。
                    self.checks[item.destination.id]?.conflicts.remove(item.skill.id)
                    self.replacements.remove(item.id)
                    self.update(item.id, status: status)
                    self.rebuildCoverage()
                } catch {
                    if item.operation == .install, case RepoSkillError.conflict = error {
                        self.checks[item.destination.id, default: DestinationCheck()].conflicts.insert(item.skill.id)
                    }
                    self.update(item.id, status: Task.isCancelled ? .cancelled : .failed, error: error.localizedDescription)
                }
            }
            for index in self.queue.indices where self.queue[index].status == .waiting {
                self.queue[index].status = .cancelled
            }
            if !self.isClosed {
                // 取消只停止后续写入，已完成目录仍需回读覆盖与可卸载回执。
                if Task.isCancelled {
                    let readback = Task { await self.checkDestinations() }
                    await readback.value
                } else {
                    await self.checkDestinations()
                }
            }
            library?.refresh()
            self.phase = Task.isCancelled ? .cancelled : .finished
            self.rebuildCoverage()
            self.rebuildPlan()
            self.task = nil
            if self.isClosed { self.stopAccessingDirectories() }
        }
        if let task { store.trackInstallation(task, id: installationID) }
    }

    func cancel() { task?.cancel() }

    /// 等待安装清理 staging 后才释放目录授权，避免取消过程中丢失写入权限。
    func close() {
        isClosed = true
        destinationRevision &+= 1
        scanTask?.cancel()
        exportTask?.cancel()
        exportPanel?.cancel(nil)
        cancel()
        if !isInstalling { stopAccessingDirectories() }
    }

    private func update(_ id: String, status: Status, error: String? = nil) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].status = status
        queue[index].error = error
        if status == .succeeded { queue[index].progress = 1 }
    }

    private func destinationsChanged() {
        defaults.set(Array(selectedDestinationIDs).sorted(), forKey: Self.selectedKey)
        replacements = []
        skipped = []
        rebuildCoverage()
        resetPlan()
        // 同步置为 checking，避免下一次 Task 开始前按钮短暂可用。
        destinationRevision &+= 1
        isCheckingDestination = true
        Task { await checkDestinations() }
    }

    /// 目录或扫描改变后重新核对，修订号防止旧异步检查覆盖新目录状态。
    private func checkDestinations() async {
        guard !isClosed else { return }
        destinationRevision &+= 1
        let revision = destinationRevision
        isCheckingDestination = true
        defer { if revision == destinationRevision { isCheckingDestination = false } }
        let library = try? libraryProvider?()
        let snapshot = try? await library?.store.snapshot()
        let deployment = library?.repositoryDeployment
        var matchingEntries: [String: UUID] = [:]
        if let snapshot, let deployment {
            matchingEntries = await deployment.entries(for: repo, skills: skills, snapshot: snapshot, installer: installer)
        }
        let assignmentsByPath = Dictionary(uniqueKeysWithValues: (snapshot?.assignments ?? []).map { ($0.targetPath, $0) })
        var matchingLibraries = matchingEntries.mapValues { _ in ["Starcat"] }
        if let deployment {
            let copies = await deployment.externalCopies(for: skills, installer: installer)
            guard revision == destinationRevision, !isClosed else { return }
            externalCopies = copies
            for (skillID, options) in copies {
                matchingLibraries[skillID, default: []] += Set(options.map(\.library)).sorted()
            }
        }
        libraryEntries = matchingEntries
        librariesBySkill = matchingLibraries
        for destination in destinations {
            var check = DestinationCheck()
            for skill in skills where skill.installationIssue == nil {
                do {
                    let path = URL(fileURLWithPath: destination.id).appendingPathComponent(skill.name).path
                    let existing: RepoSkillInstaller.Existing
                    if let deployment, destination.preset != nil {
                        let candidate = assignmentsByPath[path].flatMap {
                            $0.entryID == matchingEntries[skill.id] ? $0 : nil
                        }
                        let placement = try await deployment.check(
                            skill, destination: destination, installer: installer, assignment: candidate
                        )
                        existing = placement.state
                        if let owned = placement.owned {
                            check.removable.insert(skill.id)
                            check.assignments[skill.id] = owned
                        }
                    } else {
                        existing = try await installer.existing(skill, destination: destination)
                    }
                    switch existing {
                    case .installed:
                        check.installed.insert(skill.id)
                        check.removable.insert(skill.id)
                    case .matched: check.installed.insert(skill.id)
                    case .conflict: check.conflicts.insert(skill.id)
                    case .missing: break
                    }
                } catch { check.errors[skill.id] = error.localizedDescription }
                guard revision == destinationRevision, !isClosed else { return }
            }
            checks[destination.id] = check
        }
        rebuildCoverage()
    }

    private func resetPlan() {
        queue = []
        resultItems = []
        resultGroups = []
        phase = .ready
        rebuildPlan()
    }

    /// 所有派生状态集中失效：行只做 O(1) 查询，不能在每行的 body 中重新遍历全量 Skill。
    /// 未选目录不算已安装；软链接别名通过预先解析的身份去重。
    private func rebuildCoverage() {
        var paths: Set<String> = []
        selectedDestinations = destinations.filter {
            selectedDestinationIDs.contains($0.id) && paths.insert($0.id).inserted
        }
        var counts: [String: Int] = [:]
        for destination in selectedDestinations {
            for id in checks[destination.id]?.installed ?? [] { counts[id, default: 0] += 1 }
        }
        coverageCounts = counts
        let required = selectedDestinations.count
        installedIDs = required == 0 ? [] : Set(skills.lazy.filter { counts[$0.id] == required }.map(\.id))
        listRevision &+= 1
        if isInstalling {
            // 批次成员已经冻结，单项完成只更新覆盖，不重新分配整个 Skill × 目录计划。
            pendingSkills = skills.filter { selectedIDs.contains($0.id) && !installedIDs.contains($0.id) }
        } else {
            rebuildPlan()
        }
    }

    /// 选择、目录或冲突变化才重建计划；进度回调不参与队列推导。
    private func rebuildPlan() {
        activeSkillIDs = selectedIDs.isEmpty ? Set([previewSkillID ?? skills.first?.id].compactMap { $0 }) : selectedIDs
        pendingSkills = skills.filter { selectedIDs.contains($0.id) && !installedIDs.contains($0.id) }
        reviewItems = skills.filter { selectedIDs.contains($0.id) }.flatMap { skill in
            selectedDestinations.map { destination in
                let item = Item(skill: skill, destination: destination)
                if checks[destination.id]?.installed.contains(skill.id) == true {
                    item.status = .covered
                } else if let issue = skill.installationIssue {
                    item.status = .blocked
                    item.error = issue
                } else if skipped.contains(item.id) {
                    item.status = .blocked
                }
                return item
            }
        }
        plannedItems = reviewItems.filter { $0.status == .waiting }
        // 两个所选来源争用同一入口时，用户可跳过其中一项。完全相同的树只写一次。
        let groups = Dictionary(grouping: plannedItems) { $0.destination.id + "\u{0}" + $0.skill.name }
        var equivalent = Set<String>()
        ambiguousItems = []
        for group in groups.values where group.count > 1 {
            let files = group[0].skill.files.sorted { $0.path < $1.path }
            if group.dropFirst().allSatisfy({ $0.skill.files.sorted { $0.path < $1.path } == files }) {
                equivalent.formUnion(group.dropFirst().map(\.id))
            } else {
                ambiguousItems.formUnion(group.map(\.id))
            }
        }
        plannedItems.removeAll { equivalent.contains($0.id) }
        reviewItems.removeAll { equivalent.contains($0.id) }
        conflicts = plannedItems.filter {
            ambiguousItems.contains($0.id)
                || (checks[$0.destination.id]?.conflicts.contains($0.skill.id) == true && !replacements.contains($0.id))
        }
        let conflictsByID = Set(conflicts.map(\.id))
        for item in plannedItems {
            if conflictsByID.contains(item.id) { item.status = .blocked }
            if let error = checks[item.destination.id]?.errors[item.skill.id] {
                item.error = error
                item.status = .blocked
            }
        }
        reviewGroups = Self.group(reviewItems)
    }

    private static func group(_ items: [Item]) -> [ItemGroup] {
        var grouped: [String: [Item]] = [:]
        var order: [RepoSkill] = []
        for item in items {
            if grouped[item.skill.id] == nil { order.append(item.skill) }
            grouped[item.skill.id, default: []].append(item)
        }
        return order.map { ItemGroup(skill: $0, items: grouped[$0.id, default: []]) }
    }

    /// 渐进结果只用于阅读和进度；最终结果才允许进入目录核对和安装准备。
    private func applyScan(_ value: RepoSkillScan, isPartial: Bool) {
        guard !isClosed, store.accountRevision == accountRevision, !store.isChangingAccount, !isInstalling else { return }
        scan = value
        selectedIDs.formIntersection(Set(skills.map(\.id)))
        if !isPartial, !hasAppliedSingleSkillDefault, skills.count == 1 {
            selectedIDs = [skills[0].id]
            hasAppliedSingleSkillDefault = true
        }
        rebuildCoverage()
        resetPlan()
    }

    private func restoreSelection() {
        let available = Set(destinations.map(\.id))
        if let stored = defaults.stringArray(forKey: Self.selectedKey) {
            selectedDestinationIDs = Set(stored).intersection(available)
        } else if let first = destinations.first {
            selectedDestinationIDs = [first.id]
        }
    }

    /// 书签和软链接解析可能等磁盘或挂载点，窗口先显示，后台准备好再发布轻量目录快照。
    private func prepareDirectories() async {
        guard !directoriesPrepared else { return }
        let setup = await Self.resolveDirectories(
            agents: DistributionChannel.current.isDirect ? await RepoSkillAgentCatalog.detect() : [],
            bookmarks: defaults.array(forKey: Self.bookmarksKey) as? [Data] ?? []
        )
        guard !isClosed, !Task.isCancelled, store.accountRevision == accountRevision else {
            for url in setup.scoped.values { url.stopAccessingSecurityScopedResource() }
            return
        }
        destinations = setup.destinations
        agentTargets = setup.agents
        scopedURLs = setup.scoped
        directoriesPrepared = true
        restoreSelection()
        rebuildCoverage()
    }

    @concurrent private nonisolated static func resolveDirectory(
        _ url: URL, preset: RepoSkillTargetPreset? = nil
    ) async -> RepoSkillDestination {
        RepoSkillDestination(preset: preset, url: url)
    }

    /// 授权 URL 和物理目录身份分别保存：前者维持沙盒授权，后者用于别名去重。
    @concurrent private nonisolated static func resolveDirectories(
        agents: [RepoSkillAgentTarget], bookmarks: [Data]
    ) async -> (destinations: [RepoSkillDestination], agents: [RepoSkillAgentTarget], scoped: [String: URL]) {
        var identities: Set<String> = []
        var destinations = agents.compactMap { target -> RepoSkillDestination? in
            let destination = RepoSkillDestination(preset: target.preset, url: target.preset.defaultURL)
            return identities.insert(destination.id).inserted ? destination : nil
        }
        var scoped: [String: URL] = [:]
        for data in bookmarks {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                    relativeTo: nil, bookmarkDataIsStale: &stale), !stale else { continue }
            let destination = RepoSkillDestination(preset: nil, url: url)
            guard !destinations.contains(where: { $0.id == destination.id }) else { continue }
            destinations.append(destination)
            if url.startAccessingSecurityScopedResource() { scoped[destination.id] = url }
        }
        return (destinations, agents, scoped)
    }

    private func persistDirectories() {
        do {
            let bookmarks = try destinations.filter { $0.preset == nil }.map {
                try $0.url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            }
            defaults.set(bookmarks, forKey: Self.bookmarksKey)
        } catch { self.error = error.localizedDescription }
    }

    private func stopAccessingDirectories() {
        for url in scopedURLs.values { url.stopAccessingSecurityScopedResource() }
        scopedURLs.removeAll()
    }
}
