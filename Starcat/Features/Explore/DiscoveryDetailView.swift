//
//  DiscoveryDetailView.swift
//  Starcat
//
//  探索页右栏详情。
//
//  设计意图：
//  - Discovery 列表来自公共探索后端，详情页不直接写入本地 repos 主表；
//  - README 渲染复用 owner/repo 维度的公共缓存链路，与 Trending 语义一致；
//  - Star 行为仍复用 StarActionService，成功后由 GitHub 真值写入本地数据库；
//  - 已 star 时详情 body 走 `RepoDetailInsightsHost`，与星标模块同一套 README / 洞察切换。
//

import SwiftUI

struct DiscoveryDetailView: View {

    let item: DiscoveryRepoDTO?
    let supplementalHeader: AnyView?
    let requiresCompleteMetadata: Bool
    let xProjectsSource: XProjectsDetailContext?

    init(item: DiscoveryRepoDTO?, supplementalHeader: AnyView? = nil, requiresCompleteMetadata: Bool = false,
         xProjectsSource: XProjectsDetailContext? = nil) {
        self.item = item
        self.supplementalHeader = supplementalHeader
        self.requiresCompleteMetadata = requiresCompleteMetadata
        self.xProjectsSource = xProjectsSource
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let item {
                DiscoveryScaffoldShell(
                    item: item, supplementalHeader: supplementalHeader,
                    requiresCompleteMetadata: requiresCompleteMetadata, xProjectsSource: xProjectsSource
                )
                    // 元数据更新交给 task(id: item)，保持 Scaffold 与 README WebView 身份。
                    .detailContentTransition()
            } else {
                RepoDetailNoSelectionPlaceholder(messageKey: "explore.detail.empty")
                    .id("explore-empty")
                    .detailContentTransition()
            }
        }
    }
}

private struct DiscoveryScaffoldShell: View {

    let item: DiscoveryRepoDTO
    let supplementalHeader: AnyView?
    let requiresCompleteMetadata: Bool
    let xProjectsSource: XProjectsDetailContext?

    @Environment(AppDependencies.self) private var dependencies
    @Environment(AuthSession.self) private var authSession
    @Environment(HomeViewModel.self) private var homeViewModel
    @Environment(\.starcatReduceMotion) private var reduceMotion

    @State private var presentation = DiscoveryDetailPresentation()
    @State private var readmeVM: ReadmeViewModel?
    /// 来源说明和仓库使用同一份展示快照，旧页退场时不能提前换成下一仓库的证据。
    @State private var displayedSupplementalHeader: AnyView?
    @State private var displayedXProjectsSource: XProjectsDetailContext?
    @State private var isContentVisible = false

    private struct MetadataLoadKey: Equatable {
        let requestID: UUID?
        let scope: RepoDetailDatabaseScope
    }

    private var contentAnimation: Animation {
        .easeOut(duration: reduceMotion ? 0.06 : 0.12)
    }

    var body: some View {
        let metadataKey = MetadataLoadKey(
            requestID: presentation.metadataRequestID, scope: RepoDetailDatabaseScope(dependencies)
        )
        Group {
            if let displayRepo = presentation.repo, let readmeVM {
                scaffold(for: displayRepo, readmeVM: readmeVM)
                    .opacity(isContentVisible ? 1 : 0)
                    .blur(radius: reduceMotion || isContentVisible ? 0 : 10)
                    .allowsHitTesting(isContentVisible && displayRepo.id == item.repoID)
                    .accessibilityHidden(!isContentVisible || displayRepo.id != item.repoID)
                    .onAppear {
                        // 首次挂载后再入场，避免 task 同帧写入仓库与可见态时被 SwiftUI 合并。
                        withAnimation(contentAnimation) {
                            isContentVisible = true
                        }
                    }
            } else {
                VStack(spacing: 16) {
                    ListLoadingSkeleton(rowCount: 1, rowHeight: 110)
                    ReadmeSkeletonView()
                }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 同一仓库的 Awesome 缓存刷新只会改变 description / createdAt / updatedAt 等元数据，
        // repoID 不变；任务必须跟随完整快照，否则 @State 会继续展示刷新前的空字段。
        .task(id: item) {
            await resolveRepo()
        }
        // 资料补齐是独立任务：快照、README 和入场动效均已就绪，网络等待只影响缺失字段。
        // 重试更换请求身份，SwiftUI 会取消上一任务；宿主和 WebView 始终保持原有身份。
        .task(id: metadataKey) {
            guard metadataKey.scope.isReady, let requestID = metadataKey.requestID,
                  let repo = presentation.repo else { return }
            await presentation.resolveMetadata(requestID: requestID, registry: dependencies.starredRegistry) {
                try await PublicRepoMetadataResolver.resolve(
                    owner: repo.owner, name: repo.name,
                    repository: dependencies.repoRepository, apiClient: dependencies.apiClient,
                    isCurrent: {
                        RepoDetailDatabaseScope(dependencies) == metadataKey.scope
                            && presentation.metadataRequestID == requestID
                    }
                )
            }
        }
        .onChange(of: dependencies.starredRegistry.ids) { _, _ in
            // 历史列表不随 Star 消失；来自其它窗口或同步的变化也必须立即反映在当前详情。
            if let repo = presentation.repo {
                presentation.repo = dependencies.starredRegistry.applyingDisplayState(to: repo)
            }
        }
    }

    private func scaffold(for repo: Repo, readmeVM: ReadmeViewModel) -> some View {
        RepoDetailScaffold(
            repo: repo,
            viewData: RepoDetailViewData(
                hero: RepoDetailHero(repo: repo),
                trailingActions: trailingActions(for: repo),
                translation: repo.id != 0 ? ReadmeTranslationContext(fullName: repo.fullName) : nil,
                backendHint: nil,
                loadsMissingSubscriberCount: !requiresCompleteMetadata,
                xProjectsSource: repo.id == item.repoID ? xProjectsSource : displayedXProjectsSource
            ),
            starHelpKey: repo.isStarred ? "repo.unstar" : "repo.star",
            onStarTapped: { cleanupScope in
                try await handleStarTapped(repo: repo, cleanupScope: cleanupScope)
            },
            body: { onScrollReport in
                VStack(spacing: 0) {
                    if presentation.metadataFailed {
                        HStack {
                            Label("error.loadFailed", systemImage: "wifi.exclamationmark")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("action.retry") {
                                presentation.retryMetadata()
                            }
                        }
                        .padding(16)
                        .transition(.opacity)
                        Divider()
                    }
                    // 当前仓库使用最新说明；切仓退场时才保留旧快照，避免反馈状态滞后。
                    if let header = DiscoveryHeaderSnapshotPolicy.resolve(
                        displayedID: repo.id,
                        selectedID: item.repoID,
                        current: supplementalHeader,
                        snapshot: displayedSupplementalHeader
                    ) {
                        header
                        Divider()
                    }
                    DiscoveryReadmeContent(repo: repo, onScrollReport: onScrollReport)
                        .environment(readmeVM)
                }
                .animation(contentAnimation, value: presentation.metadataFailed)
            }
        )
    }

    private func trailingActions(for repo: Repo) -> [RepoDetailAction] {
        guard authSession.state.isAuthenticated, repo.isStarred else {
            return []
        }
        return [.share, .ai]
    }

    /// 只切换展示快照，不给 Scaffold 或 WebView 加仓库 .id；正文沿用已有文档就绪交接。
    private func resolveRepo() async {
        let isInitialPresentation = presentation.repo == nil
        if let displayRepo = presentation.repo, displayRepo.id != item.repoID {
            // 完成回调仅控制视觉交接；快速连点取消的任务不能再发布旧仓库。
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withAnimation(contentAnimation, completionCriteria: .removed) {
                    isContentVisible = false
                } completion: {
                    continuation.resume()
                }
            }
        }
        guard !Task.isCancelled else { return }
        // Hero 先使用当前行的真实快照；公共资料由另一 task 补齐，
        // README 立即走自己的缓存 / 网络 / 文档 ready 链路，不能互相阻塞。
        presentation.present(
            item: item, requiresCompleteMetadata: requiresCompleteMetadata,
            registry: dependencies.starredRegistry
        )
        displayedSupplementalHeader = supplementalHeader
        displayedXProjectsSource = xProjectsSource
        loadReadmeIfNeeded()
        // 新页先展示元信息与真实加载状态，README 自身仍等当前文档 ready 才交出骨架。
        // 同仓刷新不重播；A → B → A 打断退场时也要恢复仍保留的 A。
        if !isInitialPresentation && !isContentVisible {
            withAnimation(contentAnimation) {
                isContentVisible = true
            }
        }
    }

    private func handleStarTapped(
        repo: Repo,
        cleanupScope: RepositoryUnstarCleanupScope?
    ) async throws {
        guard authSession.state.isAuthenticated else {
            authSession.requestLoginSheet()
            return
        }
        if let cleanupScope {
            try await dependencies.starActionService.unstar(repo: repo, cleanupScope: cleanupScope)
        } else {
            try await dependencies.starActionService.toggle(repo: repo)
        }

        // Star 请求可能在用户切到另一仓库后才结束；只更新当前展示快照，
        // 不能把闭包捕获的旧 repo / item 写回稳定宿主，也不为 Star 状态重载 README。
        if let currentRepo = presentation.repo {
            presentation.repo = dependencies.starredRegistry.applyingDisplayState(to: currentRepo)
        }
        // 只有远端 Star/Unstar 成功才同步反馈；失败不能清掉用户原有的“不感兴趣”。
        await dependencies.dailyRecommendationStore.excludeStarred(dependencies.starredRegistry.ids)

        await homeViewModel.refreshAfterExternalStarChange()
    }

    private func ensureReadmeViewModel() -> ReadmeViewModel {
        if let readmeVM {
            return readmeVM
        }
        let model = ReadmeViewModel(
            api: dependencies.readmeAPI,
            availability: dependencies.readmeAvailability
        )
        readmeVM = model
        return model
    }

    private func loadReadmeIfNeeded() {
        guard let repo = presentation.repo else {
            readmeVM?.reset()
            return
        }
        ensureReadmeViewModel().loadTrending(
            owner: repo.owner,
            repo: repo.name,
            isLoggedIn: authSession.state.isAuthenticated
        )
    }
}

/// 同仓状态实时更新，切仓退场仍使用旧仓快照，不能把新仓来源提前显示在旧详情上。
enum DiscoveryHeaderSnapshotPolicy {
    static func resolve<Content>(
        displayedID: Int64, selectedID: Int64, current: Content?, snapshot: Content?
    ) -> Content? {
        displayedID == selectedID ? current : snapshot
    }
}

private struct DiscoveryReadmeContent: View {

    let repo: Repo
    let onScrollReport: (RepoDetailScrollReport) -> Void

    @Environment(ReadmeViewModel.self) private var readmeVM
    @Environment(ReadmeTranslationViewModel.self) private var translationVM
    @Environment(AppSettings.self) private var settings
    @Environment(AuthSession.self) private var authSession

    var body: some View {
        // 已 star 时与星标详情共用 README / 洞察切换；README 仍走探索的 owner/repo 缓存。
        RepoDetailInsightsHost(repo: repo, onScrollReport: onScrollReport) {
            ReadmeStateView(
                state: readmeVM.state,
                contentScope: .trending(owner: repo.owner, repo: repo.name),
                baseURL: URL(string: repo.htmlUrl).map(ReadmeWebView.repositoryContentBaseURL),
                onScrollReportChange: onScrollReport,
                // Discovery repo 是公共探索快照，README 缓存必须按 owner/repo 走 trending 路径。
                // 翻译缓存已经是磁盘 owner/repo 维度，和未 star 的公开 repo 语义一致。
                translationControl: repo.id != 0 ? ReadmeTranslationControl(
                    repo: repo,
                    translationVM: translationVM,
                    settings: settings
                ) : nil,
                starHistoryRepo: repo,
                parentHandlesRepositoryTransition: true
            ) {
                readmeVM.loadTrending(
                    owner: repo.owner,
                    repo: repo.name,
                    isLoggedIn: authSession.state.isAuthenticated,
                    forceRefresh: true
                )
            } onLogin: {
                authSession.requestLoginSheet()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
