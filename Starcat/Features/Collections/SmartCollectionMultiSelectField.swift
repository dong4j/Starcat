//
//  SmartCollectionMultiSelectField.swift
//  Starcat
//
//  原生按钮与可搜索的多选 Popover，供语言、标签和健康等级复用。
//

import SwiftUI

struct SmartCollectionMultiSelectOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
}

/// 使用复选框让每次勾选即时写入草稿，用户可以在同一次打开时连续选择。
struct SmartCollectionMultiSelectField: View {
    let titleKey: LocalizedStringKey
    @Binding var selectedIDs: [String]
    let options: [SmartCollectionMultiSelectOption]

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @FocusState private var searchFocused: Bool
    @State private var isPresented = false
    @State private var search = ""

    var body: some View {
        Button {
            search = ""
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: displayText)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text(titleKey))
        .accessibilityValue(Text(verbatim: displayText))
        .help(displayText)
        .popover(isPresented: $isPresented) {
            selectionPopover
                .appLocaleEnvironment()
        }
    }

    private var selectionPopover: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? options : options.filter { $0.label.localizedStandardContains(query) }
        return VStack(alignment: .leading, spacing: 8) {
            if !options.isEmpty {
                TextField("smartCollections.editor.compact.findOption", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
            }
            if matches.isEmpty {
                Text(options.isEmpty
                     ? "smartCollections.editor.multiSelect.emptyOptions"
                     : "smartCollections.editor.compact.noResults")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, option in
                            Toggle(isOn: selection(for: option.id)) {
                                Text(verbatim: option.label)
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .listRowSurface(index: index, isSelected: selectedIDs.contains(option.id))
                        }
                    }
                }
                .frame(height: min(CGFloat(matches.count) * 30, 228) * interfaceScale.multiplier)
            }
            if !selectedIDs.isEmpty {
                Divider()
                Button("smartCollections.editor.multiSelect.none") {
                    selectedIDs.removeAll()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(interfaceScale.font(.body))
        .padding(12)
        .frame(width: 284)
        .defaultFocus($searchFocused, true)
    }

    private var displayText: String {
        guard !selectedIDs.isEmpty else {
            return String.l10n("smartCollections.editor.multiSelect.none")
        }
        let labels = Dictionary(uniqueKeysWithValues: options.map { ($0.id, $0.label) })
        return selectedIDs.map { labels[$0] ?? $0 }
            .joined(separator: String.l10n("smartCollections.rule.listSeparator"))
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(
            get: { selectedIDs.contains(id) },
            set: { isOn in
                if isOn, !selectedIDs.contains(id) {
                    selectedIDs.append(id)
                } else if !isOn {
                    selectedIDs.removeAll { $0 == id }
                }
            }
        )
    }
}
