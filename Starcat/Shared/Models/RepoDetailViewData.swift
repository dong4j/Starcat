//
//  RepoDetailViewData.swift
//  Starcat
//
//  R-01「三场景共用架构」详情页视图数据（适配层）。
//
//  设计意图（详细设计 §3.2 + §4.5）：
//  - `RepoDetailScaffold` 作为「通用骨架」（Hero header + trailing actions + 翻译浮动
//    + 刷新浮动 + 折叠面板 + README 滚动监听），各场景只需要构造一份本类型 + 一个
//    自己的 `XxxDetailContent` 插槽 view，无需自写 hero / 状态管理 / 浮动按钮。
//  - **没有 DetailSections 配置**（v1.1 dong4j review）：
//    「该不该显示 tags 段」由各 ContentView 内部判断（resolution.isLocalHit），
//    Scaffold 不参与 sections 决策。这是避免「god view」腐烂路径的关键设计。
//

import Foundation

// MARK: - RepoDetailHero

/// 详情页 Hero header 的数据载体。
///
/// 字段层级与 `Repo` / `StarcatRepoCardDTO` 不同：
/// - 这里是 view-ready 数据（`URL?` / `Date?` 已解析），不再让 view 做字符串解析
/// - 包含 `isStarred` 决定 ⭐/☆ chip 视觉
/// - `ghRepoId` 可空：极少数 minimal fallback 场景下没有 repo id（chain 兜底
///   `MinimalRepoSource` 用 owner/name 构造），此时 star chip 应禁用
struct RepoDetailHero: Sendable {

    /// GitHub 数字 id；nil 时禁用 star chip（Minimal fallback 场景）。
    let ghRepoId: Int64?

    /// `owner/repo` 全名（用于显示 + GitHub 跳转）。
    let fullName: String
    let owner: String
    let repo: String

    /// 头像 URL（owner 头像）。
    let avatarURL: URL?

    /// 描述。
    let description: String?

    /// 主要编程语言。
    let language: String?

    /// Stars 数（star 成功后 N4 决策：用 GitHub `/repos` 最新值覆盖）。
    let starsCount: Int

    /// Forks 数。
    let forksCount: Int

    /// Watchers / Subscribers。后端不一定都有，nil 时 UI 不渲染对应 chip。
    let watchersCount: Int?
    let subscribersCount: Int?

    /// Topics 列表（chip 行）。
    let topics: [String]

    /// SPDX license（如 `MIT` / `Apache-2.0`）。
    let licenseSpdx: String?

    /// 时间字段（已解析）。原始 ISO8601 字符串解析失败时为 nil。
    let updatedAt: Date?
    let createdAt: Date?
    let pushedAt: Date?

    let isArchived: Bool
    let isFork: Bool
    let isPrivate: Bool

    /// 当前用户是否已 star（驱动 ⭐/☆ chip 视觉）。
    let isStarred: Bool

    /// GitHub 网页 URL（外链按钮用）。
    let htmlUrl: URL?

    /// homepage URL（如有）。
    let homepage: URL?
}

/// 详情页 repo name 行右侧的轻量 inline 标识。
///
/// Weekly 多来源聚合用 `sources` 展示来源小圆图标 + 短时间/期号标签；发行版聚合详情
/// 用 `systemImage + label` 展示最新发布时间。它刻意保持在 full_name 同行，
/// 不单独占据详情页纵向空间，也不 fork 顶部 header 组件。
struct RepoDetailHeaderSourceBadge: Sendable, Equatable {
    let sources: [WeeklySource]
    let systemImage: String?
    let label: String?
    let url: URL?
    let help: String?

    init(sources: [WeeklySource], label: String?, url: URL? = nil, help: String? = nil) {
        self.sources = sources
        self.systemImage = nil
        self.label = label
        self.url = url
        self.help = help
    }

    init(systemImage: String, label: String, url: URL? = nil, help: String? = nil) {
        self.sources = []
        self.systemImage = systemImage
        self.label = label
        self.url = url
        self.help = help
    }

    var isVisible: Bool {
        !sources.isEmpty || systemImage != nil || label?.isEmpty == false
    }
}

// MARK: - Repo → RepoDetailHero

extension RepoDetailHero {

    /// 从本地 `Repo` 构造 view-ready hero 数据（Manage / Activity-repo-backed 路径）。
    ///
    /// 解析时间字段时容错：上游 `Repo.updatedAt/createdAt/pushedAt` 是 ISO8601 字符串，
    /// 解析失败时回退为 nil（hero UI 已经为 nil 时间字段做了 fallback 渲染）。
    init(repo: Repo) {
        self.ghRepoId = repo.id
        self.fullName = repo.fullName
        self.owner = repo.owner
        self.repo = repo.name
        // 详情 Hero 与列表共享同一条 Kingfisher 缓存键：优先 owner_avatar CDN，
        // 避免列表已加载头像后切详情又走 github.com/{owner}.png 重定向。
        self.avatarURL = repo.ownerAvatar.flatMap(URL.init(string:)) ?? URL(string: RepoAvatarURL.from(owner: repo.owner))
        self.description = repo.description
        self.language = repo.language
        self.starsCount = repo.starsCount
        self.forksCount = repo.forksCount
        self.watchersCount = repo.watchersCount
        self.subscribersCount = repo.subscribersCount
        self.topics = repo.topicsArray
        self.licenseSpdx = repo.license
        self.updatedAt = Self.parseISO8601(repo.updatedAt)
        self.createdAt = Self.parseISO8601(repo.createdAt)
        self.pushedAt = Self.parseISO8601(repo.pushedAt)
        self.isArchived = repo.isArchived
        self.isFork = repo.isFork
        self.isPrivate = repo.isPrivate
        self.isStarred = repo.isStarred
        self.htmlUrl = URL(string: repo.htmlUrl)
        self.homepage = repo.homepage.flatMap { URL(string: $0) }
    }

    /// 从 `StarcatRepoCardDTO` 构造 hero 数据（Trending / Weekly 路径，资源未命中本地）。
    init(dto: StarcatRepoCardDTO, isStarred: Bool) {
        self.ghRepoId = dto.ghRepoId
        self.fullName = dto.fullName
        self.owner = dto.owner
        self.repo = dto.repo
        self.avatarURL = dto.ownerAvatar ?? URL(string: RepoAvatarURL.from(owner: dto.owner))
        self.description = dto.description
        self.language = dto.language
        self.starsCount = dto.stars
        self.forksCount = dto.forks
        self.watchersCount = dto.watchers
        self.subscribersCount = Repo.subscriberCount(fromFeed: dto.subscribers)
        self.topics = dto.topics
        self.licenseSpdx = dto.licenseSpdx
        self.updatedAt = Self.parseISO8601(dto.updatedAt)
        self.createdAt = Self.parseISO8601(dto.createdAt)
        self.pushedAt = Self.parseISO8601(dto.pushedAt)
        self.isArchived = dto.isArchived
        self.isFork = dto.isFork
        self.isPrivate = dto.isPrivate
        self.isStarred = isStarred
        self.htmlUrl = dto.htmlUrl ?? GitHubURLs.repo(owner: dto.owner, repo: dto.repo)
        self.homepage = dto.homepage
    }

    /// ISO8601 字符串 → Date。解析失败返回 nil。
    /// 与 `Repo` 内部时间解析行为对齐——`.withInternetDateTime` 包含 `Z`/offset 处理。
    private static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

// MARK: - RepoDetailAction

/// 详情页右上 trailing actions（按渲染顺序排）。
///
/// 各场景自由组合：
/// - Manage: `[.share, .ai]`
/// - Trending: `[.share, .ai]`
/// - Weekly: `[.weeklyIssue, .share, .ai]`
/// - Activity-repo-backed: `[.share, .ai]`
///
/// 2026-06-26 UI 修订：`.share` 的业务可见性仍由各详情 shell 计算，但展示位置
/// 已迁到 window toolbar；`RepoDetailScaffold` 会跳过 `.share`，只在 hero 内渲染
/// AI / Weekly Issue / custom 等内容级动作。
///
/// **不**在这里加 `.star` —— star/unstar 触发点是 hero stats 行的 ⭐/☆ chip
/// （v1.0 §3.2.3 决策：避免 trailing actions 与 hero chip 双重入口造成混乱）。
///
/// **v1.3 设计修订（详见 docs/3-设计/详细设计/18-三场景共用架构.md §3.2.2 amendment）**：
/// 原设计 `.share(handler: () -> Void)` / `.ai(handler: () -> Void)` 携带 handler 入参，
/// 但实现落地后 handler 是 dead 参数（4 个场景全传 `{}`），且 Scaffold 内部直接渲染
/// 对应默认动作，没有外部注入点。
/// 决策：把 `.share` / `.ai` 修订为无参 case；若需场景特化，用 `.custom` 显式注入。
enum RepoDetailAction: Identifiable {

    /// 分享按钮（→ AI 摘要 + 分享卡）。
    ///
    /// 展示位置由 `RepoListView` 的当前选中 repo toolbar 操作组承载；本 case 只保留
    /// 旧的业务可见性信号。**不带 handler**——分享行为对所有 repo 一致，无场景特化点。
    /// 若未来需要特化（如 Activity-announcement 想跳别处），改用 `.custom` 显式注入。
    case share

    /// AI 摘要 / 对话入口的业务可见性信号。
    ///
    /// 主入口由详情页底部 `RepoAIFloatingOverlay` 承载；附属独立窗口只能从底部
    /// 面板内部派生。**不带 handler**——同 `.share` 决策，AI 行为对所有 repo 一致。
    case ai

    // v2.0（2026-06-16, dong4j 反馈）：原 `.securityScore` 已删除。OpenSSF 入口
    // 从右上 trailing actions 迁移到 hero `full_name` 同行的 inline badge
    // （见 `RepoMetadataHeaderView.OpenSSFInlineBadge`），不再走 trailingActions
    // 注入。4 个 scaffold shell 同步删除了 `.securityScore` 注入语句。

    /// Weekly 场景独有：跳到该期周刊原文。
    case weeklyIssue(number: Int, url: URL)

    /// 自定义 action（场景特化扩展点）。
    ///
    /// 当 `.share` / `.ai` 默认行为不能满足场景需求时（例如 Activity-announcement
    /// 想自定义 share 流程），用本 case 显式注入：handler 闭包定义点击行为，label /
    /// systemImage 决定按钮外观。这才是 handler 入参的合理归属。
    case custom(id: String, label: String, systemImage: String, handler: @MainActor () -> Void)

    var id: String {
        switch self {
        case .share: return "share"
        case .ai: return "ai"
        case .weeklyIssue: return "weeklyIssue"
        case .custom(let id, _, _, _): return "custom-\(id)"
        }
    }
}

// MARK: - ReadmeTranslationContext

/// 翻译浮动按钮的上下文。
///
/// 占位类型 —— 具体字段在 Step 4.3（RepoDetailScaffold 实现）填充。
/// 当前 R-01 范围内只需要类型存在，避免依赖循环：详情页可传 `nil` 表示
/// 不渲染翻译浮动按钮（如 Activity-announcement / release / following）。
///
/// 未来填充内容（参考 `ReadmeTranslationViewModel`）：
/// - `viewModel: ReadmeTranslationViewModel`（VM 由父级注入）
/// - 是否启用翻译 / 当前目标语言 / 错误状态等
struct ReadmeTranslationContext: Sendable {
    /// owner/repo 全名（VM 通过此键查缓存 + 触发翻译）。
    let fullName: String

    /// 占位 init —— 后续 Step 4.3 实现 Scaffold 时按需扩展字段。
    init(fullName: String) {
        self.fullName = fullName
    }
}

// MARK: - RepoDetailViewData

/// 详情页输入给 `RepoDetailScaffold` 的视图数据汇总。
///
/// **不再**有 DetailSections 配置（v1.1 关键决策）：「该不该显示 tags 段」由各
/// ContentView 内部判断 `resolution.isLocalHit` 决定，Scaffold 只渲染 hero / actions
/// / 翻译 / 刷新 / 折叠面板等通用骨架部分。
struct RepoDetailViewData {

    /// Hero header 输入数据。
    let hero: RepoDetailHero

    /// 右上 trailing actions（按显示顺序排）。
    let trailingActions: [RepoDetailAction]

    /// 翻译数据源；nil 时不渲染翻译浮动按钮。
    let translation: ReadmeTranslationContext?

    /// 各场景可选传入的「列表 hint DTO」，给 `RepoResolver` chain 用。
    /// 仅 Trending / Weekly 详情会传非 nil（Manage 详情来自本地 SQLite，不需要 hint）。
    let backendHint: StarcatRepoCardDTO?

    /// repo full_name 同行右侧的来源标识。Weekly 用于展示来源图标和时间短标签。
    let headerSourceBadge: RepoDetailHeaderSourceBadge?

    /// 宿主已负责请求完整资料时，详情头只消费结果，避免重复调用 GitHub。
    let loadsMissingSubscriberCount: Bool
    let xProjectsSource: XProjectsDetailContext?
    /// 稳定宿主可单独交接 Hero 内容。已在外层切换整个详情的场景沿用外层过渡。
    let heroSelectionID: Int64?

    init(
        hero: RepoDetailHero,
        trailingActions: [RepoDetailAction] = [],
        translation: ReadmeTranslationContext? = nil,
        backendHint: StarcatRepoCardDTO? = nil,
        headerSourceBadge: RepoDetailHeaderSourceBadge? = nil,
        loadsMissingSubscriberCount: Bool = true,
        xProjectsSource: XProjectsDetailContext? = nil,
        heroSelectionID: Int64? = nil
    ) {
        self.hero = hero
        self.trailingActions = trailingActions
        self.translation = translation
        self.backendHint = backendHint
        self.headerSourceBadge = headerSourceBadge
        self.loadsMissingSubscriberCount = loadsMissingSubscriberCount
        self.xProjectsSource = xProjectsSource
        self.heroSelectionID = heroSelectionID
    }
}

/// `databaseScopeRevision` 在换库后更新。请求也绑定实际库和会话账号，覆盖切换中的间隙。
struct RepoDetailDatabaseScope: Equatable {
    let revision: UInt64
    let databaseUserID: Int64?
    let authenticatedUserID: Int64?

    @MainActor
    init(_ dependencies: AppDependencies) {
        revision = dependencies.databaseScopeRevision
        databaseUserID = dependencies.database.currentUserId
        authenticatedUserID = dependencies.authSession.state.user?.id
    }

    var isReady: Bool { databaseUserID == authenticatedUserID }
}
