//
//  SkillWorkspaceVisuals.swift
//  Starcat
//
//  工作台中的 Skill、Agent 与状态标识。相同条目在列表和详情中使用同一视觉身份，
//  标识只帮助辨认，不推断 Skill 的权限或运行状态。
//

import AppKit
import SwiftUI

extension EnvironmentValues {
    /// 只在工作区的 Skill 内容树内换用系统表面；独立窗口、审核与导入保留旧配色。
    @Entry var skillWorkspaceIsEmbedded = false
}

/// 内嵌分栏和 RAG、Agent 一样以系统窗口底为正文、以轻控制底区分 Inspector。
enum SkillEmbeddedWorkspaceSurface {
    static let catalog = Color(nsColor: .windowBackgroundColor)
    static let reading = Color(nsColor: .controlBackgroundColor).opacity(0.26)
}

/// HSplitView 不提供 NavigationSplitView 的侧栏底；用同类系统材质，不采样旧主窗内容。
struct SkillEmbeddedSidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .withinWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// 三个区域各有自己的底色，窗口失焦或切换深色时仍能辨认分隔。
enum SkillWorkspaceSurface {
    static let sidebar = color(light: 0xF0F2F5, dark: 0x25292F)
    static let catalog = color(light: 0xF9FAFC, dark: 0x202329)
    static let reading = color(light: 0xFFFFFF, dark: 0x24272D)
    static let bar = color(light: 0xFAFBFD, dark: 0x272B31)
    static let inset = color(light: 0xF4F6F9, dark: 0x30343B)

    private static func color(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

/// 标题栏需要给交通灯和栏标题留高度；底部状态栏只放一行说明，单独收窄。
enum SkillWorkspaceBarMetrics {
    static let titleHeight: CGFloat = 58
    static let statusHeight: CGFloat = 40
}

/// 标题栏和底部操作栏不属于滚动正文，三栏各自保持与相邻分栏一致的基线。
struct SkillWorkspaceBar<Content: View>: View {
    @Environment(\.skillWorkspaceIsEmbedded) private var isEmbedded
    var compact = false
    /// 底部状态栏。标题栏继续用较高的一行，避免和窗口按钮挤在一起。
    var status = false
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: compact ? 6 : 12, content: content)
            .padding(.horizontal, compact ? 10 : (status ? 14 : 18))
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: status ? SkillWorkspaceBarMetrics.statusHeight : SkillWorkspaceBarMetrics.titleHeight)
            .background(isEmbedded ? Color.clear : SkillWorkspaceSurface.bar)
    }
}

/// 窗口级图标操作保留可读名称、键盘焦点与至少 28 点的点击区域。
struct SkillBarButton: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .foregroundStyle(.secondary).help(title)
    }
}

/// 根据名称生成稳定的装饰图标；不依赖本机路径或使用者的颜色偏好。
struct SkillWorkspaceIcon: View {
    let name: String
    var size: CGFloat = 40

    private var appearance: (symbol: String, tint: Color) {
        let value = name.lowercased()
        if value.contains("test") || value.contains("tdd") { return ("flask", .teal) }
        if value.contains("a11y") || value.contains("accessibility") { return ("eye", .green) }
        if value.contains("design") { return ("rectangle.split.2x1", .red) }
        if value.contains("review") || value.contains("grill") { return ("eye", .purple) }
        if value.contains("commit") || value.contains("git") { return ("arrow.triangle.branch", .orange) }
        if value.contains("release") || value.contains("note") { return ("doc.text", .purple) }
        if value.contains("doc") { return ("book", .secondary) }
        if value.split(separator: "-").contains("ui") { return ("square.3.layers.3d", .pink) }
        if value.contains("code") || value.contains("api") { return ("chevron.left.forwardslash.chevron.right", .blue) }
        let appearances: [(String, Color)] = [
            ("doc.text", .purple), ("terminal", .blue), ("sparkles", .teal),
            ("square.grid.2x2", .orange), ("book", .indigo)
        ]
        let index = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % appearances.count }
        return appearances[index]
    }

    var body: some View {
        let visual = appearance
        SkillSymbolTile(symbol: visual.symbol, tint: visual.tint, size: size)
    }
}

/// 列表图标与详情图标复用同一双色方块。系统强调色仅用于选择，分类色只用于装饰图形。
struct SkillSymbolTile: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 40
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.22)
        shape.fill(tint.opacity(scheme == .dark ? 0.20 : 0.13))
            .overlay {
                tint
                    .overlay(scheme == .dark ? Color.white.opacity(0.28) : Color.black.opacity(0.27))
                    .mask { Image(systemName: symbol).font(.system(size: size * 0.46, weight: .medium)) }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Agent 图标复用安装面板已有的品牌资源，缺少资源时使用系统终端图标。
struct SkillWorkspaceAgentIcon: View {
    let name: String

    var body: some View {
        let preset = RepoSkillTargetPreset.allCases.first { $0.agent.name == name }
        if let logo = preset?.agent.logo, let image = NSImage(named: "SkillAgent-\(logo)") {
            Image(nsImage: image).renderingMode(image.isTemplate ? .template : .original)
                .resizable().scaledToFit().frame(width: 16, height: 16)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "terminal").frame(width: 16, height: 16)
                .foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}

/// 小标签同时保留文字与形状，避免只靠颜色区分覆盖和异常。
struct SkillWorkspaceBadge: View {
    let title: LocalizedStringKey
    var tint: Color = .secondary

    var body: some View {
        Text(title)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
    }
}

/// 预检面板使用同一标题基线；来源信息可选，关闭始终在右上角，核验过程中仍能取消。
struct SkillReviewHeading: View {
    let title: LocalizedStringKey
    var subtitle: String?
    var closeDisabled = false
    let close: () -> Void
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(interfaceScale.font(size: 23, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(interfaceScale.font(.body)).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            SheetCloseButton(action: close).disabled(closeDisabled)
        }
        .padding(.horizontal, 28).padding(.vertical, 22)
    }
}

/// 路径始终保留完整值用于帮助提示与复制，界面优先使用用户熟悉的波浪号。
enum SkillWorkspacePath {
    static func display(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

/// 原生 List 继续处理键盘、焦点和多选；只去掉系统第二层选中底色，由行表面统一绘制。
struct SkillListSelectionAppearance: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var ancestor = superview
            while let current = ancestor {
                if let table = current as? NSTableView {
                    table.selectionHighlightStyle = .none
                    return
                }
                ancestor = current.superview
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

extension SkillLibraryItem {
    /// 目录行只写可识别的来源，准确路径在使用位置和来源选择中完整保留。
    var workspaceOrigin: String {
        if managementKind == .managed { return String.l10n("skills.workspace.filter.managed") }
        if !externalLibraries.isEmpty { return externalLibraries.sorted().joined(separator: "、") }
        if let source { return SkillWorkspacePath.display(source) }
        let locations = locations.filter { $0.state == .present }
        if let location = locations.first(where: { $0.kind == .directory }) ?? locations.first {
            return SkillWorkspacePath.display((location.path as NSString).deletingLastPathComponent)
        }
        return String.l10n("skills.workspace.filter.external")
    }
}

/// 避免在标题里塞入二十多个共享读取者，路径及全部 Agent 仍在第二行可查。
extension SkillAssignmentTarget {
    var workspaceTitle: String {
        if agentIDs.count == 1 { return names }
        if agentIDs.contains(RepoSkillTargetPreset.agents.rawValue) ||
            ([resolvedParent] + configuredPaths).contains(where: {
                SkillWorkspacePath.display($0) == RepoSkillTargetPreset.agents.agent.directory
            }) {
            return String.l10n("repo.skills.target.agents")
        }
        if let match = agentIDs.compactMap(RepoSkillTargetPreset.init(rawValue:)).first(where: {
            SkillWorkspacePath.display(resolvedParent) == $0.agent.directory && $0 != .agents
        }) { return match.agent.name }
        return names
    }
}
