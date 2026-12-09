//
//  从容器内的标记视图扩散一次彩色点阵。局部折射和边缘余光共用波前。
//

import SwiftUI

enum ColorDotWavePalette: Sendable {
    case spectrum
    case rose
}

/// 用 `colorDotWaveSource()` 标记波源。一个容器有多个触发点时，用 `sourceID` 选择波源。
/// 初始值只用于对比，清空 `trigger` 停止。内容闭包接收是否正在播放，便于保留成功态文案。
struct ColorDotWave<Trigger: Equatable, Content: View>: View {
    let trigger: Trigger?
    let cornerRadius: CGFloat
    /// 绘制范围可伸入内容周围的留白，避免点阵的亮边压住贴边的文字。
    var drawingOutset: CGFloat = 0
    var sourceID: String? = nil
    var palette: ColorDotWavePalette = .spectrum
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
                            .colorEffect(frame.dots(isDark: colorScheme == .dark, cornerRadius: cornerRadius, palette: palette))
                            .clipShape(shape)
                            .frame(width: frame.drawingBounds.width, height: frame.drawingBounds.height)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        } keyframes: { _ in
            MoveKeyframe(0)
            LinearKeyframe(1, duration: 2.2)
        }
        .overlayPreferenceValue(ColorDotWaveSourceKey.self) { sources in
            GeometryReader { geometry in
                let measured = ColorDotWaveLayout(size: geometry.size, sources: sources.mapValues { geometry[$0] })
                Color.clear
                    .onChange(of: measured, initial: true) { _, measured in
                        layout = measured
                    }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // 消费当前容器的波源，外层容器只接收自己内容里标记的波源。
        .transformPreference(ColorDotWaveSourceKey.self) { $0 = [:] }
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
              let layout, layout.size.width > 0, layout.size.height > 0,
              let source = layout.sources[sourceID], !source.isEmpty
        else { return nil }
        let drawingBounds = CGRect(origin: .zero, size: layout.size)
            .insetBy(dx: -drawingOutset, dy: -drawingOutset)
        return ColorDotWaveFrame(
            progress: progress, drawingBounds: drawingBounds, source: source, coordinateSpace: coordinateSpace
        )
    }
}

private struct ColorDotWaveLayout: Equatable, Sendable {
    let size: CGSize
    /// 提前测量各波源，切换触发点时首帧即可使用对应按钮的位置。
    let sources: [String?: CGRect]
}

/// 用锚点传出波源边界，让容器用自己的坐标解析位置。
private struct ColorDotWaveSourceKey: PreferenceKey {
    static let defaultValue: [String?: Anchor<CGRect>] = [:]

    static func reduce(value: inout [String?: Anchor<CGRect>], nextValue: () -> [String?: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { first, _ in first })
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

    func dots(isDark: Bool, cornerRadius: CGFloat, palette: ColorDotWavePalette) -> Shader {
        ShaderLibrary.default.starcatColorDotWaveDots(
            .float2(drawingBounds.size), sourceBounds, .float(progress),
            .float(isDark ? 1.0 : 0.0), .float(cornerRadius), .float(palette == .rose ? 1.0 : 0.0)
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
                // Metal 最远的 RGB 采样在水平 12.32pt、垂直 9.04pt 以内。
                maxSampleOffset: CGSize(width: 13, height: 10),
                isEnabled: frame != nil
            )
        }
    }
}

extension View {
    /// 用视图实际边界计算波源，鼠标和键盘激活都从同一个位置发出。
    func colorDotWaveSource(id: String? = nil, isEnabled: Bool = true) -> some View {
        anchorPreference(key: ColorDotWaveSourceKey.self, value: .bounds) { isEnabled ? [id: $0] : [:] }
    }

    /// 对原生 SwiftUI 内容开启可选 RGB 折射；AppKit 承载的内容可直接保留点阵覆盖。
    func colorDotWaveRefraction() -> some View {
        modifier(ColorDotWaveRefraction())
    }
}
