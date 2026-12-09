import SwiftUI

/// 设置图标按功能赋色。导航用分层底板增强辨识度，账号概览用柔和底色突出数值。
enum SettingsIconPalette {
    case warmGray, graphite, apricot, coral, gold, olive, plum, rose

    /// 高光集中在左上角，字形下方的颜色更稳定。金属底板随窗口外观调整明度。
    fileprivate func navigationMaterial(for colorScheme: ColorScheme) -> (background: LinearGradient, symbolScheme: ColorScheme) {
        let isDark = colorScheme == .dark
        let colors: (highlight: UInt32, midtone: UInt32, shade: UInt32, symbolScheme: ColorScheme) = switch self {
        case .warmGray: isDark ? (0x82797A, 0x5E555A, 0x3C343B, .dark) : (0xF0EAE2, 0xC5BAB4, 0x928684, .light)
        case .graphite: isDark ? (0x625D6A, 0x393541, 0x23202A, .dark) : (0x807986, 0x504B58, 0x332E39, .dark)
        case .apricot: (0xFFD39C, 0xF6A45E, 0xD36C27, .light)
        case .coral: (0xFF9A75, 0xCF4133, 0xA32427, .dark)
        case .gold: (0xBE8B4A, 0x805520, 0x55340F, .dark)
        case .olive: (0xD1DE8B, 0xACC85F, 0x799733, .light)
        case .plum: (0xBD86F7, 0x7844C6, 0x4E278C, .dark)
        case .rose: (0xFFB5D5, 0xEF76AB, 0xCD4A83, .light)
        }
        let background = LinearGradient(
            stops: [
                .init(color: Color.fromHex6(colors.highlight), location: 0),
                .init(color: Color.fromHex6(colors.midtone), location: 0.42),
                .init(color: Color.fromHex6(colors.shade), location: 1)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        return (background, colors.symbolScheme)
    }

    func overviewBackground(for colorScheme: ColorScheme) -> Color {
        let hex: (light: UInt32, dark: UInt32) = switch self {
        case .warmGray: (0xE7DFDA, 0x6A635F)
        case .graphite: (0xDFDEE2, 0x57555C)
        case .apricot: (0xF7D0AE, 0x97542F)
        case .coral: (0xF8CCCA, 0xA1474D)
        case .gold: (0xF6E2A1, 0x7A6209)
        case .olive: (0xDFE6C5, 0x54683D)
        case .plum: (0xE8D7F2, 0x764895)
        case .rose: (0xF3D0E3, 0x93496F)
        }
        return Color.fromHex6(colorScheme == .dark ? hex.dark : hex.light)
    }
}

/// 侧栏、页首卡片、搜索和设置内跳转共用的分类图标。
struct SettingsCategoryIcon: View {
    let symbol: String
    let palette: SettingsIconPalette
    var isOverviewMetric = false
    var size: CGFloat = 23

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let plate = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let material = palette.navigationMaterial(for: colorScheme)

        Group {
            if isOverviewMetric {
                overviewArtwork
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.26 : 0.14), radius: 0.5, y: 0.55)
            } else {
                navigationArtwork(for: material.symbolScheme)
                    .shadow(color: .black.opacity(0.24), radius: 0.5, y: 0.6)
            }
        }
        .frame(width: 23, height: 23)
        .background {
            if isOverviewMetric {
                plate.fill(palette.overviewBackground(for: colorScheme))
                    .overlay {
                        plate.fill(
                            .linearGradient(
                                colors: [.white.opacity(colorScheme == .dark ? 0.14 : 0.30), .clear, .black.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
            } else {
                plate.fill(material.background)
                    .overlay {
                        plate.strokeBorder(
                            .linearGradient(
                                colors: [.white.opacity(colorScheme == .dark ? 0.28 : 0.48), .clear, .black.opacity(0.23)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.55
                        )
                    }
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.30 : 0.15), radius: 0.8, y: 0.7)
            }
        }
        .overlay {
            if isOverviewMetric || contrast == .increased {
                plate.strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.45 : 0.10),
                    lineWidth: contrast == .increased ? 1 : 0.5
                )
            }
        }
        .scaleEffect(size / 23)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// 数据图标沿用导航图标的光向与比例，在较浅的底板上增强主体轮廓。
    @ViewBuilder
    private var overviewArtwork: some View {
        switch symbol {
        case "star":
            ZStack {
                coloredSymbol("star.fill", size: 16.8, highlight: 0xB57826, shade: 0x783C17)
                starArtwork
            }
        case "person.2":
            overviewFollowersArtwork
        case "person.crop.circle.badge.checkmark":
            overviewFollowingArtwork
        case "books.vertical":
            overviewBooksArtwork
        case "note.text":
            overviewNoteArtwork
        case "tag":
            overviewTagArtwork
        default:
            symbolImage(symbol, size: 13)
                .foregroundStyle(.primary)
        }
    }

    private var overviewFollowersArtwork: some View {
        let isDark = colorScheme == .dark
        return ZStack {
            coloredSymbol(
                "person.fill", size: 11.3,
                highlight: isDark ? 0xEBC4F2 : 0xAE69BA,
                shade: isDark ? 0xBA8DD4 : 0x805093
            )
            .offset(x: -3.7, y: -1.4)

            coloredSymbol(
                "person.fill", size: 12.4,
                highlight: isDark ? 0xFFF0FA : 0x8555A2,
                shade: isDark ? 0xD5AAE9 : 0x523168
            )
            .offset(x: 3.0, y: 1.1)
        }
    }

    private var overviewFollowingArtwork: some View {
        let isDark = colorScheme == .dark
        return coloredSymbol(
            "person.crop.circle.fill", size: 15.5,
            highlight: isDark ? 0xFFE4D7 : 0xC35851,
            shade: isDark ? 0xEFA694 : 0x87333F
        )
        .overlay(alignment: .bottomTrailing) {
            Circle()
                .fill(artworkGradient(0xFFF4DD, 0xFFCAA7))
                .overlay {
                    Circle().strokeBorder(Color.fromHex6(0x8E433E), lineWidth: 0.6)
                }
                .frame(width: 7.6, height: 7.6)
                .overlay {
                    coloredSymbol("checkmark", size: 4.6, highlight: 0x8F483F, shade: 0x633039)
                }
                .offset(x: 1.05, y: 1.05)
        }
    }

    private var overviewBooksArtwork: some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .bottom, spacing: 0.9) {
            bookSpine(
                width: 4.1, height: 13.4,
                highlight: isDark ? 0xDDF0AF : 0x7A9E58,
                shade: isDark ? 0x9BC477 : 0x43673D
            )
            bookSpine(
                width: 4.7, height: 15.7,
                highlight: isDark ? 0xFFE8B4 : 0xCE9A5C,
                shade: isDark ? 0xD29F5B : 0x87562B
            )
            bookSpine(
                width: 3.9, height: 12.2,
                highlight: isDark ? 0xFFC6AD : 0xCF856C,
                shade: isDark ? 0xE7967A : 0x924E4D
            )
        }
    }

    private var overviewNoteArtwork: some View {
        ZStack {
            coloredSymbol("doc.fill", size: 16.8, highlight: 0x867180, shade: 0x554254)
            coloredSymbol("doc.fill", size: 15.1, highlight: 0xFFFAEF, shade: 0xDEBC94)
                .overlay {
                    VStack(alignment: .leading, spacing: 1.35) {
                        Capsule().frame(width: 6.1, height: 0.95)
                        Capsule().frame(width: 4.2, height: 0.95)
                    }
                    .foregroundStyle(.primary)
                    .environment(\.colorScheme, .light)
                    .opacity(0.65)
                    .offset(x: -0.25, y: 2.15)
                }
        }
    }

    /// 圆角吊牌的孔眼独立着色，避免小尺寸下被表面渐变吞没。
    private var overviewTagArtwork: some View {
        let tag = Path { outline in
            outline.move(to: CGPoint(x: 1.95, y: 9.5))
            outline.addQuadCurve(to: CGPoint(x: 1.95, y: 8.1), control: CGPoint(x: 1.25, y: 8.8))
            outline.addLine(to: CGPoint(x: 8.4, y: 1.85))
            outline.addQuadCurve(to: CGPoint(x: 9.6, y: 1.35), control: CGPoint(x: 8.9, y: 1.35))
            outline.addLine(to: CGPoint(x: 14.45, y: 1.35))
            outline.addQuadCurve(to: CGPoint(x: 15.7, y: 2.6), control: CGPoint(x: 15.7, y: 1.35))
            outline.addLine(to: CGPoint(x: 15.7, y: 7.1))
            outline.addQuadCurve(to: CGPoint(x: 15.2, y: 8.4), control: CGPoint(x: 15.7, y: 7.9))
            outline.addLine(to: CGPoint(x: 8.55, y: 15.05))
            outline.addQuadCurve(to: CGPoint(x: 7.15, y: 15.05), control: CGPoint(x: 7.85, y: 15.75))
            outline.closeSubpath()
        }
        return ZStack {
            tag.fill(artworkGradient(0xF9A064, 0xB4532E))
            tag.stroke(artworkGradient(0xBF6B42, 0x843B24), lineWidth: 0.55)
            Circle()
                .fill(Color.fromHex6(0x713927))
                .overlay {
                    Circle().strokeBorder(Color.fromHex6(0xFFDAB1), lineWidth: 0.55)
                }
                .frame(width: 3.65, height: 3.65)
                .position(x: 12.35, y: 4.7)
        }
        .frame(width: 17, height: 17)
    }

    /// 为每个菜单分类绘制专属图形。轮廓负责辨识，材质和高光集中在小图形内部。
    @ViewBuilder
    private func navigationArtwork(for scheme: ColorScheme) -> some View {
        switch symbol {
        case "gearshape":
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(scheme == .dark ? 0.26 : 0.54), lineWidth: 0.55)
                    .frame(width: 17, height: 17)
                raisedSymbol("gearshape.fill", size: 13.5, scheme: scheme)
            }
        case "macwindow":
            windowArtwork
        case "bell.badge":
            raisedSymbol("bell.fill", size: 13.5, scheme: scheme)
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(Color.fromHex6(0xFFE1AE))
                        .overlay {
                            Circle().strokeBorder(Color.fromHex6(0xAF382A), lineWidth: 0.55)
                        }
                        .frame(width: 4.4, height: 4.4)
                        .offset(x: 1.1, y: -0.7)
                }
        case "command":
            keycapArtwork
        case "star.fill":
            starArtwork
        case "lock.shield":
            privacyArtwork
        case "cpu":
            ZStack {
                raisedSymbol("cpu", size: 15, scheme: scheme)
                RoundedRectangle(cornerRadius: 1.2)
                    .fill(.linearGradient(
                        colors: [Color.fromHex6(0xF7EAFF), Color.fromHex6(0xAD78F2)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .frame(width: 5, height: 5)
            }
        case "character.bubble":
            translationArtwork
        case "sparkles":
            automationArtwork
        case "text.magnifyingglass":
            searchIndexArtwork
        case "globe":
            webSearchArtwork
        case "point.3.connected.trianglepath.dotted":
            mcpArtwork
        case "network":
            servicesArtwork
        case "puzzlepiece.extension":
            browserExtensionsArtwork
        case "terminal":
            terminalArtwork
        case "brain.head.profile":
            inferenceArtwork
        case "books.vertical":
            retrievalArtwork
        case "internaldrive":
            storageArtwork
        case "waveform.path":
            diagnosticsArtwork
        case "flask":
            labsArtwork
        default:
            raisedSymbol(symbol, size: 13.5, scheme: scheme)
        }
    }

    /// 用 Starcat 主窗口的三栏比例组织窗格，缩小时仍能看出侧栏、列表和详情。
    private var windowArtwork: some View {
        VStack(spacing: 1) {
            HStack(spacing: 0.8) {
                ForEach([UInt32(0xE96E66), 0xEAB254, 0x69AD72], id: \.self) { hex in
                    Circle().fill(Color.fromHex6(hex)).frame(width: 1.4, height: 1.4)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0.65) {
                RoundedRectangle(cornerRadius: 0.7)
                    .fill(Color.fromHex6(0xAE96D7))
                    .frame(width: 3.1)
                RoundedRectangle(cornerRadius: 0.7)
                    .fill(Color.fromHex6(0xD9C7EC))
                    .frame(width: 4.2)
                RoundedRectangle(cornerRadius: 0.7)
                    .fill(Color.fromHex6(0xF5ECFF))
            }
        }
        .padding(1.5)
        .frame(width: 17, height: 13.5)
        .background {
            RoundedRectangle(cornerRadius: 2.5)
                .fill(.linearGradient(
                    colors: [.white, Color.fromHex6(0xDCC6BB)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
        }
    }

    private var keycapArtwork: some View {
        let cap = RoundedRectangle(cornerRadius: 3.4)
        return raisedSymbol("command", size: 10, scheme: .dark)
            .frame(width: 15, height: 15)
            .background {
                cap.fill(.linearGradient(
                    colors: [Color.fromHex6(0x746D7A), Color.fromHex6(0x35303A)],
                    startPoint: .top,
                    endPoint: .bottom
                ))
                .overlay {
                    cap.strokeBorder(.white.opacity(0.27), lineWidth: 0.55)
                }
            }
    }

    /// 将一块亮面裁在星形内部，保留 Pro 标识在小尺寸下的完整轮廓。
    private var starArtwork: some View {
        LinearGradient(
            colors: [Color.fromHex6(0xFFF1B5), Color.fromHex6(0xFFD16A), Color.fromHex6(0xDA8924)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Path { facet in
                facet.move(to: CGPoint(x: 8.5, y: 1))
                facet.addLine(to: CGPoint(x: 10, y: 8))
                facet.addLine(to: CGPoint(x: 1, y: 11.5))
                facet.addLine(to: CGPoint(x: 1, y: 4.5))
                facet.closeSubpath()
            }
            .fill(.white.opacity(0.34))
        }
        .frame(width: 17, height: 17)
        .mask { symbolImage("star.fill", size: 15) }
    }

    private var privacyArtwork: some View {
        coloredSymbol("shield.fill", size: 16, highlight: 0x547747, shade: 0x213E2C)
            .overlay {
                coloredSymbol("lock.fill", size: 7.5, highlight: 0xFFF7D6, shade: 0xE8BC6E)
                    .offset(y: -0.4)
            }
    }

    private var translationArtwork: some View {
        ZStack {
            coloredSymbol("bubble.right.fill", size: 12.5, highlight: 0xA5467D, shade: 0x72234E)
                .offset(x: 2.8, y: 3.0)
            coloredSymbol("character.bubble.fill", size: 13.5, highlight: 0xFFF5E7, shade: 0xFBC6DD)
                .offset(x: -1.6, y: -1.8)
        }
    }

    private var automationArtwork: some View {
        ZStack {
            Capsule()
                .fill(artworkGradient(0xFFF2CF, 0x7D426B))
                .frame(width: 2.8, height: 10.3)
                .rotationEffect(.degrees(42))
                .offset(x: -2.7, y: 2.9)
            coloredSymbol("sparkle", size: 10, highlight: 0xA24AA4, shade: 0x622356)
                .offset(x: 3.3, y: -3.5)
            coloredSymbol("sparkle", size: 5, highlight: 0xFFFCF4, shade: 0xFFE2B0)
                .offset(x: -4.3, y: -3.3)
        }
        .frame(width: 17, height: 17)
    }

    /// 索引线留在镜片内部，缩小后仍能与联网搜索的地球区分。
    private var searchIndexArtwork: some View {
        ZStack {
            Capsule()
                .fill(artworkGradient(0x7B7240, 0x40482A))
                .frame(width: 2.7, height: 7.5)
                .rotationEffect(.degrees(-43))
                .offset(x: 4.0, y: 4.1)

            Circle()
                .fill(artworkGradient(0xF2F8CF, 0x96BC83))
                .overlay {
                    Circle().strokeBorder(Color.fromHex6(0x365544), lineWidth: 1.15)
                }
                .frame(width: 12.3, height: 12.3)
                .overlay {
                    VStack(alignment: .leading, spacing: 1.3) {
                        Capsule().frame(width: 5.5, height: 1)
                        Capsule().frame(width: 3.5, height: 1)
                    }
                    .foregroundStyle(.primary)
                    .environment(\.colorScheme, .light)
                }
                .offset(x: -1.7, y: -1.8)
        }
        .frame(width: 17, height: 17)
    }

    private var webSearchArtwork: some View {
        Circle()
            .fill(artworkGradient(0x793F9E, 0x39194E))
            .frame(width: 16.5, height: 16.5)
            .overlay {
                coloredSymbol("globe", size: 13.5, highlight: 0xFFF1F8, shade: 0xE6C7FD)
            }
    }

    private var mcpArtwork: some View {
        ZStack {
            Path { links in
                links.move(to: CGPoint(x: 8.5, y: 3.6))
                links.addLine(to: CGPoint(x: 3.7, y: 12.6))
                links.addLine(to: CGPoint(x: 13.3, y: 12.6))
                links.closeSubpath()
            }
            .stroke(artworkGradient(0xFFFFFF, 0xCFA9F3), style: StrokeStyle(lineWidth: 1.35, lineJoin: .round))

            Circle()
                .fill(artworkGradient(0xFFFFED, 0xFFC384))
                .frame(width: 4.6, height: 4.6)
                .position(x: 8.5, y: 3.6)
            Circle()
                .fill(artworkGradient(0xF9E9FF, 0xC398EF))
                .frame(width: 4.6, height: 4.6)
                .position(x: 3.7, y: 12.6)
            Circle()
                .fill(artworkGradient(0xFFE1ED, 0xFF92BC))
                .frame(width: 4.6, height: 4.6)
                .position(x: 13.3, y: 12.6)
        }
        .frame(width: 17, height: 17)
    }

    private var servicesArtwork: some View {
        VStack(spacing: 1.35) {
            serviceBay(indicator: 0xFFE9B3)
            serviceBay(indicator: 0xE7F1C8)
        }
    }

    private func serviceBay(indicator: UInt32) -> some View {
        RoundedRectangle(cornerRadius: 1.7)
            .fill(artworkGradient(0x4D664A, 0x223A31))
            .frame(width: 15.5, height: 5.3)
            .overlay {
                HStack(spacing: 1) {
                    Capsule().fill(.white.opacity(0.65)).frame(width: 4.5, height: 0.95)
                    Spacer(minLength: 0)
                    Circle().fill(Color.fromHex6(indicator)).frame(width: 1.6, height: 1.6)
                }
                .padding(.horizontal, 2)
            }
    }

    private var browserExtensionsArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2.5)
                .fill(artworkGradient(0xFFFCF0, 0xF3C596))
                .frame(width: 13.6, height: 12)
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(Color.fromHex6(0xB67450))
                        .frame(width: 9.4, height: 0.85)
                        .padding(.top, 2)
                }
                .offset(x: -1.6, y: -1.9)
            coloredSymbol("puzzlepiece.fill", size: 12.5, highlight: 0xB45BC6, shade: 0x60267C)
                .rotationEffect(.degrees(-10))
                .offset(x: 2.8, y: 2.5)
        }
    }

    private var terminalArtwork: some View {
        let screen = RoundedRectangle(cornerRadius: 2.7)
        return screen.fill(artworkGradient(0x302B37, 0x17141D))
            .frame(width: 16.8, height: 13)
            .overlay {
                screen.strokeBorder(.white.opacity(0.28), lineWidth: 0.55)
            }
            .overlay {
                HStack(spacing: 1.8) {
                    coloredSymbol("chevron.right", size: 7.0, highlight: 0xFFF5CF, shade: 0xFFB567)
                    Capsule()
                        .fill(Color.fromHex6(0xFFB567))
                        .frame(width: 4.2, height: 1.2)
                        .offset(y: 2.4)
                }
            }
    }

    private var inferenceArtwork: some View {
        coloredSymbol("brain.fill", size: 16.5, highlight: 0xFFF1F7, shade: 0xE7AAED)
            .overlay {
                coloredSymbol("brain", size: 16.5, highlight: 0x9B4ABA, shade: 0x5D2A88)
            }
    }

    private var retrievalArtwork: some View {
        HStack(alignment: .bottom, spacing: 0.9) {
            bookSpine(width: 4.1, height: 13.7, highlight: 0xFFD390, shade: 0xD48337)
            bookSpine(width: 4.7, height: 15.3, highlight: 0xFFF4D7, shade: 0xCBAE80)
            bookSpine(width: 4.0, height: 12.3, highlight: 0xF0A48A, shade: 0xAB4F4F)
        }
    }

    private func bookSpine(width: CGFloat, height: CGFloat, highlight: UInt32, shade: UInt32) -> some View {
        RoundedRectangle(cornerRadius: 0.9)
            .fill(artworkGradient(highlight, shade))
            .frame(width: width, height: height)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(.black.opacity(0.25))
                    .frame(width: width - 1.3, height: 0.9)
                    .padding(.top, 3)
            }
    }

    private var storageArtwork: some View {
        let enclosure = RoundedRectangle(cornerRadius: 2.8)
        return enclosure.fill(artworkGradient(0xFAF6F3, 0xABA2AB))
            .frame(width: 16.5, height: 13.4)
            .overlay {
                enclosure.strokeBorder(.black.opacity(0.24), lineWidth: 0.55)
            }
            .overlay(alignment: .top) {
                Capsule().fill(.white.opacity(0.8))
                    .frame(width: 9.5, height: 0.85)
                    .padding(.top, 2)
            }
            .overlay(alignment: .bottom) {
                Capsule()
                    .fill(artworkGradient(0x726678, 0x393240))
                    .frame(width: 13.0, height: 3.7)
                    .overlay(alignment: .trailing) {
                        Circle().fill(Color.fromHex6(0xFFE1A6))
                            .frame(width: 1.5, height: 1.5)
                            .padding(.trailing, 1.55)
                    }
                    .padding(.bottom, 1.4)
            }
    }

    private var diagnosticsArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(artworkGradient(0x624455, 0x351F36))
            Capsule().fill(.white.opacity(0.2)).frame(width: 13, height: 0.7)
            Path { pulse in
                pulse.move(to: CGPoint(x: 2.1, y: 7.1))
                pulse.addLine(to: CGPoint(x: 5.0, y: 7.1))
                pulse.addLine(to: CGPoint(x: 7.2, y: 3.2))
                pulse.addLine(to: CGPoint(x: 9.4, y: 10.2))
                pulse.addLine(to: CGPoint(x: 11.4, y: 5.4))
                pulse.addLine(to: CGPoint(x: 13.0, y: 7.1))
                pulse.addLine(to: CGPoint(x: 15.0, y: 7.1))
            }
            .stroke(artworkGradient(0xFFE4AE, 0xFF967D), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 17, height: 13)
    }

    /// 液面和气泡裁在瓶身内，侧栏尺寸下仍保留独立的瓶口与轮廓。
    private var labsArtwork: some View {
        artworkGradient(0xFFF9E2, 0xF3C3C3)
            .frame(width: 17, height: 17)
            .overlay(alignment: .bottom) {
                artworkGradient(0xFFD08D, 0xEF803F)
                    .frame(height: 7.5)
                    .overlay(alignment: .topLeading) {
                        Circle()
                            .fill(Color.fromHex6(0xFFF6D4))
                            .frame(width: 1.7, height: 1.7)
                            .padding(.leading, 6)
                            .padding(.top, 1.3)
                    }
            }
            .mask { symbolImage("flask.fill", size: 16.5) }
    }

    private func artworkGradient(_ highlight: UInt32, _ shade: UInt32) -> LinearGradient {
        LinearGradient(
            colors: [Color.fromHex6(highlight), Color.fromHex6(shade)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    /// 用符号的实际边界承接材质，避免按字号套方框时裁掉横向轮廓。
    private func coloredSymbol(_ name: String, size: CGFloat, highlight: UInt32, shade: UInt32) -> some View {
        symbolImage(name, size: size)
            .hidden()
            .overlay {
                artworkGradient(highlight, shade).mask { symbolImage(name, size: size) }
            }
    }

    /// 浮雕只改变符号内部的明暗，避免轮廓变粗后挤掉细笔画。
    private func raisedSymbol(_ name: String, size: CGFloat, scheme: ColorScheme) -> some View {
        symbolImage(name, size: size)
            .foregroundStyle(.primary)
            .environment(\.colorScheme, scheme)
            .overlay {
                LinearGradient(
                    colors: [.white.opacity(0.24), .clear, .black.opacity(0.16)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .mask { symbolImage(name, size: size) }
            }
    }

    private func symbolImage(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .symbolRenderingMode(.monochrome)
    }
}

extension SettingsCategoryIcon {
    /// 在 23 pt 坐标内绘制同一套图形，再按显示位置等比缩放。
    init(tab: SettingsView.SettingsTab, size: CGFloat = 23) {
        self.init(symbol: tab.navigationSymbol, palette: tab.iconPalette, size: size)
    }
}

/// 设置内跳转的图标使用现有深链的目标分类，定位到分组时也与侧栏身份一致。
struct SettingsJumpLabel: View {
    let title: LocalizedStringKey
    let target: String
    let iconSize: CGFloat

    init(_ title: LocalizedStringKey, target: String, iconSize: CGFloat = 15) {
        self.title = title
        self.target = target
        self.iconSize = iconSize
    }

    var body: some View {
        HStack(spacing: 6) {
            if let tab = SettingsView.tab(for: target) {
                SettingsCategoryIcon(tab: tab, size: iconSize)
            }
            Text(title)
        }
    }
}
