//
//  DailyRecommendationCardsView.swift
//  Starcat
//
//  每日发现的原生业务宿主。WKWebView 呈现大圆角卡片，推荐批次、Star 写入和外链
//  由原生处理；网页不保存另一份 Star、反馈或浏览进度。
//

import AppKit
import SwiftUI

/// 保留整窗透明材质与原生业务处理，仅将项目卡片的布局和动画交给本地网页。
struct DailyRecommendationCardsView: View {
    @Bindable var store: DailyRecommendationStore
    let onClose: () -> Void
    let onRetry: () async -> Void
    let onNextBatch: () async -> Bool
    let onPresented: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @State private var starFeedback: DailyRecommendationWebSnapshot.StarFeedback?
    @State private var actionFailed = false
    @State private var isPerformingAction = false
    /// 换批反馈覆盖取数、理由与头像准备全过程，不能只跟随网络请求状态。
    @State private var isChangingBatch = false
    @State private var isVisible = false
    @State private var rendererFailed = false
    @State private var rendererRevision = 0
    @State private var actionTask: Task<Void, Never>?

    private var controlsBusy: Bool {
        store.isLoading || isPerformingAction || starFeedback?.phase == .pending
    }

    private var context: String {
        DailyRecommendationWebSnapshot.context(
            accountID: store.accountID, revision: dependencies.databaseScopeRevision, state: store.state
        )
    }

    /// 快照只包含可显示项目，完整 Stars、候选池、账户凭据和内部模型分数不传网页。
    private var snapshot: DailyRecommendationWebSnapshot {
        let identity = context
        let emptyKey = store.accountID == nil ? "sidebar.loginPrompt" :
            store.errorKey ?? store.batchMessageKey ??
            (store.state.hasGeneratedBatch ? "recommendations.daily.done" : store.emptyKey)
        return DailyRecommendationWebSnapshot(
            context: identity,
            items: store.visibleItems.map { item in
                .init(item, revealed: store.state.revealedIDs.contains(item.repoID),
                      explanation: dependencies.dailyRecommendationExplanationStore.text(
                         for: item, locale: locale.identifier, isPro: dependencies.entitlementGate.isProUser),
                       canRetryExplanation: dependencies.dailyRecommendationExplanationStore.canRetry(
                         for: item, locale: locale.identifier, isPro: dependencies.entitlementGate.isProUser),
                       coverImageDataURI: dependencies.dailyRecommendationAvatarStore.dataURI(
                         for: item, accountID: store.accountID, revision: dependencies.databaseScopeRevision))
            },
            labels: DailyRecommendationWebSnapshot.localizedLabels,
            date: store.state.generatedAt.map { $0.formatted(.dateTime.year().month().day().locale(locale)) } ?? "",
            locale: locale.identifier.replacingOccurrences(of: "_", with: "-").components(separatedBy: "@")[0],
            dark: colorScheme == .dark, reduceMotion: reduceMotion, scale: Double(interfaceScale.multiplier),
            loading: store.isLoading || isChangingBatch, busy: controlsBusy,
            message: (store.errorKey ?? store.batchMessageKey).map { String.l10n($0) },
            emptyMessage: String.l10n(emptyKey),
            canRetry: store.accountID != nil,
            canChangeBatch: store.accountID != nil && (!store.visibleItems.isEmpty || store.state.candidatePool != nil),
            canSetAutoShow: store.accountID != nil && store.hasLoadedState,
            showsOnLaunch: store.state.showsOnLaunch,
            starFeedback: starFeedback?.context == identity ? starFeedback : nil
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            DailyRecommendationBackdrop()
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            DailyRecommendationWebView(snapshot: snapshot, onAction: handle, onFailure: { rendererFailed = true })
                .id(rendererRevision)
                .ignoresSafeArea()
            if rendererFailed {
                VStack(spacing: 14) {
                    Text("recommendations.daily.failed")
                        .foregroundStyle(.secondary)
                    Button("recommendations.daily.retry") {
                        rendererFailed = false
                        rendererRevision += 1
                    }
                    .buttonStyle(.bordered)
                }
                .font(interfaceScale.font(.body))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial)
            }
            header
                .padding(.horizontal, 22)
                .padding(.top, 22)
        }
        .onAppear { isVisible = true }
        .onDisappear {
            isVisible = false
            actionTask?.cancel()
        }
        .alert("recommendations.daily.operationFailed", isPresented: $actionFailed) {
            Button("common.ok", role: .cancel) {}
        }
        .onExitCommand(perform: onClose)
    }

    /// 品牌、日期与关闭共用原生页头，避免网页内容宽度把日期和窗口关闭按钮拉开。
    private var header: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                // 读取当前渠道的正式图标，与 About、启动页保持一致，不再使用网页占位标记。
                Image(nsImage: DockIconStyle.originalImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                Text(verbatim: "Starcat")
                    .font(interfaceScale.font(.bodyEmphasis))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 16)
            Text(verbatim: snapshot.date)
                .font(interfaceScale.font(.caption))
                .foregroundStyle(.primary)
                .lineLimit(1)
            SheetCloseButton(action: onClose)
        }
        // 局部材质为品牌、日期和系统关闭按钮提供稳定底色，不再依赖整窗灰幕衬托。
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    /// 浏览确认来自实际渲染的卡片；读取进度不等待整个批次浏览完成才落盘。
    private func handle(_ action: DailyRecommendationWebAction) -> Bool {
        guard isVisible else { return false }
        if action == .close { onClose(); return true }
        if case let .presented(id) = action {
            onPresented()
            guard !store.state.revealedIDs.contains(id) else { return true }
            let identity = context
            Task {
                guard isVisible, context == identity else { return }
                await store.reveal(id)
            }
            return true
        }
        guard !controlsBusy else { return false }
        switch action {
        case let .star(id, requestID, identity):
            guard context == identity,
                  let item = store.visibleItems.first(where: { $0.repoID == id }) else { return false }
            startStar(item, requestID: requestID, context: identity)
        case let .details(id):
            if let item = store.visibleItems.first(where: { $0.repoID == id }) { openDetail(item) }
        case .dismiss, .revealAll, .nextBatch, .retry, .setAutoShow:
            let identity = context
            isPerformingAction = true
            isChangingBatch = action == .nextBatch
            actionTask = Task {
                defer {
                    isPerformingAction = false
                    isChangingBatch = false
                }
                guard !Task.isCancelled, isVisible, context == identity else { return }
                switch action {
                case let .dismiss(id): await store.dismiss(id)
                case .revealAll: await store.revealAll()
                case .nextBatch: _ = await onNextBatch()
                case .retry:
                    if store.errorKey == nil, store.state.candidatePool != nil, store.visibleItems.isEmpty {
                        _ = await onNextBatch()
                    } else { await onRetry() }
                case let .setAutoShow(enabled): await store.setShowsOnLaunch(enabled)
                default: break
                }
            }
        default: break
        }
        return true
    }

    /// URL 只取自已校验的当前候选，交给默认浏览器打开，不触发应用内导航或元数据写入。
    private func openDetail(_ item: RepoRecommendationItem) {
        guard let url = item.githubURL, NSWorkspace.shared.open(url) else {
            actionFailed = true
            return
        }
    }

    /// 点击即锁定这次操作。网页只在同一批次收到成功结果后播放折射。
    private func startStar(_ item: RepoRecommendationItem, requestID: String, context identity: String) {
        let id = String(item.repoID)
        starFeedback = .init(context: identity, id: id, requestID: requestID, phase: .pending)
        actionTask = Task {
            let succeeded = await star(item, context: identity)
            starFeedback = .init(context: identity, id: id, requestID: requestID,
                                 phase: succeeded ? .succeeded : .failed)
        }
    }

    /// 复用原有 Star 写入。同步可能先过滤已 Star 卡片，网页仍需等这次操作的结果。
    private func star(_ item: RepoRecommendationItem, context identity: String) async -> Bool {
        guard !Task.isCancelled, isVisible, context == identity,
              let account = store.accountID,
              dependencies.database.currentUserId == account,
              !dependencies.starredRegistry.contains(ghRepoId: item.repoID) else { return false }
        let parts = item.fullName.split(separator: "/")
        guard parts.count == 2 else { return false }
        let revision = dependencies.databaseScopeRevision
        do {
            _ = try await dependencies.starActionService.star(
                owner: String(parts[0]), repo: String(parts[1]), displayedStarsCount: item.stars
            )
            guard store.accountID == account, dependencies.databaseScopeRevision == revision else { return false }
            await store.excludeStarred(dependencies.starredRegistry.ids)
            return !Task.isCancelled && isVisible && context == identity
        } catch {
            if !Task.isCancelled, isVisible, context == identity, !(error is CancellationError) {
                actionFailed = true
            }
            return false
        }
    }
}
