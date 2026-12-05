// 数据与存储中的 iCloud 同意、运行状态和本机笔记冲突处理。

import Foundation
import SwiftUI

/// 开关读取已提交的账本状态。确认过程不提前选中，也不由设置窗口直接发起推拉。
struct ICloudSyncSettingsSection: View {
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showEnable = false
    @State private var allowEmpty = false
    @State private var showHistory = false
    @State private var actionFailed = false
    @State private var busy = false
    @State private var review: ICloudNoteReview?

    private var runtime: ICloudSyncRuntime { dependencies.iCloudSync }
    private var status: ICloudSyncStatus { runtime.status }
    private var changing: Bool { busy || runtime.isChangingConsent }
    private var syncing: Bool { status.phase == .syncing || status.phase == .checking }

    var body: some View {
        Section("settings.icloud.section.title") {
            Toggle("settings.icloud.sync.toggle", isOn: .init(get: { status.enabled }, set: setSync))
                .disabled(changing || (!status.enabled && !runtime.canConfigure))
            Toggle("settings.icloud.history.toggle", isOn: .init(
                get: { status.enabled && status.historyEnabled }, set: setHistory
            ))
            .disabled(changing || !status.enabled || (!status.historyEnabled && (!runtime.canConfigure || status.phase == .accountChanged)))
            LabeledContent("settings.icloud.status.label") {
                HStack(spacing: 8) {
                    if syncing { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    Text(statusLabel)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: syncing)
            }
            if status.enabled || status.lastSuccess != nil {
                LabeledContent("settings.icloud.lastSuccess.label") {
                    if let last = status.lastSuccess, let date = ISO8601DateFormatter.shared.date(from: last) {
                        Text(date.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
                    } else {
                        Text("settings.icloud.lastSuccess.never")
                    }
                }
                LabeledContent("settings.icloud.pending.label") { Text(status.pendingCount, format: .number.locale(locale)) }
            }
            if status.conflictCount > 0 {
                LabeledContent("settings.icloud.conflicts.label") { Text(status.conflictCount, format: .number.locale(locale)) }
            }
            if status.enabled || status.conflictCount > 0 {
                HStack {
                    Spacer(minLength: 0)
                    if status.conflictCount > 0 {
                        Button("settings.icloud.conflicts.review") { run { try await openConflict() } }
                    }
                    if status.phase == .accountChanged {
                        Button("settings.icloud.account.review") { prepareEnable() }
                    } else if status.enabled, ![.requiresPro, .unavailable, .signedOut].contains(status.phase) {
                        Button("action.retry") { Task { try? await runtime.retry() } }
                            .disabled(syncing)
                    }
                }
                .disabled(changing)
            }
        }
        .confirmationDialog("settings.icloud.sync.confirmTitle", isPresented: $showEnable) {
            Button("settings.icloud.sync.useExisting") { run { try await runtime.enable(startingData: .current) } }
            if allowEmpty {
                Button("settings.icloud.sync.useSaved") { run { try await runtime.enable(startingData: .savedOrEmpty) } }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(allowEmpty ? "settings.icloud.account.confirmMessage" : "settings.icloud.sync.confirmMessage")
        }
        .confirmationDialog("settings.icloud.history.confirmTitle", isPresented: $showHistory) {
            Button("settings.icloud.history.toggle") { run { try await runtime.setHistoryEnabled(true) } }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.icloud.history.confirmMessage")
        }
        .alert("settings.icloud.action.failed", isPresented: $actionFailed) {
            Button("common.close", role: .cancel) {}
        }
        .sheet(item: $review) { item in
            ICloudNoteConflictSheet(item: item, runtime: runtime)
                .appLocaleEnvironment()
        }
        .onChange(of: runtime.accountRevision) {
            // 关闭含旧身份的确认或正文。同步过程中短暂切换状态无需清空审阅草稿。
            showEnable = false
            showHistory = false
            review = nil
        }
    }

    private var statusLabel: LocalizedStringKey {
        switch status.phase {
        case .unavailable: "settings.icloud.status.unavailable"
        case .signedOut: "settings.icloud.status.signedOut"
        case .disabled: "settings.icloud.status.disabled"
        case .requiresPro: "settings.icloud.status.requiresPro"
        case .checking: "settings.icloud.status.checking"
        case .accountUnavailable: "settings.icloud.status.accountUnavailable"
        case .accountChanged: "settings.icloud.status.accountChanged"
        case .idle: "settings.icloud.status.idle"
        case .syncing: "settings.icloud.status.syncing"
        case .offline: "settings.icloud.status.offline"
        case .quota: "settings.icloud.status.quota"
        case .failed: "settings.icloud.status.failed"
        }
    }

    private func setSync(_ enabled: Bool) {
        if enabled { prepareEnable() }
        else { run { try await runtime.disable() } }
    }

    private func setHistory(_ enabled: Bool) {
        if enabled { showHistory = true }
        else { run { try await runtime.setHistoryEnabled(false) } }
    }

    private func prepareEnable() {
        run {
            allowEmpty = try await runtime.hasLocalScope()
            showEnable = true
        }
    }

    private func openConflict() async throws {
        let revision = runtime.accountRevision
        guard let conflict = try await runtime.noteConflicts().first else { return }
        let repo = try await dependencies.repoRepository.findById(conflict.repoID)
        guard revision == runtime.accountRevision else { return }
        review = ICloudNoteReview(conflict: conflict, repoLabel: repo?.fullName ?? "#\(conflict.repoID)")
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch is CancellationError { }
            catch { actionFailed = true }
        }
    }
}

private struct ICloudNoteReview: Identifiable, Equatable {
    var id: Int64 { conflict.repoID }
    let conflict: ICloudSyncNoteConflict
    let repoLabel: String
}

/// 单个仓库的两版原文可复制和比较。只有确认按钮才提交本机选择，关闭 Sheet 保留冲突。
private struct ICloudNoteConflictSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var item: ICloudNoteReview
    @State private var mergeText: String?
    @State private var isSaving = false
    @State private var errorMessage: LocalizedStringKey?
    let runtime: ICloudSyncRuntime

    init(item: ICloudNoteReview, runtime: ICloudSyncRuntime) {
        _item = State(initialValue: item)
        self.runtime = runtime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("settings.icloud.conflicts.title").font(.headline)
                    Text(verbatim: item.repoLabel).foregroundStyle(.secondary)
                }
                Spacer()
                SheetCloseButton { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    version("settings.icloud.conflicts.local", item.conflict.local)
                    version("settings.icloud.conflicts.remote", item.conflict.remote)
                    if let mergeText {
                        TextField("settings.icloud.conflicts.merge", text: Binding(
                            get: { self.mergeText ?? mergeText }, set: { self.mergeText = $0 }
                        ), axis: .vertical)
                        .lineLimit(5...9)
                        .starcatMarkdownBodyFont(baseline: .compact)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 180, maxHeight: 340)
            if let errorMessage { Text(errorMessage).foregroundStyle(.secondary) }
            ViewThatFits(in: .horizontal) {
                HStack { decisionButtons }
                // 长译文或较大字号可改用竖排，保持每个正文选择可用。
                VStack(alignment: .trailing) { decisionButtons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .disabled(isSaving)
        }
        .padding(20)
        .frame(width: 580)
        .interactiveDismissDisabled(isSaving)
    }

    @ViewBuilder
    private var decisionButtons: some View {
        if isSaving { ProgressView().controlSize(.small) }
        Button("app.update.later") { dismiss() }
        if let mergeText {
            Button("action.save") { resolve(.merged(mergeText)) }
        } else {
            Button("settings.icloud.conflicts.keepLocal") { resolve(.local) }
            Button("settings.icloud.conflicts.keepRemote") { resolve(.remote) }
            Button("settings.icloud.conflicts.merge") { mergeText = Self.note(item.conflict.local).body ?? "" }
        }
    }

    private func version(_ title: LocalizedStringKey, _ mutation: ICloudSyncMutation) -> some View {
        let content = Self.note(mutation)
        return GroupBox {
            Group {
                if let body = content.body, !body.isEmpty { Text(verbatim: body).textSelection(.enabled) }
                else { Text("settings.icloud.conflicts.empty").foregroundStyle(.secondary) }
            }
            .starcatMarkdownBodyFont(baseline: .compact)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                if let date = content.editedAt.flatMap(ISO8601DateFormatter.shared.date(from:)) {
                    Text(date.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private static func note(_ mutation: ICloudSyncMutation) -> (body: String?, editedAt: String?) {
        if case .note(_, let body, _, let date) = mutation.payload { return (body, date) }
        return (nil, nil)
    }

    private func resolve(_ choice: ICloudSyncNoteConflict.Choice) {
        isSaving = true
        errorMessage = nil
        Task {
            defer { isSaving = false }
            do {
                try await runtime.resolveNote(item.conflict, choice: choice)
                dismiss()
            } catch ICloudSyncEngine.SyncError.conflictChanged {
                if let current = try? await runtime.noteConflicts().first(where: { $0.repoID == item.id }) {
                    item = .init(conflict: current, repoLabel: item.repoLabel)
                    mergeText = nil
                    errorMessage = "settings.icloud.conflicts.changed"
                } else {
                    dismiss()
                }
            } catch is CancellationError {
                dismiss()
            } catch {
                errorMessage = "settings.icloud.action.failed"
            }
        }
    }
}
