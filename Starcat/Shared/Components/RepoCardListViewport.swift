import AppKit
import SwiftUI

/// 一个中栏会话的滚动位置。保留近期查询，账号或数据库作用域由调用方纳入 identity。
@MainActor
final class RepoCardScrollPositions {
    private var anchors: [String: RepoCardScrollAnchor] = [:]
    private var windows = RepoCardPageWindows<String>()
    private var order: [String] = []

    func anchor(for query: String) -> RepoCardScrollAnchor? { anchors[query] }
    func visibleLimit(for query: String, scope: UInt64) -> Int { windows["\(scope):\(query)"] }

    func rememberWindow(_ count: Int, for query: String) {
        windows.remember(count, for: query)
    }

    func reset() {
        anchors.removeAll()
        order.removeAll()
        windows = RepoCardPageWindows()
    }

    func save(_ anchor: RepoCardScrollAnchor, for query: String) {
        if order.last != query {
            order.removeAll { $0 == query }
            order.append(query)
        }
        anchors[query] = anchor
        if order.count > 24 { anchors[order.removeFirst()] = nil }
    }
}

/// 偏移以视口顶边为原点，负值表示卡片已滚过一部分。被移除时优先找同屏幸存行。
struct RepoCardScrollAnchor {
    struct Candidate {
        let id: AnyHashable
        let offset: CGFloat

        /// AppKit 文档可能是向下或向上递增，两者都保留同一个视口相对偏移。
        func correction(row: CGRect, viewport: CGRect, isFlipped: Bool) -> CGFloat {
            let delta = Self.offset(row: row, viewport: viewport, isFlipped: isFlipped) - offset
            return isFlipped ? delta : -delta
        }

        static func offset(row: CGRect, viewport: CGRect, isFlipped: Bool) -> CGFloat {
            isFlipped ? row.minY - viewport.minY : viewport.maxY - row.maxY
        }
    }

    let candidates: [Candidate]

    func surviving(in ids: Set<AnyHashable>, previousOrder: [AnyHashable] = []) -> Candidate? {
        if let visible = candidates.first(where: { ids.contains($0.id) }) { return visible }
        guard let first = candidates.first, let index = previousOrder.firstIndex(of: first.id) else { return nil }
        // 若一整屏都被移除，从旧序列找最近幸存项。离屏的行没有可用偏移，恢复在顶边。
        for distance in 1..<previousOrder.count {
            let next = index + distance
            if next < previousOrder.count, ids.contains(previousOrder[next]) {
                return Candidate(id: previousOrder[next], offset: 0)
            }
            let prior = index - distance
            if prior >= 0, ids.contains(previousOrder[prior]) {
                return Candidate(id: previousOrder[prior], offset: 0)
            }
        }
        return nil
    }
}

private struct RepoCardScrollPositionsKey: EnvironmentKey {
    static let defaultValue: RepoCardScrollPositions? = nil
}

private struct RepoCardScrollScopeKey: EnvironmentKey {
    static let defaultValue: UInt64 = 0
}

extension EnvironmentValues {
    var repoCardScrollPositions: RepoCardScrollPositions? {
        get { self[RepoCardScrollPositionsKey.self] }
        set { self[RepoCardScrollPositionsKey.self] = newValue }
    }

    var repoCardScrollScope: UInt64 {
        get { self[RepoCardScrollScopeKey.self] }
        set { self[RepoCardScrollScopeKey.self] = newValue }
    }
}

/// 行以稳定 ID 注册几何位置。只读原生 List 已实例化的行，避免每帧让 SwiftUI 重新发布布局。
@MainActor
private final class RepoCardViewport: NSObject {
    struct Snapshot: Equatable {
        let query: String
        let ids: [AnyHashable]
    }

    private let markers = NSHashTable<RepoCardViewportMarker>.weakObjects()
    private weak var scrollView: NSScrollView?
    private var snapshot: Snapshot?
    private var activeIDs: Set<AnyHashable> = []
    private var positions: RepoCardScrollPositions?
    private var scrollToRow: ((AnyHashable) -> Void)?
    private var lastAnchor: RepoCardScrollAnchor?
    private var pending: RepoCardScrollAnchor.Candidate?
    private var didRequestRow = false
    let interaction = ListInteractionSuppressionController()
    private var nativeScrollActive = false
    private var swiftUIScrollActive = false
    private var needsSync = false
    private var revealQuery: String?
    private var eligibleRevealIDs: Set<AnyHashable> = []

    func update(
        _ next: Snapshot,
        positions: RepoCardScrollPositions?,
        prioritizesExplicitScroll: Bool,
        scrollToRow: @escaping (AnyHashable) -> Void
    ) {
        self.positions = positions
        self.scrollToRow = scrollToRow
        let previous = snapshot
        let sameQuery = previous?.query == next.query
        let appendsOnly = sameQuery && next.ids.starts(with: previous?.ids ?? [])
        let saved = previous?.query == next.query ? lastAnchor : positions?.anchor(for: next.query)
        snapshot = next
        positions?.rememberWindow(next.ids.count, for: next.query)
        if appendsOnly, let previous {
            activeIDs.formUnion(next.ids.dropFirst(previous.ids.count))
        } else {
            activeIDs = Set(next.ids)
        }

        if prioritizesExplicitScroll {
            pending = nil
        } else if !appendsOnly {
            // 新查询恢复自己的位置。同查询的纯追加完全交给原生 List，避免与手势争夺控制权。
            pending = saved?.surviving(in: activeIDs, previousOrder: sameQuery ? previous?.ids ?? [] : [])
            if pending == nil, let id = next.ids.first, previous != nil || saved != nil {
                pending = .init(id: id, offset: 0)
            }
            didRequestRow = false
        }

        if !sameQuery {
            // 回切仍由 pending 恢复行位置，入场只偏移卡片绘制，不影响锚点测量。
            revealQuery = prioritizesExplicitScroll ? nil : next.query
            let alreadyVisible = lastAnchor?.candidates.map(\.id) ?? []
            eligibleRevealIDs = Set(next.ids.prefix(ListRowRevealMetrics.animatedRowLimit)).subtracting(alreadyVisible)
            lastAnchor = saved
        }
        scheduleSync()
    }

    func register(_ marker: RepoCardViewportMarker) {
        guard let enclosing = marker.enclosingScrollView else { return }
        markers.add(marker)
        if scrollView !== enclosing {
            NotificationCenter.default.removeObserver(self)
            scrollView = enclosing
            let clip = enclosing.contentView
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(boundsDidChange), name: NSView.boundsDidChangeNotification, object: clip
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: enclosing
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: enclosing
            )
        }
        scheduleSync()
    }

    func updateScrollPhase(_ phase: ScrollPhase) {
        swiftUIScrollActive = phase != .idle
        updateInteraction()
    }

    private func updateInteraction() {
        let active = swiftUIScrollActive || nativeScrollActive
        interaction.update(isActive: active)
        if active { revealQuery = nil }
    }

    func interactionChanged() {
        scheduleSync()
    }

    func claimReveal(id: AnyHashable, query: String) -> Bool {
        guard query == revealQuery, !interaction.isSuppressed else { return false }
        return eligibleRevealIDs.remove(id) != nil
    }

    func explicitScroll() {
        pending = nil
        revealQuery = nil
        scheduleSync()
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        scrollView = nil
        scrollToRow = nil
        snapshot = nil
        lastAnchor = nil
        pending = nil
        revealQuery = nil
        nativeScrollActive = false
        swiftUIScrollActive = false
        interaction.cancel()
    }

    @objc private func liveScrollStarted() {
        nativeScrollActive = true
        updateInteraction()
    }

    @objc private func liveScrollEnded() {
        nativeScrollActive = false
        updateInteraction()
    }

    @objc private func boundsDidChange() { scheduleSync() }

    /// SwiftUI 提交行差异后才读取 AppKit 布局。同一次布局的多个行回调只安排一次检查。
    private func scheduleSync() {
        guard !needsSync else { return }
        needsSync = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsSync = false
            self.synchronize()
        }
    }

    private func synchronize() {
        guard let snapshot, let scrollView, let document = scrollView.documentView else { return }
        let mountedRows = markers.allObjects.filter {
            activeIDs.contains($0.id) && $0.window != nil && $0.query == snapshot.query
                && $0.enclosingScrollView === scrollView && !$0.bounds.isEmpty
        }
        if let pending {
            guard !interaction.isSuppressed else { return }
            if let marker = mountedRows.first(where: { $0.id == pending.id }) {
                self.pending = nil
                let row = marker.convert(marker.bounds, to: document)
                let visible = scrollView.documentVisibleRect
                let delta = pending.correction(row: row, viewport: visible, isFlipped: document.isFlipped)
                if abs(delta) > 0.5 {
                    let clip = scrollView.contentView
                    let documentOrigin = clip.convert(clip.bounds.origin, to: document)
                    let target = clip.convert(
                        CGPoint(x: documentOrigin.x, y: documentOrigin.y + delta), from: document
                    )
                    clip.scroll(to: target)
                    scrollView.reflectScrolledClipView(clip)
                }
            } else if !didRequestRow {
                // 离屏卡片先交给 SwiftUI 定位，等该行实际挂载后再恢复行内偏移。
                didRequestRow = true
                scrollToRow?(pending.id)
                return
            } else {
                return
            }
        }
        let visible = scrollView.documentVisibleRect
        var candidates: [RepoCardScrollAnchor.Candidate] = []
        for marker in mountedRows {
            let row = marker.convert(marker.bounds, to: document)
            guard !marker.visibleRect.isEmpty, row.intersects(visible) else { continue }
            let offset = RepoCardScrollAnchor.Candidate.offset(row: row, viewport: visible, isFlipped: document.isFlipped)
            candidates.append(.init(id: marker.id, offset: offset))
        }
        guard !candidates.isEmpty else { return }
        candidates.sort { $0.offset < $1.offset }
        let anchor = RepoCardScrollAnchor(candidates: candidates)
        lastAnchor = anchor
        positions?.save(anchor, for: snapshot.query)
    }
}

private final class RepoCardViewportMarker: NSView {
    var query = ""
    var id = AnyHashable(0)
    weak var viewport: RepoCardViewport?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { viewport?.register(self) }
    }

    override func layout() {
        super.layout()
        if window != nil { viewport?.register(self) }
    }
}

private struct RepoCardViewportProbe: NSViewRepresentable {
    let query: String
    let id: AnyHashable
    let viewport: RepoCardViewport

    func makeNSView(context: Context) -> RepoCardViewportMarker { RepoCardViewportMarker() }

    func updateNSView(_ marker: RepoCardViewportMarker, context: Context) {
        marker.query = query
        marker.id = id
        marker.viewport = viewport
        if marker.window != nil { viewport.register(marker) }
    }
}

private struct RepoCardViewportContext: Sendable {
    let query: String
    let viewport: RepoCardViewport
}

private struct RepoCardViewportKey: EnvironmentKey {
    static let defaultValue: RepoCardViewportContext? = nil
}

private extension EnvironmentValues {
    var repoCardViewport: RepoCardViewportContext? {
        get { self[RepoCardViewportKey.self] }
        set { self[RepoCardViewportKey.self] = newValue }
    }
}

private struct RepoCardListViewportModifier<ID: Hashable & Sendable>: ViewModifier {
    let query: String
    let ids: [ID]
    let prioritizesExplicitScroll: Bool
    @Environment(\.repoCardScrollPositions) private var positions
    @Environment(\.repoCardScrollScope) private var scope
    @State private var viewport = RepoCardViewport()

    func body(content: Content) -> some View {
        let snapshot = RepoCardViewport.Snapshot(query: "\(scope):\(query)", ids: ids.map(AnyHashable.init))
        ScrollViewReader { proxy in
            content
                .environment(\.repoCardViewport, .init(query: snapshot.query, viewport: viewport))
                .environment(\.starcatListInteractionSuppressed, viewport.interaction.isSuppressed)
                .transaction(value: snapshot) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                .onChange(of: snapshot, initial: true) { _, next in
                    viewport.update(next, positions: positions, prioritizesExplicitScroll: prioritizesExplicitScroll) { id in
                        guard let rowID = id.base as? ID else { return }
                        proxy.scrollTo(rowID, anchor: .top)
                    }
                }
                .onChange(of: prioritizesExplicitScroll) { _, value in
                    if value { viewport.explicitScroll() }
                }
                .onScrollPhaseChange { _, phase in
                    viewport.updateScrollPhase(phase)
                }
                .onChange(of: viewport.interaction.isSuppressed) {
                    viewport.interactionChanged()
                }
                .onDisappear { viewport.detach() }
        }
    }
}

private struct RepoCardRowViewportModifier<ID: Hashable & Sendable>: ViewModifier {
    let id: ID
    let index: Int
    let animates: Bool
    @Environment(\.repoCardViewport) private var context

    func body(content: Content) -> some View {
        content
            .repoCardRowReveal(index: index, query: context?.query, enabled: animates) {
                context?.viewport.claimReveal(id: AnyHashable(id), query: context?.query ?? "") == true
            }
            .background {
                if let context {
                    RepoCardViewportProbe(query: context.query, id: AnyHashable(id), viewport: context.viewport)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .id(id)
            .automaticListPagination(appearingIndex: index)
    }
}

extension View {
    /// 保留原生 List，复用行身份、滚动交互和后台结构更新后的原位恢复。
    func repoCardListViewport<ID: Hashable & Sendable>(
        query: String, ids: [ID], prioritizesExplicitScroll: Bool = false
    ) -> some View {
        modifier(RepoCardListViewportModifier(query: query, ids: ids, prioritizesExplicitScroll: prioritizesExplicitScroll))
    }

    func repoCardListRow<ID: Hashable & Sendable>(id: ID, index: Int, animates: Bool = true) -> some View {
        modifier(RepoCardRowViewportModifier(id: id, index: index, animates: animates))
    }
}
