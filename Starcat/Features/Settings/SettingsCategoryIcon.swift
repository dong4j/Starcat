import SwiftUI

/// 同一分类在明暗主题下保持相同色相。浅色用柔和底色承托深色字形，深色加深底色以保留浅色字形的对比度。
enum SettingsIconPalette {
    case warmGray, graphite, apricot, coral, gold, olive, plum, rose

    func background(for colorScheme: ColorScheme) -> Color {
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

/// 侧栏、搜索、账号概览与相关设置入口共用的图标底板。
struct SettingsCategoryIcon: View {
    let symbol: String
    let palette: SettingsIconPalette

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.primary)
            .frame(width: 23, height: 23)
            .background {
                shape.fill(palette.background(for: colorScheme))
                    .overlay {
                        shape.strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.45 : 0.10),
                            lineWidth: contrast == .increased ? 1 : 0.5
                        )
                    }
            }
            .accessibilityHidden(true)
    }
}
