//
// X 项目中栏的账号入口。添加、重试和移除使用窗口与公共工具共用的 Store。
//

import SwiftUI

struct XProjectsAccountsPopover: View {
    let store: XProjectsStore
    let selectedAuthor: String?
    let select: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @FocusState private var inputFocused: Bool
    @State private var input = ""
    @State private var inputError: XProjectsFollowingError?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("xProjects.following.manageTitle")
                .font(interfaceScale.font(.panelTitle, weight: .semibold))
            Picker("xProjects.following.source", selection: Binding(get: { store.mode }, set: { store.changeMode($0) })) {
                Text("xProjects.following.personal").tag(XProjectsMode.following)
                Text("xProjects.following.discovery").tag(XProjectsMode.discovery)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(store.followingBusy)

            ZStack(alignment: .topLeading) {
                if store.mode == .following {
                    personalAccounts.transition(.opacity)
                } else {
                    serviceDirectory.transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: store.mode)
        }
        .font(interfaceScale.font(.body))
        .padding(12)
        .frame(width: 320 * interfaceScale.multiplier, alignment: .leading)
        .onAppear { inputFocused = store.mode == .following }
        .onChange(of: store.mode) {
            inputError = nil
            inputFocused = store.mode == .following
        }
    }

    private var serviceDirectory: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("xProjects.following.discoveryHint")
                .foregroundStyle(.secondary)
            Button("settings.navigation.item.customServices") {
                dismiss()
                AppDelegate.openSettingsWindow(target: "services")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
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
                if store.followingFetching.contains(where: { !store.followingHandles.contains($0) }) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("xProjects.following.add"))
                }
            }
            .disabled(store.followingBusy)

            if let inputError {
                Label(errorLabel(inputError), systemImage: "exclamationmark.circle")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
            }
            Text("xProjects.following.personalHint")
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
            if !store.followingHandles.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(store.followingHandles, id: \.self, content: accountRow)
                    }
                }
                .frame(maxHeight: 224 * interfaceScale.multiplier)
                .fixedSize(horizontal: false, vertical: true)
                Text("xProjects.following.local")
                    .font(interfaceScale.font(.caption))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func accountRow(_ handle: String) -> some View {
        let account = store.summary?.accounts.first { $0.handle.lowercased() == handle }
        let failure = store.followingFailures[handle]
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                if let account {
                    Button {
                        select(selectedAuthor == account.id ? nil : account.id)
                    } label: {
                        HStack(spacing: 5) {
                            Text(verbatim: "@\(account.handle)")
                            if selectedAuthor == account.id { Image(systemName: "checkmark") }
                        }
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help(Text("xProjects.filter.account"))
                } else {
                    Text(verbatim: "@\(handle)")
                }
                if let failure {
                    Text(errorLabel(failure))
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
                } else if account == nil, !store.followingFetching.contains(handle) {
                    Text("xProjects.following.pending")
                        .font(interfaceScale.font(.caption))
                        .foregroundStyle(.secondary)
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
            SyncIconButton(isRefreshing: store.followingFetching.contains(handle), disabled: store.followingBusy,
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

    private func errorLabel(_ error: XProjectsFollowingError) -> LocalizedStringKey {
        switch error {
        case .invalidHandle: "xProjects.following.invalid"
        case .duplicate: "xProjects.following.duplicate"
        case .notFound: "xProjects.following.notFound"
        case .protected: "xProjects.following.protected"
        case .rateLimited: "xProjects.following.rateLimited"
        default: "xProjects.following.unavailable"
        }
    }
}
