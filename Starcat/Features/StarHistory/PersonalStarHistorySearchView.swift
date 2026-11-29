// 星标历史的本地搜索浮层。筛选状态与画布进度独立，选择结果才发送定位。
import AppKit
import SwiftUI

/// 同排输入框单独承载搜索结果，键盘光标在结果间移动时保留输入焦点。
struct PersonalStarHistorySearchView: View {
    let snapshot: PersonalStarHistorySnapshot
    let focusRequest: Int?
    let controlHeight: CGFloat
    let onLocate: (PersonalStarHistorySnapshot.Entry) -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @FocusState private var fieldFocused: Bool
    @Namespace private var selection
    @State private var query = ""
    @State private var matches: [PersonalStarHistorySnapshot.Entry] = []
    @State private var highlightedIndex = 0
    @State private var scrollPosition = ScrollPosition(idType: String.self, edge: .top)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("agent.workspace.repositoryPicker.searchPlaceholder", text: $query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onSubmit(submit)
            Text(verbatim: "⌘F")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityHidden(true)
        }
            .font(interfaceScale.font(.body))
            .padding(.horizontal, 8)
            .frame(maxHeight: .infinity)
            .background(Color.primary.opacity(0.05), in: shape)
            .help("agent.workspace.repositoryPicker.searchPlaceholder")
            .overlay(alignment: .topTrailing) {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resultPanel
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(y: controlHeight + 6)
                }
            }
            .allowsHitTesting(focusRequest != nil)
            .accessibilityHidden(focusRequest == nil)
            .onChange(of: query) {
                matches = snapshot.search(query)
                highlightedIndex = 0
                scrollPosition.scrollTo(edge: .top)
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { event in
                guard focusRequest != nil, !isComposing, !matches.isEmpty else { return .ignored }
                let direction = event.key == .upArrow ? -1 : 1
                highlightedIndex = min(max(0, highlightedIndex + direction), matches.count - 1)
                scrollPosition.scrollTo(id: matches[highlightedIndex].id)
                return .handled
            }
            .task(id: focusRequest) {
                // 输入框进树后取焦点。详情盖住搜索期间保留查询，收起详情才恢复焦点。
                await Task.yield()
                guard !Task.isCancelled else { return }
                fieldFocused = focusRequest != nil
            }
    }

    private var resultPanel: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Group {
            if matches.isEmpty {
                Text("list.quickSearch.empty")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                results
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: shape)
        .overlay {
            shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5).allowsHitTesting(false)
        }
        .contentShape(shape)
    }

    private var results: some View {
        let rowHeight = interfaceScale.scaled(32)
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(matches.enumerated()), id: \.element.id) { index, entry in
                    Button {
                        onLocate(entry)
                    } label: {
                        HStack(spacing: 8) {
                            RemoteAvatar(urlString: entry.repo.ownerAvatar, size: 20,
                                         fallbackSymbol: "book.closed", showBorder: false)
                                .accessibilityHidden(true)
                            Text(verbatim: entry.repo.fullName)
                                .font(interfaceScale.font(.body))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .listRowSurface(index: index, isSelected: index == highlightedIndex, selectionNamespace: selection)
                    .accessibilityAddTraits(index == highlightedIndex ? .isSelected : [])
                    .help(entry.repo.fullName)
                }
            }
            .scrollTargetLayout()
        }
        .safeAreaPadding(.trailing, 8)
        .scrollPosition($scrollPosition)
        .frame(height: rowHeight * CGFloat(min(matches.count, 6)))
    }

    /// 输入法候选仍用方向键／回车处理，搜索只接管已上屏的文本。
    private var isComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private func submit() {
        guard !isComposing, matches.indices.contains(highlightedIndex) else { return }
        onLocate(matches[highlightedIndex])
    }
}
