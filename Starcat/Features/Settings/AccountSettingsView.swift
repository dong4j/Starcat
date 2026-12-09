import SwiftUI

/// 设置窗口持有候选登录表单。账号切换期间仍可识别正在使用的 GitHub 身份。
struct AccountSettingsView: View {
    var showPrivacy: () -> Void
    var showPro: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AuthSession.self) private var session
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var switchingID: Int64?
    @State private var overview: OverviewSnapshot?

    var body: some View {
        let scope = overviewScope
        Form {
            currentAccountSection
            if !session.savedAccounts.isEmpty { savedAccountsSection }
            relatedSettingsSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .task(id: scope) {
            guard let scope else { return }
            await observeOverview(for: scope)
        }
        .sheet(isPresented: Binding(
            get: { session.isPresentingAccountLogin },
            set: { if !$0 { session.cancelSignIn() } }
        )) {
            GithubAuthView(isAccountSettings: true)
                .appLocaleEnvironment()
                .interactiveDismissDisabled(session.isChangingAccount)
        }
    }

    private var currentAccountSection: some View {
        let user = session.state.user
        return Section {
            VStack(alignment: .leading, spacing: interfaceScale.scaled(12)) {
                HStack(spacing: 12) {
                    if let user {
                        identity(SavedGitHubAccount(user), size: 52, nameFont: .title3.weight(.semibold))
                    } else {
                        RemoteAvatar(urlString: nil, size: 52)
                            .accessibilityHidden(true)
                        Text("settings.account.signedOut")
                            .font(.headline)
                    }
                    Spacer(minLength: 8)
                    Button(session.state.isAuthenticated ? "settings.account.add" : "authV2.continueWithGitHub") {
                        session.requestAccountLogin()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(session.isAccountOperationInProgress)
                }
                if let user {
                    Divider()
                    accountOverview(for: user)
                }
            }
            .padding(.vertical, 5)
            if let description = session.lastError?.errorDescription, !session.isPresentingAccountLogin {
                Label {
                    Text(verbatim: description)
                        .foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
                .font(.caption)
                .accessibilityAddTraits(.updatesFrequently)
            }
        }
    }

    private struct OverviewScope: Equatable {
        let accountID: Int64
        let databaseRevision: UInt64
    }

    private struct OverviewSnapshot {
        let scope: OverviewScope
        let counts: AccountOverviewCounts?
    }

    private var overviewScope: OverviewScope? {
        let revision = dependencies.databaseScopeRevision
        guard let accountID = session.state.user?.id, accountID == dependencies.database.currentUserId else { return nil }
        return OverviewScope(accountID: accountID, databaseRevision: revision)
    }

    private func observeOverview(for scope: OverviewScope) async {
        guard !Task.isCancelled, overviewScope == scope else { return }
        do {
            for try await counts in AccountOverviewCounts.updates(in: dependencies.database) {
                // 切库可能发生在下一次观察值送达前。旧订阅的回调不能覆盖新账号。
                guard !Task.isCancelled, overviewScope == scope else { return }
                overview = OverviewSnapshot(scope: scope, counts: counts)
            }
        } catch {
            guard !Task.isCancelled, overviewScope == scope else { return }
            if overview?.scope != scope {
                overview = OverviewSnapshot(scope: scope, counts: nil)
            }
            AppLog.database.error("Account overview observation failed: \(error.localizedDescription, privacy: .private)")
        }
    }

    private struct OverviewMetric {
        let titleKey: String
        let symbol: String
        let palette: SettingsIconPalette
        let value: Int?
        var isLoading = false
    }

    private func accountOverview(for user: GitHubUserDTO) -> some View {
        let current = overview?.scope == overviewScope ? overview : nil
        let counts = current?.counts
        let isLoading = current == nil
        let metrics: [OverviewMetric] = [
            .init(titleKey: "sidebar.stats.starred", symbol: "star", palette: .gold,
                  value: counts?.starred, isLoading: isLoading),
            .init(titleKey: "sidebar.stats.followers", symbol: "person.2", palette: .plum, value: user.followers),
            .init(titleKey: "sidebar.stats.following", symbol: "person.crop.circle.badge.checkmark", palette: .coral,
                  value: user.following),
            .init(titleKey: "settings.account.metric.knowledgeRepositories", symbol: "books.vertical", palette: .olive,
                  value: counts?.knowledgeRepositories, isLoading: isLoading),
            .init(titleKey: "settings.account.metric.notedRepositories", symbol: "note.text", palette: .graphite,
                  value: counts?.notedRepositories, isLoading: isLoading),
            .init(titleKey: "settings.account.metric.customTags", symbol: "tag", palette: .apricot,
                  value: counts?.customTags, isLoading: isLoading)
        ]

        return ViewThatFits(in: .horizontal) {
            overviewGrid(metrics, columns: 3)
                .frame(minWidth: interfaceScale.scaled(386))
            overviewGrid(metrics, columns: 2)
        }
    }

    private func overviewGrid(_ metrics: [OverviewMetric], columns: Int) -> some View {
        let gap = interfaceScale.scaled(12)
        let column = GridItem(.flexible(), spacing: gap, alignment: .topLeading)
        return LazyVGrid(columns: Array(repeating: column, count: columns), alignment: .leading, spacing: gap) {
            ForEach(metrics, id: \.titleKey) { metric in
                overviewMetric(metric)
            }
        }
    }

    private func overviewMetric(_ metric: OverviewMetric) -> some View {
        let title = Text(LocalizedStringKey(metric.titleKey))
        let number = metric.value?.formatted(.number.locale(locale))
        return VStack(alignment: .leading, spacing: interfaceScale.scaled(4)) {
            HStack(spacing: interfaceScale.scaled(7)) {
                SettingsCategoryIcon(symbol: metric.symbol, palette: metric.palette, isOverviewMetric: true)
                Text(verbatim: number ?? (metric.isLoading ? "000" : "—"))
                    .font(interfaceScale.font(.workspaceTitle).monospacedDigit())
                    .foregroundStyle(number == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .redacted(reason: metric.isLoading ? .placeholder : [])
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: number)
            }
            title
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(number.map { Text(verbatim: $0) } ?? Text("insights.repo.state.noData"))
    }

    private var savedAccountsSection: some View {
        Section {
            ForEach(Array(session.savedAccounts.enumerated()), id: \.element.id) { index, account in
                accountRow(account)
                    .listRowBackground(Color.primary.opacity(index.isMultiple(of: 2) ? 0 : 0.025))
            }
        } header: {
            Text("settings.account.onThisMac")
                .font(.body.weight(.semibold))
        } footer: {
            Text("settings.account.scope")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func accountRow(_ account: SavedGitHubAccount) -> some View {
        let isActive = account.id == session.state.user?.id
        let needsSignIn = session.needsReauthorization(account)
        return HStack(spacing: 8) {
            identity(account, size: 31, nameFont: .body.weight(.medium))
            Spacer(minLength: 4)
            if isActive {
                HStack(spacing: 5) {
                    Text("settings.account.active")
                        .foregroundStyle(.primary)
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                .font(.body)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            } else {
                if switchingID == account.id {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("settings.account.switch"))
                } else if needsSignIn {
                    Text("settings.account.expired")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(needsSignIn ? "settings.account.reauthorize" : "settings.account.switch") {
                    if needsSignIn {
                        session.requestAccountLogin(expectedID: account.id)
                    } else {
                        switchingID = account.id
                        Task {
                            await session.switchAccount(to: account.id)
                            switchingID = nil
                        }
                    }
                }
                .buttonStyle(.bordered)
                .font(.body)
                .controlSize(.regular)
                .disabled(switchingID != nil || session.isAccountOperationInProgress)
            }
        }
        .padding(.vertical, 2)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: switchingID)
    }

    private func identity(_ account: SavedGitHubAccount, size: CGFloat, nameFont: Font) -> some View {
        HStack(spacing: 10) {
            RemoteAvatar(urlString: account.avatarURL, size: size, cacheVersion: account.avatarVersion)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: account.displayName)
                    .font(nameFont)
                Text(verbatim: "@\(account.login)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .help("@\(account.login)")
        }
    }

    private var relatedSettingsSection: some View {
        Section {
            relatedSetting("settings.navigation.item.privacyPermissions", tab: .privacy, action: showPrivacy)
            relatedSetting("settings.navigation.item.proLicense", tab: .pro, action: showPro)
        } header: {
            Text("settings.account.related")
                .font(.body.weight(.semibold))
        }
    }

    /// 相关入口复用外层设置历史，返回后仍停留在账号页。
    private func relatedSetting(
        _ title: LocalizedStringKey, tab: SettingsView.SettingsTab, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                SettingsCategoryIcon(tab: tab)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .inlineActionHover(cornerRadius: 6)
    }
}
