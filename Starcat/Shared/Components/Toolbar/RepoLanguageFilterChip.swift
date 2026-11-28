//
//  RepoLanguageFilterChip.swift
//  Starcat
//
//  语言多选胶囊沿用许可证的标签表面，语言图标由调用方提供以复用现有图标缓存。
//

import SwiftUI

/// 共用全局筛选的胶囊视觉，选中状态与点击行为由所属筛选组提供。
struct RepoLanguageFilterChip<Icon: View>: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    /// 默认保留语言筛选的强调色；时间线可传入事件语义色，共用同一套胶囊外观。
    var color: Color = .accentColor
    var helpText: String? = nil
    var trailingCount: Int? = nil
    @ViewBuilder let icon: Icon
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Group {
                    if isSelected && differentiateWithoutColor {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .medium))
                    } else {
                        icon
                    }
                }
                .frame(width: 14, height: 14)
                Text(verbatim: title)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let trailingCount {
                    Text(trailingCount, format: .number)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            // 与许可证共用选中底色、描边和内边距，避免两组胶囊出现不同的视觉密度。
            .modifier(TagChipSurface(color: color, isSelected: isSelected))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isSelected)
            .contentShape(RoundedRectangle(cornerRadius: TagChipSurface.cornerRadius))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(Text(verbatim: helpText ?? title))
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(trailingCount.map { Text($0, format: .number) } ?? Text(verbatim: ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .pressableHover(scale: 1)
    }
}
