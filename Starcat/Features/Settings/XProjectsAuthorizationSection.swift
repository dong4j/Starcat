//
// 原生设置分组负责发起系统授权；状态和读帖开关由探索工作区共用。
//

import SwiftUI

struct XProjectsAuthorizationSection: View {
    let store: XProjectsStore
    let authorization: XProjectsAuthorization
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var confirmsDisconnect = false

    var body: some View {
        Section {
            Toggle("settings.services.xPlatform.enable", isOn: Binding(
                get: { authorization.readingEnabled },
                set: { store.setFollowingReadingEnabled($0) }
            ))
            .disabled(!authorization.hasConnection || !authorization.canConnect || authorization.needsReauthorization)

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

            if let error = authorization.error {
                VStack(alignment: .leading, spacing: 4) {
                    Label(error.labelKey, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                    if error == .revokeFailed {
                        Link("settings.services.xPlatform.connectedApps",
                             destination: URL(string: "https://x.com/settings/connected_apps")!)
                    }
                }
                .font(.caption)
                .transition(.opacity)
            }
        } header: {
            SettingsSectionHeader("settings.services.xPlatform.title", systemImage: "at")
        } footer: {
            Text("settings.services.xPlatform.usage").font(.caption).foregroundStyle(.secondary)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: authorization.error)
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
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            if authorization.isConnecting || authorization.isDisconnecting {
                if !reduceMotion { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            Text(authorization.status.labelKey)
                .contentTransition(.opacity)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: authorization.status)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if authorization.isConnecting {
                Button("common.cancel", action: authorization.cancel)
            } else if authorization.hasConnection {
                Button("settings.services.xPlatform.disconnect") { confirmsDisconnect = true }
            }

            Button(authorization.hasConnection ? "settings.services.xPlatform.reauthorize" : "settings.services.xPlatform.connect") {
                authorization.connect()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!authorization.canConnect || store.followingBusy)
        }
        .controlSize(.regular)
        .fixedSize(horizontal: true, vertical: false)
    }
}

extension XProjectsAuthorization.Status {
    var labelKey: LocalizedStringKey {
        switch self {
        case .unconfigured: "settings.services.xPlatform.unconfigured"
        case .disconnected: "settings.services.xPlatform.disconnected"
        case .connecting: "settings.services.xPlatform.connecting"
        case .enabled: "settings.services.xPlatform.connected"
        case .paused: "settings.services.xPlatform.paused"
        case .reauthorizationRequired: "settings.services.xPlatform.needsReauthorization"
        case .disconnecting: "settings.services.xPlatform.disconnecting"
        }
    }
}

private extension XProjectsAuthorizationError {
    var labelKey: LocalizedStringKey {
        switch self {
        case .configuration: "settings.services.xPlatform.unconfigured"
        case .expired: "settings.services.xPlatform.expired"
        case .denied: "settings.services.xPlatform.denied"
        case .storage: "settings.services.xPlatform.storageFailed"
        case .revokeFailed: "settings.services.xPlatform.revokeFailed"
        case .connection, .invalidCallback: "settings.services.xPlatform.connectionFailed"
        }
    }
}
