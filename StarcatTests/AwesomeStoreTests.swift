//
//  AwesomeStoreTests.swift
//  StarcatTests
//
//  验证 Awesome 三栏共享状态的首次配置和账户切换边界。
//

import Foundation
import Testing
@testable import Starcat

@Suite("Awesome Store")
struct AwesomeStoreTests {

    @Test("批量 Skills 候选映射保留分支和三种日期")
    func batchDiscoveryMappingPreservesMetadata() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let item = AwesomeRepositoryItem(
            id: 42, owner: "example", name: "skills", fullName: "example/skills",
            description: nil, ownerAvatarURL: nil, language: "Swift", stars: 1,
            defaultBranch: "develop", isArchived: false,
            pushedAt: date, updatedAt: date, createdAt: date, evidence: []
        )
        let formatter = ISO8601DateFormatter.shared
        let repo = item.discoveryDTO(dateFormatter: formatter).toEphemeralRepo(isStarred: true)
        #expect(repo.pushedAt == "2023-11-14T22:13:20.000Z")
        #expect(repo.updatedAt == repo.pushedAt)
        #expect(repo.createdAt == repo.pushedAt)
        #expect(repo.defaultBranch == "develop")
        #expect(repo.isStarred)
        #expect(item.discoveryDTO.pushedAt == repo.pushedAt)
    }

    @Test("Awesome 来源管理使用 1180 × 720 三列卡片画布")
    @MainActor
    func sourceManagerUsesThreeColumnCanvas() {
        // 只校验几何契约，不创建窗口或依赖桌面状态。
        let size = AwesomeSourceManagerWindowController.contentSize
        #expect(size.width == 1180)
        #expect(size.height == 720)
    }

    @Test("后台加载不弹来源选择，用户点击才弹出且完成后停止弹出")
    @MainActor
    func firstSetupOnlyCompletesFromDoneAction() async throws {
        let repository = AwesomeStoreRepositoryFake(sources: [Self.source()])
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.loadAwesome()
        #expect(!store.isSourceManagerPresented)

        await store.enterAwesomeFromUserSelection()
        #expect(store.isSourceManagerPresented)

        store.dismissSourceManager()
        await store.enterAwesomeFromUserSelection()
        #expect(store.isSourceManagerPresented)

        try await store.completeSourceSelection([])
        #expect(!store.isSourceManagerPresented)
        #expect(store.hasCompletedSourceSetup)

        await store.enterAwesomeFromUserSelection()
        #expect(!store.isSourceManagerPresented)
    }

    @Test("页面自动加载与分类点击并发时不会吞掉首次来源选择")
    @MainActor
    func concurrentLifecycleLoadKeepsUserPresentationIntent() async throws {
        let repository = AwesomeStoreRepositoryFake(
            sources: [Self.source()],
            setupDelayNanoseconds: 50_000_000
        )
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)

        let userSelection = Task { await store.enterAwesomeFromUserSelection() }
        try await Task.sleep(for: .milliseconds(5))
        await store.loadAwesome()
        await userSelection.value

        #expect(store.isSourceManagerPresented)
    }

    @Test("账户数据库切换立即清除旧账户来源与选择")
    @MainActor
    func accountResetClearsVisibleSnapshot() async {
        let repository = AwesomeStoreRepositoryFake(sources: [Self.source()])
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.loadAwesome()
        store.selectedSourceID = "one"
        store.selectedRepositoryID = 42
        store.resetForAccountChange()

        #expect(store.sources.isEmpty)
        #expect(store.repositories.isEmpty)
        #expect(store.selectedSourceID == nil)
        #expect(store.selectedRepositoryID == nil)
        #expect(!store.hasCompletedSourceSetup)
    }

    @Test("认证后只从本地恢复 Awesome 侧栏数量")
    @MainActor
    func cachedSidebarSourcesRestoreCountWithoutRefreshing() async {
        let source = Self.source(id: "cached", isEnabled: true, githubRepoCount: 37)
        let repository = AwesomeStoreRepositoryFake(sources: [source])
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.restoreCachedSidebarSources()

        #expect(store.allRepositoryCount == 37)
        #expect(await repository.catalogRefreshPolicies().isEmpty)
        #expect(await repository.entryRefreshPolicies().isEmpty)
    }

    @Test("不可用来源不进入侧栏且当前选择回退到全部 Awesome")
    @MainActor
    func unavailableSourceIsNotVisibleOrSelected() async {
        let available = Self.source(id: "available", isEnabled: true, githubRepoCount: 12)
        let unavailable = Self.source(
            id: "unavailable",
            isEnabled: true,
            isAvailable: false,
            githubRepoCount: 0
        )
        let repository = AwesomeStoreRepositoryFake(sources: [available, unavailable])
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)
        store.selectedSourceID = unavailable.id

        await store.loadAwesome()

        #expect(store.enabledSources.map(\.id) == [available.id])
        #expect(store.selectedSourceID == nil)
        #expect(store.allRepositoryCount == 12)
    }

    @Test("快速切换来源时同步更新高亮且旧结果不能覆盖新来源")
    @MainActor
    func rapidSourceSelectionKeepsNewestResult() async throws {
        let first = Self.source(id: "one")
        let second = Self.source(id: "two")
        let repository = AwesomeStoreRepositoryFake(
            sources: [first, second],
            repositoriesBySource: [
                first.id: [Self.repositoryItem(id: 1, source: first)],
                second.id: [Self.repositoryItem(id: 2, source: second)]
            ],
            delaysBySource: [first.id: 150_000_000]
        )
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        store.selectSource(first.id)
        #expect(store.selectedSourceID == first.id)
        store.selectSource(second.id)
        #expect(store.selectedSourceID == second.id)
        try await Task.sleep(for: .milliseconds(250))

        #expect(store.selectedSourceID == second.id)
        #expect(store.repositories.map(\.id) == [2])
    }

    @Test("Awesome Store 首屏只加载二十条并在页尾预取下一页")
    @MainActor
    func repositoryListLoadsIncrementalPages() async {
        let source = Self.source(id: "large", isEnabled: true, githubRepoCount: 95)
        let items = (1 ... 95).map { Self.repositoryItem(id: Int64($0), source: source) }
        let repository = AwesomeStoreRepositoryFake(
            sources: [source],
            repositoriesBySource: [source.id: items]
        )
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        store.selectSource(source.id)
        try? await Task.sleep(for: .milliseconds(20))

        #expect(store.repositories.count == 20)
        #expect(store.repositoryTotalCount == 95)
        #expect(store.hasMoreRepositories)

        await store.loadMoreRepositoriesIfNeeded(currentRepositoryID: 9)
        #expect(store.repositories.count == 20)

        await store.loadMoreRepositoriesIfNeeded(currentRepositoryID: 10)
        #expect(store.repositories.count == 40)
        #expect(store.hasMoreRepositories)

        await store.loadAllRepositoryPages()
        #expect(store.repositories.count == 95)
        #expect(!store.hasMoreRepositories)
    }

    @Test("完整来源加载等待新来源首屏，不沿用旧来源 offset")
    @MainActor
    func completeLoadWaitsForSelectedSource() async throws {
        let old = Self.source(id: "old")
        let current = Self.source(id: "current")
        let values = (1...95).map { Self.repositoryItem(id: Int64($0), source: current) }
        let repository = AwesomeStoreRepositoryFake(sources: [old, current],
            repositoriesBySource: [old.id: [Self.repositoryItem(id: 200, source: old)], current.id: values],
            delaysBySource: [current.id: 20_000_000])
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)
        store.selectSource(old.id)
        await store.loadAllRepositoryPages()
        #expect(store.repositories.map(\.id) == [200])
        store.selectSource(current.id)
        await store.loadAllRepositoryPages()
        #expect(store.repositories.map(\.id) == values.map(\.id))
        #expect(!store.hasMoreRepositories)
        #expect(await repository.catalogRefreshPolicies().isEmpty)
        #expect(await repository.entryRefreshPolicies().isEmpty)
    }

    @Test("搜索合并为一次完整本地读取且命中末页，不触发目录刷新")
    @MainActor
    func searchUsesOneCompleteRead() async {
        let source = Self.source(id: "large", isEnabled: true, githubRepoCount: 95)
        let items = (1...95).map { Self.repositoryItem(id: Int64($0), source: source) }
        let repository = AwesomeStoreRepositoryFake(
            sources: [source], repositoriesBySource: [source.id: items],
            delaysBySource: [source.id: 10_000_000]
        )
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        store.selectSource(source.id)
        async let first: Void = store.loadAllRepositoryPages()
        async let second: Void = store.loadAllRepositoryPages()
        _ = await (first, second)
        let model = AwesomeListModel()
        await model.update(
            identity: AwesomeListIdentity(revision: store.repositoryRevision, sourceID: source.id,
                                          query: AwesomeListQuery(search: "REPO-95")),
            repositories: store.repositories, resources: []
        )
        #expect(model.repositoryIDs == [95])
        #expect(await repository.fullReadCount() == 1)
        #expect(await repository.pageReadCount() == 1)
        #expect(await repository.catalogRefreshPolicies().isEmpty)
        #expect(await repository.entryRefreshPolicies().isEmpty)
    }

    @Test("分类重入复用完整数据与派生分页，搜索清空仅重建四十项窗口")
    @MainActor
    func categoryReentryReusesSessionSnapshot() async {
        let source = Self.source(id: "large", isEnabled: true, githubRepoCount: 95)
        let items = (1...95).map { Self.repositoryItem(id: Int64($0), source: source) }
        let repository = AwesomeStoreRepositoryFake(
            sources: [source], repositoriesBySource: [source.id: items]
        )
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        await store.loadAwesome()
        await store.loadAllRepositoryPages()
        let model = store.listModel
        var identity = AwesomeListIdentity(revision: store.repositoryRevision, sourceID: nil,
                                          query: AwesomeListQuery())
        await model.update(identity: identity, repositories: store.repositories, resources: [])
        model.loadMore()
        let revision = model.projectionRevision
        await store.enterAwesomeFromUserSelection()
        await model.update(identity: identity, repositories: store.repositories, resources: [])
        #expect(store.listModel === model)
        #expect(model.rows.count == 40)
        #expect(model.projectionRevision == revision)
        #expect(store.repositories.count == 95)
        #expect(!store.hasMoreRepositories)

        identity.query.search = "repo-95"
        await model.update(identity: identity, repositories: store.repositories, resources: [])
        #expect(model.repositoryIDs == [95])
        await store.loadAwesome()
        identity.query.search = ""
        await model.update(identity: identity, repositories: store.repositories, resources: [])
        #expect(model.total == 95)
        #expect(model.rows.count == 40)
        #expect(await repository.fullReadCount() == 1)
        #expect(await repository.pageReadCount() == 1)
        #expect(await repository.setupReadCount() == 1)
    }

    @Test("分类点击和页面加载并发时合并本地恢复与自动刷新")
    @MainActor
    func concurrentEntrySharesSessionLoad() async {
        let source = Self.source(isEnabled: true)
        let repository = AwesomeStoreRepositoryFake(
            sources: [source], setupDelayNanoseconds: 30_000_000
        )
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        async let userEntry: Void = store.enterAwesomeFromUserSelection()
        async let lifecycleEntry: Void = store.loadAwesome()
        _ = await (userEntry, lifecycleEntry)
        #expect(await repository.pageReadCount() == 1)
        #expect(await repository.setupReadCount() == 1)
        #expect(await repository.catalogRefreshPolicies() == [.ifStale])
        #expect(await repository.entryRefreshPolicies() == [.ifStale])
        #expect(store.isSourceManagerPresented)
        #expect(!store.isLoading)
    }

    @Test("同来源重选不重读，强制刷新和订阅变更仍重置本地分页")
    @MainActor
    func explicitInvalidationReloadsSessionData() async throws {
        let source = Self.source(isEnabled: true, githubRepoCount: 95)
        let items = (1...95).map { Self.repositoryItem(id: Int64($0), source: source) }
        let repository = AwesomeStoreRepositoryFake(
            sources: [source], repositoriesBySource: [source.id: items]
        )
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        await store.loadAwesome()
        store.selectSource(source.id)
        await store.loadAllRepositoryPages()
        let reads = await repository.pageReadCount()
        store.selectedRepositoryID = 95
        store.selectSource(source.id)
        await store.loadAllRepositoryPages()
        #expect(await repository.pageReadCount() == reads)
        #expect(store.selectedRepositoryID == 95)
        #expect(store.repositories.count == 95)

        await store.refresh()
        #expect(await repository.pageReadCount() == reads + 1)
        #expect(store.repositories.count == 20)
        #expect(store.hasMoreRepositories)
        try await store.updateSourceSelection([])
        #expect(store.selectedSourceID == nil)
        #expect(store.enabledSources.isEmpty)
        #expect(await repository.pageReadCount() == reads + 2)
    }

    @Test("自动刷新发现来源快照变化时使列表失效并校正来源选择")
    @MainActor
    func changedSourceSnapshotInvalidatesSessionData() async {
        let source = Self.source(isEnabled: true)
        let repository = AwesomeStoreRepositoryFake(sources: [source])
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        await store.loadAwesome()
        store.selectSource(source.id)
        await store.loadAllRepositoryPages()
        let reads = await repository.pageReadCount()
        await repository.setNextCatalogSnapshot([Self.source(isEnabled: true, isAvailable: false)])
        await store.loadAwesome()
        #expect(store.selectedSourceID == nil)
        #expect(store.enabledSources.isEmpty)
        #expect(await repository.pageReadCount() == reads + 1)
    }

    @Test("切换账户使未完成的会话恢复和派生结果失效")
    @MainActor
    func accountResetRejectsLateSessionRestore() async throws {
        let source = Self.source(isEnabled: true)
        let repository = AwesomeStoreRepositoryFake(
            sources: [source], setupDelayNanoseconds: 50_000_000
        )
        let store = AwesomeStore(
            repository: repository,
            customSourceService: AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        )
        await store.listModel.update(
            identity: AwesomeListIdentity(revision: 1, sourceID: nil, query: AwesomeListQuery()),
            repositories: [Self.repositoryItem(id: 42, source: source)], resources: []
        )
        let loading = Task { await store.enterAwesomeFromUserSelection() }
        while await repository.setupReadCount() == 0 { await Task.yield() }
        store.resetForAccountChange()
        await loading.value
        #expect(store.sources.isEmpty)
        #expect(store.repositories.isEmpty)
        #expect(store.listModel.identity == nil)
        #expect(store.listModel.rows.isEmpty)
        #expect(!store.isSourceManagerPresented)
        #expect(!store.isLoading)
        #expect(await repository.catalogRefreshPolicies().isEmpty)
        #expect(await repository.pageReadCount() == 0)
        await store.loadAwesome()
        #expect(store.sources.map(\.id) == [source.id])
        #expect(await repository.setupReadCount() == 2)
    }

    @Test("派生结果只展示二十项，分页不重新筛选，查询清空与排序正确")
    @MainActor
    func projectionPaginatesAndResetsSearch() async {
        let source = Self.source()
        let items = (1...95).map { Self.repositoryItem(id: Int64($0), source: source) }
        let model = AwesomeListModel()
        var identity = AwesomeListIdentity(revision: 1, sourceID: nil, query: AwesomeListQuery(sort: .stars))
        await model.update(identity: identity, repositories: items, resources: [Self.resourceItem(source: source)])
        #expect(model.total == 96)
        #expect(model.rows.count == 20)
        #expect(model.repositoryIDs.first == 95)
        model.loadMore()
        #expect(model.rows.count == 40)
        let revision = model.projectionRevision
        await model.update(identity: identity, repositories: items, resources: [])
        #expect(model.projectionRevision == revision)
        #expect(model.rows.count == 40)
        identity.query.search = "no matching project"
        await model.update(identity: identity, repositories: items, resources: [])
        #expect(model.total == 0)
        identity.query.search = ""
        identity.query.sort = .original
        await model.update(identity: identity, repositories: items, resources: [])
        #expect(model.total == 95)
        #expect(model.rows.count == 20)
        #expect(Set(model.rowIndices.values) == Set(0..<20))
    }

    @Test("章节在分页前稳定分组，后台筛选证据变化保留展开范围")
    @MainActor
    func sectionGroupingAndLateFactsKeepThePrefix() async {
        let source = Self.source()
        let items = (1...80).map {
            Self.repositoryItem(id: Int64($0), source: source, sectionPath: [$0.isMultiple(of: 2) ? "B" : "A"], entryOrder: $0)
        }
        let model = AwesomeListModel()
        var identity = AwesomeListIdentity(revision: 1, sourceID: source.id, query: AwesomeListQuery())
        identity.query.options = AwesomeGlobalFilterOptions(
            hideArchived: false, hideForks: false, starFilter: .unstarred, libraryFilter: .all,
            languages: [], wikiFilter: .unknown, healthFilter: .unknown, openSSFFilter: .unknown
        )
        await model.update(identity: identity, repositories: items, resources: [])
        let first = model.rows.map(\.id)
        model.loadMore()
        let expanded = model.rows.map(\.id)
        #expect(expanded.starts(with: first))
        #expect(model.groups.count == 1)
        identity.query.starredIDs = [999]
        await model.update(identity: identity, repositories: items, resources: [])
        #expect(model.rows.map(\.id) == expanded)
        model.loadMore()
        #expect(model.groups.map(\.title) == ["A", "B"])
        #expect(model.rows.map(\.id).starts(with: expanded))
    }

    @Test("后台投影保留章节、资源和仓库事实筛选语义，取消不回填")
    @MainActor
    func projectionRespectsFiltersAndCancellation() async {
        let source = Self.source()
        let items = [Self.repositoryItem(id: 1, source: source),
                     Self.repositoryItem(id: 2, source: source, language: "Rust")]
        let model = AwesomeListModel()
        var identity = AwesomeListIdentity(revision: 1, sourceID: source.id,
                                          query: AwesomeListQuery(section: "Resources"))
        await model.update(identity: identity, repositories: items, resources: [Self.resourceItem(source: source)])
        #expect(model.total == 1)
        #expect(model.repositoryIDs.isEmpty)
        identity.query.section = nil
        identity.query.options = AwesomeGlobalFilterOptions(
            hideArchived: false, hideForks: false, starFilter: .all, libraryFilter: .all,
            languages: ["swift"], wikiFilter: .unknown, healthFilter: .unknown, openSSFFilter: .unknown
        )
        identity.query.skillFilter = .contains
        await model.update(identity: identity, repositories: items, resources: [Self.resourceItem(source: source)],
                           skillPresence: [1: .contains])
        #expect(model.repositoryIDs == [1])
        #expect(model.total == 1)
        model.reset()
        let cancelled = Task {
            await model.update(identity: identity, repositories: items, resources: [])
        }
        cancelled.cancel()
        await cancelled.value
        #expect(model.identity == nil)
    }

    @Test("选中来源只改变中栏计数而侧栏全量计数保持稳定")
    @MainActor
    func selectedSourceKeepsAllRepositoryCountStable() async throws {
        let selected = Self.source(id: "selected", isEnabled: true, githubRepoCount: 130)
        let other = Self.source(id: "other", isEnabled: true, githubRepoCount: 200)
        let repository = AwesomeStoreRepositoryFake(
            sources: [selected, other],
            repositoriesBySource: [
                selected.id: [
                    Self.repositoryItem(id: 1, source: selected),
                    Self.repositoryItem(id: 2, source: selected)
                ],
                other.id: [Self.repositoryItem(id: 3, source: other)]
            ]
        )
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.loadAwesome()
        store.selectSource(selected.id)
        try await Task.sleep(for: .milliseconds(20))

        #expect(store.repositories.count == 2)
        #expect(store.allRepositoryCount == 330)
        #expect(store.currentRepositoryCount == 130)
    }

    @Test("来源总数与中栏同时包含 GitHub 仓库和资源条目")
    @MainActor
    func sourceCountsAndVisibleItemsIncludeResources() async throws {
        let source = Self.source(
            id: "resources",
            isEnabled: true,
            githubRepoCount: 1,
            externalEntryCount: 2,
            resourceEntryCount: 3
        )
        let repository = AwesomeStoreRepositoryFake(
            sources: [source],
            repositoriesBySource: [source.id: [Self.repositoryItem(id: 1, source: source)]],
            resourcesBySource: [source.id: [Self.resourceItem(source: source)]]
        )
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.loadAwesome()
        store.selectSource(source.id)
        try await Task.sleep(for: .milliseconds(20))

        #expect(store.allRepositoryCount == 6)
        #expect(store.currentRepositoryCount == 6)
        #expect(store.repositories.count == 1)
        #expect(store.resources.map(\.title) == ["External resource"])
    }

    @Test("Awesome 多选只切换批量集合而单选才打开详情")
    @MainActor
    func awesomeSelectionPolicyUsesSharedMultiSelectionStore() {
        let source = Self.source()
        let repo = Self.repositoryItem(id: 42, source: source)
        let repository = AwesomeStoreRepositoryFake(sources: [source])
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)
        let multiStore = MultiSelectionStore()

        multiStore.enter()
        AwesomeListSelectionPolicy.select(repo, awesomeStore: store, multiSelectionStore: multiStore)
        #expect(multiStore.contains(ghRepoId: repo.id))
        #expect(store.selectedRepositoryID == nil)

        AwesomeListSelectionPolicy.select(repo, awesomeStore: store, multiSelectionStore: multiStore)
        #expect(!multiStore.contains(ghRepoId: repo.id))

        multiStore.exit()
        AwesomeListSelectionPolicy.select(repo, awesomeStore: store, multiSelectionStore: multiStore)
        #expect(store.selectedRepositoryID == repo.id)
    }

    @Test("Awesome 仓库遵守探索全局筛选")
    func awesomeRepositoriesUseGlobalFilters() {
        let repo = Self.repositoryItem(id: 42, source: Self.source(), language: "Swift")
        let neutralFacts = AwesomeGlobalFilterFacts(
            isStarred: true,
            isInLibrary: true,
            wikiAvailability: true,
            hasHealthData: true,
            hasOpenSSFData: true
        )
        let matchingOptions = AwesomeGlobalFilterOptions(
            hideArchived: true,
            hideForks: true,
            starFilter: .starred,
            libraryFilter: .inLibrary,
            languages: ["swift"],
            wikiFilter: .available,
            healthFilter: .available,
            openSSFFilter: .available
        )

        #expect(AwesomeGlobalFilterPolicy.matches(repo, options: matchingOptions, facts: neutralFacts))

        var licenseOptions = matchingOptions
        licenseOptions.licenseFilter = RepoLicenseFilter(["MIT", "Apache-2.0"])
        #expect(!AwesomeGlobalFilterPolicy.matches(repo, options: licenseOptions, facts: neutralFacts))
        licenseOptions.licenseFilter = RepoLicenseFilter([RepoLicenseFilter.unknownKey])
        #expect(AwesomeGlobalFilterPolicy.matches(repo, options: licenseOptions, facts: neutralFacts))

        let languageMismatch = AwesomeGlobalFilterOptions(
            hideArchived: false,
            hideForks: false,
            starFilter: .all,
            libraryFilter: .all,
            languages: ["Rust"],
            wikiFilter: .unknown,
            healthFilter: .unknown,
            openSSFFilter: .unknown
        )
        #expect(!AwesomeGlobalFilterPolicy.matches(repo, options: languageMismatch, facts: neutralFacts))

        let missingWikiFacts = AwesomeGlobalFilterFacts(
            isStarred: true,
            isInLibrary: true,
            wikiAvailability: nil,
            hasHealthData: true,
            hasOpenSSFData: true
        )
        #expect(!AwesomeGlobalFilterPolicy.matches(repo, options: matchingOptions, facts: missingWikiFacts))
    }

    @Test("进入页面遵守缓存策略而手动刷新强制绕过 TTL")
    @MainActor
    func manualRefreshForcesRepositoryPolicy() async {
        let repository = AwesomeStoreRepositoryFake(sources: [Self.source()])
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.loadAwesome()
        await store.refresh()

        #expect(await repository.catalogRefreshPolicies() == [.ifStale, .force])
        #expect(await repository.entryRefreshPolicies() == [.ifStale, .force])
    }

    @Test("来源管理刷新只强制更新目录")
    @MainActor
    func sourceManagerRefreshDoesNotRefreshEntries() async {
        let repository = AwesomeStoreRepositoryFake(sources: [Self.source()])
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        await store.refreshSourceCatalog()

        #expect(await repository.catalogRefreshPolicies() == [.force])
        #expect(await repository.entryRefreshPolicies().isEmpty)
        #expect(!store.isCatalogRefreshing)
        #expect(store.ogPrefetchGeneration == 1)
    }

    @Test("自定义来源核验后立即启用并进入来源列表")
    @MainActor
    func customSourceIsImmediatelyEnabledAfterValidation() async throws {
        let repository = AwesomeStoreRepositoryFake(sources: [])
        let service = AwesomeCustomSourceService(github: AwesomeStoreGitHubFake(), repository: repository)
        let store = AwesomeStore(repository: repository, customSourceService: service)

        let custom = try await store.addCustomSource(input: "example/awesome-one")

        #expect(store.sources.map(\.id) == [custom.id])
        #expect(store.enabledSources.map(\.id) == [custom.id])
        #expect(store.customSourceParseStates[custom.id] != nil)
    }

    @Test("删除自定义来源同步清理侧栏来源与当前选择")
    @MainActor
    func removingCustomSourceClearsVisibleStoreState() async throws {
        let custom = Self.source(id: "custom:example/list", kind: .custom, isEnabled: true)
        let repository = AwesomeStoreRepositoryFake(sources: [custom])
        let service = AwesomeCustomSourceService(
            github: AwesomeStoreGitHubFake(),
            repository: repository
        )
        let store = AwesomeStore(repository: repository, customSourceService: service)
        await store.loadAwesome()
        store.selectedSourceID = custom.id

        try await store.removeCustomSource(id: custom.id)

        #expect(store.sources.isEmpty)
        #expect(store.enabledSources.isEmpty)
        #expect(store.selectedSourceID == nil)
    }

    @Test("来源选择隐藏零项目内置来源但保留零项目自定义来源")
    @MainActor
    func sourcePickerKeepsZeroRepositoryCustomSources() {
        let available = Self.source(id: "available", githubRepoCount: 12)
        let emptyManaged = Self.source(id: "empty-managed", githubRepoCount: 0)
        let emptyCustom = Self.source(id: "empty-custom", kind: .custom, githubRepoCount: 0)
        let unavailableEnabled = Self.source(
            id: "unavailable-enabled",
            isEnabled: true,
            isAvailable: false,
            githubRepoCount: 0
        )

        let defaultResults = AwesomeSourceManagerSheet.filterSources(
            [emptyManaged, unavailableEnabled, emptyCustom, available],
            query: "",
            languageCode: "zh"
        )
        let searchResults = AwesomeSourceManagerSheet.filterSources(
            [emptyManaged, unavailableEnabled, emptyCustom, available],
            query: "awesome-one",
            languageCode: "zh"
        )

        #expect(defaultResults.map(\.id) == ["unavailable-enabled", "empty-custom", "available"])
        #expect(searchResults.map(\.id) == ["unavailable-enabled", "empty-custom", "available"])
    }

    @Test("来源选择与搜索都将推荐置顶，同组保留目录顺序", arguments: ["", " AWESOME-ONE "])
    @MainActor
    func sourcePickerPrioritizesFeaturedSources(query: String) {
        let sources = [
            Self.source(id: "regular-first", featured: false),
            Self.source(id: "featured-first"),
            Self.source(id: "empty-featured", githubRepoCount: 0),
            Self.source(id: "regular-second", featured: false),
            Self.source(id: "featured-second")
        ]

        let results = AwesomeSourceManagerSheet.filterSources(
            sources,
            query: query,
            languageCode: "zh"
        )

        #expect(results.map(\.id) == ["featured-first", "featured-second", "regular-first", "regular-second"])
    }

    private static func source(
        id: String = "one",
        kind: AwesomeSourceKind = .managed,
        featured: Bool = true,
        isEnabled: Bool = false,
        isAvailable: Bool = true,
        githubRepoCount: Int = 1,
        externalEntryCount: Int = 0,
        resourceEntryCount: Int = 0
    ) -> AwesomeSource {
        AwesomeSource(
            id: id,
            kind: kind,
            displayName: "Awesome One",
            repoFullName: "example/awesome-one",
            repoURL: URL(string: "https://github.com/example/awesome-one")!,
            repoDescription: "GitHub source description",
            imageURL: nil,
            summaryZH: "测试来源",
            summaryEN: "Test source",
            featured: featured,
            sortOrder: 1,
            sourceStars: 9_012,
            sourceForks: 812,
            sourceWatchers: 9_012,
            sourceSubscribers: 73,
            sourceOpenIssues: 28,
            sourceLanguage: "Swift",
            languageBytes: ["Swift": 900, "Shell": 100],
            githubRepoCount: githubRepoCount,
            externalEntryCount: externalEntryCount,
            resourceEntryCount: resourceEntryCount,
            isAvailable: isAvailable,
            isEnabled: isEnabled,
            addedAt: Date(timeIntervalSince1970: 0),
            lastSyncedAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private static func repositoryItem(
        id: Int64,
        source: AwesomeSource,
        language: String? = "Swift",
        sectionPath: [String] = [],
        entryOrder: Int = 0
    ) -> AwesomeRepositoryItem {
        AwesomeRepositoryItem(
            id: id,
            owner: "example",
            name: "repo-\(id)",
            fullName: "example/repo-\(id)",
            description: nil,
            ownerAvatarURL: nil,
            language: language,
            stars: Int(id),
            isArchived: false,
            updatedAt: nil,
            evidence: [AwesomeEntryEvidence(
                source: source,
                entryTitle: "Repo \(id)",
                entryDescription: nil,
                sectionPath: sectionPath,
                entryOrder: entryOrder,
                sourceAnchorURL: nil
            )]
        )
    }

    private static func resourceItem(source: AwesomeSource) -> AwesomeResourceItem {
        AwesomeResourceItem(
            id: "resource:one",
            targetType: .externalResource,
            title: "External resource",
            description: "README evidence",
            url: URL(string: "https://example.com/resource")!,
            evidence: AwesomeEntryEvidence(
                source: source,
                entryTitle: "External resource",
                entryDescription: "README evidence",
                sectionPath: ["Resources"],
                entryOrder: 1,
                sourceAnchorURL: nil
            )
        )
    }
}

private actor AwesomeStoreRepositoryFake: AwesomeRepositoryProtocol {
    private var sourceValues: [AwesomeSource]
    private let repositoriesBySource: [String: [AwesomeRepositoryItem]]
    private let resourcesBySource: [String: [AwesomeResourceItem]]
    private let delaysBySource: [String: UInt64]
    private let setupDelayNanoseconds: UInt64
    private var setupCompleted = false
    private var catalogPolicies: [AwesomeRefreshPolicy] = []
    private var entryPolicies: [AwesomeRefreshPolicy] = []
    private var fullReads = 0
    private var pageReads = 0
    private var setupReads = 0
    private var nextCatalogSnapshot: [AwesomeSource]?

    init(
        sources: [AwesomeSource],
        repositoriesBySource: [String: [AwesomeRepositoryItem]] = [:],
        resourcesBySource: [String: [AwesomeResourceItem]] = [:],
        delaysBySource: [String: UInt64] = [:],
        setupDelayNanoseconds: UInt64 = 0
    ) {
        sourceValues = sources
        self.repositoriesBySource = repositoriesBySource
        self.resourcesBySource = resourcesBySource
        self.delaysBySource = delaysBySource
        self.setupDelayNanoseconds = setupDelayNanoseconds
    }

    func sources() async -> [AwesomeSource] { sourceValues }
    func enabledSources() async -> [AwesomeSource] { sourceValues.filter(\.isEnabled) }
    func repositories(sourceID: String?) async -> [AwesomeRepositoryItem] {
        fullReads += 1
        return await items(sourceID: sourceID)
    }
    private func items(sourceID: String?) async -> [AwesomeRepositoryItem] {
        if let sourceID, let nanoseconds = delaysBySource[sourceID] {
            // 模拟不响应父任务取消的底层读取，验证 Store 自己的代际检查。
            await Task.detached {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }.value
        }
        guard let sourceID else { return repositoriesBySource.values.flatMap { $0 } }
        return repositoriesBySource[sourceID] ?? []
    }
    func repositoryPage(sourceID: String?, limit: Int, offset: Int) async -> AwesomeRepositoryPage {
        pageReads += 1
        let all = await items(sourceID: sourceID)
        let page = Array(all.dropFirst(offset).prefix(limit))
        return AwesomeRepositoryPage(
            repositories: page,
            totalCount: all.count,
            hasMore: offset + page.count < all.count
        )
    }
    func repositorySections(sourceID: String?) async -> [String] { [] }
    func fullReadCount() -> Int { fullReads }
    func pageReadCount() -> Int { pageReads }
    func setupReadCount() -> Int { setupReads }
    func setNextCatalogSnapshot(_ snapshot: [AwesomeSource]) { nextCatalogSnapshot = snapshot }
    func resources(sourceID: String?) async -> [AwesomeResourceItem] {
        guard let sourceID else { return resourcesBySource.values.flatMap { $0 } }
        return resourcesBySource[sourceID] ?? []
    }
    func hasCompletedSourceSetup() async -> Bool {
        setupReads += 1
        if setupDelayNanoseconds > 0 {
            // 模拟不响应父任务取消的数据库读取，稳定覆盖并发加载时序。
            await Task.detached {
                try? await Task.sleep(nanoseconds: self.setupDelayNanoseconds)
            }.value
        }
        return setupCompleted
    }
    func refreshCatalog(policy: AwesomeRefreshPolicy) async throws -> [AwesomeSource] {
        catalogPolicies.append(policy)
        if let snapshot = nextCatalogSnapshot {
            sourceValues = snapshot
            nextCatalogSnapshot = nil
        }
        return sourceValues
    }
    func refreshEnabledEntries(policy: AwesomeRefreshPolicy) async -> [String: String] {
        entryPolicies.append(policy)
        return [:]
    }
    func catalogRefreshPolicies() -> [AwesomeRefreshPolicy] { catalogPolicies }
    func entryRefreshPolicies() -> [AwesomeRefreshPolicy] { entryPolicies }

    func completeSourceSetup(enabledSourceIDs: Set<String>) async throws {
        setupCompleted = true
        applySubscriptions(enabledSourceIDs)
    }

    func updateSubscriptions(enabledSourceIDs: Set<String>) async throws {
        applySubscriptions(enabledSourceIDs)
    }

    func saveCustomSource(_ source: AwesomeSource, entries: [AwesomeEntryDTO]) async throws {
        sourceValues.append(source)
    }

    func saveCustomSource(
        _ source: AwesomeSource,
        entries: [AwesomeEntryDTO],
        parseState: AwesomeCustomSourceParseState
    ) async throws {
        sourceValues.append(source)
    }

    func customSourceParseStates() async -> [AwesomeCustomSourceParseState] { [] }
    func updateCustomSourceParseState(_ state: AwesomeCustomSourceParseState) async throws {}
    func customSourceEntryFullNames(sourceID: String) async -> Set<String> { [] }
    func customSourceEntryCount(sourceID: String) async -> Int { 0 }
    func saveCustomSourceEntries(
        _ entries: [AwesomeEntryDTO],
        sourceID: String,
        parseState: AwesomeCustomSourceParseState
    ) async throws {}
    func completeCustomSourceParsing(
        sourceID: String,
        externalEntryCount: Int,
        parseState: AwesomeCustomSourceParseState
    ) async throws {}

    func removeCustomSource(id: String) async throws {
        sourceValues.removeAll { $0.id == id }
    }

    private func applySubscriptions(_ enabledSourceIDs: Set<String>) {
        sourceValues = sourceValues.map { source in
            AwesomeSource(
                id: source.id,
                kind: source.kind,
                displayName: source.displayName,
                repoFullName: source.repoFullName,
                repoURL: source.repoURL,
                repoDescription: source.repoDescription,
                imageURL: source.imageURL,
                summaryZH: source.summaryZH,
                summaryEN: source.summaryEN,
                featured: source.featured,
                sortOrder: source.sortOrder,
                sourceStars: source.sourceStars,
                sourceForks: source.sourceForks,
                sourceWatchers: source.sourceWatchers,
                sourceSubscribers: source.sourceSubscribers,
                sourceOpenIssues: source.sourceOpenIssues,
                sourceLanguage: source.sourceLanguage,
                languageBytes: source.languageBytes,
                githubRepoCount: source.githubRepoCount,
                externalEntryCount: source.externalEntryCount,
                resourceEntryCount: source.resourceEntryCount,
                isAvailable: source.isAvailable,
                isEnabled: enabledSourceIDs.contains(source.id),
                addedAt: source.addedAt,
                lastSyncedAt: source.lastSyncedAt,
                updatedAt: source.updatedAt
            )
        }
    }
}

private actor AwesomeStoreGitHubFake: AwesomeGitHubClientProtocol {
    func awesomeRepository(owner: String, repo: String) async throws -> GitHubRepoDTO {
        GitHubRepoDTO(
            id: 1,
            name: repo,
            fullName: "\(owner)/\(repo)",
            owner: GitHubUserDTO(id: 1, login: owner, name: nil, avatarUrl: nil),
            description: "Description",
            language: "Swift",
            stargazersCount: 10,
            forksCount: 1,
            watchersCount: 10,
            topics: [],
            license: nil,
            homepage: nil,
            htmlUrl: "https://github.com/\(owner)/\(repo)",
            cloneUrl: nil,
            sshUrl: nil,
            isPrivate: false,
            fork: false,
            archived: false,
            pushedAt: nil,
            createdAt: nil,
            updatedAt: nil,
            openIssuesCount: 0,
            defaultBranch: "main",
            disabled: false,
            isTemplate: false,
            score: nil
        )
    }

    func awesomeReadme(owner: String, repo: String) async throws -> Data {
        Data()
    }
}
