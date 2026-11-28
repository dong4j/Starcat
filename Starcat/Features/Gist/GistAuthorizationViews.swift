//
//  Gist 缺权恢复入口。OAuth 从 Gist 显式授权，PAT 在当前账号的隐私与权限设置更新。
//

import SwiftUI

/// 仅由授权错误或缺权状态显示。处理中保留取消和 Device Flow 用户码。
struct GistAuthorizationActions: View {
    @Environment(AppDependencies.self) private var dependencies
    private var authorization: GistAuthorization { dependencies.gistAuthorization }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let login = dependencies.authSession.state.user?.login {
                Text(verbatim: "@\(login)").lineLimit(1).foregroundStyle(.secondary)
            }
            if let code = authorization.deviceCode {
                HStack {
                    Text(verbatim: code.userCode).monospaced().textSelection(.enabled)
                    Link("gist.auth.openDevice", destination: code.verificationURI)
                    Button("common.cancel", action: authorization.cancel)
                }
            } else if authorization.isAuthorizing {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("common.cancel", action: authorization.cancel)
                }
            } else if dependencies.gistService.isPAT() {
                Button("gist.auth.updateToken") { AppDelegate.openSettingsWindow(target: "privacy") }
            } else {
                HStack {
                    Button("gist.auth.authorize") { authorization.authorize() }
                    if dependencies.authSession.isDeviceFlowAvailable {
                        Button("gist.auth.device") { authorization.authorize(useDeviceFlow: true) }
                    }
                }
            }
            if let error = authorization.error {
                Text(error.title).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
    }
}

/// 候选 PAT 从输入框直接交给身份验证器，成功前现有 Token 和缓存会话仍可用。
struct GistPATSheet: View {
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var token = ""

    private var authorization: GistAuthorization { dependencies.gistAuthorization }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("gist.auth.updateToken").font(.headline)
                Spacer()
                SheetCloseButton { dismiss() }
            }
            Text("gist.auth.tokenHint").foregroundStyle(.secondary)
            SecureField("gist.auth.token", text: $token)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .disabled(authorization.isAuthorizing)
            if let issue = authorization.error { Text(issue.title).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                if authorization.isAuthorizing { ProgressView().controlSize(.small) }
                Button("common.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("action.save") { authorization.replacePAT(token) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(token.isEmpty || authorization.isAuthorizing)
            }
        }
        .padding(16)
        .frame(width: 420)
        .defaultFocus($focused, true)
        .onChange(of: dependencies.authSession.gistCredentialRevision) { _, _ in dismiss() }
        .onChange(of: dependencies.gistService.scopeRevision) { _, _ in dismiss() }
        .onDisappear {
            token = ""
            authorization.cancel()
        }
    }
}
