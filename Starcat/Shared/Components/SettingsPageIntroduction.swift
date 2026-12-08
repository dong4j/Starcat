//
//  SettingsPageIntroduction.swift
//  Starcat
//
//  设置页顶部说明卡片：统一页面标题、用途与连接约束的呈现。
//  由原生 grouped Form 提供卡片表面，不嵌套背景或持有任何配置状态。
//

import SwiftUI

/// 设置页共用的说明卡片，长语言按内容自然增高。
struct SettingsPageIntroduction: View {
    let title: LocalizedStringKey
    let tab: SettingsView.SettingsTab
    let description: LocalizedStringKey
    var context: LocalizedStringKey? = nil

    var body: some View {
        Section {
            HStack(spacing: 16) {
                SettingsCategoryIcon(tab: tab, size: 48)

                Divider()
                    .frame(height: 48)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .help(Text(title))
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let context {
                        Text(context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
        }
    }
}
