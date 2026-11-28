//
// 原生设置分组引导用户接入自己的 X 应用；授权状态和读帖开关由探索工作区共用。
//

import SwiftUI

struct XProjectsAuthorizationSection: View {
    private static let developerConsole = URL(string: "https://console.x.com")!
    private static let website = URL(string: "https://starcat.ink")!

    let store: XProjectsStore
    let authorization: XProjectsAuthorization
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var clientIDDraft = ""
    @State private var showsSetup = true
    @State private var confirmsDisconnect = false

    var body: some View {
        Section {
            setupGuide
            clientIDField

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    status
                    Spacer(minLength: 8)
                    actions
                }
                VStack(alignment: .leading, spacing: 8) {
                    status
                    actions.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }

            Group {
                if authorization.hasConnection {
                    Toggle("settings.services.xPlatform.enable", isOn: Binding(
                        get: { authorization.readingEnabled },
                        set: { store.setFollowingReadingEnabled($0) }
                    ))
                    .disabled(!authorization.canConnect || authorization.needsReauthorization)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: authorization.hasConnection)

            if authorization.error == .revokeFailed {
                Link("settings.services.xPlatform.connectedApps",
                     destination: URL(string: "https://x.com/settings/connected_apps")!)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        } header: {
            SettingsSectionHeader("settings.services.xPlatform.title") {
                XProjectsMark(pointSize: 13)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.services.xPlatform.personalUsage")
                Text("settings.services.xPlatform.localStorage")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .confirmationDialog(
            "settings.services.xPlatform.disconnectTitle", isPresented: $confirmsDisconnect, titleVisibility: .visible
        ) {
            Button("settings.services.xPlatform.disconnectConfirm", role: .destructive) {
                Task { await store.disconnectFollowing() }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.services.xPlatform.disconnectMessage")
        }
        .onAppear {
            if !TestEnvironment.isRunning { authorization.restore() }
            clientIDDraft = authorization.clientID
            showsSetup = !authorization.hasConnection
        }
        .onChange(of: authorization.clientID) { _, clientID in clientIDDraft = clientID }
    }

    private var setupGuide: some View {
        DisclosureGroup(isExpanded: $showsSetup) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    setupStep(1, "settings.services.xPlatform.guideApp")
                    Text(verbatim: "User authentication settings › Read · Native app")
                        .fixedSize(horizontal: false, vertical: true)
                    Link("settings.services.xPlatform.openConsole", destination: Self.developerConsole)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    setupStep(2, "settings.services.xPlatform.guideAddresses")
                    callbackRow
                    LabeledContent {
                        Link(destination: Self.website) {
                            Text(verbatim: Self.website.absoluteString)
                                .font(.caption.monospaced())
                        }
                    } label: {
                        Text(verbatim: "Website URL")
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    setupStep(3, "settings.services.xPlatform.guideClientID")
                    Text(verbatim: "Keys & Tokens › OAuth 2.0 Client ID")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } label: {
            Text("settings.services.xPlatform.setupTitle")
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text("settings.services.xPlatform.setupTitle")))
    }

    private var callbackRow: some View {
        let address = XProjectsOfficialAPI.callback.absoluteString
        return LabeledContent {
            HStack(spacing: 6) {
                Text(verbatim: address)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(Text(verbatim: address))
                CopyFeedbackButton(providesContent: { address },
                                   tooltip: "settings.services.xPlatform.copyCallback") { didCopy in
                    Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(SettingsIconMetrics.standardGlyph)
                        .foregroundStyle(didCopy ? Color.green : Color.secondary)
                        .frame(width: SettingsIconMetrics.actionFrameSize, height: SettingsIconMetrics.actionFrameSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("settings.services.xPlatform.copyCallback"))
            }
        } label: {
            Text(verbatim: "Callback URI")
        }
    }

    private func setupStep(_ number: Int, _ key: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\(number).")
            Text(key).fixedSize(horizontal: false, vertical: true)
        }
        .fontWeight(.semibold)
        .foregroundStyle(.primary)
    }

    private var clientIDField: some View {
        SettingsConnectionFieldRow(title: "settings.services.xPlatform.clientID") {
            TextField("settings.services.xPlatform.clientID", text: $clientIDDraft)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .onSubmit(connect)
                .onChange(of: clientIDDraft) { authorization.clearConnectionError() }
                .disabled(!authorization.canConnect)
        } trailing: {
            EmptyView()
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            if authorization.isConnecting || authorization.isDisconnecting {
                if !reduceMotion { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            if let error = authorization.error {
                Label(LocalizedStringKey(error.messageKey), systemImage: "exclamationmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(authorization.status.labelKey)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: authorization.status)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: authorization.error)
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { connectionButtons }
            VStack(alignment: .trailing, spacing: 8) { connectionButtons }
        }
        .controlSize(.regular)
    }

    @ViewBuilder
    private var connectionButtons: some View {
        if authorization.isConnecting {
            Button("common.cancel", action: authorization.cancel)
        } else {
            if authorization.hasConnection {
                Button("settings.services.xPlatform.disconnect", role: .destructive) { confirmsDisconnect = true }
                    .disabled(authorization.isDisconnecting)
            }
            Button(authorization.hasConnection ? "settings.services.xPlatform.reauthorize" : "settings.services.xPlatform.connect",
                   action: connect)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
        }
    }

    private var canSubmit: Bool {
        authorization.canConnect && !store.followingBusy && XProjectsOfficialAPI.normalizedClientID(clientIDDraft) != nil
    }

    private func connect() {
        guard canSubmit else { return }
        authorization.connect(clientID: clientIDDraft)
    }
}

extension XProjectsAuthorization.Status {
    var labelKey: LocalizedStringKey {
        switch self {
        case .unconfigured: "settings.services.xPlatform.enterClientID"
        case .disconnected: "settings.services.xPlatform.disconnected"
        case .connecting: "settings.services.xPlatform.connecting"
        case .enabled: "settings.services.xPlatform.connected"
        case .paused: "settings.services.xPlatform.paused"
        case .reauthorizationRequired: "settings.services.xPlatform.needsReauthorization"
        case .disconnecting: "settings.services.xPlatform.disconnecting"
        }
    }
}
