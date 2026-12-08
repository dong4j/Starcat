//
//  点阵与 RGB 折射共用从标记区域扩散的波前。所有距离均使用容器坐标中的 pt。
//

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

static float colorDotWaveRoundedDistance(float2 point, float2 halfSize, float radius) {
    radius = clamp(radius, 0.0, min(halfSize.x, halfSize.y));
    float2 corner = abs(point) - halfSize + radius;
    return length(max(corner, 0.0)) + min(max(corner.x, corner.y), 0.0) - radius;
}

static float colorDotWaveDistance(float2 point, float2 size, float2 origin, float progress) {
    float reach = length(max(origin, size - origin));
    float travel = clamp((progress - 0.045) / 0.54, 0.0, 1.0);
    float radius = mix(5.0, reach + 64.0, travel * (0.67 + 0.33 * travel));
    return length(point - origin) - radius;
}

static float colorDotWaveFalloff(float distance, float width) {
    float normalized = distance / width;
    return exp(-normalized * normalized);
}

/// 固定网格只改变亮度和点径。与波峰独立衰减的边缘点阵用于把扫光收在容器内。
static half4 colorDotWaveColor(
    float2 point, float2 size, float4 source, float progress, float dark, float radius, float rosePalette
) {
    float2 origin = source.xy + source.zw * 0.5;
    float distance = colorDotWaveDistance(point, size, origin, progress);
    float sweep = smoothstep(0.0, 0.08, progress) * (1.0 - smoothstep(0.54, 0.77, progress));
    float crest = colorDotWaveFalloff(distance, 48.0) * sweep;
    float wake = colorDotWaveFalloff(distance + 39.0, 78.0) * sweep;
    float edge = -colorDotWaveRoundedDistance(point - size * 0.5, size * 0.5, radius);
    float rim = exp(-abs(edge - 2.0) / 7.0)
        * (1.0 - smoothstep(-22.0, 18.0, distance))
        * smoothstep(0.09, 0.28, progress)
        * (1.0 - smoothstep(0.58, 1.0, progress));

    float2 grid = point / 4.2;
    float2 cell = floor(grid);
    float grain = fract(dot(cell, float2(0.38197, 0.61803)));
    float strength = max(crest, max(wake * 0.52, rim * 0.8));
    float dotRadius = 0.54 + strength * 0.68 + grain * 0.20;
    float dotDistance = length((fract(grid) - 0.5) * 4.2);
    float dots = 1.0 - smoothstep(dotRadius - 0.35, dotRadius + 0.35, dotDistance);

    float2 uv = point / size;
    float hue = 0.96 + 0.43 * uv.x - 0.26 * uv.y + progress * 0.34;
    float3 spectrum = 0.53 + 0.47 * cos(6.2831853 * (hue + float3(0.0, 0.67, 0.34)));
    float3 seed = mix(float3(0.19, 0.27, 0.52), float3(0.88, 0.96, 1.0), dark);
    if (rosePalette > 0.5) {
        // 只换点阵着色，保留彩色波的扩散、余光与亮暗主题对比。
        float tint = 0.5 + 0.5 * cos(6.2831853 * hue);
        spectrum = mix(float3(0.88, 0.11, 0.33), float3(1.0, 0.37, 0.51), smoothstep(0.0, 0.65, tint));
        spectrum = mix(spectrum, float3(1.0, 0.73, 0.61), smoothstep(0.65, 1.0, tint));
        seed = mix(float3(0.60, 0.15, 0.30), float3(1.0, 0.83, 0.87), dark);
    }
    float3 color = mix(spectrum * 0.68, mix(spectrum, float3(1.0), 0.15), dark);
    float colorAlpha = dots * strength * mix(0.70, 0.91, dark) * (0.65 + grain * 0.35)
        + (crest * 0.065 + wake * 0.04) * dark;

    // 先点亮波源的胶囊区域，让彩色波有明确的视觉起点。
    float sourceEdge = colorDotWaveRoundedDistance(point - origin, source.zw * 0.5, source.w * 0.5);
    float ignition = smoothstep(0.0, 0.028, progress) * (1.0 - smoothstep(0.07, 0.19, progress));
    float seedAlpha = ignition * (1.0 - smoothstep(-0.5, 0.5, sourceEdge))
        * (1.0 - smoothstep(1.00, 1.38, dotDistance)) * 0.78;
    float remaining = 1.0 - seedAlpha;
    return half4(half3(seed * seedAlpha + color * colorAlpha * remaining),
                 half(seedAlpha + colorAlpha * remaining));
}

[[ stitchable ]] half4 starcatColorDotWaveDots(
    float2 position, half4, float2 size, float4 source, float progress, float dark, float radius, float rosePalette
) {
    return colorDotWaveColor(position, size, source, progress, dark, radius, rosePalette);
}

static float2 colorDotWaveRefractionVector(float2 point, float2 size, float4 source, float progress) {
    float2 origin = source.xy + source.zw * 0.5;
    float distance = colorDotWaveDistance(point, size, origin, progress);
    float strength = colorDotWaveFalloff(distance - 13.0, 56.0)
        * smoothstep(0.0, 0.08, progress) * (1.0 - smoothstep(0.54, 0.77, progress));
    float2 ray = (point - origin) / max(length(point - origin), 1.0);
    return (ray + float2(0.32, -0.13)) * strength;
}

static half4 colorDotWaveSplit(half4 warm, half4 center, half4 cool) {
    half3 split = half3(warm.r, center.g, cool.b);
    // 透明底上的深色标题也需要有色边，仅沿两侧新增的像素轮廓补一点颜色。
    split.r = max(split.r, (warm.a - center.a) * 0.46h);
    split.b = max(split.b, (cool.a - center.a) * 0.59h);
    return half4(split, max(center.a, max(warm.a, cool.a)));
}

[[ stitchable ]] half4 starcatColorDotWaveRefraction(
    float2 position, SwiftUI::Layer layer, float2 layerOrigin, float2 size, float4 source, float progress
) {
    float2 drift = colorDotWaveRefractionVector(position + layerOrigin, size, source, progress);
    if (dot(drift, drift) < 0.0001) {
        return layer.sample(position);
    }
    return colorDotWaveSplit(
        layer.sample(position + drift * 5.5),
        layer.sample(position + drift * 1.75),
        layer.sample(position - drift * 2.6)
    );
}
