//
//  GitHubStarListAIGroupingPresentationTests.swift
//  StarcatTests
//
//  验证 AI 仓库分组的窗口关闭优先级、审核列表筛选、去重和 GitHub 应用失败分类。
//

import Foundation
import Testing
@testable import Starcat

@Suite("GitHubStarListAIGroupingPresentation")
struct GitHubStarListAIGroupingPresentationTests {
    private let swiftList = GitHubStarListAIListDisplay(
        id: "swift",
        name: "Swift Tools",
        instruction: "Native Swift developer tools",
        colorHex: "#FF9500"
    )

    @Test("规则编辑中 Esc 只关闭编辑框，返回列表后 Esc 关闭工作区")
    @MainActor
    func escapeClosesTheCurrentLayer() {
        #expect(GitHubStarListAIGroupingSheet.escapeTarget(isPresentingDialog: false, isEditingRule: true) == .ruleEditor)
        #expect(GitHubStarListAIGroupingSheet.escapeTarget(isPresentingDialog: false, isEditingRule: false) == .workspace)
    }

    @Test("子弹窗显示时 Esc 不传给工作区", arguments: [false, true])
    @MainActor
    func escapeStaysInThePresentedDialog(isEditingRule: Bool) {
        #expect(GitHubStarListAIGroupingSheet.escapeTarget(isPresentingDialog: true, isEditingRule: isEditingRule) == nil)
    }

    @Test("待处理、待确认、无匹配和分析失败互不重叠")
    func filtersByReviewStatus() {
        let queued = makeItem(id: 0, status: .queued)
        let suggested = makeItem(id: 1, status: .completed, suggestions: [suggestion])
        let noMatch = makeItem(id: 2, status: .completed)
        let failed = makeItem(id: 3, status: .failed)

        #expect(queued.matches(filter: .actionable, searchText: ""))
        #expect(!queued.matches(filter: .suggestions, searchText: ""))
        #expect(suggested.matches(filter: .suggestions, searchText: ""))
        #expect(!suggested.matches(filter: .actionable, searchText: ""))
        #expect(suggested.canReviewSuggestions)
        #expect(!suggested.matches(filter: .noMatch, searchText: ""))
        #expect(noMatch.matches(filter: .noMatch, searchText: ""))
        #expect(!noMatch.matches(filter: .actionable, searchText: ""))
        #expect(failed.matches(filter: .analysisFailed, searchText: ""))
        #expect(!failed.matches(filter: .actionable, searchText: ""))

        let alreadyGrouped = makeItem(
            id: 4,
            status: .completed,
            currentLists: [swiftList],
            suggestions: [suggestion]
        )
        #expect(!alreadyGrouped.hasActionableSuggestions)
        #expect(!alreadyGrouped.matches(filter: .suggestions, searchText: ""))
        #expect(alreadyGrouped.matches(filter: .noMatch, searchText: ""))
        #expect(!alreadyGrouped.canReviewSuggestions)
    }

    @Test("待确认建议按生成完成时间正序排列")
    func pendingSuggestionsKeepFirstCompletionAtTop() {
        let firstCompleted = makeItem(
            id: 1,
            status: .completed,
            suggestions: [suggestion],
            finishedAt: Date(timeIntervalSince1970: 100)
        )
        let laterCompleted = makeItem(
            id: 2,
            status: .completed,
            suggestions: [suggestion],
            finishedAt: Date(timeIntervalSince1970: 200)
        )

        let ordered = [laterCompleted, firstCompleted].sorted(by: GitHubStarListAIReviewItem.ordered)

        #expect(ordered.map(\.id) == [firstCompleted.id, laterCompleted.id])
    }

    @Test("处理中仓库排在等待和暂停项之前")
    func analyzingRepositoriesStayAtTop() {
        let queued = makeItem(id: 1, status: .queued)
        let stopped = makeItem(id: 2, status: .stopped)
        let analyzing = makeItem(id: 9, status: .analyzing)

        let ordered = [queued, stopped, analyzing].sorted(by: GitHubStarListAIReviewItem.ordered)

        #expect(ordered.map(\.id) == [analyzing.id, queued.id, stopped.id])
    }

    @Test("搜索同时覆盖仓库名、建议分组和当前分组")
    func searchesRepositoryAndGroups() {
        let item = makeItem(
            id: 1,
            status: .completed,
            currentLists: [swiftList],
            suggestions: [suggestion]
        )

        #expect(item.matches(filter: .all, searchText: "owner/repo"))
        #expect(item.matches(filter: .all, searchText: "swift tools"))
        #expect(!item.matches(filter: .all, searchText: "database"))
    }

    @Test("已有 membership 会移除待应用建议，应用成功与失败分别筛选")
    func derivesActionabilityFromCurrentMembershipsAndApplyState() {
        let applied = makeItem(
            id: 1,
            status: .completed,
            currentLists: [swiftList],
            suggestions: [suggestion],
            selectedListIDs: ["swift"],
            applyState: .applied(["swift"])
        )
        #expect(applied.actionableSuggestions.isEmpty)
        #expect(applied.matches(filter: .applied, searchText: ""))
        #expect(!applied.matches(filter: .suggestions, searchText: ""))
        #expect(!applied.canReviewSuggestions)
        #expect(applied.canEditAppliedMemberships)

        let failure = GitHubStarListAIApplyFailure(kind: .transport, detail: "offline")
        let applyFailed = makeItem(
            id: 2,
            status: .completed,
            suggestions: [suggestion],
            selectedListIDs: ["swift"],
            applyState: .failed(failure)
        )
        #expect(applyFailed.matches(filter: .applyFailed, searchText: ""))
        #expect(!applyFailed.matches(filter: .suggestions, searchText: ""))
        #expect(!applyFailed.canReviewSuggestions)
    }

    @Test("组织 OAuth 限制不可重试，传输错误可重试")
    func classifiesGitHubApplyFailures() {
        let restriction = GitHubStarListAIApplyFailure.classify(NetworkError.clientError(
            statusCode: 403,
            message: "OAuth App access restrictions are restricting access to your organization's data"
        ))
        #expect(restriction.kind == .organizationOAuthRestriction)
        #expect(!restriction.isRetryable)
        #expect(restriction.shouldAutomaticallyIgnore)

        let transport = GitHubStarListAIApplyFailure.classify(NetworkError.transport(
            underlying: URLError(.networkConnectionLost)
        ))
        #expect(transport.kind == .transport)
        #expect(transport.isRetryable)
        #expect(!transport.shouldAutomaticallyIgnore)
    }

    @Test("组织限制作为已忽略终态，不再进入待处理、建议或应用失败")
    func organizationRestrictionIsAutomaticallyIgnored() {
        let restriction = GitHubStarListAIApplyFailure(
            kind: .organizationOAuthRestriction,
            detail: nil
        )
        var job = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        job.status = .completed
        job.suggestions = [GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift")]
        job.applyState = .ignored(restriction)

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [job],
            availableLists: [swiftList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: []
        )

        let item = try! #require(snapshot.items.first)
        #expect(item.isIgnored)
        #expect(item.automaticallyIgnoredFailure == restriction)
        #expect(item.matches(filter: .all, searchText: ""))
        #expect(item.matches(filter: .automaticallyIgnored, searchText: ""))
        #expect(!item.matches(filter: .actionable, searchText: ""))
        #expect(!item.matches(filter: .suggestions, searchText: ""))
        #expect(!item.matches(filter: .applyFailed, searchText: ""))
        #expect(snapshot.actionableCount == 0)
        #expect(snapshot.suggestionCount == 0)
        #expect(snapshot.applyFailedCount == 0)
        #expect(snapshot.automaticallyIgnoredCount == 1)
        #expect(snapshot.count(for: .automaticallyIgnored) == 1)
        #expect(!item.matches(filter: .ignored, searchText: ""))
        #expect(snapshot.count(for: .ignored) == 0)
        #expect(snapshot.selectedRepositoryCount == 0)
    }

    @Test("用户主动忽略与组织自动忽略分进不同 Tab")
    func userIgnoredIsSeparateFromAutomaticallyIgnored() {
        var suggested = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        suggested.status = .completed
        suggested.suggestions = [GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift")]
        var restricted = GitHubStarListAIGroupingJob(repo: makeRepo(id: 2))
        restricted.status = .completed
        restricted.applyState = .ignored(
            GitHubStarListAIApplyFailure(kind: .organizationOAuthRestriction, detail: nil)
        )

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [suggested, restricted],
            availableLists: [swiftList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: [1]
        )

        #expect(snapshot.count(for: .ignored) == 1)
        #expect(snapshot.count(for: .automaticallyIgnored) == 1)
        #expect(snapshot.count(for: .suggestions) == 0)
        #expect(snapshot.count(for: .actionable) == 0)
        #expect(snapshot.items.first { $0.id == 1 }?.matches(filter: .ignored, searchText: "") == true)
        #expect(snapshot.items.first { $0.id == 2 }?.matches(filter: .automaticallyIgnored, searchText: "") == true)
        #expect(snapshot.items.first { $0.id == 2 }?.matches(filter: .ignored, searchText: "") == false)
    }

    @Test("只有网络和限流错误计入可恢复失败")
    func countsOnlyRecoverableApplyFailures() {
        var retryable = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        retryable.status = .completed
        retryable.applyState = .failed(GitHubStarListAIApplyFailure(kind: .transport, detail: "offline"))
        var permanent = GitHubStarListAIGroupingJob(repo: makeRepo(id: 2))
        permanent.status = .completed
        permanent.applyState = .failed(GitHubStarListAIApplyFailure(kind: .authentication, detail: nil))

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [retryable, permanent],
            availableLists: [swiftList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [1: ["swift"], 2: ["swift"]],
            ignoredRepoIDs: []
        )

        #expect(snapshot.applyFailedCount == 2)
        #expect(snapshot.recoverableApplyFailureCount == 1)
    }

    @Test("展示快照一次统计全部状态并保留一个仓库的多个分组选择")
    func snapshotPreservesMultipleGroupSelections() {
        let databaseList = GitHubStarListAIListDisplay(
            id: "database",
            name: "Databases",
            instruction: "Database projects",
            colorHex: "#34C759"
        )
        let skillsList = GitHubStarListAIListDisplay(
            id: "skills",
            name: "Skills",
            instruction: "Agent skills",
            colorHex: "#AF52DE"
        )
        var job = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        job.status = .completed
        job.suggestions = [
            GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift"),
            GitHubStarListAISuggestion(listId: "database", confidence: 0.91, reason: "Database")
        ]

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [job],
            availableLists: [swiftList, databaseList, skillsList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [1: ["swift", "database", "skills"]],
            selectedRepoIDsForBulkApply: [1],
            ignoredRepoIDs: []
        )

        let item = try! #require(snapshot.items.first)
        #expect(snapshot.totalCount == 1)
        #expect(snapshot.analyzedCount == 1)
        #expect(snapshot.suggestionCount == 1)
        #expect(snapshot.actionableCount == 0)
        #expect(snapshot.selectableRepositoryCount == 1)
        #expect(snapshot.selectedRepositoryCount == 1)
        #expect(snapshot.selectedListCount == 3)
        #expect(item.isSelectedForBulkApply)
        #expect(item.selectedListIDs == ["swift", "database", "skills"])
        #expect(item.actionableSuggestions.count == 2)
        #expect(item.selectedGroupSummaries.map(\.id) == ["database", "skills", "swift"])
        #expect(item.selectedGroupSummaries.map(\.confidence) == [0.91, nil, 0.96])
        #expect(item.repoDescription == "local")
    }

    @Test("应用摘要保留本次实际加入的全部分组")
    func snapshotPreservesMultipleAppliedGroups() {
        let databaseList = GitHubStarListAIListDisplay(
            id: "database",
            name: "Databases",
            instruction: "Database projects",
            colorHex: "#34C759"
        )
        var job = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        job.status = .completed
        job.suggestions = [
            GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift"),
            GitHubStarListAISuggestion(listId: "database", confidence: 0.91, reason: "Database")
        ]
        job.applyState = .applied(["swift", "database"])

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [job],
            availableLists: [swiftList, databaseList],
            existingListIDsByRepo: [1: ["swift", "database"]],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: []
        )

        let item = try! #require(snapshot.items.first)
        #expect(item.appliedGroupSummaries.map(\.id) == ["database", "swift"])
        #expect(item.appliedGroupSummaries.map(\.confidence) == [0.91, 0.96])
    }

    @Test("部分建议自动应用后，仓库只进入已应用")
    func partiallyAppliedSuggestionsStayOutOfPendingFilters() {
        let databaseList = GitHubStarListAIListDisplay(
            id: "database",
            name: "Databases",
            instruction: "Database projects",
            colorHex: "#34C759"
        )
        var job = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        job.status = .completed
        job.suggestions = [
            GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "High"),
            GitHubStarListAISuggestion(listId: "database", confidence: 0.75, reason: "Review")
        ]
        job.applyState = .applied(["swift"])

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [job],
            availableLists: [swiftList, databaseList],
            existingListIDsByRepo: [1: ["swift"]],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: []
        )

        let item = try! #require(snapshot.items.first)
        #expect(item.isApplied)
        #expect(item.actionableSuggestions.map(\.id) == ["database"])
        #expect(!item.matches(filter: .suggestions, searchText: ""))
        #expect(!item.matches(filter: .actionable, searchText: ""))
        #expect(item.matches(filter: .applied, searchText: ""))
        #expect(snapshot.appliedCount == 1)
        #expect(snapshot.suggestionCount == 0)
        #expect(snapshot.actionableCount == 0)
    }

    @Test("整理前统计按仓库去重并保留一仓多组的各组计数")
    func preflightCountsOverlappingMemberships() {
        let databaseList = GitHubStarListAIListDisplay(
            id: "database",
            name: "Databases",
            instruction: "Database projects",
            colorHex: "#34C759"
        )
        let rules = [
            "swift": GitHubStarListAIRule(
                listId: "swift",
                instruction: "Native Swift developer tools",
                autoApplyEnabled: true,
                updatedAt: "2026-08-27T00:00:00Z"
            )
        ]

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [],
            availableLists: [swiftList, databaseList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: [],
            preparedRepositoryCount: 3,
            ungroupedRepositoryCount: 1,
            membershipCountByListID: [
                "swift": 2,
                "database": 1
            ],
            rulesByListID: rules
        )

        #expect(snapshot.preparedRepositoryCount == 3)
        #expect(snapshot.groupedRepositoryCount == 2)
        #expect(snapshot.ungroupedRepositoryCount == 1)
        #expect(snapshot.candidateListCount == 1)
        #expect(snapshot.preflightGroups.first(where: { $0.id == "swift" })?.repositoryCount == 2)
        #expect(snapshot.preflightGroups.first(where: { $0.id == "database" })?.repositoryCount == 1)
    }

    @Test("每个 Tab 的数字等于该筛选实际结果数")
    func tabCountsMatchFilterResults() {
        var suggestionJob = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        suggestionJob.status = .completed
        suggestionJob.suggestions = [
            GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift")
        ]
        var noMatchJob = GitHubStarListAIGroupingJob(repo: makeRepo(id: 2))
        noMatchJob.status = .completed
        var failedJob = GitHubStarListAIGroupingJob(repo: makeRepo(id: 3))
        failedJob.status = .failed
        var ignoredJob = GitHubStarListAIGroupingJob(repo: makeRepo(id: 4))
        ignoredJob.status = .completed
        ignoredJob.applyState = .ignored(
            GitHubStarListAIApplyFailure(kind: .organizationOAuthRestriction, detail: nil)
        )

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [suggestionJob, noMatchJob, failedJob, ignoredJob],
            availableLists: [swiftList],
            existingListIDsByRepo: [:],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: []
        )

        for filter in GitHubStarListAIResultFilter.allCases {
            let actual = snapshot.items.filter { $0.matches(filter: filter, searchText: "") }.count
            #expect(snapshot.count(for: filter) == actual)
        }
    }

    @Test("除全部外每个仓库恰好属于一个业务 Tab")
    func specializedFiltersPartitionAllJobs() {
        var queued = GitHubStarListAIGroupingJob(repo: makeRepo(id: 1))
        queued.status = .queued
        var suggested = GitHubStarListAIGroupingJob(repo: makeRepo(id: 2))
        suggested.status = .completed
        suggested.suggestions = [
            GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift")
        ]
        var noMatch = GitHubStarListAIGroupingJob(repo: makeRepo(id: 3))
        noMatch.status = .completed
        var analysisFailed = GitHubStarListAIGroupingJob(repo: makeRepo(id: 4))
        analysisFailed.status = .failed
        var applyFailed = GitHubStarListAIGroupingJob(repo: makeRepo(id: 5))
        applyFailed.status = .completed
        applyFailed.applyState = .failed(
            GitHubStarListAIApplyFailure(kind: .transport, detail: "offline")
        )
        var applied = GitHubStarListAIGroupingJob(repo: makeRepo(id: 6))
        applied.status = .completed
        applied.applyState = .applied(["swift"])
        var automaticallyIgnored = GitHubStarListAIGroupingJob(repo: makeRepo(id: 7))
        automaticallyIgnored.status = .completed
        automaticallyIgnored.applyState = .ignored(
            GitHubStarListAIApplyFailure(kind: .organizationOAuthRestriction, detail: nil)
        )
        var ignored = GitHubStarListAIGroupingJob(repo: makeRepo(id: 8))
        ignored.status = .completed

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [queued, suggested, noMatch, analysisFailed, applyFailed, applied, automaticallyIgnored, ignored],
            availableLists: [swiftList],
            existingListIDsByRepo: [6: ["swift"]],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: [8]
        )
        let specializedFilters = GitHubStarListAIResultFilter.allCases.filter { $0 != .all }

        for item in snapshot.items {
            #expect(specializedFilters.count { item.matches(filter: $0, searchText: "") } == 1)
        }
        #expect(specializedFilters.reduce(0) { $0 + snapshot.count(for: $1) } == snapshot.totalCount)
    }

    @Test("已应用仓库编辑 membership 时仍只属于已应用 Tab")
    func appliedMembershipEditStaysApplied() {
        let item = makeItem(
            id: 9,
            status: .completed,
            currentLists: [swiftList],
            suggestions: [suggestion],
            applyState: .applying,
            hasAppliedMembershipDraft: true
        )

        #expect(item.reviewState == .applied)
        #expect(item.matches(filter: .applied, searchText: ""))
        #expect(!item.matches(filter: .suggestions, searchText: ""))
    }

    @Test("展示快照区分本地已应用与 GitHub 已确认")
    func snapshotPreservesLocallyAppliedStatus() throws {
        var job = GitHubStarListAIGroupingJob(
            repo: makeRepo(id: 10),
            status: .completed,
            applyState: .applied(["swift"]),
            isLocallyApplied: true
        )
        job.suggestions = [GitHubStarListAISuggestion(listId: "swift", confidence: 0.96, reason: "Swift")]

        let snapshot = GitHubStarListAIGroupingPresentationSnapshot(
            jobs: [job],
            availableLists: [swiftList],
            existingListIDsByRepo: [10: ["swift"]],
            selectedListIDsByRepo: [:],
            ignoredRepoIDs: []
        )

        let item = try #require(snapshot.items.first)
        #expect(item.reviewState == .applied)
        #expect(item.isLocallyApplied)
    }

    private var suggestion: GitHubStarListAISuggestionDisplay {
        GitHubStarListAISuggestionDisplay(
            list: swiftList,
            confidence: 0.96,
            reason: "Matches the group description"
        )
    }

    private func makeItem(
        id: Int64,
        status: GitHubStarListAIGroupingJobStatus,
        currentLists: [GitHubStarListAIListDisplay] = [],
        suggestions: [GitHubStarListAISuggestionDisplay] = [],
        selectedListIDs: Set<String> = [],
        applyState: GitHubStarListAIApplyState = .idle,
        isLocallyApplied: Bool = false,
        hasAppliedMembershipDraft: Bool = false,
        finishedAt: Date? = nil
    ) -> GitHubStarListAIReviewItem {
        GitHubStarListAIReviewItem(
            id: id,
            repo: makeRepo(id: id),
            status: status,
            currentLists: currentLists,
            suggestions: suggestions,
            selectedListIDs: selectedListIDs,
            isSelectedForBulkApply: false,
            isSelectedForBulkAction: false,
            membershipEditorListIDs: Set(currentLists.map(\.id)),
            selectedGroupSummaries: [],
            appliedGroupSummaries: [],
            applyState: applyState,
            isIgnoredByUser: false,
            isLocallyApplied: isLocallyApplied,
            hasAppliedMembershipDraft: hasAppliedMembershipDraft,
            analysisFailureMessage: nil,
            finishedAt: finishedAt
        )
    }

    private func makeRepo(id: Int64) -> Repo {
        Repo(
            id: id,
            owner: "owner",
            name: "repo-\(id)",
            fullName: "owner/repo-\(id)",
            description: "local",
            language: "Swift",
            starsCount: 10,
            forksCount: 2,
            watchersCount: 10,
            topics: nil,
            license: "Apache-2.0",
            homepage: nil,
            htmlUrl: "https://github.com/owner/repo-\(id)",
            cloneUrl: nil,
            sshUrl: nil,
            isPrivate: false,
            isFork: false,
            isArchived: false,
            isStarred: true,
            pushedAt: nil,
            createdAt: nil,
            updatedAt: nil,
            starredAt: nil,
            cachedAt: nil
        )
    }
}
