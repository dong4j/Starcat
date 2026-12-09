//
//  Release 附件进度和成功交接。实时进度与离场底板共用同一套暖色点阵。
//

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// 扫光按方点的中心取样，让方点依次点亮；负相位绘制静态进度。
/// appearance 的两个分量分别表示深色主题和从右向左的进度方向。
static half4 releaseDownloadProgressPixel(float2 position, float width, float sweepPhase, float2 appearance) {
    float x = mix(position.x, width - position.x, appearance.y);
    constexpr float pitch = 6.0;
    float2 grid = float2(x, position.y) / pitch;
    float2 cell = floor(grid);
    float2 offset = abs(fract(grid) - 0.5) * pitch;
    float crest = 0.0;
    float wake = 0.0;
    if (sweepPhase >= 0.0) {
        float band = clamp(width * 0.08, 7.0, 62.0);
        float waveX = mix(-2.5 * band, width + 4.5 * band, sweepPhase);
        float rowOffset = (fract(cell.y * 0.618) - 0.5) * 0.30;
        float distance = ((cell.x + 0.5) * pitch - waveX) / band + rowOffset;
        float tail = (distance + 1.1) / 1.65;
        crest = exp(-distance * distance);
        wake = exp(-tail * tail);
    }

    float ramp = smoothstep(0.0, 1.0, x / max(width, 1.0));
    half3 tint = mix(half3(0.98h, 0.33h, 0.19h), half3(1.0h, 0.66h, 0.14h), half(ramp));
    half dark = half(appearance.x);
    half fillAlpha = mix(0.16h, 0.26h, dark) + half(0.05 * crest + 0.035 * wake);
    half4 fill = half4(tint * fillAlpha, fillAlpha);

    float distanceToCenter = max(offset.x, offset.y) - crest * 0.26;
    float dotMask = 1.0 - smoothstep(0.86, 1.37, distanceToCenter);
    float variation = 0.68 + 0.32 * fract(dot(cell, float2(0.382, 0.618)));
    half dotAlpha = half(dotMask * (0.20 + (0.36 * crest + 0.12 * wake) * variation));
    half3 litDot = mix(tint, half3(1.0h, 0.95h, 0.76h), half(0.88 * crest + 0.10 * wake));
    half3 dotColor = mix(tint * 0.56h, litDot, dark);
    half4 dottedFill = half4(dotColor * dotAlpha, dotAlpha) + fill * (1.0h - dotAlpha);

    float edgeDistance = max(width - x, 0.0);
    half edgeAlpha = half(0.54 * (1.0 - smoothstep(0.40, 1.65, edgeDistance))
                          + 0.12 * exp(-edgeDistance / 4.0));
    half3 edgeColor = mix(half3(0.84h, 0.37h, 0.05h), half3(1.0h, 0.86h, 0.41h), dark);
    return half4(edgeColor * edgeAlpha, edgeAlpha) + dottedFill * (1.0h - edgeAlpha);
}

/// 着色范围由实际进度宽度限定，外部裁切负责附件行的圆角。
[[ stitchable ]] half4 starcatReleaseDownloadProgress(
    float2 position, half4 source, float4 bounds, float sweepPhase, float2 appearance
) {
    return releaseDownloadProgressPixel(position - bounds.xy, bounds.z, sweepPhase, appearance);
}

/// 满格后弯曲进度填充的下沿。下载态与完成态共用轮廓，行的外框和控件仍由 SwiftUI 布局。
[[ stitchable ]] half4 starcatReleaseDownloadCompletion(
    float2 position, SwiftUI::Layer afterFace, float2 size, float phase, half4 green, texture2d<half> beforeFace,
    float sweepPhase, float2 appearance, float savedFillOpacity
) {
    constexpr sampler sourceSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float x = mix(position.x, size.x - position.x, appearance.y);
    float direction = mix(1.0, -1.0, appearance.y);
    float band = clamp(size.x * 0.12, 22.0, 96.0);
    float travel = smoothstep(0.21, 0.74, phase);
    float waveX = mix(-band * 1.20, size.x + band * 0.76, travel);
    float height = position.y / size.y - 0.5;
    float waveDistance = (x - waveX) / band;
    float distance = waveDistance + (0.45 + 1.25 * height) * height;
    half entered = half(1.0 - smoothstep(-0.30, 0.28, distance));

    // 起伏直接裁掉下沿的填充像素。波峰离开后恢复满高，避免细描边被平直底色吞没。
    float rise = smoothstep(0.0, 0.21, phase) * (1.0 - smoothstep(0.23, 0.46, phase));
    float leadingLift = rise * (1.0 - smoothstep(0.0, size.x * 0.38, x));
    float strength = smoothstep(0.24, 0.37, phase) * (1.0 - smoothstep(0.73, 1.0, phase));
    float contourDistance = (waveDistance + 0.26) * 1.3;
    float travelingLift = exp(-contourDistance * contourDistance) * strength;
    float lift = min(size.y * 0.35, 14.0) * max(leadingLift, travelingLift);
    float lowerEdge = size.y - lift;
    half fillCoverage = half(1.0 - smoothstep(0.0, 1.25, position.y - lowerEdge));

    float crestDistance = (distance - 0.22) * 2.0;
    float wakeDistance = (distance + 0.48) * 1.35;
    float crest = exp(-crestDistance * crestDistance);
    float wake = exp(-wakeDistance * wakeDistance);
    float lens = exp(-distance * distance * 1.65);
    float refraction = lens * strength;
    float2 center = position + float2(direction * (crest - wake) * 8.0 * strength,
                                      lift * 0.24 + (crest - wake) * 5.0 * strength);
    float2 spread = float2(16.0, 2.5) * refraction;
    float2 nearSpread = spread * 0.45;
    float2 end = size - 0.01;

    // 两张前景都只含文字和控件。把底色留在独立的填充里，折射扫过时文字和轮廓各自保持清晰的边界。
    half4 foreground = half4(0.0h);
    if (entered < 1.0) {
        half4 before = beforeFace.sample(sourceSampler, center / size) * 0.28h;
        before += (beforeFace.sample(sourceSampler, (center - nearSpread) / size)
                 + beforeFace.sample(sourceSampler, (center + nearSpread) / size)) * 0.24h;
        before += (beforeFace.sample(sourceSampler, (center - spread) / size)
                 + beforeFace.sample(sourceSampler, (center + spread) / size)) * 0.12h;
        foreground += before * (1.0h - entered);
    }
    if (entered > 0.0) {
        half4 after = afterFace.sample(clamp(center, float2(0.0), end)) * 0.28h;
        after += (afterFace.sample(clamp(center - nearSpread, float2(0.0), end))
                + afterFace.sample(clamp(center + nearSpread, float2(0.0), end))) * 0.24h;
        after += (afterFace.sample(clamp(center - spread, float2(0.0), end))
                + afterFace.sample(clamp(center + spread, float2(0.0), end))) * 0.12h;
        foreground += after * entered;
    }

    float2 dotPosition = clamp(float2(center.x, position.y + lift * 0.65), float2(0.0), end);
    half4 dots = releaseDownloadProgressPixel(dotPosition, size.x, sweepPhase, appearance);
    half4 fill = mix(dots, half4(green.rgb * half(savedFillOpacity), half(savedFillOpacity)), entered);
    float edge = 1.0 - smoothstep(0.32, 1.70, abs(position.y - (lowerEdge - 0.9)));
    float edgeFade = smoothstep(0.0, 0.12, phase) * (1.0 - smoothstep(0.74, 1.0, phase));
    half3 amber = mix(half3(0.80h, 0.36h, 0.08h), half3(1.0h, 0.76h, 0.37h), half(appearance.x));
    half3 edgeColor = mix(amber, green.rgb, entered);
    fill = mix(fill, half4(edgeColor, 1.0h), half(0.88 * edge * edgeFade)) * fillCoverage;

    half4 color = foreground + fill * (1.0h - foreground.a);
    float glintDistance = (distance - 0.07) * 5.0;
    float glint = exp(-glintDistance * glintDistance);
    float rim = exp(-(size.x - x) / (band * 0.55)) * smoothstep(0.62, 0.73, phase);
    half reflection = half((0.18 * crest + 0.20 * lens + 0.08 * wake + 0.16 * rim + 0.16 * glint) * strength);
    half3 glass = mix(green.rgb, half3(0.76h, 1.0h, 0.84h), half(0.36 * crest + 0.51 * glint));
    return mix(color, half4(glass, 1.0h), reflection * fillCoverage);
}
