//
//  AgentWorkspaceRunSurface.swift
//  Starcat
//
//  Agent 工作台中栏的稳定渲染边界。
//
//  左侧 Sidebar 的折叠动画会连续改变 NavigationSplitView 的列宽。中栏必须独立持有
//  Composer 与 Runtime 选择状态，避免根视图的几何变化重新构建输入框和模型菜单。
//

import AppKit
import SwiftUI

/// 会影响 Agent `knowledge_search` 工具装配结果的 RAG 配置快照。
///
/// Agent Runtime 会冻结整组 Tool Registry；如果设置页在工作台存活期间修改了回退策略，
/// 必须让 SwiftUI 观察到快照变化并重新装配，否则外部 Runtime 会继续使用旧 Provider。
struct AgentRuntimeKnowledgeConfigurationSnapshot: Equatable {
    let backendConfiguration: RAGBackendConfiguration
    let retrievalSettings: RAGRetrievalSettings
    let rerankConfiguration: RAGRerankConfiguration

    @MainActor
    init(settings: AppSettings) {
        backendConfiguration = settings.ragBackendConfiguration
        retrievalSettings = settings.ragRetrievalSettings
        rerankConfiguration = settings.ragRerankConfiguration
    }
}

private enum CodexProviderEndpointState: Equatable {
    case unknown
    case checking
    case available
    case unavailable
}

struct AgentWorkspaceRunSurface: View {

    private static let contextPickerPanelHeight: CGFloat = 420
    private static let contextPickerPanelGap: CGFloat = 12

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.locale) private var locale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @AppStorage(ExternalAgentRuntimePreferences.backendKey)
    private var externalRuntimeBackendRawValue = AgentRuntimeBackend.builtinLoop.rawValue
    @AppStorage(ExternalAgentRuntimePreferences.codexModelKey)
    private var preferredCodexModelID = ""
    @AppStorage(ExternalAgentRuntimePreferences.codexProviderKey)
    private var preferredCodexProviderID = ""
    @AppStorage(ExternalAgentRuntimePreferences.codexReasoningEffortKey)
    private var preferredCodexReasoningEffort = ""
    @AppStorage(ExternalAgentRuntimePreferences.deepSeekModelKey)
    private var preferredDeepSeekModel = DeepSeekHarnessRuntime.defaultModel
    @AppStorage(ExternalAgentRuntimePreferences.deepSeekProviderKey)
    private var preferredDeepSeekProviderID = ""
    @AppStorage(ExternalAgentRuntimePreferences.deepSeekReasoningEffortKey)
    private var preferredDeepSeekReasoningEffort = ""
    @State private var composerContentHeight: CGFloat = 0
    @State private var isComposerContextExpanded = false
    @State private var contextPickerInteractionController = ListInteractionSuppressionController()
    @State private var codexModelCatalog = CodexModelCatalog.empty
    @State private var codexProviderCatalog = CodexProviderCatalog.load()
    @State private var isLoadingCodexModelCatalog = false
    @State private var codexModelCatalogError: String?
    @State private var codexProviderEndpointStates: [String: CodexProviderEndpointState] = [:]
    /// 运行中的 Runtime 必须保持冻结；设置变更延后到当前 run 结束再装配。
    @State private var hasPendingKnowledgeConfigurationRefresh = false
    /// 服务商配置在 run 进行中变化时，内置 Loop 的模型快照同样延后重喂，
    /// 否则选中模型解析不到 profile，模型菜单会退回全量平铺（含已删配置的模型）。
    @State private var hasPendingModelCatalogRefresh = false
    @FocusState private var isContextPickerSearchFocused: Bool
    @Bindable var viewModel: AgentWorkspaceViewModel
    let restoreDraft: () -> AgentComposerDraft?

    private var knowledgeConfigurationSnapshot: AgentRuntimeKnowledgeConfigurationSnapshot {
        AgentRuntimeKnowledgeConfigurationSnapshot(settings: dependencies.settings)
    }

    var body: some View {
        VStack(spacing: 0) {
            runHeader
            Divider()
            ZStack(alignment: .bottom) {
                runTimeline

                if viewModel.isContextPickerPresented {
                    agentContextPicker
                        .padding(.horizontal, 16)
                        .padding(.bottom, Self.contextPickerPanelGap)
                        .zIndex(1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            composer
                .disabled(viewModel.loadingHistoryRunID != nil)
        }
        // 明确接受父栏宽度，不能让菜单的最小宽度把整个 VStack 撑大后居中裁切。
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            viewModel.refreshLocalizedDefinitions(availableAgentDefinitions)
            guard viewModel.beginWorkspaceConfiguration() else {
                await viewModel.initializeHistory()
                return
            }
            if dependencies.distributionGate.isAvailable(.externalAgentRuntime),
               let generalAgent = availableAgentDefinitions.first(where: { $0.id == "external-general-poc" }) {
                viewModel.selectAgent(generalAgent)
            }
            let repositoryCatalog = GRDBAgentRepositoryCatalog(database: dependencies.database)
            viewModel.configureContextProvider(RepositoryAgentRunContextProvider(
                repoRepository: dependencies.repoRepository,
                repositoryCatalog: repositoryCatalog
            ))
            viewModel.configureRunRepository(dependencies.agentRunRepository)
            viewModel.configureRepositoryCatalog(repositoryCatalog)
            if let draft = restoreDraft() { viewModel.restoreComposerDraft(draft) }
            refreshBuiltinModelOptions()
            normalizeRuntimeSelections()
            configureAgentRuntime()
            await viewModel.initializeHistory()
        }
        .task(id: codexCatalogTaskID) {
            await loadCodexModelCatalogIfNeeded()
        }
        .onChange(of: viewModel.selectedModelID) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: viewModel.selectedAgentID) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: locale.identifier) { _, _ in
            viewModel.refreshLocalizedDefinitions(availableAgentDefinitions)
            configureAgentRuntime()
        }
        .onChange(of: externalRuntimeBackendRawValue) { _, _ in
            viewModel.refreshLocalizedDefinitions(availableAgentDefinitions)
            configureAgentRuntime()
        }
        .onChange(of: preferredCodexModelID) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: preferredCodexProviderID) { _, _ in
            codexModelCatalog = .empty
            // 离开不可用 Provider 后允许下次重新选择并触发新预检，避免一次失败永久锁死菜单项。
            codexProviderEndpointStates = codexProviderEndpointStates.filter {
                $0.key == selectedCodexProviderID
            }
            configureAgentRuntime()
        }
        .onChange(of: preferredCodexReasoningEffort) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: preferredDeepSeekModel) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: preferredDeepSeekProviderID) { _, _ in
            normalizeDeepSeekSelection()
            configureAgentRuntime()
        }
        .onChange(of: preferredDeepSeekReasoningEffort) { _, _ in
            configureAgentRuntime()
        }
        .onChange(of: dependencies.settings.aiProviderProfiles) { _, _ in
            normalizeDeepSeekSelection()
            refreshBuiltinModelOptions()
            configureAgentRuntime()
        }
        .onChange(of: knowledgeConfigurationSnapshot) { _, _ in
            refreshRuntimeForKnowledgeConfigurationChange()
        }
        .onChange(of: viewModel.isRunning) { wasRunning, isRunning in
            guard wasRunning, !isRunning else { return }
            if hasPendingKnowledgeConfigurationRefresh {
                hasPendingKnowledgeConfigurationRefresh = false
                configureAgentRuntime()
            }
            if hasPendingModelCatalogRefresh {
                hasPendingModelCatalogRefresh = false
                refreshBuiltinModelOptions()
            }
        }
    }

    /// 服务商配置变化后重喂内置 Loop 的模型快照；ViewModel 在 run 进行中拒绝替换
    /// （保持一次 run 模型一致），此时挂起 pending，由 isRunning 收尾统一补刷。
    /// 不刷新的后果：选中模型解析不到 provider profile，模型菜单退回全量平铺。
    private func refreshBuiltinModelOptions() {
        if viewModel.isRunning {
            hasPendingModelCatalogRefresh = true
            return
        }
        viewModel.configureModelOptions(
            dependencies.knowledgeRAGChatModels,
            defaultProviderID: dependencies.settings.aiChatTask.providerID,
            defaultModelName: dependencies.settings.aiChatTask.resolvedModelName
        )
    }

    /// 每次模型选择变化都重建尚未启动的 Runtime；已经运行的实例由 ViewModel 拒绝替换，
    /// 从而保证一次 run 从首个 token 到最终 artifact 始终使用同一模型。
    private func configureAgentRuntime() {
        let preferredBackend = activeRuntimeBackend
        let starcatModelName = viewModel.availableModels
            .first(where: { $0.id == viewModel.selectedModelID })?
            .name
        let runtimeModelName: String?
        let runtimeReasoningEffort: String?
        let runtimeProviderName: String?
        let runtimeSelectionAvailable: Bool
        switch preferredBackend {
        case .codexAppServer:
            runtimeProviderName = selectedCodexProviderOption?.displayName ?? selectedCodexProviderID
            runtimeModelName = selectedCodexModelSelection?.modelName
            runtimeReasoningEffort = selectedCodexModelSelection?.reasoningEffort
            runtimeSelectionAvailable = selectedCodexProviderOption.map(isCodexProviderAvailable) ?? false
        case .deepSeekHarness:
            // JSON-RPC carrier 不提供目录查询；这里冻结设置页已验证 Provider 的能力快照。
            runtimeProviderName = selectedDeepSeekSelection?.provider.displayName
            runtimeModelName = selectedDeepSeekSelection?.model.name
            runtimeReasoningEffort = selectedDeepSeekSelection?.reasoningEffort
            runtimeSelectionAvailable = selectedDeepSeekSelection != nil
        case .builtinLoop:
            runtimeProviderName = selectedBuiltinProviderProfile?.displayName
            runtimeModelName = starcatModelName
            runtimeReasoningEffort = nil
            runtimeSelectionAvailable = true
        }
        viewModel.configureRuntimeSelection(
            backend: preferredBackend,
            providerName: runtimeProviderName,
            modelName: runtimeModelName,
            reasoningEffort: runtimeReasoningEffort,
            isAvailable: runtimeSelectionAvailable
        )
        viewModel.configureRuntime(dependencies.makeWorkspaceAgentRuntime(
            modelID: viewModel.selectedModelID, backend: preferredBackend,
            modelName: runtimeModelName, reasoningEffort: runtimeReasoningEffort,
            mode: viewModel.selectedAgent?.workflow.executionMode ?? .readonlyPlanning,
            localeIdentifier: locale.identifier, preferredLanguage: preferredOutputLanguage
        ))
    }

    private func refreshRuntimeForKnowledgeConfigurationChange() {
        guard !viewModel.isRunning else {
            // 当前 run 的工具与参数已经冻结，不能中途替换；完成后再让下一次请求读取新设置。
            hasPendingKnowledgeConfigurationRefresh = true
            return
        }
        configureAgentRuntime()
    }

    private var selectedCodexModelSelection: CodexModelSelection? {
        codexModelCatalog.resolvedSelection(
            preferredModelID: preferredCodexModelID.isEmpty ? nil : preferredCodexModelID,
            preferredReasoningEffort: preferredCodexReasoningEffort.isEmpty
                ? nil
                : preferredCodexReasoningEffort
        )
    }

    private var selectedCodexProviderID: String {
        codexProviderCatalog.resolvedProviderID(
            preferredProviderID: preferredCodexProviderID.isEmpty ? nil : preferredCodexProviderID
        )
    }

    private var selectedCodexProviderOption: CodexProviderOption? {
        codexProviderCatalog.providers.first(where: { $0.id == selectedCodexProviderID })
    }

    private func codexProviderEndpointState(for provider: CodexProviderOption) -> CodexProviderEndpointState {
        guard provider.requiresEndpointProbe else { return .available }
        return codexProviderEndpointStates[provider.id] ?? .unknown
    }

    private func isCodexProviderAvailable(_ provider: CodexProviderOption) -> Bool {
        guard provider.isSelectable else { return false }
        return codexProviderEndpointState(for: provider) == .available
    }

    private func isCodexProviderMenuSelectable(_ provider: CodexProviderOption) -> Bool {
        guard provider.isSelectable else { return false }
        switch codexProviderEndpointState(for: provider) {
        case .checking, .unavailable:
            return false
        case .unknown, .available:
            return true
        }
    }

    private func codexEndpointUnavailableMessage(for provider: CodexProviderOption) -> String {
        String(
            format: String.l10n("agent.workspace.runtime.codexEndpointUnavailable"),
            locale: locale,
            provider.displayName
        )
    }

    private var codexCatalogTaskID: String {
        "\(viewModel.selectedAgentID):\(activeRuntimeBackend.rawValue):\(selectedCodexProviderID)"
    }

    /// 目录失败时保留 Codex 服务端默认行为：UI 不回退展示 BYOK 模型，turn/start 也不
    /// 发送 model/effort 覆盖。本机桥接端点是例外：必须先预检，避免 Codex 自己进入
    /// 多轮网络重试；用户启动桥接服务后可从模型菜单点击重试。
    @MainActor
    private func loadCodexModelCatalogIfNeeded() async {
        guard activeRuntimeBackend == .codexAppServer else { return }
        isLoadingCodexModelCatalog = true
        defer { isLoadingCodexModelCatalog = false }
        codexModelCatalogError = nil
        let providerID = selectedCodexProviderID
        if let provider = selectedCodexProviderOption, provider.requiresEndpointProbe {
            codexProviderEndpointStates[provider.id] = .checking
            configureAgentRuntime()
            let isAvailable = await CodexProviderEndpointProbe().isAvailable(provider)
            guard !Task.isCancelled,
                  activeRuntimeBackend == .codexAppServer,
                  selectedCodexProviderID == providerID
            else { return }
            codexProviderEndpointStates[provider.id] = isAvailable ? .available : .unavailable
            configureAgentRuntime()
            guard isAvailable else {
                codexModelCatalog = .empty
                codexModelCatalogError = codexEndpointUnavailableMessage(for: provider)
                return
            }
        }
        do {
            let client = try ExternalAgentRuntimePreferences.makeCodexModelCatalogClient(
                providerID: providerID
            )
            let catalog = try await client.load()
            guard !Task.isCancelled,
                  activeRuntimeBackend == .codexAppServer,
                  selectedCodexProviderID == providerID
            else { return }
            codexModelCatalog = catalog
            if let selection = selectedCodexModelSelection {
                preferredCodexModelID = selection.modelID
                preferredCodexReasoningEffort = selection.reasoningEffort ?? ""
            }
            configureAgentRuntime()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, activeRuntimeBackend == .codexAppServer else { return }
            codexModelCatalog = .empty
            codexModelCatalogError = error.localizedDescription
            configureAgentRuntime()
        }
    }

    private var deepSeekProviderOptions: [DeepSeekRuntimeProviderOption] {
        DeepSeekRuntimeProviderCatalog.providers(settings: dependencies.settings)
    }

    private var selectedDeepSeekSelection: DeepSeekRuntimeSelection? {
        DeepSeekRuntimeProviderCatalog.resolvedSelection(
            settings: dependencies.settings,
            preferredProviderID: preferredDeepSeekProviderID.isEmpty ? nil : preferredDeepSeekProviderID,
            preferredModelName: preferredDeepSeekModel,
            preferredReasoningEffort: preferredDeepSeekReasoningEffort.isEmpty
                ? nil
                : preferredDeepSeekReasoningEffort
        )
    }

    private var selectedBuiltinProviderProfile: AIProviderProfile? {
        guard let model = viewModel.availableModels.first(where: { $0.id == viewModel.selectedModelID }) else {
            return nil
        }
        return dependencies.settings.aiProviderProfiles.first(where: { $0.id == model.providerID })
    }

    private func normalizeRuntimeSelections() {
        codexProviderCatalog = CodexProviderCatalog.load()
        preferredCodexProviderID = selectedCodexProviderID
        normalizeDeepSeekSelection()
    }

    private func normalizeDeepSeekSelection() {
        guard let selection = selectedDeepSeekSelection else { return }
        preferredDeepSeekProviderID = selection.provider.id
        preferredDeepSeekModel = selection.model.name
        preferredDeepSeekReasoningEffort = selection.reasoningEffort ?? ""
    }

    private var selectedRuntimeBackend: AgentRuntimeBackend {
        guard dependencies.distributionGate.isAvailable(.externalAgentRuntime) else {
            return .builtinLoop
        }
        return AgentRuntimeBackend(rawValue: externalRuntimeBackendRawValue) ?? .builtinLoop
    }

    /// 全局偏好只表达用户上一次选择；真正展示和执行的后端必须服从当前 Agent 契约。
    private var activeRuntimeBackend: AgentRuntimeBackend {
        viewModel.selectedAgent?.runtimePolicy.resolvedBackend(for: selectedRuntimeBackend)
            ?? selectedRuntimeBackend
    }

    private var availableRuntimeBackends: [AgentRuntimeBackend] {
        guard let policy = viewModel.selectedAgent?.runtimePolicy else {
            return AgentRuntimeBackend.allCases
        }
        return AgentRuntimeBackend.allCases.filter(policy.allowedBackends.contains)
    }

    private var availableAgentDefinitions: [AgentDefinition] {
        guard dependencies.distributionGate.isAvailable(.externalAgentRuntime) else {
            return BuiltInAgents.all
        }
        return ExternalAgentDefinitions.all + BuiltInAgents.all
    }

    /// 模型提示词使用英文语言名，避免只支持中英文而让其它 App locale 静默回退英语。
    private var preferredOutputLanguage: String {
        let languageCode = locale.language.languageCode?.identifier ?? "en"
        if languageCode == "zh" {
            return locale.language.script?.identifier == "Hant" ? "Traditional Chinese" : "Simplified Chinese"
        }
        return Locale(identifier: "en").localizedString(forLanguageCode: languageCode) ?? languageCode
    }

    /// 与 RAG `answerHeader` 同构：headline + caption + 上下 11pt，保证 Inspector 分割线水平对齐。
    private var runHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.selectedAgent?.title ?? String.l10n("agent.workspace.window.title"))
                    .font(agentFont(.headline, weight: .semibold))
                    .lineLimit(1)
                Text(viewModel.runTitle)
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(activeRuntimeBackend.displayName)
                .font(agentFont(.caption, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.06), in: Capsule())
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private var runTimeline: some View {
        ZStack {
            // 时间线已有 runIdentity 的折叠与跟随重置，不用 .id 再重建整棵消息树。
            AgentMessageTimelineView(viewModel: viewModel)
                .stableDetailTransition(value: "\(viewModel.selectedAgentID)|\(viewModel.selectedHistoryRunID ?? "")")
                .opacity(viewModel.loadingHistoryRunID == nil ? 1 : 0)
                .allowsHitTesting(viewModel.loadingHistoryRunID == nil)
                .accessibilityHidden(viewModel.loadingHistoryRunID != nil)
            if viewModel.loadingHistoryRunID != nil {
                RepoSkillSkeletonView(layout: .manifest)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.24), value: viewModel.loadingHistoryRunID)
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !viewModel.selectedRepoContexts.isEmpty || !viewModel.githubLinks.isEmpty {
                composerContextSection
                    .padding(.horizontal, 18)
            }

            agentComposerInputBox
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var agentComposerInputBox: some View {
        let canSubmit = viewModel.canSubmit
        let requiresCommandReturn = dependencies.settings.aiChatRequiresCommandReturn
        return AICommandComposerView {
            if !viewModel.attachments.isEmpty {
                attachmentStrip
            }

            if viewModel.selectedAgentRequiresRepositories, viewModel.selectedRepoContexts.isEmpty {
                Label("agent.workspace.context.singleRepositoryRequired", systemImage: "shippingbox")
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
            }

            if case .weeklyHotspots = viewModel.selectedAgent?.workflow.repositoryContext,
               viewModel.selectedRepoContexts.isEmpty {
                Label("agent.workspace.context.weeklyHotspotsAutomatic", systemImage: "calendar.badge.clock")
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
            }

            if activeRuntimeBackend == .builtinLoop, viewModel.selectedModelID == nil {
                Label("agent.workspace.model.required", systemImage: "cpu")
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
            } else if activeRuntimeBackend == .deepSeekHarness, selectedDeepSeekSelection == nil {
                Label("agent.workspace.runtime.providerRequired", systemImage: "server.rack")
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
            } else if activeRuntimeBackend == .codexAppServer,
                      let credentialKey = selectedCodexProviderOption?.credentialEnvironmentKey {
                Label(
                    String(
                        format: String.l10n("agent.workspace.runtime.codexCredentialBlocked"),
                        locale: locale,
                        credentialKey
                    ),
                    systemImage: "exclamationmark.triangle"
                )
                .font(agentFont(.caption))
                .foregroundStyle(.secondary)
            } else if activeRuntimeBackend == .codexAppServer,
                      let provider = selectedCodexProviderOption,
                      codexProviderEndpointState(for: provider) == .unavailable {
                Label(
                    codexEndpointUnavailableMessage(for: provider),
                    systemImage: "exclamationmark.triangle"
                )
                .font(agentFont(.caption))
                .foregroundStyle(.secondary)
            }

            AICommandTextEditor(
                text: $viewModel.prompt,
                placeholder: String.l10n("agent.workspace.composer.placeholder"),
                font: composerNSFont,
                maximumHeight: composerMaximumHeight,
                isEditable: !viewModel.isRunning,
                onHeightChange: { composerContentHeight = $0 },
                onMentionAnchorChange: { _ in },
                onCommand: handleComposerCommand
            )
            .frame(height: composerEditorHeight)
            .onChange(of: viewModel.prompt) { _, _ in
                viewModel.handlePromptChanged()
            }

            HStack(spacing: 8) {
                Button { viewModel.presentContextPicker() } label: {
                    Image(systemName: "plus")
                        .font(agentFont(.caption, weight: .semibold))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .foregroundStyle(.secondary)
                .disabled(viewModel.isRunning || !viewModel.selectedAgentSupportsRepositorySelection)
                .help("agent.workspace.repositoryPicker.title")

                // 菜单随可用宽度折行，发送与附件操作仍固定在右侧。
                // 单行固定尺寸菜单曾把标题、正文和输入框一起挤出中栏。
                RAGFlowLayout(spacing: 8) {
                    if dependencies.distributionGate.isAvailable(.externalAgentRuntime) {
                        runtimeBackendMenu
                    }

                    agentRuntimeModelControls

                    if !viewModel.selectedRepoContexts.isEmpty,
                       case .weeklyHotspots = viewModel.selectedAgent?.workflow.repositoryContext {
                        explicitModeMenu
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

                Button {
                    viewModel.attachTextFiles()
                } label: {
                    Image(systemName: "paperclip")
                        .font(agentFont(.caption))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .foregroundStyle(.secondary)
                .help("agent.workspace.attachment.help")
                .disabled(viewModel.isRunning)

                Button {
                    viewModel.webSearchEnabled.toggle()
                } label: {
                    Image(systemName: "globe")
                        .font(agentFont(.caption))
                        .foregroundStyle(viewModel.webSearchEnabled ? Color.accentColor : .secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            viewModel.webSearchEnabled ? Color.accentColor.opacity(0.14) : Color.clear,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(viewModel.isRunning || !dependencies.settings.externalContextEnabled)
                .help(viewModel.webSearchEnabled
                      ? "rag.workspace.composer.webSearch.on"
                      : "rag.workspace.composer.webSearch.off")

                Button {
                    if viewModel.isRunning {
                        viewModel.cancel()
                    } else {
                        viewModel.run()
                    }
                } label: {
                    Image(systemName: viewModel.isRunning ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(agentFont(.title2))
                        .foregroundStyle(viewModel.isRunning || canSubmit ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(!viewModel.isRunning && !canSubmit)
                .help(
                    viewModel.isRunning
                        ? "rag.workspace.composer.cancel"
                        : requiresCommandReturn
                        ? "settings.general.shortcuts.aiCommandReturn.description.on"
                        : "settings.general.shortcuts.aiCommandReturn.description.off"
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
    }

    private var composerNSFont: NSFont {
        MarkdownTypography.nativeFont(scale: interfaceScale, adjustment: dependencies.settings.readmeFontSizeAdjustment)
    }

    private var composerMinimumHeight: CGFloat {
        let lineHeight = composerNSFont.ascender - composerNSFont.descender + composerNSFont.leading
        return ceil(lineHeight * 2 + AICommandTextEditor.verticalInset * 2)
    }

    private var composerMaximumHeight: CGFloat { 118 * interfaceScale.multiplier }

    private var composerEditorHeight: CGFloat {
        min(max(composerContentHeight, composerMinimumHeight), composerMaximumHeight)
    }

    private func handleComposerCommand(_ command: AICommandTextEditor.Command) -> Bool {
        switch command {
        case .mentionTrigger:
            return viewModel.handleMentionTrigger()
        case .returnKey(let modifiers):
            if viewModel.isContextPickerPresented, !modifiers.contains(.command) {
                viewModel.selectHighlightedMention()
                return true
            }
            switch AIComposerKeyboardPolicy.action(
                for: modifiers,
                requiresCommandReturn: dependencies.settings.aiChatRequiresCommandReturn
            ) {
            case .send:
                if viewModel.isRunning {
                    viewModel.cancel()
                } else {
                    guard viewModel.canSubmit else { return true }
                    viewModel.run()
                }
                return true
            case .insertNewline:
                return false
            }
        case .upArrow:
            guard viewModel.isContextPickerPresented else { return false }
            viewModel.moveMentionSelection(by: -1)
            return true
        case .downArrow:
            guard viewModel.isContextPickerPresented else { return false }
            viewModel.moveMentionSelection(by: 1)
            return true
        case .escape:
            return viewModel.handleContextPickerEscape()
        }
    }

    private func composerContextChip(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(title)
        }
        .font(agentFont(.caption))
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .aiCommandAuxiliarySurface(cornerRadius: 7)
    }

    private var composerContextFlow: some View {
        RAGFlowLayout(spacing: 7) {
            ForEach(viewModel.selectedRepoContexts) { reference in
                HStack(spacing: 5) {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(.secondary)
                    Text(reference.fullName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Button { viewModel.removeRepoContext(reference) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                .font(agentFont(.caption))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .aiCommandAuxiliarySurface(cornerRadius: 7)
            }

            ForEach(viewModel.githubLinks) { link in
                composerContextChip("\(link.owner)/\(link.repository)", icon: "link")
            }
        }
        .aiCommandGlassContainer(spacing: 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composerContextCollapsedHeight: CGFloat {
        interfaceScale.scaled(32)
    }

    /// 与 RAG Composer 相同：一行放得下时直接展示，超过一行才折叠为摘要，避免大量
    /// 已选仓库持续挤占消息区；右侧清空按钮始终可见。
    private var composerContextSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if isComposerContextExpanded {
                HStack(spacing: 8) {
                    composerContextDisclosureButton(isExpanded: true)
                    clearComposerContextButton
                }
                composerContextFlow
            } else {
                HStack(spacing: 8) {
                    ViewThatFits(in: .vertical) {
                        composerContextFlow
                            .fixedSize(horizontal: false, vertical: true)
                        composerContextDisclosureButton(isExpanded: false)
                    }
                    .frame(
                        maxWidth: .infinity,
                        minHeight: composerContextCollapsedHeight,
                        maxHeight: composerContextCollapsedHeight,
                        alignment: .topLeading
                    )
                    clearComposerContextButton
                }
            }
        }
    }

    private func composerContextDisclosureButton(isExpanded: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                isComposerContextExpanded.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(agentFont(.caption2, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("agent.workspace.composer.contextDisclosure")
                    .font(agentFont(.caption, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if !viewModel.selectedRepoContexts.isEmpty {
                    Label(viewModel.selectedRepoContexts.count.formatted(), systemImage: "shippingbox")
                        .font(agentFont(.caption))
                        .foregroundStyle(.secondary)
                }
                if !viewModel.githubLinks.isEmpty {
                    Label(viewModel.githubLinks.count.formatted(), systemImage: "link")
                        .font(agentFont(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: composerContextCollapsedHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    @ViewBuilder
    private var clearComposerContextButton: some View {
        if !viewModel.selectedRepoContexts.isEmpty {
            Button {
                isComposerContextExpanded = false
                viewModel.clearSelectedRepoContexts()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(agentFont(.body, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("agent.workspace.composer.clearContext")
        }
    }

    /// Agent 与 RAG 共用同一种仓库选择交互，但候选范围仍由各自 ViewModel 决定。
    /// Agent 搜索全部已知项目；Star、知识库和公共 Feed 都只是可选筛选维度。
    private var agentContextPicker: some View {
        // 一个 body 周期只读取一次缓存投影，避免 header/list/footer 分别触发派生读取，
        // 也保证筛选结果计数和本轮显示行来自同一份快照。
        let candidates = viewModel.displayedMentionCandidates
        let totalCount = viewModel.repositoryPickerTotalCount
        let matchCount = viewModel.repositoryPickerMatchCount
        let isTruncated = viewModel.isRepositoryPickerTruncated
        // 行只接收本轮展示所需的值，避免滚动创建行时重复扫描选择数组或读取整个 ViewModel。
        let selectedRepoIDs = Set(viewModel.selectedRepoContexts.map(\.id))
        let selectionFull = selectedRepoIDs.count >= viewModel.maximumSelectedRepoContexts
        let highlightedRepoID = candidates.indices.contains(viewModel.highlightedMentionIndex)
            ? candidates[viewModel.highlightedMentionIndex].id
            : nil
        return VStack(alignment: .leading, spacing: 0) {
            agentContextPickerHeader(totalCount: totalCount)
            Divider()

            HStack(spacing: 8) {
                RAGContextPickerFilterControls(
                    sortOption: $viewModel.repositoryPickerSortOption,
                    filters: $viewModel.repositoryPickerFilters,
                    isFilterPresented: $viewModel.isContextPickerFilterPresented,
                    isLanguageAddPresented: $viewModel.isContextPickerLanguageAddPresented,
                    includeSignalFilters: false,
                    sortOptions: agentRepositorySortOptions,
                    additionalFilterItems: agentRepositorySourceFilterItems,
                    isAdditionalFilterActive: !viewModel.selectedRepositorySources.isEmpty,
                    onReset: { viewModel.resetRepositoryPickerFilters() }
                )

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(agentFont(.caption))
                        .foregroundStyle(.secondary)
                    TextField("agent.workspace.repositoryPicker.searchPlaceholder", text: $viewModel.contextPickerQuery)
                        .textFieldStyle(.plain)
                        .font(agentFont(.callout))
                        .focused($isContextPickerSearchFocused)
                        .onChange(of: viewModel.contextPickerQuery) { _, _ in
                            viewModel.handleContextPickerQueryChanged()
                        }
                        .onSubmit {
                            viewModel.selectHighlightedMention()
                        }
                        .onExitCommand {
                            _ = viewModel.handleContextPickerEscape()
                        }
                    if !viewModel.contextPickerQuery.isEmpty {
                        Button {
                            viewModel.clearContextPickerQuery()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(agentFont(.caption))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("agent.workspace.repositoryPicker.clearFilter")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)

            if candidates.isEmpty {
                Text("agent.workspace.repositoryPicker.emptyFilter")
                    .font(agentFont(.callout))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                            let isSelected = selectedRepoIDs.contains(candidate.id)
                            AgentContextPickerRepositoryRow(
                                candidate: candidate,
                                sources: viewModel.repositorySources(for: candidate.id),
                                isSelected: isSelected,
                                isHighlighted: candidate.id == highlightedRepoID,
                                isEnabled: isSelected || !selectionFull,
                                selectionLimit: viewModel.maximumSelectedRepoContexts,
                                rowIndex: index,
                                onToggle: { viewModel.toggleRepoContext(candidate) }
                            )
                            .equatable()
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onScrollPhaseChange { _, newPhase in
                    contextPickerInteractionController.update(isActive: newPhase != .idle)
                }
                .environment(
                    \.starcatListInteractionSuppressed,
                    contextPickerInteractionController.isSuppressed
                )
                .onDisappear {
                    contextPickerInteractionController.cancel()
                }
            }

            if isTruncated {
                Divider()
                Text(String(
                    format: String.l10n("agent.workspace.repositoryPicker.narrowHint"),
                    locale: locale,
                    candidates.count,
                    matchCount
                ))
                .font(agentFont(.caption))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 12, y: 5)
        .frame(height: Self.contextPickerPanelHeight)
        .onAppear { isContextPickerSearchFocused = true }
        .onChange(of: viewModel.isContextPickerPresented) { _, presented in
            isContextPickerSearchFocused = presented
        }
        .appLocaleEnvironment()
    }

    private func agentContextPickerHeader(totalCount: Int) -> some View {
        HStack(spacing: 8) {
            Text(String(
                format: String.l10n("agent.workspace.repositoryPicker.stats"),
                locale: locale,
                viewModel.selectedRepoContexts.count,
                viewModel.maximumSelectedRepoContexts,
                totalCount
            ))
            .font(agentFont(.caption, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

            Spacer(minLength: 4)

            Button {
                viewModel.clearSelectedRepoContexts()
            } label: {
                Text("agent.workspace.repositoryPicker.clearSelected")
                    .font(agentFont(.caption, weight: .semibold))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(.secondary)
            .disabled(viewModel.selectedRepoContexts.isEmpty)
            .help("agent.workspace.repositoryPicker.clearSelected")

            Button {
                viewModel.dismissContextPicker()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(agentFont(.caption))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("common.close")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var agentRepositorySortOptions: [RepoSortOption] {
        [.updatedDesc, .updatedAsc, .starsDesc, .starsAsc, .createdDesc, .createdAsc, .nameAsc, .nameDesc]
    }

    private var agentRepositorySourceFilterItems: [FilterMenuItem] {
        [.content(id: "agent-repository-sources", view: AnyView(agentRepositorySourceFilterSection))]
    }

    /// 来源是 Agent 筛选面板中的多选分组。多项之间按 OR 匹配，点选时保持面板打开，
    /// 便于连续组合 Weekly / Trending / Discovery 等数据来源。
    private var agentRepositorySourceFilterSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("agent.workspace.repositoryPicker.source.title", systemImage: "square.stack.3d.up")
                .foregroundStyle(.secondary)
            ForEach(AgentRepositorySource.allCases, id: \.self) { source in
                Toggle(isOn: repositorySourceBinding(source)) {
                    // 来源图标可能为 Lucide 资产或 SF 符号，统一经 BusinessIcon 渲染。
                    Label {
                        Text(source.title)
                    } icon: {
                        BusinessIcon(
                            source: source.iconSource,
                            pointSize: source.iconSource.isAsset ? 14 : 12
                        )
                    }
                }
            }
        }
    }

    private func repositorySourceBinding(_ source: AgentRepositorySource) -> Binding<Bool> {
        Binding(
            get: { viewModel.selectedRepositorySources.contains(source) },
            set: { isSelected in
                if isSelected {
                    viewModel.selectedRepositorySources.insert(source)
                } else {
                    viewModel.selectedRepositorySources.remove(source)
                }
                viewModel.highlightedMentionIndex = 0
            }
        )
    }

    private var agentModelMenu: some View {
        Menu {
            ForEach(builtinModelsForSelectedProvider) { model in
                Button {
                    viewModel.selectedModelID = model.id
                } label: {
                    if model.id == viewModel.selectedModelID {
                        Label(model.name, systemImage: "checkmark")
                    } else {
                        Text(model.name)
                    }
                }
            }
        } label: {
            Label(viewModel.selectedModelDisplayName, systemImage: "cpu")
                .font(agentFont(.caption, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning || viewModel.availableModels.isEmpty)
        .help("rag.workspace.composer.model")
    }

    private var builtinModelsForSelectedProvider: [AIModelDescriptor] {
        guard let providerID = selectedBuiltinProviderProfile?.id else { return viewModel.availableModels }
        return viewModel.availableModels.filter { $0.providerID == providerID }
    }

    private var builtinProviderMenu: some View {
        Menu {
            ForEach(dependencies.settings.aiProviderProfiles.filter(\.isVerifiedConfiguration)) { profile in
                let firstModel = viewModel.availableModels.first(where: { $0.providerID == profile.id })
                Button {
                    if let firstModel { viewModel.selectedModelID = firstModel.id }
                } label: {
                    if profile.id == selectedBuiltinProviderProfile?.id {
                        Label(profile.displayName, systemImage: "checkmark")
                    } else {
                        Text(profile.displayName)
                    }
                }
                .disabled(firstModel == nil)
            }
        } label: {
            Label(selectedBuiltinProviderProfile?.displayName ?? "Provider", systemImage: "server.rack")
                .font(agentFont(.caption, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
        .help(String.l10n("agent.workspace.runtime.provider"))
    }

    /// Runtime 选择是 Direct 工作台的正式产品状态，和 Provider / Model 分开呈现。
    /// App Store 不显示该入口，并由 DistributionGate 在路由层再次强制使用内置 Loop。
    private var runtimeBackendMenu: some View {
        Menu {
            ForEach(availableRuntimeBackends, id: \.self) { backend in
                Button {
                    externalRuntimeBackendRawValue = backend.rawValue
                } label: {
                    if backend == activeRuntimeBackend {
                        Label(backend.displayName, systemImage: "checkmark")
                    } else {
                        Text(backend.displayName)
                    }
                }
            }
        } label: {
            Label(activeRuntimeBackend.displayName, systemImage: "terminal")
                .font(agentFont(.caption, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
        .help(String.l10n("agent.workspace.runtime.backend"))
    }

    @ViewBuilder
    private var agentRuntimeModelControls: some View {
        switch activeRuntimeBackend {
        case .codexAppServer:
            codexProviderMenu
            if isLoadingCodexModelCatalog, codexModelCatalog.models.isEmpty {
                ProgressView()
                    .controlSize(.small)
            }
            codexModelMenu
            if let selectedModel = selectedCodexModelOption,
               !selectedModel.supportedReasoningEfforts.isEmpty {
                codexReasoningEffortMenu(selectedModel)
            }
        case .deepSeekHarness:
            deepSeekProviderMenu
            deepSeekModelMenu
            if let model = selectedDeepSeekSelection?.model,
               !model.supportedReasoningEfforts.isEmpty {
                deepSeekReasoningEffortMenu(model)
            }
        case .builtinLoop:
            builtinProviderMenu
            agentModelMenu
        }
    }

    private var codexProviderMenu: some View {
        Menu {
            ForEach(codexProviderCatalog.providers) { provider in
                Button {
                    preferredCodexProviderID = provider.id
                } label: {
                    if provider.id == selectedCodexProviderID {
                        Label(provider.displayName, systemImage: "checkmark")
                    } else {
                        Text(provider.displayName)
                    }
                }
                .disabled(!isCodexProviderMenuSelectable(provider))
                .help(
                    provider.credentialEnvironmentKey.map { key in
                        String(
                            format: String.l10n("agent.workspace.runtime.codexCredentialBlocked"),
                            locale: locale,
                            key
                        )
                    } ?? (codexProviderEndpointState(for: provider) == .unavailable
                        ? codexEndpointUnavailableMessage(for: provider)
                        : provider.displayName)
                )
            }
        } label: {
            Label(
                selectedCodexProviderOption?.displayName ?? selectedCodexProviderID,
                systemImage: selectedCodexProviderOption.map(isCodexProviderAvailable) == false
                    ? "exclamationmark.triangle"
                    : "server.rack"
            )
                .font(agentFont(.caption, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
        .help(String.l10n("agent.workspace.runtime.codexProviderHelp"))
    }

    private var deepSeekProviderMenu: some View {
        Menu {
            if deepSeekProviderOptions.isEmpty {
                Text("agent.workspace.runtime.noVerifiedProvider")
            } else {
                ForEach(deepSeekProviderOptions) { provider in
                    Button {
                        preferredDeepSeekProviderID = provider.id
                        preferredDeepSeekModel = provider.models.first?.name ?? ""
                        preferredDeepSeekReasoningEffort = ""
                    } label: {
                        if provider.id == selectedDeepSeekSelection?.provider.id {
                            Label(provider.displayName, systemImage: "checkmark")
                        } else {
                            Text(provider.displayName)
                        }
                    }
                }
            }
        } label: {
            Label(
                selectedDeepSeekSelection?.provider.displayName ?? String.l10n("agent.workspace.runtime.provider"),
                systemImage: "server.rack"
            )
            .font(agentFont(.caption, weight: .semibold))
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning || deepSeekProviderOptions.isEmpty)
        .help(String.l10n("agent.workspace.runtime.deepSeekProviderHelp.modelsSettings"))
    }

    private var deepSeekModelMenu: some View {
        Menu {
            ForEach(selectedDeepSeekSelection?.provider.models ?? []) { model in
                Button {
                    preferredDeepSeekModel = model.name
                    preferredDeepSeekReasoningEffort = ""
                } label: {
                    if model.name == selectedDeepSeekSelection?.model.name {
                        Label(model.name, systemImage: "checkmark")
                    } else {
                        Text(model.name)
                    }
                }
            }
        } label: {
            Label(selectedDeepSeekSelection?.model.name ?? "—", systemImage: "cpu")
                .font(agentFont(.caption, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning || selectedDeepSeekSelection == nil)
        .help(String.l10n("rag.workspace.composer.model"))
    }

    private func deepSeekReasoningEffortMenu(_ model: DeepSeekRuntimeModelOption) -> some View {
        Menu {
            Button {
                preferredDeepSeekReasoningEffort = ""
            } label: {
                if preferredDeepSeekReasoningEffort.isEmpty {
                    Label("agent.workspace.runtime.default", systemImage: "checkmark")
                } else {
                    Text("agent.workspace.runtime.default")
                }
            }
            Divider()
            ForEach(model.supportedReasoningEfforts, id: \.self) { effort in
                Button {
                    preferredDeepSeekReasoningEffort = effort
                } label: {
                    if effort == preferredDeepSeekReasoningEffort {
                        Label(reasoningEffortDisplayName(effort), systemImage: "checkmark")
                    } else {
                        Text(reasoningEffortDisplayName(effort))
                    }
                }
            }
        } label: {
            Label(
                preferredDeepSeekReasoningEffort.isEmpty
                    ? String.l10n("agent.workspace.runtime.default")
                    : reasoningEffortDisplayName(preferredDeepSeekReasoningEffort),
                systemImage: "brain"
            )
            .font(agentFont(.caption, weight: .semibold))
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
    }

    private var selectedCodexModelOption: CodexModelOption? {
        guard let selection = selectedCodexModelSelection else { return nil }
        return codexModelCatalog.models.first(where: { $0.id == selection.modelID })
    }

    private var codexModelMenu: some View {
        Menu {
            if codexModelCatalog.models.isEmpty {
                Button("action.retry") {
                    Task { await loadCodexModelCatalogIfNeeded() }
                }
                .disabled(isLoadingCodexModelCatalog)
            } else {
                ForEach(codexModelCatalog.models) { model in
                    Button {
                        preferredCodexModelID = model.id
                        let selection = codexModelCatalog.resolvedSelection(
                            preferredModelID: model.id,
                            preferredReasoningEffort: preferredCodexReasoningEffort
                        )
                        preferredCodexReasoningEffort = selection?.reasoningEffort ?? ""
                    } label: {
                        if model.id == selectedCodexModelSelection?.modelID {
                            Label(model.displayName, systemImage: "checkmark")
                        } else {
                            Text(model.displayName)
                        }
                    }
                }
            }
        } label: {
            Label(
                selectedCodexModelSelection?.displayName ?? "Codex",
                systemImage: codexModelCatalogError == nil ? "cpu" : "exclamationmark.triangle"
            )
            .font(agentFont(.caption, weight: .semibold))
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
        .help(codexModelCatalogError ?? String.l10n("rag.workspace.composer.model"))
    }

    private func codexReasoningEffortMenu(_ model: CodexModelOption) -> some View {
        Menu {
            ForEach(model.supportedReasoningEfforts) { effort in
                Button {
                    preferredCodexReasoningEffort = effort.reasoningEffort
                } label: {
                    if effort.reasoningEffort == selectedCodexModelSelection?.reasoningEffort {
                        Label(reasoningEffortDisplayName(effort.reasoningEffort), systemImage: "checkmark")
                    } else {
                        Text(reasoningEffortDisplayName(effort.reasoningEffort))
                    }
                }
            }
        } label: {
            Label(
                reasoningEffortDisplayName(selectedCodexModelSelection?.reasoningEffort ?? ""),
                systemImage: "brain"
            )
            .font(agentFont(.caption, weight: .semibold))
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning)
    }

    private func reasoningEffortDisplayName(_ effort: String) -> String {
        switch effort.lowercased() {
        case "xhigh": "X-High"
        default: effort.capitalized
        }
    }

    private var explicitModeMenu: some View {
        Menu {
            Picker("", selection: $viewModel.explicitRepoMode) {
                Text("rag.workspace.repoMode.only").tag(AIComposerExplicitRepoMode.only)
                Text("rag.workspace.repoMode.prefer").tag(AIComposerExplicitRepoMode.prefer)
                Text("rag.workspace.repoMode.exclude").tag(AIComposerExplicitRepoMode.exclude)
            }
            .labelsHidden()
            .pickerStyle(.inline)
        } label: {
            Label(repoModeKey(viewModel.explicitRepoMode), systemImage: "scope")
                .font(agentFont(.caption, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(viewModel.isRunning || viewModel.selectedRepoContexts.isEmpty)
        .help("rag.workspace.composer.scope")
    }

    private func repoModeKey(_ mode: AIComposerExplicitRepoMode) -> LocalizedStringKey {
        switch mode {
        case .only: return "rag.workspace.repoMode.only"
        case .prefer: return "rag.workspace.repoMode.prefer"
        case .exclude: return "rag.workspace.repoMode.exclude"
        }
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(viewModel.attachments) { attachment in
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                        Text(attachment.name)
                            .lineLimit(1)
                        Button {
                            viewModel.removeAttachment(attachment)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("agent.workspace.attachment.remove")
                    }
                    .font(agentFont(.caption))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .aiCommandAuxiliarySurface(cornerRadius: 7)
                }
            }
            .aiCommandGlassContainer(spacing: 6)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - Helpers

    private enum AgentFontRole {
        case title2
        case headline
        case subheadline
        case body
        case callout
        case caption
        case caption2

        /// Maps local workspace roles onto the shared `DESIGN.md` typography tokens.
        var typography: StarcatTypography {
            switch self {
            case .title2:          return .workspaceTitle
            case .headline:        return .panelTitle
            case .subheadline:     return .rowTitle
            case .body:            return .body
            case .callout:         return .bodyEmphasis
            case .caption:         return .caption
            case .caption2:        return .captionSmall
            }
        }
    }

    private func agentFont(
        _ role: AgentFontRole,
        weight: Font.Weight? = nil,
        design: Font.Design = .default
    ) -> Font {
        interfaceScale.font(role.typography, weight: weight, design: design)
    }

    private func agentIconFont(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        interfaceScale.font(size: size, weight: weight)
    }

}
