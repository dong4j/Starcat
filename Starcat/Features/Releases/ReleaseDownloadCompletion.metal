//
//  Release 附件成功交接。旧面来自 100% 下载行的快照，新面由 SwiftUI 提供。
//

#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

/// 同一个波前决定新旧内容交接、局部拉伸和绿光。尾光到右沿后继续衰减，保留清晰的完成态。
[[ stitchable ]] half4 starcatReleaseDownloadCompletion(
    float2 position, SwiftUI::Layer afterFace, float2 size, float phase, half4 green, texture2d<half> beforeFace
) {
    constexpr sampler sourceSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float band = clamp(size.x * 0.095, 22.0, 85.0);
    float travel = min(phase / 0.66, 1.0);
    float waveX = mix(-band * 1.7, size.x + band * 1.15, travel);
    float height = position.y / size.y - 0.5;
    float distance = position.x - waveX - band * (0.18 * height - 0.42 * height * height);
    float entered = 1.0 - smoothstep(-band * 0.32, band * 0.28, distance);
    float fadeIn = smoothstep(0.0, 0.12, phase);
    float fadeOut = 1.0 - smoothstep(0.61, 1.0, phase);
    float normalized = distance / (band * 0.58);
    float refraction = exp(-normalized * normalized) * fadeIn * fadeOut;
    float2 drift = float2(-5.0, height * 5.0) * refraction;
    float2 spread = float2(10.0, 1.75) * refraction;
    float2 center = position + drift;

    half4 color = half4(0.0h);
    if (entered < 1.0) {
        half4 before = beforeFace.sample(sourceSampler, center / size) * 0.50h;
        before += (beforeFace.sample(sourceSampler, (center - spread) / size)
                 + beforeFace.sample(sourceSampler, (center + spread) / size)) * 0.25h;
        color += before * half(1.0 - entered);
    }
    if (entered > 0.0) {
        float2 end = size - 0.01;
        half4 after = afterFace.sample(clamp(center, float2(0.0), end)) * 0.50h;
        after += (afterFace.sample(clamp(center - spread, float2(0.0), end))
                + afterFace.sample(clamp(center + spread, float2(0.0), end))) * 0.25h;
        color += after * half(entered);
    }

    float crestDistance = (distance - band * 0.16) / (band * 0.22);
    float wakeDistance = (distance + band * 0.44) / (band * 0.70);
    float crest = exp(-crestDistance * crestDistance);
    float wake = exp(-wakeDistance * wakeDistance);
    float rim = exp(-(size.x - position.x) / (band * 0.48)) * smoothstep(0.51, 0.66, phase);
    half reflection = half((0.19 * crest + 0.11 * wake + 0.18 * rim) * fadeIn * fadeOut);
    return color * (1.0h - reflection) + half4(green.rgb, 1.0h) * reflection;
}
