//
//  SkillDetailView.swift
//  Starcat
//
//  三栏工作台的主要阅读区。说明、文件、分配证据与版本各自独立，
//  外部条目只展示事实，尚未实现的写操作不生成占位按钮或乐观开关。
//

import SwiftUI

/// 默认页签随导航目的变化，用户在当前范围内可继续切换正文、文件和版本。
enum SkillDetailTab: String, CaseIterable, Identifiable {
    case overview
    case files
    case assignments
    case versions

    var id: Self { self }
    var titleKey: String { self == .assignments ? "skills.assignment.locations" : "skills.detail.tab.\(rawValue)" }
}

/// 消费稳定条目快照，切换选择时不会保留上一条目的正文。
struct SkillDetailView: View {
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.skillWorkspaceIsEmbedded) private var isEmbedded
    @Environment(AppDependencies.self) private var dependencies: AppDependencies?
    @Bindable var viewModel: SkillWorkspaceViewModel
    @Bindable var chrome: WorkspaceChromeState
    var presentsBatch = true
    var showsColumnControl = true
    let showComparison: () -> Void
    @State private var evaluationTask: SkillEvaluationPanelTaskLink?
    @State private var assignmentMode: SkillAssignmentMode = .link
    @State private var presentedItem: SkillLibraryItem?
    @State private var isContentVisible = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if viewModel.batch == nil {
                topBar
                Divider()
                SkillPlacementFeedback(viewModel: viewModel)
            }
            selectionContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(isEmbedded ? SkillEmbeddedWorkspaceSurface.reading : SkillWorkspaceSurface.reading,
                    ignoresSafeAreaEdges: isEmbedded ? [] : .all)
    }

    @ViewBuilder private var selectionContent: some View {
        if presentsBatch, let batch = viewModel.batch {
            switch batch {
            case .assignment(let ids, let targets):
                SkillBatchAssignmentSheet(
                    viewModel: viewModel, entryIDs: ids, initialTargetIDs: targets, close: { viewModel.batch = nil }
                )
            case .update(let ids):
                SkillBatchUpdateSheet(viewModel: viewModel, entryIDs: ids, close: { viewModel.batch = nil })
            }
        } else if let item = viewModel.selectedItem {
            VStack(alignment: .leading, spacing: 0) {
                header(presentedItem ?? item)
                    .disabled(presentedItem?.id != nil && presentedItem?.id != item.id)
                Picker("skills.workspace.selection.title", selection: Binding(
                    get: { selectedTab }, set: { viewModel.chosenTab = $0 }
                )) {
                    ForEach(SkillDetailTab.allCases) { tab in
                        Text(LocalizedStringKey(tab.titleKey)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 336, alignment: .leading)
                .padding(.horizontal, 30)
                .padding(.bottom, 20)
                Divider()
                Group {
                    if let presentedItem {
                        detail(presentedItem)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .opacity(isContentVisible ? 1 : 0)
                            .allowsHitTesting(isContentVisible && presentedItem.id == item.id)
                            .accessibilityHidden(!isContentVisible || presentedItem.id != item.id)
                    } else {
                        RepoSkillSkeletonView(layout: .manifest).padding(26)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .task(id: item.id) { await present(item) }
                .onChange(of: item) { _, updated in
                    if presentedItem?.id == updated.id { presentedItem = updated }
                }
                Divider()
                footer(item)
            }
        } else if viewModel.selectedIDs.count > 1 {
            batchSelection
        } else {
            ContentUnavailableView(
                "skills.workspace.selection.title",
                systemImage: "doc.text",
                description: Text("skills.workspace.selection.description")
            )
        }
    }

    /// 列表选择立即更新；阅读内容先退场，再切换快照并由阅读器等待当前文档就绪。
    private func present(_ item: SkillLibraryItem) async {
        if let presentedItem, presentedItem.id != item.id, isContentVisible {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withAnimation(.easeOut(duration: reduceMotion ? 0.06 : 0.12), completionCriteria: .removed) {
                    isContentVisible = false
                } completion: {
                    continuation.resume()
                }
            }
        }
        guard !Task.isCancelled else { return }
        presentedItem = item
        withAnimation(.easeOut(duration: reduceMotion ? 0.06 : 0.12)) { isContentVisible = true }
    }

    private var topBar: some View {
        SkillWorkspaceBar {
            Text(LocalizedStringKey(viewModel.selectedItem == nil
                                    ? "skills.workspace.selection.title" : selectedTab.titleKey))
                .font(interfaceScale.font(.bodyEmphasis))
                .lineLimit(1)
            Spacer()
            if let item = viewModel.selectedItem {
                Text(LocalizedStringKey(item.managementKind == .managed
                                        ? "skills.workspace.filter.managed" : "skills.workspace.filter.external"))
                    .font(interfaceScale.font(.caption)).foregroundStyle(.secondary).lineLimit(1)
                let members = viewModel.members(of: item)
                if members.count > 1 {
                    Menu {
                        Picker("skills.workspace.sources", selection: Binding(
                            get: { item.id }, set: viewModel.inspectMember
                        )) {
                            ForEach(members) { member in
                                Text(verbatim: Self.sourceLabel(member)).tag(member.id)
                            }
                        }
                    } label: {
                        Label("skills.workspace.sources", systemImage: "square.stack")
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
            Button {
                chrome.isPinned.toggle()
            } label: {
                Image(systemName: chrome.isPinned ? "pin.circle.fill" : "pin.circle")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(chrome.isPinned ? Color.accentColor : .secondary)
            .help(LocalizedStringKey(chrome.isPinned ? "workspace.chrome.unpin" : "workspace.chrome.pin"))
            if showsColumnControl {
                SkillBarButton(title: "workspace.chrome.hideRight", symbol: "sidebar.right") {
                    WorkspaceColumnVisibility.toggleRight(in: chrome, reduceMotion: reduceMotion)
                }
            }
        }
    }

    private func footer(_ item: SkillLibraryItem) -> some View {
        SkillWorkspaceBar(status: true) {
            if selectedTab == .versions {
                footerStatus(Text(LocalizedStringKey(item.updateState.titleKey)))
            } else if selectedTab == .assignments {
                footerStatus(Text("skills.detail.visibility.unverified"))
            } else if selectedTab == .files {
                footerStatus(Text(verbatim: viewModel.selectedFiles[item.id] ?? "SKILL.md"))
            }
            Spacer(minLength: 8)
            if selectedTab != .versions, let dependencies, dependencies.distributionGate.isAvailable(.externalToolBridge) {
                Button("skills.evaluation.action") { presentEvaluation(item, dependencies: dependencies) }
            }
            let available = viewModel.targets.filter {
                viewModel.currentTargetIDs.contains($0.id) && viewModel.placement(of: item, at: $0) == .available
            }
            if selectedTab == .versions, item.managementKind == .managed, viewModel.libraryEnvironment != nil {
                if item.hasUpdate {
                    Button("skills.update.review") { review(item.id, rollback: false) }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("skills.update.review") { review(item.id, rollback: false) }
                }
                Button("skills.update.rollback") { review(item.id, rollback: true) }
                    .disabled(!item.hasRollback)
            } else if selectedTab == .assignments, viewModel.currentAgent != nil, item.managementKind == .managed,
               !available.isEmpty, viewModel.libraryEnvironment != nil {
                if let target = available.first, available.count == 1 {
                    Button("skills.assignment.assign") { prepareAssignment(item, target: target) }
                        .buttonStyle(.borderedProminent).disabled(viewModel.isAssignmentBusy)
                } else {
                    Menu("skills.assignment.assign") {
                        ForEach(available) { target in
                            Button(target.names) { prepareAssignment(item, target: target) }
                        }
                    }
                    .disabled(viewModel.isAssignmentBusy)
                }
            } else if selectedTab == .assignments && item.managementKind == .external {
                Button("skills.detail.tab.files") { viewModel.chosenTab = .files }
            } else if selectedTab == .assignments {
                Button("skills.workspace.compare", action: showComparison)
                    .disabled(viewModel.placementTargets.isEmpty)
            } else {
                Button("skills.assignment.locations") { viewModel.chosenTab = .assignments }
            }
        }
    }

    /// 与左栏「本机扫描」同一套主要文案：单行，栏变窄时尾部截断。
    private func footerStatus(_ text: Text) -> some View {
        text
            .font(interfaceScale.font(.bodyEmphasis))
            .lineLimit(1)
            .truncationMode(.tail)
            .layoutPriority(-1)
    }

    private var selectedTab: SkillDetailTab {
        if let chosenTab = viewModel.chosenTab { return chosenTab }
        if (viewModel.placementEntryID != nil && viewModel.selectedItem?.id == viewModel.placementEntryID)
            || viewModel.currentAgent != nil || viewModel.navigation == .library(.attention)
            || viewModel.navigation == .library(.all) {
            return .assignments
        }
        return viewModel.navigation == .library(.updates) ? .versions : .overview
    }

    private var batchSelection: some View {
        let selected = viewModel.visibleItems.filter { viewModel.selectedIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("skills.workspace.selection.multiple").font(interfaceScale.font(.workspaceTitle))
                Spacer()
                Text(selected.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(26)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Array(selected.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 12) {
                            SkillWorkspaceIcon(name: item.name, size: 32)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.name).font(interfaceScale.font(.bodyEmphasis))
                                Text(verbatim: item.workspaceOrigin).font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            Spacer(minLength: 6)
                            if item.hasUpdate { SkillWorkspaceBadge(title: "skills.workspace.filter.updates", tint: .accentColor) }
                        }
                        .padding(10).listRowSurface(index: index)
                    }
                }
                .padding(.horizontal, 26)
            }
            Divider()
            SkillWorkspaceBar(status: true) {
                Spacer()
                Button("skills.batch.title") {
                    viewModel.batch = .assignment(selected.map(\.id), viewModel.currentTargetIDs)
                }
                .disabled(viewModel.libraryEnvironment == nil || !selected.contains { $0.managementKind == .managed })
                Button("skills.update.batch.title") { viewModel.batch = .update(selected.map(\.id)) }
                    .disabled(viewModel.libraryEnvironment == nil || !selected.contains(where: \.hasUpdate))
            }
        }
    }

    private func header(_ item: SkillLibraryItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                SkillWorkspaceIcon(name: item.name, size: 58)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.name)
                        .font(interfaceScale.font(size: 26, weight: .semibold))
                        .lineLimit(1).textSelection(.enabled)
                    HStack(spacing: 6) {
                        if !item.summary.isEmpty {
                            Text(verbatim: item.summary).lineLimit(1).truncationMode(.tail)
                            Text(verbatim: "·")
                        }
                        Text(verbatim: item.workspaceOrigin).lineLimit(1).truncationMode(.middle)
                    }
                    .font(interfaceScale.font(.body)).foregroundStyle(.secondary)
                    .help(item.summary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if item.managementKind == .external, viewModel.libraryEnvironment != nil,
                   let origin = item.locations.first(where: { $0.state == .present && $0.agentNames.isEmpty })
                    ?? item.locations.first(where: { $0.state == .present }) {
                    Button("skills.import.addToLibrary") {
                        viewModel.importPresentation = .discovered(item.id, URL(fileURLWithPath: origin.path), viewModel.currentAgent)
                    }
                    .fixedSize()
                } else if item.managementKind == .managed, viewModel.libraryEnvironment != nil {
                    Menu {
                        Button("skills.removal.title", role: .destructive) { remove(item.id) }
                    } label: {
                        Label("ai.assistant.chat.session.menu.help", systemImage: "ellipsis")
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                }
            }
            if let diagnostic = item.diagnostic {
                Label {
                    Text(verbatim: diagnostic)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(interfaceScale.font(.body))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(3)
                .help(diagnostic)
            }
        }
        .padding(.horizontal, 30).padding(.top, 28).padding(.bottom, 20)
    }

    @ViewBuilder
    private func detail(_ item: SkillLibraryItem) -> some View {
        ZStack(alignment: .topLeading) {
            switch selectedTab {
            case .overview, .files:
                SkillContentView(item: item, tab: selectedTab, refreshID: viewModel.contentRefreshID, selectedFile: Binding(
                    get: { viewModel.selectedFiles[item.id] ?? "SKILL.md" },
                    set: { viewModel.selectedFiles[item.id] = $0 }
                ))
                    .padding(.horizontal, 26).padding(.top, 20)
                    .detailContentTransition()
            case .assignments:
                ScrollView {
                    SkillAssignmentsView(item: item, viewModel: viewModel, agent: viewModel.currentAgent,
                                         mode: $assignmentMode, showsAssignmentButton: viewModel.currentAgent == nil)
                        .padding(26)
                }
                    .disclosureScrolling()
                    .id(item.id)
                    .detailContentTransition()
            case .versions:
                ScrollView {
                    versions(item).padding(30)
                }
                .detailContentTransition()
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.24), value: selectedTab)
    }

    /// 版本与回退历史独立呈现；首次入库时仍可阅读当前版本，不需要先打开回退对话框。
    private func versions(_ item: SkillLibraryItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("skills.update.local").font(interfaceScale.font(.bodyEmphasis))
            HStack(spacing: 14) {
                SkillSymbolTile(symbol: "clock", tint: .purple)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: item.name).font(interfaceScale.font(.rowTitle))
                    if let revision = item.revision {
                        Text(verbatim: revision).font(interfaceScale.font(.code))
                            .lineLimit(1).truncationMode(.middle).help(revision)
                    } else {
                        Text("skills.detail.version.unknown").font(interfaceScale.font(.caption))
                    }
                }
                Spacer()
                SkillWorkspaceBadge(title: LocalizedStringKey(item.updateState.titleKey), tint: item.hasUpdate ? .accentColor : .secondary)
            }
            .padding(16)
            .background(SkillWorkspaceSurface.inset, in: RoundedRectangle(cornerRadius: 8))
            if let message = item.updateMessage {
                Text(verbatim: message).font(interfaceScale.font(.body)).foregroundStyle(.secondary)
            }
            if item.managementKind == .managed, !item.hasRollback {
                Label("skills.update.noRollback", systemImage: "clock.arrow.circlepath")
                    .font(interfaceScale.font(.panelTitle))
                    .padding(22).frame(maxWidth: .infinity, alignment: .leading)
                    .background(SkillWorkspaceSurface.inset, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prepareAssignment(_ item: SkillLibraryItem, target: SkillAssignmentTarget) {
        Task {
            await viewModel.prepareAssignment(itemID: item.id, action: .assign,
                                              targetID: target.id, mode: assignmentMode)
        }
    }

    private func presentEvaluation(_ item: SkillLibraryItem, dependencies: AppDependencies) {
        let items = [SkillEvaluationPanelItem(target: .library(item.id), name: item.name, source: item.source)]
        SkillReviewWindowController.present(
            titleKey: "skills.evaluation.title", size: SkillReviewWindowController.evaluationSize,
            compactSize: SkillReviewWindowController.compactEvaluationSize
        ) { close in
            SkillEvaluationPanel(items: items, service: dependencies.skillEvaluation,
                                 rememberedTask: $evaluationTask, close: close)
                .onChange(of: dependencies.databaseScopeRevision) { close() }
                .appHostEnvironment(dependencies)
        }
    }

    private static func sourceLabel(_ member: SkillLibraryItem) -> String {
        let source = member.managementKind == .managed ? "Starcat" : member.externalLibraries.sorted().first
        let path = member.locations.first(where: { $0.isManagedRoot })?.path ?? member.locations.first?.path
        return [source, member.source ?? path].compactMap { $0 }.joined(separator: " · ")
    }

    private func remove(_ entryID: UUID) {
        SkillReviewWindowController.present(titleKey: "skills.removal.title", size: NSSize(width: 640, height: 540)) { close in
            if let dependencies {
                SkillRemovalReviewSheet(viewModel: viewModel, entryID: entryID, close: close)
                    .appHostEnvironment(dependencies)
            } else {
                SkillRemovalReviewSheet(viewModel: viewModel, entryID: entryID, close: close)
                    .appLocaleEnvironment()
            }
        }
    }

    private func review(_ entryID: UUID, rollback: Bool) {
        SkillReviewWindowController.present(
            titleKey: rollback ? "skills.update.rollback" : "skills.update.review", size: NSSize(width: 760, height: 640)
        ) { close in
            if let dependencies {
                SkillUpdateReviewSheet(viewModel: viewModel, entryID: entryID, rollback: rollback, close: close)
                    .appHostEnvironment(dependencies)
            } else {
                SkillUpdateReviewSheet(viewModel: viewModel, entryID: entryID, rollback: rollback, close: close)
                    .appLocaleEnvironment()
            }
        }
    }
}

/// 固定在内容上方。短暂隐藏右栏或筛选离开原条目时，结果仍能回到原回执。
struct SkillPlacementFeedback: View {
    @Bindable var viewModel: SkillWorkspaceViewModel

    var body: some View {
        if let result = viewModel.placementResult {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(
                        LocalizedStringKey("skills.operation.result.\(result.outcome.status.rawValue)"),
                        systemImage: result.outcome.isSuccess ? "checkmark.circle" : "exclamationmark.circle"
                    )
                    .font(.headline)
                    Text(LocalizedStringKey(result.plan.action.titleKey)).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if result.outcome.isSuccess, result.plan.action == .pause {
                        Button("skills.assignment.resume") {
                            Task {
                                await viewModel.prepareAssignment(
                                    itemID: result.plan.entry.id, action: .resume, assignmentID: result.plan.assignmentID
                                )
                            }
                        }
                        .disabled(viewModel.isAssignmentBusy)
                    } else if result.outcome.isSuccess {
                        Button("skills.assignment.locations") { viewModel.showPlacement(entryID: result.plan.entry.id) }
                    }
                    SheetCloseButton { viewModel.placementResult = nil }
                }
                Text(verbatim: result.plan.target.names + " · " + result.plan.target.resolvedParent)
                    .font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                if let message = result.outcome.message {
                    Text(verbatim: message).font(.caption).lineLimit(2).textSelection(.enabled)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.045))
        }
        if viewModel.isAssignmentBusy && viewModel.assignmentPreview == nil {
            ProgressView().controlSize(.small).padding(10)
        }
        if let error = viewModel.assignmentError {
            Label {
                Text(verbatim: error).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.circle")
            }
            .foregroundStyle(.secondary).padding(10)
        }
    }
}
