//
//  SkillWorkspaceDirectoryPage.swift
//  Starcat
//
//  本机扫描范围与未来发现入口占用中栏和阅读区；页面只展示已有扫描快照，
//  第三方资料库保持只读，未配置目录时不展示演示数据。
//

import SwiftUI

struct SkillWorkspaceDirectoryPage: View {
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.skillWorkspaceIsEmbedded) private var isEmbedded
    let viewModel: SkillWorkspaceViewModel
    let isMarket: Bool
    let sidebarHidden: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SkillWorkspaceBar {
                SkillBarButton(title: "skills.evaluation.back", symbol: "chevron.left", action: close)
                    .padding(.leading, sidebarHidden ? 70 : 0)
                if isMarket {
                    Text("skills.workspace.market.title")
                } else {
                    Text("skills.workspace.scan.title")
                }
                Spacer()
                if !isMarket {
                    SyncIconButton(isRefreshing: viewModel.loadState == .loading,
                                   tooltip: String.l10n("repo.skills.scan.refresh"), action: viewModel.refreshLibrary)
                }
            }
            Divider()
            if isMarket {
                ContentUnavailableView {
                    Label("skills.workspace.market.title", systemImage: "storefront")
                } description: {
                    Text("skills.workspace.market.empty")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("skills.workspace.scan.title")
                                .font(interfaceScale.font(size: 26, weight: .semibold))
                            Text("skills.detail.visibility.unverified")
                                .font(interfaceScale.font(.body)).foregroundStyle(.secondary)
                        }
                        rootsSection("skills.workspace.agents", roots: viewModel.scanRoots.filter { $0.scope == .global })
                        rootsSection("skills.workspace.filter.managed", roots: viewModel.scanRoots.filter { $0.scope == .managed })
                        rootsSection("skills.workspace.filter.external", roots: viewModel.scanRoots.filter { $0.scope == .external })
                        if let message = viewModel.loadState.message {
                            Label {
                                Text(verbatim: message).textSelection(.enabled)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle")
                            }
                            .font(interfaceScale.font(.body)).foregroundStyle(.secondary)
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(32)
                }
            }
            Divider()
            SkillWorkspaceBar(status: true) {
                Spacer()
                Button("skills.evaluation.back", action: close)
            }
        }
        .background(isEmbedded ? SkillEmbeddedWorkspaceSurface.catalog : SkillWorkspaceSurface.reading)
    }

    @ViewBuilder
    private func rootsSection(_ title: LocalizedStringKey, roots: [SkillLibraryRoot]) -> some View {
        if !roots.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(interfaceScale.font(.bodyEmphasis))
                ForEach(Array(roots.enumerated()), id: \.element.id) { index, root in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: root.scope == .global ? "folder" : "shippingbox")
                            .foregroundStyle(.secondary).frame(width: 18)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: rootTitle(root))
                                .font(interfaceScale.font(.bodyEmphasis)).lineLimit(1)
                            Text(verbatim: SkillWorkspacePath.display(root.configuredPath))
                                .font(interfaceScale.font(.caption, design: .monospaced))
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .help(root.configuredPath).textSelection(.enabled)
                            if let diagnostic = root.diagnostic {
                                Text(verbatim: diagnostic).font(interfaceScale.font(.caption))
                                    .foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        Spacer()
                        SkillWorkspaceBadge(title: LocalizedStringKey(
                            root.coverage == .complete ? "skills.detail.location.present"
                                : root.coverage == .missing ? "skills.detail.location.missing"
                                : "repo.skills.scan.incomplete"
                        ))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 10)
                    .listRowSurface(index: index)
                }
            }
        }
    }

    private func rootTitle(_ root: SkillLibraryRoot) -> String {
        if let name = SkillAgentProfile.managerName(at: root) { return name }
        let names = root.agentIDs.map(SkillAgentProfile.displayName(for:))
        return names.isEmpty ? SkillWorkspacePath.display(root.configuredPath) : names.joined(separator: " · ")
    }
}
