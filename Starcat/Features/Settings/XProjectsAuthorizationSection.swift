//
// 原生设置分组引导用户接入自己的 X 应用；授权状态和读帖开关由探索工作区共用。
//

import SwiftUI

struct XProjectsAuthorizationSection: View {
    private static let developerConsole = URL(string: "https://console.x.com")!
    private static let website = URL(string: "https://starcat.ink")!
    private static let stepNumberSize: CGFloat = 21
    private static let stepColumnSpacing: CGFloat = 10

    let store: XProjectsStore
    let authorization: XProjectsAuthorization
    @Binding var showsConnection: Bool
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var clientIDDraft = ""
    @State private var showsSetup = false
    @State private var editsClientID = false
    @State private var confirmsDisconnect = false

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $showsConnection) {
                connectionDetails
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(apiTitle).font(.body.weight(.semibold))
                        Text("settings.services.xPlatform.apiDescription")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if authorization.hasConnection, !showsConnection {
                        Text(authorization.status.labelKey)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(Text(authorization.status.labelKey))
                    }
                }
            }
            .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text(apiTitle)))
        } header: {
            SettingsSectionHeader("settings.services.xPlatform.title") {
                XProjectsMark(pointSize: 13)
            }
        } footer: {
            if store.supportsPublicProfile {
                Text("settings.services.xPlatform.followingHint")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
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
        }
        .onChange(of: authorization.clientID) { _, clientID in clientIDDraft = clientID }
        .onChange(of: authorization.isConnecting) { wasConnecting, isConnecting in
            if wasConnecting, !isConnecting, authorization.error == nil { finishEditingClientID() }
        }
    }

    private var apiTitle: LocalizedStringKey {
        store.supportsPublicProfile ? "settings.services.xPlatform.optionalAPI" : "settings.services.xPlatform.officialAPI"
    }

    private var showsClientID: Bool {
        !authorization.hasConnection || authorization.needsReauthorization || editsClientID
    }

    private var connectionDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsClientID {
                clientIDField
                Divider()
                setupGuide
                Divider()
            }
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
            if authorization.hasConnection {
                Divider()
                Toggle("settings.services.xPlatform.enable", isOn: Binding(
                    get: { authorization.readingEnabled },
                    set: { store.setFollowingReadingEnabled($0) }
                ))
                .disabled(!authorization.canConnect || authorization.needsReauthorization)
            }
            if authorization.error == .revokeFailed {
                Link("settings.services.xPlatform.connectedApps",
                     destination: URL(string: "https://x.com/settings/connected_apps")!)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.services.xPlatform.personalUsage")
                Text("settings.services.xPlatform.localStorage")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: authorization.hasConnection)
    }

    private var setupGuide: some View {
        DisclosureGroup(isExpanded: $showsSetup) {
            VStack(alignment: .leading, spacing: 12) {
                setupStep(1) {
                    let title = setupStepTitle("settings.services.xPlatform.guideApp")
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            title
                            Spacer(minLength: 0)
                            developerConsoleLink
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            title
                            developerConsoleLink.frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    setupStepHint("settings.services.xPlatform.guideAppHint")
                }
                setupStepDivider
                setupStep(2) {
                    setupStepTitle("settings.services.xPlatform.guideAppAddresses")
                    setupStepHint("settings.services.xPlatform.guideAddressesHint")
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        addressRow(
                            label: "Callback URI",
                            value: XProjectsOfficialAPI.callback.absoluteString,
                            tooltip: "settings.services.xPlatform.copyCallback"
                        )
                        addressRow(
                            label: "Website URL",
                            value: Self.website.absoluteString,
                            tooltip: "settings.services.xPlatform.copyWebsite"
                        )
                    }
                    .padding(.top, 6)
                }
                setupStepDivider
                setupStep(3) {
                    setupStepTitle("settings.services.xPlatform.guideCopyClientID")
                    setupStepHint("settings.services.xPlatform.guideClientIDHint")
                }
            }
            .padding(.trailing, 8)
            .padding(.bottom, 3)
        } label: {
            Text("settings.services.xPlatform.getClientID")
                .font(.body)
                .foregroundStyle(Color.accentColor)
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle(accessibilityLabel: Text("settings.services.xPlatform.getClientID")))
    }

    /// 独立步号列让多行说明和地址都从步骤标题下方起排。
    private func setupStep<Content: View>(_ number: Int, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: Self.stepColumnSpacing) {
            Text(number, format: .number)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: Self.stepNumberSize, height: Self.stepNumberSize)
                .background {
                    Circle().strokeBorder(Color(nsColor: .separatorColor))
                }
            VStack(alignment: .leading, spacing: 2, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var setupStepDivider: some View {
        Divider().padding(.leading, Self.stepNumberSize + Self.stepColumnSpacing)
    }

    private func setupStepTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: Self.stepNumberSize)
            .accessibilityAddTraits(.isHeader)
    }

    private func setupStepHint(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 行尾的外链标记提示开发者控制台会在浏览器打开。
    private var developerConsoleLink: some View {
        Link(destination: Self.developerConsole) {
            HStack(spacing: 4) {
                Text("settings.services.xPlatform.openConsole")
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "arrow.up.right")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(Color.accentColor)
        }
        .pointerStyle(.link)
    }

    /// 技术值占用可伸缩列，窗口较窄时仅截断显示，复制仍使用完整地址。
    private func addressRow(label: String, value: String, tooltip: LocalizedStringKey) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return GridRow {
            Text(verbatim: label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            HStack(spacing: 6) {
                Text(verbatim: value)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(Text(verbatim: value))
                    .frame(maxWidth: .infinity, alignment: .leading)
                copyButton(value, tooltip: tooltip)
            }
            .padding(.leading, 8)
            .background(Color(nsColor: .textBackgroundColor), in: shape)
            .overlay {
                shape.strokeBorder(Color(nsColor: .separatorColor))
                    .allowsHitTesting(false)
            }
        }
    }

    private func copyButton(_ value: String, tooltip: LocalizedStringKey) -> some View {
        CopyFeedbackButton(providesContent: { value }, tooltip: tooltip) { didCopy in
            Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                .font(SettingsIconMetrics.standardGlyph)
                .foregroundStyle(didCopy ? Color.green : .secondary)
                .frame(width: SettingsIconMetrics.actionFrameSize, height: SettingsIconMetrics.actionFrameSize)
                .contentShape(Rectangle())
        }
        .inlineActionHover()
        .accessibilityLabel(Text(tooltip))
    }

    private var clientIDField: some View {
        SettingsAPIKeyField(title: "settings.services.xPlatform.clientID", text: $clientIDDraft)
            .onSubmit(connect)
            .onChange(of: clientIDDraft) { authorization.clearConnectionError() }
            .disabled(!authorization.canConnect)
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
        } else if editsClientID {
            Button("common.cancel", action: finishEditingClientID)
        } else if authorization.hasConnection {
            Button("settings.services.xPlatform.disconnect", role: .destructive) { confirmsDisconnect = true }
                .disabled(authorization.isDisconnecting)
        }
        Button(authorization.hasConnection ? "settings.services.xPlatform.reauthorize" : "settings.services.xPlatform.connect") {
            if showsClientID {
                connect()
            } else {
                editsClientID = true
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canSubmit)
    }

    private var canSubmit: Bool {
        authorization.canConnect && !store.followingBusy && XProjectsOfficialAPI.normalizedClientID(clientIDDraft) != nil
    }

    private func connect() {
        guard canSubmit else { return }
        authorization.connect(clientID: clientIDDraft)
    }

    /// 编辑草稿可以换 Client ID，放弃时仍使用已授权的 ID 和凭据。
    private func finishEditingClientID() {
        editsClientID = false
        clientIDDraft = authorization.clientID
        showsSetup = false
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
