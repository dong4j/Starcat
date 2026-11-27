//
//  RepoSkillAgentChip.swift
//  Starcat
//
//  Agent 安装胶囊：选择本批目标，现有覆盖单独显示，卸载从菜单确认。
//

import SwiftUI

/// 图标优先使用随包品牌资源，缺少素材时读取本地应用图标，最后使用明确的通用终端符号。
struct RepoSkillAgentChip: View {
    let session: RepoSkillSession
    let target: RepoSkillAgentTarget

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @State private var applicationIcon: NSImage?
    @State private var confirmsRemoval = false

    private var isInstalled: Bool { session.isInstalled(at: target.destinationID) }
    private var isSelected: Bool { session.selectedDestinationIDs.contains(target.destinationID) }
    private var isBusy: Bool {
        session.isInstalling && session.queue.contains {
            $0.destination.id == target.destinationID && ($0.status == .copying || $0.status == .waiting)
        }
    }
    private var hasConflict: Bool {
        !(session.checks[target.destinationID]?.conflicts.isDisjoint(with: session.activeSkillIDs) ?? true)
    }
    private var title: String {
        target.preset == .agents ? String.l10n("repo.skills.target.agents") : target.preset.agent.name
    }

    var body: some View {
        Button {
            session.toggleDestination(target.destinationID)
        } label: {
            HStack(spacing: 6) {
                logo
                    // Command Code 的轮廓铺满画布，留出光学校正，避免比其他品牌标识显大。
                    .padding(target.preset == .commandCode ? interfaceScale.scaled(1) : 0)
                    .frame(width: interfaceScale.scaled(17), height: interfaceScale.scaled(17))
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(interfaceScale.font(.caption, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Group {
                    if isBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: hasConflict ? "exclamationmark.circle" : isInstalled ? "checkmark.circle.fill" : isSelected ? "checkmark" : "plus")
                            .font(interfaceScale.font(.captionSmall, weight: .semibold))
                            .foregroundStyle(!hasConflict && isInstalled ? Color.green : .primary)
                    }
                }
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isSelected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.04), in: Capsule())
            .overlay {
                Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.14))
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(session.isInstalling || session.isLoading)
        .contextMenu {
            if session.canUninstall(at: target.destinationID) {
                Button("skills.assignment.uninstall", role: .destructive) {
                    confirmsRemoval = true
                }
            }
        }
        .confirmationDialog(
            "skills.assignment.uninstall", isPresented: $confirmsRemoval
        ) {
            Button("skills.assignment.uninstall", role: .destructive) { session.uninstallAgent(target.destinationID) }
        } message: {
            let agents = session.agentNames(at: target.destinationID)
            let path = session.destinations.first { $0.id == target.destinationID }?.displayPath ?? ""
            Text(verbatim: [agents, path].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        .help(tooltip)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(Text(LocalizedStringKey(coverageKey)))
        .task(id: target.applicationPath) {
            if let path = target.applicationPath { applicationIcon = NSWorkspace.shared.icon(forFile: path) }
        }
    }

    @ViewBuilder
    private var logo: some View {
        if let name = target.preset.agent.logo, let image = NSImage(named: "SkillAgent-\(name)") {
            // 彩色资源按原色显示；品牌本身的单色标识才随 primary 适配明暗主题。
            Image(nsImage: image)
                .renderingMode(image.isTemplate ? .template : .original)
                .resizable()
                .scaledToFit()
        } else if target.preset == .iFlow {
            Image("iflow").renderingMode(.original).resizable().scaledToFit()
        } else if let applicationIcon {
            Image(nsImage: applicationIcon).renderingMode(.original).resizable().scaledToFit()
        } else {
            Image(systemName: target.preset == .agents ? "folder" : "terminal")
                .resizable().scaledToFit().padding(1)
        }
    }

    private var coverageKey: String {
        hasConflict ? "repo.skills.target.conflict"
            : isInstalled ? "skills.workspace.coverage.covered" : "repo.skills.list.pending"
    }

    /// 使用实际安装路径解释共用目录；批量选择不会被误读成已经安装成功。
    private var tooltip: String {
        let path = session.destinations.first { $0.id == target.destinationID }?.displayPath ?? ""
        let selection = isSelected ? String.l10n("repo.skills.agents.batchSelected") : ""
        return [String.l10n(coverageKey), path, selection].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
