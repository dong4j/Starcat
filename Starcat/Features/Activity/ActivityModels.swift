//
//  ActivityModels.swift
//  Starcat
//
//  Activity 页的轻量领域模型。
//
//  设计约束：
//  - Activity 第一版是“本地聚合页”，不新建数据库表，也不复刻 GitHub Mobile Explore。
//  - Release 类活动直接复用 HOM-47 已落地的 `ReleaseRecord` / `ReleaseTimelineEntry`。
//  - 其它类型先从本地 repo 缓存派生，后续接 Events API 时再补 payload。
//

import Foundation
import SwiftUI

/// Activity 左栏固定分类。
///
/// 分类数量第一版固定，每个分类直接挑选一个 GitHub Linguist 调色板里的颜色作为色点，
/// 不再走"分类 → 语言名 → Devicon SVG"链路。这样可以避免侧边栏出现 Swift / JS / Go
/// 这类语言图标干扰用户对分类语义的判断（dong4j 在 2026-06-05 反馈：分类不应使用语言图标）。
///
/// 选色策略：从 Linguist 颜色表里挑七个高对比度、足够区分的颜色，
/// 与 Tags / Trending / Manage 现有色块共存时不冲突。
enum ActivityCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    /// GitHub Notifications inbox（2026-08-19），不参与「全部」聚合。
    case notification
    case announcement
    case release
    case star
    case repository
    case following
    case suggestion
    /// Undo Star 历史记录（2026-07-05），不参与「全部」聚合计算。
    case undoStar
    case gist

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .all:          return "activity.category.all"
        case .announcement: return "activity.category.announcement"
        case .release:      return "activity.category.release"
        case .star:         return "activity.category.star"
        case .repository:   return "activity.category.repository"
        case .following:    return "activity.category.following"
        case .suggestion:   return "activity.category.suggestion"
        case .undoStar:     return "activity.category.undoStar"
        case .notification: return "activity.category.notification"
        case .gist:         return "activity.category.gist"
        }
    }

    var localizedTitle: String {
        switch self {
        case .all:          return String.l10n("activity.category.all")
        case .announcement: return String.l10n("activity.category.announcement")
        case .release:      return String.l10n("activity.category.release")
        case .star:         return String.l10n("activity.category.star")
        case .repository:   return String.l10n("activity.category.repository")
        case .following:    return String.l10n("activity.category.following")
        case .suggestion:   return String.l10n("activity.category.suggestion")
        case .undoStar:     return String.l10n("activity.category.undoStar")
        case .notification: return String.l10n("activity.category.notification")
        case .gist:         return String.l10n("activity.category.gist")
        }
    }

    /// 分类色点的 hex（取自 GitHub Linguist 调色板）。
    /// 取值思路：同时也是 selection / hover 时整行 accent 的源色。
    var iconColorHex: String {
        switch self {
        case .all:          return "#F05138" // Swift orange-red
        case .announcement: return "#f1e05a" // JavaScript yellow
        case .release:      return "#00ADD8" // Go cyan
        case .star:         return "#41b883" // Vue green
        case .repository:   return "#A97BFF" // Kotlin purple
        case .following:    return "#701516" // Ruby deep red
        case .suggestion:   return "#3178c6" // TypeScript blue
        case .undoStar:     return "#F05138" // Swift orange-red（与 all 同色）
        case .notification: return "#0969da" // GitHub mention blue
        case .gist:         return "#8B86D8"
        }
    }

    /// `iconColorHex` 解析后的 SwiftUI Color；hex 非法时回退到系统强调色。
    var iconColor: Color {
        Color(hex: iconColorHex) ?? .accentColor
    }

    /// 分类对应的业务图标条目；侧栏、MetaBadge 徽标与头像角标共用同一资产。
    /// 发新版复用 releases（火箭），时间线复用 ungrouped（inbox），建议复用 ai（sparkles）。
    /// Gist 复用 codeContext（尖括号）：与同组活动分类同一套 Lucide 线框，并表达代码片段。
    var symbol: BusinessIcon.Symbol {
        switch self {
        case .all:          return .ungrouped
        case .announcement: return .announcement
        case .release:      return .releases
        case .star:         return .stars
        case .repository:   return .groups
        case .following:    return .following
        case .suggestion:   return .ai
        case .undoStar:     return .undoStar
        case .notification: return .notifications
        case .gist:         return .codeContext
        }
    }

    var iconSource: BusinessIcon.Source { .business(symbol) }
}

extension ActivityCategory {
    init(persistedRawValue raw: String) {
        let restored = ActivityCategory(rawValue: raw) ?? .notification
        // `.all` 逻辑继续保留给聚合和测试；它从 Sidebar 隐藏后，旧偏好统一落到时间线。
        self = restored == .all ? .notification : restored
    }

    var persistedRawValue: String {
        rawValue
    }
}

/// Activity 本地聚合分类共用的时间排序。
///
/// 适用：全部 / 公告 / 发新版 / 星标 / 仓库 / 关注 / 建议。
enum ActivityTimeSort: String, CaseIterable, Identifiable, Sendable {
    /// 活动时间从新到旧（各分类默认）。
    case newestFirst
    /// 活动时间从旧到新。
    case oldestFirst

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .newestFirst:
            return String.l10n("activity.sort.newest")
        case .oldestFirst:
            return String.l10n("activity.sort.oldest")
        }
    }

    var titleKey: LocalizedStringKey {
        switch self {
        case .newestFirst:
            return "activity.sort.newest"
        case .oldestFirst:
            return "activity.sort.oldest"
        }
    }

    var iconSource: BusinessIcon.Source {
        .business(.recentUpdate)
    }
}

extension ActivityCategory {
    /// 本地聚合分类顶栏：排序 + 刷新。
    var showsActivityFilterBar: Bool {
        true
    }

    /// 导航副标题的数量单位。
    ///
    /// Activity 里并非所有分类都等价于“仓库”：公告 / 关注是 feed item，
    /// 全部分类也会混入公告、release 等活动项；只有纯仓库型分类用 repo count 文案。
    var usesRepositoryCountSubtitle: Bool {
        switch self {
        case .star, .repository, .suggestion, .undoStar:
            return true
        case .all, .announcement, .release, .following, .notification, .gist:
            return false
        }
    }
}

/// Activity 卡片类型。
enum ActivityKind: String, Sendable {
    case announcement
    case release
    case star
    case repository
    case following
    case suggestion
    case notification
    /// 当前用户自己的 Star / Unstar / Fork。出现在通知时间线，右栏走仓库详情。
    case userRepoActivity
}

/// following 分类卡片专属 payload（PR-2，2026-06-16）。
///
/// 设计动机：`ActivityItem.repo` 类型是完整 `Repo`（map 数据库行），但 GitHub Events
/// API 返回的 `repo.{id,name,url}` 只有 3 个字段，**没法重建完整 Repo**（缺
/// stars / language / topics / ...）。强行造一个 99% 空字段的 Repo 既污染下游
/// `RepoCardViewData` 派生，又会让用户误以为 "已 star/已收藏"。
///
/// 选择：following row 保持 `item.repo = nil`，actor + repo 信息全塞这里；
/// `ActivityRowView.leadingIcon` 在 `following` kind 下读 `actorAvatarURL`
/// 画头像（语义是「关注的人在干啥」，actor 头像比 repo 头像更切题）。
///
/// 未来如果 ActivityViewModel 检测到 `repoId` 命中本地 `repos` 表（用户也 star
/// 过这个 repo），可以填回完整 `item.repo` 让卡片走 UnifiedRepoRow；这是 PR-2.x
/// 优化项，PR-2 本期不做。
struct ActivityFollowingPayload: Equatable, Sendable {

    /// GitHub Event 类型（`"WatchEvent"` / `"ForkEvent"` / ...）。UI / 文案选择依据。
    let eventType: String

    /// 行动者登录名（如 `"torvalds"`）。
    let actorLogin: String

    /// 行动者头像 URL（GitHub `avatar_url`）。可能为 nil（罕见但 schema 允许）。
    let actorAvatarURL: URL?

    /// 事件发生的仓库 full_name（`"torvalds/linux"`）。
    let repoFullName: String

    /// GitHub 仓库数字 id。点击 row 跳转详情页时按 id 走 `RepoResolver` 链路；
    /// 若用户也 star 过这个 repo 则本地命中，否则走 GitHub 回源。
    let repoId: Int64
}

/// announcement 分类专属 payload（PR-3，2026-06-17）。
///
/// `bodyMarkdown` 在 DB 里可能是完整 HTML（blog）或 Markdown（security）；
/// 列表行用 `HTMLTextExtractor` 截摘要，详情页按 `htmlBody` 走 `ReadmeWebView` 或纯文本。
struct ActivityAnnouncementPayload: Equatable, Sendable {
    let source: AnnouncementSource
    let categories: [String]
    let author: String?
    /// blog 来源的完整 HTML 正文（详情 WebView 用）。security 来源为 nil。
    let htmlBody: String?
    let repoName: String?
}

/// 通知 inbox 行 / 详情 payload。人名和摘要只在选中 hydrate 后才有。
/// Codable 供 Issue 总结磁盘快照回放 matchesSource 使用；子模型均已 Codable。
struct ActivityNotificationPayload: Equatable, Codable, Sendable {
    let threadId: String
    let reason: String
    let chip: GitHubNotificationChip
    let subjectType: String
    let subjectNumber: Int?
    let repositoryFullName: String
    /// 时间线事件句用的人（常是最新评论者）。
    let actorLogin: String?
    /// Issue / PR 开帖人。详情「发布了这条」必须用这个，不能用 `actorLogin`。
    let authorLogin: String?
    let authorCreatedAt: Date?
    let excerpt: String?
    let comments: [GitHubNotificationComment]
    let people: [GitHubNotificationPerson]
    /// GitHub `repository.id`，用来查「我的项目」关系；没有时关闭按钮走 owner login 兜底。
    var repositoryId: Int64? = nil
    /// 只有真实 Notifications thread 才能执行已读 / Done；组织 Issue 会话为 false。
    var canMarkDone: Bool = true
    /// Issue / PR 的 `open` / `closed` / `merged`；其它主体为 nil。
    var issueState: String? = nil
    /// GitHub Issue / PR 标签，按仓库里的顺序；没有或尚未 hydrate 时为空。
    var labels: [GitHubNotificationIssueLabel] = []
}

/// 通知时间线里当前用户 Star / Unstar / Fork 的右栏 banner。
struct ActivityUserRepoActivityPayload: Equatable, Sendable {
    let kind: UserRepoActivityKind
}

/// Activity 中栏与右栏共享的展示模型。
///
/// 这里保留 `repo` / `release` 引用，而不是把字段全部摊平成字符串，是因为右侧详情页
/// 需要根据类型展示不同信息；保持原模型能减少重复字段和后续漂移。
struct ActivityItem: Identifiable, Equatable {
    let id: String
    let kind: ActivityKind
    let category: ActivityCategory
    let title: String
    let subtitle: String?
    let body: String?
    let createdAt: Date?
    let htmlURL: URL?
    let repo: Repo?
    let release: ReleaseRecord?
    /// 发行版聚合详情专用：同一个 repo 下已缓存的 Release 列表，按发布时间倒序。
    ///
    /// 其它 Activity kind 保持空数组。把它放在 ActivityItem 上，是为了列表选中后
    /// 详情页首帧无需再做一次 DB 查询；详情 shell 仍会按 repoId 后台刷新最新缓存。
    let releases: [ReleaseRecord]
    let isRead: Bool

    /// following 分类专属（PR-2，2026-06-16）。`kind != .following` 时永远为 nil。
    /// 设计动机详见 `ActivityFollowingPayload` 文档注释。
    ///
    /// **默认值 nil 的目的**：让现有 5 个 builder 的 memberwise init 调用方
    /// 不必逐个补 `following: nil`，新增字段对 PR-2 之前的代码透明。
    var following: ActivityFollowingPayload? = nil

    /// announcement 分类专属（PR-3，2026-06-17）。`kind != .announcement` 时永远为 nil。
    var announcement: ActivityAnnouncementPayload? = nil
    /// 通知 inbox 专属。`kind != .notification` 时永远为 nil。
    var notification: ActivityNotificationPayload? = nil
    /// 账本行专属。`kind != .userRepoActivity` 时永远为 nil。
    var userRepoActivity: ActivityUserRepoActivityPayload? = nil

    /// 行 / 详情头部 accent 配色：
    /// - 若卡片关联到具体 repo 且 repo 有主语言，复用语言色，维持与 RepoRowView 一致的视觉
    /// - 否则回退到分类自身的色点
    /// 返回 `Color` 而不是语言名，避免每个调用点再绕一次 `LanguageColor.color(for:)`，
    /// 也让"分类色"与"语言色"在调用点完全等价。
    var accentColor: Color {
        if let language = repo?.language, !language.isEmpty {
            return LanguageColor.color(for: language)
        }
        return category.iconColor
    }
}
