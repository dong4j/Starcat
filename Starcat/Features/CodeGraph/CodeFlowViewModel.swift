//
//  CodeFlowViewModel.swift
//  Starcat
//
//  驱动分支加载、版本检查、固定 commit ZIP、页面生成和浏览器打开流程。
//

import Foundation
import Observation

@MainActor
@Observable
final class CodeFlowViewModel {
    enum State: Equatable {
        case idle
        case ready(pageURL: URL)
        case downloading
        case preparing
        case opening
        case succeeded
        case failed(message: String)
    }

    enum VersionStatus: Equatable {
        case unknown
        case checking
        case current
        case updateAvailable(generated: String, latest: String)
        case branchChanged(generated: String, selected: String)
        case unavailable(String)
    }

    enum RuntimeStepStatus: Equatable {
        case pending
        case running
        case succeeded
        case handedOff
        case failed
    }

    struct RuntimeStep: Identifiable, Equatable {
        let id: String
        let title: String
        var detail: String
        var status: RuntimeStepStatus
        var durationMilliseconds: Int?
    }

    private(set) var state: State = .idle
    private(set) var branches: [CodeFlowBranch] = []
    private(set) var isLoadingBranches = false
    private(set) var versionStatus: VersionStatus = .unknown
    private(set) var storedProject: CodeFlowStoredProject?
    private(set) var steps: [RuntimeStep] = CodeFlowViewModel.emptySteps()
    var selectedBranchName = "" {
        didSet { updateSelectionVersionStatus() }
    }

    /// repo 由 sheet item 驱动；macOS sheet 可能复用 `@State` ViewModel，
    /// 因此这里必须允许 `refreshRepo(repo:)` 在每次打开时重新校准当前仓库。
    private var repo: Repo
    private let runner: CodeFlowRunner
    private var task: Task<Void, Never>?

    var canGenerate: Bool {
        !selectedBranchName.isEmpty
            && branches.contains(where: { $0.name == selectedBranchName })
            && !isLoadingBranches
    }

    var repositoryAccess: RepositoryAccessService?

    init(repo: Repo, runner: CodeFlowRunner = CodeFlowRunner(), repositoryAccess: RepositoryAccessService? = nil) {
        self.repositoryAccess = repositoryAccess
        self.repo = repo
        self.runner = runner
        // 不在 init 跑缓存 IO：`@State` 只初始化一次，sheet host 被复用时这里仍是旧 repo。
        // Panel `.task` 会调用 `refreshRepo(repo:)`，用当前 sheet item 的 repo 重载状态。
    }

    /// 每次 Panel 显示时，用父级 sheet item 的 repo 重新校准 ViewModel。
    /// 这是防止 A 仓库打开后再点 B 仓库仍显示 A 数据的最后一道保险。
    func refreshRepo(repo: Repo) {
        task?.cancel()
        task = nil
        self.repo = repo
        storedProject = nil
        branches = []
        isLoadingBranches = false
        versionStatus = .unknown
        selectedBranchName = ""
        steps = Self.emptySteps()
        state = .idle
        restoreCachedState()
    }

    func prepare() async {
        guard branches.isEmpty, !isLoadingBranches else { return }
        isLoadingBranches = true
        defer { isLoadingBranches = false }
        do {
            let target = try await verifiedTarget()
            let loaded = try await runner.branches(repo: target)
            branches = sortBranches(loaded)
            if selectedBranchName.isEmpty {
                selectedBranchName = storedProject?.metadata.sourceRevision.branch
                    ?? repo.defaultBranch
                    ?? branches.first?.name
                    ?? ""
            }
            await checkSelectedBranchVersion()
        } catch {
            await repositoryAccess?.observeMissing(error, for: repo)
            versionStatus = .unavailable(
                String(format: String.l10n("codeFlow.runtime.branchLoadFailedFormat"), error.localizedDescription)
            )
        }
    }

    func selectBranch(_ name: String) {
        selectedBranchName = name
        Task { await checkSelectedBranchVersion() }
    }

    func start(maximumArchiveBytes: Int) {
        task?.cancel()
        if case .ready(let pageURL) = state {
            openExistingPage(pageURL)
            return
        }
        if case .succeeded = state, let pageURL = storedProject?.pageURL {
            openExistingPage(pageURL)
            return
        }
        generate(maximumArchiveBytes: maximumArchiveBytes)
    }

    func regenerate(maximumArchiveBytes: Int) {
        task?.cancel()
        generate(maximumArchiveBytes: maximumArchiveBytes)
    }

    func cancel() {
        task?.cancel()
        task = nil
        restoreCachedState()
    }

    private func generate(maximumArchiveBytes: Int, opensBrowser: Bool = true) {
        guard !selectedBranchName.isEmpty else {
            state = .failed(message: CodeFlowError.branchMissing.localizedDescription)
            return
        }

        let previousCount = storedProject?.metadata.generation.generationCount ?? 0
        steps = Self.emptySteps()
        task = Task {
            let startedAt = Date()
            do {
                // Keep the prior visualization available while GitHub and the archive are checked.
                let repo = try await verifiedTarget()
                let branch = try await runStep(
                    id: "resolveRevision",
                    runningDetail: String(format: String.l10n("codeFlow.runtime.resolveRevisionFormat"), selectedBranchName)
                ) {
                    try await runner.resolveBranch(repo: repo, name: selectedBranchName)
                } successDetail: { "\($0.name) · \($0.shortSHA)" }

                try Task.checkCancellation()
                state = .downloading
                let archive = try await runStep(
                    id: "download",
                    runningDetail: String.l10n("codeFlow.runtime.downloadingZip")
                ) {
                    try await runner.archiveIfNeeded(
                        repo: repo,
                        commitSHA: branch.commitSHA,
                        maximumBytes: maximumArchiveBytes
                    )
                } successDetail: { archive in
                    let bytes = Self.byteText(archive.bytes)
                    if archive.wasDownloaded {
                        return String(format: String.l10n("codeFlow.runtime.downloadedZipFormat"), bytes)
                    }
                    return String(format: String.l10n("codeFlow.runtime.cachedZipFormat"), bytes)
                }

                try Task.checkCancellation()
                state = .preparing
                setStep(id: "generatePage", status: .running, detail: String.l10n("codeFlow.runtime.injectingZip"))
                let generateStartedAt = Date()
                let persistedSteps = successfulMetadataSteps(excluding: ["generatePage", "openBrowser", "browserAnalysis"])
                let project = try runner.makeVisualizationPage(
                    archive: archive,
                    repo: repo,
                    branch: branch,
                    startedAt: startedAt,
                    steps: persistedSteps,
                    previousGenerationCount: previousCount,
                    maximumBytes: maximumArchiveBytes
                )
                setStep(
                    id: "generatePage",
                    status: .succeeded,
                    detail: String.l10n("codeFlow.runtime.pageWritten"),
                    duration: CodeFlowRunner.milliseconds(from: generateStartedAt)
                )

                try Task.checkCancellation()
                if !opensBrowser {
                    storedProject = project
                    versionStatus = .current
                    state = .succeeded
                    return
                }
                state = .opening
                let openStartedAt = Date()
                setStep(id: "openBrowser", status: .running, detail: String.l10n("codeFlow.runtime.handingToBrowser"))
                guard try runner.openVisualization(project.pageURL) else {
                    throw NSError(
                        domain: "Starcat.CodeFlow",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: String.l10n("codeFlow.error.browserOpenFailed")]
                    )
                }
                setStep(
                    id: "openBrowser",
                    status: .succeeded,
                    detail: project.pageURL.path,
                    duration: CodeFlowRunner.milliseconds(from: openStartedAt)
                )
                setStep(id: "browserAnalysis", status: .handedOff, detail: String.l10n("codeFlow.runtime.handedToBrowser"))

                let finalProject = try runner.updateExecution(
                    project: project,
                    startedAt: startedAt,
                    steps: successfulMetadataSteps(excluding: [])
                )
                storedProject = finalProject
                versionStatus = .current
                state = .succeeded
            } catch is CancellationError {
                restoreCachedState()
            } catch {
                await repositoryAccess?.observeMissing(error, for: repo)
                markRunningStepFailed(error.localizedDescription)
                state = .failed(message: error.localizedDescription)
            }
        }
    }

    private func verifiedTarget() async throws -> Repo {
        let requested = repo
        let verified = try await repositoryAccess?.accessibleRepository(requested) ?? requested
        try Task.checkCancellation()
        guard repo.id == requested.id else { throw CancellationError() }
        guard verified.accessState == .accessible else { throw NetworkError.notFound }
        return verified
    }

    /// 生成与按钮共用同一快照/页面流水线；公共调用只返回产物，不启动或控制浏览器。
    func prepareAndWait(maximumArchiveBytes: Int) async throws -> CodeFlowStoredProject {
        generate(maximumArchiveBytes: maximumArchiveBytes, opensBrowser: false)
        let currentTask = task
        await withTaskCancellationHandler { await currentTask?.value } onCancel: { currentTask?.cancel() }
        try Task.checkCancellation()
        if case .failed(let message) = state { throw StarcatPublicCapabilityError(code: "CODEFLOW_FAILED", message: message) }
        guard let storedProject else { throw CodeFlowError.templateMissing }
        return storedProject
    }

    /// 已有页面无需重新下载 ZIP 或生成 HTML，直接交给默认浏览器打开。
    private func openExistingPage(_ pageURL: URL) {
        state = .opening
        do {
            guard try runner.openVisualization(pageURL) else {
                state = .failed(message: String.l10n("codeFlow.error.browserOpenFailed"))
                return
            }
            state = .succeeded
        } catch {
            state = .failed(message: error.localizedDescription)
        }
    }

    private func restoreCachedState() {
        do {
            if let project = try runner.existingProject(owner: repo.localStorageAddress.owner, name: repo.localStorageAddress.name, repositoryID: repo.id) {
                storedProject = project
                selectedBranchName = project.metadata.sourceRevision.branch
                steps = Self.runtimeSteps(from: project.metadata.lastExecution.steps)
                state = .ready(pageURL: project.pageURL)
            } else {
                storedProject = nil
                selectedBranchName = ""
                versionStatus = .unknown
                state = .idle
                steps = Self.emptySteps()
            }
        } catch {
            storedProject = nil
            selectedBranchName = ""
            versionStatus = .unknown
            state = .failed(message: error.localizedDescription)
            steps = Self.emptySteps()
        }
    }

    private func checkSelectedBranchVersion() async {
        guard let project = storedProject, !selectedBranchName.isEmpty else {
            versionStatus = .unknown
            return
        }
        let generatedBranch = project.metadata.sourceRevision.branch
        guard selectedBranchName == generatedBranch else {
            versionStatus = .branchChanged(generated: generatedBranch, selected: selectedBranchName)
            return
        }
        versionStatus = .checking
        do {
            let target = try await verifiedTarget()
            let latest = try await runner.resolveBranch(repo: target, name: selectedBranchName)
            let generatedSHA = project.metadata.sourceRevision.commitSHA
            versionStatus = latest.commitSHA == generatedSHA
                ? .current
                : .updateAvailable(generated: String(generatedSHA.prefix(7)), latest: latest.shortSHA)
        } catch {
            await repositoryAccess?.observeMissing(error, for: repo)
            versionStatus = .unavailable(
                String(format: String.l10n("codeFlow.version.checkFailedFormat"), error.localizedDescription)
            )
        }
    }

    private func updateSelectionVersionStatus() {
        guard let project = storedProject else { return }
        let generated = project.metadata.sourceRevision.branch
        if !selectedBranchName.isEmpty, selectedBranchName != generated {
            versionStatus = .branchChanged(generated: generated, selected: selectedBranchName)
        }
    }

    private func sortBranches(_ values: [CodeFlowBranch]) -> [CodeFlowBranch] {
        let generated = storedProject?.metadata.sourceRevision.branch
        let defaultBranch = repo.defaultBranch
        return values.sorted { lhs, rhs in
            func rank(_ name: String) -> Int {
                if name == generated { return 0 }
                if name == defaultBranch { return 1 }
                return 2
            }
            let leftRank = rank(lhs.name)
            let rightRank = rank(rhs.name)
            return leftRank == rightRank
                ? lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                : leftRank < rightRank
        }
    }

    private func runStep<T>(
        id: String,
        runningDetail: String,
        operation: () async throws -> T,
        successDetail: (T) -> String
    ) async throws -> T {
        let startedAt = Date()
        setStep(id: id, status: .running, detail: runningDetail)
        do {
            let value = try await operation()
            setStep(
                id: id,
                status: .succeeded,
                detail: successDetail(value),
                duration: CodeFlowRunner.milliseconds(from: startedAt)
            )
            return value
        } catch {
            setStep(id: id, status: .failed, detail: error.localizedDescription, duration: CodeFlowRunner.milliseconds(from: startedAt))
            throw error
        }
    }

    private func setStep(id: String, status: RuntimeStepStatus, detail: String, duration: Int? = nil) {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].status = status
        steps[index].detail = detail
        steps[index].durationMilliseconds = duration
    }

    private func markRunningStepFailed(_ message: String) {
        guard let index = steps.firstIndex(where: { $0.status == .running }) else { return }
        steps[index].status = .failed
        steps[index].detail = message
    }

    private func successfulMetadataSteps(excluding excluded: Set<String>) -> [CodeFlowExecutionStep] {
        steps.compactMap { step in
            guard !excluded.contains(step.id) else { return nil }
            let status: CodeFlowExecutionStep.Status
            switch step.status {
            case .succeeded: status = .succeeded
            case .handedOff: status = .handedOff
            default: return nil
            }
            return CodeFlowExecutionStep(
                id: step.id,
                status: status,
                durationMilliseconds: step.durationMilliseconds,
                summary: step.detail
            )
        }
    }

    private static func emptySteps() -> [RuntimeStep] {
        let pendingDetail = String.l10n("codeFlow.step.detail.pending")
        let handoffDetail = String.l10n("codeFlow.step.detail.awaitingHandoff")
        return [
            RuntimeStep(
                id: "resolveRevision",
                title: String.l10n("codeFlow.step.resolveRevision.title"),
                detail: pendingDetail,
                status: .pending
            ),
            RuntimeStep(
                id: "download",
                title: String.l10n("codeFlow.step.download.title"),
                detail: pendingDetail,
                status: .pending
            ),
            RuntimeStep(
                id: "generatePage",
                title: String.l10n("codeFlow.step.generatePage.title"),
                detail: pendingDetail,
                status: .pending
            ),
            RuntimeStep(
                id: "openBrowser",
                title: String.l10n("codeFlow.step.openBrowser.title"),
                detail: pendingDetail,
                status: .pending
            ),
            RuntimeStep(
                id: "browserAnalysis",
                title: String.l10n("codeFlow.step.browserAnalysis.title"),
                detail: handoffDetail,
                status: .pending
            )
        ]
    }

    private static func runtimeSteps(from values: [CodeFlowExecutionStep]) -> [RuntimeStep] {
        var result = emptySteps()
        for value in values {
            guard let index = result.firstIndex(where: { $0.id == value.id }) else { continue }
            result[index].detail = value.summary
            result[index].durationMilliseconds = value.durationMilliseconds
            result[index].status = value.status == .handedOff ? .handedOff : .succeeded
        }
        return result
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
