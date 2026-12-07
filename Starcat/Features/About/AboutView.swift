//
//  AboutView.swift
//  Starcat
//
//  Starcat 自定义关于页主视图。
//
//  设计目标：
//  - 比系统标准 About Panel 信息密度更高，能承载支持、协议、隐私和开源致谢。
//  - 继续保持 macOS 原生质感，使用系统颜色、Material、SF Symbol 和 App Icon。
//  - 所有外部链接集中走 SafeExternalLink，避免在页面正文里散落 NSWorkspace 调用。
//

import AppKit
import StoreKit
import SwiftUI

/// 关于窗口的页面选择。
private enum AboutPage: String, CaseIterable, Identifiable {
    case overview
    case support
    case eula
    case credits
    case privacy
    case copyright

    var id: String { rawValue }

    var displayNameKey: LocalizedStringKey {
        switch self {
        case .overview: return "about.nav.overview"
        case .support: return "about.nav.support"
        case .copyright: return "about.nav.copyright"
        case .eula: return "about.nav.eula"
        case .credits: return "about.nav.credits"
        case .privacy: return "about.nav.privacy"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "sparkles"
        case .support: return "questionmark.circle"
        case .copyright: return "c.circle"
        case .eula: return "doc.text"
        case .credits: return "heart"
        case .privacy: return "lock.shield"
        }
    }
}

/// 关于窗口主视图。
struct AboutView: View {

    @State private var selectedPage: AboutPage = .overview
    @State private var hasMarkedFirstFrame = false

    var body: some View {
        HStack(spacing: 0) {
            AboutBrandPanel()

            Divider()

            VStack(spacing: 0) {
                pagePicker
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                    .padding(.bottom, 12)

                Divider()

                ScrollView {
                    AboutPageContent(page: selectedPage)
                        .padding(24)
                        .frame(minHeight: 328, alignment: .topLeading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .nativeDetailTransition(value: selectedPage)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.52))
            }
            .frame(minWidth: 461, maxWidth: .infinity)
        }
        .frame(minWidth: 680, minHeight: 450)
        .background { windowBackground }
        .onAppear {
            guard !hasMarkedFirstFrame else { return }
            hasMarkedFirstFrame = true
            PerformanceTracer.shared.mark(.aboutWindowFirstFrame)
        }
    }

    /// Liquid Glass 应承载窗口 chrome，而不是覆盖整块正文画布。
    /// macOS 26 使用稳定的系统窗口底色；旧系统继续保留原有 Material 外观。
    @ViewBuilder
    private var windowBackground: some View {
        if #available(macOS 26.0, *) {
            Color(nsColor: .windowBackgroundColor)
        } else {
            Rectangle().fill(.regularMaterial)
        }
    }

    /// 用 Picker 保留 macOS 原生 segmented control 的键盘与无障碍行为。
    private var pagePicker: some View {
        Picker("", selection: $selectedPage) {
            ForEach(AboutPage.allCases) { page in
                // 这里刻意只放文字：macOS segmented control 放图标后会显得更像自绘 tab，
                // 也更容易撑高 About 窗口顶部 chrome。
                Text(page.displayNameKey)
                    .tag(page)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.regular)
        .labelsHidden()
    }
}

// MARK: - 左侧品牌区

/// 左侧品牌信息面板。
private struct AboutBrandPanel: View {

    private let version = AboutVersion.current

    var body: some View {
        VStack(spacing: 16) {
            appIcon

            VStack(spacing: 6) {
                Text("Starcat")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))

                Text(version.fullText)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(version.detailText)
            }

            Text("about.brand.slogan")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 18)

            SafeExternalLink(
                title: "about.brand.getSupport",
                systemImage: "lifepreserver",
                url: AppWebsiteLinks.current.support
            )
            .buttonStyle(.plain)
            .focusEffectDisabled()

            VStack(spacing: 9) {
                AboutBadge(title: "about.brand.badge.macos", systemImage: "desktopcomputer")
                AboutBadge(title: "about.brand.badge.localFirst", systemImage: "internaldrive")
                AboutBadge(title: "about.brand.badge.swiftNative", systemImage: "swift")
            }
            .padding(.top, 4)
        }
        .frame(width: 218)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 38)
        .background(AboutBrandAnimatedBackground())
    }

    private var appIcon: some View {
        Image(nsImage: DockIconStyle.originalImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 128, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 10)
    }
}

/// 左侧品牌区的淡渐变背景。
///
/// 这层以 App Icon 附近为中心做低透明度黄色柔光，而不是整块线性渐变。
/// 这样四周会自然衰减，不会在窗口顶部形成明显色彩分隔线。
/// 开启“减少动态效果”时退化为静态背景。
private struct AboutBrandAnimatedBackground: View {

    @Environment(\.starcatReduceMotion) private var reduceMotion

    @State private var isAnimating = false

    private let starGold = Color(red: 1.0, green: 0.74, blue: 0.28)

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
                .opacity(0.62)

            GeometryReader { proxy in
                let size = proxy.size
                let iconCenterOffsetY = min(size.height * 0.24, 98) - size.height * 0.5

                ZStack {
                    animatedGlow(
                        color: starGold.opacity(0.13),
                        diameter: size.width * 1.9,
                        offset: CGPoint(
                            x: isAnimating ? 10 : -8,
                            y: iconCenterOffsetY + (isAnimating ? 8 : -10)
                        )
                    )

                    animatedGlow(
                        color: starGold.opacity(0.08),
                        diameter: size.width * 2.35,
                        offset: CGPoint(
                            x: isAnimating ? -16 : 14,
                            y: iconCenterOffsetY + (isAnimating ? -12 : 10)
                        )
                    )
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 9).repeatForever(autoreverses: true), value: isAnimating)
                .task(id: reduceMotion) {
                    guard !reduceMotion else {
                        isAnimating = false
                        return
                    }
                    // 先让窗口完成首帧和菜单收起，再启动装饰动画。径向渐变自身已经
                    // 平滑衰减，不再叠加全窗口实时 Blur，避免首次 CA 提交卡住主线程。
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled else { return }
                    isAnimating = true
                }
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }

    private func animatedGlow(color: Color, diameter: CGFloat, offset: CGPoint) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [
                        color,
                        color.opacity(0.45),
                        color.opacity(0)
                    ],
                    center: .center,
                    startRadius: 0,
                    endRadius: diameter * 0.5
                )
            )
            .frame(width: diameter, height: diameter)
            .offset(x: offset.x, y: offset.y)
    }
}

/// 品牌区的小徽章。
private struct AboutBadge: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
    }
}

// MARK: - 内容区

/// 根据当前选择渲染不同页面。
private struct AboutPageContent: View {
    let page: AboutPage

    /// 2026-06-15:页面切换 0.18s snappy 渐变在「关闭应用内动画」时跳过。
    @Environment(\.starcatReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch page {
            case .overview:
                OverviewPage()
            case .support:
                SupportPage()
            case .copyright:
                CopyrightPage()
            case .eula:
                EULAPage()
            case .credits:
                CreditsPage()
            case .privacy:
                PrivacyPage()
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: page)
    }
}

private struct OverviewPage: View {
    var body: some View {
        AboutSection(title: "about.overview.title", subtitle: "about.overview.subtitle") {
            VStack(alignment: .leading, spacing: 12) {
                Text("about.overview.description")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineSpacing(3)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    AboutFeatureCard(title: "about.overview.feature.localFirst.title", detail: "about.overview.feature.localFirst.detail", systemImage: "externaldrive")
                    AboutFeatureCard(title: "about.overview.feature.githubNative.title", detail: "about.overview.feature.githubNative.detail", systemImage: "star.circle")
                    AboutFeatureCard(title: "about.overview.feature.searchFind.title", detail: "about.overview.feature.searchFind.detail", systemImage: "magnifyingglass")
                    AboutFeatureCard(title: "about.overview.feature.aiReserved.title", detail: "about.overview.feature.aiReserved.detail", systemImage: "brain")
                }

                if DistributionChannel.current.isAppStore {
                    // 备案号是 App Store 渠道的固定法定标识，不随应用语言翻译；Direct 版不展示。
                    Text(verbatim: "渝ICP备2026015773号-2A")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
    }
}

private struct SupportPage: View {
    @Environment(\.requestReview) private var requestReview

    var body: some View {
        AboutSection(title: "about.support.title", subtitle: "about.support.subtitle") {
            VStack(alignment: .leading, spacing: 12) {
                SupportRow(
                    title: "about.support.email.title",
                    detail: "about.support.email.detail",
                    systemImage: "envelope",
                    url: URL(string: "mailto:dong4j@gmail.com")
                )
                SupportRow(
                    title: "about.support.issues.title",
                    detail: "about.support.issues.detail",
                    systemImage: "exclamationmark.bubble",
                    // 2026-11 起公开反馈统一进入主仓库 issues（原 starcat-pro 支持仓库已归档，Starcat#202）。
                    url: URL(string: "https://github.com/starcat-app/Starcat/issues")
                )
                SupportRow(
                    title: "about.support.openSource.title",
                    detail: "about.support.openSource.detail",
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    url: AppWebsiteLinks.sourceRepository
                )
                SupportRow(
                    title: "about.support.website.title",
                    detail: "about.support.website.detail",
                    systemImage: "safari",
                    url: AppWebsiteLinks.current.home
                )
                if DistributionChannel.current.isAppStore {
                    SupportReviewRow {
                        // StoreKit 会自行判断当前环境是否适合展示评分面板；Direct 构建没有
                        // App Store 商品页，隐藏该入口可以避免把用户带到无效的评分流程。
                        requestReview()
                    }
                }
            }
        }
    }
}

private struct CopyrightPage: View {
    var body: some View {
        AboutSection(title: "about.copyright.title", subtitle: "about.copyright.subtitle") {
            VStack(alignment: .leading, spacing: 12) {
                AboutParagraph("about.copyright.paragraph1")
                AboutParagraph("about.copyright.paragraph2")
                AboutParagraph("about.copyright.paragraph3")
            }
        }
    }
}

private struct EULAPage: View {
    var body: some View {
        AboutSection(title: "about.eula.title", subtitle: "about.eula.subtitle") {
            VStack(alignment: .leading, spacing: 12) {
                NumberedTerm(number: "1", title: "about.eula.term1.title", text: "about.eula.term1.text")
                NumberedTerm(number: "2", title: "about.eula.term2.title", text: "about.eula.term2.text")
                NumberedTerm(number: "3", title: "about.eula.term3.title", text: "about.eula.term3.text")
                NumberedTerm(number: "4", title: "about.eula.term4.title", text: "about.eula.term4.text")

                HStack {
                    Spacer()

                    SafeExternalLink(
                        title: "about.eula.viewFull",
                        systemImage: "arrow.up.right.square",
                        url: AppWebsiteLinks.current.eula
                    )
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                .padding(.top, 4)
            }
        }
    }
}

private struct CreditsPage: View {
    var body: some View {
        // dong4j 2026-06-12 反馈演化:
        // - v1: 完整 hint「感谢所有开源维护者。Starcat 只列出当前工程直接依赖;如果后续新增 SPM package,请同步更新这里。」
        // - v2: 删除整段(理由:协作者提示不该出现在用户 About 页)
        // - v3(本次): 只保留「感谢所有开源维护者。」一句,既给用户传达感激之情,又不掺协作者向的"请同步更新"指令。
        //         同步规则仍然由 AGENTS.md / CLAUDE.md 的「开源致谢同步规则」(2026-06-07 起强制)兜底。
        AboutSection(title: "about.credits.title", subtitle: "about.credits.subtitle") {
            VStack(alignment: .leading, spacing: 10) {
                CreditsList(dependencies: AboutDependency.all)

                Text("about.credits.dependencyHint")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PrivacyPage: View {
    var body: some View {
        AboutSection(title: "about.privacy.title", subtitle: "about.privacy.subtitle") {
            VStack(alignment: .leading, spacing: 12) {
                PrivacyPoint(systemImage: "checkmark.shield", title: "about.privacy.whatWeStore.title", text: "about.privacy.whatWeStore.text")
                PrivacyPoint(systemImage: "xmark.shield", title: "about.privacy.whatWeWontDo.title", text: "about.privacy.whatWeWontDo.text")
                PrivacyPoint(systemImage: "icloud", title: "about.privacy.futureCloud.title", text: "about.privacy.futureCloud.text")

                HStack {
                    Spacer()

                    SafeExternalLink(
                        title: "about.privacy.viewFull",
                        systemImage: "arrow.up.right.square",
                        url: AppWebsiteLinks.current.privacy
                    )
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
                .padding(.top, 4)
            }
        }
    }
}

// MARK: - 共享组件

private struct AboutSection<Content: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            content
        }
    }
}

private struct AboutFeatureCard: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .labelStyle(.titleAndIcon)
                .symbolRenderingMode(.hierarchical)
                .tint(.accentColor)

            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                // 四个卡片固定同高：短文案也预留两行高度，避免左右列底部不齐。
                .frame(minHeight: 32, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        // 90pt 足够容纳单行标题与两行说明，同时为 App Store 备案号腾出固定窗口内的空间。
        .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 90, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
        }
    }
}

private struct SupportRow: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let systemImage: String
    let url: URL?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            SafeExternalLink(title: "about.externalLink.open", systemImage: "arrow.up.right", url: url)
                .buttonStyle(.plain)
                .focusEffectDisabled()
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.quaternary, lineWidth: 1)
        }
    }
}

private struct SupportReviewRow: View {
    let onRequestReview: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "star.bubble")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text("about.support.rate.title")
                    .font(.headline)
                Text("about.support.rate.detail")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: onRequestReview) {
                Label("about.support.rate.action", systemImage: "star")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .starcatInteractiveGlassSurface(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule().stroke(.quaternary, lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("about.support.rate.help")
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.quaternary, lineWidth: 1)
        }
    }
}

private struct AboutParagraph: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.body)
            .foregroundStyle(.primary)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct NumberedTerm: View {
    let number: String
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
            }
        }
    }
}

private struct PrivacyPoint: View {
    let systemImage: String
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
            }
        }
    }
}

private struct DependencyRow: View {
    let dependency: AboutDependency

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                // 固定 36pt 图标槽，后续替换成真实项目 logo 时仍能保持上下居中。
                .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: dependency.name)
                        .font(.headline)
                    Text(verbatim: dependency.license)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.thinMaterial, in: Capsule())
                }

                Text(verbatim: dependency.copyright)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // 致谢页空间紧凑，且每行已经显示了项目名/许可证/版权，链接只需一个跳转图标即可。
            // 文本由 Label 的 title 承担无障碍语义（labelStyle(.iconOnly) 仅隐藏视觉文本）。
            // 图标用 `globe`：SF Symbols 里最贴"网站 / 网络"语义的标准图标(地球+经纬线),
            // 比早期 `arrow.up.right` 的"出框箭头"更精确表达"打开外部网站"(致谢列表的链接全是项目主页)。
            SafeExternalLink(
                title: "about.externalLink.source",
                systemImage: "globe",
                url: dependency.url,
                iconOnly: true
            )
            .buttonStyle(.plain)
            .focusEffectDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// 致谢页中部的依赖列表。
///
/// 依赖项较多（>10 条），整页滚动会让其它信息区被挤出视野，因此这里独立成一个固定高度的滚动容器，
/// 由用户手动滚动浏览。早期版本曾加过基于 Timer 的自动轮播，但实际使用中干扰复制/点击操作，已移除。
///
/// **高度策略（v3,2026-06-12 dong4j 反馈"底部多出一点"修订）**：
/// - 之前用纯估算 height = `N × rowHeight + (N-1) × dividerHeight + 缓冲`,实际行高比估算略小,
///   导致内容 < frame,ScrollView 在底部留 8-12pt 空白。
/// - 现在用 PreferenceKey 动态测量内容真实高度（`CreditsContentHeightKey`）,
///   `frame = min(contentHeight, maxHeight)`：
///   · 内容 < `maxHeight`(本例:依赖 ≤ 4 条) → frame 自适应内容,无底部留白
///   · 内容 ≥ `maxHeight`(依赖 > 4 条) → frame 锁到 4 行高度,启用滚动
/// - **注意必须用 VStack 而非 LazyVStack**：懒渲染只把可见区域的 row 算进 contentHeight,
///   会让首次测量值偏小、frame 反复抖动直至稳态。本组件依赖项 ~14 条,VStack 全渲染开销可忽略。
private struct CreditsList: View {
    let dependencies: [AboutDependency]

    /// 内容真实高度(由 PreferenceKey 通过 GeometryReader 上报)。
    /// 首次 body 渲染时为 0,此时 `renderedHeight` 降级到 `maxHeight` 占位。
    @State private var contentHeight: CGFloat = 0

    /// 触发滚动的可见行数阈值(dong4j 2026-06-12:3 行→4 行)。
    private let visibleRowsCount: Int = 4
    /// 单行内容估算高度(只用于算 maxHeight 上限,实际 frame 用 PreferenceKey 测得的真值)。
    /// `DependencyRow` 最高元素是 36pt 头像 + 上下 padding 各 10pt = 56pt。
    private let rowHeightEstimate: CGFloat = 56
    /// Divider 视觉占位 1pt;`maxHeight` 计算时 N-1 条 divider 都参与累加。
    private let dividerHeightEstimate: CGFloat = 1

    /// 4 行 + 3 divider 的容器最大高度,内容超过这个值才需要滚动。
    private var maxHeight: CGFloat {
        CGFloat(visibleRowsCount) * rowHeightEstimate
            + CGFloat(visibleRowsCount - 1) * dividerHeightEstimate
    }

    /// 实际渲染高度。首次未测量时降级到 `maxHeight`,避免 ScrollView 高度为 0 闪烁;
    /// 之后取 `min(content, max)`,内容少则贴合内容,内容多则锁到 4 行高度。
    private var renderedHeight: CGFloat {
        guard contentHeight > 0 else { return maxHeight }
        return min(contentHeight, maxHeight)
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(dependencies.enumerated()), id: \.element.id) { index, dependency in
                    DependencyRow(dependency: dependency)
                        .listRowSurface(index: index)

                    if index != dependencies.count - 1 {
                        Divider()
                    }
                }
            }
            .background(
                // GeometryReader 放 background 不参与布局,只用 preference 把 VStack 自然高度上报到外层。
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: CreditsContentHeightKey.self,
                        value: proxy.size.height
                    )
                }
            )
        }
        .frame(height: renderedHeight)
        .scrollIndicators(.visible)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
        }
        .onPreferenceChange(CreditsContentHeightKey.self) { value in
            // SwiftUI 内置去重: value 不变不会触发 closure;
            // 写入 @State → frame 重新计算,但 children 自然高度不依赖 frame,不会形成 layout loop。
            contentHeight = value
        }
    }
}

/// `CreditsList` 用于把 VStack 自然内容高度从内部冒泡到外层 frame 的 PreferenceKey。
///
/// 用 max() 合并是因为一次 layout 中 GeometryReader 可能多次上报(尺寸抖动),
/// 取最大值能稳定到最终内容高度而不是中间过渡值。
private struct CreditsContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 外部链接按钮。
///
/// 这里只接受调用方传入的 URL，内部统一用 NSWorkspace 打开，便于后续加 URL 白名单或埋点。
///
/// 形态：
/// - 默认胶囊（icon + 文本），用于品牌区/EULA/Privacy 等需要文案引导的场景。
/// - `iconOnly = true` 时退化为圆形图标按钮，用于致谢列表这种空间紧凑、上下文已说明用途的场景；
///   仍保留 Label 的 title 以保证 VoiceOver 能正确读出按钮含义。
private struct SafeExternalLink: View {
    let title: LocalizedStringKey
    let systemImage: String
    let url: URL?
    var iconOnly: Bool = false

    var body: some View {
        Button {
            guard let url else { return }
            NSWorkspace.shared.open(url)
        } label: {
            if iconOnly {
                // dong4j 2026-06-12 反馈:致谢列表里 28×28 视觉过重,与同行的项目名/许可证胶囊抢镜。
                // 缩到 22×22 + caption 字号(~11pt),让按钮变成"行尾轻量入口"而非"主操作焦点"。
                Label(title, systemImage: systemImage)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
                    .starcatInteractiveGlassSurface(.regularMaterial, in: Circle())
                    .overlay {
                        Circle().stroke(.quaternary, lineWidth: 1)
                    }
            } else {
                Label(title, systemImage: systemImage)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .starcatInteractiveGlassSurface(.regularMaterial, in: Capsule())
                    .overlay {
                        Capsule().stroke(.quaternary, lineWidth: 1)
                    }
            }
        }
        .disabled(url == nil)
        .help(Text(verbatim: url?.absoluteString ?? ""))
    }
}

// MARK: - 数据模型

/// About 页展示的版本信息。
///
/// 三个字段全部来自 `Info.plist`，由 `scripts/bump-version.sh`（postBuildScripts）从 git 元数据动态写入：
///   - `marketing`  ← `CFBundleShortVersionString`：最新 git tag（无 tag 时退到 project.yml 兜底 `0.1.0`）
///   - `build`      ← `CFBundleVersion`：git commit 总数（纯整数，符合 App Store 规范）
///   - `gitHash`    ← `GitCommitHash`：7 位短 hash（项目自定义 key，App Review 不审）
///
/// UI 展示规则：拿到 hash 时拼成 `Version 0.1.0 (Build 201.f09a499)`，缺 hash 时降级到 `Version 0.1.0 (Build 201)`，
/// 让脚本未跑 / 非 git 仓库等异常路径仍能展示出可读版本号。
private struct AboutVersion {
    let marketing: String
    let build: String
    let gitHash: String?

    static var current: AboutVersion {
        let dictionary = Bundle.main.infoDictionary
        let rawHash = dictionary?["GitCommitHash"] as? String
        // 空串视为缺失（脚本退化路径或老 build），统一走降级分支。
        let normalizedHash = rawHash?.trimmingCharacters(in: .whitespaces).isEmpty == false ? rawHash : nil
        return AboutVersion(
            marketing: dictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0",
            build: dictionary?["CFBundleVersion"] as? String ?? "1",
            gitHash: normalizedHash
        )
    }

    /// 关于页左栏展示用 build 字符串。
    ///
    /// Direct 分发包为了 Sparkle 单调递增会把 `CFBundleVersion` 写成时间戳，这个值
    /// 不适合塞进 218pt 左栏；有 git hash 时优先显示短 hash，完整 build 放到 help。
    var displayBuild: String {
        if build.count > 8, let hash = gitHash, !hash.isEmpty {
            return hash
        }
        guard let hash = gitHash, !hash.isEmpty else { return build }
        return "\(build).\(hash)"
    }

    var fullText: String {
        String(format: String.l10n("about.version.fullFormat"), marketing, displayBuild)
    }

    var detailText: String {
        guard let hash = gitHash, !hash.isEmpty else { return fullText }
        return String(format: String.l10n("about.version.fullFormat"), marketing, "\(build).\(hash)")
    }
}

/// 第三方依赖展示项。
///
/// 维护规则（强制，2026-06-07 起生效）：
/// 凡是 Starcat 集成的外部开源项目（SPM 依赖 / 嵌入式资源 / 通过脚本嵌入的代码或数据），
/// 都必须在这里追加一条记录，确保关于页 → 开源致谢列表与实际工程一一对应。
/// 详细规则见 `AGENTS.md` / `CLAUDE.md` 的「开源致谢同步规则」章节。
private struct AboutDependency: Identifiable {
    let name: String
    let license: String
    let copyright: String
    let url: URL?

    var id: String { name }

    static var all: [AboutDependency] {
        var dependencies = base
        if DistributionChannel.current.isDirect {
            dependencies.append(sparkle)
            dependencies.append(skillEvaluator)
        }
        dependencies.append(contentsOf: embeddedResources)
        return dependencies
    }

    private static let base: [AboutDependency] = [
        // MARK: SPM 依赖（与 project.yml `packages` 一一对应）

        AboutDependency(
            name: "GRDB.swift",
            license: "MIT",
            copyright: "Copyright (C) 2015-2025 Gwendal Roué",
            url: URL(string: "https://github.com/groue/GRDB.swift")
        ),
        AboutDependency(
            name: "KeychainAccess",
            license: "MIT",
            copyright: "Copyright (c) 2014-2026 Kishikawa Katsumi",
            url: URL(string: "https://github.com/kishikawakatsumi/KeychainAccess")
        ),
        AboutDependency(
            name: "Kingfisher",
            license: "MIT",
            copyright: "Copyright (c) 2019 Wei Wang",
            url: URL(string: "https://github.com/onevcat/Kingfisher")
        ),
        AboutDependency(
            name: "swift-markdown-ui",
            license: "MIT",
            copyright: "Copyright (c) 2020 Guillermo Gonzalez",
            url: URL(string: "https://github.com/gonzalezreal/swift-markdown-ui")
        ),
        AboutDependency(
            name: "swift-markdown",
            license: "Apache-2.0 with Runtime Library Exception",
            copyright: "Copyright (c) 2021 Apple Inc. and the Swift project authors",
            url: URL(string: "https://github.com/swiftlang/swift-markdown")
        ),
        AboutDependency(
            name: "OpenAI",
            license: "MIT",
            copyright: "Copyright (c) 2023 MacPaw Inc.",
            url: URL(string: "https://github.com/MacPaw/OpenAI")
        ),
        AboutDependency(
            name: "ConfettiSwiftUI",
            license: "MIT",
            copyright: "Copyright (c) 2020 Simon Bachmann",
            url: URL(string: "https://github.com/simibac/ConfettiSwiftUI")
        ),
        AboutDependency(
            name: "ZIPFoundation",
            license: "MIT",
            copyright: "Copyright (c) 2017-2026 Thomas Zoechling",
            url: URL(string: "https://github.com/weichsel/ZIPFoundation")
        ),
        AboutDependency(
            name: "MCP Swift SDK",
            license: "Apache-2.0 / MIT",
            copyright: "Copyright (c) 2024-2025 Model Context Protocol a Series of LF Projects, LLC.",
            url: URL(string: "https://github.com/modelcontextprotocol/swift-sdk")
        ),
        AboutDependency(
            name: "Aptabase Swift",
            license: "MIT",
            copyright: "Copyright (c) 2023 Sumbit Labs Ltd.",
            url: URL(string: "https://github.com/aptabase/aptabase-swift")
        ),
        // 本地 AI 配套包的归因取自当前锁定 revision 的 LICENSE。
        AboutDependency(
            name: "mlx-swift-lm",
            license: "MIT",
            copyright: "Copyright (c) 2024 ml-explore",
            url: URL(string: "https://github.com/ml-explore/mlx-swift-lm")
        ),
        AboutDependency(
            name: "swift-transformers",
            license: "Apache-2.0",
            copyright: "Copyright 2022 Hugging Face SAS.",
            url: URL(string: "https://github.com/huggingface/swift-transformers")
        ),
        AboutDependency(
            name: "swift-huggingface",
            license: "Apache-2.0",
            copyright: "Copyright 2025 Hugging Face SAS.",
            url: URL(string: "https://github.com/huggingface/swift-huggingface")
        ),
        AboutDependency(
            name: "swift-cmark",
            license: "BSD-2-Clause / MIT",
            copyright: "Copyright (c) 2014, John MacFarlane; Copyright (C) 2012 Vicent Martí",
            url: URL(string: "https://github.com/swiftlang/swift-cmark")
        ),
        AboutDependency(
            name: "BorderBeamKit",
            license: "MIT",
            copyright: "Copyright (c) 2026 Jakub Antalik",
            url: URL(string: "https://github.com/Jakubantalik/Libraries")
        ),
        AboutDependency(
            name: "ThinkingOrbsKit",
            license: "MIT",
            copyright: "Copyright (c) 2026 Jakub Antalik",
            url: URL(string: "https://github.com/Jakubantalik/Libraries.dev")
        ),
    ]

    // MARK: Direct-only 依赖

    private static let sparkle = AboutDependency(
        name: "Sparkle",
        license: "MIT",
        copyright: "Copyright (c) 2006-2026 Sparkle Project",
        url: URL(string: "https://github.com/sparkle-project/Sparkle")
    )

    // MARK: 嵌入式资源 / 生成代码（非 SPM，但同样属于第三方开源）

    // Direct 通过用户安装的 CLI 调用；版权行来自固定发布版本的 LICENSE。
    private static let skillEvaluator = AboutDependency(
        name: "SkillEvaluator",
        license: "Apache 2.0",
        copyright: "Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.",
        url: URL(string: "https://github.com/NVIDIA/SkillEvaluator")
    )

    private static let embeddedResources: [AboutDependency] = [
        AboutDependency(
            name: "@tweenjs/tween.js 25.0.0",
            license: "MIT",
            copyright: "Copyright (c) 2010-2012 Tween.js authors.",
            url: URL(string: "https://github.com/tweenjs/tween.js")
        ),
        AboutDependency(
            name: "accessor-fn 1.5.3",
            license: "MIT",
            copyright: "Copyright (c) 2017 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/accessor-fn")
        ),
        AboutDependency(
            name: "bezier-js 6.1.4",
            license: "MIT",
            copyright: "A javascript Bezier curve library by Pomax.",
            url: URL(string: "https://github.com/Pomax/bezierjs")
        ),
        AboutDependency(
            name: "canvas-color-tracker 1.3.2",
            license: "MIT",
            copyright: "Copyright (c) 2018 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/canvas-color-tracker")
        ),
        AboutDependency(
            name: "d3-array 3.2.5",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-array")
        ),
        AboutDependency(
            name: "d3-binarytree 1.0.2",
            license: "MIT",
            copyright: "Copyright (c) 2017 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/d3-binarytree")
        ),
        AboutDependency(
            name: "d3-color 3.1.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-color")
        ),
        AboutDependency(
            name: "d3-dispatch 3.0.2",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-dispatch")
        ),
        AboutDependency(
            name: "d3-drag 3.0.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-drag")
        ),
        AboutDependency(
            name: "d3-ease 3.0.2",
            license: "BSD-3-Clause",
            copyright: "Copyright 2010-2026 Mike Bostock; Copyright 2001 Robert Penner",
            url: URL(string: "https://github.com/d3/d3-ease")
        ),
        AboutDependency(
            name: "d3-force-3d 3.0.6",
            license: "MIT",
            copyright: "Copyright (c) 2017 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/d3-force-3d")
        ),
        AboutDependency(
            name: "d3-format 3.1.3",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-format")
        ),
        AboutDependency(
            name: "d3-interpolate 3.0.2",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-interpolate")
        ),
        AboutDependency(
            name: "d3-octree 1.1.0",
            license: "MIT",
            copyright: "Copyright (c) 2017 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/d3-octree")
        ),
        AboutDependency(
            name: "d3-quadtree 3.0.2",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-quadtree")
        ),
        AboutDependency(
            name: "d3-scale 4.0.3",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-scale")
        ),
        AboutDependency(
            name: "d3-scale-chromatic 3.1.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock; Copyright 2002 Cynthia Brewer, Mark Harrower, and The Pennsylvania State University",
            url: URL(string: "https://github.com/d3/d3-scale-chromatic")
        ),
        AboutDependency(
            name: "d3-selection 3.0.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-selection")
        ),
        AboutDependency(
            name: "d3-time 3.1.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-time")
        ),
        AboutDependency(
            name: "d3-time-format 4.1.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-time-format")
        ),
        AboutDependency(
            name: "d3-timer 3.0.2",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-timer")
        ),
        AboutDependency(
            name: "d3-transition 3.0.2",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-transition")
        ),
        AboutDependency(
            name: "d3-zoom 3.0.1",
            license: "ISC",
            copyright: "Copyright 2010-2026 Mike Bostock",
            url: URL(string: "https://github.com/d3/d3-zoom")
        ),
        AboutDependency(
            name: "float-tooltip 1.8.0",
            license: "MIT",
            copyright: "Copyright (c) 2022 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/float-tooltip")
        ),
        AboutDependency(
            name: "force-graph 1.52.0",
            license: "MIT",
            copyright: "Copyright (c) 2018 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/force-graph")
        ),
        AboutDependency(
            name: "index-array-by 1.4.2",
            license: "MIT",
            copyright: "Copyright (c) 2018 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/index-array-by")
        ),
        AboutDependency(
            name: "kapsule 1.16.3",
            license: "MIT",
            copyright: "Copyright (c) 2017 Vasco Asturiano",
            url: URL(string: "https://github.com/vasturiano/kapsule")
        ),
        AboutDependency(
            name: "lodash-es 4.18.1",
            license: "MIT",
            copyright: "Copyright OpenJS Foundation and other contributors <https://openjsf.org/>; Copyright and related rights for sample code are waived via CC0. Sample",
            url: URL(string: "https://github.com/lodash/lodash")
        ),
        AboutDependency(
            name: "preact 11.1.1",
            license: "MIT",
            copyright: "Copyright (c) 2015-present Jason Miller",
            url: URL(string: "https://github.com/preactjs/preact")
        ),
        AboutDependency(
            name: "tinycolor2 1.6.0",
            license: "MIT",
            copyright: "Copyright (c), Brian Grinstead, http://briangrinstead.com",
            url: URL(string: "https://github.com/bgrins/TinyColor")
        ),
        AboutDependency(
            name: "CC Switch",
            license: "MIT",
            copyright: "Copyright (c) 2025 Jason Young",
            url: URL(string: "https://github.com/farion1231/cc-switch")
        ),
        AboutDependency(
            name: "Lucide Icons",
            license: "ISC",
            copyright: "Copyright (c) 2026 Lucide Icons and Contributors",
            url: URL(string: "https://github.com/lucide-icons/lucide")
        ),
        AboutDependency(
            name: "Devicon",
            license: "MIT",
            copyright: "Copyright (c) 2015 konpa",
            url: URL(string: "https://github.com/devicons/devicon")
        ),
        AboutDependency(
            name: "Simple Icons",
            license: "CC0 1.0",
            copyright: "Copyright (c) Simple Icons contributors",
            url: URL(string: "https://github.com/simple-icons/simple-icons")
        ),
        AboutDependency(
            name: "Lobe Icons",
            license: "MIT",
            copyright: "Copyright (c) 2023 LobeHub",
            url: URL(string: "https://github.com/lobehub/lobe-icons")
        ),
        AboutDependency(
            name: "Vercel Skills",
            license: "MIT",
            copyright: "Copyright (c) 2026 Vercel, Inc.",
            url: URL(string: "https://github.com/vercel-labs/skills")
        ),
        AboutDependency(
            name: "GitHub Linguist",
            license: "MIT",
            copyright: "Copyright (c) 2017 GitHub, Inc.",
            url: URL(string: "https://github.com/github/linguist")
        ),
        AboutDependency(
            name: "ruanyf/weekly",
            license: "CC BY-NC-SA 4.0",
            copyright: "Copyright (c) Ruanyifeng",
            url: URL(string: "https://github.com/ruanyf/weekly")
        ),
        AboutDependency(
            name: "CodeFlow",
            license: "MIT",
            copyright: "MIT declaration in upstream README; no LICENSE file in commit 51ab970",
            url: URL(string: "https://github.com/braedonsaunders/codeflow")
        ),
        AboutDependency(
            name: "Mermaid",
            license: "MIT",
            copyright: "Copyright (c) 2014 - 2022 Knut Sveidqvist",
            url: URL(string: "https://github.com/mermaid-js/mermaid")
        ),
        AboutDependency(
            name: "CodebaseMemory",
            license: "MIT",
            copyright: "Copyright (c) 2025 DeusData",
            url: URL(string: "https://github.com/DeusData/codebase-memory-mcp")
        ),
        // Direct 可选安装的外部 Runtime；许可证来自固定发布版本的 LICENSE。
        AboutDependency(
            name: "Codex App Server",
            license: "Apache-2.0",
            copyright: "Copyright 2025 OpenAI",
            url: URL(string: "https://github.com/openai/codex")
        ),
        AboutDependency(
            name: "DeepSeek Harness",
            license: "MIT",
            copyright: "Copyright (c) 2026 DeepSeek",
            url: URL(string: "https://github.com/deepseek-ai/deepseek-harness")
        ),
        AboutDependency(
            name: "Repomix",
            license: "MIT",
            copyright: "Copyright 2024 Kazuki Yamada",
            url: URL(string: "https://github.com/yamadashy/repomix")
        ),
        AboutDependency(
            name: "LiteLLM Model Pricing",
            license: "MIT",
            copyright: "Copyright (c) 2023 Berri AI",
            url: URL(string: "https://github.com/BerriAI/litellm")
        ),
        AboutDependency(
            name: "laya-mlx / Laya",
            license: "Apache-2.0",
            copyright: "Copyright 2026 laya-mlx contributors; Copyright Convai Innovations and Laya contributors",
            url: URL(string: "https://github.com/mizorewww/laya-mlx")
        ),
        AboutDependency(
            name: "OpenSSF",
            license: "CDLA-2.0 / Apache-2.0",
            copyright: "Copyright 2020 OpenSSF Scorecard Authors",
            url: URL(string: "https://github.com/ossf/scorecard")
        ),
        // MARK: Starcat 支撑服务 / 浏览器插件
        //
        // supports/ 下的独立 API 与浏览器插件虽然不是 App 内 SPM 依赖，但已经作为 Starcat
        // 功能链路的一部分交付或随仓库分发；按开源致谢同步规则在这里集中登记。

        AboutDependency(
            name: "starcat-sharing-api",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-sharing-api")
        ),
        AboutDependency(
            name: "starcat-trending-api",
            license: "MIT",
            copyright: "Copyright (c) 2023 Edgar Xie",
            url: URL(string: "https://github.com/starcat-app/starcat-trending-api")
        ),
        AboutDependency(
            name: "starcat-weekly-api",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-weekly-api")
        ),
        AboutDependency(
            name: "starcat-wiki-api",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-wiki-api")
        ),
        AboutDependency(
            name: "starcat-recommend-api",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-recommend-api")
        ),
        AboutDependency(
            name: "starcat-discovery-api",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-discovery-api")
        ),
        AboutDependency(
            name: "starcat-chrome-plugin",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-chrome-plugin")
        ),
        AboutDependency(
            name: "starcat-safari-plugin",
            license: "MIT",
            copyright: "Copyright (c) 2026 dong4j",
            url: URL(string: "https://github.com/starcat-app/starcat-safari-plugin")
        ),

        // MARK: 第三方品牌标识（非开源代码，但仍登记以保持透明）
        //
        // 外部来源品牌 logo 嵌入在 `Assets.xcassets/WikiSources/`（Wiki 菜单）与
        // `Assets.xcassets/WeeklySources/`（Weekly 多来源 feed）下，用于来源识别。
        // 它们是各品牌的商标 / 品牌资产,Starcat 仅作"识别用图"展示,不主张所有权,
        // license 字段标记为 "Brand Asset"。
        // 严格按 CLAUDE.md「开源致谢同步规则」第 2 条「嵌入式资源」登记。

        AboutDependency(
            name: "Augment Code Logo",
            license: "Brand Asset",
            copyright: "Augment Code — used for agent identification only",
            url: URL(string: "https://www.augmentcode.com")
        ),
        AboutDependency(
            name: "Factory Logo",
            license: "Brand Asset",
            copyright: "Factory — used for agent identification only",
            url: URL(string: "https://factory.ai")
        ),
        AboutDependency(
            name: "Firebender Logo",
            license: "Brand Asset",
            copyright: "Firebender — used for agent identification only",
            url: URL(string: "https://firebender.com")
        ),
        AboutDependency(
            name: "Ona Logo",
            license: "Brand Asset",
            copyright: "Ona — used for agent identification only",
            url: URL(string: "https://ona.com")
        ),
        AboutDependency(
            name: "Autohand Logo",
            license: "Brand Asset",
            copyright: "Autohand — used for agent identification only",
            url: URL(string: "https://autohand.ai")
        ),
        AboutDependency(
            name: "Continue Logo",
            license: "Brand Asset",
            copyright: "Continue — used for agent identification only",
            url: URL(string: "https://www.continue.dev")
        ),
        AboutDependency(
            name: "Lingma Logo",
            license: "Brand Asset",
            copyright: "Alibaba Cloud — used for agent identification only",
            url: URL(string: "https://lingma.aliyun.com")
        ),
        AboutDependency(
            name: "Mux Logo",
            license: "Brand Asset",
            copyright: "Coder — used for agent identification only",
            url: URL(string: "https://mux.coder.com")
        ),
        AboutDependency(
            name: "Claude Spark Logo",
            license: "Brand Asset",
            copyright: "Anthropic PBC — used for inference backend identification only",
            url: URL(string: "https://www.anthropic.com/news")
        ),
        AboutDependency(
            name: "DeepWiki Logo",
            license: "Brand Asset",
            copyright: "Cognition Labs, Inc. — used for source identification only",
            url: URL(string: "https://deepwiki.com")
        ),
        AboutDependency(
            name: "Zread Logo",
            license: "Brand Asset",
            copyright: "Zread.ai — used for source identification only",
            url: URL(string: "https://zread.ai")
        ),
        AboutDependency(
            name: "ZRead",
            license: "Brand Asset",
            copyright: "Zread.ai — used for weekly source identification only",
            url: URL(string: "https://zread.ai")
        ),
        AboutDependency(
            name: "Hacker News",
            license: "Brand Asset",
            copyright: "Y Combinator — used for source identification only",
            url: URL(string: "https://news.ycombinator.com")
        ),
        AboutDependency(
            name: "Code Wiki Logo",
            license: "Brand Asset",
            copyright: "Google LLC — used for source identification only",
            url: URL(string: "https://codewiki.google")
        )
    ]
}
