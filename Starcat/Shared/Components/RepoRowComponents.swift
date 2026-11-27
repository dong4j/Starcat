//
//  RepoRowComponents.swift
//  Starcat
//
//  仓库列表行的共享 chip / 工具集合。
//
//  历史：本文件由 Step 2（2026-06-02）抽取自原先各自重复的 `Features/Home/RepoRowView.swift`
//  和 `Features/Trending/TrendingRepoRowView.swift`，以及 `Features/Home/RepoDetailView.swift`
//  内嵌的相同定义。统一后，Manage / Trending / Detail 三处共享一份 chip 视觉语言，
//  解决 dong4j 在 2026-06-02 反馈的"Trending 卡片 chip 与 Manage 不一致 + 窗口拖窄时
//  chip 变成竖立彩色胶囊"问题（详见 §7.4 同日变更日志）。
//
//  导出内容：
//  - `BadgeStyle`：紧凑 / 完整两档样式
//  - chip 视图：`LanguageBadge` / `StarsBadge` / `MetaBadge` / `ArchivedBadge` /
//    `RelativeDateBadge`（文字强制单行，数字固定宽度，语言名支持受限宽度）
//  - `LanguageColor`：GitHub 主流语言色卡映射
//  - `Int.formattedShort`：1234 → "1.2k" 短格式
//  - `RepoAvatarURL`：owner login 转头像 URL
//
//  关键约束（写新 chip 时必须遵守）：
//  - chip 内部 `Text` **必须**加 `.lineLimit(1)`，禁止竖向换行
//  - chip 用 `.fixedSize(horizontal: true, vertical: false)` 保持自然宽度；
//    长语言名先按调用方的上限单行截断，短内容不能因 maxWidth 而额外占位。
//

import SwiftUI

// MARK: - BadgeStyle

/// chip 显示样式。
/// - `compact`：紧凑模式（单行高 row），只显示 icon + 文字，无 Capsule 背景
/// - `full`：完整模式（多行高 row 的属性条），icon + 文字 + 颜色化 Capsule 背景
public enum BadgeStyle {
    case compact
    case full
}

// MARK: - LanguageBadge

/// 编程语言徽章：GitHub 风格的小圆点 + 语言名。
/// 颜色映射来自 https://github.com/ozh/github-colors（精简集），未命中走 Gray。
public struct LanguageBadge: View {
    let language: String
    let style: BadgeStyle
    /// 卡片可提供宽度上限以让长语言名截断；其他调用默认保持原有自然宽度。
    let maximumWidth: CGFloat?
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    public init(language: String, style: BadgeStyle, maximumWidth: CGFloat? = nil) {
        self.language = language
        self.style = style
        self.maximumWidth = maximumWidth
    }

    public var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(LanguageColor.color(for: language))
                .frame(width: 8, height: 8)
            // 颜色查表（上一行 LanguageColor.color）必须传 raw 名，
            // 文字显示走短名（"Jupyter Notebook" → "Jupyter"），详见 LanguageDisplayName。
            Text(LanguageDisplayName.shortened(for: language))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(style == .full ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, style == .full ? 7 : 0)
        .padding(.vertical, style == .full ? 3 : 0)
        .background {
            if style == .full {
                Capsule()
                    .fill(LanguageColor.color(for: language).opacity(0.13))
            }
        }
        .frame(maxWidth: maximumWidth, alignment: .leading)
        // 在宽度上限外取 ideal size，既截断长名称，也避免短名称撑满上限制造胶囊间隙。
        .fixedSize(horizontal: true, vertical: false)
        .help(language)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: language))
    }
}

// MARK: - StarsBadge

/// Stars 计数徽章。
///
/// `isStarred` 控制星星实/空心（2026-09-11 dong4j 决策：卡片用星星表达 star
/// 状态，取代原 fullName 右侧绿色 ✓ 圆勾）。默认 `true` —— Manage 星标模块、
/// RAG 选择器等场景列表里全是有 star 的仓库，保持实心不变；只有把真实 star
/// 状态派生好的调用方（UnifiedRepoRow）显式传入。
public struct StarsBadge: View {
    let count: Int
    let style: BadgeStyle
    /// 已 star → 实心 `star.fill`，未 star → 空心 `star`。
    let isStarred: Bool
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.colorScheme) private var colorScheme

    public init(count: Int, style: BadgeStyle, isStarred: Bool = true) {
        self.count = count
        self.style = style
        self.isStarred = isStarred
    }

    /// 星星颜色：实星恒黄；空心星用 `.primary` 语义主色（亮色黑描边 / 暗色白描边，
    /// dong4j 2026-09-11 决策）——黄描边叠淡黄胶囊对比不足看不清，改用主色后
    /// 明暗两主题自动适配，也符合 UI 颜色规范「图标只用 .primary/.secondary」。
    private var starTint: Color {
        isStarred ? .yellow : .primary
    }

    /// 胶囊底色用中性灰，不用黄。
    ///
    /// 实心星已经是系统 `.yellow`；再铺淡黄底会黄叠黄，和 JavaScript 语言胶囊
    /// 也会撞色。中性底只负责把 chip 托出来，黄星单独承担「这是 Stars」的色信号。
    /// 亮色 8%：比相对时间徽章的 6% 略实，避免在白卡上消失；暗色 12% 与
    /// Fork / 归档胶囊同一档。
    private var capsuleFill: Color {
        colorScheme == .light ? Color.primary.opacity(0.08) : Color.primary.opacity(0.12)
    }

    public var body: some View {
        HStack(spacing: 3) {
            Image(systemName: isStarred ? "star.fill" : "star")
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(starTint)
            Text(count.formattedShort)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, style == .full ? 7 : 0)
        .padding(.vertical, style == .full ? 3 : 0)
        .background {
            if style == .full {
                Capsule()
                    .fill(capsuleFill)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - MetaBadge

/// 通用小型信息徽章。用于 Fork 身份、次数等次要元数据。
/// 显示效果：icon + text，胶囊背景使用 `tint` 的 12% opacity。
public struct MetaBadge: View {
    private let icon: BusinessIcon.Source
    let text: String
    let tint: Color
    /// 仅图标模式：不显示文字，胶囊宽度随图标收缩。
    let iconOnly: Bool
    /// icon-only 时 VoiceOver 播报文案；非 icon-only 时忽略。
    let accessibilityLabel: LocalizedStringKey?
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    public init(
        systemImage: String,
        text: String,
        tint: Color,
        iconOnly: Bool = false,
        accessibilityLabel: LocalizedStringKey? = nil
    ) {
        self.icon = .system(systemImage)
        self.text = text
        self.tint = tint
        self.iconOnly = iconOnly
        self.accessibilityLabel = accessibilityLabel
    }

    /// 定制业务图标沿用徽章的字号和内边距，不以素材网格扩大卡片布局。
    init(
        businessIcon: BusinessIcon.Symbol,
        text: String,
        tint: Color,
        iconOnly: Bool = false,
        accessibilityLabel: LocalizedStringKey? = nil
    ) {
        self.icon = .business(businessIcon)
        self.text = text
        self.tint = tint
        self.iconOnly = iconOnly
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        HStack(spacing: 3) {
            BusinessIcon(source: icon, pointSize: 11 * interfaceScale.multiplier, weight: .medium)
            if iconOnly {
                EmptyView()
            } else {
                Text(text)
                    .font(interfaceScale.font(.captionSmall))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.12), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .modifier(MetaBadgeAccessibilityModifier(
            iconOnly: iconOnly,
            accessibilityLabel: accessibilityLabel
        ))
    }
}

/// icon-only MetaBadge 需合并子视图为单一无障碍元素并注入自定义 label。
private struct MetaBadgeAccessibilityModifier: ViewModifier {
    let iconOnly: Bool
    let accessibilityLabel: LocalizedStringKey?

    func body(content: Content) -> some View {
        if iconOnly, let accessibilityLabel {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(accessibilityLabel))
        } else {
            content
        }
    }
}

// MARK: - ArchivedBadge

/// Archived 状态徽章。
///
/// 之所以单独抽出而不复用 `MetaBadge`：`repo.archived` 是本地化 key，需要保留
/// `Text("repo.archived")` 的静态字符串形态以便 SwiftUI / Xcode 自动提取本地化字符串。
/// 若改成 `MetaBadge(text: "repo.archived")`，参数类型是 `String`（非 `LocalizedStringKey`），
/// 字符串提取语义就会丢失。
///
/// `iconOnly`（2026-06-11 引入）：
/// - 设计动机：仓库**卡片**（UnifiedRepoRow）一行可能并排 4+ chip
///   （Language + Stars + Forks + Archived + sceneBadge），中等列宽下
///   "Archived" 文字会把整行挤换行（见 dong4j 截图反馈）。
/// - 仅 chip 文字消失，**保留** Capsule 背景 + 橙色 tint：用户对"archived
///   = 橙色"的色觉识别记忆要保住；同时无障碍语义不能丢，所以图标-only
///   模式仍然挂 `accessibilityLabel(Text("repo.archived"))`，VoiceOver
///   依旧能播报"已归档"。
/// - **关键边界**：默认 `iconOnly == false`，保证既有调用（活动详情面板
///   / 任何后续 detail-style 场景）不受影响 —— dong4j 明确要求"只是
///   repo 卡片，别给我把详情页里面的文字也删除了"。
/// - 详情页 hero 用的是另一个组件 `RepoBadgeChip`（与本组件平行），
///   不会被这里的改动波及。
public struct ArchivedBadge: View {
    let iconOnly: Bool
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    public init(iconOnly: Bool = false) {
        self.iconOnly = iconOnly
    }

    public var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "archivebox")
                .font(interfaceScale.font(.captionSmall, weight: .medium))
            if !iconOnly {
                Text("repo.archived")
                    .font(interfaceScale.font(.captionSmall))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(.orange)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.orange.opacity(0.12), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("repo.archived"))
    }
}

// MARK: - RelativeDateBadge

/// 相对时间徽章。当前用于 starred_at 的"3 天前"等相对显示。
/// 后续若有更完整的同步 / star 时间表达，可统一替换。
public struct RelativeDateBadge: View {
    let date: Date
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    public init(date: Date) {
        self.date = date
    }

    public var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "clock")
                .font(interfaceScale.font(.captionSmall, weight: .medium))
            Text(date, style: .relative)
                .font(interfaceScale.font(.captionSmall))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.primary.opacity(0.06), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - LanguageColor

/// GitHub 主流语言色卡映射；未命中走 Gray。
///
/// 精简集合，覆盖 stars 前 30 语言；未来可改为读 JSON 资源。
/// 颜色值来自 https://github.com/ozh/github-colors，与 GitHub 站内 language stats
/// 视觉保持一致，让用户在 Starcat 列表的色条 / 圆点和 GitHub 上看到的是同一种颜色。
public enum LanguageColor {
    public static func color(for language: String) -> Color {
        color(for: language, fallback: Color.gray.opacity(0.7))
    }

    /// 文件卡片可对仓库常用色之外的语言沿用 Linguist 的色值。
    static func color(for language: String, fallback: @autoclosure () -> Color) -> Color {
        switch language {
        case "Swift":            return Color(red: 0.94, green: 0.31, blue: 0.20)
        case "Objective-C":      return Color(red: 0.27, green: 0.50, blue: 0.92)
        case "Kotlin":           return Color(red: 0.62, green: 0.42, blue: 0.99)
        case "Java":             return Color(red: 0.69, green: 0.38, blue: 0.12)
        case "Go":               return Color(red: 0.00, green: 0.68, blue: 0.84)
        case "Rust":             return Color(red: 0.86, green: 0.41, blue: 0.27)
        case "Python":           return Color(red: 0.23, green: 0.46, blue: 0.69)
        case "JavaScript":       return Color(red: 0.94, green: 0.86, blue: 0.32)
        case "TypeScript":       return Color(red: 0.18, green: 0.46, blue: 0.78)
        case "C":                return Color(red: 0.33, green: 0.34, blue: 0.36)
        case "C++":              return Color(red: 0.95, green: 0.21, blue: 0.41)
        case "C#":               return Color(red: 0.10, green: 0.55, blue: 0.20)
        case "Ruby":             return Color(red: 0.84, green: 0.12, blue: 0.18)
        case "PHP":              return Color(red: 0.30, green: 0.34, blue: 0.59)
        case "Shell":            return Color(red: 0.55, green: 0.85, blue: 0.31)
        case "HTML":             return Color(red: 0.90, green: 0.32, blue: 0.13)
        case "CSS":              return Color(red: 0.34, green: 0.46, blue: 0.78)
        case "Vue":              return Color(red: 0.25, green: 0.72, blue: 0.51)
        case "Lua":              return Color(red: 0.00, green: 0.00, blue: 0.50)
        case "Dart":             return Color(red: 0.00, green: 0.71, blue: 0.83)
        case "R":                return Color(red: 0.12, green: 0.39, blue: 0.65)
        case "Scala":            return Color(red: 0.76, green: 0.20, blue: 0.16)
        case "Elixir":           return Color(red: 0.42, green: 0.30, blue: 0.51)
        case "Haskell":          return Color(red: 0.36, green: 0.41, blue: 0.66)
        case "Zig":              return Color(red: 0.94, green: 0.65, blue: 0.10)
        case "Solidity":         return Color(red: 0.67, green: 0.67, blue: 0.67)
        case "MDX":              return Color(red: 0.99, green: 0.66, blue: 0.32)
        case "Markdown":         return Color(red: 0.32, green: 0.32, blue: 0.32)
        case "Jupyter Notebook": return Color(red: 0.86, green: 0.49, blue: 0.16)
        case "Vim Script":       return Color(red: 0.10, green: 0.62, blue: 0.16)
        default:                 return fallback()
        }
    }
}

// MARK: - RepoAvatarURL

/// owner login 转头像 URL。
///
/// GitHub 提供 `https://github.com/<login>.png` 的公开 302 重定向，无需 user id 也能拿头像；
/// 比 `https://avatars.githubusercontent.com/u/{id}` 更通用（拿不到 id 也能用）。
/// 加 `?size=80` 是为了提示 CDN 返回小图，减小列表头像加载流量。
public enum RepoAvatarURL {
    public static func from(owner: String) -> String {
        "https://github.com/\(owner).png?size=80"
    }
}

// MARK: - Int Formatting

public extension Int {
    /// 短格式：`1234` → `"1.2k"`、`12345` → `"12k"`、`1234567` → `"1.2M"`。
    /// 列表 chip 里宽度有限，统一用短格式避免 chip 撑得过长。
    var formattedShort: String {
        let n = Double(self)
        if n >= 1_000_000 {
            return String(format: "%.1fM", n / 1_000_000)
        } else if n >= 10_000 {
            return "\(self / 1_000)k"
        } else if n >= 1_000 {
            return String(format: "%.1fk", n / 1_000)
        } else {
            return "\(self)"
        }
    }
}

// MARK: - LanguageDisplayName

/// 编程语言 UI 显示短名映射（raw → short）。
///
/// 设计动机（dong4j 2026-06-11 反馈）：
/// GitHub Linguist 官方名如 "Jupyter Notebook" / "Visual Basic .NET" 在卡片 chip、
/// 侧边栏窄行、Trending / Weekly picker label 这些**横向受限**场景下，会被
/// SwiftUI 的 `.lineLimit(1) + .truncationMode(.tail)` 切成 "Jupyter Note…" /
/// "Visual Basic …" —— 比直接显示 "Jupyter" / "VB.NET" 还难看。
///
/// 关键约束（**写新代码 / 加新调用点必须遵守**）：
/// - **仅显示层用**。底层数据通道**绝对保留 raw 名**：
///     - GRDB `repos.language` 列 / 数据库查询 / sidebar `LanguageStat.language`
///     - GitHub API 请求 / 响应反序列化
///     - `LanguageColor.color(for:)` 颜色查表（switch case key 是 raw "Jupyter Notebook"）
///     - `LinguistLanguages.all` 元数据查询
///     - `LanguageIconView(language:)` 图标查表
///     - `DetailHeroTintBackground.accentColor(language:fallback:)` 渐变取色
///     - AI prompt 拼接的 "Language: ..." 字段
///     - 分享卡 / Markdown / HTML 导出的 group key
///   一旦把短名落到这些通道，会跟 GitHub Linguist 规范名对不上，破坏数据一致性。
/// - 短名表是**保守白名单**，未命中一律 `default: return raw`，
///   不做模糊截断 / 启发式短化（避免误伤本身就短的名字）。
/// - i18n：短名都是英文专有名词（语言 / 框架名），不走 String Catalog；
///   未来如需本地化，把返回值改成 `LocalizedStringKey` 再适配调用点。
///
/// 当前白名单（dong4j 2026-06-11 确认）：
/// - Jupyter Notebook → Jupyter
/// - Vim Script       → Vim
/// - Emacs Lisp       → Elisp
/// - Visual Basic .NET → VB.NET
/// - Common Lisp      → Lisp
public enum LanguageDisplayName {
    /// 把 GitHub Linguist raw 名映射成 UI 显示短名；未命中原样返回。
    public static func shortened(for raw: String) -> String {
        switch raw {
        case "Jupyter Notebook":   return "Jupyter"
        case "Vim Script":         return "Vim"
        case "Emacs Lisp":         return "Elisp"
        case "Visual Basic .NET":  return "VB.NET"
        case "Common Lisp":        return "Lisp"
        default:                   return raw
        }
    }
}
