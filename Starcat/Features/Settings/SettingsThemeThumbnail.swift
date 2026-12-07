import SwiftUI

/// 原创三栏缩略图与应用主窗口对应。按可用宽度绘制，系统模式在同一画面展示明暗两半。
struct SettingsThemeThumbnail: View {
    let mode: AppearanceMode

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            if mode == .system {
                drawWindow(dark: false, in: context, bounds: bounds)
                var darkContext = context
                darkContext.clip(to: Path(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height)))
                drawWindow(dark: true, in: darkContext, bounds: bounds)
            } else {
                drawWindow(dark: mode == .dark, in: context, bounds: bounds)
            }
        }
    }

    private func drawWindow(dark: Bool, in context: GraphicsContext, bounds: CGRect) {
        func fill(_ rect: CGRect, color: Color, radius: CGFloat = 0) {
            context.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(color))
        }

        let tint = dark ? Color(red: 0.20, green: 0.29, blue: 0.42) : Color(red: 0.81, green: 0.88, blue: 0.96)
        let surface = dark ? Color(red: 0.10, green: 0.13, blue: 0.19) : .white
        let text = dark ? Color.white : .black
        let blue = Color(red: 0.22, green: 0.50, blue: 0.90)
        let window = bounds.insetBy(dx: 7, dy: 8)
        let top = window.minY + 13
        let sidebarWidth = window.width * 0.27
        let listWidth = window.width * 0.32
        let listX = window.minX + sidebarWidth
        let detailX = listX + listWidth
        let detailWidth = window.maxX - detailX

        fill(bounds, color: tint)
        fill(window, color: text.opacity(0.16), radius: 5)
        fill(window.insetBy(dx: 0.7, dy: 0.7), color: surface, radius: 4)
        fill(CGRect(x: window.minX + 1, y: top, width: sidebarWidth - 1, height: window.maxY - top - 2),
             color: tint.opacity(dark ? 0.38 : 0.46), radius: 2)
        for (index, color) in [Color.red, .yellow, .green].enumerated() {
            fill(CGRect(x: window.minX + 5 + CGFloat(index) * 4, y: window.minY + 5, width: 2.6, height: 2.6),
                 color: color.opacity(0.85), radius: 1.3)
        }
        fill(CGRect(x: window.minX + 2, y: top - 2, width: window.width - 4, height: 0.6), color: text.opacity(0.16))
        fill(CGRect(x: listX, y: top, width: 0.6, height: window.maxY - top - 2), color: text.opacity(0.16))
        fill(CGRect(x: detailX, y: top, width: 0.6, height: window.maxY - top - 2), color: text.opacity(0.16))

        for index in 0..<4 {
            let offset = CGFloat(index) * 8
            let active = index == 0
            let sidebarY = top + 5 + offset
            if active {
                fill(CGRect(x: window.minX + 3, y: sidebarY - 2, width: sidebarWidth - 6, height: 7),
                     color: blue.opacity(dark ? 0.50 : 0.29), radius: 2)
            }
            fill(CGRect(x: window.minX + 5, y: sidebarY, width: 3, height: 3), color: blue, radius: 0.7)
            fill(CGRect(x: window.minX + 10, y: sidebarY + 0.5, width: sidebarWidth - 14, height: 1.8),
                 color: text.opacity(0.44), radius: 0.7)

            let rowY = top + 4 + CGFloat(index) * 10
            fill(CGRect(x: listX + 3, y: rowY, width: listWidth - 6, height: 8),
                 color: active ? blue.opacity(dark ? 0.42 : 0.26) : text.opacity(0.055), radius: 1.5)
            fill(CGRect(x: listX + 6, y: rowY + 2, width: (listWidth - 9) * 0.73, height: 1.5),
                 color: text.opacity(0.54), radius: 0.7)
            fill(CGRect(x: listX + 6, y: rowY + 4.8, width: (listWidth - 9) * 0.55, height: 1.2),
                 color: text.opacity(0.32), radius: 0.5)
        }
        fill(CGRect(x: detailX + 5, y: top + 5, width: detailWidth * 0.53, height: 3),
             color: text.opacity(0.71), radius: 1)
        fill(CGRect(x: detailX + 5, y: top + 12, width: detailWidth - 10, height: 12),
             color: blue.opacity(dark ? 0.24 : 0.15), radius: 2)
        for index in 0..<3 {
            fill(CGRect(x: detailX + 5, y: top + 30 + CGFloat(index) * 4,
                        width: (detailWidth - 10) * (1 - CGFloat(index) * 0.19), height: 1.5),
                 color: text.opacity(0.34), radius: 0.7)
        }
    }
}
