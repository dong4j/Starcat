---
name: starcat-color-dot-wave
description: 在 Starcat 的 SwiftUI 卡片、弹窗或详情 Hero 复用 ColorDotWave 成功反馈。用于给其他按钮接入彩色点阵、玫瑰红粒子波或同款局部折射。
---

# 接入点阵波

1. 用 `ColorDotWave` 包住实际要覆盖的稳定容器。`cornerRadius` 对齐卡片圆角，贴卡收边时使用默认的 `drawingOutset: 0`。需要把亮边推到文字之外时，在祖先裁剪允许的留白内调整 `drawingOutset`。详情 Hero 的外扩是 12 pt。节奏、密度与配色沿用共享组件。
2. 给实际按钮加 `.colorDotWaveSource()`，波源取按钮边界，键盘触发也从同一处发出。多按钮传不同的 `id`，并让 `sourceID` 指向本次成功的按钮。彩色用 `.spectrum`，玫瑰红用 `.rose`。
3. 让 `trigger` 初始为 `nil`，在现有动作确认成功后赋一个新值，例如 `UUID()`。星标、关注和入库只在状态切到已添加时触发。异步回执写入前核对动作对应的对象与当前展示身份，离场时清空触发值。状态图标、文案及错误反馈继续由现有入口更新。
4. 需要强化经过感时，给标题、头像等局部 SwiftUI 内容加 `.colorDotWaveRefraction()`。`ColorDotWave` 按 `starcatReduceMotion` 关闭点阵和折射，减少动态效果时仍直接显示成功态。点阵覆盖由组件处理，按钮保持原有尺寸和点击范围。

## 双按钮示例

在已有视图中按位置摘用。触发值、波源和配色由同一次成功回执决定。

```swift
private enum WaveSource: String {
    case star
    case library
}

private struct WaveEvent: Equatable {
    let id = UUID()
    let source: WaveSource
}

@State private var wave: WaveEvent?

private var animatedCard: some View {
    ColorDotWave(
        trigger: wave,
        cornerRadius: cardCornerRadius,
        sourceID: wave?.source.rawValue,
        palette: wave?.source == .library ? .rose : .spectrum
    ) { _ in
        cardContent
    }
}
```

给 `cardContent` 内的星形、心形按钮分别加 `.colorDotWaveSource(id: WaveSource.star.rawValue)` 和 `.colorDotWaveSource(id: WaveSource.library.rawValue)`。确认对应动作成功添加后写入 `wave = WaveEvent(source: .star)` 或 `.library` 对应的事件。内容闭包的 `Bool` 表示当前是否在播放，作者卡用它延长「已关注」文案的可见时间。

## 源码参考

从 Starcat 仓库根目录定位以下代码。

- `Starcat/Shared/Components/ColorDotWave.swift` 与同目录的 `ColorDotWave.metal` 定义组件接口、边界、时间线和着色器。
- `Starcat/Features/Search/SearchCenterView.swift` 的 `SearchRemoteRepoDetailView` 演示双波源、圆角卡片和展示会话校验。
- `Starcat/Features/Home/RepoMetadataHeaderView.swift` 的 `headerContent` 演示详情 Hero 的外扩。`Starcat/Shared/Components/RepoDetailScaffold.swift` 提供操作成功信号。
- `Starcat/Features/Home/OwnerCardView.swift` 演示单波源、局部折射和播放期间的文案。

沿用 [UI 动效规范](../../docs/5-规范/UI-动效规范.md)。验证时分别检查两个按钮的波源和颜色、失败或撤销时的反馈、关闭卡片后的迟到回执，以及减少动态效果时的实心图标或成功文案。视觉验收关注圆角收边、近边文字可读性和按钮布局稳定性。
