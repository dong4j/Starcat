import AppKit
import SwiftUI

/// 持久化的是款式，替换图案由当前外观决定。预览和实际 Dock 共用资源。
enum DockIconStyle: String, CaseIterable, Identifiable {
    case standard
    case appStore
    case glass
    case enamel

    static func availableStyles(in channel: DistributionChannel) -> [Self] {
        allCases.filter { $0.availableStyle(in: channel) == $0 }
    }

    func availableStyle(in channel: DistributionChannel) -> Self {
        self == .appStore && channel.isAppStore ? .standard : self
    }

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "settings.appearance.dock.standard"
        case .appStore: "settings.appearance.dock.appStore"
        case .glass: "settings.appearance.dock.glass"
        case .enamel: "settings.appearance.dock.enamel"
        }
    }

    /// 从安装包读取默认预览，避免启动时已恢复的自选图案覆盖「默认」卡片。
    @MainActor static let originalImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    /// 替换资源的可见轮廓已按默认渠道图标对齐，运行时直接使用同一份图案。
    func assetName(isDark: Bool) -> String? {
        switch self {
        case .standard: nil
        case .appStore: "DockIconAppStore"
        case .glass: isDark ? "DockIconGlassDark" : "DockIconGlassLight"
        case .enamel: isDark ? "DockIconEnamelDark" : "DockIconEnamelLight"
        }
    }

    @MainActor func previewImage(isDark: Bool) -> NSImage {
        customImage(isDark: isDark) ?? Self.originalImage
    }

    /// 默认款或资源缺失时交给 AppKit 恢复当前安装包的图案。
    @MainActor func apply(appearance: NSAppearance) {
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        NSApp.applicationIconImage = availableStyle(in: .current).customImage(isDark: isDark)
    }

    @MainActor private func customImage(isDark: Bool) -> NSImage? {
        guard let name = assetName(isDark: isDark) else { return nil }
        return NSImage(named: name)
    }
}
