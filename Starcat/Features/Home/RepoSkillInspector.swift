//
//  RepoSkillInspector.swift
//  Starcat
//
//  安装工作区右栏：Agent 胶囊直接操作、批量目标、授权目录与逐 Skill 的任务队列。
//

import SwiftUI

/// 右栏与左栏共享同一份会话状态；安装期间目录与选择全部锁定，只保留阅读能力。
struct RepoSkillInspector: View {
    let session: RepoSkillSession

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @State private var showsTargets = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if session.supportsInstallMode { librarySummary }
                DisclosureGroup(isExpanded: $showsTargets) {
                    configuration
                } label: {
                    HStack {
                        Text(session.isExport ? "repo.skills.install.export" : "skills.batch.targets")
                            .font(interfaceScale.font(.bodyEmphasis))
                        Spacer()
                        Text(session.selectedDestinations.count, format: .number)
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text("skills.batch.targets")))
                Divider()
                progress
                if !session.conflicts.isEmpty
                    && !(session.isUninstalling && (session.isInstalling || session.hasFailures || session.phase == .cancelled)) {
                    conflict
                }
            }
            // 始终显示滚动条时，尾侧保留避让，不让胶囊或操作按钮进入滚动条覆盖区。
            .padding(.leading, 24)
            .padding(.trailing, 30)
            .padding(.vertical, 20)
        }
        .disclosureScrolling()
        .background(SkillWorkspaceSurface.reading)
        .onAppear { showsTargets = session.selectedDestinations.isEmpty }
    }

    private var librarySummary: some View {
        let skills = session.skills.filter { session.activeSkillIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            Text("skills.workspace.contentRoots").font(interfaceScale.font(.bodyEmphasis))
            if let skill = skills.first, skills.count == 1 {
                VStack(alignment: .leading, spacing: 4) {
                    if let libraries = session.librariesBySkill[skill.id], !libraries.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Label("repo.skills.library.present", systemImage: "shippingbox")
                            Text(verbatim: libraries.joined(separator: " · ")).lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                    } else {
                        Text("repo.skills.install.fetchSource").foregroundStyle(.secondary)
                    }
                }
            } else if !skills.isEmpty {
                LabeledContent("repo.skills.library.present") {
                    HStack(spacing: 2) {
                        Text(skills.count { session.librariesBySkill[$0.id]?.isEmpty == false }, format: .number)
                        Text(verbatim: "/")
                        Text(skills.count, format: .number)
                    }
                    .monospacedDigit()
                }
                .foregroundStyle(.secondary)
            }
            Picker("skills.assignment.mode.title", selection: Binding(
                get: { session.installMode }, set: { session.installMode = $0 }
            )) {
                ForEach(SkillAssignmentMode.allCases) { mode in
                    Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                }
            }
            .pickerStyle(.segmented).fixedSize().disabled(session.isInstalling)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Spacer(minLength: 4)
                HStack(spacing: 10) {
                    Button("repo.skills.selection.all") { session.selectAllDestinations(true) }
                    Button("repo.skills.selection.clear") { session.selectAllDestinations(false) }
                }
                .font(interfaceScale.font(.caption))
                .disabled(session.isInstalling)
                .padding(.trailing, 12)
            }
            Divider()
            if !session.agentTargets.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    TagChipFlowLayout(spacing: 8, constrainsItemWidth: true) {
                        ForEach(session.agentTargets) { target in
                            RepoSkillAgentChip(session: session, target: target)
                        }
                    }
                    Text("repo.skills.agents.selectHint")
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
            }
            VStack(spacing: 0) {
                ForEach(Array(session.destinations.filter { $0.preset == nil }.enumerated()), id: \.element.id) { index, destination in
                    destinationRow(destination)
                        .listRowSurface(index: index)
                }
                if session.destinations.isEmpty {
                    Text("repo.skills.destination.choose")
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            HStack {
                if DistributionChannel.current.isDirect {
                    Menu("repo.skills.agents.more") {
                        ForEach(RepoSkillTargetPreset.allCases.filter { preset in
                            !session.agentTargets.contains { $0.preset == preset }
                        }) { preset in
                            Button(preset.agent.name) { Task { await session.addAgent(preset) } }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Spacer()
                Button("repo.skills.destination.choose") { session.chooseDirectory() }
            }
            .font(interfaceScale.font(.body))
            .controlSize(.regular)
            .padding(10)
            .disabled(session.isInstalling)
            if session.isExport {
                Text("repo.skills.install.exportNotice")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        }
    }

    /// 删除操作紧跟路径并独立于 Toggle，避免删除目录时误切换勾选状态。
    private func destinationRow(_ destination: RepoSkillDestination) -> some View {
        let isSelected = session.selectedDestinationIDs.contains(destination.id)
        let isPreset = destination.preset != nil
        let check = session.checks[destination.id]
        return VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(
                get: { isSelected },
                set: { _ in session.toggleDestination(destination.id) }
            )) {
                HStack(spacing: 6) {
                    Text(LocalizedStringKey(destinationTitle(destination)))
                        .font(interfaceScale.font(.body, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    destinationStatus(check)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 4)
            }
            .toggleStyle(.checkbox)
            .disabled(session.isInstalling)
            HStack(spacing: 6) {
                Text(verbatim: destination.displayPath)
                    .font(interfaceScale.font(.code))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(destination.url.path)
                if !isPreset {
                    Button {
                        session.removeDirectory(destination.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .fixedSize()
                    .help("repo.skills.target.remove")
                    .accessibilityLabel(Text("repo.skills.target.remove"))
                    .disabled(session.isInstalling)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 24)
            if destination.preset == .agents {
                Text("repo.skills.target.agentsNote")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 24)
            }
        }
        .padding(10)
        .contentShape(Rectangle())
    }

    private func destinationTitle(_ destination: RepoSkillDestination) -> String {
        switch destination.preset {
        case .agents: "repo.skills.target.agents"
        case .claudeCode: "repo.skills.target.claude"
        case .some(let preset): preset.agent.name
        case nil: "repo.skills.target.custom"
        }
    }

    /// 每个目录只显示它自己的覆盖状态：未选目录仍可核对，帮助决定是否勾选。
    @ViewBuilder
    private func destinationStatus(_ check: RepoSkillSession.DestinationCheck?) -> some View {
        if let error = check?.error {
            Label(String.l10n("repo.skills.error.authorization"), systemImage: "exclamationmark.circle.fill")
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.primary)
                .help(error)
        } else if let check {
            let installed = check.installed.count
            if !check.conflicts.isEmpty {
                Text("repo.skills.target.conflict")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.primary)
            } else if installed > 0, installed < session.skills.count {
                Text(String(format: String.l10n("repo.skills.target.partial"), installed, session.skills.count))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if installed > 0 {
                Label(String.l10n("repo.skills.install.installed"), systemImage: "checkmark.circle.fill")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.primary)
            } else if session.isCheckingDestination {
                ProgressView().controlSize(.small)
            } else {
                Text("repo.skills.list.pending")
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                sectionTitle(session.isUninstalling ? "repo.skills.uninstall.progress"
                             : session.phase == .ready ? "repo.skills.install.preflight" : "repo.skills.progress.title",
                             symbol: session.isUninstalling ? "trash" : "arrow.down.to.line")
                Spacer(minLength: 2)
                Text(session.displayedQueue.count, format: .number)
                    .font(interfaceScale.font(.caption))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 12)
            }
            if !session.displayedQueue.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { resultCounts }
                    VStack(alignment: .leading, spacing: 4) { resultCounts }
                }
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .bottom], 12)
            }
            Divider()
            LazyVStack(spacing: 12) {
                ForEach(session.displayedGroups) { group in
                    let items = group.items
                    let matchingCount = items.count {
                        session.phase == .ready ? $0.status == .waiting : $0.status == .succeeded
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(verbatim: group.skill.name)
                                .font(interfaceScale.font(.body, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(verbatim: "\(matchingCount)/\(items.count)")
                                .font(interfaceScale.font(.captionSmall))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            progressRow(item)
                                .listRowSurface(index: index)
                        }
                    }
                }
                if session.displayedQueue.isEmpty {
                    Text("repo.skills.progress.empty")
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder private var resultCounts: some View {
        let rows = session.displayedQueue
        if session.phase == .ready {
            Label {
                HStack(spacing: 4) {
                    Text(rows.count { $0.status == .waiting }, format: .number)
                    Text("skills.batch.ready")
                }
            } icon: { Image(systemName: "plus.circle") }
        } else {
            Label {
                HStack(spacing: 4) {
                    Text(rows.count { $0.status == .succeeded }, format: .number)
                    Text("skills.operation.result.succeeded")
                }
            } icon: { Image(systemName: "checkmark.circle.fill") }
        }
        Label {
            HStack(spacing: 4) {
                Text(rows.count { $0.status == .covered }, format: .number)
                Text("skills.workspace.coverage.covered")
            }
        } icon: { Image(systemName: "checkmark.circle") }
        Label {
            HStack(spacing: 4) {
                Text(rows.count { $0.status == .blocked || $0.status == .failed }, format: .number)
                Text("skills.workspace.filter.attention")
            }
        } icon: { Image(systemName: "exclamationmark.circle") }
    }

    /// 一行对应一个真实目录，先读目标，再读路径和本次动作；状态颜色只作辅助提示。
    private func progressRow(_ item: RepoSkillSession.Item) -> some View {
        let names = session.agentNames(at: item.destination.id)
        let path = URL(fileURLWithPath: item.destination.id).appendingPathComponent(item.skill.name).path
        let isBlocked = session.conflicts.contains { $0.id == item.id }
        let key = isBlocked ? "repo.skills.status.blocked" : statusKey(item)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.operation == .uninstall && item.status == .copying ? "trash" : statusSymbol(item.status))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: names.isEmpty ? item.destination.displayPath : names)
                    .font(interfaceScale.font(.bodyEmphasis)).lineLimit(1).help(names.isEmpty ? path : names)
                Text(verbatim: SkillWorkspacePath.display(path))
                    .font(interfaceScale.font(.code)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(path)
                if item.status == .copying {
                    RepoSkillItemProgress(item: item, showsBar: true)
                } else if let error = item.error {
                    Text(verbatim: error)
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.status == .copying {
                RepoSkillItemProgress(item: item, showsBar: false)
            } else {
                SkillWorkspaceBadge(title: LocalizedStringKey(key), tint: isBlocked ? .orange : statusColor(item.status))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// 决策卡按「Skill × 目录」展示，跳过与替换只影响当前目录。
    private var conflict: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("repo.skills.conflict.title", systemImage: "exclamationmark.circle.fill")
                .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
            Text("repo.skills.conflict.partial")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(session.conflicts.enumerated()), id: \.element.id) { index, item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.skill.name)
                        .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
                        .lineLimit(1)
                    Text(verbatim: item.destination.displayPath)
                        .font(interfaceScale.font(.code))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack {
                        Spacer()
                        Button("repo.skills.conflict.skip") { session.resolveConflict(item.id, replacing: false) }
                        if session.canReplace(item) {
                            Button("repo.skills.conflict.replace") { session.resolveConflict(item.id, replacing: true) }
                        }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .listRowSurface(index: index, cornerRadius: 6)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.5)) }
    }

    private func sectionTitle(_ key: LocalizedStringKey, symbol: String) -> some View {
        Label(key, systemImage: symbol)
            .font(interfaceScale.font(.bodyEmphasis, weight: .semibold))
            .lineLimit(1)
            .padding(12)
    }

    private func statusKey(_ item: RepoSkillSession.Item) -> String {
        if item.operation == .uninstall {
            switch item.status {
            case .copying: return "repo.skills.uninstall.running"
            case .succeeded: return "repo.skills.uninstall.succeeded"
            case .failed: return "repo.skills.uninstall.failed"
            case .waiting, .covered, .blocked, .cancelled: break
            }
        }
        return switch item.status {
        case .waiting: "repo.skills.status.waiting"
        case .covered: "skills.workspace.coverage.covered"
        case .blocked: "repo.skills.status.blocked"
        case .copying: "repo.skills.install.running"
        case .succeeded: session.isExport ? "repo.skills.install.exported" : "repo.skills.install.succeeded"
        case .failed: "repo.skills.install.failed"
        case .cancelled: "repo.files.cancelled"
        }
    }

    private func statusSymbol(_ status: RepoSkillSession.Status) -> String {
        switch status {
        case .waiting: "clock"
        case .covered: "checkmark.circle"
        case .blocked: "exclamationmark.triangle"
        case .copying: "arrow.down.circle"
        case .succeeded: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .cancelled: "stop.circle"
        }
    }

    private func statusColor(_ status: RepoSkillSession.Status) -> Color {
        switch status {
        case .waiting: .secondary
        case .covered: .green
        case .blocked: .orange
        case .copying: .accentColor
        case .succeeded: .green
        case .failed, .cancelled: .orange
        }
    }
}

/// 逐字节进度只使这段视图失效，不把整份安装队列重新布局。
private struct RepoSkillItemProgress: View {
    let item: RepoSkillSession.Item
    let showsBar: Bool
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        if showsBar {
            ProgressView(value: item.progress)
                .progressViewStyle(.linear)
                .tint(.accentColor)
        } else {
            Text(verbatim: "\(Int(item.progress * 100))%")
                .font(interfaceScale.font(.caption))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}
