// Dock 图标的双面折射转场。旧面来自快照，新面由 SwiftUI 提供，波前决定当前像素显示哪一面。

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

static float waveFalloff(float distance, float width) {
    float normalized = distance / width;
    return exp(-normalized * normalized);
}

/// 新面的模糊取样限制在声明的 18 pt 内。背景已铺满卡片，边缘取样沿用最近的背景色。
static float2 dockFaceSamplePoint(float2 position, float2 offset, float4 bounds) {
    float2 limitedOffset = clamp(offset, float2(-18.0), float2(18.0));
    return clamp(position + limitedOffset, bounds.xy + 0.5, bounds.xy + bounds.zw - 0.5);
}

/// 以原作报告卡的比例计算传播，再映射到实际缩略图；宽度改变时，交接仍在同一相对位置发生。
[[ stitchable ]] half4 starcatDockIconPrismSweep(float2 position, SwiftUI::Layer afterFace,
                                                 float4 bounds, float age, texture2d<half> beforeFace) {
    constexpr sampler sourceSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr float2 referenceSize(625.0, 328.0);
    float2 size = max(bounds.zw, float2(1.0));
    float2 uv = (position - bounds.xy) / size;
    if (age <= 0.0) {
        return beforeFace.sample(sourceSampler, uv);
    }
    if (age >= 1.60) {
        return afterFace.sample(position);
    }

    float2 fromOrigin = uv * referenceSize + float2(0.0, 3.0);
    float travel = length(fromOrigin);
    float2 ray = fromOrigin / max(travel, 1.0);
    float2 tangent = float2(-ray.y, ray.x);
    float radius = 18.0 + age * (1180.0 + age * (-615.0 + 215.0 * age));
    float distanceToFront = travel - radius;
    float entered = (1.0 - smoothstep(-24.0, 29.0, distanceToFront)) * smoothstep(0.0, 0.067, age);
    float3 color = float3(0.0);

    // 波前把旧面朝传播方向拉开。跨过波峰后才将它交给新面。
    if (entered < 0.999) {
        float refraction = waveFalloff(distanceToFront + 3.0, 46.0) * smoothstep(0.0, 0.067, age);
        float2 displaced = uv - ray * (17.0 * refraction) / referenceSize;
        float2 smear = ray * (15.0 * refraction) / referenceSize;
        float2 scatter = tangent * (8.0 * refraction) / referenceSize;
        float3 oldFace = float3(beforeFace.sample(sourceSampler, displaced).rgb) * 0.40;
        oldFace += float3(beforeFace.sample(sourceSampler, displaced - smear).rgb
                        + beforeFace.sample(sourceSampler, displaced + smear).rgb) * 0.20;
        oldFace += float3(beforeFace.sample(sourceSampler, displaced - scatter).rgb
                        + beforeFace.sample(sourceSampler, displaced + scatter).rgb) * 0.10;
        color = oldFace * (1.0 - entered);
    }

    // 清晰度按各像素到起点的距离恢复，右侧依次显露而不是随着光带一起突然变清。
    if (entered > 0.001) {
        float focusTime = 0.12 + travel * (0.00072 + 0.00000105 * travel);
        float clearing = smoothstep(focusTime - 0.11, focusTime + 0.24, age);
        float2 viewScale = size / referenceSize;
        float2 drift = -ray * (17.0 * (1.0 - clearing)) * viewScale;
        float2 longBlur = ray * (19.0 * (1.0 - clearing)) * viewScale;
        float2 shortBlur = tangent * (12.0 * (1.0 - clearing)) * viewScale;
        float3 newFace = float3(afterFace.sample(dockFaceSamplePoint(position, drift, bounds)).rgb) * 0.40;
        newFace += float3(afterFace.sample(dockFaceSamplePoint(position, drift - longBlur, bounds)).rgb
                        + afterFace.sample(dockFaceSamplePoint(position, drift + longBlur, bounds)).rgb) * 0.20;
        newFace += float3(afterFace.sample(dockFaceSamplePoint(position, drift - shortBlur, bounds)).rgb
                        + afterFace.sample(dockFaceSamplePoint(position, drift + shortBlur, bounds)).rgb) * 0.10;
        color += newFace * entered;
    }

    // 银白波峰、较宽的余光和贴着圆角退去的反射分开衰减，避免变成一道硬边扫光。
    float crest = waveFalloff(distanceToFront - 9.0, distanceToFront > 9.0 ? 34.0 : 44.0);
    float wake = waveFalloff(distanceToFront + 62.0, 62.0);
    float2 edges = abs((uv - 0.5) * size) - size * 0.5 + 5.0;
    float edgeDistance = max(5.0 - length(max(edges, 0.0)) - min(max(edges.x, edges.y), 0.0), 0.0);
    float localTime = age - travel * (0.00074 + 0.00000068 * travel);
    float rimLife = smoothstep(-0.01, 0.15, localTime) * (1.0 - smoothstep(0.25, 0.92, localTime));
    float rim = entered * rimLife * (0.23 * exp(-edgeDistance / 1.25) + 0.10 * exp(-edgeDistance / 5.0));
    float intensity = smoothstep(0.012, 0.19, age) * (1.0 - smoothstep(1.35, 1.60, age));
    float3 reflection = float3(0.94, 0.97, 1.0) * (0.24 * crest + 0.075 * wake + rim);
    return half4(half3(color + (1.0 - color) * reflection * intensity), 1.0h);
}
