//
//  BatchAITagReviewRow.swift
//  Starcat
//
//  AI 标签整理窗口中的单仓库审核行。
//
//  关键约束：
//  - 生成、选择和应用必须在同一窗口完成，不能把用户导向仓库详情页；
//  - 普通建议直接展示标签与操作；只有失败诊断仍通过标题行折叠查看；
//  - 同一行只负责展示会话内建议，用户确认后才触发标签与 repo_tags 落库。
//

import SwiftUI
import ThinkingOrbsKit

struct BatchAITagReviewRow: View {
    let job: BatchAIJob
    let rowIndex: Int
    let isExpanded: Bool
    let isRepositorySelected: Bool
    /// 当前 Tab 是否启用批量动作勾选（失败/已忽略）。启用时勾选列切换为批量动作语义，
    /// 待确认的仓库级勾选（应用选中项）不再显示，避免两种选择状态混在同一列。
    let showsBulkActionCheckbox: Bool
    let isBulkActionSelected: Bool
    let onToggleExpansion: () -> Void
    let onToggleRepositorySelection: () -> Void
    let onToggleBulkActionSelection: () -> Void
    let onToggleTag: (String) -> Void
    let onSelectAll: () -> Void
    let onClearSelection: () -> Void
    let onApply: () -> Void
    let onIgnore: () -> Void
    let onRetryGeneration: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var isHovered = false

    /// 复选框 16 + 间距 8 + Logo 26 + 间距 10，确保建议与操作始终从状态文案列开始。
    private let contentColumnLeadingInset: CGFloat = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                repositorySelectionButton
                    .frame(width: 16, height: 22)
                summaryButton
                if job.status == .failed {
                    Button("batchAI.panel.retry", action: onRetryGeneration)
                        .controlSize(.small)
                }
            }
            if !job.suggestedTags.isEmpty {
                suggestionReviewContent
                    .padding(.leading, contentColumnLeadingInset)
            }
            if isExpanded {
                expandedFailureContent
                    .padding(.leading, contentColumnLeadingInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AIOrganizationLayout.reviewRowHorizontalPadding)
        .padding(.vertical, 8)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: reduceMotion ? 0 : 0.14)) {
                isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private var repositorySelectionButton: some View {
        if showsBulkActionCheckbox {
            // 失败/已忽略 Tab 的勾选直接进入对应批量动作（批量重试/取消忽略）。
            Button {
                onToggleBulkActionSelection()
            } label: {
                Image(systemName: isBulkActionSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isBulkActionSelected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(isBulkActionSelected
                ? "githubStarLists.aiGrouping.selection.clearRepo"
                : "githubStarLists.aiGrouping.selection.acceptRepo")
        } else if canSelectRepository {
            Button(
                isRepositorySelected
                    ? "githubStarLists.aiGrouping.selection.clearRepo"
                    : "githubStarLists.aiGrouping.selection.acceptRepo",
                systemImage: isRepositorySelected ? "checkmark.square.fill" : "square",
                action: onToggleRepositorySelection
            )
            .labelStyle(.iconOnly)
            .foregroundStyle(isRepositorySelected ? Color.accentColor : .secondary)
            .buttonStyle(.plain)
            .focusEffectDisabled()
        } else {
            Color.clear
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var summaryButton: some View {
        if canExpand {
            Button(action: onToggleExpansion) {
                summaryContent
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(job.repoFullName)
        } else {
            summaryContent
                .help(job.repoFullName)
        }
    }

    private var summaryContent: some View {
        HStack(alignment: .top, spacing: 10) {
            RemoteAvatar(
                urlString: resolvedAvatarURL,
                size: 26,
                fallbackSymbol: "shippingbox.circle.fill"
            )
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: job.repoFullName)
                        .font(interfaceScale.font(.rowTitle))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    statusIcon
                        .frame(width: 16, height: 16)
                        .layoutPriority(1)
                }
                if let displayDescription {
                    Text(verbatim: displayDescription)
                        .font(interfaceScale.font(.body))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(displayDescription)
                }
                if let detailText {
                    Text(verbatim: detailText)
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(detailColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(detailText)
                }
            }
            Spacer(minLength: 6)
            if canExpand {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(interfaceScale.font(.captionSmall).bold())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                    .padding(.top, 2)
            }
        }
    }

    /// 优先复用同步得到的头像地址；缺失时沿用所有仓库列表共用的 GitHub owner fallback。
    private var resolvedAvatarURL: String {
        if let ownerAvatarURL = job.ownerAvatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ownerAvatarURL.isEmpty {
            return ownerAvatarURL
        }
        let owner = job.repoFullName.split(separator: "/", maxSplits: 1).first.map(String.init)
            ?? job.repoFullName
        return RepoAvatarURL.from(owner: owner)
    }

    /// 空白描述不占位；有效描述始终只渲染一行，避免长文本撑高或撑宽窗口。
    private var displayDescription: String? {
        guard let description = job.repoDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
              !description.isEmpty
        else { return nil }
        return description
    }

    /// 斑马纹使用项目既有 4.5% primary；hover 以 accent 覆盖，明暗主题下都保持可辨识。
    private var rowBackground: Color {
        if isHovered {
            return Color.accentColor.opacity(0.10)
        }
        return rowIndex.isMultiple(of: 2) ? .clear : Color.primary.opacity(0.045)
    }

    private var suggestionReviewContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            tagChips
            reviewActions
        }
    }

    /// 与 GitHub Lists 推荐分组保持同一套紧凑芯片视觉，并补充标签来源供用户判断是否会新建。
    private var tagChips: some View {
        BatchAITagFlowLayout(spacing: 8) {
            ForEach(job.suggestedTags) { suggestion in
                tagChip(suggestion)
            }
        }
    }

    @ViewBuilder
    private func tagChip(_ suggestion: AITagSuggestion) -> some View {
        // 成功 Tab 合并了 `.applied`（人工确认后）与 `.notRequired`（自动应用完成）：
        // 两者都不应再显示勾选圆圈；待确认 / 失败重试仍走可选芯片。
        if usesAppliedTagChipStyle {
            appliedTagChip(suggestion)
        } else {
            selectableTagChip(suggestion)
        }
    }

    /// 与 `BatchAIQueuePresentationStore.primaryState` 的 completed 口径对齐。
    private var usesAppliedTagChipStyle: Bool {
        switch job.tagReviewState {
        case .applied, .notRequired:
            true
        case .pending, .applying, .failed, .ignored:
            false
        }
    }

    /// 已应用芯片：无选择控件，柔和绿底适配明暗主题（对齐同模块 statusPill 的 green.opacity）。
    private func appliedTagChip(_ suggestion: AITagSuggestion) -> some View {
        let fill = Color.green.opacity(colorScheme == .dark ? 0.22 : 0.14)
        let stroke = Color.green.opacity(colorScheme == .dark ? 0.45 : 0.35)

        return HStack(spacing: 5) {
            Text(verbatim: suggestion.name)
                .lineLimit(1)
                .foregroundStyle(.primary)
            Text(
                suggestion.confidence,
                format: .percent.precision(.fractionLength(0)).locale(locale)
            )
            .foregroundStyle(.secondary)
            .monospacedDigit()
            Text(engineTitleKey(for: suggestion))
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
            if let availabilityKey = availabilityTitleKey(for: suggestion) {
                Text(availabilityKey)
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
            }
        }
        .font(interfaceScale.font(.captionStrong))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(fill, in: Capsule())
        .overlay(Capsule().stroke(stroke, lineWidth: 1))
        .help(suggestion.name)
    }

    /// 待确认 / 失败重试：保留圆圈勾选与 accent 选中态。
    private func selectableTagChip(_ suggestion: AITagSuggestion) -> some View {
        let isSelected = job.selectedSuggestedTagIDs.contains(suggestion.id)
        let shape = RoundedRectangle(cornerRadius: 6)
        let fill = isSelected
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.18)
            : Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05)
        let stroke = isSelected
            ? Color.accentColor.opacity(colorScheme == .dark ? 0.70 : 0.45)
            : Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12)

        return Button {
            onToggleTag(suggestion.id)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                Text(verbatim: suggestion.name)
                    .lineLimit(1)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Text(
                    suggestion.confidence,
                    format: .percent.precision(.fractionLength(0)).locale(locale)
                )
                .foregroundStyle(.secondary)
                .monospacedDigit()
                Text(engineTitleKey(for: suggestion))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                if let availabilityKey = availabilityTitleKey(for: suggestion) {
                    Text(availabilityKey)
                        .font(interfaceScale.font(.captionSmall))
                        .foregroundStyle(.secondary)
                }
            }
            .font(interfaceScale.font(.captionStrong))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(fill, in: shape)
            .overlay(shape.stroke(stroke, lineWidth: isSelected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(!canEditSelection)
        .help(suggestion.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// 来源与“已有 / 需新建”是两个正交维度；旧草稿缺字段时必须明确显示未知，不能猜成 LLM。
    private func engineTitleKey(for suggestion: AITagSuggestion) -> LocalizedStringKey {
        switch suggestion.engine {
        case .some(.jev):
            return "batchAI.panel.review.modelOrigin.jev"
        case .some(.laya):
            return "batchAI.panel.review.modelOrigin.laya"
        case .some(.llm):
            return "batchAI.panel.review.modelOrigin.llm"
        case .some(.local):
            return "search.footer.source.local"
        case .none:
            return "batchAI.panel.review.modelOrigin.unknown"
        }
    }

    /// 来源读取失败时不显示标识，避免把未知状态误报为“需新建”。
    private func availabilityTitleKey(for suggestion: AITagSuggestion) -> LocalizedStringKey? {
        guard let availability = job.suggestedTagAvailability[suggestion.id] else { return nil }
        switch availability {
        case .existing:
            return "batchAI.panel.review.tagOrigin.existing"
        case .missing:
            return "batchAI.panel.review.tagOrigin.missing"
        case .created:
            return "batchAI.panel.review.tagOrigin.created"
        }
    }

    @ViewBuilder
    private var reviewActions: some View {
        switch job.tagReviewState {
        case .pending:
            HStack(spacing: 8) {
                Button("batchAI.panel.review.selectAll", action: onSelectAll)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.count == job.suggestedTags.count)
                Button("batchAI.panel.review.clear", action: onClearSelection)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.isEmpty)
                Spacer()
                Button("batchAI.panel.review.ignore", action: onIgnore)
                    .controlSize(.small)
                Button("action.apply", action: onApply)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.isEmpty)
            }
        case .failed:
            HStack(spacing: 8) {
                Button("batchAI.panel.review.selectAll", action: onSelectAll)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.count == job.suggestedTags.count)
                Button("batchAI.panel.review.clear", action: onClearSelection)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.isEmpty)
                Spacer()
                Button("batchAI.panel.review.ignore", action: onIgnore)
                    .controlSize(.small)
                Button("action.retry", action: onApply)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(job.selectedSuggestedTagIDs.isEmpty)
            }
        case .applying:
            Label("batchAI.panel.review.applying", systemImage: "arrow.down.circle")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
        case .applied:
            Label("batchAI.panel.review.applied", systemImage: "checkmark.circle.fill")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.green)
        case .ignored:
            Label("batchAI.panel.review.ignored", systemImage: "minus.circle")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
        case .notRequired:
            EmptyView()
        }
    }

    private func diagnosticContent(_ diagnostic: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: diagnostic)
                .font(interfaceScale.font(.caption).monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            CopyFeedbackButton(
                providesContent: { copyableFailureReport },
                tooltip: "batchAI.panel.row.copyDetails"
            ) { didCopy in
                Label(
                    didCopy ? "batchAI.panel.row.copiedDetails" : "batchAI.panel.row.copyDetails",
                    systemImage: didCopy ? "checkmark.circle.fill" : "doc.on.doc"
                )
                .font(interfaceScale.font(.caption))
                .foregroundStyle(didCopy ? Color.green : .secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var expandedFailureContent: some View {
        if let diagnostic = job.errorDiagnostic {
            diagnosticContent(diagnostic)
        } else if case .failed(let failure) = job.tagReviewState {
            Text(verbatim: failure.localizedMessage)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if job.tagReviewState == .applying {
            ProgressView()
                .controlSize(.small)
        } else if job.tagReviewState == .ignored {
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(.secondary)
        } else if case .failed = job.tagReviewState {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        } else {
            switch job.status {
            case .queued:
                Image(systemName: "circle")
                    .foregroundStyle(.secondary)
            case .processing:
                // AI 生成中（5 并行）用小号思考球替换系统小菊花；
                // displaySize 把 .px20 几何缩到 16pt，塞进外层 16×16 的状态图标框。
                ThinkingOrb(
                    state: .working,
                    size: .px20,
                    theme: .auto,
                    paused: reduceMotion,
                    displaySize: 16
                )
                .accessibilityHidden(true)
            case .completed:
                Image(systemName: completedStatusSymbol)
                    .foregroundStyle(completedStatusColor)
            case .ignored:
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
            }
        }
    }

    private var detailText: String? {
        switch job.status {
        case .queued:
            nil
        case .processing:
            String.l10n("batchAI.panel.row.processing")
        case .completed:
            completedDetailText
        case .ignored:
            ignoredDetailText
        case .failed:
            job.failure?.localizedMessage ?? String.l10n("batchAI.panel.row.failedUnknown")
        }
    }

    private var completedDetailText: String {
        switch job.tagReviewState {
        case .pending:
            // 待确认原因有两类：新增标签（用户关掉自动创建导致）或低于阈值。
            // 优先提示新增——它是更根本的原因（关掉自动创建后，新增标签无论置信度高低都需确认），
            // 且芯片已展示置信度百分比，无需在提示里重复「低于阈值」。
            let hasNewTag = job.suggestedTags.contains { suggestion in
                job.suggestedTagAvailability[suggestion.id] == .missing
            }
            if hasNewTag {
                return String.l10n("batchAI.panel.review.pendingNewTag")
            }
            if !job.belowThresholdTags.isEmpty {
                return String.l10n("githubStarLists.aiGrouping.status.suggested")
            }
            return String(
                format: String.l10n("batchAI.panel.review.pendingFormat"),
                locale: locale,
                job.suggestedTags.count
            )
        case .applying:
            return String.l10n("batchAI.panel.review.applying")
        case .failed(let failure):
            return failure.localizedMessage
        case .applied:
            return appliedTagsText
        case .ignored:
            return ignoredDetailText
        case .notRequired:
            if !job.appliedTagNames.isEmpty { return appliedTagsText }
            return job.didGenerateSummary
                ? String.l10n("batchAI.panel.row.summaryOnly")
                : String.l10n("batchAI.panel.finished")
        }
    }

    private var appliedTagsText: String {
        let names = job.appliedTagNames.prefix(5).joined(separator: ", ")
        return String(format: String.l10n("batchAI.panel.row.appliedTagsFormat"), names)
    }

    /// “已忽略”必须说明是体系覆盖边界、自动策略还是用户操作；旧草稿没有原因时保留通用兜底。
    private var ignoredDetailText: String {
        switch job.ignoreReason {
        case .some(.taxonomyUncovered):
            return String.l10n("batchAI.panel.ignoreReason.taxonomyUncovered")
        case .some(.vocabularyMiss):
            return String.l10n("batchAI.panel.ignoreReason.vocabularyMiss")
        case .some(.belowConfidenceThreshold):
            let tags = job.belowThresholdTags.prefix(3).map { suggestion in
                "\(suggestion.name)(\(Int((suggestion.confidence * 100).rounded()))%)"
            }.joined(separator: ", ")
            return String(
                format: String.l10n("batchAI.panel.row.ignoredFormat"),
                locale: locale,
                tags
            )
        case .some(.emptyTagLibrary):
            return String.l10n("batchAI.panel.ignoreReason.emptyTagLibrary")
        case .some(.userSkipped):
            return String.l10n("batchAI.panel.ignoreReason.userSkipped")
        case .none:
            return String.l10n("batchAI.panel.review.ignored")
        }
    }

    private var canEditSelection: Bool {
        switch job.tagReviewState {
        case .pending, .failed:
            true
        case .notRequired, .applying, .applied, .ignored:
            false
        }
    }

    /// 仓库复选框只决定底栏批量应用范围；行内标签选择仍由各自芯片维护。
    private var canSelectRepository: Bool {
        canEditSelection && !job.selectedSuggestedTagIDs.isEmpty
    }

    private var canExpand: Bool {
        if job.errorDiagnostic != nil { return true }
        if case .failed = job.tagReviewState { return true }
        return false
    }

    private var detailColor: Color {
        if job.status == .failed { return .red }
        if case .failed = job.tagReviewState { return .red }
        if job.tagReviewState == .pending { return .accentColor }
        return .secondary
    }

    private var completedStatusSymbol: String {
        switch job.tagReviewState {
        case .pending:
            "sparkles"
        case .applying:
            "arrow.down.circle"
        case .failed:
            "exclamationmark.triangle.fill"
        case .notRequired, .applied, .ignored:
            "checkmark.circle.fill"
        }
    }

    private var completedStatusColor: Color {
        switch job.tagReviewState {
        case .pending:
            .accentColor
        case .failed:
            .red
        case .notRequired, .applying, .applied, .ignored:
            .green
        }
    }

    private var copyableFailureReport: String {
        BatchAIQueueService.copyableFailureReport(
            repoFullName: job.repoFullName,
            message: job.failure?.localizedMessage,
            diagnostic: job.copyDiagnostic ?? job.errorDiagnostic
        )
    }
}
