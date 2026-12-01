//
//  AutomaticListPagination.swift
//  Starcat
//
//  自动分页列表的统一预取策略与 SwiftUI 触发器。
//
//  行级 `.onAppear` 只发生一次：如果行在刷新或上一页加载期间出现，简单的 loading guard
//  会永久丢掉这次需求。本组件观察已加载数量与列表身份；只要成功加载产生了新列表快照，
//  且已出现的行按最新数量仍位于预取窗口，SwiftUI 就会重新评估；
//  失败时数量不变，因此不会形成自动重试死循环。
//

import AppKit
import SwiftUI

/// Starcat 自动分页列表共享的尾部预取规则。
enum ListPaginationPolicy {
    /// 主窗口中栏仓库卡片的首批及增量页大小。
    static let repoCardPageSize = 20

    /// 距当前可见窗口尾部还剩 10 行时开始预取，兼顾快速滚动与无效提前加载。
    static let prefetchDistance = 10

    /// 主窗口中栏仓库卡片专用的首屏数量。48 行可以覆盖大窗口首屏和少量快滚预读，
    /// 避免旧 20 行首屏在快速滚动时立刻进入逐页追补状态。
    static let repoCardInitialCount = 48

    /// 深分页前的小步追加数量。前三次追加到 168 行，既保证浅层跟手，
    /// 也避免一次性预读过多行造成头像和 SwiftUI 布局压力。
    static let repoCardEarlyAppendCount = 40

    /// 前三次小步追加结束后的累计行数；达到后进入深分页大步追加。
    static let repoCardDeepAppendThreshold = 168

    /// 深分页大步追加数量。120 行把 2,000 行的追加次数从约 99 次降到约 19 次，
    /// 同时仍保留「按需增长」的上限，不一次发布全量数据。
    static let repoCardDeepAppendCount = 120

    /// 中栏卡片视口较大且快滚速度快，尾部 35 行进入视野就开始追加；
    /// 该值只作用于仓库卡片分页，不改变其它自动列表的 10 行规则。
    static let repoCardPrefetchDistance = 35

    /// 按当前已加载数选择下一次中栏追加数量。
    /// 关键约束：入参必须是数据库 OFFSET 或内存切片的真实已加载行数，
    /// 不能传入页面编号，否则阈值会随页大小变化漂移。
    static func repoCardAppendCount(afterLoadedCount loadedCount: Int) -> Int {
        loadedCount < repoCardDeepAppendThreshold ? repoCardEarlyAppendCount : repoCardDeepAppendCount
    }

    /// 中栏仓库卡片的尾部预取规则；与通用 `shouldPrefetch` 分开，
    /// 防止把 35 行的大视口预读距离扩散到活动、探索等其它列表。
    static func shouldPrefetchRepoCard(
        appearingIndex: Int,
        itemCount: Int,
        hasMore: Bool
    ) -> Bool {
        guard hasMore, itemCount > 0, appearingIndex >= 0, appearingIndex < itemCount else {
            return false
        }
        return itemCount - appearingIndex - 1 <= repoCardPrefetchDistance
    }

    /// 中栏筛选为空时的补页规则。首屏目标为 48 行，因此可见少于 35 行也主动补齐，
    /// 避免全局筛选后列表高度不足导致没有尾部行能触发分页。
    static func shouldFillRepoCardVisibleWindow(visibleItemCount: Int, hasMore: Bool) -> Bool {
        hasMore && visibleItemCount < repoCardPrefetchDistance
    }

    static func shouldPrefetch(
        appearingIndex: Int,
        itemCount: Int,
        hasMore: Bool
    ) -> Bool {
        guard hasMore, itemCount > 0, appearingIndex >= 0, appearingIndex < itemCount else {
            return false
        }
        let remainingCount = itemCount - appearingIndex - 1
        return remainingCount <= prefetchDistance
    }

    /// 全局筛选可能把已加载页过滤为空；此时没有 row 能触发预取，需要主动补齐可见窗口。
    static func shouldFillVisibleWindow(visibleItemCount: Int, hasMore: Bool) -> Bool {
        hasMore && visibleItemCount < prefetchDistance
    }

    /// 稀疏首屏由筛选补页逻辑处理，避免无滚动空间时绕过来源的补页预算。
    static func canPrefetchFromViewport(
        offsetFromTop: CGFloat,
        documentHeight: CGFloat,
        viewportHeight: CGFloat,
        visibleItemCount: Int
    ) -> Bool {
        offsetFromTop > 1 ||
            (visibleItemCount >= repoCardPrefetchDistance && documentHeight <= viewportHeight + 1)
    }
}

/// 只记最近查询的展开上限。列表回切按当前来源重建这些行，位置恢复不依赖缓存整页对象。
struct RepoCardPageWindows<Query: Hashable> {
    private var limits: [Query: Int] = [:]
    private var order: [Query] = []

    subscript(query: Query) -> Int { limits[query] ?? ListPaginationPolicy.repoCardPageSize }

    mutating func remember(_ limit: Int, for query: Query) {
        limits[query] = max(self[query], limit)
        order.removeAll { $0 == query }
        order.append(query)
        if order.count > 24 { limits[order.removeFirst()] = nil }
    }
}

struct RepoCardPaginationPage: Equatable, Sendable {
    let identity: String
    let visibleItemCount: Int
    let loadedItemCount: Int
    let hasMore: Bool
    var position = 0
    var sourceRevision = 0
}

enum RepoCardAppendStatus: Equatable {
    case idle, loading, failed
}

/// 中栏列表内同一页可能有多个尾部行同时可见。共享一个请求闸门，首个回调消费当前页，其余回调等待新快照。
@MainActor
final class RepoCardPaginationGate {
    private(set) var page: RepoCardPaginationPage?
    private var isLoading = false
    private var allowsAutomaticRequest = true
    private var didRequestPage = false
    private var retryingPage: RepoCardPaginationPage?

    func update(_ page: RepoCardPaginationPage?, isLoading: Bool, allowsAutomaticRequest: Bool = true) {
        if self.page != page { didRequestPage = false }
        self.page = page
        self.isLoading = isLoading
        self.allowsAutomaticRequest = allowsAutomaticRequest
    }

    func claim(_ page: RepoCardPaginationPage, appearingIndex: Int?) -> Bool {
        guard self.page == page, allowsAutomaticRequest, !isLoading, !didRequestPage else { return false }
        if let appearingIndex {
            guard ListPaginationPolicy.shouldPrefetchRepoCard(
                appearingIndex: appearingIndex, itemCount: page.visibleItemCount, hasMore: page.hasMore
            ) else { return false }
        } else {
            guard ListPaginationPolicy.shouldFillRepoCardVisibleWindow(
                visibleItemCount: page.visibleItemCount, hasMore: page.hasMore
            ) else { return false }
        }
        didRequestPage = true
        return true
    }

    /// 失败保留页位置。明确点击可重试同一页，滚动仍使用一次性自动闸门。
    func claimRetry(_ page: RepoCardPaginationPage) -> Bool {
        guard self.page == page, page.hasMore, !isLoading, retryingPage != page else { return false }
        retryingPage = page
        didRequestPage = true
        return true
    }

    func finishRetry(_ page: RepoCardPaginationPage) {
        if retryingPage == page { retryingPage = nil }
    }
}

private struct RepoCardPaginationContext: Sendable {
    let page: RepoCardPaginationPage
    let isLoading: Bool
    let gate: RepoCardPaginationGate
    let action: @MainActor () async -> Void

    @MainActor
    func request(appearingIndex: Int?) {
        Task {
            guard gate.claim(page, appearingIndex: appearingIndex) else { return }
            await action()
        }
    }
}

private struct RepoCardPaginationContextKey: EnvironmentKey {
    static let defaultValue: RepoCardPaginationContext? = nil
}

private extension EnvironmentValues {
    var repoCardPaginationContext: RepoCardPaginationContext? {
        get { self[RepoCardPaginationContextKey.self] }
        set { self[RepoCardPaginationContextKey.self] = newValue }
    }
}

private struct RepoCardPaginationContainer: ViewModifier {
    let page: RepoCardPaginationPage
    let isLoading: Bool
    let fillsFilteredWindow: Bool
    let appendStatus: RepoCardAppendStatus
    let action: @MainActor () async -> Void
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var gate = RepoCardPaginationGate()

    private struct Inputs: Equatable {
        let page: RepoCardPaginationPage
        let isLoading: Bool
        let appendStatus: RepoCardAppendStatus
    }

    func body(content: Content) -> some View {
        let allowsAutomaticRequest = !isLoading && appendStatus != .failed
        let context = RepoCardPaginationContext(page: page, isLoading: !allowsAutomaticRequest, gate: gate, action: action)
        content
            .environment(\.repoCardPaginationContext, context)
            .onChange(of: Inputs(page: page, isLoading: isLoading, appendStatus: appendStatus), initial: true) { _, state in
                gate.update(state.page, isLoading: state.isLoading, allowsAutomaticRequest: state.appendStatus != .failed)
                if fillsFilteredWindow, allowsAutomaticRequest, ListPaginationPolicy.shouldFillRepoCardVisibleWindow(
                    visibleItemCount: page.visibleItemCount, hasMore: page.hasMore
                ) {
                    context.request(appearingIndex: nil)
                }
            }
            .onDisappear { gate.update(nil, isLoading: false) }
            .overlay(alignment: .bottomTrailing) {
                // 反馈固定在视口边缘，出现和收起都不参与原生列表的文档高度。
                if appendStatus != .idle, page.hasMore {
                    Group {
                        if appendStatus == .failed {
                            Button("action.retry") {
                                Task {
                                    guard gate.claimRetry(page) else { return }
                                    await action()
                                    gate.finishRetry(page)
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isLoading)
                        } else if reduceMotion {
                            Image(systemName: "hourglass")
                                .accessibilityLabel(Text("repo.recommendations.loadingMore"))
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
                }
            }
    }
}

private struct RepoCardPaginationRow: ViewModifier {
    let appearingIndex: Int
    @Environment(\.repoCardPaginationContext) private var context

    func body(content: Content) -> some View {
        content.background {
            if let context, !context.isLoading, ListPaginationPolicy.shouldPrefetchRepoCard(
                appearingIndex: appearingIndex,
                itemCount: context.page.visibleItemCount,
                hasMore: context.page.hasMore
            ) {
                RepoCardPaginationViewportProbe(visibleItemCount: context.page.visibleItemCount) {
                    context.request(appearingIndex: appearingIndex)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

/// macOS List 可在行还未进入视口时创建行。仅给候选尾行挂探针，用 AppKit 裁切范围确认实际可见性。
private struct RepoCardPaginationViewportProbe: NSViewRepresentable {
    let visibleItemCount: Int
    let onEnter: @MainActor () -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.visibleItemCount = visibleItemCount
        nsView.onEnter = onEnter
        nsView.checkVisibility(recheck: true)
    }

    final class ProbeView: NSView {
        var visibleItemCount = 0
        var onEnter: (@MainActor () -> Void)?
        private var wasVisible = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else {
                wasVisible = false
                return
            }
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewportDidScroll(_:)),
                name: NSView.boundsDidChangeNotification, object: clip
            )
            checkVisibility(recheck: true)
        }

        override func layout() {
            super.layout()
            checkVisibility(recheck: false)
        }

        @objc private func viewportDidScroll(_ notification: Notification) {
            checkVisibility(recheck: false)
        }

        func checkVisibility(recheck: Bool) {
            let isVisible = canSeeTailRow
            let needsRequest = isVisible && (recheck || !wasVisible)
            wasVisible = isVisible
            if needsRequest { onEnter?() }
        }

        private var canSeeTailRow: Bool {
            guard window != nil, !visibleRect.isEmpty,
                  let scrollView = enclosingScrollView, let documentView = scrollView.documentView else { return false }
            let viewport = scrollView.documentVisibleRect
            let document = documentView.bounds
            guard viewport.intersects(convert(bounds, to: documentView)) else { return false }
            let offsetFromTop = documentView.isFlipped ? viewport.minY - document.minY : document.maxY - viewport.maxY
            return ListPaginationPolicy.canPrefetchFromViewport(
                offsetFromTop: offsetFromTop, documentHeight: document.height,
                viewportHeight: viewport.height, visibleItemCount: visibleItemCount
            )
        }
    }
}

private struct AutomaticListPaginationTaskID: Hashable {
    let identity: String
    let appearingIndex: Int
    let visibleItemCount: Int
    let loadedItemCount: Int
    let hasMore: Bool
}

private struct AutomaticListPaginationModifier: ViewModifier {
    let appearingIndex: Int
    let visibleItemCount: Int
    let loadedItemCount: Int
    let hasMore: Bool
    let isLoading: Bool
    let identity: String
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { requestIfNeeded() }
            .onChange(of: taskID) { _, _ in requestIfNeeded() }
    }

    private func requestIfNeeded() {
        guard !isLoading,
              ListPaginationPolicy.shouldPrefetch(
                  appearingIndex: appearingIndex,
                  itemCount: visibleItemCount,
                  hasMore: hasMore
              ) else { return }
        Task { await action() }
    }

    private var taskID: AutomaticListPaginationTaskID {
        AutomaticListPaginationTaskID(
            identity: identity,
            appearingIndex: appearingIndex,
            visibleItemCount: visibleItemCount,
            loadedItemCount: loadedItemCount,
            hasMore: hasMore
        )
    }
}

private struct AutomaticListPaginationFillModifier: ViewModifier {
    let visibleItemCount: Int
    let loadedItemCount: Int
    let hasMore: Bool
    let isLoading: Bool
    let identity: String
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { requestIfNeeded() }
            .onChange(of: taskID) { _, _ in requestIfNeeded() }
    }

    private func requestIfNeeded() {
        guard !isLoading,
              ListPaginationPolicy.shouldFillVisibleWindow(
                  visibleItemCount: visibleItemCount,
                  hasMore: hasMore
              ) else { return }
        Task { await action() }
    }

    private var taskID: AutomaticListPaginationTaskID {
        AutomaticListPaginationTaskID(
            identity: identity,
            appearingIndex: -1,
            visibleItemCount: visibleItemCount,
            loadedItemCount: loadedItemCount,
            hasMore: hasMore
        )
    }
}

extension View {
    /// 由中栏列表容器管理分页快照，行只报告自身的可见位置。
    func automaticListPagination(appearingIndex: Int) -> some View {
        modifier(RepoCardPaginationRow(appearingIndex: appearingIndex))
    }

    /// 同一页的滚动与筛选补齐共用一次追加机会。
    func automaticListPagination(
        visibleItemCount: Int,
        loadedItemCount: Int,
        hasMore: Bool,
        isLoading: Bool,
        identity: String,
        fillsFilteredWindow: Bool = false,
        position: Int = 0,
        sourceRevision: Int = 0,
        appendStatus: RepoCardAppendStatus = .idle,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(RepoCardPaginationContainer(
            page: RepoCardPaginationPage(
                identity: identity, visibleItemCount: visibleItemCount,
                loadedItemCount: loadedItemCount, hasMore: hasMore,
                position: position, sourceRevision: sourceRevision
            ),
            isLoading: isLoading,
            fillsFilteredWindow: fillsFilteredWindow,
            appendStatus: appendStatus,
            action: action
        ))
    }

    /// 行进入统一预取窗口时加载下一页；成功追加后会按最新列表快照重新评估。
    func automaticListPagination(
        appearingIndex: Int,
        visibleItemCount: Int,
        loadedItemCount: Int,
        hasMore: Bool,
        isLoading: Bool,
        identity: String,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(AutomaticListPaginationModifier(
            appearingIndex: appearingIndex,
            visibleItemCount: visibleItemCount,
            loadedItemCount: loadedItemCount,
            hasMore: hasMore,
            isLoading: isLoading,
            identity: identity,
            action: action
        ))
    }

    /// 过滤结果不足一屏时继续读取底层分页，直到出现可滚动窗口或数据耗尽。
    func automaticListPaginationFill(
        visibleItemCount: Int,
        loadedItemCount: Int,
        hasMore: Bool,
        isLoading: Bool,
        identity: String,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(AutomaticListPaginationFillModifier(
            visibleItemCount: visibleItemCount,
            loadedItemCount: loadedItemCount,
            hasMore: hasMore,
            isLoading: isLoading,
            identity: identity,
            action: action
        ))
    }
}
