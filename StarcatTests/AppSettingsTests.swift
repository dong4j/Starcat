//
//  AppSettingsTests.swift
//  StarcatTests
//
//  验证 AppSettings 偏好持久化逻辑。
//  用 UserDefaults(suiteName:) 隔离测试，不污染共享 .standard。
//

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Starcat

@MainActor
@Suite("AppSettings")
struct AppSettingsTests {

    @Test("探索内容默认全开，持久化后保留选择，重置列表不清除长期偏好")
    func exploreContentPreferencesPersistIndependently() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.exploreCatalogPreferences.visibleGroupIDs == ExploreCatalogPreferences.groupIDs)
        var preferences = ExploreCatalogPreferences()
        preferences.hiddenModes = ["discover", "awesome"]
        preferences.hiddenDiscoverTopics = ["ai"]
        preferences.hiddenDiscoverPlatforms = ["macos"]
        preferences.hiddenWeeklySources = ["weekly", "zread"]
        preferences.hiddenDailyRadarCategories = ["ai-cli"]
        settings.exploreCatalogPreferences = preferences
        let restored = AppSettings(defaults: defaults)
        #expect(restored.exploreCatalogPreferences == preferences)
        restored.resetListPreferences(login: "dong4j")
        #expect(restored.exploreCatalogPreferences == preferences)
        #expect(preferences.isGroupEnabled("linuxDo"), "Linux.do 不继承普通发现的显隐")
        #expect(!preferences.isGroupEnabled("discover"))
        #expect(!preferences.isGroupEnabled("awesome"))
        #expect(preferences.visibleDailyRadarCategories([
            .init(id: "ai-cli", title: "AI CLI", period: "daily"),
            .init(id: "ai-agents", title: "AI Agents", period: "daily")
        ]).map(\.id) == ["ai-agents"])
        #expect(preferences.weeklyQuerySources(availableCodes: ["weekly", "discovery", "new-source"]) == ["discovery", "new-source"])
    }

    @Test("探索偏好损坏时恢复默认；全分类被隐藏时至少保留发现")
    func invalidExploreContentPreferencesFallBack() {
        let defaults = makeIsolatedDefaults()
        defaults.set(Data("invalid".utf8), forKey: AppSettings.Keys.exploreCatalogPreferences)
        #expect(AppSettings(defaults: defaults).exploreCatalogPreferences == ExploreCatalogPreferences())
        let preferences = ExploreCatalogPreferences(hiddenModes: Set(ExploreCatalogPreferences.groupIDs))
        #expect(preferences.visibleGroupIDs == ["discover"])
        #expect(ExploreCatalogPreferences().weeklyQuerySources(availableCodes: ["weekly"]) == nil)
    }

    @Test("推荐历史在默认及持久化隐藏设置下始终可进入", arguments: [
        Set<String>(),
        Set(["discover"]),
        Set(ExploreCatalogPreferences.groupIDs + ["recommendations"])
    ])
    func recommendationHistoryNavigationStaysEnabled(hiddenModes: Set<String>) throws {
        let preferences = ExploreCatalogPreferences(hiddenModes: hiddenModes)
        let restored = try JSONDecoder().decode(
            ExploreCatalogPreferences.self, from: JSONEncoder().encode(preferences)
        )

        // HomeView 点击和恢复导航均用此校验；固定历史入口不能被回退到其它目录。
        #expect(preferences.isGroupEnabled(ExploreMode.recommendations.rawValue))
        #expect(restored.isGroupEnabled(ExploreMode.recommendations.rawValue))
        #expect(!ExploreCatalogPreferences.groupIDs.contains(ExploreMode.recommendations.rawValue))
        #expect(restored.hiddenModes == hiddenModes)
        #expect(!restored.isGroupEnabled("unknown-group"))
    }

    @Test("新增每日热点偏好后仍保留旧版保存的隐藏分类和来源")
    func legacyExplorePreferencesKeepSelections() {
        let defaults = makeIsolatedDefaults()
        defaults.set(
            #"{"hiddenModes":["weekly"],"hiddenDiscoverTopics":["ai"],"hiddenDiscoverPlatforms":["macos"],"hiddenWeeklySources":["zread"]}"#,
            forKey: AppSettings.Keys.exploreCatalogPreferences
        )

        let settings = AppSettings(defaults: defaults)
        #expect(settings.exploreCatalogPreferences.hiddenModes == ["weekly"])
        #expect(settings.exploreCatalogPreferences.hiddenDiscoverTopics == ["ai"])
        #expect(settings.exploreCatalogPreferences.hiddenDiscoverPlatforms == ["macos"])
        #expect(settings.exploreCatalogPreferences.hiddenWeeklySources == ["zread"])
        #expect(settings.exploreCatalogPreferences.hiddenDailyRadarCategories.isEmpty)

        settings.exploreCatalogPreferences.hiddenDailyRadarCategories = ["ai-cli"]
        let restored = AppSettings(defaults: defaults)
        #expect(restored.exploreCatalogPreferences == settings.exploreCatalogPreferences)
    }

    /// 给每个测试一个独立 suite 名，避免相互污染。
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "test.starcat.appsettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("决策引擎:首次升级迁移 Jev POC 开关且后续只读新配置")
    func migratesLegacyJevDecisionSettingsOnce() {
        let defaults = makeIsolatedDefaults()
        defaults.set(true, forKey: "settings.labs.typesafe.enabled.v1")
        defaults.set(true, forKey: "settings.labs.typesafe.grouping.v1")
        defaults.set(false, forKey: "settings.labs.typesafe.tags.v1")

        let migrated = AppSettings(defaults: defaults)
        #expect(migrated.decisionEngineEnabled)
        #expect(migrated.decisionEngineID == .jev)
        #expect(migrated.decisionGroupingSuggestionsEnabled)
        #expect(!migrated.decisionTagSuggestionsEnabled)

        migrated.decisionEngineID = .laya
        migrated.decisionEngineEnabled = false
        // legacy 值仍留在磁盘也不能在下一次启动覆盖用户的新选择。
        defaults.set(true, forKey: "settings.labs.typesafe.enabled.v1")
        let reloaded = AppSettings(defaults: defaults)
        #expect(!reloaded.decisionEngineEnabled)
        #expect(reloaded.decisionEngineID == .laya)
    }

    @Test("决策引擎:新安装默认关闭并选择 Jev")
    func decisionEngineDefaults() {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        #expect(!settings.decisionEngineEnabled)
        #expect(!settings.decisionHTTPServiceEnabled)
        #expect(settings.decisionEngineID == .jev)
        #expect(!settings.decisionGroupingSuggestionsEnabled)
        #expect(!settings.decisionTagSuggestionsEnabled)
        #expect(!settings.decisionSearchRoutingEnabled)
    }

    @Test("决策引擎：HTTP 开关独立持久化并重置为关闭")
    func decisionHTTPServicePersistsAndResetsIndependently() throws {
        let defaults = makeIsolatedDefaults()
        let keychain = InMemoryKeychain()
        let settings = AppSettings(defaults: defaults, keychain: keychain)

        settings.decisionHTTPServiceEnabled = true
        let restored = AppSettings(defaults: defaults, keychain: keychain)
        #expect(restored.decisionHTTPServiceEnabled)
        #expect(!restored.decisionEngineEnabled)

        try settings.resetToDefaults()
        #expect(!settings.decisionHTTPServiceEnabled)
        #expect(!AppSettings(defaults: defaults, keychain: keychain).decisionHTTPServiceEnabled)
    }

    @Test("决策引擎:搜索分流独立持久化且重置回默认关闭")
    func decisionSearchRoutingPersistsAndResetsIndependently() throws {
        let defaults = makeIsolatedDefaults()
        let keychain = InMemoryKeychain()
        let settings = AppSettings(defaults: defaults, keychain: keychain)

        settings.decisionSearchRoutingEnabled = true
        let restored = AppSettings(defaults: defaults, keychain: keychain)
        #expect(restored.decisionSearchRoutingEnabled)
        #expect(!restored.decisionGroupingSuggestionsEnabled)
        #expect(!restored.decisionTagSuggestionsEnabled)

        try settings.resetToDefaults()
        #expect(!settings.decisionSearchRoutingEnabled)
        #expect(!AppSettings(defaults: defaults, keychain: keychain).decisionSearchRoutingEnabled)
    }

    // R-01 §3.1.1（2026-06-10 P1）：RepoListDensity 枚举 + AppSettings.listDensity
    // 属性已彻底删除。原 defaultDensity / densityPersists / invalidValueFallsBack
    // 三个测试随之失效（之前为保签名稳定保留单 case 是「自留技术债」，现在所有
    // row / skeleton 视图直接用 card 密度）。

    @Test("Linguist 语言目录: alias 映射到官方语言名")
    func linguistCatalogCanonicalizesAliases() {
        #expect(LinguistLanguageCatalog.canonicalName(for: "js") == "JavaScript")
        #expect(LinguistLanguageCatalog.search("ts").contains("TypeScript"))
    }

    @Test("Linguist 语言目录: 非法输入不会产生候选")
    func linguistCatalogRejectsUnknownLanguage() {
        #expect(LinguistLanguageCatalog.canonicalName(for: "not-a-real-language") == nil)
        #expect(LinguistLanguageCatalog.search("not-a-real-language").isEmpty)
    }

    @Test("Pro: 默认非 Pro，设置后重新读取应保留")
    func proStatusPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        #expect(s1.isProUser == false)

        s1.updateProEntitlementMirror(isPro: true)

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.isProUser == true)
    }

    @Test("README 字号偏移: 持久化并钳制范围")
    func readmeFontSizeAdjustmentPersistsAndClamps() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)

        s1.readmeFontSizeAdjustment = 3
        #expect(AppSettings(defaults: defaults).readmeFontSizeAdjustment == 3)

        defaults.set(99, forKey: AppSettings.Keys.readmeFontSizeAdjustment)
        #expect(AppSettings(defaults: defaults).readmeFontSizeAdjustment == AppSettings.readmeFontSizeAdjustmentRange.upperBound)

        defaults.set(-99, forKey: AppSettings.Keys.readmeFontSizeAdjustment)
        #expect(AppSettings(defaults: defaults).readmeFontSizeAdjustment == AppSettings.readmeFontSizeAdjustmentRange.lowerBound)
    }

    @Test("本机恢复出厂: 重置配置并清空本机凭据")
    func resetToDefaultsClearsLocalPreferencesAndCredentials() throws {
        let defaults = makeIsolatedDefaults()
        let keychain = InMemoryKeychain()
        let settings = AppSettings(defaults: defaults, keychain: keychain)

        settings.appearanceMode = .light
        settings.readmeFontSizeAdjustment = 3
        settings.repoSortOption = .starsDesc
        settings.hideArchived = true
        settings.starFilter = .unstarred
        settings.interestedLanguages = ["Swift", "Go"]
        settings.globalFilterLanguages = ["Swift"]
        settings.wikiAvailabilityFilter = .available
        settings.healthAvailabilityFilter = .available
        settings.openSSFAvailabilityFilter = .missing
        settings.aiProvider = .ollama
        settings.aiBaseURL = "http://localhost:11434/v1"
        settings.aiChatModel = "llama3.2"
        settings.chatHistoryStorageKind = .sqlite
        var anySearchSettings = settings.externalSearchSettings(for: .anySearch)
        anySearchSettings.isEnabled = true
        settings.setExternalSearchSettings(anySearchSettings, for: .anySearch)
        settings.notificationsEnabled = false
        settings.githubIssueEventTimelineEnabled = true
        settings.repositoryMarkdownOpenMode = .currentDetail
        settings.hideDockIcon = true
        settings.snakeStyle = .greedy
        settings.keyboardShortcutsEnabled = false
        settings.refreshCurrentContentShortcutEnabled = false
        settings.refreshCurrentContentShortcut = .init(
            key: "r", command: true, option: true, control: false, shift: false
        )
        settings.mcpServiceEnabled = true
        settings.mcpServicePort = 7777
        settings.mcpAllowWrites = true
        settings.aiRepoContextMaximumArchiveMB = 90
        settings.setCustomURL("https://example.com", for: .trending)
        settings.setCustomAPIKey("service-key", for: .weekly)
        settings.setExternalSearchAPIKey("anysearch-key", for: .anySearch)
        settings.updateProEntitlementMirror(isPro: true)
        try keychain.storeGithubToken("github-token")
        try keychain.storeAIKey("ai-key")

        try settings.resetToDefaults()

        #expect(settings.appearanceMode == .dark)
        #expect(settings.readmeFontSizeAdjustment == 0)
        #expect(settings.repoSortOption == .starredAtDesc)
        #expect(settings.hideArchived == false)
        #expect(settings.starFilter == .all)
        #expect(settings.interestedLanguages.isEmpty)
        #expect(settings.globalFilterLanguages.isEmpty)
        #expect(settings.wikiAvailabilityFilter == .unknown)
        #expect(settings.healthAvailabilityFilter == .unknown)
        #expect(settings.openSSFAvailabilityFilter == .unknown)
        #expect(settings.aiProvider == .openAICompatible)
        #expect(settings.aiBaseURL == "https://api.openai.com/v1")
        #expect(settings.aiChatModel == "gpt-4o-mini")
        #expect(settings.chatHistoryStorageKind == .jsonFiles)
        #expect(settings.externalSearchSettings(for: .anySearch).isEnabled == false)
        #expect(settings.notificationsEnabled == true)
        #expect(settings.githubIssueEventTimelineEnabled == false)
        #expect(settings.repositoryMarkdownOpenMode == .newWindow)
        #expect(settings.hideDockIcon == false)
        #expect(settings.snakeStyle == .off)
        #expect(settings.keyboardShortcutsEnabled == true)
        #expect(settings.refreshCurrentContentShortcutEnabled == true)
        #expect(settings.refreshCurrentContentShortcut == StarcatShortcutCatalog.refreshCurrentContentDefault)
        #expect(settings.mcpServiceEnabled == false)
        #expect(settings.mcpServicePort == AppSettings.defaultMCPServicePort)
        #expect(settings.mcpAllowWrites == false)
        #expect(settings.aiRepoContextMaximumArchiveMB == AppSettings.defaultAIRepoContextMaximumArchiveMB)
        #expect(settings.customServiceURL(for: .trending) == nil)
        #expect(settings.customServiceAPIKey(for: .weekly) == nil)
        #expect(settings.externalSearchAPIKey(for: .anySearch) == nil)
        #expect(settings.isProUser == false)
        #expect(keychain.snapshot.isEmpty)
    }

    @Test("Issue 事件流: 默认关闭并持久化")
    func githubIssueEventTimelineDefaultsOffAndPersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.githubIssueEventTimelineEnabled == false)

        settings.githubIssueEventTimelineEnabled = true

        let restored = AppSettings(defaults: defaults)
        #expect(restored.githubIssueEventTimelineEnabled == true)
    }

    @Test("同仓 Markdown 打开方式: 默认新窗口，三种方式均持久化")
    func repositoryMarkdownOpenModeDefaultsToNewWindowAndPersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.repositoryMarkdownOpenMode == .newWindow)

        for mode in RepositoryMarkdownOpenMode.allCases {
            settings.repositoryMarkdownOpenMode = mode
            #expect(AppSettings(defaults: defaults).repositoryMarkdownOpenMode == mode)
        }
    }

    @Test("同仓 Markdown 旧开关一次迁移，已选的新方式优先")
    func repositoryMarkdownOpenModeMigratesLegacyPreference() {
        let legacyKey = "settings.readme.openRepositoryMarkdownInApp.v1"
        let currentKey = "settings.readme.repositoryMarkdownOpenMode.v1"
        for legacyValue in [false, true] {
            let defaults = makeIsolatedDefaults()
            defaults.set(legacyValue, forKey: legacyKey)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.repositoryMarkdownOpenMode == (legacyValue ? .newWindow : .browser))
            #expect(defaults.object(forKey: legacyKey) == nil)
            #expect(defaults.string(forKey: currentKey) == settings.repositoryMarkdownOpenMode.rawValue)

            settings.repositoryMarkdownOpenMode = .currentDetail
            defaults.set(true, forKey: legacyKey)
            #expect(AppSettings(defaults: defaults).repositoryMarkdownOpenMode == .currentDetail)
            #expect(defaults.object(forKey: legacyKey) == nil)
        }
    }

    @Test("同仓 Markdown 无效设置回到新窗口")
    func repositoryMarkdownOpenModeRejectsUnknownValue() {
        let defaults = makeIsolatedDefaults()
        defaults.set("unknown", forKey: "settings.readme.repositoryMarkdownOpenMode.v1")
        #expect(AppSettings(defaults: defaults).repositoryMarkdownOpenMode == .newWindow)
    }

    @Test("macOS 集成: 隐藏 Dock 图标默认关闭并持久化")
    func hideDockIconPersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.hideDockIcon == false)

        settings.hideDockIcon = true

        let restored = AppSettings(defaults: defaults)
        #expect(restored.hideDockIcon == true)
    }

    @Test("Dock 图标保存款式，主题变化后仍加载同一款式", arguments: [DockIconStyle.glass, .enamel])
    func themedDockIconPersists(_ style: DockIconStyle) {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.appearanceMode = .light
        settings.dockIconStyle = style

        settings.appearanceMode = .dark

        let restored = AppSettings(defaults: defaults)
        #expect(restored.dockIconStyle == style)
        #expect(restored.appearanceMode == .dark)
    }

    @Test("新款式在双渠道可用，App Store 备选图标只出现在 Direct")
    func dockIconAvailabilityMatchesBuildChannel() {
        #expect(DockIconStyle.availableStyles(in: .direct) == [.standard, .appStore, .glass, .enamel])
        #expect(DockIconStyle.availableStyles(in: .appStore) == [.standard, .glass, .enamel])
        #expect(DockIconStyle.appStore.availableStyle(in: .appStore) == .standard)
    }

    @Test("Dock 的明暗版本均可从资源目录加载", arguments: [
        (DockIconStyle.glass, "DockIconGlassLight", "DockIconGlassDark"),
        (.enamel, "DockIconEnamelLight", "DockIconEnamelDark"),
        (.appStore, "DockIconAppStore", "DockIconAppStore")
    ])
    func dockIconResolvesThemeAssets(_ style: DockIconStyle, lightName: String, darkName: String) throws {
        #expect(style.assetName(isDark: false) == lightName)
        #expect(style.assetName(isDark: true) == darkName)
        let lightImage = try #require(NSImage(named: lightName))
        let darkImage = try #require(NSImage(named: darkName))
        #expect(style.previewImage(isDark: false) === lightImage)
        #expect(style.previewImage(isDark: true) === darkImage)
        #expect(DockIconStyle.standard.assetName(isDark: true) == nil)
    }

    @Test("贡献草坪动画: 新安装默认关闭并保留用户主动选择")
    func snakeStyleDefaultsToOffAndPersistsUserChoice() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.snakeStyle == .off)

        settings.snakeStyle = .greedy

        let restored = AppSettings(defaults: defaults)
        #expect(restored.snakeStyle == .greedy)
    }

    // MARK: - W4-4 D1：排序偏好

    @Test("D1: 默认排序 = starredAtDesc")
    func defaultSortIsStarredAtDesc() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.repoSortOption == .starredAtDesc)
    }

    @Test("D1: 设置排序后重新读取应保留")
    func sortPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.repoSortOption = .starsDesc
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.repoSortOption == .starsDesc)
    }

    @Test("D1: 非法 sortOption raw value 回退到默认")
    func sortInvalidValueFallsBack() {
        let defaults = makeIsolatedDefaults()
        defaults.set("not-a-sort", forKey: "settings.repoSortOption")
        let s = AppSettings(defaults: defaults)
        #expect(s.repoSortOption == .starredAtDesc)
    }

    // MARK: - Activity 分类偏好

    @Test("Activity: 默认分类 raw 为空，设置后重新读取应保留")
    func activityCategoryRawPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        #expect(s1.lastActivityCategoryRaw == "")

        s1.lastActivityCategoryRaw = "release"

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.lastActivityCategoryRaw == "release")
    }

    @Test("列表偏好: 按 GitHub 账号隔离并可重置当前账号")
    func listPreferencesAreScopedByAccountAndResetCurrentAccountOnly() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)

        s1.setListPreferenceValue("Swift", for: "explore.weekly.language", login: "Dong4J")
        s1.setListPreferenceValue("Python", for: "explore.weekly.language", login: "octocat")
        s1.setListPreferenceValue("weekly", for: "explore.mode", login: "Dong4J")

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.listPreferenceValue(for: "explore.weekly.language", login: "dong4j") == "Swift")
        #expect(s2.listPreferenceValue(for: "explore.weekly.language", login: "octocat") == "Python")
        #expect(s2.listPreferenceValue(for: "explore.mode", login: "dong4j") == "weekly")

        s2.resetListPreferences(login: "dong4j")

        #expect(s2.listPreferenceValue(for: "explore.weekly.language", login: "dong4j") == nil)
        #expect(s2.listPreferenceValue(for: "explore.mode", login: "dong4j") == nil)
        #expect(s2.listPreferenceValue(for: "explore.weekly.language", login: "octocat") == "Python")
    }

    @Test("感兴趣语言: 去重排序并持久化")
    func interestedLanguagesPersistNormalized() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)

        settings.interestedLanguages = AppSettings.normalizedLanguageList([" swift ", "Go", "Swift", "TypeScript"])

        let restored = AppSettings(defaults: defaults)
        #expect(restored.interestedLanguages == ["Go", "swift", "TypeScript"])
    }

    @Test("全局筛选: Star、语言、许可证与信号状态可持久化")
    func globalFilterStatePersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)

        settings.starFilter = .unstarred
        settings.globalFilterLanguages = AppSettings.normalizedLanguageList(["TypeScript", "Swift"])
        settings.globalFilterLicenses = [" MIT License ", "Apache-2.0", "mit"]
        settings.wikiAvailabilityFilter = .available
        settings.healthAvailabilityFilter = .missing
        settings.openSSFAvailabilityFilter = .available

        let restored = AppSettings(defaults: defaults)
        #expect(restored.starFilter == .unstarred)
        #expect(restored.globalFilterLanguages == ["Swift", "TypeScript"])
        #expect(restored.licenseFilter == RepoLicenseFilter(["MIT", "Apache-2.0"]))
        #expect(restored.globalFilterLicenses == ["apache-2.0", "mit"])
        #expect(restored.wikiAvailabilityFilter == .available)
        #expect(restored.healthAvailabilityFilter == .missing)
        #expect(restored.openSSFAvailabilityFilter == .available)
    }

    @Test("列表偏好: 重置不清其它本地设置")
    func resetListPreferencesKeepsUnrelatedLocalSettings() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)

        settings.setListPreferenceValue("weekly", for: "explore.mode", login: "dong4j")
        settings.externalSearchIncludeInAll = true
        settings.mcpServicePort = 3939
        settings.repoSortOption = .starsDesc
        settings.lastManageSelectionRaw = "language:Swift"
        settings.interestedLanguages = ["Swift", "Go"]

        settings.resetListPreferences(login: "dong4j")

        #expect(settings.listPreferenceValue(for: "explore.mode", login: "dong4j") == nil)
        #expect(settings.externalSearchIncludeInAll == true)
        #expect(settings.mcpServicePort == 3939)
        #expect(settings.repoSortOption == .starsDesc)
        #expect(settings.lastManageSelectionRaw == "language:Swift")
        #expect(settings.interestedLanguages == ["Swift", "Go"])
    }

    @Test("列表完整重置: 无主窗口时仍持久化全部默认值，并保留账号外设置")
    func resetListViewPreferencesPersistsWithoutHomeView() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.setListPreferenceValue("weekly", for: "explore.mode", login: "dong4j")
        settings.setListPreferenceValue("Python", for: "explore.weekly.language", login: "octocat")
        settings.repoSortOption = .starsDesc
        settings.hideArchived = true
        settings.hideForks = true
        settings.statusFilter = .using
        settings.starFilter = .unstarred
        settings.libraryFilter = .inLibrary
        settings.repoLanguageFilter = .language("Swift")
        settings.globalFilterLanguages = ["Swift"]
        settings.globalFilterLicenses = ["MIT"]
        settings.wikiAvailabilityFilter = .available
        settings.healthAvailabilityFilter = .missing
        settings.openSSFAvailabilityFilter = .available
        settings.lastManageSelectionRaw = "language:Swift"
        settings.lastActivityCategoryRaw = "release"
        settings.interestedLanguages = ["Swift", "Go"]
        settings.externalSearchIncludeInAll = true
        settings.mcpServicePort = 3939

        #expect(settings.resetListViewPreferences(login: " Dong4J\n"))

        // 重新创建配置实例验证落盘结果，避免只验证旧实例的内存值。
        let restored = AppSettings(defaults: defaults)
        #expect(restored.listPreferenceValue(for: "explore.mode", login: "dong4j") == nil)
        #expect(restored.listPreferenceValue(for: "explore.weekly.language", login: "octocat") == "Python")
        #expect(restored.repoSortOption == .starredAtDesc)
        #expect(!restored.hideArchived)
        #expect(!restored.hideForks)
        #expect(restored.statusFilter == nil)
        #expect(restored.starFilter == .all)
        #expect(restored.libraryFilter == .all)
        #expect(restored.repoLanguageFilter == .all)
        #expect(restored.globalFilterLanguages.isEmpty)
        #expect(restored.globalFilterLicenses.isEmpty)
        #expect(restored.wikiAvailabilityFilter == .unknown)
        #expect(restored.healthAvailabilityFilter == .unknown)
        #expect(restored.openSSFAvailabilityFilter == .unknown)
        #expect(restored.lastManageSelectionRaw.isEmpty)
        #expect(restored.lastActivityCategoryRaw.isEmpty)
        // 配置重新加载会规范化语言顺序，重置不能丢失长期语言偏好。
        #expect(restored.interestedLanguages == ["Go", "Swift"])
        #expect(restored.externalSearchIncludeInAll)
        #expect(restored.mcpServicePort == 3939)
    }

    @Test("列表完整重置: 无效账号不修改持久化数据", arguments: [nil, "", " \n\t "] as [String?])
    func resetListViewPreferencesRejectsMissingAccount(login: String?) {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.setListPreferenceValue("weekly", for: "explore.mode", login: "dong4j")
        settings.repoSortOption = .starsDesc
        settings.globalFilterLanguages = ["Swift"]
        settings.lastManageSelectionRaw = "language:Swift"
        let before = defaults.dictionaryRepresentation() as NSDictionary

        #expect(!settings.resetListViewPreferences(login: login))

        #expect(before.isEqual(to: defaults.dictionaryRepresentation()))
        #expect(settings.repoSortOption == .starsDesc)
        #expect(settings.globalFilterLanguages == ["Swift"])
        #expect(settings.lastManageSelectionRaw == "language:Swift")
    }

    @Test("列表完整重置: 持久化完成后只发送一次刷新通知，不再次请求确认")
    func resetListViewPreferencesNotifiesAfterPersistence() async {
        let suiteName = "test.starcat.listreset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = AppSettings(defaults: defaults)
        settings.repoSortOption = .starsDesc
        settings.setListPreferenceValue("weekly", for: "explore.mode", login: "dong4j")

        await confirmation("列表刷新", expectedCount: 1) { didReset in
            await confirmation("不再请求确认", expectedCount: 0) { requested in
                let center = NotificationCenter.default
                let resetObserver = center.addObserver(
                    forName: .starcatListPreferencesDidReset, object: nil, queue: nil
                ) { notification in
                    // Notification / UserDefaults 不可跨隔离域传递，只传账号值和配置身份。
                    let source = notification.object as? AppSettings
                    let login = notification.userInfo?["login"] as? String
                    MainActor.assumeIsolated {
                        guard source === settings else { return }
                        #expect(login == "dong4j")
                        let restored = AppSettings(defaults: UserDefaults(suiteName: suiteName)!)
                        #expect(restored.repoSortOption == .starredAtDesc)
                        #expect(restored.listPreferenceValue(for: "explore.mode", login: "dong4j") == nil)
                        didReset()
                    }
                }
                let requestObserver = center.addObserver(
                    forName: .starcatResetListPreferencesRequested, object: nil, queue: nil
                ) { _ in requested() }
                defer {
                    center.removeObserver(resetObserver)
                    center.removeObserver(requestObserver)
                }
                #expect(settings.resetListViewPreferences(login: " Dong4J "))
            }
        }
    }

    // MARK: - 快捷键偏好

    @Test("快捷键: AI 发送独立，五项应用命令默认启用并使用预设键位")
    func shortcutDefaults() {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        #expect(settings.aiChatRequiresCommandReturn == false)
        #expect(settings.keyboardShortcutsEnabled)
        #expect(settings.globalSearchShortcut == .globalSearchDefault)
        #expect(settings.globalSearchShortcutEnabled)
        #expect(settings.readmeFindShortcut == StarcatShortcutCatalog.readmeFindDefault)
        #expect(settings.readmeFindShortcutEnabled)
        #expect(settings.refreshCurrentContentShortcut == StarcatShortcutCatalog.refreshCurrentContentDefault)
        #expect(settings.refreshCurrentContentShortcutEnabled)
        #expect(settings.knowledgeRAGShortcut == StarcatShortcutCatalog.openKnowledgeRAGDefault)
        #expect(settings.knowledgeRAGShortcutEnabled)
        #expect(settings.selectedRepoAIShortcut == StarcatShortcutCatalog.openSelectedRepoAIDefault)
        #expect(settings.selectedRepoAIShortcutEnabled)
        #expect(settings.readmeFindShortcut.displayText == "⌘F")
    }

    @Test("快捷键: 五项键位与两层开关持久化，AI 发送方式不随总开关改变")
    func shortcutSettingsPersist() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.aiChatRequiresCommandReturn = true
        settings.keyboardShortcutsEnabled = false
        settings.globalSearchShortcutEnabled = false
        settings.readmeFindShortcutEnabled = false
        settings.refreshCurrentContentShortcutEnabled = false
        settings.knowledgeRAGShortcutEnabled = false
        settings.selectedRepoAIShortcutEnabled = false
        settings.globalSearchShortcut = .init(
            key: "p",
            command: true,
            option: true,
            control: false,
            shift: false
        )
        settings.readmeFindShortcut = .init(
            key: "f",
            command: true,
            option: true,
            control: false,
            shift: false
        )
        settings.refreshCurrentContentShortcut = .init(
            key: "r",
            command: true,
            option: true,
            control: false,
            shift: false
        )
        settings.knowledgeRAGShortcut = .init(
            key: "j",
            command: true,
            option: false,
            control: true,
            shift: false
        )
        settings.selectedRepoAIShortcut = .init(
            key: "a",
            command: true,
            option: true,
            control: false,
            shift: true
        )

        let restored = AppSettings(defaults: defaults)
        #expect(restored.aiChatRequiresCommandReturn == true)
        #expect(restored.keyboardShortcutsEnabled == false)
        #expect(restored.globalSearchShortcut.displayText == "⌥⌘P")
        #expect(restored.globalSearchShortcutEnabled == false)
        #expect(restored.readmeFindShortcut.displayText == "⌥⌘F")
        #expect(restored.readmeFindShortcutEnabled == false)
        #expect(restored.refreshCurrentContentShortcut.displayText == "⌥⌘R")
        #expect(restored.refreshCurrentContentShortcutEnabled == false)
        #expect(restored.knowledgeRAGShortcut.displayText == "⌃⌘J")
        #expect(restored.knowledgeRAGShortcutEnabled == false)
        #expect(restored.selectedRepoAIShortcut.displayText == "⌥⇧⌘A")
        #expect(restored.selectedRepoAIShortcutEnabled == false)
    }

    @Test("快捷键: 损坏或不合法的持久化值回退 Command+K")
    func invalidShortcutFallsBack() throws {
        let defaults = makeIsolatedDefaults()
        let invalid = KeyboardShortcutConfiguration(
            key: "x",
            command: false,
            option: false,
            control: false,
            shift: false
        )
        let data = try JSONEncoder().encode(invalid)
        defaults.set(
            String(decoding: data, as: UTF8.self),
            forKey: AppSettings.Keys.globalSearchShortcut
        )

        let settings = AppSettings(defaults: defaults)
        #expect(settings.globalSearchShortcut == .globalSearchDefault)
    }

    @Test("快捷键: 普通字符无修饰键非法，仅真正固定的应用组合不可覆盖")
    func shortcutValidation() {
        let plainK = KeyboardShortcutConfiguration(
            key: "k", command: false, option: false, control: false, shift: false
        )
        let shiftOnlyK = KeyboardShortcutConfiguration(
            key: "k", command: false, option: false, control: false, shift: true
        )
        let formerAboutShortcut = KeyboardShortcutConfiguration(
            key: "i", command: true, option: false, control: false, shift: false
        )
        let selectAllShortcut = KeyboardShortcutConfiguration(
            key: "a", command: true, option: false, control: false, shift: false
        )
        #expect(plainK.validationError == .missingModifier)
        #expect(shiftOnlyK.validationError == .missingModifier)
        #expect(selectAllShortcut.validationError == .reserved)
        #expect(StarcatShortcutCatalog.refreshCurrentContentDefault.validationError == nil)
        #expect(StarcatShortcutCatalog.openKnowledgeRAGDefault.validationError == nil)
        #expect(StarcatShortcutCatalog.openSelectedRepoAIDefault.validationError == nil)
        #expect(formerAboutShortcut.validationError == nil)
        #expect(KeyboardShortcutConfiguration.globalSearchDefault.validationError == nil)
        #expect(StarcatShortcutCatalog.readmeFindDefault.validationError == nil)
        #expect(StarcatShortcutCatalog.readmeFindDefault.displaySegments == ["⌘", "F"])
    }

    @Test("快捷键: 五个可配置动作不能使用相同组合")
    func configurableShortcutConflict() {
        let candidate = KeyboardShortcutConfiguration.globalSearchDefault

        #expect(
            candidate.validationError(conflictingWith: [.globalSearchDefault])
                == .duplicateConfiguredAction
        )
        #expect(
            candidate.validationError(conflictingWith: [StarcatShortcutCatalog.readmeFindDefault]) == nil
        )
    }

    @Test("快捷键: 任意持久化重复配置都会让五项一起回退默认组合")
    func duplicatedStoredShortcutsFallBackTogether() throws {
        let defaults = makeIsolatedDefaults()
        let duplicated = KeyboardShortcutConfiguration(
            key: "g",
            command: true,
            option: true,
            control: false,
            shift: false
        )
        let encoded = String(decoding: try JSONEncoder().encode(duplicated), as: UTF8.self)
        defaults.set(encoded, forKey: AppSettings.Keys.globalSearchShortcut)
        defaults.set(encoded, forKey: AppSettings.Keys.refreshCurrentContentShortcut)

        let settings = AppSettings(defaults: defaults)

        #expect(settings.globalSearchShortcut == .globalSearchDefault)
        #expect(settings.readmeFindShortcut == StarcatShortcutCatalog.readmeFindDefault)
        #expect(settings.refreshCurrentContentShortcut == StarcatShortcutCatalog.refreshCurrentContentDefault)
        #expect(settings.knowledgeRAGShortcut == StarcatShortcutCatalog.openKnowledgeRAGDefault)
        #expect(settings.selectedRepoAIShortcut == StarcatShortcutCatalog.openSelectedRepoAIDefault)
    }

    @Test("快捷键路由: 重复激活同一栏保持当前栏")
    func commandRouterActivateIsIdempotent() {
        let router = StarcatCommandRouter()

        #expect(router.activeRefreshPane == .list)
        router.activate(.list)
        #expect(router.activeRefreshPane == .list)
        router.activate(.detail)
        #expect(router.activeRefreshPane == .detail)
        router.activate(.detail)
        #expect(router.activeRefreshPane == .detail)
        router.activate(.list)
        #expect(router.activeRefreshPane == .list)
    }

    @Test("快捷键路由: 最后操作详情时只刷新详情")
    func commandRouterPrefersActiveDetail() {
        let router = StarcatCommandRouter()
        let listOwner = UUID()
        let detailOwner = UUID()
        var calls: [String] = []

        router.registerRefreshAction(
            StarcatCommandAction(title: "list", isEnabled: true) { calls.append("list") },
            pane: .list,
            ownerID: listOwner
        )
        router.registerRefreshAction(
            StarcatCommandAction(title: "detail", isEnabled: true) { calls.append("detail") },
            pane: .detail,
            ownerID: detailOwner
        )
        router.activate(.detail)
        router.refreshCurrentContent()

        #expect(calls == ["detail"])
    }

    @Test("快捷键路由: 详情不可刷新时回退当前列表")
    func commandRouterFallsBackToList() {
        let router = StarcatCommandRouter()
        var calls: [String] = []

        router.registerRefreshAction(
            StarcatCommandAction(title: "list", isEnabled: true) { calls.append("list") },
            pane: .list,
            ownerID: UUID()
        )
        router.registerRefreshAction(
            StarcatCommandAction(title: "detail", isEnabled: false) { calls.append("detail") },
            pane: .detail,
            ownerID: UUID()
        )
        router.activate(.detail)
        router.refreshCurrentContent()

        #expect(calls == ["list"])
    }

    @Test("快捷键路由: 旧详情消失不能清掉新详情动作")
    func commandRouterIgnoresStaleUnregister() {
        let router = StarcatCommandRouter()
        let oldOwner = UUID()
        let newOwner = UUID()
        var calls: [String] = []

        router.registerRefreshAction(
            StarcatCommandAction(title: "old", isEnabled: true) { calls.append("old") },
            pane: .detail,
            ownerID: oldOwner
        )
        router.registerRefreshAction(
            StarcatCommandAction(title: "new", isEnabled: true) { calls.append("new") },
            pane: .detail,
            ownerID: newOwner
        )
        router.unregisterRefreshAction(pane: .detail, ownerID: oldOwner)
        router.activate(.detail)
        router.refreshCurrentContent()

        #expect(calls == ["new"])
    }

    @Test("快捷键路由: 当前仓库 AI 使用最新详情动作")
    func commandRouterUsesLatestRepositoryAI() {
        let router = StarcatCommandRouter()
        var opened = false
        router.registerRepositoryAIAction(
            StarcatCommandAction(title: "AI", isEnabled: true) { opened = true },
            ownerID: UUID()
        )

        router.openCurrentRepositoryAI()

        #expect(opened)
    }

    @Test("快捷键路由: key window 的仓库 AI 动作优先于后台窗口")
    func commandRouterPrefersFocusedRepositoryAI() {
        let router = StarcatCommandRouter()
        var calls: [String] = []
        router.registerRepositoryAIAction(
            StarcatCommandAction(title: "background", isEnabled: true) {
                calls.append("background")
            },
            ownerID: UUID()
        )

        let focused = StarcatCommandAction(title: "focused", isEnabled: true) {
            calls.append("focused")
        }
        router.openCurrentRepositoryAI(preferred: focused)

        #expect(calls == ["focused"])
        #expect(router.isRepositoryAIAvailable(preferred: focused))
    }

    @Test("快捷键路由: focused 刷新动作优先于最后登记的 fallback")
    func commandRouterPrefersFocusedRefreshAction() {
        let router = StarcatCommandRouter()
        var calls: [String] = []
        router.registerRefreshAction(
            StarcatCommandAction(title: "fallback", isEnabled: true) {
                calls.append("fallback")
            },
            pane: .detail,
            ownerID: UUID()
        )
        router.activate(.detail)

        let focused = StarcatCommandAction(title: "focused", isEnabled: true) {
            calls.append("focused")
        }
        router.refreshCurrentContent(preferred: focused)

        #expect(calls == ["focused"])
        #expect(router.isRefreshAvailable(preferred: focused))
    }

    @Test("快捷键路由: AppKit 独立窗口注入路由后可安全挂载命令视图")
    func commandRouterEnvironmentSupportsAppKitHostingRoot() {
        let router = StarcatCommandRouter()
        let rootView = Color.clear
            .starcatRefreshCommand(
                pane: .detail,
                identity: "appkit-host-regression",
                title: "refresh"
            ) {}
            .starcatRepositoryAICommand(
                identity: "appkit-host-regression",
                isEnabled: true
            ) {}
            .starcatReadmeFindCommand(identity: "appkit-host-regression") {}
            // 必须位于消费命令路由的 modifier 外层，模拟 appHostEnvironment 的注入顺序。
            .starcatCommandRouterEnvironment(router)

        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        // 生产崩溃发生在同一赋值：SwiftUI 首次解析 DynamicProperty 时若缺少 router，
        // 会从 EnvironmentValues.subscript.getter 触发 assertionFailure。
        window.contentViewController = hostingController

        #expect(window.contentViewController === hostingController)
    }

    @Test("快捷键路由: 无 focused 值时 README 查找回退到主窗口登记")
    func commandRouterFindFallsBackToRegisteredReadme() {
        let router = StarcatCommandRouter()
        var calls: [String] = []
        router.registerReadmeFindAction(
            StarcatCommandAction(title: "readme", isEnabled: true) { calls.append("readme") },
            ownerID: UUID()
        )
        router.activate(.detail)
        router.performReadmeFind()
        #expect(calls == ["readme"])
        #expect(router.isReadmeFindAvailable())
    }

    @Test("快捷键路由: 独立 README 窗 focused 查找优先于主窗口登记")
    func commandRouterFindPrefersIndependentWindowFocusedReadme() {
        let router = StarcatCommandRouter()
        var calls: [String] = []
        router.registerReadmeFindAction(
            StarcatCommandAction(title: "main", isEnabled: true) { calls.append("main") },
            ownerID: UUID()
        )
        let focusedReadme = StarcatCommandAction(title: "window", isEnabled: true) {
            calls.append("window")
        }
        router.performReadmeFind(preferred: focusedReadme)
        #expect(calls == ["window"])
        #expect(router.isReadmeFindAvailable(preferred: focusedReadme))
    }

    @Test("快捷键路由: 没有 README 时查找按键静默忽略")
    func commandRouterReadmeFindNoopsWhenUnavailable() {
        let router = StarcatCommandRouter()
        var calls: [String] = []
        router.activate(.detail)
        router.performReadmeFind()
        #expect(calls.isEmpty)
        #expect(router.isReadmeFindAvailable() == false)
    }

    // MARK: - AI BYOK 设置

    @Test("AI: 默认使用 OpenAI-compatible + keyword 搜索")
    func aiDefaults() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.aiProvider == .openAICompatible)
        #expect(s.aiBaseURL == "https://api.openai.com/v1")
        #expect(s.aiChatModel == "gpt-4o-mini")
        #expect(s.aiEmbeddingModel == "text-embedding-3-small")
        #expect(s.aiProviderProfiles.count == 1)
        // 2026-09-12 本地 AI 首启动默认（dong4j 拍板）：Apple Silicon 上未配置过的任务
        // 默认指向内置 Local AI；Intel 回退 legacy provider。
        if LocalAIHardwareSupport.isLocalAIAvailable {
            #expect(s.aiSummaryTask.providerID == LocalAIModelCatalog.builtInProfileID)
            #expect(s.aiTagsTask.providerID == LocalAIModelCatalog.builtInProfileID)
            #expect(s.aiEmbeddingTask.providerID == LocalAIModelCatalog.builtInProfileID)
            #expect(s.aiChatTask.providerID == LocalAIModelCatalog.builtInProfileID)
            #expect(s.aiSummaryTask.modelID == LocalAIModelCatalog.llm.displayName)
            #expect(s.aiEmbeddingTask.modelID == LocalAIModelCatalog.embedding.displayName)
        } else {
            #expect(s.aiSummaryTask.providerID == s.aiProviderProfiles[0].id)
            #expect(s.aiTagsTask.providerID == s.aiProviderProfiles[0].id)
            #expect(s.aiEmbeddingTask.providerID == s.aiProviderProfiles[0].id)
        }
        // 2026-06-14 v4 占位符归一化（dong4j 拍板）：
        // 旧 `{context}` 黑盒拆成 5 个透明占位符（{outputLanguage} + {metadata} +
        // {readme} + {codeContext} + {externalContext}）；旧硬编中文章节标题
        // (`## 一句话总结` / `## 风险与注意点`) 改成英文 + 由 LLM 按 {outputLanguage} 自然翻译。
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{metadata}"))
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{readme}"))
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{codeContext}"))
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{insightsContext}"))
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{externalContext}"))
        #expect(s.aiSummaryTask.prompt.userPromptTemplate.contains("{outputLanguage}"))
        #expect(s.aiSummaryTask.prompt.systemPrompt.contains("{outputLanguage}"))
        // 2026-06-14 v4：chat task 提到 task 平级（之前复用 aiSummaryTask）。验证默认值：
        // - provider 跟 summary 同（首次升级时复用同一 profile + chatModel）
        // - systemPrompt 含全部 6 占位符
        // - userPromptTemplate 留空（chat 用户消息走 messages 数组，不用模板包装）
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{outputLanguage}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{metadata}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{readme}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{codeContext}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{insightsContext}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{summary}"))
        #expect(s.aiChatTask.prompt.systemPrompt.contains("{externalContext}"))
        #expect(s.aiChatTask.prompt.userPromptTemplate.isEmpty)
        #expect(s.smartSearchMode == .keyword)
        #expect(s.ragPromptSettings.generator.systemPrompt.contains("{outputLanguage}"))
        #expect(s.ragPromptSettings.generator.userPromptTemplate.contains("{questionSection}"))
        #expect(s.ragPromptSettings.generator.userPromptTemplate.contains("{repositoryInsightsSection}"))
        #expect(s.ragPromptSettings.generator.userPromptTemplate.contains("{repoContextSection}"))
        #expect(s.ragPromptSettings.planner.systemPrompt.contains("{outputLanguage}"))
        #expect(s.ragPromptSettings.planner.userPromptTemplate.contains("{question}"))
        #expect(s.ragPromptSettings.compressor.systemPrompt.contains("{outputLanguage}"))
        #expect(s.ragPromptSettings.compressor.userPromptTemplate.contains("{existingSummarySection}"))
        #expect(s.ragPromptSettings.compressor.userPromptTemplate.contains("{newMessagesSection}"))
        #expect(s.ragPromptSettings.title.systemPrompt.contains("{outputLanguage}"))
        #expect(s.ragPromptSettings.title.userPromptTemplate.contains("{firstQuestion}"))
        #expect(s.ragRetrievalSettings == .balanced)
        #expect(s.aiRepoContextMaximumArchiveMB == AppSettings.defaultAIRepoContextMaximumArchiveMB)
    }

    @Test("AI: Prompt 可编辑方向与请求协议一致")
    func aiPromptRoleSupport() {
        #expect(!AIModelTask.embedding.supportsSystemPrompt)
        #expect(AIModelTask.embedding.supportsUserPromptTemplate)
        #expect(AIModelTask.chat.supportsSystemPrompt)
        #expect(!AIModelTask.chat.supportsUserPromptTemplate)

        for task in [AIModelTask.summary, .tags, .translation] {
            #expect(task.supportsSystemPrompt)
            #expect(task.supportsUserPromptTemplate)
        }
    }

    @Test("AI Tags: 已发布旧默认 Prompt 自动升级且保留模型配置")
    func legacyDefaultTagsPromptMigrates() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)
        var legacyTask = seeded.aiTagsTask
        legacyTask.prompt = AIDefaultPrompts.legacyTagsV1
        legacyTask.modelID = "custom-tag-model"
        legacyTask.customModelName = "custom-tag-model"
        seeded.aiTagsTask = legacyTask

        let migrated = AppSettings(defaults: defaults).aiTagsTask
        #expect(migrated.prompt == AIDefaultPrompts.tags)
        #expect(migrated.modelID == "custom-tag-model")
        #expect(migrated.customModelName == "custom-tag-model")

        // 迁移结果必须写回 UserDefaults，否则每次启动都会重复走迁移。
        #expect(AppSettings(defaults: defaults).aiTagsTask == migrated)
    }

    @Test("AI Tags: 允许 Untagged 空结果的 V2 默认 Prompt 也自动升级")
    func legacyDefaultTagsPromptV2Migrates() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)
        var legacyTask = seeded.aiTagsTask
        legacyTask.prompt = AIDefaultPrompts.legacyTagsV2
        legacyTask.modelID = "custom-tag-model-v2"
        seeded.aiTagsTask = legacyTask

        let migrated = AppSettings(defaults: defaults).aiTagsTask
        #expect(migrated.prompt == AIDefaultPrompts.tags)
        #expect(migrated.modelID == "custom-tag-model-v2")
        #expect(AppSettings(defaults: defaults).aiTagsTask == migrated)
    }

    @Test("AI Tags: 硬编码 1…3 的 V3 默认 Prompt 升级到可配置占位符版")
    func legacyDefaultTagsPromptV3Migrates() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)
        var legacyTask = seeded.aiTagsTask
        legacyTask.prompt = AIDefaultPrompts.legacyTagsV3
        seeded.aiTagsTask = legacyTask

        let migrated = AppSettings(defaults: defaults).aiTagsTask
        #expect(migrated.prompt == AIDefaultPrompts.tags)
        #expect(migrated.prompt.systemPrompt.contains("{minTags}"))
        #expect(migrated.prompt.systemPrompt.contains("{maxTags}"))
    }

    @Test("AI Tags: 推荐数量区间钳制并持久化")
    func tagSuggestionCountRangePersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.aiTagSuggestionMinCount == 1)
        #expect(settings.aiTagSuggestionMaxCount == 3)

        settings.applyAITagSuggestionCounts(minimum: 5, maximum: 2)
        #expect(settings.aiTagSuggestionMinCount == 2)
        #expect(settings.aiTagSuggestionMaxCount == 2)

        settings.applyAITagSuggestionCounts(minimum: 0, maximum: 99)
        #expect(settings.aiTagSuggestionMinCount == 1)
        #expect(settings.aiTagSuggestionMaxCount == 8)

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.aiTagSuggestionMinCount == 1)
        #expect(reloaded.aiTagSuggestionMaxCount == 8)
    }

    @Test("AI Tags: 用户自定义 Prompt 不被默认升级覆盖")
    func customTagsPromptIsPreserved() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)
        var customTask = seeded.aiTagsTask
        customTask.prompt.systemPrompt += "\nUser custom rule"
        seeded.aiTagsTask = customTask

        let reloaded = AppSettings(defaults: defaults).aiTagsTask
        #expect(reloaded.prompt == customTask.prompt)
        #expect(reloaded.prompt != AIDefaultPrompts.tags)
    }

    @Test("AI 洞察上下文: 摘要与对话旧默认 Prompt 安全升级")
    func legacyDefaultInsightsPromptsMigrate() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)

        var summary = seeded.aiSummaryTask
        summary.prompt = AIDefaultPrompts.legacySummaryWithoutInsights
        summary.modelID = "custom-summary-model"
        seeded.aiSummaryTask = summary

        var chat = seeded.aiChatTask
        chat.prompt = AIDefaultPrompts.legacyChatWithoutInsights
        chat.modelID = "custom-chat-model"
        seeded.aiChatTask = chat

        let migrated = AppSettings(defaults: defaults)
        #expect(migrated.aiSummaryTask.prompt == AIDefaultPrompts.summary)
        #expect(migrated.aiSummaryTask.modelID == "custom-summary-model")
        #expect(migrated.aiChatTask.prompt == AIDefaultPrompts.chat)
        #expect(migrated.aiChatTask.modelID == "custom-chat-model")
    }

    @Test("AI 洞察上下文: 用户自定义摘要与对话 Prompt 不被覆盖")
    func customInsightsPromptsArePreserved() {
        let defaults = makeIsolatedDefaults()
        let seeded = AppSettings(defaults: defaults)

        var summary = seeded.aiSummaryTask
        summary.prompt.systemPrompt += "\nCustom summary rule"
        seeded.aiSummaryTask = summary

        var chat = seeded.aiChatTask
        chat.prompt.systemPrompt += "\nCustom chat rule"
        seeded.aiChatTask = chat

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.aiSummaryTask.prompt == summary.prompt)
        #expect(reloaded.aiChatTask.prompt == chat.prompt)
    }

    @Test("AI 代码上下文: ZIP 上限默认 50MB，可持久化且读取时钳制")
    func aiRepoContextMaximumArchiveSizePersistsAndClamps() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        #expect(settings.aiRepoContextMaximumArchiveMB == 50)

        settings.aiRepoContextMaximumArchiveMB = 80
        #expect(AppSettings(defaults: defaults).aiRepoContextMaximumArchiveMB == 80)

        defaults.set(999, forKey: AppSettings.Keys.aiRepoContextMaximumArchiveMB)
        #expect(
            AppSettings(defaults: defaults).aiRepoContextMaximumArchiveMB
                == AppSettings.aiRepoContextMaximumArchiveMBRange.upperBound
        )

        defaults.set(1, forKey: AppSettings.Keys.aiRepoContextMaximumArchiveMB)
        #expect(
            AppSettings(defaults: defaults).aiRepoContextMaximumArchiveMB
                == AppSettings.aiRepoContextMaximumArchiveMBRange.lowerBound
        )
    }

    @Test("RAG: Generator/Planner/Compressor/Title 提示词配置应持久化")
    func ragPromptSettingsPersist() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.ragPromptSettings = RAGPromptSettings(
            generator: AIPromptConfiguration(
                systemPrompt: "GEN_SYS {outputLanguage}",
                userPromptTemplate: "GEN_USER {questionSection}{repoContextSection}"
            ),
            planner: AIPromptConfiguration(
                systemPrompt: "PLAN_SYS {outputLanguage}",
                userPromptTemplate: "PLAN_USER {question}"
            ),
            compressor: AIPromptConfiguration(
                systemPrompt: "COMP_SYS {outputLanguage}",
                userPromptTemplate: "COMP_USER {existingSummarySection}{newMessagesSection}"
            ),
            title: AIPromptConfiguration(
                systemPrompt: "TITLE_SYS {outputLanguage}",
                userPromptTemplate: "TITLE_USER {firstQuestion}"
            )
        )

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.ragPromptSettings.generator.systemPrompt == "GEN_SYS {outputLanguage}")
        #expect(s2.ragPromptSettings.generator.userPromptTemplate == "GEN_USER {questionSection}{repoContextSection}")
        #expect(s2.ragPromptSettings.planner.systemPrompt == "PLAN_SYS {outputLanguage}")
        #expect(s2.ragPromptSettings.planner.userPromptTemplate == "PLAN_USER {question}")
        #expect(s2.ragPromptSettings.compressor.systemPrompt == "COMP_SYS {outputLanguage}")
        #expect(s2.ragPromptSettings.compressor.userPromptTemplate == "COMP_USER {existingSummarySection}{newMessagesSection}")
        #expect(s2.ragPromptSettings.title.systemPrompt == "TITLE_SYS {outputLanguage}")
        #expect(s2.ragPromptSettings.title.userPromptTemplate == "TITLE_USER {firstQuestion}")
    }

    @Test("RAG: 检索设置应持久化，并在读取时钳制安全范围")
    func ragRetrievalSettingsPersistAndNormalize() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.ragRetrievalSettings = RAGRetrievalSettings(
            minimumVectorSimilarity: 1.8,
            finalEvidenceChunkLimit: 99,
            perRepositoryEvidenceLimit: 0,
            evidenceTokenBudget: 9_999_999,
            enabledSources: [.notes]
        )

        let restored = AppSettings(defaults: defaults).ragRetrievalSettings
        #expect(restored.minimumVectorSimilarity == 1)
        #expect(restored.finalEvidenceChunkLimit == 50)
        #expect(restored.perRepositoryEvidenceLimit == 1)
        #expect(restored.evidenceTokenBudget == 1_024_000)
        #expect(restored.enabledSources == [.notes])
    }

    @Test("RAG: 旧 Generator 缺少 RepoContext 占位符时恢复默认协议")
    func ragPromptSettingsDecodeLegacyTwoPromptJSON() throws {
        let defaults = makeIsolatedDefaults()
        let legacy = """
        {
          "generator":{"systemPrompt":"OLD_GEN","userPromptTemplate":"OLD_GEN_USER"},
          "planner":{"systemPrompt":"OLD_PLAN","userPromptTemplate":"OLD_PLAN_USER"}
        }
        """
        defaults.set(legacy, forKey: "settings.rag.prompts.v1")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.ragPromptSettings.generator == RAGDefaultPrompts.generator)
        #expect(settings.ragPromptSettings.planner.systemPrompt == "OLD_PLAN")
        #expect(settings.ragPromptSettings.compressor == RAGDefaultPrompts.compressor)
        #expect(settings.ragPromptSettings.title == RAGDefaultPrompts.title)
    }

    @Test("RAG: 已发布的旧默认 Prompt 应升级，自定义 Planner 不应被覆盖")
    func ragPromptSettingsUpgradeOnlyPublishedPlannerDefault() {
        let legacyDefaults = makeIsolatedDefaults()
        let legacySettings = AppSettings(defaults: legacyDefaults)
        legacySettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generatorBeforeRepositoryLinks,
            planner: RAGDefaultPrompts.plannerBeforeNetworkSearch
        )

        let upgraded = AppSettings(defaults: legacyDefaults)
        #expect(upgraded.ragPromptSettings.generator == RAGDefaultPrompts.generator)
        #expect(upgraded.ragPromptSettings.generator.systemPrompt.contains("canonical full name"))
        #expect(upgraded.ragPromptSettings.planner == RAGDefaultPrompts.planner)
        #expect(upgraded.ragPromptSettings.planner.systemPrompt.contains("webSearchRequests"))
        #expect(upgraded.ragPromptSettings.planner.systemPrompt.contains("keywordQueries"))
        #expect(upgraded.ragPromptSettings.planner.systemPrompt.contains("Retrieval, not the Planner"))
        #expect(upgraded.ragPromptSettings.planner.systemPrompt.contains("Retrieval intent:"))
        #expect(upgraded.ragPromptSettings.planner.systemPrompt.contains("candidateLimit must be null"))

        let introGuardDefaults = makeIsolatedDefaults()
        let introGuardSettings = AppSettings(defaults: introGuardDefaults)
        introGuardSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: RAGDefaultPrompts.plannerBeforeIntroRetrievalGuard
        )
        let introGuardUpgraded = AppSettings(defaults: introGuardDefaults)
        #expect(introGuardUpgraded.ragPromptSettings.planner == RAGDefaultPrompts.planner)
        #expect(!RAGDefaultPrompts.plannerBeforeIntroRetrievalGuard.systemPrompt.contains("Retrieval intent:"))
        #expect(
            !RAGDefaultPrompts.plannerBeforeIntroRetrievalGuard.systemPrompt
                .contains("Inventory analytics cannot substitute")
        )
        #expect(
            RAGDefaultPrompts.plannerBeforeIntroRetrievalGuard.systemPrompt
                .contains("Never claim that selected-repository content is absent")
        )

        let insightsAnalyticsDefaults = makeIsolatedDefaults()
        let insightsAnalyticsSettings = AppSettings(defaults: insightsAnalyticsDefaults)
        insightsAnalyticsSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: RAGDefaultPrompts.plannerBeforeInsightsAnalytics
        )
        let insightsAnalyticsUpgraded = AppSettings(defaults: insightsAnalyticsDefaults)
        #expect(insightsAnalyticsUpgraded.ragPromptSettings.planner == RAGDefaultPrompts.planner)
        #expect(insightsAnalyticsUpgraded.ragPromptSettings.planner.systemPrompt.contains("repositories_organized"))

        let scopeGuardDefaults = makeIsolatedDefaults()
        let scopeGuardSettings = AppSettings(defaults: scopeGuardDefaults)
        scopeGuardSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: RAGDefaultPrompts.plannerBeforeExplicitRepoScopeGuard
        )
        #expect(AppSettings(defaults: scopeGuardDefaults).ragPromptSettings.planner == RAGDefaultPrompts.planner)

        let previousDefaults = makeIsolatedDefaults()
        let previousSettings = AppSettings(defaults: previousDefaults)
        previousSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: RAGDefaultPrompts.plannerBeforeKeywordQueries
        )
        #expect(AppSettings(defaults: previousDefaults).ragPromptSettings.planner == RAGDefaultPrompts.planner)

        let oldestDefaults = makeIsolatedDefaults()
        let oldestSettings = AppSettings(defaults: oldestDefaults)
        oldestSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: RAGDefaultPrompts.plannerBeforeGuidedDiscovery
        )
        #expect(AppSettings(defaults: oldestDefaults).ragPromptSettings.planner == RAGDefaultPrompts.planner)

        let customDefaults = makeIsolatedDefaults()
        let customSettings = AppSettings(defaults: customDefaults)
        let customPlanner = AIPromptConfiguration(
            systemPrompt: "CUSTOM PLAN",
            userPromptTemplate: "CUSTOM {question}"
        )
        customSettings.ragPromptSettings = RAGPromptSettings(
            generator: RAGDefaultPrompts.generator,
            planner: customPlanner
        )

        #expect(AppSettings(defaults: customDefaults).ragPromptSettings.planner == customPlanner)
    }

    @Test("RAG Prompt 只升级上一版 Generator 默认值并保留自定义洞察开关")
    func ragPromptSettingsUpgradeRepositoryInsightsPlaceholderSafely() {
        let publishedDefaults = UserDefaults(suiteName: "test-rag-insights-default-\(UUID())")!
        var published = RAGPromptSettings.default
        published.generator = RAGDefaultPrompts.generatorBeforeRepositoryInsights
        publishedDefaults.set(
            String(data: try! JSONEncoder().encode(published), encoding: .utf8),
            forKey: "settings.rag.prompts.v1"
        )

        let upgraded = AppSettings(defaults: publishedDefaults).ragPromptSettings.generator
        #expect(upgraded == RAGDefaultPrompts.generator)
        #expect(upgraded.userPromptTemplate.contains("{repositoryInsightsSection}"))

        let customDefaults = UserDefaults(suiteName: "test-rag-insights-custom-\(UUID())")!
        let customGenerator = AIPromptConfiguration(
            systemPrompt: "CUSTOM",
            userPromptTemplate: "{questionSection}{evidenceSection}{repoContextSection}"
        )
        var custom = RAGPromptSettings.default
        custom.generator = customGenerator
        customDefaults.set(
            String(data: try! JSONEncoder().encode(custom), encoding: .utf8),
            forKey: "settings.rag.prompts.v1"
        )

        #expect(AppSettings(defaults: customDefaults).ragPromptSettings.generator == customGenerator)
    }

    @Test("RAG Prompt 只把已发布单行默认值升级为 Markdown 格式")
    func ragPromptSettingsUpgradeReadableUserTemplatesSafely() {
        let publishedDefaults = UserDefaults(suiteName: "test-rag-readable-default-\(UUID())")!
        let published = RAGPromptSettings(
            generator: RAGDefaultPrompts.generatorBeforeReadableUserTemplate,
            planner: RAGDefaultPrompts.planner,
            compressor: RAGDefaultPrompts.compressorBeforeReadableUserTemplate,
            title: RAGDefaultPrompts.title
        )
        publishedDefaults.set(
            String(data: try! JSONEncoder().encode(published), encoding: .utf8),
            forKey: "settings.rag.prompts.v1"
        )

        let upgraded = AppSettings(defaults: publishedDefaults).ragPromptSettings
        #expect(upgraded.generator == RAGDefaultPrompts.generator)
        #expect(upgraded.compressor == RAGDefaultPrompts.compressor)

        let customDefaults = UserDefaults(suiteName: "test-rag-readable-custom-\(UUID())")!
        let customGenerator = AIPromptConfiguration(
            systemPrompt: RAGDefaultPrompts.generator.systemPrompt,
            userPromptTemplate: "CUSTOM\n{questionSection}\n{repoContextSection}"
        )
        let customCompressor = AIPromptConfiguration(
            systemPrompt: RAGDefaultPrompts.compressor.systemPrompt,
            userPromptTemplate: "CUSTOM\n{existingSummarySection}\n{newMessagesSection}"
        )
        let custom = RAGPromptSettings(
            generator: customGenerator,
            planner: RAGDefaultPrompts.planner,
            compressor: customCompressor,
            title: RAGDefaultPrompts.title
        )
        customDefaults.set(
            String(data: try! JSONEncoder().encode(custom), encoding: .utf8),
            forKey: "settings.rag.prompts.v1"
        )

        let preserved = AppSettings(defaults: customDefaults).ragPromptSettings
        #expect(preserved.generator == customGenerator)
        #expect(preserved.compressor == customCompressor)
    }

    @Test("AI: 旧版设置后重新读取应保留")
    func aiSettingsPersist() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.aiProvider = .ollama
        s1.aiBaseURL = "http://localhost:11434/v1"
        s1.aiChatModel = "llama3.2"
        s1.aiEmbeddingModel = "nomic-embed-text"
        s1.smartSearchMode = .semantic

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.aiProvider == .ollama)
        #expect(s2.aiBaseURL == "http://localhost:11434/v1")
        #expect(s2.aiChatModel == "llama3.2")
        #expect(s2.aiEmbeddingModel == "nomic-embed-text")
        #expect(s2.smartSearchMode == .semantic)
    }

    @Test("AI: 多服务商 profile 与任务配置应持久化")
    func aiProviderProfilesPersist() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        let remote = AIProviderProfile(
            id: "remote-openai",
            provider: .openAICompatible,
            displayName: "OpenAI Remote",
            baseURL: "https://api.openai.com/v1",
            models: [
                AIModelDescriptor(providerID: "remote-openai", name: "gpt-4o-mini", capability: .chat),
                AIModelDescriptor(providerID: "remote-openai", name: "text-embedding-3-small", capability: .embedding)
            ]
        )
        let local = AIProviderProfile(
            id: "local-lmstudio",
            provider: .lmStudio,
            displayName: "LM Studio",
            baseURL: "http://localhost:1234/v1",
            models: [
                AIModelDescriptor(providerID: "local-lmstudio", name: "qwen/qwen3.5-9b", capability: .chat)
            ]
        )
        s1.aiProviderProfiles = [remote, local]
        s1.aiSummaryTask.providerID = local.id
        s1.aiSummaryTask.modelID = "qwen/qwen3.5-9b"
        s1.aiTagsTask.providerID = remote.id
        s1.aiTagsTask.modelID = "gpt-4o-mini"
        s1.aiEmbeddingTask.providerID = remote.id
        s1.aiEmbeddingTask.modelID = "text-embedding-3-small"

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.aiProviderProfiles.map(\.id) == ["remote-openai", "local-lmstudio"])
        #expect(s2.aiSummaryTask.providerID == "local-lmstudio")
        #expect(s2.aiTagsTask.modelID == "gpt-4o-mini")
        #expect(s2.aiEmbeddingTask.modelID == "text-embedding-3-small")
    }

    @Test("AI: OrcaRouter 一等 Provider 默认值与持久化契约")
    func orcaRouterProviderPreset() throws {
        let provider = AIServiceProvider.orcaRouter
        #expect(provider.displayName == "OrcaRouter")
        #expect(provider.defaultProfileName == "OrcaRouter")
        #expect(provider.defaultBaseURL == "https://api.orcarouter.ai/v1")
        #expect(provider.defaultChatModel == "openai/gpt-4o-mini")
        #expect(provider.defaultEmbeddingModel.isEmpty)
        #expect(!provider.supportsEmbeddingEndpoint)
        #expect(!provider.allowsEmptyAPIKey)
        #expect(provider.fallbackSystemImageName == "point.3.connected.trianglepath.dotted")

        let encoded = try JSONEncoder().encode(provider)
        #expect(try JSONDecoder().decode(AIServiceProvider.self, from: encoded) == provider)
    }

    @Test("AI: Anthropic 一等 Provider 默认值与持久化契约")
    func anthropicProviderPreset() throws {
        let provider = AIServiceProvider.anthropic
        #expect(provider.displayName == "Anthropic")
        #expect(provider.defaultProfileName == "Anthropic")
        #expect(provider.defaultBaseURL == "https://api.anthropic.com")
        #expect(provider.defaultChatModel == "claude-sonnet-4-5")
        #expect(provider.defaultEmbeddingModel.isEmpty)
        #expect(!provider.supportsEmbeddingEndpoint)
        #expect(!provider.allowsEmptyAPIKey)
        #expect(provider.iconAssetName == "claudecode")
        #expect(AIServiceProvider.userSelectableCases.contains(.anthropic))

        let encoded = try JSONEncoder().encode(provider)
        #expect(try JSONDecoder().decode(AIServiceProvider.self, from: encoded) == provider)
    }

    @Test("AI: 未知 provider 不能让整表服务商解码失败，写回时要原样保留")
    func unknownAIProviderProfileIsSkippedAndPreserved() throws {
        let defaults = makeIsolatedDefaults()
        let raw = """
        [
          {"baseURL":"https://api.openai.com/v1","displayName":"Keep Me","id":"keep-me","isEnabled":true,"lastTestStatus":{"kind":"notTested"},"models":[],"provider":"openAICompatible"},
          {"baseURL":"https://example.invalid/v1","displayName":"Future","id":"future-profile","isEnabled":true,"lastTestStatus":{"kind":"notTested"},"models":[],"provider":"notShippedYet"}
        ]
        """
        defaults.set(raw, forKey: AppSettings.Keys.aiProviderProfiles)

        let loaded = AppSettings(defaults: defaults)
        #expect(loaded.aiProviderProfiles.map(\.id) == ["keep-me"])
        let persistedAfterLoad = try #require(defaults.string(forKey: AppSettings.Keys.aiProviderProfiles))
        #expect(persistedAfterLoad.contains("notShippedYet"))
        #expect(persistedAfterLoad.contains("future-profile"))

        var profiles = loaded.aiProviderProfiles
        profiles[0].displayName = "Keep Me Edited"
        loaded.aiProviderProfiles = profiles

        let persistedAfterEdit = try #require(defaults.string(forKey: AppSettings.Keys.aiProviderProfiles))
        #expect(persistedAfterEdit.contains("Keep Me Edited"))
        #expect(persistedAfterEdit.contains("notShippedYet"))
        #expect(persistedAfterEdit.contains("future-profile"))

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.aiProviderProfiles.map(\.id) == ["keep-me"])
        #expect(reloaded.aiProviderProfiles[0].displayName == "Keep Me Edited")
    }

    @Test("AI: 未知模型 capability 归到 unknown，不拖垮整条 profile")
    func unknownAIModelCapabilityFallsBackWithoutDroppingProfile() throws {
        let defaults = makeIsolatedDefaults()
        let raw = """
        [
          {"baseURL":"https://api.openai.com/v1","displayName":"Keep","id":"keep-cap","isEnabled":true,"lastTestStatus":{"kind":"notTested"},"models":[{"capability":"quantum","id":"keep-cap::q","isCustom":false,"isEnabled":true,"name":"q-model","providerID":"keep-cap"}],"provider":"openAICompatible"}
        ]
        """
        defaults.set(raw, forKey: AppSettings.Keys.aiProviderProfiles)

        let loaded = AppSettings(defaults: defaults)
        #expect(loaded.aiProviderProfiles.map(\.id) == ["keep-cap"])
        #expect(loaded.aiProviderProfiles[0].models.map(\.capability) == [.unknown])
    }

    @Test("AI: provider 只有测试成功且启用后才算正式配置")
    func aiProviderProfileVerifiedState() {
        let draft = AIProviderProfile(
            id: "draft",
            provider: .deepSeek,
            lastTestStatus: .notTested
        )
        let failed = AIProviderProfile(
            id: "failed",
            provider: .deepSeek,
            lastTestStatus: .failed("401")
        )
        let disabled = AIProviderProfile(
            id: "disabled",
            provider: .deepSeek,
            isEnabled: false,
            lastTestStatus: .success(modelCount: 3)
        )
        let verified = AIProviderProfile(
            id: "verified",
            provider: .deepSeek,
            lastTestStatus: .success(modelCount: 3)
        )

        #expect(!draft.isVerifiedConfiguration)
        #expect(!failed.isVerifiedConfiguration)
        #expect(!disabled.isVerifiedConfiguration)
        #expect(verified.isVerifiedConfiguration)
    }

    @Test("AI: 工作台入口只接受有效的对话模型配置")
    func workspaceRequiresConfiguredChatModel() {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let profileID = "workspace-provider"
        let modelName = "chat-model"
        var profile = AIProviderProfile(
            id: profileID,
            provider: .openAICompatible,
            models: [
                AIModelDescriptor(
                    providerID: profileID,
                    name: modelName,
                    capability: .chat
                )
            ],
            lastTestStatus: .success(modelCount: 1)
        )
        settings.aiProviderProfiles = [profile]
        var task = settings.aiChatTask
        task.providerID = profileID
        task.modelID = modelName
        task.useCustomModel = false
        settings.aiChatTask = task

        #expect(settings.hasConfiguredChatModel)

        task.modelID = "removed-model"
        settings.aiChatTask = task
        #expect(!settings.hasConfiguredChatModel)

        task.useCustomModel = true
        task.customModelName = "custom-chat-model"
        settings.aiChatTask = task
        #expect(settings.hasConfiguredChatModel)

        profile.lastTestStatus = .failed("401")
        settings.aiProviderProfiles = [profile]
        #expect(!settings.hasConfiguredChatModel)
    }

    @Test("AI: 向量化配置在请求前区分缺失、不可用和模型能力错误")
    func embeddingSelectionPreflightValidation() throws {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let profileID = "embedding-provider"
        let chatModel = "chat-only-model"
        var profile = AIProviderProfile(
            id: profileID,
            provider: .openAICompatible,
            models: [
                AIModelDescriptor(providerID: profileID, name: chatModel, capability: .chat)
            ],
            lastTestStatus: .success(modelCount: 1)
        )
        settings.aiProviderProfiles = [profile]

        var task = settings.aiEmbeddingTask
        task.providerID = profileID
        task.useCustomModel = false
        task.modelID = ""
        settings.aiEmbeddingTask = task
        #expect(throws: AIEmbeddingError.missingModel) {
            _ = try settings.resolveEmbeddingSelection()
        }
        #expect(settings.embeddingConfigurationIssue == .missingModel)
        #expect(settings.configuredEmbeddingModelName == nil)

        task.modelID = chatModel
        settings.aiEmbeddingTask = task
        #expect(throws: AIEmbeddingError.incompatibleModel(chatModel)) {
            _ = try settings.resolveEmbeddingSelection()
        }
        #expect(settings.embeddingConfigurationIssue == .incompatibleModel(chatModel))
        #expect(settings.configuredEmbeddingModelName == nil)

        task.useCustomModel = true
        task.customModelName = "custom-embedding-model"
        settings.aiEmbeddingTask = task
        let customSelection = try settings.resolveEmbeddingSelection()
        #expect(customSelection.profile.id == profileID)
        #expect(customSelection.modelName == "custom-embedding-model")
        #expect(settings.embeddingConfigurationIssue == nil)
        #expect(settings.configuredEmbeddingModelName == "custom-embedding-model")

        profile.lastTestStatus = .failed("401")
        settings.aiProviderProfiles = [profile]
        #expect(throws: AIEmbeddingError.providerUnavailable) {
            _ = try settings.resolveEmbeddingSelection()
        }
        #expect(settings.embeddingConfigurationIssue == .providerUnavailable)
        #expect(settings.configuredEmbeddingModelName == nil)

        task.providerID = "removed-provider"
        settings.aiEmbeddingTask = task
        #expect(throws: AIEmbeddingError.missingProvider) {
            _ = try settings.resolveEmbeddingSelection()
        }
        #expect(settings.embeddingConfigurationIssue == .missingProvider)
        #expect(settings.configuredEmbeddingModelName == nil)
    }

    @Test("AI: OrcaRouter 即使填写自定义模型也不能用于向量化")
    func orcaRouterEmbeddingSelectionIsRejected() {
        let settings = AppSettings(defaults: makeIsolatedDefaults())
        let profileID = "orcarouter-provider"
        settings.aiProviderProfiles = [
            AIProviderProfile(
                id: profileID,
                provider: .orcaRouter,
                models: [
                    AIModelDescriptor(
                        providerID: profileID,
                        name: "openai/gpt-4o-mini",
                        capability: .chat
                    )
                ],
                lastTestStatus: .success(modelCount: 1)
            )
        ]

        var task = settings.aiEmbeddingTask
        task.providerID = profileID
        task.useCustomModel = true
        task.customModelName = "text-embedding-3-small"
        settings.aiEmbeddingTask = task

        #expect(throws: AIEmbeddingError.incompatibleModel("text-embedding-3-small")) {
            _ = try settings.resolveEmbeddingSelection()
        }
        #expect(settings.configuredEmbeddingModelName == nil)
    }

    @Test("AI: 工作台入口先校验 Pro，再校验对话模型")
    func workspaceEntryAccessOrder() {
        #expect(AIWorkspaceKind.agent.proFeature == .aiChat)
        #expect(AIWorkspaceKind.agent.chatModelRequiredMessageKey == "agent.workspace.chatModelRequired.message")
        #expect(AIWorkspaceKind.knowledgeRAG.proFeature == .knowledgeRAG)
        #expect(AIWorkspaceKind.knowledgeRAG.chatModelRequiredMessageKey == "workspace.chatModelRequired.message")

        switch AIWorkspaceEntryGate.access(
            isProUser: false,
            hasConfiguredChatModel: false,
            workspace: .knowledgeRAG
        ) {
        case .requiresPro(.knowledgeRAG):
            break
        default:
            Issue.record("免费用户应优先进入知识库 RAG 付费墙")
        }

        switch AIWorkspaceEntryGate.access(
            isProUser: true,
            hasConfiguredChatModel: false,
            workspace: .agent
        ) {
        case .requiresChatModel:
            break
        default:
            Issue.record("Pro 用户未配置对话模型时应展示配置引导")
        }
    }

    // MARK: - HOM-68 follow-up v9: 模型粒度参数

    @Test("AI: AIModelParameters.defaults(for:) 按 capability 返回正确默认")
    func aiCapabilityDefaults() {
        #expect(AIModelParameters.defaults(for: .chat) == AIModelParameters.summaryDefault)
        #expect(AIModelParameters.defaults(for: .embedding) == AIModelParameters.embeddingDefault)
        // unknown 当 chat 用——大多数 OpenAI-compatible /models 接口返回 owned_by
        // 推不出能力时落到 unknown，UI 还能让用户手改成 chat / embedding。
        #expect(AIModelParameters.defaults(for: .unknown) == AIModelParameters.summaryDefault)
        // 其余目录标签（rerank / vision / …）暂与 chat 共用默认，仅做分类铺垫。
        for capability in [AIModelCapability.rerank, .vision, .video, .tts, .asr] {
            #expect(AIModelParameters.defaults(for: capability) == AIModelParameters.summaryDefault)
        }
    }

    @Test("AI: AIModelCapability.inferred 识别常见关键词，默认 chat")
    func aiCapabilityInferred() {
        #expect(AIModelCapability.inferred(from: "text-embedding-3-small") == .embedding)
        #expect(AIModelCapability.inferred(from: "bge-reranker-v2") == .rerank)
        #expect(AIModelCapability.inferred(from: "gpt-4o-vision") == .vision)
        #expect(AIModelCapability.inferred(from: "sora-turbo") == .video)
        #expect(AIModelCapability.inferred(from: "tts-1-hd") == .tts)
        #expect(AIModelCapability.inferred(from: "whisper-1") == .asr)
        #expect(AIModelCapability.inferred(from: "deepseek-v4-flash") == .chat)
        #expect(AIModelCapability.unknown.iconSource == .system("questionmark.circle"))
    }

    @Test("AI: effectiveParameters 优先用模型粒度覆盖")
    func effectiveParametersUsesModelOverride() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        var overridden = AIModelParameters.summaryDefault
        overridden.temperature = 0.77
        overridden.maxCompletionTokens = 7 * 1024

        let profile = AIProviderProfile(
            id: "p1",
            provider: .openAICompatible,
            displayName: "P1",
            baseURL: "https://example.com/v1",
            models: [
                AIModelDescriptor(
                    providerID: "p1",
                    name: "gpt-test",
                    capability: .chat,
                    parameters: overridden
                )
            ]
        )
        settings.aiProviderProfiles = [profile]
        settings.aiSummaryTask.providerID = "p1"
        settings.aiSummaryTask.modelID = "gpt-test"

        let resolved = settings.effectiveParameters(for: settings.aiSummaryTask)
        #expect(resolved.temperature == 0.77)
        #expect(resolved.maxCompletionTokens == 7 * 1024)
    }

    @Test("AI: descriptor.parameters == nil 时回退到 capability 默认")
    func effectiveParametersFallsBackToCapabilityDefault() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        let profile = AIProviderProfile(
            id: "p2",
            provider: .openAICompatible,
            displayName: "P2",
            baseURL: "https://example.com/v1",
            models: [
                AIModelDescriptor(providerID: "p2", name: "txt-embed", capability: .embedding)
                // parameters 不传 → nil
            ]
        )
        settings.aiProviderProfiles = [profile]
        settings.aiEmbeddingTask.providerID = "p2"
        settings.aiEmbeddingTask.modelID = "txt-embed"

        let resolved = settings.effectiveParameters(for: settings.aiEmbeddingTask)
        #expect(resolved == AIModelParameters.embeddingDefault)
    }

    @Test("AI: 模型不存在时回退到 task.parameters")
    func effectiveParametersFallsBackToLegacyTask() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        var legacy = AIModelParameters.summaryDefault
        legacy.temperature = 0.42
        settings.aiSummaryTask.providerID = "ghost-provider"
        settings.aiSummaryTask.modelID = "ghost-model"
        settings.aiSummaryTask.parameters = legacy

        let resolved = settings.effectiveParameters(for: settings.aiSummaryTask)
        #expect(resolved.temperature == 0.42)
    }

    @Test("AI: 老版本 descriptor JSON 缺少 parameters 字段时解码为 nil")
    func descriptorParametersDecodesOptional() throws {
        // 模拟老版本（v8 之前）persisted 数据：descriptor JSON 里没有 parameters 字段。
        let legacyJSON = """
        {
          "id": "p::m",
          "providerID": "p",
          "name": "m",
          "capability": "chat",
          "isEnabled": true,
          "isCustom": false
        }
        """
        let decoded = try JSONDecoder().decode(AIModelDescriptor.self, from: Data(legacyJSON.utf8))
        #expect(decoded.parameters == nil)
        #expect(decoded.name == "m")
        #expect(decoded.capability == .chat)
    }

    @Test("AI: 显式 32K contextWindow 与默认 nil 语义等价，不算已自定义")
    func parametersEffectivelyEqualTreatsResolvedContextWindow() {
        var polluted = AIModelParameters.summaryDefault
        polluted.contextWindowTokens = 32 * 1_024
        #expect(polluted.isEffectivelyEqual(to: .summaryDefault))
        #expect(polluted.isEffectivelyDefault(for: .chat))
        #expect(polluted.isEffectivelyDefault(for: .unknown))

        var changed = polluted
        changed.temperature = 0.5
        #expect(!changed.isEffectivelyEqual(to: .summaryDefault))
        #expect(!changed.isEffectivelyDefault(for: .chat))
    }

    @Test("AI: descriptor.hasCustomizedParameters 忽略默认值副本污染")
    func descriptorHasCustomizedParametersIgnoresDefaultClone() {
        var defaultClone = AIModelParameters.summaryDefault
        defaultClone.contextWindowTokens = 32 * 1_024
        let polluted = AIModelDescriptor(
            providerID: "p",
            name: "flash",
            capability: .chat,
            parameters: defaultClone
        )
        #expect(polluted.parameters != nil)
        #expect(!polluted.hasCustomizedParameters)

        var realOverride = AIModelParameters.summaryDefault
        realOverride.topK = 80
        let customized = AIModelDescriptor(
            providerID: "p",
            name: "pro",
            capability: .chat,
            parameters: realOverride
        )
        #expect(customized.hasCustomizedParameters)

        let clean = AIModelDescriptor(providerID: "p", name: "base", capability: .chat)
        #expect(!clean.hasCustomizedParameters)
    }

    @Test("AI: 非法 provider / search mode 回退到默认")
    func aiInvalidRawValuesFallback() {
        let defaults = makeIsolatedDefaults()
        defaults.set("bad-provider", forKey: "settings.ai.provider")
        defaults.set("bad-mode", forKey: "settings.search.mode")

        let s = AppSettings(defaults: defaults)
        #expect(s.aiProvider == .openAICompatible)
        #expect(s.smartSearchMode == .keyword)
    }
}

// MARK: - W4-4 D1：RepoSortOption comparator 单元测试
//
// 把 comparator 独立测试,与 HomeViewModel 解耦 — 排序逻辑是纯函数,
// 不必走 SwiftUI / DB,几行 sort() 就能覆盖完。
@Suite("RepoSortOption")
struct RepoSortOptionTests {

    private func makeRepo(
        id: Int64,
        fullName: String = "octo/repo",
        stars: Int = 0,
        starredAt: String? = nil,
        pushedAt: String? = nil
    ) -> Repo {
        Repo(
            id: id, owner: "octo", name: "repo", fullName: fullName,
            description: nil, language: nil,
            starsCount: stars, forksCount: 0, watchersCount: 0,
            topics: nil, license: nil, homepage: nil,
            htmlUrl: "https://x", cloneUrl: nil, sshUrl: nil,
            isPrivate: false, isFork: false, isArchived: false, isStarred: true,
            pushedAt: pushedAt, createdAt: nil, updatedAt: nil,
            starredAt: starredAt, cachedAt: nil
        )
    }

    @Test("starredAtDesc: 最近 star 在前")
    func starredAtDesc() {
        let a = makeRepo(id: 1, starredAt: "2026-01-01T00:00:00Z")
        let b = makeRepo(id: 2, starredAt: "2026-05-01T00:00:00Z")
        let sorted = [a, b].sorted(by: RepoSortOption.starredAtDesc.comparator)
        #expect(sorted.map(\.id) == [2, 1])
    }

    @Test("nameAsc / nameDesc")
    func nameSort() {
        let a = makeRepo(id: 1, fullName: "zoo/swift")
        let b = makeRepo(id: 2, fullName: "Apple/Swift")
        let c = makeRepo(id: 3, fullName: "ggerganov/llama.cpp")

        let asc = [a, b, c].sorted(by: RepoSortOption.nameAsc.comparator)
        #expect(asc.map(\.id) == [2, 3, 1], "大小写不敏感升序: Apple < ggerganov < zoo")

        let desc = [a, b, c].sorted(by: RepoSortOption.nameDesc.comparator)
        #expect(desc.map(\.id) == [1, 3, 2])
    }

    @Test("starsDesc / starsAsc")
    func starsSort() {
        let a = makeRepo(id: 1, stars: 100)
        let b = makeRepo(id: 2, stars: 5)
        let c = makeRepo(id: 3, stars: 1000)
        let desc = [a, b, c].sorted(by: RepoSortOption.starsDesc.comparator)
        #expect(desc.map(\.id) == [3, 1, 2])
        let asc = [a, b, c].sorted(by: RepoSortOption.starsAsc.comparator)
        #expect(asc.map(\.id) == [2, 1, 3])
    }

    @Test("updatedDesc 用 pushedAt")
    func updatedSort() {
        let a = makeRepo(id: 1, pushedAt: "2026-05-01T00:00:00Z")
        let b = makeRepo(id: 2, pushedAt: "2026-05-30T00:00:00Z")
        let c = makeRepo(id: 3, pushedAt: nil)
        let desc = [a, b, c].sorted(by: RepoSortOption.updatedDesc.comparator)
        #expect(desc.first?.id == 2)
        #expect(desc.last?.id == 3, "nil pushedAt 应排到末尾")
    }
}

// MARK: - HOM-126：AutoTidySettings 持久化 + 排序
//
// 验证 AutoTidySettings 的默认值、持久化往返、`sortOrder.pick` 行为，
// 以及 Codable forward-compat（缺字段 fallback）。
// 这些都是纯函数 / UserDefaults，无需 SwiftUI / DB / AI 调用。
@MainActor
@Suite("AutoTidySettings")
struct AutoTidySettingsTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "test.starcat.autotidy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeRepo(id: Int64, starredAt: String? = nil) -> Repo {
        Repo(
            id: id, owner: "octo", name: "repo", fullName: "octo/r\(id)",
            description: nil, language: nil,
            starsCount: 0, forksCount: 0, watchersCount: 0,
            topics: nil, license: nil, homepage: nil,
            htmlUrl: "https://x", cloneUrl: nil, sshUrl: nil,
            isPrivate: false, isFork: false, isArchived: false, isStarred: true,
            pushedAt: nil, createdAt: nil, updatedAt: nil,
            starredAt: starredAt, cachedAt: nil
        )
    }

    @Test("默认值与 HOM-126 任务描述一致（开关关 + 启动/同步触发 + 定期关 + 1h + 50 + 最近 star + 仅标签 + 90%）")
    func defaultMatchesTaskSpec() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        let t = s.autoTidySettings
        #expect(t.enabled == false, "总开关默认关")
        #expect(t.triggerOnLaunch == true)
        #expect(t.triggerOnSync == true)
        #expect(t.triggerScheduled == false, "定期默认关，避免新手烧 quota")
        #expect(t.scheduledIntervalHours == 1, "定期间隔默认 1 小时")
        #expect(t.maxPerRun == 50)
        #expect(t.sortOrder == .recentlyStarred)
        #expect(t.generateSummary == false, "默认只跑标签，摘要烧 token 更多")
        #expect(t.generateTags == true)
        #expect(s.githubStarListAutoGroupingSettings.enabled == false, "后台 GitHub 写入默认必须关闭")
        #expect(s.githubStarListAutoGroupingSettings.triggerOnLaunch == true)
        #expect(s.githubStarListAutoGroupingSettings.triggerOnSync == true)
        #expect(s.githubStarListAutoGroupingSettings.triggerScheduled == false)
        #expect(s.githubStarListAutoGroupingSettings.scheduledIntervalHours == 1)
        #expect(s.githubStarListAutoGroupingSettings.maxPerRun == 50)
        #expect(s.githubStarListAutoGroupingSettings.sortOrder == .recentlyStarred)
        #expect(s.githubStarListAutoGroupingSettings.confidenceThreshold == 0.90)
        #expect(s.githubStarListAutoGroupingSettings.attemptedRepositoryIDs.isEmpty)
        #expect(t.useConfidenceThreshold == true, "默认启用阈值过滤，保险地只应用高置信度标签")
        #expect(t.confidenceThreshold == 0.90)
        #expect(t.lastRunAt == nil)
        #expect(t.lastRunStats == nil)
    }

    @Test("设置后重新读取应保留全部字段")
    func roundTripPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)

        var t = s1.autoTidySettings
        t.enabled = true
        t.triggerScheduled = true
        t.scheduledIntervalHours = 6
        t.maxPerRun = 200
        t.sortOrder = .random
        t.generateSummary = true
        t.useConfidenceThreshold = false
        t.confidenceThreshold = 0.75
        t.lastRunAt = Date(timeIntervalSince1970: 1_700_000_000)
        t.lastRunStats = AutoTidyLastRunStats(total: 50, applied: 40, ignored: 5, failed: 5)
        s1.autoTidySettings = t
        s1.githubStarListAutoGroupingSettings = GitHubStarListAutoGroupingSettings(
            enabled: true,
            triggerOnLaunch: false,
            triggerOnSync: false,
            triggerScheduled: true,
            scheduledIntervalHours: 6,
            maxPerRun: 200,
            sortOrder: .earliestStarred,
            confidenceThreshold: 0.80,
            attemptedRepositoryIDs: [11, 22],
            attemptConfigurationFingerprint: "rules-v1"
        )

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.autoTidySettings.enabled == true)
        #expect(s2.autoTidySettings.triggerScheduled == true)
        #expect(s2.autoTidySettings.scheduledIntervalHours == 6)
        #expect(s2.autoTidySettings.maxPerRun == 200)
        #expect(s2.autoTidySettings.sortOrder == .random)
        #expect(s2.autoTidySettings.generateSummary == true)
        #expect(s2.githubStarListAutoGroupingSettings.enabled == true)
        #expect(s2.githubStarListAutoGroupingSettings.triggerOnLaunch == false)
        #expect(s2.githubStarListAutoGroupingSettings.triggerOnSync == false)
        #expect(s2.githubStarListAutoGroupingSettings.triggerScheduled == true)
        #expect(s2.githubStarListAutoGroupingSettings.scheduledIntervalHours == 6)
        #expect(s2.githubStarListAutoGroupingSettings.maxPerRun == 200)
        #expect(s2.githubStarListAutoGroupingSettings.sortOrder == .earliestStarred)
        #expect(s2.githubStarListAutoGroupingSettings.confidenceThreshold == 0.80)
        #expect(s2.githubStarListAutoGroupingSettings.attemptedRepositoryIDs == [11, 22])
        #expect(s2.githubStarListAutoGroupingSettings.attemptConfigurationFingerprint == "rules-v1")
        #expect(s2.autoTidySettings.useConfidenceThreshold == false)
        #expect(s2.autoTidySettings.confidenceThreshold == 0.75, "用户值在 toggle 关掉时也应保留，便于再次开启时还原")
        #expect(s2.autoTidySettings.lastRunAt?.timeIntervalSince1970 == 1_700_000_000)
        #expect(s2.autoTidySettings.lastRunStats?.applied == 40)
        #expect(s2.autoTidySettings.lastRunStats?.failed == 5)
    }

    @Test("Codable: 缺字段时回落到 default 字段值")
    func decodeForwardCompat() throws {
        // 模拟未来某个老 build 写的 JSON：只含部分字段，缺新字段也不应失败
        let partialJSON = #"{"enabled":true,"maxPerRun":123}"#
        let decoded = try JSONDecoder().decode(AutoTidySettings.self, from: Data(partialJSON.utf8))
        #expect(decoded.enabled == true)
        #expect(decoded.maxPerRun == 123)
        // 缺字段走 default
        #expect(decoded.sortOrder == .recentlyStarred)
        #expect(decoded.confidenceThreshold == 0.90)
        #expect(decoded.useConfidenceThreshold == true, "老 build 没写本字段，应该回落到 default = true（保持 v1 行为）")
        #expect(decoded.generateTags == true)
        #expect(decoded.generateSummary == false)
        #expect(decoded.scheduledIntervalHours == 1, "老 build 无定期间隔字段，回落默认 1 小时")
    }

    @Test("scheduledIntervalHours: 越界值会被 clamp 到 1...24")
    func scheduledIntervalHoursClamped() {
        #expect(AutoTidySettings.clampScheduledIntervalHours(0) == 1)
        #expect(AutoTidySettings.clampScheduledIntervalHours(25) == 24)
        #expect(AutoTidySettings.clampScheduledIntervalHours(3) == 3)

        // 直接写字段可能越界；调度器读的秒级派生仍必须安全 clamp。
        var t = AutoTidySettings.default
        t.scheduledIntervalHours = 48
        #expect(t.scheduledIntervalSeconds == TimeInterval(24 * 60 * 60))

        let built = AutoTidySettings(
            enabled: false,
            triggerOnLaunch: true,
            triggerOnSync: true,
            triggerScheduled: true,
            scheduledIntervalHours: 99,
            maxPerRun: 50,
            sortOrder: .recentlyStarred,
            generateSummary: false,
            generateTags: true,
            useConfidenceThreshold: true,
            confidenceThreshold: 0.9,
            lastRunAt: nil,
            lastRunStats: nil
        )
        #expect(built.scheduledIntervalHours == 24)
        #expect(built.scheduledIntervalSeconds == TimeInterval(24 * 60 * 60))
    }

    @Test("GitHub Lists 自动分组设置从旧 AutoTidy JSON 一次迁移并限制阈值")
    func migratesIndependentGitHubListGroupingSettings() {
        let legacy = #"{"generateGitHubListGrouping":true,"githubListGroupingConfidenceThreshold":0.87}"#
        let migrated = GitHubStarListAutoGroupingSettings.migratedFromLegacyAutoTidyJSON(legacy)
        #expect(migrated?.enabled == true)
        #expect(migrated?.confidenceThreshold == 0.87)
        #expect(GitHubStarListAutoGroupingSettings(enabled: true, confidenceThreshold: 0.2).confidenceThreshold == 0.5)
        #expect(GitHubStarListAutoGroupingSettings(enabled: true, confidenceThreshold: 2).confidenceThreshold == 1)
    }

    @Test("GitHub Lists 自动分组旧 JSON 补齐独立触发与范围默认值")
    func decodesGitHubListGroupingForwardCompat() throws {
        let partialJSON = #"{"enabled":true,"confidenceThreshold":0.8}"#
        let decoded = try JSONDecoder().decode(
            GitHubStarListAutoGroupingSettings.self,
            from: Data(partialJSON.utf8)
        )

        #expect(decoded.triggerOnLaunch == true)
        #expect(decoded.triggerOnSync == true)
        #expect(decoded.triggerScheduled == false)
        #expect(decoded.scheduledIntervalHours == 1)
        #expect(decoded.maxPerRun == 50)
        #expect(decoded.sortOrder == .recentlyStarred)
        #expect(decoded.attemptedRepositoryIDs.isEmpty)
        #expect(decoded.attemptConfigurationFingerprint == nil)
        #expect(GitHubStarListAutoGroupingSettings.clampScheduledIntervalHours(0) == 1)
        #expect(GitHubStarListAutoGroupingSettings.clampScheduledIntervalHours(25) == 24)
        #expect(GitHubStarListAutoGroupingSettings.clampMaxPerRun(1) == 5)
        #expect(GitHubStarListAutoGroupingSettings.clampMaxPerRun(600) == 500)
    }

    @Test("makeBatchOptions: 只勾摘要 → actions={summary}, autoApply=false")
    func batchOptionsSummaryOnly() {
        var t = AutoTidySettings.default
        t.enabled = true
        t.generateSummary = true
        t.generateTags = false
        let opts = t.makeBatchOptions()
        #expect(opts.actions == [.summary])
        #expect(opts.autoApplyTags == false)
    }

    @Test("makeBatchOptions: 勾了标签 → 自动应用并允许空词表冷启动")
    func batchOptionsAutoApply() {
        var t = AutoTidySettings.default
        t.enabled = true
        let opts = t.makeBatchOptions()
        #expect(opts.actions == [.tags])
        #expect(opts.autoApplyTags == true)
        #expect(opts.autoCreateMissingTags == true)
        #expect(opts.confidenceThreshold == 0.90)
    }

    @Test("makeBatchOptions: useConfidenceThreshold=false 时把 confidenceThreshold 降级为 0（不过滤）")
    func batchOptionsThresholdDisabled() {
        var t = AutoTidySettings.default
        t.enabled = true
        t.useConfidenceThreshold = false
        t.confidenceThreshold = 0.75  // 用户历史值，should be preserved in settings but not passed down
        let opts = t.makeBatchOptions()
        #expect(opts.confidenceThreshold == 0, "toggle 关掉后下游收到 0，等价于不过滤、所有 AI 建议都应用")
        // 用户值未被破坏（仍保留在 settings 字段中），便于再次开启时还原
        #expect(t.confidenceThreshold == 0.75)
    }

    @Test("仓库分组全局开关不依赖标签自动整理总开关")
    func githubListGroupingHasIndependentGlobalSwitch() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.autoTidySettings.enabled = false
        settings.githubStarListAutoGroupingSettings.enabled = true

        #expect(settings.autoTidySettings.hasEnabledBackgroundAction == false)
        #expect(settings.githubStarListAutoGroupingSettings.enabled == true)
        #expect(settings.githubStarListAutoGroupingSettings.confidenceThreshold == 0.90)
    }

    @Test("pick(recentlyStarred): 取最近 star 在前的 N 条")
    func pickRecentlyStarred() {
        let repos = [
            makeRepo(id: 1, starredAt: "2026-01-01T00:00:00Z"),
            makeRepo(id: 2, starredAt: "2026-05-01T00:00:00Z"),
            makeRepo(id: 3, starredAt: "2026-03-01T00:00:00Z"),
        ]
        let picked = AutoTidySortOrder.recentlyStarred.pick(from: repos, limit: 2)
        #expect(picked.map(\.id) == [2, 3])
    }

    @Test("pick(earliestStarred): 取最早 star 在前的 N 条，nil 排末")
    func pickEarliestStarred() {
        let repos = [
            makeRepo(id: 1, starredAt: "2026-01-01T00:00:00Z"),
            makeRepo(id: 2, starredAt: nil),
            makeRepo(id: 3, starredAt: "2026-03-01T00:00:00Z"),
        ]
        let picked = AutoTidySortOrder.earliestStarred.pick(from: repos, limit: 3)
        // 1 (earliest), 3 (later), 2 (nil → 末)
        #expect(picked.map(\.id) == [1, 3, 2])
    }

    @Test("pick(limit=0): 返回空")
    func pickZeroLimit() {
        let repos = [makeRepo(id: 1)]
        let picked = AutoTidySortOrder.recentlyStarred.pick(from: repos, limit: 0)
        #expect(picked.isEmpty)
    }
}

// MARK: - X2 RepoContextPacker 偏好（§0.3 X1）

/// X2（2026-06-13）：验证 3 个 RepoContextPacker 偏好字段的默认值 + 持久化往返。
///
/// 关键覆盖：
///   1. 默认值与 PackInput / TierTruncation 缺省值对齐（true / 8000 / 80）
///   2. 写入后新建实例能从 UserDefaults 读回
///   3. AppSettings 自身**不**对入参做 clamp——保护逻辑在 SwiftUI Stepper(in:) UI 层；
///      此测试只验证持久化的"诚实回读"语义（写多少读多少），防止有人加了"偷偷 clamp"
///      逻辑后破坏 Stepper 显示行为。真正 UI 层 clamp 由 SettingsView snapshot 测兜底。
@MainActor
@Suite("AppSettings.RepoContextPacker")
struct AppSettingsRepoContextTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "test.starcat.appsettings.repocontext.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("默认值：enabled=true / tokenBudget=8000 / tier1MaxLines=80")
    func defaults() {
        let s = AppSettings(defaults: makeIsolatedDefaults())
        #expect(s.aiRepoContextEnabled == true)
        #expect(s.aiRepoContextTokenBudget == 8000)
        #expect(s.aiRepoContextTier1MaxLines == 80)
    }

    @Test("写入后新建实例能正确回读 3 个字段")
    func roundTripPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        s1.aiRepoContextEnabled = false
        s1.aiRepoContextTokenBudget = 16000
        s1.aiRepoContextTier1MaxLines = 160

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.aiRepoContextEnabled == false)
        #expect(s2.aiRepoContextTokenBudget == 16000)
        #expect(s2.aiRepoContextTier1MaxLines == 160)
    }

    @Test("out-of-range 值会被原样持久化（clamp 由 Stepper UI 层负责）")
    func outOfRangeValuesPassThroughUnclamped() {
        // 行为契约：AppSettings 不对入参做 clamp（避免和 SwiftUI Stepper UI 重复约束）。
        // 此测试锁定"诚实回读"语义，防止以后误加"偷偷 clamp"破坏 Stepper 显示。
        let defaults = makeIsolatedDefaults()
        let s = AppSettings(defaults: defaults)
        s.aiRepoContextTokenBudget = 999_999
        s.aiRepoContextTier1MaxLines = -5

        #expect(s.aiRepoContextTokenBudget == 999_999)
        #expect(s.aiRepoContextTier1MaxLines == -5)

        // 新实例同样回读非 clamp 值
        let s2 = AppSettings(defaults: defaults)
        #expect(s2.aiRepoContextTokenBudget == 999_999)
        #expect(s2.aiRepoContextTier1MaxLines == -5)
    }
}

@MainActor
@Suite("AppSettings.SemanticIndexLastPrefetch")
struct AppSettingsSemanticIndexLastPrefetchTests {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "starcat.tests.semanticIndexLastPrefetch.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("Unable to create isolated UserDefaults")
        }
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test("写入后新建实例能回读上次预拉时间和计数")
    func roundTripPersists() {
        let defaults = makeIsolatedDefaults()
        let s1 = AppSettings(defaults: defaults)
        let finishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        s1.semanticIndexLastPrefetch = SemanticIndexPrefetchLastRun(
            finishedAt: finishedAt,
            processed: 151,
            total: 1939,
            failures: 0,
            outcome: .completed,
            failureMessage: nil
        )

        let s2 = AppSettings(defaults: defaults)
        #expect(s2.semanticIndexLastPrefetch?.processed == 151)
        #expect(s2.semanticIndexLastPrefetch?.total == 1939)
        #expect(s2.semanticIndexLastPrefetch?.failures == 0)
        #expect(s2.semanticIndexLastPrefetch?.outcome == .completed)
        #expect(s2.semanticIndexLastPrefetch?.finishedAt.timeIntervalSince1970 == 1_700_000_000)
    }
}
