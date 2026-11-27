//
//  GitHubStarListAIGroupingSheet.swift
//  Starcat
//
//  GitHub Lists AI 分组的人工审核窗口。
//
//  页面默认只展示待处理结果，并通过缓存快照、搜索防抖和 100 条渐进加载承载大库。
//  每个仓库的选择始终是 List ID 集合，一个项目可以同时加入多个用户已创建的分组。
//

import SwiftUI
import ThinkingOrbsKit

struct GitHubStarListAIGroupingSheet: View {
    enum EscapeTarget: Equatable {
        case ruleEditor
        case workspace
    }

    let session: GitHubStarListAIGroupingSession
    let preflightContext: GitHubStarListAIGroupingPreflightContext
    let onClose: () -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @State private var presentation: GitHubStarListAIGroupingPresentationStore
    @State private var showApplyConfirmation = false
    @State private var showDiscardConfirmation = false
    @FocusState private var isTitleFocused: Bool
    /// 与标签整理一致，本次人工整理默认仍需确认；开关只在当前窗口生命周期内生效。
    @State private var autoConfirmEnabled = false
    /// 创建表单使用轻量 SwiftUI sheet；外层固定 AppKit sheet 不再参与它的尺寸协商。
    @State private var showCreateGroupSheet = false
    @State private var editingGroup: GitHubStarListAIPreflightGroupDisplay?
    @State private var ruleInstruction = ""
    @State private var ruleSaveTask: Task<Void, Never>?
    @State private var isFinishingRuleEdit = false
    /// 首帧事件每次窗口生命周期只记一次，避免视图重算重复记录。
    @State private var hasMarkedFirstFrame = false

    private var escapeTarget: EscapeTarget? {
        Self.escapeTarget(
            isPresentingDialog: showCreateGroupSheet || showApplyConfirmation || showDiscardConfirmation,
            isEditingRule: editingGroup != nil
        )
    }

    private var escapeAction: (() -> Void)? {
        guard escapeTarget != nil else { return nil }
        return { handleEscape() }
    }

    init(
        session: GitHubStarListAIGroupingSession,
        preflightContext: GitHubStarListAIGroupingPreflightContext,
        onClose: @escaping () -> Void
    ) {
        self.session = session
        self.preflightContext = preflightContext
        self.onClose = onClose

        // WindowController 已在创建 SwiftUI 树前准备好会话。首帧直接注入完成态展示快照，
        // 避免 `.task` 连续写 Observation 状态后再触发第二轮 AttributeGraph 布局。
        let store = GitHubStarListAIGroupingPresentationStore()
        store.synchronizeImmediately(from: session)
        _presentation = State(initialValue: store)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        // 与 AppKit 共用固定画布；SwiftUI 内容变化不能反向改变窗口尺寸。
        .frame(width: AIOrganizationLayout.windowSize.width, height: AIOrganizationLayout.windowSize.height)
        .font(interfaceScale.font(.body))
        .clipped()
        // 准备页与结果页各有搜索框；默认焦点交给跨页保留的标题，⌘F 再聚焦当前搜索。
        .defaultFocus($isTitleFocused, true)
        .background {
            GitHubStarListAIGroupingPresentationObserver(
                session: session,
                presentation: presentation
            )
        }
        .onAppear {
            guard !hasMarkedFirstFrame else { return }
            hasMarkedFirstFrame = true
            PerformanceTracer.shared.mark(.gitHubStarListAIGroupingFirstFrame)
        }
        .workspaceEscapeAction(escapeAction)
        .onDisappear { finishRuleEditing() }
        .sheet(isPresented: $showCreateGroupSheet) {
            GitHubStarListEditorSheet(
                list: nil,
                service: dependencies.githubStarListSyncService,
                onSaved: {
                    await session.reloadListsAndRules()
                    session.onMembershipsChanged?()
                }
            )
            .onAppear {
                PerformanceTracer.shared.mark(.gitHubStarListCreateFirstFrame)
            }
            // 新建表单只需要本地化、字号和动画环境；不要给轻量 sheet 重复注入完整依赖树。
            .appLocaleEnvironment()
            .starcatAnimationOverride()
            .environment(\.starcatInterfaceScale, interfaceScale)
        }
        .confirmationDialog(
            "githubStarLists.aiGrouping.applyConfirm.title",
            isPresented: $showApplyConfirmation,
            titleVisibility: .visible
        ) {
            Button("action.apply") { session.applySelected() }
            Button("general.cancel", role: .cancel) {}
        } message: {
            Text(String(
                format: String.l10n("githubStarLists.aiGrouping.applyConfirm.messageFormat"),
                presentation.snapshot.selectedRepositoryCount,
                presentation.snapshot.selectedListCount
            ))
        }
        .confirmationDialog(
            "githubStarLists.aiGrouping.discard.title",
            isPresented: $showDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("githubStarLists.aiGrouping.discard.action", role: .destructive) {
                session.discardManualSession()
                session.prepareManualContext(from: preflightContext)
                presentation.synchronizeImmediately(from: session)
            }
            Button("general.cancel", role: .cancel) {}
        } message: {
            Text("githubStarLists.aiGrouping.discard.message")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AIOrganizationBusinessIconBadge(
                icon: .groups, tint: .purple, pointSize: 20
            )
            VStack(alignment: .leading, spacing: 2) {
                Text("githubStarLists.aiGrouping.title")
                    .font(interfaceScale.font(.panelTitle))
                    .focusable()
                    .focused($isTitleFocused)
                    .focusEffectDisabled()
                    .accessibilityAddTraits(.isHeader)
                Text("githubStarLists.aiGrouping.subtitle.organize")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("githubStarLists.aiGrouping.subtitle.organize")
            }
            Spacer()
            // 开始页没有分析任务，不展示暂停/进行中 pill，避免和原型里误放到预览稿的状态抢标题。
            if presentation.snapshot.totalCount > 0 {
                HStack(spacing: 5) {
                    if showsThinkingOrb {
                        // running 态用思考球替换 sparkles 图标；其余态仍用 SF Symbol。
                        ThinkingOrb(
                            state: .composing,
                            size: .px20,
                            theme: .auto,
                            paused: reduceMotion
                        )
                        .accessibilityHidden(true)
                    } else {
                        Image(systemName: progressStatusIcon)
                    }
                    Text(progressTitleKey)
                }
                .font(interfaceScale.font(.captionStrong))
                .foregroundStyle(progressStatusTint)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(progressStatusTint.opacity(0.18), in: .capsule)
                AIOrganizationTaskControls(
                    isRunning: session.isRunning,
                    isPaused: session.isPaused,
                    isStopping: false,
                    canContinue: !session.isRunning && presentation.snapshot.hasContinuableJobs,
                    pauseTitle: "batchAI.panel.pause",
                    resumeTitle: "githubStarLists.aiGrouping.continue",
                    stopTitle: "githubStarLists.aiGrouping.stop",
                    onPause: session.pauseAnalysis,
                    onResume: session.resumeAnalysis,
                    onContinue: session.continueManual,
                    onStop: session.stopAnalysis,
                    onClose: closeWorkspace,
                    closeShortcut: nil
                )
            } else {
                SheetCloseButton(action: closeWorkspace)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: AIOrganizationLayout.headerHeight)
    }

    @ViewBuilder
    private var content: some View {
        if let message = session.contextErrorMessage {
            ContentUnavailableView(
                "githubStarLists.aiGrouping.loadFailed",
                systemImage: "exclamationmark.triangle",
                description: Text(verbatim: message)
            )
        } else if snapshot.totalCount == 0 {
            GitHubStarListAIGroupingPreflightView(
                snapshot: snapshot,
                session: session,
                editingGroup: editingGroup,
                onEditRule: openRuleEditor,
                onCloseRule: { finishRuleEditing() },
                autoConfirmEnabled: $autoConfirmEnabled,
                showCreateGroupSheet: $showCreateGroupSheet,
                ruleInstruction: Binding(get: { ruleInstruction }, set: updateRuleInstruction)
            )
        } else {
            reviewWorkspace
        }
    }

    private var snapshot: GitHubStarListAIGroupingPresentationSnapshot {
        presentation.snapshot
    }

    /// 工作区始终使用同一套 Esc 绑定，编辑框的出入场只切换动作，不转移快捷键。
    static func escapeTarget(isPresentingDialog: Bool, isEditingRule: Bool) -> EscapeTarget? {
        guard !isPresentingDialog else { return nil }
        return isEditingRule ? .ruleEditor : .workspace
    }

    private func handleEscape() {
        switch escapeTarget {
        case .ruleEditor:
            finishRuleEditing()
        case .workspace:
            closeWorkspace()
        case nil:
            break
        }
    }

    private func openRuleEditor(_ group: GitHubStarListAIPreflightGroupDisplay) {
        guard editingGroup == nil else { return }
        ruleInstruction = session.rulesByListID[group.id]?.instruction ?? group.list.instruction
        editingGroup = group
    }

    private func updateRuleInstruction(_ instruction: String) {
        guard let editingGroup, !isFinishingRuleEdit else { return }
        ruleInstruction = instruction
        let previousSave = ruleSaveTask
        previousSave?.cancel()
        ruleSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            // 若上一次写入已经开始，先等它完成，最后输入的内容才会成为已保存规则。
            await previousSave?.value
            guard !Task.isCancelled else { return }
            await persistRule(instruction, for: editingGroup)
        }
    }

    /// Esc、面板关闭、开始整理和关闭窗口都先补存防抖期间的最后一次输入。
    private func finishRuleEditing(then action: (() -> Void)? = nil) {
        guard !isFinishingRuleEdit else { return }
        guard let editingGroup else {
            action?()
            return
        }
        isFinishingRuleEdit = true
        let instruction = ruleInstruction
        let pendingSave = ruleSaveTask
        pendingSave?.cancel()
        Task {
            await pendingSave?.value
            await persistRule(instruction, for: editingGroup)
            presentation.synchronizeImmediately(from: session)
            self.editingGroup = nil
            ruleSaveTask = nil
            isFinishingRuleEdit = false
            isTitleFocused = true
            action?()
        }
    }

    private func persistRule(_ instruction: String, for group: GitHubStarListAIPreflightGroupDisplay) async {
        let currentRule = session.rulesByListID[group.id]
        let normalized = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != (currentRule?.instruction ?? "") else { return }
        await session.saveRule(
            listID: group.id,
            instruction: normalized,
            autoApplyEnabled: currentRule?.autoApplyEnabled ?? group.autoApplyEnabled
        )
    }

    private func closeWorkspace() {
        finishRuleEditing(then: onClose)
    }

    private var reviewWorkspace: some View {
        VStack(spacing: 0) {
            progressSummary
            Divider()
            resultToolbar
            Divider()
            GitHubStarListAIGroupingResultList(
                items: presentation.visibleItems,
                searchText: presentation.searchText,
                filter: presentation.filter,
                availableLists: presentation.snapshot.availableLists,
                hasMore: presentation.canLoadMore,
                canRetryAnalysis: session.canRetryFailedItems,
                canRetryAutomaticallyIgnored: session.canRetryFailedItems,
                showsBulkActionCheckboxes: supportsBulkActionSelection,
                onToggleRepositorySelection: { repoID in
                    performReviewUpdate { session.toggleRepoForBulkApply(repoID: repoID) }
                },
                onToggleBulkActionSelection: { repoID in
                    performReviewUpdate { session.toggleRepoForBulkAction(repoID: repoID, filter: presentation.filter) }
                },
                onToggleList: { repoID, listID in
                    performReviewUpdate { session.toggleSelection(repoID: repoID, listID: listID) }
                },
                onSelectAllSuggestions: { repoID in
                    performReviewUpdate { session.selectAllSuggestions(repoID: repoID) }
                },
                onClearSelection: { repoID in
                    performReviewUpdate { session.clearSelection(repoID: repoID) }
                },
                onApply: { repoID in
                    performReviewUpdate { session.applyReview(repoID: repoID) }
                },
                onIgnore: { repoID in
                    performReviewUpdate { session.ignore(repoID: repoID) }
                },
                onRetryAnalysis: { repoID in
                    performReviewUpdate { session.retryAnalysis(repoID: repoID) }
                },
                onRetryApply: { repoID in
                    performReviewUpdate { session.retryApply(repoID: repoID) }
                },
                onRetryLocalSync: { repoID in
                    performReviewUpdate { session.retryLocalMembershipSync(repoID: repoID) }
                },
                onDiscardAppliedChanges: { repoID in
                    performReviewUpdate { session.discardAppliedMembershipChanges(repoID: repoID) }
                },
                onRetryAutomaticallyIgnored: { repoID in
                    Task {
                        await session.retryAutomaticallyIgnored(repoID: repoID)
                        presentation.synchronizeImmediately(from: session)
                    }
                },
                onLoadMore: presentation.loadMore,
                onScrollInteractionChanged: presentation.setScrollInteractionActive
            )
            .equatable()
            // 勾选只在单一 Tab 内有效；切换 Tab 清空批量动作勾选，避免把上个 Tab 的
            // 选择喂给下个 Tab 的批量动作（重试/忽略语义完全不同）。
            .onChange(of: presentation.filter) { _, _ in
                performReviewUpdate { session.clearBulkActionSelection() }
            }
        }
    }

    /// 用户主动操作必须立即反映到当前行；后台 Worker 的连续状态变化仍走 100ms 合并刷新。
    private func performReviewUpdate(_ update: () -> Void) {
        update()
        presentation.synchronizeImmediately(from: session)
    }

    private var progressSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: progressSummaryText)
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.tail)
            .help(Text(verbatim: progressSummaryText))
            ProgressView(
                value: Double(session.isApplying ? session.applicationProgress?.processedRepositoryCount ?? 0 : presentation.snapshot.analyzedCount),
                total: Double(max(session.isApplying ? session.applicationProgress?.totalRepositoryCount ?? 1 : presentation.snapshot.analysisTotalCount, 1))
            )
            HStack(spacing: 18) {
                metricButton(
                    "githubStarLists.aiGrouping.metric.noMatch",
                    value: presentation.snapshot.noMatchCount,
                    icon: "minus.circle",
                    tint: .secondary,
                    filter: .noMatch
                )
                metricButton(
                    "githubStarLists.aiGrouping.filter.analysisFailed",
                    value: presentation.snapshot.analysisFailedCount,
                    icon: "exclamationmark.triangle.fill",
                    tint: .orange,
                    filter: .analysisFailed
                )
                metricButton(
                    "githubStarLists.aiGrouping.filter.automaticallyIgnored",
                    value: presentation.snapshot.automaticallyIgnoredCount,
                    icon: "minus.circle.fill",
                    tint: .orange,
                    filter: .automaticallyIgnored
                )
                metricButton(
                    "githubStarLists.aiGrouping.filter.ignored",
                    value: presentation.snapshot.ignoredCount,
                    icon: "eye.slash.fill",
                    tint: .secondary,
                    filter: .ignored
                )
                Spacer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    /// 应用与分析使用不同分母；远端刷新期间没有应用计数时不能继续显示已分析的 100%。
    private var progressSummaryText: String {
        if session.isApplying {
            guard let progress = session.applicationProgress else { return AIOrganizationBannerText.l10n("aiOrganization.banner.preparingApplication") }
            return String(format: AIOrganizationBannerText.l10n("aiOrganization.banner.processedFormat"),
                          progress.processedRepositoryCount.formatted(.number.locale(locale)),
                          progress.totalRepositoryCount.formatted(.number.locale(locale)))
        }
        return String(format: String.l10n("githubStarLists.aiGrouping.progressFormat"), locale: locale,
                      presentation.snapshot.analyzedCount, presentation.snapshot.analysisTotalCount)
    }

    private var resultToolbar: some View {
        @Bindable var store = presentation
        return HStack(spacing: 8) {
            // 长翻译在 Tab 区内滚动，保留缩小窗口中的搜索、重试与稳定计数槽位。
            ScrollView(.horizontal) {
                CountedSegmentedControl(
                    items: [GitHubStarListAIResultFilter.actionable, .suggestions, .applied, .applyFailed, .all],
                    selection: $store.filter,
                    totalCount: store.snapshot.totalCount,
                    title: { LocalizedStringKey($0.tabTitleKey) },
                    count: { store.snapshot.count(for: $0) },
                    accessibilityLabel: "githubStarLists.aiGrouping.filter.label"
                )
            }
            .scrollIndicators(.hidden)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: interfaceScale.scaled(24))

            RepoWorkspaceSearchField(
                placeholder: "githubStarLists.aiGrouping.search.tab",
                text: $store.searchText
            )
            .frame(width: AIOrganizationLayout.searchFieldWidth)
            .layoutPriority(1)

            if shouldShowRetryAll(for: store.filter) {
                Button(retryAllTitleKey) {
                    if store.filter == .automaticallyIgnored {
                        Task {
                            await session.retryAllAutomaticallyIgnored()
                            presentation.synchronizeImmediately(from: session)
                        }
                    } else if store.filter == .analysisFailed {
                        session.retryAllAnalysisFailures()
                    } else {
                        session.retryAllRecoverableApplyFailures()
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .layoutPriority(1)
                .disabled(
                    !session.canRetryFailedItems
                        || retryAllCount(snapshot: store.snapshot, filter: store.filter) == 0
                )
            }
        }
        .padding(.horizontal, 20)
        // 工具栏高度固定并从左侧开始排版；空结果只影响下方容器，不再把此行垂直居中。
        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48, alignment: .leading)
    }

    @ViewBuilder
    private var footer: some View {
        if presentation.snapshot.totalCount == 0 {
            HStack(spacing: 10) {
                Label("githubStarLists.aiGrouping.preflight.localRulesNote", systemImage: "lock.shield")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("action.close", action: closeWorkspace)
                Button {
                    finishRuleEditing {
                        Task {
                            await session.startManual(
                                autoConfirmEnabled: autoConfirmEnabled,
                                confidenceThreshold: settings.githubStarListAutoGroupingSettings.confidenceThreshold
                            )
                        }
                    }
                } label: {
                    Label("githubStarLists.aiGrouping.start", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    session.isLoadingContext
                        || session.isStartingManual
                        || (session.preparedAnalysisRepositoryCount == 0
                            && session.preparedAutomaticallyIgnoredRepoIDs.isEmpty)
                        || candidateListDisplays.isEmpty
                )
            }
            .controlSize(.regular)
            .padding(.horizontal, 14)
            .frame(height: AIOrganizationLayout.footerHeight)
        } else {
            let filter = presentation.filter
            AIOrganizationReviewFooter(
                discardTitle: "githubStarLists.aiGrouping.discard.action",
                canDiscard: session.canDiscardManualSession,
                selectionSummary: selectionSummaryText(for: filter),
                canApply: presentation.snapshot.selectedRepositoryCount > 0,
                isApplying: session.isApplying,
                showsSelectionControls: showsFooterSelectionControls,
                canSelectAll: selectionCanSelectAll(for: filter),
                canClearSelection: selectionCanClear(for: filter),
                onSelectAll: {
                    if supportsBulkActionSelection {
                        performReviewUpdate { session.selectAllReposForBulkAction(filter: presentation.filter) }
                    } else {
                        performReviewUpdate { session.selectAllReposForBulkApply() }
                    }
                },
                onClearSelection: {
                    if supportsBulkActionSelection {
                        performReviewUpdate { session.clearBulkActionSelection() }
                    } else {
                        performReviewUpdate { session.clearRepoSelectionForBulkApply() }
                    }
                },
                bulkActionTitle: footerBulkActionTitle,
                canRunBulkAction: canRunBulkAction(for: filter),
                onBulkAction: { performBulkAction() },
                onDiscard: { showDiscardConfirmation = true },
                onApply: { showApplyConfirmation = true }
            )
        }
    }

    /// 支持批量动作勾选的 Tab；待确认/全部沿用批量应用勾选，待处理与已应用不参与批量选择。
    private var supportsBulkActionSelection: Bool {
        switch presentation.filter {
        case .noMatch, .analysisFailed, .applyFailed, .automaticallyIgnored, .ignored: true
        case .actionable, .all, .suggestions, .applied: false
        }
    }

    /// 待处理与已应用没有可勾选行，也不该出现隐藏选择的应用按钮，底栏只保留放弃。
    private var showsFooterSelectionControls: Bool {
        presentation.filter != .actionable && presentation.filter != .applied
    }

    private var footerBulkActionTitle: LocalizedStringKey? {
        guard supportsBulkActionSelection else { return nil }
        return switch presentation.filter {
        case .noMatch: "githubStarLists.aiGrouping.bulkAction.ignore"
        case .ignored: "githubStarLists.aiGrouping.bulkAction.unignore"
        default: "githubStarLists.aiGrouping.bulkAction.retry"
        }
    }

    private func selectionSummaryText(for filter: GitHubStarListAIResultFilter) -> String {
        if supportsBulkActionSelection {
            return String(
                format: String.l10n("githubStarLists.aiGrouping.bulkAction.selectionSummaryFormat"),
                locale: locale,
                presentation.snapshot.selectedCount(for: filter)
            )
        }
        return String(
            format: String.l10n("githubStarLists.aiGrouping.selectionSummaryFormat"),
            locale: locale,
            presentation.snapshot.selectedRepositoryCount,
            presentation.snapshot.selectedListCount
        )
    }

    private func selectionCanSelectAll(for filter: GitHubStarListAIResultFilter) -> Bool {
        presentation.snapshot.selectedCount(for: filter)
            < presentation.snapshot.selectableCount(for: filter)
    }

    private func selectionCanClear(for filter: GitHubStarListAIResultFilter) -> Bool {
        presentation.snapshot.selectedCount(for: filter) > 0
    }

    private func canRunBulkAction(for filter: GitHubStarListAIResultFilter) -> Bool {
        guard presentation.snapshot.selectedCount(for: filter) > 0 else { return false }
        switch filter {
        case .analysisFailed, .automaticallyIgnored:
            return session.canRetryFailedItems
        case .applyFailed:
            return !session.isApplying
        case .noMatch, .ignored:
            return true
        case .actionable, .all, .suggestions, .applied:
            return false
        }
    }

    /// 自动忽略重试需要异步清库后再重新入队，其余批量动作同步派发。
    private func performBulkAction() {
        let filter = presentation.filter
        if filter == .automaticallyIgnored {
            let selectedRepoIDs = session.bulkActionRepoIDs
            performReviewUpdate { session.clearBulkActionSelection() }
            Task {
                await session.retryAutomaticallyIgnored(repoIDs: selectedRepoIDs)
                presentation.synchronizeImmediately(from: session)
            }
        } else {
            performReviewUpdate { session.applyBulkAction(filter: filter) }
        }
    }

    private var candidateListDisplays: [GitHubStarListAIListDisplay] {
        presentation.snapshot.availableLists.filter {
            !$0.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// running 且未在应用/暂停中才显示思考球（对齐 progressStatusIcon 的 if-else 优先级）。
    private var showsThinkingOrb: Bool {
        session.isRunning && !session.isApplying && !session.isPaused
    }

    private var progressTitleKey: LocalizedStringKey {
        if session.isApplying {
            "githubStarLists.aiGrouping.applying"
        } else if session.isPaused {
            "batchAI.panel.paused"
        } else if session.isRunning {
            "githubStarLists.aiGrouping.running"
        } else if presentation.snapshot.totalCount > 0,
                  presentation.snapshot.analyzedCount == presentation.snapshot.analysisTotalCount {
            "githubStarLists.aiGrouping.status.finished"
        } else { "batchAI.panel.cancelledByUser" }
    }

    private var progressStatusIcon: String {
        if session.isApplying { "icloud.and.arrow.up" }
        else if session.isPaused { "pause.circle.fill" }
        else if session.isRunning { "sparkles" }
        else if presentation.snapshot.totalCount > 0,
                presentation.snapshot.analyzedCount == presentation.snapshot.analysisTotalCount { "checkmark.circle" }
        else { "stop.circle" }
    }

    private var progressStatusTint: Color {
        if session.isPaused {
            .orange
        } else if session.isApplying || session.isRunning {
            .accentColor
        } else if presentation.snapshot.totalCount > 0,
                  presentation.snapshot.analyzedCount == presentation.snapshot.analysisTotalCount {
            .green
        } else { .red }
    }

    private func metricButton(
        _ title: LocalizedStringKey,
        value: Int,
        icon: String,
        tint: Color,
        filter: GitHubStarListAIResultFilter
    ) -> some View {
        Button {
            presentation.filter = filter
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
                Text(value, format: .number.locale(locale))
                    .monospacedDigit()
            }
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private var retryAllTitleKey: LocalizedStringKey {
        presentation.filter == .automaticallyIgnored
            ? "batchAI.panel.retryAll"
            : "githubStarLists.aiGrouping.retryFailed.tab"
    }

    private func retryAllCount(
        snapshot: GitHubStarListAIGroupingPresentationSnapshot,
        filter: GitHubStarListAIResultFilter
    ) -> Int {
        switch filter {
        case .analysisFailed:
            snapshot.analysisFailedCount
        case .applyFailed:
            snapshot.recoverableApplyFailureCount
        case .automaticallyIgnored:
            snapshot.automaticallyIgnoredCount
        default:
            0
        }
    }

    /// 重试是当前失败分类的上下文操作，不能在其它 Tab 里处理用户看不见的项目。
    private func shouldShowRetryAll(for filter: GitHubStarListAIResultFilter) -> Bool {
        filter == .analysisFailed || filter == .applyFailed || filter == .automaticallyIgnored
    }
}
