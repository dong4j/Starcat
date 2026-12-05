//
//  MainWindowNavigationDispatcher.swift
//  Starcat
//
//  跨窗口跳转到主窗口的类型化路由，以及只在当前 Sidebar 分类内生效的临时全局筛选快照。
//

import Foundation

/// Toolbar 全局筛选的完整值快照。
///
/// 临时跳转必须提供完整快照，而不是在用户现有筛选上追加一个字段。否则从 RAG 元数据
/// 点击“未 Star”时，用户此前留下的语言或 Health 条件会继续叠加，导致落地列表数量和
/// 点击前看到的统计不一致。`.neutral` 因此是所有跨窗口钻取的明确起点。
struct GlobalRepoFilterState: Equatable {
    var hideArchived: Bool
    var hideForks: Bool
    var statusFilter: RepoStatus?
    var starFilter: RepoStarFilter
    var libraryFilter: RepoLibraryFilter
    var repoLanguageFilter: RepoLanguageFilter
    var globalFilterLanguages: [String]
    var wikiAvailabilityFilter: RepoSignalAvailabilityFilter
    var healthAvailabilityFilter: RepoSignalAvailabilityFilter
    var openSSFAvailabilityFilter: RepoSignalAvailabilityFilter
    var tagAvailabilityFilter: RepoSignalAvailabilityFilter
    var readmeAvailabilityFilter: RepoSignalAvailabilityFilter
    var indexableSourceAvailabilityFilter: RepoSignalAvailabilityFilter
    var ragIndexStateFilter: RepoRAGIndexStateFilter
    var insightsRiskFilter: RepoInsightsRiskFilter
    var licenseFilter: RepoLicenseFilter = .all
    var skillFilter: RepoSkillFilter = .any

    static let neutral = GlobalRepoFilterState(
        hideArchived: false,
        hideForks: false,
        statusFilter: nil,
        starFilter: .all,
        libraryFilter: .all,
        repoLanguageFilter: .all,
        globalFilterLanguages: [],
        wikiAvailabilityFilter: .unknown,
        healthAvailabilityFilter: .unknown,
        openSSFAvailabilityFilter: .unknown,
        tagAvailabilityFilter: .unknown,
        readmeAvailabilityFilter: .unknown,
        indexableSourceAvailabilityFilter: .unknown,
        ragIndexStateFilter: .unknown,
        insightsRiskFilter: .unknown
    )

    /// 这些字段只用于洞察的临时结构化下钻，不进入用户持久 Toolbar 偏好。
    var hasInsightsDrillDownFilters: Bool {
        tagAvailabilityFilter != .unknown
            || readmeAvailabilityFilter != .unknown
            || indexableSourceAvailabilityFilter != .unknown
            || ragIndexStateFilter != .unknown
            || insightsRiskFilter != .unknown
    }

    /// 转换为 Manage 数据库分页实际消费的筛选条件。
    ///
    /// 洞察下钻和 Toolbar 都必须经过同一转换入口，否则新增筛选字段时很容易只更新
    /// 路由或列表的一侧，最终造成卡片数字与落地列表数量不一致。
    func repoListFilters(selectedTagIDs: Set<String>) -> RepoListFilters {
        RepoListFilters(
            hideArchived: hideArchived,
            hideForks: hideForks,
            status: statusFilter,
            star: starFilter,
            library: libraryFilter,
            language: repoLanguageFilter,
            selectedLanguages: Set(globalFilterLanguages),
            license: licenseFilter,
            skill: skillFilter,
            wikiAvailability: wikiAvailabilityFilter,
            healthAvailability: healthAvailabilityFilter,
            openSSFAvailability: openSSFAvailabilityFilter,
            tagAvailability: tagAvailabilityFilter,
            readmeAvailability: readmeAvailabilityFilter,
            indexableSourceAvailability: indexableSourceAvailabilityFilter,
            ragIndexState: ragIndexStateFilter,
            insightsRisk: insightsRiskFilter,
            selectedTagIDs: selectedTagIDs
        )
    }
}

/// 主窗口级一次性路由总线。
///
/// RAG 窗口只发布“去哪里、临时使用哪套筛选”，不直接持有 `HomeView` 的 Sidebar 状态。
/// 请求先保存再激活主窗口，因此主窗口已关闭时也能在重新挂载后补消费。
@MainActor
@Observable
final class MainWindowNavigationDispatcher {
    enum Destination: Equatable {
        case manage(SidebarItem)
        case revealTags
        case globalSearch
        case knowledgeRAGWorkspace
        case agentWorkspace
        case skillWorkspace
        case explore(ExploreMode)
        case dailyRadar(category: String?)
        case resetListPreferences
        /// Widget 没有具体 Release ID 的空态入口打开完整 Release 时间线。
        case releaseTimeline
        /// 收藏趋势 Widget 打开“我的洞察”根页面，不覆盖 Manage 的用户筛选。
        case insights
        /// 状态面板查看同步只定位通知列表，不要求已有具体 thread。
        case githubNotifications
        /// 菜单栏明确选择的审核任务，由主窗口在自己的宿主上打开。
        case statusTask(AppBackgroundTask.ID, accountID: Int64?)
        /// Universal Link 只携带稳定的 owner / repo，不把网页端数据写入本地库。
        case repository(RepositoryDeepLink)
        /// Spotlight 只按稳定 ID 打开当前数据库实体，允许用户已授权索引的 private repository。
        case spotlightRepository(Int64)
        /// Widget Release 行打开现有 Release 时间线，并尽量定位到对应记录。
        case repositoryRelease(RepositoryReleaseDeepLink)
    }

    struct Request: Identifiable, Equatable {
        let id = UUID()
        let destination: Destination
        let temporaryFilters: GlobalRepoFilterState?
        let returnPage: SidebarRootPage?
    }

    private(set) var pendingRequest: Request?
    @ObservationIgnored private let activateMainWindow: () -> Void

    init(activateMainWindow: @escaping () -> Void = { AppDelegate.activateMainWindowIfPossible() }) {
        self.activateMainWindow = activateMainWindow
    }

    /// 重开的主窗口需要先恢复默认页、挂载窗口宿主，再取走请求，避免丢失目标或把搜索挂错窗口。
    func takePendingRequest(whenHomeIsReady isReady: Bool) -> Request? {
        guard isReady else { return nil }
        defer { pendingRequest = nil }
        return pendingRequest
    }

    /// 发布一次主窗口跳转。`temporaryFilters == nil` 表示只导航，不覆盖用户筛选。
    func navigate(
        to destination: Destination,
        temporaryFilters: GlobalRepoFilterState? = nil,
        returnPage: SidebarRootPage? = nil
    ) {
        pendingRequest = Request(
            destination: destination,
            temporaryFilters: temporaryFilters,
            returnPage: returnPage
        )
        activateMainWindow()
    }
}
