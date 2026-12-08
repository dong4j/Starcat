//
//  从容器内的标记视图扩散一次彩色点阵。局部折射和边缘余光共用波前。
//

import SwiftUI

/// 每个容器用 `colorDotWaveSource()` 标记一个波源，再传入新的非空 `trigger` 播放一次。
/// 初始值只用于对比，清空 `trigger` 停止。内容闭包接收是否正在播放，便于保留成功态文案。
struct ColorDotWave<Trigger: Equatable, Content: View>: View {
    let trigger: Trigger?
    let cornerRadius: CGFloat
    /// 绘制范围可伸入内容周围的留白，避免点阵的亮边压住贴边的文字。
    var drawingOutset: CGFloat = 0
    @ViewBuilder let content: (Bool) -> Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Namespace private var coordinateSpace
    @State private var layout: ColorDotWaveLayout?
    @State private var playingTrigger: Trigger?

    var body: some View {
        KeyframeAnimator(initialValue: 1.0, trigger: playingTrigger) { progress in
            let frame = activeFrame(at: progress)
            content(frame != nil)
                .environment(\.colorDotWaveFrame, frame)
                .overlay {
                    if let frame {
                        let shape = RoundedRectangle(cornerRadius: max(0, cornerRadius))
                        shape.fill(.white)
                            .colorEffect(frame.dots(isDark: colorScheme == .dark, cornerRadius: cornerRadius))
                            .clipShape(shape)
                            .frame(width: frame.drawingBounds.width, height: frame.drawingBounds.height)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        } keyframes: { _ in
            MoveKeyframe(0)
            LinearKeyframe(1, duration: 1.6)
        }
        .overlayPreferenceValue(ColorDotWaveSourceKey.self) { source in
            GeometryReader { geometry in
                let measured = source.map { ColorDotWaveLayout(size: geometry.size, source: geometry[$0]) }
                Color.clear
                    .onChange(of: measured, initial: true) { _, measured in
                        layout = measured
                    }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // 消费当前容器的波源，外层容器只接收自己内容里标记的波源。
        .transformPreference(ColorDotWaveSourceKey.self) { $0 = nil }
        .coordinateSpace(name: coordinateSpace)
        .onChange(of: trigger) { _, trigger in
            playingTrigger = reduceMotion ? nil : trigger
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { playingTrigger = nil }
        }
    }

    private func activeFrame(at progress: Double) -> ColorDotWaveFrame? {
        guard let playingTrigger, playingTrigger == trigger, !reduceMotion, progress < 1,
              let layout, layout.size.width > 0, layout.size.height > 0, !layout.source.isEmpty
        else { return nil }
        let drawingBounds = CGRect(origin: .zero, size: layout.size)
            .insetBy(dx: -drawingOutset, dy: -drawingOutset)
        return ColorDotWaveFrame(
            progress: progress, drawingBounds: drawingBounds, source: layout.source, coordinateSpace: coordinateSpace
        )
    }
}

private struct ColorDotWaveLayout: Equatable, Sendable {
    let size: CGSize
    let source: CGRect
}

/// 用锚点传出波源边界，让容器用自己的坐标解析位置。
private struct ColorDotWaveSourceKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private extension EnvironmentValues {
    @Entry var colorDotWaveFrame: ColorDotWaveFrame?
}

/// 点阵与折射共享绘制坐标。波源和子视图仍用容器测量，传入着色器前移到扩展后的原点。
private struct ColorDotWaveFrame: Sendable {
    let progress: Double
    let drawingBounds: CGRect
    let source: CGRect
    let coordinateSpace: Namespace.ID?

    static let idle = ColorDotWaveFrame(
        progress: 1, drawingBounds: CGRect(x: 0, y: 0, width: 1, height: 1), source: .zero, coordinateSpace: nil
    )

    func dots(isDark: Bool, cornerRadius: CGFloat) -> Shader {
        ShaderLibrary.default.starcatColorDotWaveDots(
            .float2(drawingBounds.size), sourceBounds, .float(progress), .float(isDark ? 1.0 : 0.0), .float(cornerRadius)
        )
    }

    func refraction(layerOrigin: CGPoint) -> Shader {
        let drawingOrigin = CGPoint(x: layerOrigin.x - drawingBounds.minX, y: layerOrigin.y - drawingBounds.minY)
        return ShaderLibrary.default.starcatColorDotWaveRefraction(
            .float2(drawingOrigin), .float2(drawingBounds.size), sourceBounds, .float(progress)
        )
    }

    private var sourceBounds: Shader.Argument {
        .float4(
            Float(source.minX - drawingBounds.minX), Float(source.minY - drawingBounds.minY),
            Float(source.width), Float(source.height)
        )
    }
}

private struct ColorDotWaveRefraction: ViewModifier {
    @Environment(\.colorDotWaveFrame) private var frame

    func body(content: Content) -> some View {
        content.visualEffect { [frame] effect, geometry in
            let origin = frame?.coordinateSpace.map { geometry.frame(in: .named($0)).origin } ?? .zero
            return effect.layerEffect(
                (frame ?? .idle).refraction(layerOrigin: origin),
                maxSampleOffset: CGSize(width: 8, height: 8),
                isEnabled: frame != nil
            )
        }
    }
}

extension View {
    /// 用视图实际边界计算波源，鼠标和键盘激活都从同一个位置发出。
    func colorDotWaveSource(isEnabled: Bool = true) -> some View {
        anchorPreference(key: ColorDotWaveSourceKey.self, value: .bounds) { isEnabled ? $0 : nil }
    }

    /// 对原生 SwiftUI 内容开启可选 RGB 折射；AppKit 承载的内容可直接保留点阵覆盖。
    func colorDotWaveRefraction() -> some View {
        modifier(ColorDotWaveRefraction())
    }
}
