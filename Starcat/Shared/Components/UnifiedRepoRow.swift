//
//  UnifiedRepoRow.swift
//  Starcat
//
//  R-01「三场景共用架构」统一卡片视图（仅 card 密度）。
//
//  ────────────────────────────────────────────────────────────────────────────
//  替代以下 row 视图（设计 §3.1.5）
//  ────────────────────────────────────────────────────────────────────────────
//
//  - `RepoRowCard` (Manage)
//  - `TrendingRepoRowView` 大体内容
//  - `WeeklyProjectRow` 卡片部分
//  - Activity-repo-backed 卡片
//
//  ────────────────────────────────────────────────────────────────────────────
//  视觉骨架（与原 RepoRowCard 100% 对齐 + 增强）
//  ────────────────────────────────────────────────────────────────────────────
//
//  - 40pt 头像（来自 owner 拼接 GitHub 公开重定向 URL）
//  - star 状态 → chip 行 Stars 徽章：已 star 实心 `star.fill` / 未 star 空心 `star`（v2.1）
//  - 描述 2 行截断
//  - chip 行：Lang → Stars → Forks → archived（如有）→ 场景独有徽章 (badge)
//  - 不渲染 star/unstar 按钮（设计 §3.1.6 决策：交互入口仅在详情页 hero stats 行）
//
//  ────────────────────────────────────────────────────────────────────────────
//  v1.8 修订（2026-06-10, dong4j bug 反馈）：✓ 标记可见性 view 层显式控制
//  ────────────────────────────────────────────────────────────────────────────
//
//  设计意图：「已 star ✓」标记紧贴 fullName 让用户在 **trending / weekly 列表**
//  一眼能认出哪些已 star,无需打开详情 —— 这是 R-01「跨场景标记」设计的核心收益。
//
//  R-01 P0 落地时,实现把 ✓ 渲染条件挂在 `card.isStarred` 上,但 `Repo.asCardData()`
//  直接读 `self.isStarred`,Manage 列表所有 row 来自本地 `repos.is_starred=1` 表
//  → 永远 isStarred=true → **Manage 列表 row 全显 ✓ → 视觉冗余**(Manage 本就是
//  已 star 列表,挂 ✓ 没意义)。
//
//  v1.8 修订:加入参 `showStarredCheckmark: Bool = false`(默认不显)。调用方按
//  场景显式传:
//  - **Manage** (`RepoListView`):不传 → 默认 false → 全部不显 ✓(因为本就已 star)
//  - **Trending** (`TrendingView`):传 `true` → 已 star 的 row 显 ✓
//  - **Weekly** (`WeeklyContentView`):传 `true` → 已 star 的 row 显 ✓
//
//  默认 false 的语义是「除非显式声明,否则不显」—— 安全策略:后续新加场景
//  必须显式决定,避免再次出现「全显 ✓」式的实现疏忽。
//
//  `RepoCardViewData.isStarred` 字段保留(详情页 / 跨页同步可能用),只是 row
//  渲染不再单独以它为唯一条件,而是 `showStarredCheckmark && card.isStarred`
//  双条件 AND。
//
//  ────────────────────────────────────────────────────────────────────────────
//  v1.9 修订（2026-06-10, dong4j「四场景统一 row」遗留 bug 反馈）：Activity 接入完成
//  ────────────────────────────────────────────────────────────────────────────
//
//  R-01 设计意图本就包含「Activity-repo-backed 卡片」（见上面 line 14 替代列表），
//  但 P0 落地时 Activity 全走 `ActivityRowView` 老路径 —— `UnifiedRepoRow` 的
//  `case .activityKind = card.badge` 分支（avatarWithKindBadge 头像角圆角标）
//  一直没真正被消费。
//
//  v1.9 在 `Features/Activity/ActivityView.rowContent(for:)` 按 `item.kind` 派发：
//  - `star` / `repository` / `suggestion`（**纯仓库型**）→ UnifiedRepoRow，
//    视觉与 Manage / Trending / Weekly 100% 一致；
//  - `release` / `announcement` / `following` → 保留 `ActivityRowView`：
//    release 主体是 release name + 未读 chip（与 UnifiedRepoRow「以仓库为主体」
//    语义冲突）；announcement / following 无 `item.repo` 无法构造 RepoCardViewData。
//
//  Activity row 不传 `showStarredCheckmark`（默认 false）—— `ActivityViewModel.filter
//  { $0.isStarred }` 已过滤 100% starred,挂 ✓ 视觉冗余,与 Manage 同策略。
//
//  ────────────────────────────────────────────────────────────────────────────
//  v2.0 修订（2026-06-11, dong4j 反馈）：Activity 右上 RelativeDateBadge 删除
//  ────────────────────────────────────────────────────────────────────────────
//
//  dong4j 体测后判定：Activity 卡片右上角的相对时间戳信息密度低且语义漂移
//  严重 —— `.star` 时戳是 `starredAt`（用户行为）/ `.repository` & `.suggestion`
//  时戳都是 `pushedAt`（仓库代码推送）/ `.release` 走老的 `ActivityRowView`
//  根本不进这里。在 `.all` 视图同框时用户无法分辨「5 分钟前」对应哪种事件。
//
//  v2.0 把 `CardBadge.activityKind(ActivityCategory, Date)` 改为
//  `.activityKind(ActivityCategory)` 删 Date 参数，UnifiedRepoRow 内
//  RelativeDateBadge 整段渲染移除。`.release` / `.announcement` 的时间戳
//  在 `ActivityRowView` 内不动（release name + publishedAt 是该 kind 核心信息）。
//
//  设计反思：原 R-01 v1.2 §3.1.5 表格规划「Activity 卡片：头像 kind icon +
//  右上相对时间」是按 kind 时戳「都是该事件发生时间」想当然的均质假设。
//  落地后才发现 `.repository` / `.suggestion` 都用 `pushedAt`（非用户视角的
//  「事件发生」），且 `.suggestion` 是启发式推荐而非时间事件 —— v2.0 整列删除
//  是承认这个时戳维度不够强一致来支持统一渲染。
//
//  ────────────────────────────────────────────────────────────────────────────
//  v2.1 修订（2026-09-11, dong4j 决策）：绿色 ✓ 标记删除，star 状态改由星星 chip 表达
//  ────────────────────────────────────────────────────────────────────────────
//
//  fullName 右侧的绿色 `checkmark.circle.fill` 不再使用：star 与否改由 chip 行的
//  Stars 徽章直接表达 —— 已 star 实心 `star.fill` 黄，未 star 空心 `star` 用
//  `.primary` 主色（亮色黑描边 / 暗色白描边，见 StarsBadge.starTint）。
//  `card.isStarred` 在各场景已由调用方派生好（Manage 读本地库，DTO 场景走
//  `StarredRegistry.contains`），星星实/空心直接消费该真值，无需场景显式开关，
//  也就不存在 v1.8 时代「Manage 全显 ✓」式的实现疏忽风险。
//
//  `showStarredCheckmark` 参数整体删除（旧路径不留双轨）；原 ✓ 的「已 star」
//  VoiceOver 播报挪到 Stars 徽章上，空心态复用 `list.filter.starStatus.unstarred`。
//

import SwiftUI

/// R-01 统一卡片视图。
///
/// 入参 `RepoCardViewData` 由各场景 ViewModel 通过
/// `Repo.asCardData()` / `StarcatRepoCardDTO.asCardData(registry:badge:)` 适配生成。
struct UnifiedRepoRow: View {

    /// Weekly 期号 chip 的薰衣草紫，#9F80DB。
    ///
    /// 替换 SwiftUI 系统 `.purple`（#BF5AF2 在暗模式下饱和度过高，反差刺眼，
    /// dong4j 2026-06-11 截图反馈）。同色相但降饱和与亮度，保留"紫 =
    /// Weekly 精选"的视觉系统。引用方仅本 file `case .weeklyIssue`（line 230 段）。
    fileprivate static let weeklyChipTint = Color(red: 159 / 255, green: 128 / 255, blue: 219 / 255)

    let card: RepoCardViewData

    /// 是否选中（驱动 RepoRowSurface 视觉变化）。
    let isSelected: Bool

    /// 是否在卡片左上角显示 Pin 状态。只有 Manage 场景注入，避免把本地整理状态
    /// 扩散到 Trending / Weekly / Activity 等共享卡片场景。
    let isPinned: Bool

    /// 语义搜索命中（仅 Manage 场景非 nil；其它场景一律 nil）。
    /// chip 行右侧紧跟 SemanticScoreBadge 显示相似度分数。
    let semanticHit: SemanticSearchHit?

    /// 推荐场景可复用现有本地化格式显示“匹配度 29%”；语义搜索保持原百分比。
    let semanticScoreFormatKey: String?

    /// 是否在头像左上角显示“已加入知识库”角标。
    /// 知识库自身列表会关闭该标记，避免所有行重复同一个无区分度信号。
    let showLibraryBadge: Bool

    /// 是否显示阅读状态标记。知识库浏览器负责索引与分片浏览，不承担阅读进度管理，
    /// 因此会关闭该标记；主窗口等原有场景继续使用默认值。
    let showReadStatusBadge: Bool

    /// 当前仓库是否至少存在一份 AI 摘要。
    /// 默认关闭，只有星标管理列表显式注入，避免 Trending / Weekly 等共享行误显示本地状态。
    let hasAISummary: Bool
    /// 仅管理列表注入已保存的非空正文，不从卡片自行查询持久化层。
    let hasNote: Bool

    /// 右侧 overlay 图标需要的内容安全边界。默认 0，只有 Search Center「全部」
    /// Tab 的来源图标会传入，避免长描述延伸到右侧 overlay 下方。
    let trailingReservedWidth: CGFloat
    /// 持续单选列表共享背景滑动；未提供 namespace 时保留各行独立选中。
    let selectionNamespace: Namespace.ID?
    let linuxDoBadgeSource: LinuxDoBadgeSource
    let xProjectsEvidence: XProjectsRow?
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(AppDependencies.self) private var dependencies

    /// 中栏 Forks 与详情 / Smart Collection 同源：语义蓝。
    private var forkTint: Color {
        StatSemanticColor.fork.resolved(colorScheme: colorScheme)
    }

    /// 探索/活动列表行拿的是接口快照；star/unstar 后读 Registry 会话星标数。
    private var displayedStarsCount: Int {
        dependencies.starredRegistry.displayedStarsCount(base: card.starsCount, ghRepoId: card.ghRepoId)
    }

    init(
        card: RepoCardViewData,
        isSelected: Bool = false,
        isPinned: Bool = false,
        semanticHit: SemanticSearchHit? = nil,
        semanticScoreFormatKey: String? = nil,
        showLibraryBadge: Bool = true,
        showReadStatusBadge: Bool = true,
        hasAISummary: Bool = false,
        hasNote: Bool = false,
        trailingReservedWidth: CGFloat = 0,
        selectionNamespace: Namespace.ID? = nil,
        linuxDoBadgeSource: LinuxDoBadgeSource = .verifiedMembership,
        xProjectsEvidence: XProjectsRow? = nil
    ) {
        self.card = card
        self.isSelected = isSelected
        self.isPinned = isPinned
        self.semanticHit = semanticHit
        self.semanticScoreFormatKey = semanticScoreFormatKey
        self.showLibraryBadge = showLibraryBadge
        self.showReadStatusBadge = showReadStatusBadge
        self.hasAISummary = hasAISummary
        self.hasNote = hasNote
        self.trailingReservedWidth = trailingReservedWidth
        self.selectionNamespace = selectionNamespace
        self.linuxDoBadgeSource = linuxDoBadgeSource
        self.xProjectsEvidence = xProjectsEvidence
    }

    var body: some View {
        RepoRowSurface(isSelected: isSelected, accentColor: accentColor, selectionNamespace: selectionNamespace) {
            HStack(alignment: .center, spacing: 12) {

                // 头像 + 知识库 ❤️ + 「activity kind icon」徽章覆盖（仅 Activity 场景）
                avatarWithKindBadge

                VStack(alignment: .leading, spacing: 5) {

                    // fullName + Fork 徽章（star 状态改由 chip 行 Stars 徽章实/空心表达，v2.1）
                    HStack(spacing: 4) {
                        Text(card.fullName)
                            .font(interfaceScale.font(.body, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                            .help(card.fullName)

                        if card.isFork {
                            // 标题行只表达 Fork 身份；数量仍在底部单独显示。
                            MetaBadge(
                                businessIcon: .forkedRepository,
                                text: "",
                                tint: StatSemanticColor.forked.resolved(colorScheme: colorScheme),
                                iconOnly: true,
                                accessibilityLabel: "repo.fork"
                            )
                            .help(Text("repo.fork"))
                        }

                        if !card.weeklySources.isEmpty {
                            WeeklySourceInlineBadge(
                                sources: card.weeklySources,
                                label: card.weeklySourceLabel
                            )
                            .padding(.leading, 3)
                        }

                        if let metadata = card.inlineMetadata {
                            RepoCardInlineMetadataBadge(metadata: metadata)
                                .padding(.leading, 3)
                        }

                        Spacer(minLength: 8)

                        if let score = card.openSSFScore {
                            OpenSSFScoreBadge(score: score)
                        }

                        // Repo Health 聚合健康度徽章（2026-06-21 接入）。
                        // 位置：紧跟 OpenSSF 之后,与详情页 hero 顺序保持一致。
                        // gate: 缓存未命中(card.healthBadge == nil)→ 不渲染;
                        // Pro 用户权限校验由详情页入口负责,列表行不做 gate。
                        if let health = card.healthBadge {
                            RepoHealthBadge(data: health)
                        }

                        // v2.0（2026-06-11 dong4j 决策）：Activity 卡片右上角 RelativeDateBadge 已删。
                        // 原渲染 `item.createdAt` 在 `.star`(=starredAt) / `.repository` & `.suggestion`
                        // (=pushedAt) 之间语义漂移，`.all` 视图同框时用户分不清「5 分钟前」指 star
                        // 行为还是 repo push；信息密度低 + 语义漂移得不偿失。头像左下 kind icon +
                        // 行内 chip 区已能传达足够信号。`.release` / `.announcement` 走老的
                        // `ActivityRowView`（不进 UnifiedRepoRow）的时间戳保留不动。
                    }
                    .lineLimit(1)

                    if let description = card.description, !description.isEmpty {
                        Text(description)
                            .font(interfaceScale.font(.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // 保留单棵布局树，避免恢复 ViewThatFits 多变体测量带来的滚动开销。
                    // 胶囊按自然宽度紧邻排列，空余宽度只交给末尾 Spacer；状态图标不另起右簇。
                    // clipped 只兜住越界绘制，单行约束负责防止胶囊换行增高。
                    //
                    // 2026-09-11（dong4j 反馈知识库窗口最小宽度下「1/19」被拦腰裁切）：
                    // 胶囊全部 fixedSize，行宽不足时 clipped 会从胶囊中间切断。改成
                    // ViewThatFits 两档：宽裕时全量胶囊；窄栏先丢 forks / AI 摘要这类
                    // 次要信号，保住语言、Stars 与场景元数据（如 RAG 索引进度）完整可读。
                    HStack(spacing: 8) {
                        ViewThatFits(in: .horizontal) {
                            metadataChipCluster(showsSecondaryMetadata: true)
                            metadataChipCluster(showsSecondaryMetadata: false)
                        }
                        Spacer(minLength: 8)
                        if let semanticHit {
                            SemanticScoreBadge(
                                hit: semanticHit,
                                formatKey: semanticScoreFormatKey
                            )
                        }
                        if hasNote {
                            // 与详情页共用系统蓝色表达已有笔记，避免深色卡片上的灰色标识不易辨认。
                            MetaBadge(
                                businessIcon: .notes, text: "", tint: .blue,
                                iconOnly: true, accessibilityLabel: "repo.notes.available"
                            )
                            .help(String.l10n("repo.notes.available"))
                            .transition(.opacity)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hasNote)
                    .lineLimit(1)
                    .clipped()
                }
                // minWidth: 0 允许 HStack 内文字区压缩到可用宽度；否则 chip 固有宽度会撑破卡片。
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, trailingReservedWidth)

                Spacer(minLength: 0)
            }
        }
        .overlay(alignment: .topLeading) {
            if isPinned {
                // Pin 属于整张卡片的排序状态，必须贴卡片左上角；不能复用头像角标，
                // 否则会和头像左上角的“已加入知识库”心形混淆。
                Image(systemName: "pin.fill")
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .accessibilityLabel(Text("repo.card.pinned"))
                    .help("repo.card.pinned")
            }
        }
    }

    // MARK: - 派生属性

    /// accent 颜色：优先 language；nil 时让 RepoRowSurface 用系统色
    private var accentColor: Color? {
        guard let language = card.language, !language.isEmpty else { return nil }
        return LanguageColor.color(for: language)
    }

    /// 头像 + 知识库/Activity 角标。
    ///
    /// 知识库 ❤️ 固定在左上角且不可点击；Activity kind icon 保留右下角，避免两个语义
    /// 抢同一个角。入库/移出操作只在详情页按钮执行，列表 row 仍保持原有选择行为。
    @ViewBuilder
    private var avatarWithKindBadge: some View {
        ZStack(alignment: .bottomTrailing) {
            RemoteAvatar(urlString: RepoAvatarURL.from(owner: card.owner), size: 40)
            if case .activityKind(let category) = card.badge {
                // 角标只在「全部分类」有辨识价值；尺寸刻意压到头像 ~1/4，避免抢 owner 头像。
                // Lucide 资产在 8pt 级别笔画易糊，画布放大约一档做光学补偿。
                BusinessIcon(
                    source: category.iconSource,
                    pointSize: 10 * interfaceScale.multiplier
                )
                .foregroundStyle(.white)
                .padding(2)
                .background(Circle().fill(category.iconColor))
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                    .offset(x: 1, y: 1)
            }
        }
        .overlay(alignment: .topLeading) {
            if showLibraryBadge && card.isInLibrary {
                Image(systemName: "heart.fill")
                    .font(interfaceScale.font(.captionSmall, weight: .bold))
                    .foregroundStyle(Color.fromHex6(0xE11D48))
                    .padding(2)
                    .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                    .offset(x: -2, y: -2)
                    .accessibilityLabel(Text("repo.card.inLibrary"))
                    .help(Text("repo.card.inLibrary"))
            }
        }
    }

    /// 胶囊保持原有顺序与 8pt 间距；长文本在各自宽度上限内截断，不扩展短胶囊的占位。
    ///
    /// `showsSecondaryMetadata == false` 是窄栏降级簇：只去掉 forks / AI 摘要两个
    /// 「同站内到处可见」的次要信号，语言、Stars、RAG 索引进度等身份信息原样保留。
    @ViewBuilder
    private func metadataChipCluster(showsSecondaryMetadata: Bool) -> some View {
        HStack(spacing: 8) {
            if let language = card.language, !language.isEmpty {
                LanguageBadge(language: language, style: .full, maximumWidth: 96 * interfaceScale.multiplier)
            }
            // v2.1：星星实/空心表达 star 状态（原 fullName 右侧绿 ✓ 的替代），
            // VoiceOver 播报也挪到这里；空心态复用列筛选的「未 Star」文案，不加新 key。
            StarsBadge(count: displayedStarsCount, style: .full, isStarred: card.isStarred)
                .accessibilityLabel(Text(card.isStarred
                    ? "repo.card.alreadyStarred"
                    : "list.filter.starStatus.unstarred"))
            if showsSecondaryMetadata {
                MetaBadge(businessIcon: .forkCount, text: card.forksCount.formattedShort, tint: forkTint)
                if hasAISummary {
                    // 与 RAG 仓库选择器复用同一 `sparkles` 语义；只显示图标，完整含义通过
                    // tooltip 与 accessibility label 提供，避免在窄栏挤占 metadata 行。
                    MetaBadge(
                        systemImage: "sparkles",
                        text: "",
                        tint: .accentColor,
                        iconOnly: true,
                        accessibilityLabel: "repo.card.aiSummaryAvailable"
                    )
                    .help("repo.card.aiSummaryAvailable")
                }
            }
            if let metadata = card.footerMetadata {
                RepoCardInlineMetadataBadge(metadata: metadata)
            }
            if card.isArchived {
                // 卡片走 iconOnly：4+ chip 同行下 "Archived" 文字会挤换行。
                // 详情页仍走默认 ArchivedBadge() 保留文字，详见 RepoRowComponents.swift。
                ArchivedBadge(iconOnly: true)
            }
            sceneBadgeChip
            LinuxDoSourceBadge(repoID: card.ghRepoId, source: linuxDoBadgeSource)
            if let evidence = xProjectsEvidence {
                HStack(spacing: 4) {
                    XProjectsMark(pointSize: 10 * interfaceScale.multiplier)
                    let stamp = evidence.publishedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(locale))
                    Text(verbatim: "@\(evidence.authorHandle) · \(stamp)")
                        .truncationMode(.middle)
                }
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .help(Text(verbatim: "@\(evidence.authorHandle) · \(evidence.publishedAt.formatted(.dateTime.locale(locale)))"))
            }
            if showReadStatusBadge,
               card.isStarred,
               let readStatus = card.readStatus,
               readStatus != .read {
                RepoStatusChip(status: readStatus)
            }
        }
        .lineLimit(1)
    }

    /// 场景独有徽章 chip（trending +N / weekly 第 N 期 / activity kind 已在头像）
    @ViewBuilder
    private var sceneBadgeChip: some View {
        switch card.badge {
        case .trendingChange(let change):
            // 与同行 Language / Stars / Forks 统一：captionSmall + 常规字重。
            // 旧实现用 .code(12pt) + semibold，视觉上明显偏大偏粗。
            HStack(spacing: 3) {
                Image(systemName: change >= 0 ? "arrow.up.right" : "arrow.down.right")
                    .font(interfaceScale.font(.captionSmall))
                Text("\(change >= 0 ? "+" : "")\(change.formattedShort)")
                    .font(interfaceScale.font(.captionSmall))
                    .monospacedDigit()
            }
            .foregroundStyle(change >= 0 ? Color.green : Color.red)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                Capsule(style: .continuous)
                    .fill((change >= 0 ? Color.green : Color.red).opacity(0.12))
            }

        case .weeklyIssue(let number):
            // 配色（dong4j 2026-06-11 反馈）：SwiftUI 系统 .purple 在暗模式
            // 下饱和度过高，跟卡片其他低饱和 chip 反差刺眼。换成 #9F80DB
            // 薰衣草紫（同色相但降饱和与亮度），保留"紫 = Weekly 精选"的
            // 视觉系统。两处引用统一走 Self.weeklyChipTint，避免不一致。
            //
            // 注：同文件 SemanticScoreBadge (line 270/275) 仍用 .purple，
            // 视觉行为同源问题，但 dong4j 本次未要求改 —— 留作后续。
            HStack(spacing: 4) {
                Image(systemName: "newspaper")
                    .font(interfaceScale.font(.captionSmall, weight: .semibold))
                Text("# \(number)")
                    .font(interfaceScale.font(.code, weight: .semibold))
            }
            .foregroundStyle(Self.weeklyChipTint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                Capsule(style: .continuous)
                    .fill(Self.weeklyChipTint.opacity(0.12))
            }

        case .activityKind, .none:
            EmptyView()
        }
    }
}

// MARK: - WeeklySourceInlineBadge

private struct WeeklySourceInlineBadge: View {
    let sources: [WeeklySource]
    let label: String?
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: -4) {
                ForEach(Array(sources.prefix(4).enumerated()), id: \.offset) { _, source in
                    sourceIcon(source)
                }
            }
            .fixedSize()
            if let label, !label.isEmpty {
                Text(label)
                    .font(interfaceScale.font(.code, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(Color.secondary.opacity(0.10))
        }
        .frame(maxWidth: 96 * interfaceScale.multiplier, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .help(sources.map(\.presentation.displayName).joined(separator: " / "))
    }

    @ViewBuilder
    private func sourceIcon(_ source: WeeklySource) -> some View {
        if let assetName = source.presentation.assetName {
            Image(assetName)
                .resizable()
                .scaledToFill()
                .frame(width: 16, height: 16)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
        } else {
            Image(systemName: source.presentation.systemImage)
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .background(Circle().fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
        }
    }
}

// MARK: - RepoCardInlineMetadataBadge

private struct RepoCardInlineMetadataBadge: View {
    let metadata: RepoCardInlineMetadata
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: metadata.systemImage)
                .font(interfaceScale.font(.captionSmall, weight: .medium))
                .fixedSize()
            if !metadata.iconOnly {
                // 身份徽章只显示图标；其余长文本单行截断，完整含义保留在 help / VoiceOver。
                Text(verbatim: metadata.text)
                    .font(interfaceScale.font(.captionSmall))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, metadata.iconOnly ? 4 : 5)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(tint.opacity(0.10))
        }
        .frame(maxWidth: metadata.iconOnly ? nil : 96 * interfaceScale.multiplier, alignment: .leading)
        // 外层 fixedSize 消除 maxWidth 带来的空白占位，胶囊仍紧贴文字或图标。
        .fixedSize(horizontal: true, vertical: false)
        .help(metadata.helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: metadata.helpText))
    }

    private var tint: Color {
        switch metadata.tint {
        case .secondary:
            return .secondary
        case .green:
            return .green
        // 身份图标用颜色表达可见性；完整状态也由 tooltip / VoiceOver 提供。
        case .orange:
            return .orange
        case .purple:
            return .purple
        }
    }
}

// MARK: - SemanticScoreBadge

/// 语义搜索命中分数 chip。
///
/// 紫色 capsule + sparkles + 百分比，悬停 tooltip 显示命中原因（reason）。
/// Manage 列表经 `viewModel.semanticHit(for:)` 注入；Search Center 经候选上的
/// `semanticScore` 构造 display-only hit。纯关键词行不传，避免假百分比。
///
/// **2026-06-14 dong4j 改造（A 重标定）**：
/// - 百分数源从原始 cosine `hit.score` 改成重标定后的 `hit.displayScore`，
///   与设置页 75% 阈值滑杆同语义。原始 cosine 在文本 embedding 模型下值域偏移大
///   （0.30 ≈ 完全无关，0.95 ≈ 高度相关），直接 ×100 显示反直觉。
///
/// **2026-06-28 修订（dong4j 截图反馈，star 噪声大）**：
/// 移除 1-4 档文本星号 ★★★★，只保留 ✨ + 96%。tier 字段仍保留在 `SemanticSearchHit` 数据模型
/// 中（未来若需要回退可零成本恢复），UI 层不再消费。
///
/// R-01 §3.1.5 之前定义在 `Features/Home/RepoRowView.swift`，Step 7.2 删除该旧文件后
/// 一并迁移到 UnifiedRepoRow.swift（唯一调用方），保持单一真源。
struct SemanticScoreBadge: View {
    let hit: SemanticSearchHit
    let formatKey: String?
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    init(hit: SemanticSearchHit, formatKey: String? = nil) {
        self.hit = hit
        self.formatKey = formatKey
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(interfaceScale.font(.captionSmall))
            // 与同行 Language / Stars / Forks 统一：captionSmall + 常规字重。
            // 旧实现用 .code + semibold，百分数会明显偏大偏粗。
            Text(scoreText)
                .font(interfaceScale.font(.captionSmall))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(.purple)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(Color.purple.opacity(0.12))
        }
        .frame(maxWidth: 96 * interfaceScale.multiplier, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .help(hit.reason)
    }

    private var scoreText: String {
        let percentage = "\(Int((max(0, min(hit.displayScore, 1)) * 100).rounded()))%"
        guard let formatKey else { return percentage }
        return String(format: String.l10n(formatKey), percentage)
    }
}

// MARK: - OpenSSFScoreBadge

/// OpenSSF Scorecard 行内评分徽章。
///
/// 只展示图标 + 分数，不带说明文字；放在 `full_name` 行最右侧，避免占用 chip 行。
/// 颜色只用于背景/描边表达风险层级，文字保持 `.primary` 遵守浅色主题对比度规则。
///
/// ## v3 修订（2026-06-16, dong4j 反馈）
///
/// 1. **盾牌图标改"镭射"渐变填充**：`checkmark.shield.fill` 用 `Self.iridescentForeground`
///    （粉/紫/蓝/青/薄荷线性渐变）着色，与 Apple Intelligence 同款 iridescent 视觉。
///    数字仍走 `.primary` 保持对比度。
/// 2. **新增 `size` 入参**：`.compact`（列表卡片 9pt 图标 + caption2 数字）与
///    `.regular`（详情页 hero 11pt 图标 + footnote 数字）—— 让卡片和详情页用同一个
///    View 类型，只在尺寸维度做适配，避免两边视觉风格漂移。
struct OpenSSFScoreBadge: View {

    enum Size {
        /// 列表卡片用：9pt 图标 + caption2 数字。
        case compact
        /// 详情页 hero 用：11pt 图标 + footnote 数字。
        case regular
    }

    let score: OpenSSFScoreBadgeData
    let size: Size
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    init(score: OpenSSFScoreBadgeData, size: Size = .compact) {
        self.score = score
        self.size = size
    }

    /// 镭射渐变前景。详情页 fallback 图标也复用同一引用，保证两处视觉一致。
    ///
    /// 取色思路：粉/紫/蓝/青/薄荷绿 = Apple Intelligence 同款 iridescent 色域，
    /// 左上→右下 45° 走向避免与水平 capsule 长轴平行造成视觉单调。
    static let iridescentForeground = LinearGradient(
        colors: [.pink, .purple, .blue, .cyan, .mint],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    private var tint: Color {
        if score.score >= 7.5 { return .green }
        if score.score >= 5 { return .yellow }
        return .red
    }

    private var textFont: Font {
        interfaceScale.font(size == .compact ? .captionSmall : .caption)
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark.shield.fill")
                .font(interfaceScale.font(size == .compact ? .captionSmall : .caption, weight: .semibold))
                .foregroundStyle(Self.iridescentForeground)
            Text(verbatim: score.formattedScore)
                .font(textFont)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tint.opacity(0.13), in: Capsule())
        .overlay {
            Capsule()
                .stroke(tint.opacity(0.32), lineWidth: 0.5)
        }
        .fixedSize(horizontal: true, vertical: false)
        .help("openssf.badge.help")
        .accessibilityLabel(Text("openssf.badge.accessibility"))
        .accessibilityValue(Text(verbatim: score.formattedScore))
    }
}

// MARK: - RepoStatusChip

/// 阅读状态角标（v2，2026-06-12）。
///
/// **设计意图**：在 row chip 行末尾以最小视觉权重传达「这个 starred repo 我还没看 / 正在用」
/// 两个稀有信号。`.read` **不渲染**（默认态，绝大多数 row 都是这个，渲染反而成噪音）。
///
/// **可见性条件**：由调用方（UnifiedRepoRow chip 行）守卫：
/// 1. `card.isStarred == true`（trending/weekly ephemeral row 不显）
/// 2. `card.readStatus != nil`（调用方已显式注入状态信号）
/// 3. `card.readStatus != .read`
///
/// **视觉规格**：
/// - `.unread`：蓝色实心圆点（7pt），与邮件 / RSS "未读"视觉系统一致；不带文字保持紧凑
/// - `.using`：`checkmark.seal.fill` 图标 + accent 色 capsule，文案由 help / VoiceOver 提供
/// - `.read`：EmptyView（不应被调用方传入，但守卫住做兜底）
fileprivate struct RepoStatusChip: View {

    let status: RepoStatus
    @Environment(\.starcatInterfaceScale) private var interfaceScale

    var body: some View {
        switch status {
        case .unread:
            // 圆点 + accessibility label / help 提示。
            // 不挂背景 capsule —— 跟其他 chip（Language / Stars / Forks 带背景）对比成"原子"信号，
            // 视觉上跟 macOS 邮件未读蓝点同语义。
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
                .padding(.horizontal, 3)
                .accessibilityLabel(Text("repo.status.unread"))
                .help(Text("repo.status.unread"))

        case .using:
            // 卡片只保留状态图标，避免本地化文案在窄栏被挤成竖排；Label 保留无障碍语义。
            Label("repo.status.using", systemImage: "checkmark.seal.fill")
                .labelStyle(.iconOnly)
                .font(interfaceScale.font(.captionSmall, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background {
                    Capsule(style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                }
                .fixedSize()
                .accessibilityLabel(Text("repo.status.using"))
                .help(Text("repo.status.using"))

        case .read:
            // 守卫兜底：调用方应该已经过滤掉 .read，这里返回 EmptyView 保持 enum 完备性。
            EmptyView()
        }
    }
}
