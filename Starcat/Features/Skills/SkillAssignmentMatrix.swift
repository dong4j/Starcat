//
//  SkillAssignmentMatrix.swift
//  Starcat
//
//  并排核对同一份 Skill 在多个物理目录下的覆盖。打开单元格复用单项使用位置，
//  单元格检查与批量选区独立，关闭对照返回原来的目录列表。
//

import SwiftUI

/// 同一个目录只显示一列。入口详情在矩阵内打开，保留表格滚动位置。
struct SkillAssignmentMatrix: View {
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.skillWorkspaceIsEmbedded) private var isEmbedded
    let viewModel: SkillWorkspaceViewModel
    let sidebarHidden: Bool
    let close: () -> Void
    @State private var selected: Cell?
    @State private var showsBatch = false
    @State private var assignmentMode: SkillAssignmentMode = .link

    private struct Cell: Equatable {
        let entryID: UUID
        let targetID: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkillWorkspaceBar {
                SkillBarButton(title: "skills.evaluation.back", symbol: "chevron.left", action: close)
                    .padding(.leading, sidebarHidden ? 70 : 0)
                Text("skills.workspace.compare").font(interfaceScale.font(.bodyEmphasis))
                Spacer()
                Text(viewModel.selectedIDs.count, format: .number)
                    .font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
            }
            Divider()
            if !showsBatch { SkillPlacementFeedback(viewModel: viewModel) }
            ZStack {
                table
                    .opacity(showsBatch ? 0 : 1)
                    .accessibilityHidden(showsBatch)
                    .allowsHitTesting(!showsBatch)
                if showsBatch, case .assignment(let ids, let targets) = viewModel.batch {
                    SkillBatchAssignmentSheet(viewModel: viewModel, entryIDs: ids, initialTargetIDs: targets, close: {
                        viewModel.batch = nil
                        showsBatch = false
                    })
                }
            }
            Divider()
            SkillWorkspaceBar(status: true) {
                Text("skills.batch.notice").font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer()
                if !showsBatch {
                    Button("skills.evaluation.back", action: close).keyboardShortcut(.cancelAction)
                    if viewModel.selectedIDs.count > 1 {
                        Button("skills.batch.title", action: startBatch)
                            .buttonStyle(.borderedProminent).disabled(viewModel.libraryEnvironment == nil)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(isEmbedded ? SkillEmbeddedWorkspaceSurface.catalog : SkillWorkspaceSurface.reading)
    }

    private var table: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                Text("skills.workspace.compare").font(interfaceScale.font(size: 26, weight: .semibold))
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(Array(viewModel.visibleItems.enumerated()), id: \.element.id) { index, item in
                                row(item).listRowSurface(index: index)
                            }
                        } header: {
                            HStack(spacing: 8) {
                                Text(verbatim: "Skill").frame(width: 180, alignment: .leading)
                                ForEach(viewModel.placementTargets) { target in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: target.workspaceTitle).font(.headline)
                                        Text(verbatim: Self.displayPath(target.resolvedParent))
                                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(target.configuredPaths.joined(separator: "\n"))
                                    .frame(width: 160, alignment: .leading)
                                }
                            }
                            .font(.headline)
                            .padding(.vertical, 10)
                            .background(isEmbedded ? SkillEmbeddedWorkspaceSurface.catalog : SkillWorkspaceSurface.reading)
                        }
                    }
                }
            }
            .padding(26).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if let selected, let item = viewModel.items.first(where: { $0.id == selected.entryID }),
               let target = viewModel.placementTargets.first(where: { $0.id == selected.targetID }) {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text("skills.workspace.selection.title").font(.headline)
                            Spacer()
                            SheetCloseButton { self.selected = nil }
                        }
                        Text(verbatim: item.name).font(.title2.weight(.semibold))
                        Text(verbatim: target.workspaceTitle).font(.headline).help(target.names)
                        Text(verbatim: Self.displayPath(target.resolvedParent)).font(.caption.monospaced())
                            .textSelection(.enabled)
                        if target.agentIDs.count > 1 {
                            Label("skills.detail.shared", systemImage: "person.2")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        SkillAssignmentsView(item: item, viewModel: viewModel, targetID: target.id,
                                             mode: $assignmentMode)
                            .id(selected.entryID.uuidString + "|" + selected.targetID)
                    }
                    .padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .frame(width: 310)
            }
        }
    }

    private func row(_ item: SkillLibraryItem) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(isOn: Binding(
                    get: { viewModel.selectedIDs.contains(item.id) },
                    set: { selected in
                        if selected { viewModel.selectedIDs.insert(item.id) }
                        else { viewModel.selectedIDs.remove(item.id) }
                    }
                )) {
                    Text(verbatim: item.name).fontWeight(.medium)
                }
                .toggleStyle(.checkbox)
                if let source = item.source ?? item.externalLibraries.sorted().first {
                    Text(verbatim: source).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .frame(width: 180, alignment: .leading)
            ForEach(viewModel.placementTargets) { target in
                let state = viewModel.placement(of: item, at: target)
                let cell = Cell(entryID: item.id, targetID: target.id)
                Button {
                    selected = cell
                } label: {
                    Label(LocalizedStringKey(state.titleKey), systemImage: state.symbol)
                        .lineLimit(1)
                        .frame(width: 144, alignment: .leading)
                        .frame(minHeight: 45, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(selected == cell ? Color.accentColor.opacity(0.16) : SkillWorkspaceSurface.inset,
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityAddTraits(selected == cell ? .isSelected : [])
                .disabled(state == .unavailable)
                .accessibilityLabel(Text(verbatim: "\(item.name), \(target.names), \(String.l10n(state.titleKey))"))
            }
        }
        .padding(.vertical, 6)
    }

    private func startBatch() {
        let selected = viewModel.visibleItems.filter { viewModel.selectedIDs.contains($0.id) }
        viewModel.batch = .assignment(selected.map(\.id), viewModel.currentTargetIDs)
        showsBatch = true
    }

    private static func displayPath(_ value: String) -> String {
        (value as NSString).abbreviatingWithTildeInPath
    }
}
