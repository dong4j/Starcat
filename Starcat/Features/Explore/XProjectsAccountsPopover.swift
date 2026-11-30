//
// X 项目中栏的账号入口。添加、重试和移除使用窗口与公共工具共用的 Store。
//

import SwiftUI

struct XProjectsAccountsPopover: View {
    let store: XProjectsStore
    let selectedAuthors: Set<String>
    let toggleAuthor: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @FocusState private var inputFocused: Bool
    @State private var input = ""
    @State private var inputError: XProjectsFollowingError?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("xProjects.following.title")
                .font(interfaceScale.font(.panelTitle, weight: .semibold))
            personalAccounts
            Divider()
            HStack {
                if store.followingSource(for: .latest) == .publicProfile {
                    Text("xProjects.following.publicProfile")
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                } else if let authorization = store.authorization {
                    Text(authorization.status.labelKey)
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("settings.services.xPlatform.manage") {
                    dismiss()
                    AppDelegate.openSettingsWindow(target: ServicesSettingsTab.xPlatformTarget)
                }
                .fixedSize()
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: store.authorization?.status)
        }
        .font(interfaceScale.font(.body))
        .padding(12)
        .frame(width: 320 * interfaceScale.multiplier, alignment: .leading)
        .onAppear { inputFocused = true }
    }

    private var personalAccounts: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("xProjects.following.input", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .focused($inputFocused)
                    .onSubmit(add)
                    .onChange(of: input) { inputError = nil }
                Button("xProjects.following.add", action: add)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(store.followingBusy)

            if let inputError {
                XProjectsFollowingMessage(error: inputError)
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
            }
            Text("xProjects.following.local").font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
            if !store.followingHandles.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(store.followingHandles, id: \.self, content: accountRow)
                    }
                }
                .frame(maxHeight: 224 * interfaceScale.multiplier)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func accountRow(_ handle: String) -> some View {
        let account = store.summary?.accounts.first { $0.handle.lowercased() == handle }
        let failure = store.followingFailures[handle]
        let timeline = store.summary?.timelines[handle]
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                if let account {
                    let isSelected = selectedAuthors.contains(account.id)
                    Button {
                        toggleAuthor(account.id)
                    } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: "@\(account.handle)")
                            if isSelected { Image(systemName: "checkmark") }
                        }
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(Text("xProjects.filter.account"))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                } else {
                    Text(verbatim: "@\(handle)")
                }
                if let failure {
                    XProjectsFollowingMessage(error: failure)
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                } else if let timeline {
                    if !timeline.lastBatchHadProjects {
                        accountNote("xProjects.following.batchEmpty")
                    }
                    if store.canReadOlderFollowing, timeline.didReadFirstPage, timeline.historyCursor == nil {
                        accountNote("xProjects.following.historyEnd")
                    }
                } else if account == nil, !store.followingFetching.contains(handle) {
                    accountNote("xProjects.following.pending")
                }
            }
            Spacer()
            // Store 中的 handle 已规范化，账号暂时不可读取时仍可以打开它的主页。
            if let profile = URL(string: "https://x.com/\(handle)") {
                Link(destination: profile) {
                    Label("xProjects.following.openInX", systemImage: "arrow.up.right.square")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(Text("xProjects.following.openInX"))
            }
            if store.canReadOlderFollowing, timeline?.historyCursor != nil {
                Button("xProjects.following.readOlder", systemImage: "clock.arrow.circlepath") {
                    Task { await run(.older, value: handle) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(Text("xProjects.following.readOlder"))
                .disabled(store.followingBusy)
            }
            SyncIconButton(isRefreshing: store.followingFetching.contains(handle),
                           disabled: store.followingBusy || !store.canReadFollowing,
                           tooltip: String.l10n("explore.refresh.tooltip")) {
                Task { await run(.refresh, value: handle) }
            }
            Button("common.remove", systemImage: "minus.circle") {
                Task { await run(.remove, value: handle) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(Text("common.remove"))
            .disabled(store.followingBusy)
        }
        .padding(.vertical, 4)
    }

    private func accountNote(_ key: LocalizedStringKey) -> some View {
        Text(key).font(interfaceScale.font(.caption)).foregroundStyle(.secondary)
    }

    private func add() {
        guard !store.followingBusy, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let value = input
        Task {
            if await run(.add, value: value) {
                input = ""
                inputFocused = true
            }
        }
    }

    @discardableResult
    private func run(_ action: XProjectsFollowingAction, value: String) async -> Bool {
        inputError = nil
        do {
            try await store.changeFollowing(action, input: value)
            return true
        } catch is CancellationError {
            return false
        } catch {
            inputError = (error as? XProjectsFollowingError) ?? .unavailable
            return false
        }
    }

}

/// Status is shared with the main X list, including the upstream rate-limit reset when available.
struct XProjectsFollowingMessage: View {
    let error: XProjectsFollowingError
    @Environment(\.locale) private var locale

    var body: some View {
        if let date = error.retryAt {
            Text(String(format: String.l10n("xProjects.following.retryAtFormat"),
                        date.formatted(.dateTime.month().day().hour().minute().locale(locale))))
        } else {
            Text(labelKey)
        }
    }

    private var labelKey: LocalizedStringKey {
        switch error {
        case .invalidHandle: "xProjects.following.invalid"
        case .duplicate: "xProjects.following.duplicate"
        case .notFound: "xProjects.following.notFound"
        case .protected: "xProjects.following.protected"
        case .rateLimited: "xProjects.following.rateLimited"
        case .quota: "xProjects.following.quota"
        case .authorizationRequired: "settings.services.xPlatform.needsReauthorization"
        case .paused: "settings.services.xPlatform.paused"
        case .noOlderPosts: "xProjects.following.historyEnd"
        default: "xProjects.following.unavailable"
        }
    }
}
