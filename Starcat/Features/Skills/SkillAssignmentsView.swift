//
//  SkillAssignmentsView.swift
//  Starcat
//
//  将自有分配与只读发现位置并列展示。任何写操作先生成含目标与共享影响的预览，
//  用户确认后才执行，界面不使用乐观 Toggle 冒充 Agent 已加载。
//

import SwiftUI

struct SkillAssignmentsView: View {
    let item: SkillLibraryItem
    let viewModel: SkillWorkspaceViewModel
    var agent: String? = nil
    var targetID: String? = nil
    @Binding var mode: SkillAssignmentMode
    var showsAssignmentButton = true

    private var observations: [SkillAssignmentObservation] { viewModel.observations[item.id, default: []] }
    private var targets: [SkillAssignmentTarget] { viewModel.targets.filter(inScope) }

    private var availableTargets: [SkillAssignmentTarget] {
        targets.filter { viewModel.placement(of: item, at: $0) == .available }
    }

    private var visibleObservations: [SkillAssignmentObservation] {
        observations.filter { inScope($0.assignment.target) }
    }

    private func inScope(_ target: SkillAssignmentTarget) -> Bool {
        (targetID == nil || target.id == targetID)
            && (agent == nil || target.agentIDs.contains { SkillAgentProfile.displayName(for: $0) == agent })
    }

    private var discoveredEntries: [[SkillLibraryLocationSummary]] {
        let managedPaths = Set(observations.map(\.assignment.targetPath))
        let aliases = viewModel.members(of: item).flatMap(\.locations).filter {
            !$0.isManagedRoot && !managedPaths.contains($0.physicalEntry ?? $0.path) && !$0.agentNames.isEmpty
                && (targetID == nil || SkillWorkspaceViewModel.directory(of: $0) == targetID)
                && (agent == nil || $0.agentNames.contains(agent ?? ""))
        }
        return Dictionary(grouping: aliases, by: { $0.physicalEntry ?? $0.path })
            .sorted { $0.key < $1.key }.map { group in
                var seen: Set<String> = []
                return group.value.filter { seen.insert($0.path).inserted }
            }
    }

    var body: some View {
        let discovered = discoveredEntries
        let isScoped = agent != nil || targetID != nil
        VStack(alignment: .leading, spacing: 10) {
            if !isScoped { bodies.padding(.bottom, 16) }
            if item.managementKind == .managed, viewModel.libraryEnvironment != nil {
                if isScoped, !availableTargets.isEmpty {
                    availableSection
                }
                if !visibleObservations.isEmpty { Text("skills.assignment.locations").font(.headline) }
                ForEach(Array(visibleObservations.enumerated()), id: \.element.id) { index, observation in
                    observationRow(observation, index: index)
                }
            }
            ForEach(Array(targets.enumerated()), id: \.element.id) { index, target in
                if let match = item.otherTargets[target.id],
                   !discovered.contains(where: { $0.contains { SkillWorkspaceViewModel.directory(of: $0) == target.id } }) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: match == .matching ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(.secondary).frame(width: 24)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: target.workspaceTitle).font(.headline)
                            Text(verbatim: SkillWorkspacePath.display(
                                URL(fileURLWithPath: target.resolvedParent).appendingPathComponent(item.name).path
                            ))
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        SkillWorkspaceBadge(title: match == .matching
                                            ? "skills.workspace.coverage.covered" : "repo.skills.target.conflict",
                                            tint: match == .matching ? .green : .orange)
                    }
                    .padding(8)
                    .listRowSurface(index: index)
                }
            }
            if !discovered.isEmpty && visibleObservations.isEmpty {
                Text("skills.assignment.discovered").font(.headline)
            }
            ForEach(Array(discovered.enumerated()), id: \.offset) { index, entries in
                if let location = entries.first {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: location.kind == .symbolicLink ? "link" : "doc.on.doc")
                            .foregroundStyle(.secondary).frame(width: 24)
                        let names = Set(entries.flatMap(\.agentNames)).sorted()
                        let target = viewModel.placementTargets.first { $0.id == SkillWorkspaceViewModel.directory(of: location) }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: target?.workspaceTitle ?? names.joined(separator: " · "))
                                .font(.headline).foregroundStyle(.primary).lineLimit(1)
                                .help(names.joined(separator: " · "))
                            ForEach(entries) { alias in
                                Text(verbatim: SkillWorkspacePath.display(alias.path))
                                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(alias.path)
                            }
                            if names.count > 1 {
                                Text(verbatim: names.joined(separator: " · "))
                                    .font(.caption).lineLimit(1).help(names.joined(separator: " · "))
                            }
                        }
                        Spacer()
                        SkillWorkspaceBadge(title: LocalizedStringKey(
                            location.state == .present
                                ? (location.kind == .symbolicLink ? "skills.workspace.externalLink" : "skills.detail.external")
                                : "skills.detail.location.\(location.state.rawValue)"
                        ))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 8)
                    .listRowSurface(index: index)
                    .foregroundStyle(.secondary)
                }
            }
            if discovered.isEmpty, visibleObservations.isEmpty, availableTargets.isEmpty,
               !targets.contains(where: { item.otherTargets[$0.id] != nil }) {
                Text("skills.detail.assignments.none").foregroundStyle(.secondary)
            }
            if targetID == nil {
                let variants = viewModel.otherVariants(of: item)
                if !variants.isEmpty {
                    Divider()
                    Text("skills.workspace.sameName").font(.headline)
                    ForEach(variants) { variant in
                        HStack {
                            if let path = variant.locations.first?.path ?? variant.source {
                                Text(verbatim: path).font(.caption.monospaced()).truncationMode(.middle).lineLimit(1).help(path)
                            }
                            Spacer()
                            Button("skills.assignment.locations") { viewModel.showPlacement(entryID: variant.id) }
                        }
                    }
                }
            }
            if !isScoped, item.managementKind == .managed, !availableTargets.isEmpty, viewModel.libraryEnvironment != nil {
                // 本机盘点优先显示现有入口。新增分配仍在原页，展开后才占用阅读空间。
                DisclosureGroup {
                    availableSection
                } label: {
                    Label("skills.assignment.assign", systemImage: "plus.circle").font(.headline)
                }
                .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text("skills.assignment.assign")))
                .padding(.top, 8)
            }
            if targetID != nil, item.managementKind == .external, !availableTargets.isEmpty,
               let location = item.locations.first(where: { $0.state == .present }), viewModel.libraryEnvironment != nil {
                Button("skills.import.addToLibrary") {
                    let consumer = availableTargets.first?.agentIDs.first.map(SkillAgentProfile.displayName)
                    viewModel.importPresentation = .discovered(item.id, URL(fileURLWithPath: location.path), consumer)
                }
            }
        }
    }

    private var availableSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if agent != nil || targetID != nil {
                Text("skills.batch.targets").font(.headline)
                ForEach(availableTargets) { target in
                    HStack(spacing: 14) {
                        SkillSymbolTile(symbol: "folder", tint: .accentColor)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: target.workspaceTitle).font(.headline).lineLimit(1)
                            Text(verbatim: SkillWorkspacePath.display(target.resolvedParent))
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(target.resolvedParent)
                            if target.agentIDs.count > 1 {
                                Text(verbatim: target.names).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(2).help(target.names)
                            }
                        }
                        Spacer()
                        SkillWorkspaceBadge(title: "skills.workspace.coverage.available")
                    }
                    .padding(14).background(SkillWorkspaceSurface.inset, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            Text("skills.assignment.mode.title").font(.headline)
            ForEach(SkillAssignmentMode.allCases) { choice in
                Button { mode = choice } label: {
                    HStack(spacing: 12) {
                        Image(systemName: mode == choice ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(mode == choice ? .primary : .secondary)
                        Text(LocalizedStringKey(choice.titleKey)).fontWeight(.medium)
                        Spacer()
                    }
                    .padding(12).contentShape(Rectangle())
                    .background(mode == choice ? Color.accentColor.opacity(0.11) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain).focusEffectDisabled()
                .accessibilityAddTraits(mode == choice ? .isSelected : [])
            }
            if showsAssignmentButton {
                HStack {
                    Spacer()
                    if let target = availableTargets.first, availableTargets.count == 1 {
                        Button("skills.assignment.assign") { prepare(.assign, targetID: target.id) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Menu("skills.assignment.assign") {
                            ForEach(availableTargets) { target in
                                Button(target.names) { prepare(.assign, targetID: target.id) }
                            }
                        }
                    }
                }
            }
        }
        .disabled(viewModel.isAssignmentBusy)
    }

    private func observationRow(_ observation: SkillAssignmentObservation, index: Int) -> some View {
        let target = viewModel.placementTargets.first { $0.id == observation.assignment.target.id }
            ?? observation.assignment.target
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: observation.assignment.mode == .link ? "link" : "doc.on.doc")
                    .foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: target.workspaceTitle).font(.headline).lineLimit(1).help(target.names)
                    Text(verbatim: SkillWorkspacePath.display(observation.assignment.targetPath))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(observation.assignment.targetPath)
                    if target.agentIDs.count > 1 {
                        Text(verbatim: target.names).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                SkillWorkspaceBadge(title: LocalizedStringKey(observation.state == .copied
                    ? SkillAssignmentMode.copy.titleKey : "skills.assignment.state.\(observation.state.rawValue)"),
                                    tint: observation.state == .linked ? .green : .secondary)
            }
            HStack {
                if observation.state == .paused || (observation.state == .missing && observation.assignment.mode == .link) {
                    Button(LocalizedStringKey(observation.state == .missing
                        ? "skills.assignment.repair" : "skills.assignment.resume")) {
                        prepare(.resume, assignmentID: observation.id)
                    }
                } else if observation.state == .linked {
                    Button("skills.assignment.pause", systemImage: "pause") { prepare(.pause, assignmentID: observation.id) }
                    Button("skills.assignment.materialize", systemImage: "doc.on.doc") { prepare(.materialize, assignmentID: observation.id) }
                }
                Menu {
                    Button("skills.assignment.uninstall", role: .destructive) {
                        prepare(.uninstall, assignmentID: observation.id)
                    }
                } label: {
                    Label("skills.assignment.uninstall", systemImage: "ellipsis")
                }
                .menuStyle(.borderedButton)
                Spacer()
            }
            .padding(.leading, 36)
            .disabled(viewModel.isAssignmentBusy || observation.state == .conflict)
        }
        .padding(8).listRowSurface(index: index)
    }

    /// 每个实际内容目录单独展示，软链接别名归入下方的使用位置。
    private var bodies: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("skills.workspace.contentRoots").font(.headline)
            ForEach(viewModel.members(of: item)) { member in
                let locations = member.locations.filter { $0.isManagedRoot || $0.agentNames.isEmpty && $0.kind == .directory }
                if locations.isEmpty, let location = member.locations.first(where: { $0.state == .present }) {
                    bodyRow(member, location: location)
                } else {
                    ForEach(locations) { location in bodyRow(member, location: location) }
                }
            }
        }
    }

    private func bodyRow(_ member: SkillLibraryItem, location: SkillLibraryLocationSummary) -> some View {
        HStack(spacing: 14) {
            SkillSymbolTile(symbol: "cube", tint: member.managementKind == .managed ? .accentColor : .teal)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: location.libraryName ?? member.source ?? (
                    member.managementKind == .managed ? "Starcat" : String.l10n("skills.detail.external")
                ))
                .font(.headline).lineLimit(1).truncationMode(.middle)
                Text(verbatim: SkillWorkspacePath.display(location.resolvedPath ?? location.path))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle).help(location.resolvedPath ?? location.path)
            }
            Spacer()
            if member.managementKind == .external, viewModel.members(of: item).count > 1,
               location.state == .present, viewModel.libraryEnvironment != nil {
                Button("skills.import.addToLibrary") {
                    let consumer = agent ?? viewModel.targets.first { $0.id == targetID }?.agentIDs.first
                        .map(SkillAgentProfile.displayName)
                    viewModel.importPresentation = .discovered(member.id, URL(fileURLWithPath: location.path), consumer)
                }
            } else {
                SkillWorkspaceBadge(title: member.managementKind == .managed
                                    ? "skills.workspace.filter.managed" : "skills.workspace.filter.external",
                                    tint: member.managementKind == .managed ? .accentColor : .secondary)
            }
        }
        .padding(14)
        .background(SkillWorkspaceSurface.inset, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)) }
    }

    private func prepare(_ action: SkillAssignmentAction, targetID: String? = nil, assignmentID: UUID? = nil) {
        Task {
            await viewModel.prepareAssignment(
                itemID: item.id, action: action, targetID: targetID, assignmentID: assignmentID,
                mode: action == .assign ? mode : nil
            )
        }
    }
}

/// 单项预览明确列出物理目录和全部逻辑入口，暂停／卸载都只作用于这一份链接。
struct SkillAssignmentReviewSheet: View {
    let plan: SkillAssignmentPlan
    let viewModel: SkillWorkspaceViewModel
    let isBusy: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkillReviewHeading(title: LocalizedStringKey(plan.action.titleKey), subtitle: plan.entry.manifestName,
                               closeDisabled: isBusy, close: cancel)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("skills.assignment.locations").font(.headline)
                    let path = URL(fileURLWithPath: plan.target.resolvedParent).appendingPathComponent(plan.entry.manifestName).path
                    pathRow(title: plan.target.workspaceTitle, path: path, symbol: plan.mode == .link ? "link" : "doc.on.doc",
                            badge: LocalizedStringKey(plan.action == .assign ? plan.mode.titleKey : plan.action.titleKey))
                    if plan.action == .uninstall || plan.action == .materialize {
                        let copies = viewModel.observations[plan.entry.id, default: []].filter {
                            $0.id != plan.assignmentID && $0.state == .copied
                        }
                        ForEach(copies) { copy in
                            pathRow(title: copy.assignment.target.workspaceTitle, path: copy.assignment.targetPath,
                                    symbol: "doc.on.doc", badge: "skills.assignment.mode.copy")
                        }
                        if let path = plan.previous?.contentPath {
                            pathRow(title: String.l10n("skills.workspace.contentRoots"), path: path,
                                    symbol: "cube", badge: "skills.workspace.filter.managed")
                        }
                    }
                    if let affected = plan.affectedLinkTargets {
                        ForEach(affected) { target in
                            pathRow(title: target.names, path: target.resolvedParent, symbol: "link",
                                    badge: "skills.assignment.repair")
                        }
                    }
                    if plan.target.agentIDs.count > 1 {
                        Label { Text(verbatim: plan.target.names) } icon: { Image(systemName: "person.2") }
                            .font(.callout).textSelection(.enabled)
                    }
                    Label("skills.assignment.notice", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary).padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(28).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SkillWorkspaceBar {
                if isBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button("common.cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(LocalizedStringKey(plan.action.titleKey), role: plan.action == .uninstall ? .destructive : nil, action: confirm)
                    .buttonStyle(.borderedProminent).tint(plan.action == .uninstall ? .red : .accentColor)
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(isBusy)
        }
        .frame(width: 760, height: 480).background(SkillWorkspaceSurface.reading)
        .interactiveDismissDisabled(isBusy)
    }

    private func pathRow(title: String, path: String, symbol: String, badge: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title).font(.headline)
                Text(verbatim: SkillWorkspacePath.display(path)).font(.caption.monospaced())
                    .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(path)
            }
            Spacer(minLength: 8)
            SkillWorkspaceBadge(title: badge)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Divider() }
    }
}
