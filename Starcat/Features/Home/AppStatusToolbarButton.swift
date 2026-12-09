//
//  AppStatusToolbarButton.swift
//  Starcat
//
//  主窗口 toolbar 的全局状态入口。
//
//  设计约束：
//  - 只展示“同步 / 后台任务 / 服务可用性 / MCP / 浏览器插件 / 诊断问题”的轻量概览；
//  - 知识库向量化与 README 预拉一样计入后台任务，避免只能在设置页看到进度；
//  - 诊断问题从本机 JSONL 摘要读取，避免把状态面板变成新的错误来源；
//  - 服务可用性走四个自建 API 的 `/healthz`，打开面板时实时刷新，后台每 10 分钟巡检；
//  - 跳转复用 SettingsView 已有的 Notification 路由，不新增主窗口路由状态。
//

import AppKit
import SwiftUI

/// toolbar 状态按钮：点击后展示应用状态 popover。
struct AppStatusToolbarButton: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(AppDependencies.self) private var dependencies
    @Environment(SyncManager.self) private var syncManager
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    let lastSyncedAt: Date?
    let onShowBatchAIPanel: (() -> Void)?
    let onShowGitHubGrouping: (() -> Void)?
    let onShowKnowledgeWorkspace: (() -> Void)?

    @State private var isPresented = false
    /// 先结束 popover 的展示生命周期，再交给主窗口挂载模态 sheet。
    @State private var afterDismiss: (() -> Void)?
    @State private var diagnostics = AppStatusDiagnostics()
    /// Toolbar 与设置页必须观察同一个配置实例，端口冲突才能即时反映到全局状态。
    @State private var pluginConfiguration = CompanionConfiguration.shared

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: overallStatusIcon)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(overallStatusColor)
                    .font(.system(size: ToolbarIconMetrics.defaultFontSize, weight: .regular))
                    .frame(
                        width: ToolbarIconMetrics.frameSize,
                        height: ToolbarIconMetrics.frameSize,
                        alignment: .center
                    )
                if activeTaskCount > 0 {
                    Text("\(activeTaskCount)")
                        .font(interfaceScale.font(.captionSmall, weight: .semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.tint.opacity(0.16), in: Capsule())
                }
            }
            .accessibilityLabel(Text("toolbar.status.label"))
            .accessibilityValue(Text(statusCaption))
        }
        .help("toolbar.status.help")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            AppStatusPopover(
                diagnostics: diagnostics,
                lastSyncedAt: lastSyncedAt,
                dismissThen: { action in
                    afterDismiss = action
                    isPresented = false
                },
                onOpenWorkspaceTask: { id in
                    switch id.kind {
                    case .grouping: onShowGitHubGrouping?()
                    case .tags: onShowBatchAIPanel?()
                    case .indexing: onShowKnowledgeWorkspace?()
                    default: break
                    }
                },
                onOpenLocalAILogs: {
                    openWindow(id: LocalAILogWindowSelection.sceneID)
                }
            )
            .onDisappear {
                guard let action = afterDismiss else { return }
                afterDismiss = nil
                DispatchQueue.main.async { action() }
            }
        }
        .task {
            await diagnostics.refresh(reduceMotion: reduceMotion)
        }
        .onReceive(NotificationCenter.default.publisher(for: .diagnosticIssuesDidChange)) { _ in
            guard !isPresented else { return }
            Task { await diagnostics.refresh(reduceMotion: reduceMotion) }
        }
    }

    private var activeTaskCount: Int {
        backgroundTasks.count
    }

    private var backgroundTasks: AppBackgroundTaskSnapshot { .current(dependencies) }

    private var hasIssue: Bool {
        diagnostics.summary.issueCount > 0
            || !dependencies.aiBackgroundBillingAlerts.alerts.isEmpty
            || diagnostics.summary.storageUnavailable
            || isMCPFailed
            || isBrowserPluginFailed
            || dependencies.githubStatusMonitor.hasRelevantIssue
            || dependencies.serviceAvailabilityMonitor.summary.hasIssue
            || dependencies.initialWarmupCoordinator.job?.phase == .paused
            || backgroundTasks.needsAttention
    }

    private var isMCPFailed: Bool {
        if case .failed = dependencies.mcpService.state { return true }
        return false
    }

    private var isBrowserPluginFailed: Bool {
        if case .failed = pluginConfiguration.serverStatus { return true }
        return false
    }

    private var overallStatusIcon: String {
        if hasIssue { return "exclamationmark.circle.fill" }
        if syncManager.isSyncing || backgroundTasks.isRunning { return "arrow.triangle.2.circlepath.circle.fill" }
        if activeTaskCount > 0 { return "clock" }
        return "checkmark.circle.fill"
    }

    private var overallStatusColor: Color {
        if hasIssue { return .orange }
        if syncManager.isSyncing || activeTaskCount > 0 { return .accentColor }
        return .green
    }

    private var statusCaption: LocalizedStringKey {
        if hasIssue { return "toolbar.status.caption.issue" }
        if syncManager.isSyncing { return "toolbar.status.caption.syncing" }
        if activeTaskCount > 0 { return LocalizedStringKey(backgroundTasks.captionKey) }
        return "toolbar.status.caption.ok"
    }
}

/// 菜单栏和工具栏共用展示和操作，宿主负责先关浮层再打开目标窗口。
struct AppStatusPopover: View {
    static let contentWidth = AppStatusPanelMetrics.width + 28
    static let maximumHeight: CGFloat = 640

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AppSettings.self) private var settings
    @Environment(SyncManager.self) private var syncManager
    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var pluginConfiguration = CompanionConfiguration.shared
    @State private var storedSyncDate: Date?

    let diagnostics: AppStatusDiagnostics
    var lastSyncedAt: Date? = nil
    var loadsStoredSyncDate = false
    let dismissThen: (@escaping () -> Void) -> Void
    let onOpenWorkspaceTask: (AppBackgroundTask.ID) -> Void
    let onOpenLocalAILogs: () -> Void

    var body: some View {
        ScrollView {
            AppStatusPanel(
                lastSyncedAt: displayedSyncDate,
                syncState: syncManager.state,
                syncProgress: syncManager.progress,
                initialWarmupCoordinator: dependencies.initialWarmupCoordinator,
                undoStarCleanup: dependencies.undoStarCleanupScheduler,
                backgroundTasks: backgroundTasks,
                mcpState: dependencies.mcpService.state,
                mcpEnabled: settings.mcpServiceEnabled,
                browserPluginState: pluginConfiguration.serverStatus,
                browserPluginEnabled: pluginConfiguration.isEnabled,
                githubStatusMonitor: dependencies.githubStatusMonitor,
                serviceSummary: dependencies.serviceAvailabilityMonitor.summary,
                diagnosticSummary: diagnostics.summary,
                isClearingDiagnostics: diagnostics.isClearing,
                aiUsageRepository: dependencies.aiUsageRepository,
                billingAlerts: dependencies.aiBackgroundBillingAlerts,
                onOpenModelSettings: { openSettings(tab: "ai.models") },
                relativePastDate: relativePastDate,
                relativeFutureDate: relativeFutureDate,
                onOpenDiagnostics: { openSettings(tab: "diagnostics") },
                onClearDiagnostics: {
                    Task { await diagnostics.clear(reduceMotion: reduceMotion) }
                },
                onOpenServices: { openSettings(tab: "services") },
                onOpenMCP: { openSettings(tab: "mcp") },
                onOpenBrowserPlugin: { openSettings(tab: "integrations.browserPlugin") },
                onOpenAIUsage: { dismissThen { AIUsageWindowController.show(dependencies: dependencies) } },
                onOpenTask: requestTaskWindow,
                onCancelTask: cancelBackgroundTask,
                onOpenGeneralSettings: { openSettings(tab: "general") },
                onOpenAbout: { dismissThen { AboutWindowController.show() } },
                onOpenStorage: { openSettings(tab: "storage") },
                onOpenLocalAI: { openSettings(tab: "ai") },
                onOpenLabs: { openSettings(tab: "labs") },
                onOpenLocalAILogs: { modelID in
                    dismissThen {
                        LocalAILogWindowSelection.shared.select(modelID)
                        onOpenLocalAILogs()
                    }
                }
            )
            .frame(width: AppStatusPanelMetrics.width)
            .padding(14)
        }
        .frame(maxHeight: Self.maximumHeight)
        .disclosureScrolling()
        .appLocaleEnvironment()
        .task {
            await diagnostics.refresh(reduceMotion: reduceMotion)
            await dependencies.serviceAvailabilityMonitor.refreshNow()
            await dependencies.githubStatusMonitor.refreshNow()
        }
        .task(id: dependencies.authSession.state.user?.id) {
            guard loadsStoredSyncDate else { return }
            await loadStoredSyncDate()
        }
        .onChange(of: syncManager.state) { _, state in
            if loadsStoredSyncDate, case .completed(let date) = state {
                storedSyncDate = date
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .diagnosticIssuesDidChange)) { _ in
            Task { await diagnostics.refresh(reduceMotion: reduceMotion) }
        }
    }

    private var backgroundTasks: AppBackgroundTaskSnapshot { .current(dependencies) }

    private var displayedSyncDate: Date? {
        if case .completed(let date) = syncManager.state { return date }
        return lastSyncedAt ?? storedSyncDate
    }

    /// 菜单栏没有 Manage 窗口的同步时间缓存，直接读取当前账号的同一份同步记录。
    private func loadStoredSyncDate() async {
        storedSyncDate = nil
        guard let accountID = dependencies.authSession.state.user?.id else { return }
        if case .completed(let date) = syncManager.state {
            storedSyncDate = date
            return
        }
        guard let value = try? await dependencies.repoRepository.fetchLastSyncAt(userID: accountID),
              !Task.isCancelled,
              storedSyncDate == nil
        else { return }
        storedSyncDate = ISO8601DateFormatter.shared.date(from: value)
    }

    private func requestTaskWindow(_ id: AppBackgroundTask.ID) {
        guard backgroundTasks.task(id)?.opensWindow == true else { return }
        let accountID = dependencies.authSession.state.user?.id
        dismissThen {
            guard accountID == dependencies.authSession.state.user?.id else { return }
            openTaskWindow(id)
        }
    }

    /// 延迟到浮层消失后再复核任务，不能误开已结束任务的新开始页或抢占自动分组。
    private func openTaskWindow(_ id: AppBackgroundTask.ID) {
        guard let task = backgroundTasks.task(id), task.opensWindow else { return }
        if let target = task.settingsTarget {
            AppDelegate.openSettingsWindow(target: target)
            return
        }
        switch task.kind {
        case .grouping, .tags, .indexing: onOpenWorkspaceTask(id)
        case .projectSync: dependencies.mainWindowNavigationDispatcher.navigate(to: .manage(.myProjects))
        case .notificationSync: dependencies.mainWindowNavigationDispatcher.navigate(to: .githubNotifications)
        case .warmup, .readme, .openSSF, .health, .repositoryIndexing,
             .localModel, .layaModel, .screensaverAvatars, .chatHistoryMigration, .runtimeInstall, .iCloudSync: break
        }
    }

    /// 只停止被点击的这一轮，沿用服务取消语义，不关闭周期调度或回滚结果。
    private func cancelBackgroundTask(_ id: AppBackgroundTask.ID) {
        guard let task = backgroundTasks.task(id), task.canCancel else { return }
        switch task.kind {
        case .grouping: dependencies.githubStarListAIGroupingSession.stopAnalysis()
        case .tags: dependencies.batchAIQueueService.cancel()
        case .warmup: dependencies.initialWarmupCoordinator.cancel()
        case .readme: dependencies.readmePrefetchPoller.cancelCurrentRun()
        case .openSSF: dependencies.openSSFScorePoller.cancelCurrentRefresh()
        case .health: dependencies.repoHealthPoller.cancelCurrentRefresh()
        case .indexing: dependencies.knowledgeRAGIndexBuilder.cancel()
        case .repositoryIndexing: dependencies.semanticIndexBuilder.cancel()
        case .localModel:
            if let entryID = task.instanceID { LocalAIModelManager.shared.pause(entryID: entryID) }
        case .layaModel: LayaDecisionModelManager.shared.pause()
        case .runtimeInstall:
            if let value = task.instanceID, let runtime = DownloadableRuntime(rawValue: value) {
                RuntimeDownloadManager.shared.cancel(runtime)
            }
        case .screensaverAvatars, .chatHistoryMigration, .projectSync, .notificationSync, .iCloudSync: break
        }
    }

    private func relativePastDate(_ date: Date) -> String {
        RelativeTimeText.pastEvent(date, locale: locale)
    }

    private func relativeFutureDate(_ date: Date) -> String {
        RelativeTimeText.futureDeadline(date, locale: locale)
    }

    private func openSettings(tab: String) {
        dismissThen { AppDelegate.openSettingsWindow(target: tab) }
    }
}

/// 将同一宿主中的提醒、刷新和清理合并，避免清理期间展示旧的摘要。
@MainActor
@Observable
final class AppStatusDiagnostics {
    private(set) var summary: DiagnosticLogSummary = .empty
    private(set) var isClearing = false
    @ObservationIgnored private var diagnosticRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var diagnosticRefreshPending = false
    @ObservationIgnored private var diagnosticRefreshRevision = 0

    func refresh(reduceMotion: Bool) async {
        diagnosticRefreshPending = true
        if let diagnosticRefreshTask {
            await diagnosticRefreshTask.value
            return
        }
        let task = Task { @MainActor in
            defer { diagnosticRefreshTask = nil }
            while diagnosticRefreshPending {
                diagnosticRefreshPending = false
                let revision = diagnosticRefreshRevision
                let summary = await DiagnosticLogStore.shared.issueSummary()
                // 清理前已在途的结果不能重新点亮旧提醒；清理会再请求最新摘要。
                guard revision == diagnosticRefreshRevision else { continue }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    self.summary = summary
                }
            }
        }
        diagnosticRefreshTask = task
        await task.value
    }

    func clear(reduceMotion: Bool) async {
        guard !isClearing else { return }
        isClearing = true
        diagnosticRefreshRevision += 1
        defer { isClearing = false }
        await DiagnosticLogStore.shared.markIssuesAcknowledged()
        await refresh(reduceMotion: reduceMotion)
    }
}

/// 状态 popover 内容。
private struct AppStatusPanel: View {
    let lastSyncedAt: Date?
    let syncState: SyncState
    let syncProgress: SyncProgress?
    let initialWarmupCoordinator: InitialRepoWarmupCoordinator
    let undoStarCleanup: UndoStarCleanupScheduler
    let backgroundTasks: AppBackgroundTaskSnapshot
    let mcpState: StarcatMCPService.State
    let mcpEnabled: Bool
    let browserPluginState: CompanionConfiguration.ServerStatus
    let browserPluginEnabled: Bool
    let githubStatusMonitor: GitHubStatusMonitor
    let serviceSummary: ServiceAvailabilitySummary
    let diagnosticSummary: DiagnosticLogSummary
    let isClearingDiagnostics: Bool
    let aiUsageRepository: any AIUsageRepositoryProtocol
    let billingAlerts: AIBackgroundBillingAlerts
    let onOpenModelSettings: () -> Void
    let relativePastDate: (Date) -> String
    let relativeFutureDate: (Date) -> String
    let onOpenDiagnostics: () -> Void
    let onClearDiagnostics: () -> Void
    let onOpenServices: () -> Void
    let onOpenMCP: () -> Void
    let onOpenBrowserPlugin: () -> Void
    let onOpenAIUsage: () -> Void
    let onOpenTask: (AppBackgroundTask.ID) -> Void
    let onCancelTask: (AppBackgroundTask.ID) -> Void
    let onOpenGeneralSettings: () -> Void
    let onOpenAbout: () -> Void
    let onOpenStorage: () -> Void
    let onOpenLocalAI: () -> Void
    let onOpenLabs: () -> Void
    let onOpenLocalAILogs: (String) -> Void

    @State private var tasksExpanded = false
    @State private var aiUsageSummary = AIUsageSummary.empty
    @State private var aiUsagePeakTokens = 0
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            ForEach(billingAlerts.alerts) { alert in
                billingCard(alert)
            }
            DisclosureScrollTarget(isExpanded: $tasksExpanded) { toggleExpansion in
                VStack(alignment: .leading, spacing: 12) {
                    overviewGrid(toggleExpansion: toggleExpansion)
                    if tasksExpanded, !backgroundTasks.tasks.isEmpty {
                        AppBackgroundTaskList(tasks: backgroundTasks.tasks, onOpen: onOpenTask, onCancel: onCancelTask)
                    }
                }
            }
            aiUsageCard
            LocalAIStatusSection(
                onOpenSettings: onOpenLocalAI,
                onOpenLayaSettings: onOpenLabs,
                onOpenLogs: onOpenLocalAILogs
            )
            integrationGrid
            diagnosticsRow
            undoStarRow
            footer
        }
        .task { await loadAIUsageSummary() }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: billingAlerts.alerts)
        .onChange(of: backgroundTasks.tasks.isEmpty) { _, isEmpty in
            if isEmpty { tasksExpanded = false }
        }
    }

    /// 首屏展示受影响的配置和工作量，打开设置时沿用宿主已有的浮层关闭顺序。
    private func billingCard(_ alert: AIBackgroundBillingAlerts.Alert) -> some View {
        let brand = alert.provider.kind.defaultProfileName
        let title = alert.provider.name == brand ? brand : "\(alert.provider.name) · \(brand)"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Label { Text(verbatim: title) } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                }
                .font(interfaceScale.font(.body, weight: .semibold))
                Spacer(minLength: 4)
                Text(verbatim: String(format: String.l10n("batchAI.panel.failedSummaryFormat"), alert.taskCount))
                    .monospacedDigit()
            }
            Text("ai.client.error.paymentRequired")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(AIBackgroundBillingAlerts.Kind.allCases, id: \.self) { kind in
                if let repos = alert.reposByKind[kind], !repos.isEmpty {
                    BillingTaskRow(kind: kind, repositories: repos)
                }
            }
            HStack {
                Button("rag.workspace.error.action.openAISettings.modelsSettings", action: onOpenModelSettings)
                Spacer()
                Button("toolbar.status.diagnostics.clear") { billingAlerts.dismiss(providerID: alert.id) }
            }
            .controlSize(.small)
            .focusEffectDisabled()
        }
        .font(interfaceScale.font(.caption))
        .padding(10)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .appStatusCardSurface(in: RoundedRectangle(cornerRadius: 8))
    }

    /// 仓库可能较多，默认仅展示各任务数量，需要识别具体失败项时再展开。
    private struct BillingTaskRow: View {
        let kind: AIBackgroundBillingAlerts.Kind
        let repositories: [Int64: String]
        @State private var expanded = false

        var body: some View {
            DisclosureScrollTarget(isExpanded: $expanded) { toggleExpansion in
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: toggleExpansion) {
                        HStack {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            Text(LocalizedStringKey(kind.titleKey))
                            Spacer()
                            Text(repositories.count, format: .number).monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    if expanded {
                        LazyVStack(alignment: .leading) {
                            ForEach(repositories.sorted { $0.value < $1.value }, id: \.key) { entry in
                                Text(verbatim: entry.value)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.leading, 14)
                    }
                }
            }
        }
    }

    private func loadAIUsageSummary() async {
        var calendar = Calendar.current
        calendar.locale = locale
        let now = Date()
        do {
            aiUsageSummary = try await aiUsageRepository.summary(
                filter: AIUsageFilter(timeRange: .today),
                now: now,
                calendar: calendar
            )
            // 没有日限额，进度条用「今日 / 近 7 天单日峰值」做相对值，避免画一个假的 40%。
            let week = try await aiUsageRepository.statistics(
                filter: AIUsageFilter(timeRange: .sevenDays),
                now: now,
                calendar: calendar,
                recentLimit: 1
            )
            aiUsagePeakTokens = max(
                week.daily.map(\.totalTokens).max() ?? 0,
                aiUsageSummary.totalTokens
            )
        } catch {
            // 状态 popover 是轻量入口；查询失败不应该再制造一个全局诊断问题。
            aiUsageSummary = .empty
            aiUsagePeakTokens = 0
        }
    }

    @ViewBuilder
    private var diagnosticAccessory: some View {
        HStack(spacing: 6) {
            if diagnosticSummary.issueCount > 0 || isClearingDiagnostics {
                Button {
                    onClearDiagnostics()
                } label: {
                    // 原文案占位保持按钮宽度；处理中立即反馈，减少动态效果时用静态图标。
                    Text("toolbar.status.diagnostics.clear")
                        .opacity(isClearingDiagnostics ? 0 : 1)
                        .overlay {
                            if isClearingDiagnostics {
                                if reduceMotion {
                                    Image(systemName: "hourglass")
                                        .foregroundStyle(.secondary)
                                } else {
                                    ProgressView()
                                        .controlSize(.mini)
                                }
                            }
                        }
                }
                .controlSize(.small)
                .disabled(isClearingDiagnostics)
                .focusEffectDisabled()
                .accessibilityLabel(Text("toolbar.status.diagnostics.clear"))
            }
            Button("toolbar.status.diagnostics.open") {
                onOpenDiagnostics()
            }
            .controlSize(.small)
            .focusEffectDisabled()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: DockIconStyle.originalImage)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(verbatim: "Starcat")
                        .font(interfaceScale.font(.panelTitle, weight: .semibold))
                    brandStatusPill
                }
                Text("toolbar.status.brand.subtitle")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            AppStatusHeaderIconButton(helpKey: "toolbar.status.settings", action: onOpenGeneralSettings) {
                Image(systemName: "gearshape")
                    .font(interfaceScale.font(.iconMedium, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            Rectangle()
                .fill(Color.secondary.opacity(0.22))
                .frame(width: 1, height: 16)

            Menu {
                Button("toolbar.status.more.about", action: onOpenAbout)
            } label: {
                Image(systemName: "ellipsis")
                    .font(interfaceScale.font(.iconMedium, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        Color.secondary.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 28)
            .focusEffectDisabled()
            .help("toolbar.status.more.about")
        }
    }

    private var brandStatusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(brandStatusTint)
                .frame(width: 6, height: 6)
            Text(brandStatusKey)
                .font(interfaceScale.font(.captionSmall, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func overviewGrid(toggleExpansion: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: AppStatusPanelMetrics.gridSpacing) {
            AppStatusOverviewCard(
                title: "toolbar.status.sync.title",
                value: syncCardValue,
                caption: syncCardCaption,
                tint: syncTint
            ) {
                statusGlyph(syncIcon, tint: syncTint)
            }

            AppStatusOverviewCard(
                title: "toolbar.status.github.cardTitle",
                value: githubCardValue,
                caption: githubCardCaption,
                tint: githubStatusTint,
                action: { NSWorkspace.shared.open(GitHubStatusClient.statusPageURL) }
            ) {
                Image("github")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(githubStatusTint)
                    .accessibilityHidden(true)
            }

            // 卡片只展开列表，停止操作位于各任务行，避免整卡点击误开某种整理窗口。
            Button(action: toggleExpansion) {
                AppStatusOverviewCard(
                    title: "toolbar.status.tasks.title",
                    value: taskCardValue,
                    caption: String.l10n(backgroundTasks.captionKey),
                    tint: taskTint,
                    icon: { statusGlyph(taskIcon, tint: taskTint) },
                    accessory: {
                        if !backgroundTasks.tasks.isEmpty {
                            Image(systemName: tasksExpanded ? "chevron.down" : "chevron.right")
                                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                )
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(backgroundTasks.tasks.isEmpty)
        }
    }

    private var aiUsageCard: some View {
        AppStatusGroupCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(interfaceScale.font(.iconMedium, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("ai.usage.popover.title")
                        .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
                    Spacer(minLength: 8)
                    Button(action: onOpenAIUsage) {
                        HStack(spacing: 4) {
                            Text("ai.usage.open")
                            Image(systemName: "chevron.right")
                                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                        }
                        .font(interfaceScale.font(.caption, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }

                Text(verbatim: aiUsageSummaryLine)
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    ProgressView(value: aiUsageFraction)
                        .progressViewStyle(.linear)
                    if let percent = aiUsagePercentLabel {
                        Text(verbatim: percent)
                            .font(interfaceScale.font(.captionSmall, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private var integrationGrid: some View {
        HStack(alignment: .top, spacing: AppStatusPanelMetrics.gridSpacing) {
            AppStatusOverviewCard(
                title: "toolbar.status.services.title",
                value: serviceCardValue,
                caption: "",
                tint: serviceTint,
                showsChevron: true,
                action: onOpenServices
            ) {
                statusGlyph(serviceIcon, tint: serviceTint)
            }
            AppStatusOverviewCard(
                title: "toolbar.status.mcp.title",
                value: mcpCardValue,
                caption: "",
                tint: mcpTint,
                showsChevron: true,
                action: onOpenMCP
            ) {
                statusGlyph(mcpIcon, tint: mcpTint)
            }
            AppStatusOverviewCard(
                title: "toolbar.status.browserPlugin.title",
                value: browserPluginCardValue,
                caption: "",
                tint: browserPluginTint,
                showsChevron: true,
                action: onOpenBrowserPlugin
            ) {
                statusGlyph(browserPluginIcon, tint: browserPluginTint)
            }
        }
    }

    private var diagnosticsRow: some View {
        AppStatusActionRow(
            title: "toolbar.status.diagnostics.title",
            subtitle: diagnosticSubtitle,
            systemImage: diagnosticIcon,
            tint: diagnosticTint,
            showsChevron: false
        ) {
            diagnosticAccessory
        }
        .help(diagnosticSubtitle)
    }

    private var undoStarRow: some View {
        AppStatusActionRow(
            title: "toolbar.status.undoStar.title",
            subtitle: undoStarSubtitle,
            systemImage: "arrow.uturn.backward.circle",
            tint: .orange,
            action: onOpenStorage
        ) {
            EmptyView()
        }
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: String(
                format: String.l10n("toolbar.status.footer.versionFormat"),
                Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
            ))
            Spacer(minLength: 8)
            Text("toolbar.status.footer.tagline")
        }
        .font(interfaceScale.font(.captionSmall))
        .foregroundStyle(.secondary)
        .padding(.top, 2)
    }

    private func statusGlyph(_ systemImage: String, tint: Color) -> some View {
        Image(systemName: systemImage)
            .font(interfaceScale.font(.iconSmall, weight: .semibold))
            .foregroundStyle(tint)
            .symbolRenderingMode(.hierarchical)
    }

    private var brandStatusKey: LocalizedStringKey {
        if panelHasIssue { return "toolbar.status.brand.issue" }
        if panelIsBusy { return "toolbar.status.brand.busy" }
        return "toolbar.status.brand.running"
    }

    private var brandStatusTint: Color {
        if panelHasIssue { return .orange }
        if panelIsBusy { return .accentColor }
        return .green
    }

    private var panelHasIssue: Bool {
        if !billingAlerts.alerts.isEmpty { return true }
        if diagnosticSummary.issueCount > 0 { return true }
        if diagnosticSummary.storageUnavailable { return true }
        if githubStatusMonitor.hasRelevantIssue { return true }
        if serviceSummary.hasIssue { return true }
        if initialWarmupCoordinator.job?.phase == .paused { return true }
        if backgroundTasks.needsAttention { return true }
        if case .failed = mcpState { return true }
        if case .failed = browserPluginState { return true }
        if case .failed = syncState { return true }
        if case .rateLimited = syncState { return true }
        return false
    }

    private var panelIsBusy: Bool {
        if case .syncing = syncState { return true }
        return backgroundTasks.isRunning
    }

    private var syncCardValue: String {
        switch syncState {
        case .syncing:
            return String.l10n("toolbar.status.sync.syncingShort")
        case .completed(let at):
            return relativePastDate(at)
        case .failed(let message):
            return message
        case .rateLimited(let retryAt):
            if RelativeTimeText.isImmediateDeadline(retryAt) {
                return String.l10n("toolbar.status.sync.rateLimitedRetryNow")
            }
            return String(format: String.l10n("toolbar.status.sync.rateLimitedFormat"), relativeFutureDate(retryAt))
        case .idle:
            if let lastSyncedAt {
                return relativePastDate(lastSyncedAt)
            }
            return String.l10n("toolbar.status.sync.notYet")
        }
    }

    private var syncCardCaption: String {
        switch syncState {
        case .syncing:
            if let progress = syncProgress, let total = progress.total {
                return String(format: String.l10n("toolbar.status.sync.progressFormat"), progress.current, total)
            }
            return String.l10n("toolbar.status.sync.running")
        case .completed:
            return String.l10n("toolbar.status.sync.upToDate")
        case .idle:
            return lastSyncedAt != nil ? String.l10n("toolbar.status.sync.upToDate") : ""
        case .failed, .rateLimited:
            return ""
        }
    }

    private var githubCardValue: String {
        if githubStatusMonitor.isChecking && githubStatusMonitor.snapshot == nil {
            return String.l10n("toolbar.status.github.checking")
        }
        guard let snapshot = githubStatusMonitor.snapshot else {
            return String.l10n("toolbar.status.github.unavailable")
        }
        // 卡片宽度放不下 "API Requests 正常"；短状态词才能和另外两张保持同一 14pt，避免再压字号。
        switch snapshot.apiRequestsStatus {
        case .operational: return String.l10n("toolbar.status.github.cardState.operational")
        case .degradedPerformance: return String.l10n("toolbar.status.github.cardState.degraded")
        case .partialOutage: return String.l10n("toolbar.status.github.cardState.partialOutage")
        case .majorOutage: return String.l10n("toolbar.status.github.cardState.majorOutage")
        case .underMaintenance: return String.l10n("toolbar.status.github.cardState.maintenance")
        case .unknown: return String.l10n("toolbar.status.github.cardState.unknown")
        }
    }

    private var githubCardCaption: String {
        guard let snapshot = githubStatusMonitor.snapshot else { return "" }
        return relativePastDate(snapshot.fetchedAt)
    }

    private var taskCardValue: String {
        let count = backgroundTasks.count
        if count == 0 {
            return String.l10n("toolbar.status.tasks.emptyShort")
        }
        return String(format: String.l10n("toolbar.status.tasks.countFormat"), locale: locale, count)
    }

    private var aiUsageSummaryLine: String {
        String(
            format: String.l10n("ai.usage.popover.summaryFormat"),
            aiUsageSummary.totalTokens.formatted(.number.notation(.compactName).locale(locale)),
            aiUsageSummary.callCount
        )
    }

    private var aiUsageFraction: Double {
        guard aiUsagePeakTokens > 0 else { return 0 }
        return min(1, Double(aiUsageSummary.totalTokens) / Double(aiUsagePeakTokens))
    }

    private var aiUsagePercentLabel: String? {
        guard aiUsagePeakTokens > 0, aiUsageSummary.totalTokens > 0 else { return nil }
        let percent = Int((aiUsageFraction * 100).rounded())
        return String(format: String.l10n("toolbar.status.aiUsage.percentFormat"), percent)
    }

    private var serviceCardValue: String {
        if serviceSummary.hasChecked {
            return String(
                format: String.l10n("toolbar.status.services.cardCountFormat"),
                serviceSummary.availableCount,
                serviceSummary.totalCount
            )
        }
        return serviceSubtitle
    }

    private var mcpCardValue: String {
        switch mcpState {
        case .running:
            return String.l10n("toolbar.status.mcp.running")
        case .failed(let message):
            return String(format: String.l10n("toolbar.status.mcp.failedFormat"), message)
        case .stopped:
            return mcpEnabled
                ? String.l10n("toolbar.status.mcp.stopped")
                : String.l10n("toolbar.status.mcp.disabled")
        }
    }

    private var browserPluginCardValue: String {
        switch browserPluginState {
        case .running:
            return String.l10n("settings.integration.browserPlugin.status.running")
        case .starting:
            return String.l10n("settings.integration.browserPlugin.status.starting")
        case .failed(let failure):
            return failure.localizedDescription
        case .stopped:
            return browserPluginEnabled
                ? String.l10n("settings.integration.browserPlugin.status.stopped")
                : String.l10n("toolbar.status.browserPlugin.disabled")
        }
    }

    private var undoStarSubtitle: String {
        guard let lastCleanup = undoStarCleanup.lastCleanupAt else {
            return String.l10n("toolbar.status.undoStar.empty")
        }
        let count = undoStarCleanup.lastCleanupCount
        if count > 0 {
            return String(
                format: String.l10n("toolbar.status.undoStar.lastCleanupWithCount"),
                count,
                relativePastDate(lastCleanup)
            )
        }
        return String(
            format: String.l10n("toolbar.status.undoStar.lastCleanup"),
            relativePastDate(lastCleanup)
        )
    }

    private var syncIcon: String {
        switch syncState {
        case .syncing: return "arrow.triangle.2.circlepath"
        case .failed, .rateLimited: return "exclamationmark.triangle.fill"
        case .idle, .completed: return "checkmark.circle.fill"
        }
    }

    private var syncTint: Color {
        switch syncState {
        case .failed, .rateLimited: return .orange
        case .syncing: return .accentColor
        case .idle, .completed: return .green
        }
    }

    private var taskIcon: String {
        if backgroundTasks.needsAttention { return "exclamationmark.triangle" }
        return backgroundTasks.tasks.isEmpty ? "tray" : "checklist"
    }

    private var taskTint: Color {
        if backgroundTasks.needsAttention { return .orange }
        return backgroundTasks.tasks.isEmpty ? .secondary : .accentColor
    }

    private var serviceIcon: String {
        if serviceSummary.isChecking { return "arrow.triangle.2.circlepath" }
        if serviceSummary.hasIssue { return "exclamationmark.triangle.fill" }
        if serviceSummary.isAllAvailable { return "checkmark.circle.fill" }
        return "globe"
    }

    private var githubStatusTint: Color {
        if githubStatusMonitor.isChecking { return .accentColor }
        guard let status = githubStatusMonitor.snapshot?.apiRequestsStatus else { return .secondary }
        switch status {
        case .operational: return .green
        case .degradedPerformance, .partialOutage: return .orange
        case .majorOutage: return .red
        case .underMaintenance: return .accentColor
        case .unknown: return .secondary
        }
    }

    private var serviceTint: Color {
        if serviceSummary.hasIssue { return .orange }
        if serviceSummary.isAllAvailable { return .green }
        if serviceSummary.isChecking { return .accentColor }
        return .secondary
    }

    private var serviceSubtitle: String {
        if serviceSummary.isChecking && !serviceSummary.hasChecked {
            return String.l10n("toolbar.status.services.checking")
        }
        guard serviceSummary.hasChecked else {
            return String.l10n("toolbar.status.services.notChecked")
        }
        if serviceSummary.failedServices.isEmpty {
            return String(
                format: String.l10n("toolbar.status.services.availableFormat"),
                serviceSummary.availableCount,
                serviceSummary.totalCount
            )
        }
        let failed = serviceSummary.failedServices.map(\.rawValue).joined(separator: ", ")
        return String(
            format: String.l10n("toolbar.status.services.failedFormat"),
            serviceSummary.availableCount,
            serviceSummary.totalCount,
            failed
        )
    }

    private var mcpIcon: String {
        if case .failed = mcpState { return "exclamationmark.triangle.fill" }
        if case .running = mcpState { return "network" }
        return "network.slash"
    }

    private var mcpTint: Color {
        if case .failed = mcpState { return .orange }
        if case .running = mcpState { return .green }
        return .secondary
    }

    private var browserPluginIcon: String {
        if case .failed = browserPluginState { return "exclamationmark.triangle.fill" }
        if case .running = browserPluginState { return "puzzlepiece.extension.fill" }
        return "puzzlepiece.extension"
    }

    private var browserPluginTint: Color {
        if case .failed = browserPluginState { return .orange }
        if case .running = browserPluginState { return .green }
        if case .starting = browserPluginState { return .accentColor }
        return .secondary
    }

    private var diagnosticIcon: String {
        if diagnosticSummary.issueCount > 0 { return "stethoscope" }
        return diagnosticSummary.storageUnavailable ? "externaldrive.badge.exclamationmark" : "checkmark.seal"
    }

    private var diagnosticTint: Color {
        diagnosticSummary.issueCount > 0 || diagnosticSummary.storageUnavailable ? .orange : .secondary
    }

    private var diagnosticSubtitle: String {
        guard diagnosticSummary.issueCount > 0 else {
            if diagnosticSummary.storageUnavailable {
                return String.l10n("toolbar.status.diagnostics.storageUnavailable")
            }
            return String.l10n("toolbar.status.diagnostics.noRecords")
        }
        if let latest = diagnosticSummary.latestIssue {
            let summary = String.l10n(DiagnosticIssue.summaryKey(for: latest.summaryKey))
            let occurredAt = latest.date.formatted(.dateTime.locale(locale).month().day().hour().minute())
            let detail = String(format: String.l10n("toolbar.status.diagnostics.summaryFormat"), locale: locale,
                          diagnosticSummary.issueCount, diagnosticSummary.latestOccurrenceCount, summary, occurredAt)
            return diagnosticSummary.storageUnavailable
                ? String.l10n("toolbar.status.diagnostics.storageUnavailable") + "\n" + detail : detail
        }
        return String(format: String.l10n("toolbar.status.diagnostics.countFormat"), diagnosticSummary.issueCount)
    }
}
