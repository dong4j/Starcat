//
//  ExploreModels.swift
//  Starcat
//
//  探索页的 UI 领域模型。
//
//  设计约束：
//  - `SidebarRootPage.trending` 暂时保留为内部路由，避免一次性改动历史入口和持久化；
//  - ExploreMode 表达用户可见的二级模块：发现 / 趋势 / 热门 / 新发布 / 周刊 / Awesome；
//  - sort 选项按模块收敛在这里，保证中栏筛选栏和 API query 不分叉。
//

import SwiftUI

/// 探索页二级模块。
enum ExploreMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case recommendations
    case discover
    case trending
    case popular
    case newReleases
    case xProjects
    case weekly
    case awesome

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .recommendations: return "recommendations.daily.navigationTitle.short"
        case .discover: return "explore.mode.discover"
        case .trending: return "explore.mode.trending"
        case .popular: return "explore.mode.popular"
        case .newReleases: return "explore.mode.newReleases"
        case .xProjects: return "explore.mode.xProjects"
        case .weekly: return "explore.mode.weekly"
        case .awesome: return "explore.mode.awesome"
        }
    }

    var localizedTitle: String {
        switch self {
        case .recommendations: return String.l10n("recommendations.daily.navigationTitle.short")
        case .discover: return String.l10n("explore.mode.discover")
        case .trending: return String.l10n("explore.mode.trending")
        case .popular: return String.l10n("explore.mode.popular")
        case .newReleases: return String.l10n("explore.mode.newReleases")
        case .xProjects: return String.l10n("explore.mode.xProjects")
        case .weekly: return String.l10n("explore.mode.weekly")
        case .awesome: return String.l10n("explore.mode.awesome")
        }
    }

    var businessIcon: BusinessIcon.Symbol {
        switch self {
        case .recommendations: return .recommendations
        case .discover: return .discovery
        case .trending: return .trending
        case .popular: return .popular
        case .newReleases: return .releases
        case .xProjects: return .atSign
        case .weekly: return .weekly
        case .awesome: return .curatedCollection
        }
    }

    /// Explore 顶层模式的轻量语义色。下钻后的 topics / platforms 没有后端颜色字段，
    /// 不在这里强行扩展，避免探索侧栏变成装饰性彩色列表。
    ///
    /// Awesome 不用 `.purple`：发现已经占用紫色，侧栏两行叠在一起会读成同一入口。
    var sidebarIconColor: Color {
        switch self {
        case .recommendations: return .blue
        case .discover:    return .purple
        case .trending:    return .blue
        case .popular:     return .orange
        case .newReleases: return .cyan
        case .xProjects:    return .primary
        case .weekly:      return .green
        case .awesome:     return .pink
        }
    }

    /// 「全部 Awesome」聚合行：和顶层 Awesome 同属精选清单，但不能复用分类色 / 发现色。
    static var awesomeAllSourcesIconColor: Color { .teal }

    var usesDiscoveryAPI: Bool {
        switch self {
        case .discover, .popular, .newReleases:
            return true
        case .recommendations, .trending, .xProjects, .weekly, .awesome:
            return false
        }
    }

    /// Starcat 正式 discovery 服务只承载发现 / 热门 / 新发布。
    /// 趋势继续走 starcat-trending-api，不能映射到 discovery-api 的候选 trending。
    var discoveryListMode: DiscoveryListMode? {
        switch self {
        case .recommendations: return nil
        case .discover: return .discover
        case .trending: return nil
        case .popular: return .popular
        case .newReleases: return .newReleases
        case .xProjects: return nil
        case .weekly: return nil
        case .awesome: return nil
        }
    }
}

/// 探索中栏标题的三级导航展示模型。
///
/// 这里集中处理各模式不同的三级筛选来源，避免标题与副标题分别猜测当前筛选状态。
/// 固定 topic code 使用客户端 i18n；后端动态扩展的 topic / platform 则保留服务端 label。
struct ExploreNavigationPresentation: Equatable {
    let thirdLevelTitle: String
    let isFiltered: Bool

    static func make(
        mode: ExploreMode,
        discoverySource: DiscoverySource = .catalog,
        linuxDoLanguage: String? = nil,
        trendingLanguage: TrendingLanguage,
        discoveryLanguage: String?,
        discoveryTopic: String?,
        discoveryPlatform: String?,
        weeklyLanguage: String?,
        awesomeSourceName: String? = nil,
        topics: [DiscoveryTopicDTO],
        platforms: [DiscoveryPlatformDTO]
    ) -> ExploreNavigationPresentation {
        switch mode {
        case .recommendations:
            return ExploreNavigationPresentation(thirdLevelTitle: String.l10n("recommendations.history.all"), isFiltered: false)
        case .discover:
            // Linux.do 是 Discover 下的独立来源，不继承普通目录的 topic / platform
            // 面包屑和“已筛选”语义。
            if discoverySource == .linuxDo {
                let language = TrendingLanguage(linuxDoLanguage ?? "")
                return ExploreNavigationPresentation(
                    thirdLevelTitle: language.rawValue.isEmpty ? "Linux.do" : "Linux.do › \(language.localizedDisplayName)",
                    isFiltered: !language.rawValue.isEmpty
                )
            }
            let topicTitle = discoveryTopic.map { code in
                localizedTopicTitle(
                    code: code,
                    fallback: topics.first { $0.code == code }?.label ?? code
                )
            }
            let platformTitle = discoveryPlatform.map { code in
                platforms.first { $0.code == code }?.label ?? code
            }
            let activeTitles = [topicTitle, platformTitle].compactMap { $0 }
            return ExploreNavigationPresentation(
                thirdLevelTitle: activeTitles.isEmpty
                    ? String.l10n("explore.allCategories")
                    : activeTitles.joined(separator: " · "),
                isFiltered: !activeTitles.isEmpty
            )
        case .trending:
            return ExploreNavigationPresentation(
                thirdLevelTitle: trendingLanguage.localizedDisplayName,
                isFiltered: !trendingLanguage.rawValue.isEmpty
            )
        case .popular, .newReleases:
            let language = TrendingLanguage(discoveryLanguage ?? "")
            return ExploreNavigationPresentation(
                thirdLevelTitle: language.localizedDisplayName,
                isFiltered: !language.rawValue.isEmpty
            )
        case .weekly:
            let language = TrendingLanguage(weeklyLanguage ?? "")
            return ExploreNavigationPresentation(
                thirdLevelTitle: language.localizedDisplayName,
                isFiltered: !language.rawValue.isEmpty
            )
        case .xProjects:
            return ExploreNavigationPresentation(thirdLevelTitle: String.l10n("general.all"), isFiltered: false)
        case .awesome:
            return ExploreNavigationPresentation(
                thirdLevelTitle: awesomeSourceName ?? String.l10n("awesome.sidebar.all"),
                isFiltered: awesomeSourceName != nil
            )
        }
    }

    static func localizedTopicTitle(code: String, fallback: String) -> String {
        let key: String?
        switch code {
        case "ai": key = "explore.topic.ai"
        case "privacy": key = "explore.topic.privacy"
        case "networking": key = "explore.topic.networking"
        case "media": key = "explore.topic.media"
        case "social": key = "explore.topic.social"
        case "reading": key = "explore.topic.reading"
        case "tools": key = "explore.topic.tools"
        default: key = nil
        }
        return key.map(String.l10n) ?? fallback
    }
}

/// 发现 / 热门 / 新发布中栏筛选栏的排序选项。
enum ExploreSortOption: String, CaseIterable, Identifiable, Hashable, Sendable {
    case recommended
    case popular
    case stars
    case starsAscending
    case activity
    case release
    case releaseDate
    case releaseDateAscending
    case updated
    case updatedAscending
    case created
    case createdAscending
    case nameAsc
    case nameDesc

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .recommended: return "explore.sort.recommended"
        case .popular: return "explore.sort.popular"
        case .stars: return "explore.sort.stars"
        case .starsAscending: return "explore.sort.starsAscending"
        case .activity: return "explore.sort.activity"
        case .release: return "explore.sort.release"
        case .releaseDate: return "explore.sort.releaseDate"
        case .releaseDateAscending: return "explore.sort.releaseDateAscending"
        case .updated: return "explore.sort.updated"
        case .updatedAscending: return "explore.sort.updatedAscending"
        case .created: return "explore.sort.created"
        case .createdAscending: return "explore.sort.createdAscending"
        case .nameAsc: return "explore.sort.nameAsc"
        case .nameDesc: return "explore.sort.nameDesc"
        }
    }

    /// 排序图标来源；原先推荐/热门/发布共用 sparkles，现按语义拆分（推荐 thumbs-up、热门 flame、发布 rocket）。
    var iconSource: BusinessIcon.Source {
        switch self {
        case .recommended:
            return .business(.thumbsUp)
        case .popular:
            return .business(.popular)
        case .release:
            return .business(.releases)
        case .stars:
            return .business(.stars)
        case .starsAscending:
            return .business(.stars)
        case .activity:
            return .business(.trending)
        case .releaseDate, .releaseDateAscending:
            return .business(.tags)
        case .updated, .updatedAscending:
            return .business(.recentUpdate)
        case .created, .createdAscending:
            return self == .created ? .business(.calendarPlus) : .business(.calendarDays)
        case .nameAsc:
            return .business(.sortAZ)
        case .nameDesc:
            return .business(.sortZA)
        }
    }

    var isModeSpecificSort: Bool {
        switch self {
        case .releaseDate:
            return true
        case .activity, .releaseDateAscending:
            return true
        case .recommended, .popular, .release, .stars, .starsAscending,
             .updated, .updatedAscending, .created, .createdAscending, .nameAsc, .nameDesc:
            return false
        }
    }

    /// 传给 starcat-discovery-api 的 query 值。nil 表示使用后端默认排序。
    var apiValue: String? {
        switch self {
        case .recommended, .popular, .release:
            return nil
        case .stars:
            return "stars"
        case .starsAscending:
            return "stars_asc"
        case .activity:
            return "activity"
        case .updated:
            return "updated_desc"
        case .updatedAscending:
            return "updated_asc"
        case .created:
            return "created_desc"
        case .createdAscending:
            return "created_asc"
        case .nameAsc:
            return "name_asc"
        case .nameDesc:
            return "name_desc"
        case .releaseDate:
            return "release_desc"
        case .releaseDateAscending:
            return "release_asc"
        }
    }

    static func options(for mode: ExploreMode) -> [ExploreSortOption] {
        switch mode {
        case .discover:
            return commonOptions(defaultOption: .recommended)
        case .popular:
            return commonOptions(defaultOption: .popular)
        case .newReleases:
            return commonOptions(defaultOption: .release)
        case .recommendations, .trending, .xProjects, .weekly, .awesome:
            return []
        }
    }

    private static func commonOptions(defaultOption: ExploreSortOption?) -> [ExploreSortOption] {
        let common: [ExploreSortOption] = [
            .stars,
            .starsAscending,
            .updated,
            .updatedAscending,
            .created,
            .createdAscending,
            .nameAsc,
            .nameDesc
        ]
        if let defaultOption {
            return [defaultOption] + common
        }
        return common
    }

    static func defaultOption(for mode: ExploreMode) -> ExploreSortOption {
        options(for: mode).first ?? .recommended
    }

    func normalized(for mode: ExploreMode) -> ExploreSortOption {
        let options = Self.options(for: mode)
        return options.contains(self) ? self : Self.defaultOption(for: mode)
    }
}
