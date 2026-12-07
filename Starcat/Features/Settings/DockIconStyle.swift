import AppKit
import CoreImage
import SwiftUI

/// 用户选择的 Dock 图案。预览与运行中应用图标共用原始渠道图像。
enum DockIconStyle: String, CaseIterable, Identifiable {
    case standard
    case graphite

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "settings.appearance.dock.standard"
        case .graphite: "settings.appearance.dock.graphite"
        }
    }

    /// 首次赋值之前从 AppKit 捕获，保留 App Store 与 Direct 的渠道图案。
    @MainActor static let originalImage: NSImage = NSApp.applicationIconImage
        ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    @MainActor private static let graphiteImage: NSImage = {
        guard let data = originalImage.tiffRepresentation, let source = CIImage(data: data) else { return originalImage }
        let graphite = source.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        guard let rendered = CIContext().createCGImage(graphite, from: graphite.extent) else { return originalImage }
        return NSImage(cgImage: rendered, size: originalImage.size)
    }()

    @MainActor var image: NSImage {
        self == .standard ? Self.originalImage : Self.graphiteImage
    }

    /// 将 nil 交给 AppKit，恢复当前安装包的默认 Dock 图案。
    @MainActor func apply() {
        NSApp.applicationIconImage = self == .standard ? nil : image
    }
}
