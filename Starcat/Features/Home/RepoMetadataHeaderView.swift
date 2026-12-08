//
//  RepoMetadataHeaderView.swift
//  Starcat
//
//  Repo 详情顶部元信息面板的公共组件。
//
//  设计目标：
//  - Manage / Activity 的 repo-backed 详情共享同一套顶部信息结构与交互反馈。
//  - 顶部面板本身不滚动；README WebView 滚动时由外层折叠容器隐藏。
//  - 点击头像、仓库名、Stats、Watchers、AI 等 hero 内交互统一使用 `.buttonStyle(.plain)`、
//    `.focusEffectDisabled()` 和 `.pressableHover()`，避免不同页面出现不同 hover / focus 体验。
//

import SwiftUI
import AppKit

/// 同一 Hero 的成功回执携带仓库和触发点，刷新元数据时仍能辨别每次动画。
struct RepoDetailHeroWave: Equatable {
    enum Source: String {
        case star
        case library
    }

    let repoID: Int64
    let trigger: UUID
    let source: Source
}

/// repo 详情顶部元信息内容。
///
/// 这个组件只负责渲染“自然高度”的元信息面板；是否折叠、如何测高、何时隐藏由
/// `CollapsibleRepoMetadataPanel` 处理。Activity 可以传入分类色作为 fallback，从而在
/// repo 没有主语言时仍保持“活动分类色 → 透明”的详情背景。
///
/// ### R-01 v1.5 设计 §3.2.4 / §3.2.6（2026-06-10 修订）
///
/// **本组件只渲染 hero 元信息**（avatar / 名字 / topics / desc / stats / chip /
/// trailingActions）—— Tags / Notes / Release 三段在独立组件 `RepoLocalSections`,
/// 由 **`RepoDetailScaffold.metadataPanel`** 单点挂载（紧跟在 `heroExtension`
/// 之后,跟随折叠面板整段折叠）。
///
/// **演化轨迹**：
/// - 早期：三段塞在 `RepoMetadataHeaderView` 内（god view）
/// - v1.2 P0（2026-06-10 上午）：三段下沉到 4 个 ContentView 内（理由「各场景的
///   section 集合不同,hero 不该知道有几段要展开」）
/// - v1.5（2026-06-10 下午）：dong4j 反馈滚动 README 时三段挤压阅读区,内置回
///   `RepoDetailScaffold.metadataPanel` 跟随折叠（4 场景同构事实推翻 v1.2 P0
///   原则;详见 `Starcat/Shared/Components/RepoDetailScaffold.swift` 文件头）
///
/// 三段的可见性由 `RepoLocalSections` 内部根据 `isAuthenticated && repo.isStarred`
/// 自动判定(**v2.0 修订**, 2026-06-10,从 v1.7 的 registry.contains 回归到
/// `Repo.isStarred` 字段。原因:registry.reload() 异步 + SyncManager 304 早退
/// 不触发 hook 导致 Manage 三段空缺,详见 `RepoLocalSections.swift` 文件头),
/// ContentView / Scaffold 都不需要再传 isLocalHit 等开关参数。
struct RepoMetadataHeaderView<TrailingActions: View>: View {
    let repo: Repo
    let fallbackAccentColor: Color

    /// hero ⭐/☆ chip 触发的异步动作。
    ///
    /// 设计 §3.2.3 状态机要求 chip 内部能感知 loading / 失败这两个临时状态，
    /// 所以闭包签名是 `() async throws -> Void`：
    /// - 成功（不抛错）→ `StarStatChipButton` 内部 isLoading 复位，UI 由外层
    ///   数据流（StarredRegistry @Observable）驱动重渲染（API 200 才变 UI）
    /// - 抛错 → chip 抖动 + 短暂红色 600ms（不弹 toast / alert，§3.2.3 / Q2）
    let onStarTapped: () async throws -> Void
    /// Stars stat 按钮的 tooltip 本地化键。
    ///
    /// 4 详情页(v1.7 起同构):调用方按 `StarredRegistry.contains(ghRepoId:)` 派生:
    /// - 已 star → `"repo.unstar"`(点击 unstar)
    /// - 未 star → `"trending.star"` 或 `"repo.star"`(点击 star)
    ///
    /// 这是为了让 tooltip 与实际 `onStarTapped` 闭包(`StarActionService.toggle`)
    /// 行为对齐,避免误导用户。
    let starHelpKey: LocalizedStringKey
    let headerSourceBadge: RepoDetailHeaderSourceBadge?
    let showsRepoHealthEntry: Bool
    /// Scaffold 已读取的知识库状态；Release stat 复用它，避免首屏重复查 repo_notes。
    let libraryState: LibraryState
    let onLanguageTapped: ((String) -> Void)?
    /// 默认展示 Hero 贡献者列。目前所有详情场景都开。
    let showsContributorsStat: Bool
    let loadsMissingSubscriberCount: Bool
    /// 入口是否显示与工作台状态仍由 Scaffold 决定，Hero 只负责胶囊排列。
    let openIssuesCount: Int?
    let onIssuesTapped: (() -> Void)?
    let xProjectsSource: XProjectsDetailContext?
    let selectionID: Int64?
    private let isStarred: Bool
    private let heroWave: RepoDetailHeroWave?
    private let onUnstarTapped: () -> Void
    private let trailingActions: TrailingActions

    /// OpenSSF 与 Repo Health 都放在 `full_name` 同行。
    /// OpenSSF 是公开安全信号，所有详情页可见；Repo Health 是 Manage 专属 Pro 能力，
    /// 由 Scaffold 通过 `showsRepoHealthEntry` 明确放行。
    @Environment(AppDependencies.self) private var dependencies
    @Environment(AuthSession.self) private var authSession
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.linuxDoDetailBadgeSource) private var linuxDoBadgeSource
    @State private var showOpenSSFScoreSheet = false
    @State private var showRepoHealthSheet = false
    @State private var paywallContext: ProPaywallContext?
    // Logo 与关注胶囊共用同一张卡片和关注状态，避免打开卡片时重复查询。
    @State private var showOwnerCard = false
    @State private var isFollowingOwner: Bool?

    init(
        repo: Repo,
        fallbackAccentColor: Color = .accentColor,
        starHelpKey: LocalizedStringKey = "repo.unstar",
        headerSourceBadge: RepoDetailHeaderSourceBadge? = nil,
        showsRepoHealthEntry: Bool = false,
        libraryState: LibraryState = .outsideLibrary,
        onLanguageTapped: ((String) -> Void)? = nil,
        showsContributorsStat: Bool = true,
        loadsMissingSubscriberCount: Bool = true,
        openIssuesCount: Int? = nil,
        onIssuesTapped: (() -> Void)? = nil,
        xProjectsSource: XProjectsDetailContext? = nil,
        selectionID: Int64? = nil,
        isStarred: Bool,
        heroWave: RepoDetailHeroWave? = nil,
        onStarTapped: @escaping () async throws -> Void,
        onUnstarTapped: @escaping () -> Void,
        @ViewBuilder trailingActions: () -> TrailingActions
    ) {
        self.repo = repo
        self.fallbackAccentColor = fallbackAccentColor
        self.starHelpKey = starHelpKey
        self.headerSourceBadge = headerSourceBadge
        self.showsRepoHealthEntry = showsRepoHealthEntry
        self.libraryState = libraryState
        self.onLanguageTapped = onLanguageTapped
        self.showsContributorsStat = showsContributorsStat
        self.loadsMissingSubscriberCount = loadsMissingSubscriberCount
        self.openIssuesCount = openIssuesCount
        self.onIssuesTapped = onIssuesTapped
        self.xProjectsSource = xProjectsSource
        self.selectionID = selectionID
        self.isStarred = isStarred
        self.heroWave = heroWave
        self.onStarTapped = onStarTapped
        self.onUnstarTapped = onUnstarTapped
        self.trailingActions = trailingActions()
    }

    var body: some View {
        Group {
            if let selectionID {
                // 只交接仓库字段，保留外层面板的测高、折叠、弹窗及 owner 查询。
                ZStack(alignment: .topLeading) {
                    headerContent
                        .id(selectionID)
                        .detailContentTransition()
                }
                .repositorySelectionAnimation(value: selectionID)
            } else {
                headerContent.stableDetailTransition(value: repo.fullName)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
        // Manage 已有语言横条作为视觉分割线，只保留下方标签区自己的 12pt 顶距；
        // 其它详情没有这条线，继续沿用原来的 14pt Hero 收尾留白。
        .padding(.bottom, onLanguageTapped == nil ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        // hero tint 由 `RepoDetailScaffold` 根节点 `DetailHeroTintBackground` 统一绘制。
        .sheet(isPresented: $showOpenSSFScoreSheet) {
            OpenSSFScoreSheet(repo: repo)
                .appSheetRootEnvironment(dependencies)
        }
        .sheet(isPresented: $showRepoHealthSheet) {
            RepoHealthSheet(repo: repo)
                .appSheetRootEnvironment(dependencies)
        }
        .sheet(item: $paywallContext) { context in
            ProPaywallSheet.hosted(context: context, dependencies: dependencies)
        }
        .sheet(isPresented: $showOwnerCard) {
            OwnerCardSheet(ownerLogin: repo.owner, isFollowing: $isFollowingOwner)
                .appSheetRootEnvironment(dependencies)
        }
        .task(id: repo.owner) {
            await loadOwnerFollowing(owner: repo.owner)
        }
    }

    private var headerContent: some View {
        // 点阵跟随原生头部出入场。各头部独立测量按钮，过渡时不会取到离场视图的波源。
        ColorDotWave(
            trigger: heroWave,
            cornerRadius: 0,
            drawingOutset: 12,
            sourceID: heroWave?.source.rawValue,
            palette: heroWave?.source == .library ? .rose : .spectrum
        ) { _ in
            VStack(alignment: .leading, spacing: 12) {
                header
                descriptionSection
                VStack(alignment: .leading, spacing: 8) {
                    statsSection
                    if let onLanguageTapped {
                        RepositoryLanguageDistributionBar(
                            repo: repo,
                            service: RepositoryLanguageService(
                                apiClient: dependencies.apiClient,
                                cache: dependencies.repositoryInsightsCache
                            ),
                            onLanguageTapped: onLanguageTapped
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            RepoMetadataAvatarButton(repo: repo) {
                showOwnerCard = true
            }
            .colorDotWaveRefraction()

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    RepoFullNameTitleView(repo: repo, isFollowingOwner: isFollowingOwner) {
                        showOwnerCard = true
                    }
                    .colorDotWaveRefraction()

                    OpenSSFInlineBadge(repo: repo) {
                        showOpenSSFScoreSheet = true
                    }

                    // Health 只在 Manage 详情开放；按钮保留可见性，但点击前先过 Pro gate。
                    // 必须是本地已持久化的 starred repo：Health 快照表外键指向 `repos.id`。
                    if showsRepoHealthEntry && repo.hasLocalHealthCacheBacking {
                        RepoHealthInlineBadge(repo: repo) {
                            openRepoHealth()
                        }
                    }

                    if let headerSourceBadge, headerSourceBadge.isVisible {
                        RepoDetailHeaderSourceBadgeView(badge: headerSourceBadge)
                    }
                }
                badgeRow
                inlineTopicsRow
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()
            trailingActions
        }
    }

    /// 切换 owner 时清空旧状态；已取消的查询不能覆盖新 owner 的关注状态。
    private func loadOwnerFollowing(owner: String) async {
        isFollowingOwner = nil
        guard authSession.state.isAuthenticated else { return }
        if let following = try? await dependencies.ownerFollowService.isFollowing(login: owner),
           !Task.isCancelled {
            isFollowingOwner = following
        }
    }

    private func openRepoHealth() {
        guard showsRepoHealthEntry else { return }
        do {
            try dependencies.entitlementGate.requirePro(.repoHealth)
            showRepoHealthSheet = true
        } catch let error as EntitlementGateError {
            paywallContext = ProPaywallContext(feature: error.feature, message: error.localizedDescription)
        } catch {
            paywallContext = ProPaywallContext(feature: .repoHealth, message: error.localizedDescription)
        }
    }

    @ViewBuilder
    private var badgeRow: some View {
        // 窄面板放不下时入口一起折行，保持 Linux.do → Issues → Skills 的顺序。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                primaryBadges
                sourceAndFeatureBadges
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) { primaryBadges }
                sourceAndFeatureBadges
            }
        }
        .lineLimit(1)
        // 保留元信息行的最小高度，胶囊自身使用与 Skills 一致的紧凑尺寸。
        .frame(minHeight: 24, alignment: .leading)
    }

    /// 来源、Issues 与技能入口共用一行紧凑胶囊，窄面板时一起移到许可证下方。
    private var sourceAndFeatureBadges: some View {
        HStack(spacing: 10) {
            LinuxDoSourceBadge(repoID: repo.id, interactive: true, source: linuxDoBadgeSource)
            if let xProjectsSource, xProjectsSource.repoID == repo.id {
                XProjectsSourceBadge(context: xProjectsSource)
                    .id(xProjectsSource)
            }
            if let onIssuesTapped {
                RepoIssuesEntryButton(openIssuesCount: openIssuesCount, action: onIssuesTapped)
                    // 切仓库或账号时从 0 重新入场；同仓库计数更新保持当前动画状态。
                    .id("\(dependencies.databaseScopeRevision):\(repo.id)")
            }
            RepoSkillBadge(repo: repo)
        }
    }

    @ViewBuilder
    private var primaryBadges: some View {
        if repo.isArchived {
            RepoBadgeChip(text: "repo.archived", systemImage: "archivebox", tint: .orange)
        }
        if repo.isPrivate {
            RepoBadgeChip(text: "repo.private", systemImage: "lock.fill", tint: .purple)
        }
        // License 胶囊（2026-11-01 改版）：带义务类别配色，点击展开说明卡，
        // 原"整颗直跳 GitHub license 页"的入口移入卡底部"查看项目 LICENSE"。
        // 解析 / 配色 / 兜底（N/A、NOASSERTION、多重许可）统一在组件内处理；
        // 无 license 的仓库也显示灰色"待确认"胶囊（原 N/A 纯文本已删除）。
        LicenseKnowledgeCapsule(
            rawLicense: repo.license,
            owner: repo.owner,
            repoName: repo.name,
            isCompact: true
        )
        .layoutPriority(1)
        // fork 来源不再单独占第三行，也不再用灰色 Fork 胶囊占位。
        // 有 parent 时接到 license 后面，点名字打开上游。
        if repo.isFork {
            ForkedFromCaption(repo: repo)
                .layoutPriority(-1)
        }
    }

    @ViewBuilder
    private var inlineTopicsRow: some View {
        let topics = repo.topicsArray
        let topicText = topics.isEmpty ? "N/A" : topics.joined(separator: "  ·  ")
        HStack(spacing: 6) {
            Text("repoTopics.label")
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
            Text(topicText)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(topics.isEmpty ? Color.secondary : Color.blue)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(Text(verbatim: topics.isEmpty ? "N/A" : topics.joined(separator: ", ")))
        }
        .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18, alignment: .leading)
    }

    @ViewBuilder
    private var descriptionSection: some View {
        if let desc = repo.description, !desc.isEmpty {
            Text(desc)
                .font(interfaceScale.font(.body))
                .textSelection(.enabled)
        }
    }

    private var statsSection: some View {
        // 贡献者列头像 22pt，比同行 14pt 数字略高；底对齐让 Stars / 贡献者等 caption 仍在一条线上。
        HStack(alignment: .bottom, spacing: 24) {
            // R-01 §3.2.3 状态机：StarStatChipButton 封装 idle / loading /
            // shake / error-flash 4 状态。已 star → ⭐ 实心黄；未 star →
            // ☆ 空心灰；API 进行中 → ProgressView；失败 → 抖动 + 短暂红色。
            StarStatChipButton(
                isStarred: isStarred,
                count: repo.starsCount,
                ghRepoId: repo.id,
                repoFullName: repo.fullName,
                helpKey: isStarred ? "repo.unstar" : starHelpKey,
                onStarTapped: onStarTapped,
                onUnstarTapped: onUnstarTapped
            )
            .colorDotWaveSource(id: RepoDetailHeroWave.Source.star.rawValue)
            .gettingStartedAnchor(.unstarRepo)

            // Forks 按所有权分流：别人的仓打开 /fork，自己的原创仓打开网络页，
            // 自己的 fork 出上游 / Contribute / Sync 菜单。见 ForksMenu。
            ForksMenu(repo: repo)

            WatchersMenu(repo: repo, loadsMissingSubscriberCount: loadsMissingSubscriberCount)

            RepoDateStatItem(label: "repo.stats.created", value: repo.createdAt, systemImage: "calendar.badge.plus")
            RepoDateStatItem(label: "repo.stats.updated", value: repo.updatedAt, systemImage: "clock.arrow.circlepath")
            // v2.0(2026-06-12,dong4j 反馈)：原本独立成段的 Releases 订阅区被压缩为这一列紧凑 stat,
            // 与 Stars / Forks / Watchers / Created / Updated 同行展示。详见
            // `Starcat/Features/Releases/RepoReleaseSection.swift` 文件头 v2.0 演化说明。
            RepoReleaseStatItem(repo: repo, libraryState: libraryState)
            if showsContributorsStat {
                RepoContributorsStatItem(
                    repo: repo,
                    service: RepositoryContributorHeroService(
                        remote: dependencies.repositoryRemoteInsightsProvider,
                        access: dependencies.repositoryRemoteInsightsAccessProvider
                    )
                )
            }
        }
    }
}

/// README 滚动时可折叠的 repo 元信息容器。
///
/// 这个组件抽离自 Manage 详情页，Activity repo-backed 详情直接复用同一测高 / 折叠动画。
/// 关键约束：内容始终留在 view tree 中，只动画外层 frame 高度，避免 WKWebView 在同一帧
/// 突然重新分配高度造成跳变。
struct CollapsibleRepoMetadataPanel<Content: View>: View {
    @Binding var collapseProgress: CGFloat
    @Binding var panelHeight: CGFloat
    private let showsBottomDivider: Bool
    private let content: Content

    init(
        collapseProgress: Binding<CGFloat>,
        panelHeight: Binding<CGFloat>,
        showsBottomDivider: Bool,
        @ViewBuilder content: () -> Content
    ) {
        _collapseProgress = collapseProgress
        _panelHeight = panelHeight
        self.showsBottomDivider = showsBottomDivider
        self.content = content()
    }

    var body: some View {
        let progress = normalizedProgress
        let measuredHeight = panelHeight > 0 ? panelHeight : nil
        let visibleHeight = measuredHeight.map { $0 * (1 - progress) }

        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                content
                if showsBottomDivider {
                    Divider()
                        .opacity(1 - progress)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: RepoMetadataPanelHeightPreferenceKey.self,
                        value: proxy.size.height
                    )
                }
            }
            .opacity(1 - progress)
            .offset(y: -min(panelHeight * 0.18, 28) * progress)
            .allowsHitTesting(progress < 0.98)
            .accessibilityHidden(progress >= 0.98)
        }
        .frame(
            height: visibleHeight,
            alignment: .top
        )
        .clipped()
        .onPreferenceChange(RepoMetadataPanelHeightPreferenceKey.self) { height in
            guard height > 0, abs(height - panelHeight) > 0.5 else { return }
            panelHeight = height
        }
    }

    /// 折叠进度由 WebView scroll offset 连续驱动，必须在容器内再 clamp 一次。
    ///
    /// 原因：外部调用方会在 repo 切换、滚动回弹、测试注入等路径写入状态；这里兜底可避免
    /// frame 高度出现负数或超过自然高度，保证 WKWebView 重新分配空间时没有异常跳变。
    private var normalizedProgress: CGFloat {
        min(max(collapseProgress, 0), 1)
    }
}

private struct RepoMetadataPanelHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct RepoDetailHeaderSourceBadgeView: View {
    let badge: RepoDetailHeaderSourceBadge
    @Environment(\.openURL) private var openURL
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        Group {
            if let url = badge.url {
                Button {
                    openURL(url)
                } label: {
                    content
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .pressableHover()
            } else {
                content
            }
        }
        .help(helpText)
    }

    private var content: some View {
        HStack(spacing: 4) {
            if !badge.sources.isEmpty {
                HStack(spacing: -4) {
                    ForEach(Array(badge.sources.prefix(4).enumerated()), id: \.offset) { _, source in
                        sourceIcon(source)
                    }
                }
            } else if let systemImage = badge.systemImage {
                Image(systemName: systemImage)
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if let label = badge.label, !label.isEmpty {
                Text(label)
                    .font(interfaceScale.font(.code, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background {
            Capsule(style: .continuous)
                .fill(Color.secondary.opacity(0.10))
        }
    }

    private var helpText: String {
        if let help = badge.help, !help.isEmpty {
            return help
        }
        return badge.sources.map(\.presentation.displayName).joined(separator: " / ")
    }

    @ViewBuilder
    private func sourceIcon(_ source: WeeklySource) -> some View {
        if let assetName = source.presentation.assetName {
            Image(assetName)
                .resizable()
                .scaledToFill()
                .frame(width: 18, height: 18)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
        } else {
            Image(systemName: source.presentation.systemImage)
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
        }
    }
}

/// 详情 hero 的 `owner/repo` 标题：拆成 owner + repo 两段，视觉拼接成一个完整名称。
///
/// 两段名称分别打开 GitHub owner 主页和项目页；应用内资料卡由 Logo / 关注胶囊打开。
private struct RepoFullNameTitleView: View {
    let repo: Repo
    let isFollowingOwner: Bool?
    let onOpenOwnerCard: () -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 0) {
            RepoOwnerSegment(
                owner: repo.owner,
                isFollowing: isFollowingOwner,
                onOpenOwnerCard: onOpenOwnerCard
            )

            Text(verbatim: "/")
                .font(interfaceScale.font(.workspaceTitle))
                .foregroundStyle(.secondary)

            repoLinkSegment
        }
        .frame(minWidth: 0, alignment: .leading)
    }

    /// 项目名承接原 Logo 的主页动作与引导锚点，确保引导指向真实的外链入口。
    private var repoLinkSegment: some View {
        Button {
            if let url = RepoExternalLinks.repo(repo) {
                NotificationCenter.default.post(name: .gettingStartedDidOpenRepoHomepage, object: nil)
                NSWorkspace.shared.open(url)
            }
        } label: {
            Text(verbatim: repo.name)
                .font(interfaceScale.font(.workspaceTitle))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.primary)
                // Button 默认按 intrinsic width 布局，长仓库名会把同行徽章挤出
                // hero；minWidth 0 才允许在 HStack 里按尾部截断。
                .frame(minWidth: 0, alignment: .leading)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover(scale: 1.0)
        .frame(minWidth: 0, alignment: .leading)
        .gettingStartedAnchor(.repoHomepage)
        .help("repo.openOnGithub")
        .accessibilityLabel(Text("repo.openOnGithub"))
        .accessibilityValue(Text(verbatim: repo.fullName))
    }
}

/// hero `owner/repo` 的 owner 段：名称打开 GitHub 主页，关注胶囊打开应用内资料卡。
///
/// 已关注显示纯状态胶囊，未关注显示卡片入口；状态由 Hero 共享，卡片内操作后同步更新。
private struct RepoOwnerSegment: View {
    let owner: String
    let isFollowing: Bool?
    let onOpenOwnerCard: () -> Void

    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.open(GitHubURLs.userProfile(login: owner))
            } label: {
                Text(verbatim: owner)
                    .font(interfaceScale.font(.workspaceTitle))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .pressableHover(scale: 1.0)
            .help("search.detail.action.openOwner")

            if let isFollowing {
                if isFollowing {
                    // 已关注：纯状态展示，不可点击（取消关注在 owner 卡片内操作）。
                    followingBadge(true)
                } else {
                    // 未关注：「关注」胶囊是可点击入口，点击弹 owner 卡片完成关注。
                    Button(action: onOpenOwnerCard) {
                        followingBadge(false)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .pressableHover(scale: 1.0)
                    .help("repo.owner.card.help")
                }
            }
        }
    }

    @ViewBuilder
    private func followingBadge(_ following: Bool) -> some View {
        HStack(spacing: 3) {
            if following {
                Image(systemName: "checkmark.circle.fill")
                Text("repo.owner.followingBadge")
            } else {
                Image(systemName: "person.badge.plus")
                Text("repo.owner.follow")
            }
        }
        .font(interfaceScale.font(.captionSmall, weight: .semibold))
        .foregroundStyle(following ? Color.green : Color.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill((following ? Color.green : Color.secondary).opacity(0.12))
        }
    }
}

/// Logo 只负责打开 owner 资料卡；卡片与关注状态由共同父视图持有。
struct RepoMetadataAvatarButton: View {
    let repo: Repo
    let onOpenOwnerCard: () -> Void

    var body: some View {
        Button(action: onOpenOwnerCard) {
            RemoteAvatar(
                urlString: repo.ownerAvatar ?? RepoAvatarURL.from(owner: repo.owner),
                size: 64
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .help("repo.owner.card.help")
        .accessibilityLabel(Text("repo.owner.card.help"))
        .accessibilityValue(Text(verbatim: repo.owner))
    }
}

struct RepoAIOpenButton: View {
    let repo: Repo

    @Environment(AppDependencies.self) private var dependencies
    @Environment(HomeViewModel.self) private var viewModel
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        Button {
            NotificationCenter.default.post(name: .gettingStartedDidOpenAI, object: nil)
            dependencies.telemetryManager.track(
                .aiPanelOpened,
                properties: [.source: .string("detail")]
            )
            NotificationCenter.default.post(
                name: .repoAIInlineOpenRequested,
                object: nil,
                userInfo: ["repoId": repo.id]
            )
        } label: {
            HStack(spacing: 6) {
                BusinessIcon(.ai, pointSize: 16, weight: .semibold)
                Text("AI")
                    .font(interfaceScale.font(.body, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(.white)
            .background(
                LinearGradient(
                    colors: [.purple.opacity(0.85), .blue.opacity(0.85)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .help(Text(verbatim: openButtonHelp))
    }

    private var openButtonHelp: String {
        let settings = dependencies.settings
        guard settings.keyboardShortcutsEnabled, settings.selectedRepoAIShortcutEnabled else {
            return String.l10n("ai.assistant.openButton.help.shortcutDisabled")
        }
        return String(
            format: String.l10n("ai.assistant.openButton.help"),
            settings.selectedRepoAIShortcut.displayText
        )
    }
}

/// Hero 分享入口：已 Star 展示两项菜单，未 Star 直接复制公开链接。
///
/// 两种状态共用同一图标外观且不显示下拉箭头；任务与 Sheet 由稳定的 RepoShareHost 承载。
struct RepoShareButton: View {
    let repo: Repo
    let publicURL: URL
    /// 系统菜单点击后会立即关闭，复制成功提示必须交给稳定的页面根节点显示。
    let onLinkCopied: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(RepoShareTaskStore.self) private var taskStore
    @Environment(\.presentRepoShare) private var presentRepoShare
    @Environment(\.colorScheme) private var colorScheme
    @State private var hasExistingShare = false

    var body: some View {
        // 探索和独立详情可能持有旧快照；统一读 registry，确保 Star / 取消 Star 后
        // 立即切换点击行为，不把入口绑定到侧边栏分类或快照里的旧 isStarred。
        let targetRepo = dependencies.starredRegistry.applyingDisplayState(to: repo)
        Group {
            if targetRepo.isStarred {
                shareMenu(for: targetRepo)
            } else {
                CopyFeedbackButton(
                    providesContent: { publicURL.absoluteString },
                    tooltip: "repo.share.link.copy.help",
                    onCopied: onLinkCopied
                ) { didCopy in
                    shareIcon(didCopy: didCopy)
                }
                .accessibilityLabel(Text("repo.share.link.copy"))
                .pressableHover()
                .fixedSize()
            }
        }
        .task(id: "\(repo.fullName)|\(dependencies.settings.customServiceURL(for: .sharing) ?? "")|\(taskStore.latestCompletion?.id.uuidString ?? "")") {
            // 重新进入详情、重启或其它窗口发布成功时，从同一持久记录恢复空心 / 实心状态。
            let existing = await dependencies.shareAPI.cachedRepoShare(fullName: repo.fullName, repositoryID: repo.id > 0 ? repo.id : nil)
            guard !Task.isCancelled else { return }
            hasExistingShare = existing != nil
        }
    }

    /// 菜单保留已有任务的恢复 / 完成文案；权限门控只在选择 AI 分享时执行。
    private func shareMenu(for targetRepo: Repo) -> some View {
        Menu {
            CopyFeedbackButton(
                providesContent: { publicURL.absoluteString },
                tooltip: "repo.share.link.copy.help",
                onCopied: onLinkCopied
            ) { didCopy in
                Label(
                    didCopy ? "common.copy.copied" : "repo.share.link.copy",
                    systemImage: didCopy ? "checkmark.circle.fill" : "link"
                )
                .foregroundStyle(didCopy ? Color.green : Color.primary)
            }

            Divider()
            Button { presentRepoShare.present(targetRepo) } label: {
                if taskStore.isRunning(repoID: targetRepo.id) {
                    Label {
                        Text("repo.share.progress.reopen")
                    } icon: {
                        ProgressView()
                            .controlSize(.small)
                    }
                } else {
                    Label(
                        "repo.share.ai.create",
                        systemImage: "sparkles.rectangle.stack"
                    )
                }
            }
        } label: {
            // AppKit Menu 的 label 根类型保持稳定，任务进度只更新菜单内容。
            shareIcon()
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .accessibilityLabel(Text("repo.share.button.label"))
        .help("repo.share.button.help")
        .fixedSize()
    }

    /// 沿用 Hero 操作的 28pt 点击区域与 13pt 图标，和知识库 / Wiki 入口保持一致。
    private func shareIcon(didCopy: Bool = false) -> some View {
        Image(systemName: didCopy ? "checkmark.circle.fill" : (hasExistingShare ? "square.and.arrow.up.fill" : "square.and.arrow.up"))
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(didCopy ? Color.green : (hasExistingShare ? Color.blue : Color.secondary))
            .frame(width: 28, height: 28)
            .heroActionIconSurface(colorScheme: colorScheme)
            .contentShape(Capsule())
    }
}

/// AI 分享任务 Sheet。
///
/// Sheet 只读取 `repoID` 对应的任务，不观察当前列表选择；用户收起后 Task 仍由
/// RepoShareTaskStore 持有，再次点击同一 repo 会恢复当前阶段或最终结果。
struct RepoShareTaskSheet: View {
    let taskStore: RepoShareTaskStore
    let repoID: Int64
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRecreate: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let job = taskStore.job(for: repoID) {
                VStack(alignment: .leading, spacing: 18) {
                    header(job)
                    content(job)
                    actions(job)
                }
            } else {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func header(_ job: RepoShareJob) -> some View {
        HStack(alignment: .top, spacing: 14) {
            RepoShareOwnerAIAvatar(repo: job.repo)

            VStack(alignment: .leading, spacing: 6) {
                Text(titleKey(for: job.state))
                    .font(.title3.weight(.semibold))
                Text(verbatim: job.repo.fullName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitleKey(for: job.state))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            SheetCloseButton(action: { dismiss() })
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func content(_ job: RepoShareJob) -> some View {
        switch job.state {
        case .checkingCache, .generatingSummary, .creatingLink:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Label(phaseKey(for: job.state), systemImage: phaseIcon(for: job.state))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

        case .success(let url):
            VStack(alignment: .leading, spacing: 8) {
                Text("repo.share.success.linkLabel")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Text(verbatim: url)
                        .font(.callout.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    // 两个独立命中区避免按钮嵌套，复制仍使用统一的 1.5 秒成功反馈。
                    CopyFeedbackButton(
                        providesContent: { url },
                        tooltip: "repo.share.success.copyLink"
                    ) { didCopy in
                        Image(systemName: didCopy ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(didCopy ? Color.green : Color.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .accessibilityLabel(Text("repo.share.success.copyLink"))
                    .pressableHover()

                    Button {
                        if let target = URL(string: url) { NSWorkspace.shared.open(target) }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .pressableHover()
                    .help(Text("repo.share.success.openInBrowser"))
                    .accessibilityLabel(Text("repo.share.success.openInBrowser"))
                }
                .padding(10)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }

        case .failure(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label("repo.share.error.reason", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(verbatim: message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .cancelled:
            Label("repo.share.cancelled.message", systemImage: "xmark.circle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func actions(_ job: RepoShareJob) -> some View {
        HStack {
            switch job.state {
            case .checkingCache, .generatingSummary, .creatingLink:
                Button {
                    dismiss()
                } label: {
                    Label("repo.share.progress.hide", systemImage: "rectangle.compress.vertical")
                }

                Spacer()

                Button(role: .destructive) {
                    onCancel()
                } label: {
                    Label("repo.share.progress.cancel", systemImage: "xmark.circle")
                }

            case .success:
                Button {
                    onRecreate()
                } label: {
                    Label("repo.share.ai.created", systemImage: "arrow.clockwise")
                }

            case .failure:
                Button {
                    onRetry()
                } label: {
                    Label("repo.share.error.retry", systemImage: "arrow.clockwise")
                }

            case .cancelled:
                Button {
                    onRetry()
                } label: {
                    Label("repo.share.cancelled.retry", systemImage: "arrow.clockwise")
                }
            }

            if !job.state.isRunning {
                Spacer()

                Button("repo.share.success.close") {
                    dismiss()
                }
            }
        }
    }

    private func titleKey(for state: RepoShareJob.State) -> LocalizedStringKey {
        switch state {
        case .checkingCache, .generatingSummary, .creatingLink: return "repo.share.progress.title"
        case .cancelled: return "repo.share.cancelled.title"
        case .success: return "repo.share.success.title"
        case .failure: return "repo.share.error.title"
        }
    }

    private func subtitleKey(for state: RepoShareJob.State) -> LocalizedStringKey {
        switch state {
        case .checkingCache, .generatingSummary, .creatingLink: return "repo.share.progress.subtitle"
        case .cancelled: return "repo.share.cancelled.subtitle"
        case .success: return "repo.share.success.subtitle"
        case .failure: return "repo.share.error.subtitle"
        }
    }

    private func phaseKey(for state: RepoShareJob.State) -> LocalizedStringKey {
        switch state {
        case .checkingCache: return "repo.share.progress.checkingCache"
        case .generatingSummary: return "repo.share.progress.generatingSummary"
        case .creatingLink: return "repo.share.progress.creatingLink"
        case .cancelled, .success, .failure: return "repo.share.progress.creatingLink"
        }
    }

    private func phaseIcon(for state: RepoShareJob.State) -> String {
        switch state {
        case .checkingCache: return "tray.and.arrow.down"
        case .generatingSummary: return "sparkles"
        case .creatingLink, .success, .failure: return "link"
        case .cancelled: return "xmark.circle"
        }
    }
}

/// 分享 Sheet 左上角身份：仓库 owner 头像 + 右下角 AI sparkles 角标。
///
/// 为什么不用原来的纯色 sparkles 圆：窗口标题已经写明「AI 分享页」，主图应锚定
/// 具体仓库，而不是再放一个泛化 AI 图标。owner 头像走 `RemoteAvatar` / Kingfisher，
/// 命中列表与详情 hero 已有的内存 / 磁盘缓存，不额外打 GitHub API。
///
/// 角标只表达「这是 AI 能力」，不随任务阶段变色；阶段信息由标题和中间进度条承担。
/// 尺寸与 Activity 行 `avatarWithKindBadge` 同比例（头像约 1/3），避免抢 owner 识别。
private struct RepoShareOwnerAIAvatar: View {
    let repo: Repo

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RemoteAvatar(
                urlString: repo.ownerAvatar ?? RepoAvatarURL.from(owner: repo.owner),
                size: 48
            )

            BusinessIcon(.ai, pointSize: 11, weight: .semibold)
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor.gradient))
                .overlay(
                    Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                )
                .offset(x: 2, y: 2)
                .accessibilityHidden(true)
        }
    }
}

private struct RepoBadgeChip: View {
    let text: LocalizedStringKey
    let systemImage: String
    let tint: Color
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage).font(interfaceScale.font(.captionSmall))
            Text(text).font(interfaceScale.font(.captionSmall))
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(tint.opacity(0.15), in: Capsule())
        .foregroundStyle(tint)
    }
}

/// `full_name` 同行的 OpenSSF Scorecard 入口。
///
/// 入口本身在所有详情页可见；这里只读本地缓存，不触发 OpenSSF 网络请求。
/// OpenSSF 数据由后台 poller 慢速补齐，避免多数无 Scorecard 的 repo 在详情首屏放大卡顿。
private struct OpenSSFInlineBadge: View {
    let repo: Repo
    let onTap: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        let badge = dependencies.openSSFScoreStore.badge(for: repo.id)

        Button(action: onTap) {
            if let badge {
                OpenSSFScoreBadge(score: badge, size: .regular)
            } else {
                fallbackBadge
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .help("openssf.badge.help")
        .task(id: repo.id) {
            guard repo.hasLocalHealthCacheBacking else { return }
            await dependencies.openSSFScoreStore.loadCachedScores(for: [repo.id])
        }
    }

    private var fallbackBadge: some View {
            Image(systemName: "checkmark.shield.fill")
            .font(interfaceScale.font(.captionSmall, weight: .semibold))
            .foregroundStyle(OpenSSFScoreBadge.iridescentForeground)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.10), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(Color.accentColor.opacity(0.22), lineWidth: 0.5)
            }
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// `full_name` 同行的 Repo Health 总评分入口。
///
/// 它故意不复用 OpenSSFScoreBadge：OpenSSF 是单一安全维度，Health 是聚合评分。
/// 两者视觉需要相近但语义不同，避免用户误认为 Health 分就是 OpenSSF 分。
///
/// v1.1（2026-06-21，dong4j 反馈"列表 row 也加 Health badge"）：
/// 提取公共 `RepoHealthBadge` 后，详情页只保留两个职责——
/// 1) 缓存命中时复用公共 `RepoHealthBadge` 渲染分数胶囊；
/// 2) 缓存未命中时显示 `fallbackBadge`（占位 icon + 渐变前景），引导用户点击。
/// 列表 row 不需要 fallback——`RepoHealthStore.badge(for:)` 在无缓存时返回 nil，
/// `UnifiedRepoRow` 短路不渲染。
private struct RepoHealthInlineBadge: View {
    let repo: Repo
    let onTap: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        let badge = dependencies.repoHealthStore.badge(for: repo.id)

        Button(action: onTap) {
            if let badge {
                RepoHealthBadge(data: badge)
            } else {
                fallbackBadge
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .pressableHover()
        .help("repoHealth.action.open")
        .task(id: repo.id) {
            guard repo.hasLocalHealthCacheBacking else { return }
            await dependencies.repoHealthStore.loadCachedSnapshots(for: [repo.id])
        }
    }

    /// 缓存未命中时的占位胶囊。
    /// 详情页独有：Pro 用户即使没缓存也能看到入口，点了触发 Pro gate / 自动补算。
    /// 列表场景不需要这种"占位"——`asCardData(healthBadge: nil)` 直接不显示 row badge。
    private var fallbackBadge: some View {
            Image(systemName: "gauge.with.dots.needle.67percent")
            .font(interfaceScale.font(.captionSmall, weight: .semibold))
            .foregroundStyle(Self.healthForeground)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.10), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(Color.accentColor.opacity(0.22), lineWidth: 0.5)
            }
            .fixedSize(horizontal: true, vertical: false)
    }

    private static let healthForeground = LinearGradient(
        colors: [.green, .teal, .blue, .orange],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

private extension Repo {
    /// Repo Health 是 `repo_health_snapshots -> repos.id` 的派生缓存，只有本地
    /// `repos` 表已有持久化行的 repo 才能写入。
    ///
    /// 不能再用 `isStarred` 当作本地缓存 backing 的代理：已加入知识库但未 star 的 repo
    /// 同样会先写入 `repos` metadata，并且应该允许手动刷新 Repo Health / OpenSSF。
    /// `cachedAt == nil` 的 repo 仍可能是 Trending / Weekly / backend hint 构造的
    /// ephemeral 展示对象，不能拿来建快照。
    var hasLocalHealthCacheBacking: Bool {
        id > 0 && cachedAt != nil
    }
}

struct RepoStatItem: View {
    let label: LocalizedStringKey
    let value: Int
    let introductionKey: RepoStatCountKey
    let businessIcon: BusinessIcon.Symbol
    let tint: Color
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        VStack(alignment: .center, spacing: 2) {
            HStack(spacing: 4) {
                BusinessIcon(businessIcon, pointSize: 14 * interfaceScale.multiplier)
                    .foregroundStyle(tint)
                RepoMetadataCountLabel(count: value, introductionKey: introductionKey)
                    .font(interfaceScale.font(.bodyEmphasis, weight: .medium))
            }
            Text(label)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
        }
    }
}

private struct RepoDateStatItem: View {
    let label: LocalizedStringKey
    let value: String?
    let systemImage: String
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.locale) private var locale

    var body: some View {
        // dong4j 2026-06-12 反馈:hero stats 行字号要统一。
        // 主行字号原为 12pt（理由是 yyyy-MM-dd 字符串较长,12pt 让列宽更紧凑）,
        // 但与同行其它 stat（Stars / Forks / Watchers / Releases 主行均 14pt）不一致,视觉割裂。
        // 现统一升 14pt,代价是 Created / Updated 列宽各增加约 12pt;
        // 若详情页中栏被挤压到放不下 6 列,后续可改用更短的格式（如 yy-MM-dd 或本地化 short style）来缩列宽,
        // 而不要回退字号。
        VStack(alignment: .center, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .font(interfaceScale.font(.bodyEmphasis))
                Text(repoDateStatLabel(from: value, locale: locale))
                    .monospacedDigit()
                    .lineLimit(1)
                    .font(interfaceScale.font(.bodyEmphasis, weight: .medium))
            }
            Text(label)
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
        }
    }

}

/// 把 GitHub ISO 8601 时间转换成详情页统计行使用的短日期。
///
/// Awesome 会先把服务端时间解析成 `Date`，再通过带毫秒的 formatter 写回 DTO；
/// 因此这里必须同时兼容 `...56Z` 与 `...56.000Z`，不能使用只接受前一种格式的默认解析器。
func repoDateStatLabel(from value: String?, locale: Locale = .current) -> String {
    guard let date = ISO8601DateFormatter.githubDate(from: value) else {
        return "-"
    }
    return date.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).locale(locale))
}
