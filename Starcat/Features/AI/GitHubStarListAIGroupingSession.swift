//
//  GitHubStarListAIGroupingSession.swift
//  Starcat
//
//  GitHub Lists AI 分组的独立会话状态机。
//
//  模块职责：
//  - 承载关闭 Sheet 后仍继续存在的分析进度、审核选择和应用结果；
//  - 以五个长期 Worker 单仓调用 AI，完成一个仓库就立即发布结果并领取下一项；
//  - 把 GitHub mutation 的可重试错误、组织 OAuth 限制和永久错误分开呈现。
//
//  关键约束：
//  - AI 只能返回用户已创建且填写了规则的 List；应用前仍会重新减去最新 membership；
//  - 关闭窗口不改变任务；暂停只阻止领取新仓库，停止才取消 Task；generation 防止迟到结果覆盖新会话；
//  - GitHub 是远端真源。远端失败时绝不伪造本地成功，单仓失败也不阻断其余仓库。
//

import CryptoKit
import Foundation
import Observation

enum GitHubStarListAIGroupingJobStatus: String, Codable, Equatable, Sendable {
    case queued
    case analyzing
    case completed
    case failed
    case stopped
}

enum GitHubStarListAIGroupingSessionMode: Equatable, Sendable {
    case idle
    case manual
    case automatic
}

/// 后台调度器需要区分“没有启动条件”和“当前规则已经处理完”，否则无法安全保存
/// 低置信度仓库的有限队列进度。
enum GitHubStarListAIAutomaticStartResult: Equatable, Sendable {
    case unavailable
    case upToDate(configurationFingerprint: String)
    case started(configurationFingerprint: String, repositoryCount: Int)
}

enum GitHubStarListAIApplyFailureKind: String, Codable, Equatable, Sendable {
    case organizationOAuthRestriction
    case transport
    case rateLimited
    case authentication
    case repositoryUnavailable
    case permanent
    /// App 在 GitHub mutation 尚未收口时退出；恢复后由用户明确重试，禁止自动重放。
    case interrupted
}

struct GitHubStarListAIApplyFailure: Equatable, Sendable {
    let kind: GitHubStarListAIApplyFailureKind
    let detail: String?

    var isRetryable: Bool {
        kind == .transport || kind == .rateLimited || kind == .interrupted
    }

    /// 组织 OAuth 策略是仓库级确定性限制，重复调用不会恢复。
    /// 这类结果应直接结束本轮审核，避免用户逐条重试或手动忽略。
    var shouldAutomaticallyIgnore: Bool {
        kind == .organizationOAuthRestriction
    }

    var localizedMessage: String {
        switch kind {
        case .organizationOAuthRestriction:
            String.l10n("githubStarLists.aiGrouping.applyFailure.organizationRestriction")
        case .transport:
            detail ?? String.l10n("githubStarLists.aiGrouping.applyFailure.network")
        case .rateLimited:
            detail ?? String.l10n("githubStarLists.aiGrouping.applyFailure.rateLimited")
        case .authentication:
            String.l10n("githubStarLists.aiGrouping.applyFailure.authentication")
        case .repositoryUnavailable:
            String.l10n("githubStarLists.aiGrouping.applyFailure.repositoryUnavailable")
        case .permanent:
            detail ?? String.l10n("githubStarLists.aiGrouping.applyFailure.unknown")
        case .interrupted:
            String.l10n("githubStarLists.aiGrouping.applyFailure.interrupted")
        }
    }

    static func classify(_ error: Error) -> Self {
        guard let network = error as? NetworkError else {
            return Self(kind: .permanent, detail: Self.shortDetail(error.localizedDescription))
        }
        switch network {
        case .clientError(_, let message):
            let normalized = (message ?? "").lowercased()
            if normalized.contains("oauth app access restrictions")
                || normalized.contains("restricting access to your organization's data") {
                return Self(kind: .organizationOAuthRestriction, detail: nil)
            }
            return Self(kind: .permanent, detail: Self.shortDetail(message))
        case .transport:
            return Self(kind: .transport, detail: network.localizedDescription)
        case .serverError:
            // GitHub 5xx 与传输错误采用相同恢复入口，避免为用户暴露 HTTP 实现细节。
            return Self(kind: .transport, detail: network.localizedDescription)
        case .rateLimited:
            return Self(kind: .rateLimited, detail: network.localizedDescription)
        case .unauthorized:
            return Self(kind: .authentication, detail: nil)
        case .notFound:
            return Self(kind: .repositoryUnavailable, detail: nil)
        case .cancelled:
            return Self(kind: .transport, detail: String.l10n("network.error.cancelled"))
        case .invalidURL, .invalidResponse, .notModified, .decodingError:
            return Self(kind: .permanent, detail: network.localizedDescription)
        }
    }

    private static func shortDetail(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 200 ? String(trimmed.prefix(197)) + "…" : trimmed
    }
}

enum GitHubStarListAIApplyState: Equatable, Sendable {
    case idle
    case applying
    case applied(Set<String>)
    case ignored(GitHubStarListAIApplyFailure)
    case failed(GitHubStarListAIApplyFailure)
}

struct GitHubStarListAIGroupingJob: Identifiable, Equatable, Sendable {
    var id: Int64 { repo.id }

    let repo: Repo
    var status: GitHubStarListAIGroupingJobStatus = .queued
    var suggestions: [GitHubStarListAISuggestion] = []
    var analysisFailure: BatchAIFailure?
    var applyState: GitHubStarListAIApplyState = .idle
    var finishedAt: Date?
    /// 持久化自动忽略项只参与本轮审计展示，不计入 AI 分析进度，也不会被 Worker 领取。
    var isExcludedFromAnalysis = false
    /// true 表示分组已在 Starcat 生效，但仍等待 GitHub 组织解除 OAuth App 限制后回写。
    var isLocallyApplied = false

    var isApplied: Bool {
        if case .applied = applyState { true } else { false }
    }

    var automaticallyIgnoredFailure: GitHubStarListAIApplyFailure? {
        if case .ignored(let failure) = applyState { failure } else { nil }
    }
}

/// 仓库分组开始页使用的轻量内存快照。
///
/// HomeViewModel 已经为 Sidebar 缓存了相同数据；打开 Sheet 时直接传递这份值，
/// 避免为了四个统计数字和分组规则再次查询 SQLite。完整仓库仍只在开始整理后加载。
struct GitHubStarListAIGroupingPreflightContext: Equatable, Sendable {
    let repositoryCount: Int
    let ungroupedRepositoryCount: Int
    /// 本次真正会进入 AI 队列的数量。多选入口可包含已有分组仓库，因此不能由“未分组”反推。
    let analysisRepositoryCount: Int
    /// 这些仓库仍展示在本轮结果中，但只有用户手动重试后才会重新进入 AI 队列。
    let automaticallyIgnoredRepoIDs: Set<Int64>
    let availableLists: [GitHubStarList]
    let membershipCountByListID: [String: Int]
    let rulesByListID: [String: GitHubStarListAIRule]

    init(
        repositoryCount: Int,
        ungroupedRepositoryCount: Int,
        analysisRepositoryCount: Int? = nil,
        automaticallyIgnoredRepoIDs: Set<Int64> = [],
        availableLists: [GitHubStarList],
        membershipCountByListID: [String: Int],
        rulesByListID: [String: GitHubStarListAIRule]
    ) {
        self.repositoryCount = repositoryCount
        self.ungroupedRepositoryCount = ungroupedRepositoryCount
        self.automaticallyIgnoredRepoIDs = automaticallyIgnoredRepoIDs
        self.analysisRepositoryCount = analysisRepositoryCount
            ?? max(0, ungroupedRepositoryCount - automaticallyIgnoredRepoIDs.count)
        self.availableLists = availableLists
        self.membershipCountByListID = membershipCountByListID
        self.rulesByListID = rulesByListID
    }
}

/// 一次待执行的 membership 写入。`desiredListIDs == nil` 表示只新增本轮建议，
/// 非 nil（包括空集合）表示用完整集合覆盖现有分组。
private struct GitHubStarListMembershipApplyRequest: Sendable {
    let repo: Repo
    let desiredListIDs: Set<String>?
}

/// GitHub Lists 建议生成的最小能力边界。
///
/// 会话只依赖这一项能力，测试可注入可控 Provider 验证 Worker 并发与渐进回写，
/// 不需要触发真实 AI Provider 或修改用户的全局 AI 设置。
@MainActor
protocol GitHubStarListSuggestionProviding: AnyObject {
    func generateGitHubListSuggestions(
        for repos: [Repo],
        candidates: [GitHubStarListAIContext],
        existingListIDsByRepo: [Int64: Set<String>],
        existingListNamesByRepo: [Int64: [String]]
    ) async throws -> [Int64: [GitHubStarListAISuggestion]]
}

extension RepoAIInsightService: GitHubStarListSuggestionProviding {}

@MainActor
@Observable
final class GitHubStarListAIGroupingSession {
    private let repoRepository: any RepoRepositoryProtocol
    private let listService: GitHubStarListSyncService
    private let insightService: any GitHubStarListSuggestionProviding
    private let entitlementGate: EntitlementGate
    private let draftRepository: (any AIOrganizationDraftRepositoryProtocol)?

    private(set) var mode: GitHubStarListAIGroupingSessionMode = .idle
    private(set) var jobs: [GitHubStarListAIGroupingJob] = [] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var availableLists: [GitHubStarList] = [] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var rulesByListID: [String: GitHubStarListAIRule] = [:] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var existingListIDsByRepo: [Int64: Set<String>] = [:] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var selectedListIDsByRepo: [Int64: Set<String>] = [:] {
        didSet { presentationRevision &+= 1 }
    }
    /// 底栏批量应用使用独立的仓库层复选状态；不能再用“是否选择了候选分组”冒充仓库勾选。
    private(set) var selectedRepoIDsForBulkApply: Set<Int64> = [] {
        didSet { presentationRevision &+= 1 }
    }
    /// “已应用”行展开后的最终 membership 草稿；与待确认建议的新增集合分开保存。
    private(set) var editedListIDsByRepo: [Int64: Set<String>] = [:] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var ignoredRepoIDs: Set<Int64> = [] {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var isLoadingContext = false
    /// 点「开始整理」后才拉完整仓库；这段时间开始页必须继续显示，不能退回全屏 spinner。
    private(set) var isStartingManual = false
    private(set) var isRunning = false
    /// 合作式暂停：已领取的 AI 请求继续收口，Worker 在下一次领取仓库前等待。
    private(set) var isPaused = false
    private(set) var isApplying = false {
        didSet {
            // 新一次应用会先刷新远端关系；这时不能短暂展示上一轮的完成进度。
            if isApplying { applicationProgress = nil }
        }
    }
    /// 关闭审核窗口后仍由 Session 更新，横幅与窗口读取同一份真实应用进度。
    private(set) var applicationProgress: GitHubStarListAIApplicationProgress?
    private(set) var contextErrorMessage: String?
    /// 开始页仓库总数。用 COUNT 查询，不订阅完整 `[Repo]`。
    private(set) var preparedRepositoryCount = 0 {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var ungroupedRepositoryCount = 0 {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var preparedAnalysisRepositoryCount = 0 {
        didSet { presentationRevision &+= 1 }
    }
    private(set) var preparedAutomaticallyIgnoredRepoIDs: Set<Int64> = [] {
        didSet { presentationRevision &+= 1 }
    }

    /// 审核页只观察轻量 revision，再按帧合并生成展示快照。
    /// 不能让 SwiftUI 的 body 直接读取并转换近 2,000 个 jobs，否则每个批次状态变化都会重复排序和筛选。
    private(set) var presentationRevision: UInt64 = 0

    /// 应用成功后由 Sidebar 注入，合并刷新 Lists 计数与当前仓库列表。
    var onMembershipsChanged: (() -> Void)?
    /// 自动忽略标记变化只需刷新 Sidebar 预检快照，不必重载当前仓库列表。
    var onAutoIgnoredReposChanged: (() -> Void)?
    /// 后台分析已完成但没有达到自动应用阈值时，通知调度器保存“本规则已尝试”。
    /// 应用失败不走这里，保留给下一次触发重试。
    var onAutomaticSuggestionsDeferred: (
        (_ configurationFingerprint: String, _ repoIDs: Set<Int64>) -> Void
    )?

    /// 完整仓库只在点「开始整理」后加载。开始页若观察这个数组，1965 条赋值会拖住主线程 SwiftUI。
    @ObservationIgnored private var preparedRepos: [Repo] = []
    /// 0 个分组时 `availableLists` 为空，不能用它判断「已经准备过」。
    @ObservationIgnored private var hasPreparedManualContext = false
    @ObservationIgnored private(set) var membershipCountByListID: [String: Int] = [:]
    private var runTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    /// 当前 runTask 批次覆盖的仓库。暂停态重试靠它判断目标能否直接重新入队，
    /// 还是必须重启一个覆盖全部待办的批次（目标可能来自更早批次的失败）。
    private var activeRunRepoIDs: Set<Int64> = []
    /// Worker 热路径只按索引向前领取任务，避免每个仓库都从 jobs 起点重新线性扫描。
    /// jobs 的展示顺序在会话期间不会改变；重新入队时统一重建游标与计数即可。
    @ObservationIgnored private var jobIndexByRepoID: [Int64: Int] = [:]
    @ObservationIgnored private var nextQueuedJobIndex = 0
    @ObservationIgnored private var queuedRunJobCount = 0
    private var rateLimitCooldownUntil: Date?
    /// 人工整理启动时冻结自动确认阈值；暂停、继续和单仓重试必须保持同一语义。
    @ObservationIgnored private var manualAutomaticThreshold: Double?
    /// 当前后台任务对应的规则与阈值快照。只在 automatic mode 生命周期内有效。
    @ObservationIgnored private var automaticConfigurationFingerprint: String?
    /// 五个 Worker 的低置信度/无匹配结果先在内存合并，整轮结束只写一次 UserDefaults。
    @ObservationIgnored private var automaticDeferredRepoIDs: Set<Int64> = []
    @ObservationIgnored private var activeDraftID: UUID?
    @ObservationIgnored private var isDraftCreated = false
    /// 批量 mutation 期间只记录脏状态，等整批收口后再通知 UI，避免每个仓库触发一次数据库查询和列表重载。
    @ObservationIgnored private var hasPendingMembershipChangeNotification = false
    @ObservationIgnored private var hasPendingAutoIgnoredReposChangeNotification = false

    /// 固定五个长期 Worker；不要为每个仓库创建一个 Task，否则大列表会产生无界任务。
    private static let defaultConcurrency = 5
    /// GitHub membership mutation 保持三路在途；同一 owner 仍串行，保留组织限制的短路语义。
    private static let membershipApplyConcurrency = 3
    /// 命中 Provider 429 后只让 Worker 0 继续领取任务，避免五路请求持续放大限流。
    private static let rateLimitCooldown: TimeInterval = 30
    private static let organizationOAuthRestrictionFailure = GitHubStarListAIApplyFailure(
        kind: .organizationOAuthRestriction,
        detail: nil
    )

    init(
        repoRepository: any RepoRepositoryProtocol,
        listService: GitHubStarListSyncService,
        insightService: any GitHubStarListSuggestionProviding,
        entitlementGate: EntitlementGate,
        draftRepository: (any AIOrganizationDraftRepositoryProtocol)? = nil,
        billingAlerts: AIBackgroundBillingAlerts? = nil
    ) {
        self.repoRepository = repoRepository
        self.listService = listService
        self.insightService = insightService
        self.entitlementGate = entitlementGate
        self.draftRepository = draftRepository
        self.billingAlerts = billingAlerts
    }

    private let billingAlerts: AIBackgroundBillingAlerts?

    var totalCount: Int { jobs.count }
    var analysisTotalCount: Int { jobs.count { !$0.isExcludedFromAnalysis } }
    /// 分析 payload 是否已从数据库展开。开始页为 false；点「开始整理」后为 true。
    var hasLoadedStarredRepositories: Bool { !preparedRepos.isEmpty }
    var preparedRepositoryIDs: [Int64] { preparedRepos.map(\.id) }
    var analyzedCount: Int {
        jobs.count { !$0.isExcludedFromAnalysis && ($0.status == .completed || $0.status == .failed) }
    }
    var suggestedCount: Int { jobs.filter { !$0.suggestions.isEmpty }.count }
    var noMatchCount: Int { jobs.filter { $0.status == .completed && $0.suggestions.isEmpty }.count }
    var analysisFailedCount: Int { jobs.filter { $0.status == .failed }.count }
    var applyFailedCount: Int {
        jobs.filter {
            if case .failed = $0.applyState { true } else { false }
        }.count
    }
    var appliedCount: Int {
        jobs.filter {
            if case .applied = $0.applyState { true } else { false }
        }.count
    }
    var isFinished: Bool { !jobs.isEmpty && analyzedCount == analysisTotalCount }

    /// 关闭窗口后仍值得保留的人工任务：尚未分析完、失败可重试，或建议仍等待用户处理。
    /// 已应用、已忽略、无匹配以及建议已属于现有分组的仓库都已经收口，不应阻塞下一轮整理。
    var hasUnresolvedManualWork: Bool {
        guard mode == .manual, !jobs.isEmpty else { return false }
        return jobs.contains { job in
            if ignoredRepoIDs.contains(job.id) { return false }
            switch job.status {
            case .queued, .analyzing, .failed, .stopped:
                return true
            case .completed:
                break
            }
            switch job.applyState {
            case .applying, .failed:
                return true
            case .applied, .ignored:
                return false
            case .idle:
                let currentListIDs = existingListIDsByRepo[job.id] ?? []
                let manuallySelectedListIDs = (selectedListIDsByRepo[job.id] ?? [])
                    .subtracting(currentListIDs)
                if !manuallySelectedListIDs.isEmpty { return true }
                return job.suggestions.contains { !currentListIDs.contains($0.listId) }
            }
        }
    }

    /// 只有非运行态且仍有内容会被丢失时，“放弃本次整理”才有实际语义。
    var canDiscardManualSession: Bool {
        !isRunning && !isApplying && hasUnresolvedManualWork
    }

    var isManualSessionResolved: Bool {
        mode == .manual
            && !jobs.isEmpty
            && !isRunning
            && !isApplying
            && !hasUnresolvedManualWork
    }

    var candidateContexts: [GitHubStarListAIContext] {
        availableLists.compactMap { list in
            guard let rule = rulesByListID[list.id],
                  !rule.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return GitHubStarListAIContext(
                listId: list.id,
                name: list.name,
                instruction: rule.instruction,
                autoApplyEnabled: rule.autoApplyEnabled
            )
        }
    }

    /// 缺少 Sidebar 内存快照时的兜底路径。已存在的人工会话直接复用，避免重置选择与结果。
    ///
    /// 开始页不调用 `fetchAllStarred()`：近 2,000 个完整 `Repo` 会把主线程卡在 spinner 上。
    /// 用户还没有任何分组时 `availableLists` 为空，必须用 `hasPreparedManualContext` 判断是否已经准备。
    func prepareManualContext() async {
        if hasPreparedManualContext, mode == .manual { return }
        if mode == .automatic {
            stopAnalysis()
        }
        isLoadingContext = true
        contextErrorMessage = nil
        defer { isLoadingContext = false }
        do {
            async let starredCountResult = repoRepository.starredCount()
            async let ungroupedResult = listService.ungroupedRepoCount()
            async let accessibleUngrouped = listService.ungroupedRepoCount(accessibleOnly: true)
            async let membershipCountsResult = listService.repoCountsByList()
            async let listsResult = listService.allLists()
            async let rulesResult = listService.allAIRules()
            async let autoIgnoredResult = listService.allAIAutoIgnoredRepos()
            membershipCountByListID = try await membershipCountsResult
            preparedRepositoryCount = try await starredCountResult
            ungroupedRepositoryCount = try await ungroupedResult
            availableLists = try await listsResult
            let rules = try await rulesResult
            rulesByListID = Dictionary(uniqueKeysWithValues: rules.map { ($0.listId, $0) })
            preparedAutomaticallyIgnoredRepoIDs = Set(try await autoIgnoredResult.map(\.repoId))
            preparedAnalysisRepositoryCount = max(0, try await accessibleUngrouped - preparedAutomaticallyIgnoredRepoIDs.count)
            mode = .manual
            hasPreparedManualContext = true
            if jobs.isEmpty {
                selectedListIDsByRepo = [:]
                ignoredRepoIDs = []
            }
        } catch {
            contextErrorMessage = error.localizedDescription
            hasPreparedManualContext = false
        }
    }

    /// 使用 Sidebar 已经加载到内存的快照进入人工整理，不再阻塞 Sheet 首帧查询数据库。
    ///
    /// 已经存在的人工审核任务必须继续复用冻结上下文，不能被 Sidebar 后续刷新覆盖；
    /// 只有尚未开始的开始页才接受最新缓存。
    func prepareManualContext(from context: GitHubStarListAIGroupingPreflightContext) {
        if mode == .manual, !jobs.isEmpty { return }
        if mode == .automatic {
            stopAnalysis()
        }
        preparedRepositoryCount = context.repositoryCount
        ungroupedRepositoryCount = context.ungroupedRepositoryCount
        preparedAnalysisRepositoryCount = context.analysisRepositoryCount
        preparedAutomaticallyIgnoredRepoIDs = context.automaticallyIgnoredRepoIDs
        availableLists = context.availableLists
        membershipCountByListID = context.membershipCountByListID
        rulesByListID = context.rulesByListID
        mode = .manual
        hasPreparedManualContext = true
        contextErrorMessage = nil
        if jobs.isEmpty {
            selectedListIDsByRepo = [:]
            ignoredRepoIDs = []
        }
    }

    /// 多选入口冻结用户点击时的仓库与 membership；后续「开始整理」不得再展开为全库范围。
    func prepareManualContext(
        from context: GitHubStarListAIGroupingPreflightContext,
        repositories: [Repo],
        existingMemberships: [Int64: Set<String>]
    ) {
        guard !repositories.isEmpty else { return }
        if mode == .manual, !jobs.isEmpty { return }
        prepareManualContext(from: context)
        guard jobs.isEmpty else { return }
        preparedRepos = repositories
        existingListIDsByRepo = Dictionary(uniqueKeysWithValues: repositories.map { repo in
            (repo.id, existingMemberships[repo.id] ?? [])
        })
    }

    /// 开始页改规则或新建分组后只重载 Lists / 规则 / 计数，不拉完整仓库。
    func reloadListsAndRules() async {
        do {
            async let listsResult = listService.allLists()
            async let rulesResult = listService.allAIRules()
            async let membershipCountsResult = listService.repoCountsByList()
            async let ungroupedResult = listService.ungroupedRepoCount()
            async let accessibleUngrouped = listService.ungroupedRepoCount(accessibleOnly: true)
            async let starredCountResult = repoRepository.starredCount()
            async let autoIgnoredResult = listService.allAIAutoIgnoredRepos()
            membershipCountByListID = try await membershipCountsResult
            preparedRepositoryCount = try await starredCountResult
            ungroupedRepositoryCount = try await ungroupedResult
            availableLists = try await listsResult
            let rules = try await rulesResult
            rulesByListID = Dictionary(uniqueKeysWithValues: rules.map { ($0.listId, $0) })
            let autoIgnoredRepoIDs = Set(try await autoIgnoredResult.map(\.repoId))
            if preparedRepos.isEmpty {
                preparedAutomaticallyIgnoredRepoIDs = autoIgnoredRepoIDs
                preparedAnalysisRepositoryCount = max(0, try await accessibleUngrouped - autoIgnoredRepoIDs.count)
            } else {
                preparedAutomaticallyIgnoredRepoIDs = autoIgnoredRepoIDs.intersection(preparedRepos.map(\.id))
                preparedAnalysisRepositoryCount = max(
                    0,
                    preparedRepos.count - preparedAutomaticallyIgnoredRepoIDs.count
                )
            }
        } catch {
            AppLog.ai.error("[githubListGrouping] reload lists/rules failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 点「开始整理」才展开未分组仓库和 membership。开始页打开路径不得调用。
    /// 多选入口已经冻结 `preparedRepos`，因此仍会保留用户明确选中的已有分组仓库。
    func ensureStarredRepositoriesLoaded() async {
        guard preparedRepos.isEmpty else { return }
        do {
            async let reposResult = repoRepository.fetchListPage(
                scope: .githubStarListUngrouped,
                filters: .empty,
                sort: .starredAtDesc,
                limit: Int.max,
                offset: 0
            )
            async let assignmentsResult = listService.allListAssignments()
            async let autoIgnoredResult = listService.allAIAutoIgnoredRepos()
            preparedRepos = try await reposResult.filter { $0.accessState == .accessible }
            existingListIDsByRepo = try await assignmentsResult.mapValues { Set($0.map(\.id)) }
            preparedAutomaticallyIgnoredRepoIDs = Set(try await autoIgnoredResult.map(\.repoId))
                .intersection(preparedRepos.map(\.id))
            preparedAnalysisRepositoryCount = max(
                0,
                preparedRepos.count - preparedAutomaticallyIgnoredRepoIDs.count
            )
        } catch {
            contextErrorMessage = error.localizedDescription
        }
    }

    /// 空规则不能开自动整理。开始页卡片就地保存，不经过分组编辑 Sheet。
    func saveRule(listID: String, instruction: String, autoApplyEnabled: Bool) async {
        let normalized = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let enabled = !normalized.isEmpty && autoApplyEnabled
        do {
            try await listService.saveAIRule(
                listID: listID,
                instruction: normalized,
                autoApplyEnabled: enabled
            )
            rulesByListID[listID] = GitHubStarListAIRule(
                listId: listID,
                instruction: normalized,
                autoApplyEnabled: enabled,
                updatedAt: ISO8601DateFormatter.shared.string(from: Date())
            )
        } catch {
            AppLog.ai.error("[githubListGrouping] save rule failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func startManual(
        autoConfirmEnabled: Bool = false,
        confidenceThreshold: Double = GitHubStarListAutoGroupingSettings.default.confidenceThreshold
    ) async {
        do {
            try entitlementGate.requirePro(.batchAI, usesLocalOnly: AppSettings.shared.isGenerationTasksResolvedToLocalAI)
        } catch {
            contextErrorMessage = error.localizedDescription
            return
        }
        if !hasPreparedManualContext {
            await prepareManualContext()
        }
        guard contextErrorMessage == nil, !candidateContexts.isEmpty else { return }
        isStartingManual = true
        defer { isStartingManual = false }
        await ensureStarredRepositoriesLoaded()
        guard contextErrorMessage == nil, !preparedRepos.isEmpty else { return }
        manualAutomaticThreshold = autoConfirmEnabled
            ? GitHubStarListAutoGroupingSettings.clamp(confidenceThreshold)
            : nil
        activeDraftID = UUID()
        isDraftCreated = false
        beginAnalysis(
            repos: preparedRepos,
            candidates: candidateContexts,
            existingMemberships: existingListIDsByRepo,
            mode: .manual,
            automaticThreshold: manualAutomaticThreshold,
            automaticallyIgnoredRepoIDs: preparedAutomaticallyIgnoredRepoIDs
        )
    }

    /// 继续只处理尚未完成或分析失败的仓库，保留此前已生成建议和用户审核选择。
    func continueManual() {
        guard mode == .manual, !isRunning else { return }
        let retryRepos = jobs.compactMap { job -> Repo? in
            job.status == .queued || job.status == .stopped || job.status == .failed ? job.repo : nil
        }
        guard !retryRepos.isEmpty else { return }
        beginAnalysis(
            repos: retryRepos,
            candidates: candidateContexts,
            existingMemberships: existingListIDsByRepo,
            mode: .manual,
            automaticThreshold: manualAutomaticThreshold,
            replaceJobs: false
        )
    }

    /// 暂停只阻止 Worker 领取下一仓，不取消正在进行的 Provider 调用。
    /// 这样已经返回的结果仍能即时进入审核列表，不会制造半完成状态。
    func pauseAnalysis() {
        guard mode == .manual, isRunning, !isPaused else { return }
        isPaused = true
    }

    func resumeAnalysis() {
        guard mode == .manual, isRunning, isPaused else { return }
        isPaused = false
    }

    /// 重试入口的统一门槛：应用中一律禁止；运行中只在暂停态放开——
    /// 暂停态重试等价于「重新入队 + 立即恢复运行」，完全停止反而会丢掉队列进度。
    var canRetryFailedItems: Bool {
        mode == .manual && !isApplying && (!isRunning || isPaused)
    }

    func retryAnalysis(repoID: Int64) {
        guard mode == .manual,
              canRetryFailedItems,
              let job = jobs.first(where: { $0.id == repoID }),
              job.status == .failed
        else { return }
        if isRunning {
            requeueFailedItemsDuringPause(repoIDs: [repoID])
        } else {
            beginAnalysis(
                repos: [job.repo],
                candidates: candidateContexts,
                existingMemberships: existingListIDsByRepo,
                mode: .manual,
                automaticThreshold: manualAutomaticThreshold,
                replaceJobs: false
            )
        }
    }

    /// 分析失败与应用失败是两条独立恢复路径；批量重试只重新排队分析失败仓库。
    func retryAllAnalysisFailures() {
        retryAnalysisFailures(repoIDs: Set(jobs.compactMap { $0.status == .failed ? $0.id : nil }))
    }

    /// 按选中子集重试分析失败；暂停态走重新入队恢复，停止态新开一个只覆盖目标的批次。
    func retryAnalysisFailures(repoIDs: Set<Int64>) {
        guard mode == .manual, canRetryFailedItems, !repoIDs.isEmpty else { return }
        let failedRepoIDs = Set(jobs.compactMap { job -> Int64? in
            guard job.status == .failed, repoIDs.contains(job.id) else { return nil }
            return job.id
        })
        guard !failedRepoIDs.isEmpty else { return }
        if isRunning {
            requeueFailedItemsDuringPause(repoIDs: failedRepoIDs)
        } else {
            let repos = jobs.compactMap { job -> Repo? in
                guard job.status == .failed, repoIDs.contains(job.id) else { return nil }
                return job.repo
            }
            beginAnalysis(
                repos: repos,
                candidates: candidateContexts,
                existingMemberships: existingListIDsByRepo,
                mode: .manual,
                automaticThreshold: manualAutomaticThreshold,
                replaceJobs: false
            )
        }
    }

    /// 暂停态重试的执行路径。目标仍在当前批次时，重新入队并解除暂停即可，
    /// Worker 下一次领取会直接消费；目标来自更早批次的失败时，只能取消暂停中的
    /// 旧运行，重启一个覆盖「队列中待办 + 本次重试目标」的新批次（语义等同继续整理）。
    private func requeueFailedItemsDuringPause(repoIDs: Set<Int64>) {
        guard isRunning, isPaused else { return }
        let allInActiveBatch = repoIDs.allSatisfy { activeRunRepoIDs.contains($0) }
        if allInActiveBatch {
            for index in jobs.indices where repoIDs.contains(jobs[index].id) {
                jobs[index].status = .queued
                jobs[index].analysisFailure = nil
            }
            rebuildRunQueueState(eligibleRepoIDs: activeRunRepoIDs)
            isPaused = false
        } else {
            var pendingRepoByID: [Int64: Repo] = [:]
            for job in jobs
            where job.status == .queued || job.status == .failed || repoIDs.contains(job.id) {
                pendingRepoByID[job.id] = job.repo
            }
            beginAnalysis(
                repos: Array(pendingRepoByID.values),
                candidates: candidateContexts,
                existingMemberships: existingListIDsByRepo,
                mode: .manual,
                automaticThreshold: manualAutomaticThreshold,
                replaceJobs: false
            )
        }
    }

    /// 后台自动分组使用独立会话，但不保留审核选择。人工任务优先，运行中时后台直接让位。
    func startAutomatic(
        repos: [Repo],
        confidenceThreshold: Double,
        maxPerRun: Int,
        sortOrder: AutoTidySortOrder,
        attemptedRepositoryIDs: Set<Int64>,
        previousConfigurationFingerprint: String?
    ) async -> GitHubStarListAIAutomaticStartResult {
        guard mode != .manual, !isRunning, !isApplying, !repos.isEmpty else { return .unavailable }
        do {
            async let listsResult = listService.allLists()
            async let rulesResult = listService.allAIRules()
            async let assignmentsResult = listService.allListAssignments()
            async let autoIgnoredResult = listService.allAIAutoIgnoredRepos()
            availableLists = try await listsResult
            let rules = try await rulesResult
            rulesByListID = Dictionary(uniqueKeysWithValues: rules.map { ($0.listId, $0) })
            existingListIDsByRepo = try await assignmentsResult.mapValues { Set($0.map(\.id)) }
            preparedAutomaticallyIgnoredRepoIDs = Set(try await autoIgnoredResult.map(\.repoId))
        } catch {
            AppLog.ai.error("[githubListGrouping] automatic context failed: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
        let automaticCandidates = candidateContexts.filter(\.autoApplyEnabled)
        guard !automaticCandidates.isEmpty else { return .unavailable }
        let threshold = GitHubStarListAutoGroupingSettings.clamp(confidenceThreshold)
        let configurationFingerprint = Self.automaticConfigurationFingerprint(
            candidates: automaticCandidates,
            confidenceThreshold: threshold
        )
        // 规则或阈值变化后，旧的低置信度/无匹配记录失效；所有未分组仓库重新获得判断机会。
        let activeAttemptedRepositoryIDs = previousConfigurationFingerprint == configurationFingerprint
            ? attemptedRepositoryIDs
            : []
        let pickedRepos = Self.automaticRepositories(
            from: repos,
            existingListIDsByRepo: existingListIDsByRepo,
            automaticallyIgnoredRepoIDs: preparedAutomaticallyIgnoredRepoIDs,
            attemptedRepositoryIDs: activeAttemptedRepositoryIDs,
            sortOrder: sortOrder,
            limit: maxPerRun
        )
        guard !pickedRepos.isEmpty else {
            return .upToDate(configurationFingerprint: configurationFingerprint)
        }
        automaticConfigurationFingerprint = configurationFingerprint
        automaticDeferredRepoIDs = []
        beginAnalysis(
            repos: pickedRepos,
            candidates: automaticCandidates,
            existingMemberships: existingListIDsByRepo,
            mode: .automatic,
            automaticThreshold: threshold
        )
        return .started(
            configurationFingerprint: configurationFingerprint,
            repositoryCount: pickedRepos.count
        )
    }

    /// 只把会改变 AI 判断或自动应用结果的字段纳入指纹。触发时机、批量大小和排序变化
    /// 不会让已经明确低于阈值的仓库重复消耗 AI 配额。
    nonisolated static func automaticConfigurationFingerprint(
        candidates: [GitHubStarListAIContext],
        confidenceThreshold: Double
    ) -> String {
        let groups = candidates
            .sorted { $0.listId < $1.listId }
            .map { candidate in
                [candidate.listId, candidate.name, candidate.instruction]
                    .joined(separator: "\u{1F}")
            }
            .joined(separator: "\u{1E}")
        let payload = "\(GitHubStarListAutoGroupingSettings.clamp(confidenceThreshold))\u{1D}\(groups)"
        return SHA256.hash(data: Data(payload.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 后台队列的唯一候选口径：未分组来源仍做 membership 防御检查，并在批量截取前
    /// 排除 v34 永久忽略项和当前规则已尝试项，避免二者占掉 `maxPerRun` 名额。
    nonisolated static func automaticRepositories(
        from repos: [Repo],
        existingListIDsByRepo: [Int64: Set<String>],
        automaticallyIgnoredRepoIDs: Set<Int64>,
        attemptedRepositoryIDs: Set<Int64>,
        sortOrder: AutoTidySortOrder,
        limit: Int
    ) -> [Repo] {
        let eligibleRepos = repos.filter { repo in
            repo.accessState == .accessible
                && (existingListIDsByRepo[repo.id] ?? []).isEmpty
                && !automaticallyIgnoredRepoIDs.contains(repo.id)
                && !attemptedRepositoryIDs.contains(repo.id)
        }
        return sortOrder.pick(
            from: eligibleRepos,
            limit: GitHubStarListAutoGroupingSettings.clampMaxPerRun(limit)
        )
    }

    func stopAnalysis() {
        generation &+= 1
        runTask?.cancel()
        runTask = nil
        isRunning = false
        isPaused = false
        for index in jobs.indices where jobs[index].status == .analyzing || jobs[index].status == .queued {
            jobs[index].status = .stopped
        }
        if mode == .automatic {
            resetToIdle()
        } else {
            schedulePersistJobs(repoIDs: Set(jobs.map(\.id)))
        }
    }

    /// 账号切换只释放旧账号内存，不删除旧账号数据库中的草稿；数据库完成切换后再从
    /// 新账号库恢复。等待两个 Task 退出可阻断迟到的 AI / GitHub 回写。
    func resetForAccountChange() async {
        generation &+= 1
        runTask?.cancel()
        applyTask?.cancel()
        let runningTask = runTask
        let applyingTask = applyTask
        await runningTask?.value
        await applyingTask?.value
        runTask = nil
        applyTask = nil
        resetToIdle()
    }

    /// 恢复当前账号尚未处理完的人工分组草稿。queued 保留为待继续，analyzing/applying
    /// 收口为可重试失败；此方法绝不启动 Worker 或 GitHub mutation。
    func restoreDraftIfNeeded() async {
        guard mode == .idle, jobs.isEmpty, let draftRepository else { return }
        do {
            guard let draft = try await draftRepository.loadDraft(kind: .githubStarLists) else { return }
            let header = try AIOrganizationDraftJSON.decode(
                GitHubStarListAIOrganizationDraftHeader.self,
                from: draft.headerJSON
            )
            let snapshots = try draft.items.map {
                try AIOrganizationDraftJSON.decode(
                    GitHubStarListAIOrganizationDraftItem.self,
                    from: $0.payloadJSON
                )
            }
            guard !snapshots.isEmpty else {
                try await draftRepository.deleteDraft(draftID: draft.id, kind: .githubStarLists)
                return
            }

            activeDraftID = draft.id
            isDraftCreated = true
            mode = .manual
            availableLists = header.availableLists
            rulesByListID = Dictionary(uniqueKeysWithValues: header.rules.map { ($0.listId, $0) })
            membershipCountByListID = header.membershipCountByListID
            preparedRepositoryCount = header.preparedRepositoryCount
            ungroupedRepositoryCount = header.ungroupedRepositoryCount
            preparedAnalysisRepositoryCount = header.preparedAnalysisRepositoryCount
            preparedAutomaticallyIgnoredRepoIDs = header.preparedAutomaticallyIgnoredRepoIDs
            manualAutomaticThreshold = header.manualAutomaticThreshold
            jobs = snapshots.map { $0.restoredJob() }
            preparedRepos = snapshots.map(\.repo)
            existingListIDsByRepo = Dictionary(uniqueKeysWithValues: snapshots.map {
                ($0.repo.id, $0.existingListIDs)
            })
            selectedListIDsByRepo = Dictionary(uniqueKeysWithValues: snapshots.map {
                ($0.repo.id, $0.selectedListIDs)
            })
            selectedRepoIDsForBulkApply = Set(
                snapshots.filter(\.isSelectedForBulkApply).map { $0.repo.id }
            )
            editedListIDsByRepo = Dictionary(uniqueKeysWithValues: snapshots.compactMap { snapshot in
                snapshot.editedListIDs.map { (snapshot.repo.id, $0) }
            })
            ignoredRepoIDs = Set(snapshots.filter(\.isIgnored).map { $0.repo.id })
            hasPreparedManualContext = true
            isRunning = false
            isPaused = false
            isApplying = false
            contextErrorMessage = nil
            activeRunRepoIDs = []
            rebuildRunQueueState(eligibleRepoIDs: [])
            rateLimitCooldownUntil = nil

            for job in jobs where job.status == .failed || {
                if case .failed = job.applyState { return true }
                return false
            }() {
                try await persistJob(repoID: job.id)
            }
            if isManualSessionResolved {
                try await draftRepository.deleteDraft(draftID: draft.id, kind: .githubStarLists)
                resetToIdle()
            }
        } catch {
            AppLog.database.error("[githubListGrouping] restore draft failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func discardManualSession() {
        deleteActiveDraft()
        stopAnalysis()
        applyTask?.cancel()
        applyTask = nil
        resetToIdle()
    }

    /// 结果在窗口仍打开时保留供用户复查；关闭窗口或再次打开入口时才结束已完全收口的会话。
    @discardableResult
    func finishManualSessionIfResolved() -> Bool {
        guard isManualSessionResolved else { return false }
        deleteActiveDraft()
        resetToIdle()
        return true
    }

    /// 所有窗口关闭路径共用同一个出口：空开始页释放上下文，未解决任务继续保留。
    func releaseManualSessionOnWindowDismiss() {
        if finishManualSessionIfResolved() { return }
        releaseManualContextIfUnused()
    }

    /// 只准备了上下文但没有启动分析时，Sheet 关闭应释放人工模式，让后台自动分组继续工作。
    /// 已有任务或结果时必须保留会话，用户下次打开才能从原进度继续审核。
    func releaseManualContextIfUnused() {
        guard mode == .manual, jobs.isEmpty, !isRunning, !isApplying else { return }
        resetToIdle()
    }

    func toggleSelection(repoID: Int64, listID: String) {
        if jobs.first(where: { $0.id == repoID })?.isApplied == true
            || editedListIDsByRepo[repoID] != nil {
            toggleAppliedMembership(repoID: repoID, listID: listID)
            return
        }
        guard mode == .manual,
              availableLists.contains(where: { $0.id == listID }),
              !(existingListIDsByRepo[repoID] ?? []).contains(listID)
        else { return }
        var selected = selectedListIDsByRepo[repoID] ?? []
        if selected.contains(listID) {
            selected.remove(listID)
        } else {
            selected.insert(listID)
        }
        selectedListIDsByRepo[repoID] = selected
        if selected.isEmpty {
            selectedRepoIDsForBulkApply.remove(repoID)
        }
        ignoredRepoIDs.remove(repoID)
        resetApplyStateForNewReview(repoID: repoID)
        schedulePersistJob(repoID: repoID)
    }

    func selectAllSuggestions(repoID: Int64) {
        guard let job = jobs.first(where: { $0.id == repoID }) else { return }
        let current = existingListIDsByRepo[repoID] ?? []
        selectedListIDsByRepo[repoID] = Set(job.suggestions.map(\.listId)).subtracting(current)
        if !(selectedListIDsByRepo[repoID] ?? []).isEmpty {
            selectedRepoIDsForBulkApply.insert(repoID)
        }
        ignoredRepoIDs.remove(repoID)
        resetApplyStateForNewReview(repoID: repoID)
        schedulePersistJob(repoID: repoID)
    }

    func clearSelection(repoID: Int64) {
        if jobs.first(where: { $0.id == repoID })?.isApplied == true
            || editedListIDsByRepo[repoID] != nil {
            clearAppliedMemberships(repoID: repoID)
            return
        }
        selectedListIDsByRepo[repoID] = []
        selectedRepoIDsForBulkApply.remove(repoID)
        resetApplyStateForNewReview(repoID: repoID)
        schedulePersistJob(repoID: repoID)
    }

    func ignore(repoID: Int64) {
        selectedListIDsByRepo[repoID] = []
        selectedRepoIDsForBulkApply.remove(repoID)
        ignoredRepoIDs.insert(repoID)
        resetApplyStateForNewReview(repoID: repoID)
        schedulePersistJob(repoID: repoID)
    }

    /// 已应用行编辑的是最终 membership，因此已有分组也允许取消勾选。
    func toggleAppliedMembership(repoID: Int64, listID: String) {
        guard mode == .manual,
              availableLists.contains(where: { $0.id == listID }),
              let job = jobs.first(where: { $0.id == repoID }),
              job.isApplied || editedListIDsByRepo[repoID] != nil,
              job.applyState != .applying
        else { return }
        var edited = editedListIDsByRepo[repoID] ?? existingListIDsByRepo[repoID] ?? []
        if edited.contains(listID) {
            edited.remove(listID)
        } else {
            edited.insert(listID)
        }
        editedListIDsByRepo[repoID] = edited
        schedulePersistJob(repoID: repoID)
    }

    func clearAppliedMemberships(repoID: Int64) {
        guard jobs.first(where: { $0.id == repoID })?.isApplied == true
            || editedListIDsByRepo[repoID] != nil
        else { return }
        editedListIDsByRepo[repoID] = []
        schedulePersistJob(repoID: repoID)
    }

    func discardAppliedMembershipChanges(repoID: Int64) {
        editedListIDsByRepo.removeValue(forKey: repoID)
        schedulePersistJob(repoID: repoID)
    }

    func applyMembershipChanges(repoID: Int64) {
        guard mode == .manual,
              !isApplying,
              let job = jobs.first(where: { $0.id == repoID }),
              let desiredListIDs = editedListIDsByRepo[repoID],
              desiredListIDs != (existingListIDsByRepo[repoID] ?? [])
        else { return }
        isApplying = true
        applyTask = Task { [weak self] in
            guard let self else { return }
            await self.applyMembershipRequests([
                GitHubStarListMembershipApplyRequest(
                    repo: job.repo,
                    desiredListIDs: desiredListIDs
                )
            ])
            self.isApplying = false
            self.applyTask = nil
        }
    }

    func applyReview(repoID: Int64) {
        if editedListIDsByRepo[repoID] != nil {
            applyMembershipChanges(repoID: repoID)
        } else {
            applySelected(repoIDs: [repoID])
        }
    }

    /// 持久化自动忽略只有显式重试才解除；解除后重新分析，而不是直接重放旧 mutation。
    func retryAutomaticallyIgnored(repoID: Int64) async {
        await retryAutomaticallyIgnored(repoIDs: [repoID])
    }

    func retryAllAutomaticallyIgnored() async {
        let repoIDs = Set(jobs.compactMap { job -> Int64? in
            job.automaticallyIgnoredFailure == nil ? nil : job.id
        })
        await retryAutomaticallyIgnored(repoIDs: repoIDs)
    }

    func applySelected(repoIDs: Set<Int64>? = nil) {
        guard mode == .manual, !isApplying else { return }
        let targetRepoIDs = repoIDs ?? selectedRepoIDsForBulkApply
        let requests = jobs.compactMap { job -> GitHubStarListMembershipApplyRequest? in
            guard targetRepoIDs.contains(job.id),
                  !(selectedListIDsByRepo[job.id] ?? []).isEmpty
            else { return nil }
            return GitHubStarListMembershipApplyRequest(repo: job.repo, desiredListIDs: nil)
        }
        guard !requests.isEmpty else { return }

        isApplying = true
        applyTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshMembershipsBeforeApply()
            await self.applyMembershipRequests(requests)
            self.isApplying = false
            self.applyTask = nil
        }
    }

    func toggleRepoForBulkApply(repoID: Int64) {
        guard isRepoSelectableForBulkApply(repoID: repoID) else { return }
        if selectedRepoIDsForBulkApply.contains(repoID) {
            selectedRepoIDsForBulkApply.remove(repoID)
        } else {
            selectedRepoIDsForBulkApply.insert(repoID)
        }
        schedulePersistJob(repoID: repoID)
    }

    func selectAllReposForBulkApply() {
        selectedRepoIDsForBulkApply = Set(jobs.compactMap { job in
            isRepoSelectableForBulkApply(repoID: job.id) ? job.id : nil
        })
        schedulePersistJobs(repoIDs: Set(jobs.map(\.id)))
    }

    func clearRepoSelectionForBulkApply() {
        selectedRepoIDsForBulkApply = []
        schedulePersistJobs(repoIDs: Set(jobs.map(\.id)))
    }

    var selectableRepoCountForBulkApply: Int {
        jobs.count { isRepoSelectableForBulkApply(repoID: $0.id) }
    }

    var selectedListCountForBulkApply: Int {
        selectedRepoIDsForBulkApply.reduce(into: Set<String>()) { result, repoID in
            result.formUnion(selectedListIDsByRepo[repoID] ?? [])
        }.count
    }

    private func isRepoSelectableForBulkApply(repoID: Int64) -> Bool {
        guard mode == .manual,
              !ignoredRepoIDs.contains(repoID),
              let job = jobs.first(where: { $0.id == repoID }),
              job.status == .completed,
              !(selectedListIDsByRepo[repoID] ?? []).isEmpty
        else { return false }
        switch job.applyState {
        case .idle, .failed:
            return true
        case .applying, .applied, .ignored:
            return false
        }
    }

    // MARK: 非“待确认”Tab 的批量选择与批量动作

    /// 当前 Tab（无匹配/分析失败/自动忽略/已忽略/应用失败）勾选的仓库。
    /// 与待确认的批量应用选择分开保存：两者的可选集合和批量动作完全不同；
    /// 切换 Tab 时由 Sheet 清空，避免把上一个 Tab 的勾选喂给下一个 Tab 的批量动作。
    private(set) var bulkActionRepoIDs: Set<Int64> = [] {
        didSet { presentationRevision &+= 1 }
    }

    func toggleRepoForBulkAction(repoID: Int64, filter: GitHubStarListAIResultFilter) {
        guard isRepoSelectableForBulkAction(repoID: repoID, filter: filter) else { return }
        if bulkActionRepoIDs.contains(repoID) {
            bulkActionRepoIDs.remove(repoID)
        } else {
            bulkActionRepoIDs.insert(repoID)
        }
    }

    func selectAllReposForBulkAction(filter: GitHubStarListAIResultFilter) {
        bulkActionRepoIDs = Set(jobs.compactMap { job -> Int64? in
            isRepoSelectableForBulkAction(repoID: job.id, filter: filter) ? job.id : nil
        })
    }

    func clearBulkActionSelection() {
        guard !bulkActionRepoIDs.isEmpty else { return }
        bulkActionRepoIDs = []
    }

    /// 可选集合与 Tab 分类一一对应；行渲染先按 Tab 过滤，这里再做一次防御，
    /// 防止状态在渲染后变化导致把不匹配的仓库喂给批量动作。
    private func isRepoSelectableForBulkAction(
        repoID: Int64,
        filter: GitHubStarListAIResultFilter
    ) -> Bool {
        guard mode == .manual, let job = jobs.first(where: { $0.id == repoID }) else { return false }
        switch filter {
        case .analysisFailed:
            return job.status == .failed
        case .automaticallyIgnored:
            if case .ignored = job.applyState { return true }
            return false
        case .applyFailed:
            if case .failed = job.applyState { return true }
            return false
        case .noMatch:
            guard job.status == .completed, case .idle = job.applyState else { return false }
            return Set(job.suggestions.map(\.listId))
                .isDisjoint(with: existingListIDsByRepo[job.id] ?? [])
        case .ignored:
            return ignoredRepoIDs.contains(job.id)
        case .actionable, .all, .suggestions, .applied:
            // 待确认沿用 selectedRepoIDsForBulkApply；待处理和已应用不参与批量选择。
            return false
        }
    }

    /// 底栏批量动作：按当前 Tab 语义消费勾选集合，执行后清空勾选。
    func applyBulkAction(filter: GitHubStarListAIResultFilter) {
        let selectedRepoIDs = bulkActionRepoIDs
        clearBulkActionSelection()
        switch filter {
        case .analysisFailed:
            retryAnalysisFailures(repoIDs: selectedRepoIDs)
        case .applyFailed:
            retryApplyFailures(repoIDs: selectedRepoIDs)
        case .noMatch:
            ignore(repoIDs: selectedRepoIDs)
        case .ignored:
            unignore(repoIDs: selectedRepoIDs)
        case .automaticallyIgnored, .actionable, .all, .suggestions, .applied:
            // 自动忽略重试需要异步清库，走 retryAutomaticallyIgnored(repoIDs:)；
            // 其余 Tab 没有批量动作。
            break
        }
    }

    func ignore(repoIDs: Set<Int64>) {
        let targets = ignoredRepoIDs.union(repoIDs)
        guard targets != ignoredRepoIDs else { return }
        ignoredRepoIDs = targets
        schedulePersistJobs(repoIDs: repoIDs)
    }

    /// 取消用户忽略；仓库回到忽略前的状态（通常是无匹配或待确认）。
    func unignore(repoIDs: Set<Int64>) {
        let targets = ignoredRepoIDs.subtracting(repoIDs)
        guard targets != ignoredRepoIDs else { return }
        ignoredRepoIDs = targets
        schedulePersistJobs(repoIDs: repoIDs)
    }

    func retryApply(repoID: Int64) {
        guard mode == .manual,
              !isApplying,
              let job = jobs.first(where: { $0.id == repoID }),
              case .failed(let failure) = job.applyState,
              failure.isRetryable
        else { return }
        isApplying = true
        applyTask = Task { [weak self] in
            guard let self else { return }
            if let desiredListIDs = self.editedListIDsByRepo[repoID] {
                await self.applyMembershipRequests([
                    GitHubStarListMembershipApplyRequest(
                        repo: job.repo,
                        desiredListIDs: desiredListIDs
                    )
                ])
            } else {
                await self.refreshMembershipsBeforeApply()
                await self.applyMembershipRequests([
                    GitHubStarListMembershipApplyRequest(repo: job.repo, desiredListIDs: nil)
                ])
            }
            self.isApplying = false
            self.applyTask = nil
        }
    }

    func retryAllRecoverableApplyFailures() {
        retryApplyFailures(repoIDs: nil)
    }

    /// 显式重试把本地分组回写 GitHub；若组织仍受限，服务层会保留本地覆盖而不丢失结果。
    func retryLocalMembershipSync(repoID: Int64) {
        guard mode == .manual,
              !isApplying,
              let job = jobs.first(where: { $0.id == repoID }),
              job.isLocallyApplied
        else { return }

        isApplying = true
        applicationProgress = .init(processedRepositoryCount: 0, totalRepositoryCount: 1)
        applyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let location = try await self.listService.retryLocalMembership(for: job.repo)
                if let latestIndex = self.jobs.firstIndex(where: { $0.id == repoID }) {
                    self.jobs[latestIndex].isLocallyApplied = location == .local
                }
                await self.persistJobBestEffort(repoID: repoID)
                self.recordMembershipChange()
            } catch {
                // 本地覆盖仍然有效；这里只反馈远端重试失败，不能把已应用状态降级为失败。
                self.contextErrorMessage = error.localizedDescription
            }
            if !Task.isCancelled {
                self.applicationProgress = .init(processedRepositoryCount: 1, totalRepositoryCount: 1)
            }
            self.flushGroupingDataChangeNotifications()
            self.isApplying = false
            self.applyTask = nil
        }
    }

    /// 按选中子集重试应用失败；`repoIDs` 为空集合视为无可重试目标，`nil` 表示全部可重试项。
    func retryApplyFailures(repoIDs: Set<Int64>?) {
        guard mode == .manual, !isApplying else { return }
        let retryJobs = jobs.filter { job in
            guard case .failed(let failure) = job.applyState, failure.isRetryable else { return false }
            return repoIDs.map { $0.contains(job.id) } ?? true
        }
        guard !retryJobs.isEmpty else { return }

        isApplying = true
        applyTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshMembershipsBeforeApply()
            let requests = retryJobs.map { job in
                GitHubStarListMembershipApplyRequest(
                    repo: job.repo,
                    desiredListIDs: self.editedListIDsByRepo[job.id]
                )
            }
            await self.applyMembershipRequests(requests)
            self.isApplying = false
            self.applyTask = nil
        }
    }

    /// 批量重试自动忽略仓库；底栏批量动作与「重试全部」共用，选中子集由 `repoIDs` 指定。
    func retryAutomaticallyIgnored(repoIDs: Set<Int64>) async {
        guard mode == .manual, canRetryFailedItems, !repoIDs.isEmpty else { return }
        let retryRepos = jobs.compactMap { job -> Repo? in
            guard repoIDs.contains(job.id), job.automaticallyIgnoredFailure != nil else { return nil }
            return job.repo
        }
        guard !retryRepos.isEmpty else { return }
        do {
            for repo in retryRepos {
                try await listService.clearAIAutoIgnored(repoID: repo.id)
            }
        } catch {
            contextErrorMessage = error.localizedDescription
            return
        }
        onAutoIgnoredReposChanged?()
        preparedAutomaticallyIgnoredRepoIDs.subtract(retryRepos.map(\.id))
        preparedAnalysisRepositoryCount += retryRepos.count
        let retryRepoIDs = Set(retryRepos.map(\.id))
        for repo in retryRepos {
            guard let index = jobs.firstIndex(where: { $0.id == repo.id }) else { continue }
            jobs[index].isExcludedFromAnalysis = false
            jobs[index].applyState = .idle
            jobs[index].suggestions = []
            jobs[index].finishedAt = nil
        }
        schedulePersistJobs(repoIDs: retryRepoIDs)
        if isRunning {
            requeueFailedItemsDuringPause(repoIDs: retryRepoIDs)
        } else {
            beginAnalysis(
                repos: retryRepos,
                candidates: candidateContexts,
                existingMemberships: existingListIDsByRepo,
                mode: .manual,
                automaticThreshold: manualAutomaticThreshold,
                replaceJobs: false
            )
        }
    }

    private func beginAnalysis(
        repos: [Repo],
        candidates: [GitHubStarListAIContext],
        existingMemberships: [Int64: Set<String>],
        mode: GitHubStarListAIGroupingSessionMode,
        automaticThreshold: Double?,
        replaceJobs: Bool = true,
        automaticallyIgnoredRepoIDs: Set<Int64> = []
    ) {
        let repos = repos.filter { $0.accessState == .accessible }
        guard !repos.isEmpty else { return }
        generation &+= 1
        let currentGeneration = generation
        runTask?.cancel()
        self.mode = mode
        isRunning = true
        isPaused = false
        activeRunRepoIDs = Set(repos.map(\.id))
        contextErrorMessage = nil
        if replaceJobs {
            rateLimitCooldownUntil = nil
            jobs = repos.map { repo in
                guard automaticallyIgnoredRepoIDs.contains(repo.id) else {
                    return GitHubStarListAIGroupingJob(repo: repo)
                }
                return GitHubStarListAIGroupingJob(
                    repo: repo,
                    status: .completed,
                    applyState: .ignored(Self.organizationOAuthRestrictionFailure),
                    finishedAt: .now,
                    isExcludedFromAnalysis: true
                )
            }
            selectedListIDsByRepo = [:]
            selectedRepoIDsForBulkApply = []
            editedListIDsByRepo = [:]
            ignoredRepoIDs = []
        } else {
            let retryIDs = Set(repos.map(\.id))
            for index in jobs.indices where retryIDs.contains(jobs[index].id) {
                jobs[index].status = .queued
                jobs[index].analysisFailure = nil
            }
        }
        rebuildRunQueueState(eligibleRepoIDs: activeRunRepoIDs)

        runTask = Task { [weak self] in
            guard let self else { return }
            guard await self.prepareDraftForRun() else {
                self.isRunning = false
                self.runTask = nil
                return
            }
            await self.runAnalysis(
                repos: repos,
                candidates: candidates,
                existingMemberships: existingMemberships,
                automaticThreshold: automaticThreshold,
                generation: currentGeneration
            )
        }
    }

    private func runAnalysis(
        repos: [Repo],
        candidates: [GitHubStarListAIContext],
        existingMemberships: [Int64: Set<String>],
        automaticThreshold: Double?,
        generation: UInt64
    ) async {
        let reposByID = Dictionary(uniqueKeysWithValues: repos.map { ($0.id, $0) })
        let listNamesByID = Dictionary(uniqueKeysWithValues: availableLists.map { ($0.id, $0.name) })

        // 只创建五个长期 Worker。领取动作在 MainActor 上原子完成，因此同一仓库不会被重复消费；
        // 网络 await 期间 MainActor 会让出执行权，五个请求仍能并行在途。
        await withTaskGroup(of: Void.self) { group in
            for workerIndex in 0..<Self.defaultConcurrency {
                group.addTask { [weak self] in
                    await self?.runWorker(
                        index: workerIndex,
                        reposByID: reposByID,
                        candidates: candidates,
                        existingMemberships: existingMemberships,
                        listNamesByID: listNamesByID,
                        automaticThreshold: automaticThreshold,
                        generation: generation
                    )
                }
            }
            await group.waitForAll()
        }

        // 自动确认会在五个分析 Worker 内完成 mutation；必须等所有 Worker 收口后只刷新一次 UI。
        flushGroupingDataChangeNotifications()
        guard generation == self.generation, !Task.isCancelled else { return }
        isRunning = false
        runTask = nil
        if mode == .automatic {
            if let automaticConfigurationFingerprint, !automaticDeferredRepoIDs.isEmpty {
                onAutomaticSuggestionsDeferred?(
                    automaticConfigurationFingerprint,
                    automaticDeferredRepoIDs
                )
            }
            resetToIdle()
        }
    }

    /// Worker 每次只领取一个仓库；该仓库完成后立即回写，再领取下一项。
    /// 这保证慢请求只阻塞自己的 Worker，不会让同一批次的其它仓库等待统一收口。
    private func runWorker(
        index workerIndex: Int,
        reposByID: [Int64: Repo],
        candidates: [GitHubStarListAIContext],
        existingMemberships: [Int64: Set<String>],
        listNamesByID: [String: String],
        automaticThreshold: Double?,
        generation: UInt64
    ) async {
        while !Task.isCancelled, generation == self.generation {
            guard queuedRunJobCount > 0 else { return }
            if isPaused {
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            if workerIndex >= activeConcurrency {
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }

            guard let repo = claimNextRepo(from: reposByID) else { return }
            await processClaimedRepo(
                repo,
                candidates: candidates,
                existingMemberships: existingMemberships,
                listNamesByID: listNamesByID,
                automaticThreshold: automaticThreshold,
                generation: generation
            )
            // 每完成一个仓库就让出 MainActor，让观察层有机会立即刷新该行状态。
            await Task.yield()
        }
    }

    /// MainActor 串行执行领取与状态切换，相当于队列的原子 pop。
    private func claimNextRepo(from reposByID: [Int64: Repo]) -> Repo? {
        while nextQueuedJobIndex < jobs.count {
            let index = nextQueuedJobIndex
            nextQueuedJobIndex += 1
            guard jobs[index].status == .queued,
                  let repo = reposByID[jobs[index].id]
            else { continue }
            jobs[index].status = .analyzing
            queuedRunJobCount -= 1
            return repo
        }
        return nil
    }

    /// 新批次或暂停态重新入队时一次性重建索引；正常领取阶段只移动游标，整体为 O(n)。
    private func rebuildRunQueueState(eligibleRepoIDs: Set<Int64>) {
        jobIndexByRepoID = Dictionary(uniqueKeysWithValues: jobs.enumerated().map { ($0.element.id, $0.offset) })
        nextQueuedJobIndex = jobs.firstIndex {
            $0.status == .queued && eligibleRepoIDs.contains($0.id)
        } ?? jobs.endIndex
        queuedRunJobCount = jobs.count {
            $0.status == .queued && eligibleRepoIDs.contains($0.id)
        }
    }

    private func processClaimedRepo(
        _ repo: Repo,
        candidates: [GitHubStarListAIContext],
        existingMemberships: [Int64: Set<String>],
        listNamesByID: [String: String],
        automaticThreshold: Double?,
        generation: UInt64
    ) async {
        do {
            // 先记录 analyzing，再请求 AI。强退恢复时据此转成中断失败，绝不自动重复调用。
            try await persistJob(repoID: repo.id)
            let current = try await repoRepository.findById(repo.id) ?? repo
            guard current.accessState == .accessible else { throw NetworkError.notFound }
            let existingListNames = (existingMemberships[repo.id] ?? [])
                .compactMap { listNamesByID[$0] }
                .sorted()
            let results = try await insightService.generateGitHubListSuggestions(
                for: [current],
                candidates: candidates,
                existingListIDsByRepo: existingMemberships,
                // 名称只随仓库 payload 交给模型作为分类参考，不改变候选集与审核流程。
                existingListNamesByRepo: [repo.id: existingListNames]
            )
            try Task.checkCancellation()
            guard generation == self.generation else { return }
            await integrate(
                .success(repos: [repo], results: results),
                automaticThreshold: automaticThreshold
            )
            if generation == self.generation, !Task.isCancelled {
                billingAlerts?.resolve(kind: .grouping, repoID: repo.id)
            }
        } catch {
            guard generation == self.generation,
                  !Task.isCancelled,
                  !(error is CancellationError)
            else { return }
            if isRateLimited(error) {
                rateLimitCooldownUntil = .now.addingTimeInterval(Self.rateLimitCooldown)
            }
            await integrate(
                .failure(repos: [repo], error: BatchAIFailure(error: error)),
                automaticThreshold: automaticThreshold
            )
            if generation == self.generation {
                billingAlerts?.record(error, kind: .grouping, repo: repo)
            }
        }
    }

    private var activeConcurrency: Int {
        guard let cooldownUntil = rateLimitCooldownUntil, cooldownUntil > .now else {
            return Self.defaultConcurrency
        }
        return 1
    }

    private func isRateLimited(_ error: Error) -> Bool {
        if let aiError = error as? AIClientError, case .rateLimited = aiError {
            return true
        }
        return (error as? TypeSafeClientError)?.isRateLimitLike == true
    }

    private func integrate(
        _ outcome: AnalysisOutcome,
        automaticThreshold: Double?
    ) async {
        switch outcome {
        case .success(let repos, let results):
            for repo in repos {
                guard let index = jobIndexByRepoID[repo.id] else { continue }
                // Provider 返回完整概率；自动应用先按用户阈值判断，审核页再收敛为高价值 Top 结果。
                // 这样 0.50...0.55 的合法自动阈值不会被 Jev Service 提前吞掉。
                let evaluatedSuggestions = results[repo.id] ?? []
                let approved = automaticThreshold.map { threshold in
                    GitHubStarListAISuggestionPolicy.automaticSuggestions(
                        from: evaluatedSuggestions,
                        candidates: candidateContexts,
                        confidenceThreshold: threshold
                    )
                } ?? []
                let suggestions = GitHubStarListAISuggestionPolicy.reviewSuggestions(
                    from: evaluatedSuggestions,
                    requiredListIDs: Set(approved.map(\.listId))
                )
                jobs[index].suggestions = suggestions
                jobs[index].status = .completed
                jobs[index].analysisFailure = nil
                jobs[index].finishedAt = .now

                if automaticThreshold != nil {
                    selectedListIDsByRepo[repo.id] = Set(approved.map(\.listId))
                    if !approved.isEmpty {
                        await applyOne(repo: repo, allowAutomaticRetry: true)
                    } else if mode == .manual,
                              let closestToThreshold = suggestions.max(by: { $0.confidence < $1.confidence }) {
                        // 人工窗口开启自动确认时，全部建议低于阈值不能变成“零选择”。预选最接近
                        // 阈值的一项，用户可逐仓调整，也可直接使用底栏批量应用。
                        selectedListIDsByRepo[repo.id] = [closestToThreshold.listId]
                        selectedRepoIDsForBulkApply.insert(repo.id)
                    } else if mode == .automatic,
                              automaticConfigurationFingerprint != nil {
                        // 无匹配或低于阈值都已完成本规则下的判断；继续保持未分组，但不要
                        // 在下一次后台触发时无限重复。人工自动确认不写这份后台进度。
                        automaticDeferredRepoIDs.insert(repo.id)
                    }
                } else {
                    // 每次都从当前 membership 派生默认选择，关闭再开不会把已应用关系重新选中。
                    let current = existingListIDsByRepo[repo.id] ?? []
                    selectedListIDsByRepo[repo.id] = Set(suggestions.map(\.listId)).subtracting(current)
                    if !(selectedListIDsByRepo[repo.id] ?? []).isEmpty {
                        selectedRepoIDsForBulkApply.insert(repo.id)
                    }
                }
                await persistJobBestEffort(repoID: repo.id)
            }
        case .failure(let repos, let failure):
            let cancelled = if case .cancelled = failure { true } else { Task.isCancelled }
            for repo in repos {
                guard let index = jobIndexByRepoID[repo.id] else { continue }
                jobs[index].status = cancelled ? .stopped : .failed
                jobs[index].analysisFailure = cancelled ? nil : failure
                jobs[index].finishedAt = .now
                await persistJobBestEffort(repoID: repo.id)
            }
        }
    }

    private func refreshMembershipsBeforeApply() async {
        do {
            let latest = try await listService.allListAssignments()
            existingListIDsByRepo = latest.mapValues { Set($0.map(\.id)) }
        } catch {
            AppLog.network.error("GitHub star list AI membership refresh failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 三条固定 lane 并发执行不同 owner 的 GitHub mutation；同一 owner 放在同一批次顺序处理。
    /// 这样既减少大批量串行等待，也不会在首个组织限制返回前并发发出多条已知必败请求。
    private func applyMembershipRequests(
        _ requests: [GitHubStarListMembershipApplyRequest]
    ) async {
        guard !requests.isEmpty else { return }

        applicationProgress = .init(processedRepositoryCount: 0, totalRepositoryCount: requests.count)

        var ownerOrder: [String] = []
        var requestsByOwner: [String: [GitHubStarListMembershipApplyRequest]] = [:]
        for request in requests {
            let ownerKey = request.repo.owner
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if requestsByOwner[ownerKey] == nil {
                ownerOrder.append(ownerKey)
            }
            requestsByOwner[ownerKey, default: []].append(request)
        }
        let ownerBatches = ownerOrder.compactMap { requestsByOwner[$0] }

        var lanes = Array(
            repeating: [[GitHubStarListMembershipApplyRequest]](),
            count: Self.membershipApplyConcurrency
        )
        for (index, batch) in ownerBatches.enumerated() {
            lanes[index % Self.membershipApplyConcurrency].append(batch)
        }
        let firstBatches = lanes[0]
        let secondBatches = lanes[1]
        let thirdBatches = lanes[2]

        // 与同步服务保持固定 lane，避开 Swift 6 对 MainActor TaskGroup closure 的 region isolation 误报。
        async let firstLane: Void = applyMembershipRequestBatches(firstBatches)
        async let secondLane: Void = applyMembershipRequestBatches(secondBatches)
        async let thirdLane: Void = applyMembershipRequestBatches(thirdBatches)
        _ = await (firstLane, secondLane, thirdLane)
        flushGroupingDataChangeNotifications()
    }

    private func applyMembershipRequestBatches(
        _ batches: [[GitHubStarListMembershipApplyRequest]]
    ) async {
        for batch in batches {
            guard !Task.isCancelled else { break }
            for request in batch {
                guard !Task.isCancelled else { break }
                if let desiredListIDs = request.desiredListIDs {
                    await applyExactMemberships(
                        repo: request.repo,
                        desiredListIDs: desiredListIDs,
                        allowAutomaticRetry: true
                    )
                } else {
                    await applyOne(repo: request.repo, allowAutomaticRetry: true)
                }
                // 每个仓库收口后推进一次，包含失败、幂等无变更与跳过；重试次数不重复计数。
                // 取消中的旧 Task 不能给账号切换后新批次的进度加数。
                if !Task.isCancelled, let progress = applicationProgress {
                    applicationProgress = .init(
                        processedRepositoryCount: min(progress.processedRepositoryCount + 1, progress.totalRepositoryCount),
                        totalRepositoryCount: progress.totalRepositoryCount
                    )
                }
            }
        }
    }

    private func recordMembershipChange() {
        hasPendingMembershipChangeNotification = true
    }

    private func recordAutoIgnoredReposChange() {
        hasPendingAutoIgnoredReposChangeNotification = true
    }

    /// 同一批次只发一次刷新信号。membership 刷新会同时读取自动忽略投影，
    /// 因此两类数据都变化时无需再发第二个回调。
    private func flushGroupingDataChangeNotifications() {
        if hasPendingMembershipChangeNotification {
            hasPendingMembershipChangeNotification = false
            hasPendingAutoIgnoredReposChangeNotification = false
            onMembershipsChanged?()
        } else if hasPendingAutoIgnoredReposChangeNotification {
            hasPendingAutoIgnoredReposChangeNotification = false
            onAutoIgnoredReposChanged?()
        }
    }

    private func applyOne(repo: Repo, allowAutomaticRetry: Bool) async {
        guard let index = jobs.firstIndex(where: { $0.id == repo.id }) else { return }
        let current = existingListIDsByRepo[repo.id] ?? []
        let selected = selectedListIDsByRepo[repo.id] ?? []
        let requested = selected.subtracting(current)
        guard !requested.isEmpty else {
            selectedListIDsByRepo[repo.id] = []
            selectedRepoIDsForBulkApply.remove(repo.id)
            // 应用前刷新可能发现目标已经由同步、上一次超时请求或用户手动操作完成。
            // 这是成功的幂等收敛，不应继续保留“应用失败”，否则用户会无限重试。
            let alreadyApplied = selected.intersection(current)
            if !alreadyApplied.isEmpty {
                jobs[index].applyState = .applied(alreadyApplied)
            }
            return
        }
        jobs[index].applyState = .applying
        do {
            try await persistJob(repoID: repo.id)
        } catch {
            jobs[index].applyState = .failed(.init(kind: .permanent, detail: error.localizedDescription))
            return
        }

        let maximumAttempts = allowAutomaticRetry ? 3 : 1
        var lastFailure: GitHubStarListAIApplyFailure?
        for attempt in 1...maximumAttempts {
            do {
                let writeResult = try await listService.addRepo(repo, toLists: requested)
                let added = writeResult.changedListIDs
                // `addRepo` 返回空集合既可能是“远端无需新增”，也可能是应用前本地仓储
                // 已由同步刷新到目标 membership。两种情况都应把本轮请求视为已确认，
                // 否则会出现 UI 显示已应用、会话内 current groups 却仍缺失的假状态。
                let confirmed = added.isEmpty ? requested : added
                existingListIDsByRepo[repo.id] = current.union(confirmed)
                selectedListIDsByRepo[repo.id] = []
                selectedRepoIDsForBulkApply.remove(repo.id)
                await clearPersistedAutoIgnore(repoID: repo.id)
                if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
                    jobs[latestIndex].applyState = .applied(confirmed)
                    jobs[latestIndex].isLocallyApplied = writeResult.location == .local
                }
                await persistJobBestEffort(repoID: repo.id)
                recordMembershipChange()
                return
            } catch {
                let failure = GitHubStarListAIApplyFailure.classify(error)
                if failure.shouldAutomaticallyIgnore {
                    // 组织限制作用于整个仓库，不区分目标 List。清空该仓库的全部选择并记录终态，
                    // 让批处理继续，同时保留原因供“全部”筛选审计。
                    selectedListIDsByRepo[repo.id] = []
                    selectedRepoIDsForBulkApply.remove(repo.id)
                    await persistAutoIgnore(repoID: repo.id)
                    if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
                        jobs[latestIndex].applyState = .ignored(failure)
                    }
                    await persistJobBestEffort(repoID: repo.id)
                    return
                }
                lastFailure = failure
                guard failure.isRetryable, attempt < maximumAttempts, !Task.isCancelled else { break }
                // 仅网络/5xx/限流做短退避；认证和永久 4xx 立即交给用户处理。
                try? await Task.sleep(for: .milliseconds(Int64(attempt * 600)))
            }
        }

        if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
            jobs[latestIndex].applyState = .failed(
                lastFailure ?? GitHubStarListAIApplyFailure(kind: .permanent, detail: nil)
            )
        }
        await persistJobBestEffort(repoID: repo.id)
    }

    /// 已应用结果编辑走完整集合替换，既能新增也能移除；失败分类与首次应用保持一致。
    private func applyExactMemberships(
        repo: Repo,
        desiredListIDs: Set<String>,
        allowAutomaticRetry: Bool
    ) async {
        guard let index = jobs.firstIndex(where: { $0.id == repo.id }) else { return }
        jobs[index].applyState = .applying
        do {
            try await persistJob(repoID: repo.id)
        } catch {
            jobs[index].applyState = .failed(.init(kind: .permanent, detail: error.localizedDescription))
            return
        }
        let maximumAttempts = allowAutomaticRetry ? 3 : 1
        var lastFailure: GitHubStarListAIApplyFailure?

        for attempt in 1...maximumAttempts {
            do {
                let location = try await listService.setLists(for: repo, listIDs: desiredListIDs)
                existingListIDsByRepo[repo.id] = desiredListIDs
                editedListIDsByRepo.removeValue(forKey: repo.id)
                await clearPersistedAutoIgnore(repoID: repo.id)
                if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
                    jobs[latestIndex].applyState = .applied(desiredListIDs)
                    jobs[latestIndex].isLocallyApplied = location == .local
                }
                await persistJobBestEffort(repoID: repo.id)
                recordMembershipChange()
                return
            } catch {
                let failure = GitHubStarListAIApplyFailure.classify(error)
                if failure.shouldAutomaticallyIgnore {
                    await persistAutoIgnore(repoID: repo.id)
                    if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
                        jobs[latestIndex].applyState = .ignored(failure)
                    }
                    await persistJobBestEffort(repoID: repo.id)
                    return
                }
                lastFailure = failure
                guard failure.isRetryable, attempt < maximumAttempts, !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(Int64(attempt * 600)))
            }
        }

        if let latestIndex = jobs.firstIndex(where: { $0.id == repo.id }) {
            jobs[latestIndex].applyState = .failed(
                lastFailure ?? GitHubStarListAIApplyFailure(kind: .permanent, detail: nil)
            )
        }
        await persistJobBestEffort(repoID: repo.id)
    }

    private func persistAutoIgnore(repoID: Int64) async {
        do {
            try await listService.markAIAutoIgnored(
                repoID: repoID,
                reason: .organizationOAuthRestriction
            )
            preparedAutomaticallyIgnoredRepoIDs.insert(repoID)
            recordAutoIgnoredReposChange()
        } catch {
            // 远端限制已经发生，本轮仍必须收敛成忽略；持久化失败只影响跨轮次去重。
            AppLog.database.error("[githubListGrouping] persist auto-ignore failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func clearPersistedAutoIgnore(repoID: Int64) async {
        guard preparedAutomaticallyIgnoredRepoIDs.contains(repoID) else { return }
        do {
            try await listService.clearAIAutoIgnored(repoID: repoID)
            preparedAutomaticallyIgnoredRepoIDs.remove(repoID)
        } catch {
            AppLog.database.error("[githubListGrouping] clear auto-ignore failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 人工会话草稿

    private func prepareDraftForRun() async -> Bool {
        guard mode == .manual, !isDraftCreated else { return true }
        guard let draftRepository, let activeDraftID else {
            // 单元测试可继续使用不带数据库的轻量 Session。
            isDraftCreated = true
            return true
        }
        do {
            let header = GitHubStarListAIOrganizationDraftHeader(
                availableLists: availableLists,
                rules: Array(rulesByListID.values),
                membershipCountByListID: membershipCountByListID,
                preparedRepositoryCount: preparedRepositoryCount,
                ungroupedRepositoryCount: ungroupedRepositoryCount,
                preparedAnalysisRepositoryCount: preparedAnalysisRepositoryCount,
                preparedAutomaticallyIgnoredRepoIDs: preparedAutomaticallyIgnoredRepoIDs,
                manualAutomaticThreshold: manualAutomaticThreshold
            )
            let items = try jobs.map { job in
                AIOrganizationDraftItem(
                    repoID: job.id,
                    payloadJSON: try encodedDraftItem(for: job.id)
                )
            }
            try await draftRepository.replaceDraft(AIOrganizationDraft(
                id: activeDraftID,
                kind: .githubStarLists,
                headerJSON: try AIOrganizationDraftJSON.encode(header),
                items: items
            ))
            isDraftCreated = true
            return true
        } catch {
            let failure = BatchAIFailure(error: error)
            for index in jobs.indices where jobs[index].status == .queued {
                jobs[index].status = .failed
                jobs[index].analysisFailure = failure
                jobs[index].finishedAt = .now
            }
            AppLog.database.error("[githubListGrouping] create draft failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func encodedDraftItem(for repoID: Int64) throws -> String {
        guard let job = jobs.first(where: { $0.id == repoID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try AIOrganizationDraftJSON.encode(GitHubStarListAIOrganizationDraftItem(
            job: job,
            existingListIDs: existingListIDsByRepo[repoID] ?? [],
            selectedListIDs: selectedListIDsByRepo[repoID] ?? [],
            isSelectedForBulkApply: selectedRepoIDsForBulkApply.contains(repoID),
            editedListIDs: editedListIDsByRepo[repoID],
            isIgnored: ignoredRepoIDs.contains(repoID)
        ))
    }

    private func persistJob(repoID: Int64) async throws {
        guard mode == .manual,
              isDraftCreated,
              let draftRepository,
              let activeDraftID
        else { return }
        try await draftRepository.upsertItem(
            draftID: activeDraftID,
            kind: .githubStarLists,
            repoID: repoID,
            payloadJSON: try encodedDraftItem(for: repoID)
        )
    }

    private func persistJobBestEffort(repoID: Int64) async {
        do {
            try await persistJob(repoID: repoID)
        } catch {
            AppLog.database.error("[githubListGrouping] save draft item failed: repo=\(repoID, privacy: .public), error=\(error.localizedDescription, privacy: .public)")
        }
    }

    private func schedulePersistJob(repoID: Int64) {
        Task { [weak self] in
            await self?.persistJobBestEffort(repoID: repoID)
        }
    }

    private func schedulePersistJobs(repoIDs: Set<Int64>) {
        guard !repoIDs.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            for repoID in repoIDs {
                await self.persistJobBestEffort(repoID: repoID)
            }
        }
    }

    private func deleteActiveDraft() {
        guard let draftRepository, let activeDraftID, isDraftCreated else { return }
        Task {
            do {
                try await draftRepository.deleteDraft(draftID: activeDraftID, kind: .githubStarLists)
            } catch {
                AppLog.database.error("[githubListGrouping] delete draft failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 用户重新勾选、清空或忽略后，旧的应用结果已经不再描述当前审核计划。
    /// 清回 idle 可避免“绿色已应用/红色失败”覆盖新的待应用选择。
    private func resetApplyStateForNewReview(repoID: Int64) {
        guard let index = jobs.firstIndex(where: { $0.id == repoID }),
              jobs[index].applyState != .applying
        else { return }
        jobs[index].applyState = .idle
    }

    private func resetToIdle() {
        jobs = []
        selectedListIDsByRepo = [:]
        selectedRepoIDsForBulkApply = []
        editedListIDsByRepo = [:]
        ignoredRepoIDs = []
        preparedRepos = []
        preparedRepositoryCount = 0
        ungroupedRepositoryCount = 0
        preparedAnalysisRepositoryCount = 0
        preparedAutomaticallyIgnoredRepoIDs = []
        membershipCountByListID = [:]
        hasPreparedManualContext = false
        availableLists = []
        rulesByListID = [:]
        existingListIDsByRepo = [:]
        activeRunRepoIDs = []
        jobIndexByRepoID = [:]
        nextQueuedJobIndex = 0
        queuedRunJobCount = 0
        rateLimitCooldownUntil = nil
        manualAutomaticThreshold = nil
        automaticConfigurationFingerprint = nil
        automaticDeferredRepoIDs = []
        activeDraftID = nil
        isDraftCreated = false
        hasPendingMembershipChangeNotification = false
        hasPendingAutoIgnoredReposChangeNotification = false
        isRunning = false
        isPaused = false
        isApplying = false
        applicationProgress = nil
        isStartingManual = false
        contextErrorMessage = nil
        mode = .idle
    }
}

private enum AnalysisOutcome: Sendable {
    case success(repos: [Repo], results: [Int64: [GitHubStarListAISuggestion]])
    case failure(repos: [Repo], error: BatchAIFailure)
}
