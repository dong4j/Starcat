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

    /// 追加页只需要锁定一个旧可见行；候选按视口偏移排序，找不到时必须 no-op，
    /// 不能为了稳定滚动而把某个离屏行临时滚回来。
    func appendCandidate(in ids: Set<AnyHashable>) -> Candidate? {
        candidates.first { ids.contains($0.id) }
    }

    func surviving(
        in ids: Set<AnyHashable>,
        previousOrder: [AnyHashable] = [],
        excluding removedTemporaryID: AnyHashable? = nil
    ) -> Candidate? {
        func survives(_ id: AnyHashable) -> Bool { id != removedTemporaryID && ids.contains(id) }
        if let visible = candidates.first(where: { survives($0.id) }) { return visible }
        guard let first = candidates.first, let index = previousOrder.firstIndex(of: first.id) else { return nil }
        // 若一整屏都被移除，从旧序列找最近幸存项。离屏的行没有可用偏移，恢复在顶边。
        for distance in 1..<previousOrder.count {
            let next = index + distance
            if next < previousOrder.count, survives(previousOrder[next]) {
                return Candidate(id: previousOrder[next], offset: 0)
            }
            let prior = index - distance
            if prior >= 0, survives(previousOrder[prior]) {
                return Candidate(id: previousOrder[prior], offset: 0)
            }
        }
        return nil
    }

    /// 行被移除后，旧偏移可能已不可达。用原生边界保留正常 inset，不能滚出文档留白。
    @MainActor
    static func constrainedRestorationOrigin(_ origin: CGPoint, in clip: NSClipView) -> CGPoint {
        clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin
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
final class RepoCardViewport: NSObject {
    struct Snapshot: Equatable {
        let query: String
        let ids: [AnyHashable]
        let temporaryLeadingID: AnyHashable?
    }

    /// 只发布分类的交接状态；滚动帧、行几何与分页仍不通知 SwiftUI。
    @MainActor @Observable final class Entrance {
        enum Phase: Equatable {
            case ready(String), restoring(String), restored(String)
        }

        var phase: Phase?

        /// 首次求值早于 onChange；此时已有锚点也要遮住列表，不能先闪出第一页。
        func awaitsPosition(for query: String, positions: RepoCardScrollPositions?) -> Bool {
            if phase == .restoring(query) { return true }
            if phase == .ready(query) || phase == .restored(query) { return false }
            return positions?.anchor(for: query) != nil
        }

        func didRestore(_ query: String) {
            if phase == .restoring(query) { phase = .restored(query) }
        }
    }

    /// 查询恢复可以等离屏行挂载；追加稳定只允许在插入布局后的第一拍做一次校正，
    /// 避免与用户的惯性滚动形成持续控制权竞争。
    struct PendingScroll {
        let candidate: RepoCardScrollAnchor.Candidate
        let isAppendStabilization: Bool
    }

    private let markers = NSHashTable<RepoCardViewportMarker>.weakObjects()
    private weak var scrollView: NSScrollView?
    private var snapshot: Snapshot?
    private var activeIDs: Set<AnyHashable> = []
    private var positions: RepoCardScrollPositions?
    private var scrollToRow: ((AnyHashable) -> Void)?
    private var lastAnchor: RepoCardScrollAnchor?
    private(set) var pending: PendingScroll?
    private var didRequestRow = false
    let entrance = Entrance()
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
        let pinChanged = previous?.temporaryLeadingID != next.temporaryLeadingID
        let appendsOnly = sameQuery && !pinChanged && previous?.ids.isEmpty == false
            && next.ids.starts(with: previous?.ids ?? [])
        // 回切时预取可能先于深页目标的挂载完成。此时保留原目标，不改用第一页的追加锚点。
        let stabilizesAppend = appendsOnly && entrance.phase != .restoring(next.query)
        // SwiftUI 提交 diff 前实时读取当前可见行。此时 activeIDs 还是旧快照，
        // markers 中的行几何也仍是追加前的布局，因此能取到真正的“插入前锚点”。
        let appendCandidate = stabilizesAppend
            ? visibleAppendCandidate(in: activeIDs)
            : nil
        let saved = previous?.query == next.query ? lastAnchor : positions?.anchor(for: next.query)
        snapshot = next
        positions?.rememberWindow(next.ids.count, for: next.query)
        if appendsOnly, let previous {
            activeIDs.formUnion(next.ids.dropFirst(previous.ids.count))
            if stabilizesAppend {
                pending = appendCandidate.map {
                    PendingScroll(candidate: $0, isAppendStabilization: true)
                }
            }
        } else {
            activeIDs = Set(next.ids)
            pending = nil
        }

        if prioritizesExplicitScroll {
            explicitScroll()
        } else if !appendsOnly {
            // 取消临时置顶时不能追着同 ID 的正式行滚动；改用留在原视口的普通行。
            let restoredCandidate = saved?.surviving(
                in: activeIDs,
                previousOrder: sameQuery ? previous?.ids ?? [] : [],
                excluding: sameQuery && pinChanged ? previous?.temporaryLeadingID : nil
            )
            pending = restoredCandidate.map {
                PendingScroll(candidate: $0, isAppendStabilization: false)
            }
            if pending == nil, let id = next.ids.first, previous != nil || saved != nil {
                pending = PendingScroll(
                    candidate: .init(id: id, offset: 0),
                    isAppendStabilization: false
                )
            }
            didRequestRow = false
        }

        if !sameQuery {
            // 初访沿用首屏逐行动效；回访只给已就位的视口做一次淡入，不给滚动中的行挂动画。
            let restoresVisit = !prioritizesExplicitScroll && saved != nil
            entrance.phase = restoresVisit ? .restoring(next.query) : .ready(next.query)
            revealQuery = prioritizesExplicitScroll || restoresVisit ? nil : next.query
            let alreadyVisible = lastAnchor?.candidates.map(\.id) ?? []
            eligibleRevealIDs = Set(next.ids.prefix(ListRowRevealMetrics.animatedRowLimit)).subtracting(alreadyVisible)
            lastAnchor = saved
        }
        scheduleSync()
    }

    fileprivate func register(_ marker: RepoCardViewportMarker) {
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
        if let snapshot { entrance.phase = .ready(snapshot.query) }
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
        entrance.phase = nil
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

    /// 只读取旧快照中实际可见且已挂载的行。复杂度与视口内卡片数相关，
    /// 只在纯追加 snapshot 边界执行一次，不在滚动帧上运行。
    private func visibleAppendCandidate(in ids: Set<AnyHashable>) -> RepoCardScrollAnchor.Candidate? {
        guard let scrollView, let document = scrollView.documentView else { return nil }
        let visible = scrollView.documentVisibleRect
        var candidates: [RepoCardScrollAnchor.Candidate] = []
        for marker in markers.allObjects where ids.contains(marker.id) {
            guard marker.window != nil, marker.enclosingScrollView === scrollView, !marker.bounds.isEmpty else {
                continue
            }
            let row = marker.convert(marker.bounds, to: document)
            guard !marker.visibleRect.isEmpty, row.intersects(visible) else { continue }
            candidates.append(.init(
                id: marker.id,
                offset: RepoCardScrollAnchor.Candidate.offset(row: row, viewport: visible, isFlipped: document.isFlipped)
            ))
        }
        candidates.sort { $0.offset < $1.offset }
        return RepoCardScrollAnchor(candidates: candidates).appendCandidate(in: ids)
    }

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
            // 追加稳定是数据插入后的一次性布局补偿。即使滚动手势仍在进行，
            // 也只把刚刚被原生 List 移动的旧可见行推回原偏移；未拿到目标行立即放弃。
            if pending.isAppendStabilization {
                self.pending = nil
                guard let marker = mountedRows.first(where: { $0.id == pending.candidate.id }) else {
                    return
                }
                applyCorrection(pending, marker: marker, document: document)
            } else {
                guard !interaction.isSuppressed else { return }
                if let marker = mountedRows.first(where: { $0.id == pending.candidate.id }) {
                    self.pending = nil
                    applyCorrection(pending, marker: marker, document: document)
                    entrance.didRestore(snapshot.query)
                } else if !didRequestRow {
                    // 离屏卡片先交给 SwiftUI 定位，等该行实际挂载后再恢复行内偏移。
                    didRequestRow = true
                    scrollToRow?(pending.candidate.id)
                    return
                } else {
                    return
                }
            }
        }
        saveVisibleAnchor(snapshot: snapshot, mountedRows: mountedRows, document: document)
    }

    private func applyCorrection(
        _ pending: PendingScroll,
        marker: RepoCardViewportMarker,
        document: NSView
    ) {
        guard let scrollView else { return }
        let row = marker.convert(marker.bounds, to: document)
        let visible = scrollView.documentVisibleRect
        let delta = pending.candidate.correction(row: row, viewport: visible, isFlipped: document.isFlipped)
        if abs(delta) > 0.5 {
            let clip = scrollView.contentView
            let documentOrigin = clip.convert(clip.bounds.origin, to: document)
            let target = clip.convert(
                CGPoint(x: documentOrigin.x, y: documentOrigin.y + delta), from: document
            )
            let origin = pending.isAppendStabilization
                ? target
                : RepoCardScrollAnchor.constrainedRestorationOrigin(target, in: clip)
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    private func saveVisibleAnchor(
        snapshot: Snapshot,
        mountedRows: [RepoCardViewportMarker],
        document: NSView
    ) {
        if let scrollView {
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
    let temporaryLeadingID: ID?
    @Environment(\.repoCardScrollPositions) private var positions
    @Environment(\.repoCardScrollScope) private var scope
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var viewport = RepoCardViewport()

    func body(content: Content) -> some View {
        let snapshot = RepoCardViewport.Snapshot(
            query: "\(scope):\(query)", ids: ids.map(AnyHashable.init),
            temporaryLeadingID: temporaryLeadingID.map(AnyHashable.init)
        )
        let concealed = !ids.isEmpty && !prioritizesExplicitScroll
            && viewport.entrance.awaitsPosition(for: snapshot.query, positions: positions)
        let fadesIn = !reduceMotion && !prioritizesExplicitScroll && viewport.entrance.phase == .restored(snapshot.query)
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
        // 只动画透明度，不把动画事务传入原生 List 的行差异、行高或滚动定位。
        .animation(fadesIn ? .easeOut(duration: 0.12) : nil) { view in
            view.opacity(concealed ? 0 : 1)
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
        query: String, ids: [ID], prioritizesExplicitScroll: Bool = false, temporaryLeadingID: ID? = nil
    ) -> some View {
        modifier(RepoCardListViewportModifier(
            query: query, ids: ids, prioritizesExplicitScroll: prioritizesExplicitScroll,
            temporaryLeadingID: temporaryLeadingID
        ))
    }

    func repoCardListRow<ID: Hashable & Sendable>(id: ID, index: Int, animates: Bool = true) -> some View {
        modifier(RepoCardRowViewportModifier(id: id, index: index, animates: animates))
    }
}
