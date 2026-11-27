//
//  SmartCollectionSheets.swift
//  Starcat
//
//  智能集合匹配数旁的规则摘要。
//

import SwiftUI

// MARK: - 规则摘要视图

struct SmartCollectionRuleSummaryView: View {
    let lines: [String]

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("smartCollections.rule.summaryTitle")
                .font(interfaceScale.font(.rowTitle))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .vertical) {
                summary
                ScrollView { summary }
            }
            .frame(maxHeight: 240 * interfaceScale.multiplier)
        }
        .padding(14)
        .frame(width: 348, alignment: .leading)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(interfaceScale.font(.body))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
