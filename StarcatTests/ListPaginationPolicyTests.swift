//
//  ListPaginationPolicyTests.swift
//  StarcatTests
//
//  锁住自动分页的统一 10 行预取窗口与过滤后空窗口补页边界。
//

import AppKit
import Testing
import CoreGraphics
@testable import Starcat

@Suite("ListPaginationPolicy")
struct ListPaginationPolicyTests {
    @Test("剩余 10 行时开始预取")
    func prefetchesWithTenRowsRemaining() {
        #expect(ListPaginationPolicy.repoCardPageSize == 20)
        #expect(ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 29,
            itemCount: 40,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 28,
            itemCount: 40,
            hasMore: true
        ))
    }

    @Test("中栏首屏 48 行，浅层小步追加、深层大步追加")
    func repoCardUsesProgressiveAppendSize() {
        #expect(ListPaginationPolicy.repoCardInitialCount == 48)
        #expect(ListPaginationPolicy.repoCardAppendCount(afterLoadedCount: 47) == 40)
        #expect(ListPaginationPolicy.repoCardAppendCount(afterLoadedCount: 48) == 40)
        #expect(ListPaginationPolicy.repoCardAppendCount(afterLoadedCount: 128) == 40)
        #expect(ListPaginationPolicy.repoCardAppendCount(afterLoadedCount: 168) == 120)
        #expect(ListPaginationPolicy.repoCardAppendCount(afterLoadedCount: 2_000) == 120)
    }

    @Test("中栏剩余 35 行时预取，过滤窗口补齐到同一阈值")
    func repoCardUsesLargeViewportPrefetchDistance() {
        #expect(ListPaginationPolicy.shouldPrefetchRepoCard(
            appearingIndex: 132, itemCount: 168, hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldPrefetchRepoCard(
            appearingIndex: 131, itemCount: 168, hasMore: true
        ))
        #expect(ListPaginationPolicy.shouldFillRepoCardVisibleWindow(
            visibleItemCount: 34, hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldFillRepoCardVisibleWindow(
            visibleItemCount: 35, hasMore: true
        ))
    }

    @Test("可滚动的首批停在顶部时不追加，筛选补页保留预算")
    func prefetchRequiresScrollOrAFullUnscrollableWindow() {
        #expect(!ListPaginationPolicy.canPrefetchFromViewport(
            offsetFromTop: 0, documentHeight: 1_400, viewportHeight: 1_000, visibleItemCount: 20
        ))
        #expect(ListPaginationPolicy.canPrefetchFromViewport(
            offsetFromTop: 20, documentHeight: 1_400, viewportHeight: 1_000, visibleItemCount: 20
        ))
        #expect(ListPaginationPolicy.canPrefetchFromViewport(
            offsetFromTop: 0, documentHeight: 1_400, viewportHeight: 1_500, visibleItemCount: 48
        ))
        #expect(!ListPaginationPolicy.canPrefetchFromViewport(
            offsetFromTop: 0, documentHeight: 280, viewportHeight: 1_000, visibleItemCount: 3
        ))
    }

    @Test("同一页的尾行只追加一次，追加后按新尾部判断")
    @MainActor
    func claimsOneRequestPerPage() {
        let gate = RepoCardPaginationGate()
        let first = RepoCardPaginationPage(identity: "query", visibleItemCount: 168, loadedItemCount: 168, hasMore: true)
        let second = RepoCardPaginationPage(identity: "query", visibleItemCount: 40, loadedItemCount: 40, hasMore: true)
        gate.update(first, isLoading: false)
        #expect(!gate.claim(first, appearingIndex: 131))
        #expect(gate.claim(first, appearingIndex: 132))
        #expect(!gate.claim(first, appearingIndex: 167))

        gate.update(second, isLoading: true)
        #expect(!gate.claim(second, appearingIndex: 39))
        gate.update(second, isLoading: false)
        #expect(!gate.claim(first, appearingIndex: 39))
        #expect(!gate.claim(second, appearingIndex: 3))
        #expect(gate.claim(second, appearingIndex: 4))
        #expect(!gate.claim(second, appearingIndex: 39))
    }

    @Test("过滤补页消费同一页，失败后忙闲切换不会自动重试")
    @MainActor
    func fillAndVisibleRowShareAttempt() {
        let gate = RepoCardPaginationGate()
        let first = RepoCardPaginationPage(identity: "filter", visibleItemCount: 3, loadedItemCount: 20, hasMore: true)
        gate.update(first, isLoading: false)
        #expect(gate.claim(first, appearingIndex: nil))
        #expect(!gate.claim(first, appearingIndex: 2))
        gate.update(first, isLoading: true)
        gate.update(first, isLoading: false)
        #expect(!gate.claim(first, appearingIndex: nil))

        let changedQuery = RepoCardPaginationPage(identity: "new", visibleItemCount: 3, loadedItemCount: 20, hasMore: true)
        gate.update(changedQuery, isLoading: false)
        #expect(!gate.claim(first, appearingIndex: 2))
        #expect(gate.claim(changedQuery, appearingIndex: nil))
    }

    @Test("同一页失败只接受明确重试，游标前进后可继续预取")
    @MainActor
    func retriesFailedPageAndAdvancesCursor() {
        let gate = RepoCardPaginationGate()
        // RepoCardPaginationGate 已切换为中栏 35 行窗口；通用列表的失败重试语义
        // 仍由同名页快照承载，这里按仓库卡片边界验证。
        let page = RepoCardPaginationPage(
            identity: "weekly", visibleItemCount: 48, loadedItemCount: 48, hasMore: true, position: 1
        )
        gate.update(page, isLoading: false)
        #expect(gate.claim(page, appearingIndex: 47))
        #expect(!gate.claim(page, appearingIndex: 47))
        #expect(gate.claimRetry(page))
        #expect(!gate.claimRetry(page))
        gate.finishRetry(page)
        #expect(gate.claimRetry(page))
        var next = page
        next.position = 2
        gate.update(next, isLoading: false)
        gate.finishRetry(page)
        #expect(!gate.claimRetry(page))
        #expect(gate.claim(next, appearingIndex: 47))
    }

    @Test("同查询留住卡片偏移，行消失时沿用幸存邻项原位置")
    @MainActor
    func anchorsKeepCutOffAndNearestVisibleRow() {
        let positions = RepoCardScrollPositions()
        let anchor = RepoCardScrollAnchor(candidates: [.init(id: 40, offset: -17), .init(id: 41, offset: 96)])
        positions.save(anchor, for: "account1:listA")
        let saved = positions.anchor(for: "account1:listA")
        #expect(saved?.surviving(in: [40, 41])?.offset == -17)
        #expect(saved?.surviving(in: [41, 42])?.id == AnyHashable(41))
        #expect(saved?.surviving(in: [41, 42])?.offset == 96)
        #expect(saved?.surviving(in: [38, 42], previousOrder: [38, 39, 40, 41, 42])?.id == AnyHashable(42))
        #expect(positions.anchor(for: "account2:listA") == nil)
    }

    @Test("分类回切等深页锚点就绪才淡入，追加和同查询刷新不重播")
    @MainActor
    func deepRevisitWaitsForItsAnchorOnce() {
        let positions = RepoCardScrollPositions()
        let viewport = RepoCardViewport()
        func publish(_ query: String, _ ids: [Int]) {
            viewport.update(.init(query: query, ids: ids.map(AnyHashable.init), temporaryLeadingID: nil),
                            positions: positions, prioritizesExplicitScroll: false) { _ in }
        }
        let firstWindow = Array(1...80)
        publish("0:swift", firstWindow)
        #expect(viewport.entrance.phase == .ready("0:swift"))
        #expect(viewport.claimReveal(id: 1, query: "0:swift"))
        positions.save(.init(candidates: [.init(id: 74, offset: -17)]), for: "0:swift")
        publish("0:go", [100, 101])
        #expect(positions.visibleLimit(for: "swift", scope: 0) == 80)
        #expect(viewport.entrance.awaitsPosition(for: "0:swift", positions: positions))
        publish("0:swift", firstWindow)
        #expect(!viewport.claimReveal(id: 1, query: "0:swift"))
        publish("0:swift", Array(1...100))
        #expect(viewport.pending?.candidate.id == AnyHashable(74))
        #expect(viewport.pending?.candidate.offset == -17)
        #expect(viewport.pending?.isAppendStabilization == false)
        viewport.entrance.didRestore("0:go")
        #expect(viewport.entrance.phase == .restoring("0:swift"))
        viewport.entrance.didRestore("0:swift")
        #expect(!viewport.entrance.awaitsPosition(for: "0:swift", positions: positions))
        publish("0:swift", Array(1...120))
        publish("0:swift", Array((1...120).reversed()))
        #expect(viewport.entrance.phase == .restored("0:swift"))
        #expect(!viewport.claimReveal(id: 1, query: "0:swift"))
    }

    @Test("显式定位或快速切走时，旧分类就绪不再触发淡入")
    @MainActor
    func explicitNavigationSupersedesRevisit() {
        let positions = RepoCardScrollPositions()
        positions.save(.init(candidates: [.init(id: 90, offset: -12)]), for: "stars")
        let snapshot = RepoCardViewport.Snapshot(query: "stars", ids: [90], temporaryLeadingID: nil)
        let viewport = RepoCardViewport()
        viewport.update(snapshot, positions: positions, prioritizesExplicitScroll: false) { _ in }
        viewport.explicitScroll()
        viewport.entrance.didRestore("stars")
        #expect(viewport.entrance.phase == .ready("stars"))
        #expect(viewport.pending == nil)
        viewport.detach()
        viewport.update(snapshot, positions: positions, prioritizesExplicitScroll: true) { _ in }
        #expect(!viewport.entrance.awaitsPosition(for: "stars", positions: positions))
        #expect(!viewport.claimReveal(id: 90, query: "stars"))
    }

    @Test("追加稳定只锁定旧可见行，绝不主动滚到离屏行")
    func appendAnchorKeepsMountedCandidateOnly() {
        let anchor = RepoCardScrollAnchor(candidates: [.init(id: 40, offset: -17), .init(id: 41, offset: 96)])
        #expect(anchor.appendCandidate(in: [40, 41, 42])?.id == AnyHashable(40))
        #expect(anchor.appendCandidate(in: [41, 42])?.id == AnyHashable(41))
        #expect(anchor.appendCandidate(in: [42]) == nil)
    }

    @Test("临时置顶撤下后不追随回到正式排序的同一仓库")
    func releasedTemporaryPinDoesNotAnchorItsNormalRow() {
        let anchor = RepoCardScrollAnchor(candidates: [.init(id: 99, offset: 0), .init(id: 1, offset: 112)])
        let restored = anchor.surviving(in: [1, 2, 99], previousOrder: [99, 1, 2], excluding: 99)
        #expect(restored?.id == AnyHashable(1))
        #expect(restored?.offset == 112)
    }

    @Test("撤下首张卡片后恢复偏移不越过 AppKit 文档顶边")
    @MainActor
    func restorationDoesNotLeaveSpaceAboveFirstCard() {
        let size = CGSize(width: 420, height: 600)
        let clip = NSClipView(frame: CGRect(origin: .zero, size: size))
        clip.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 2_400))
        let anchor = RepoCardScrollAnchor.Candidate(id: 1, offset: 112)
        let firstRow = CGRect(x: 0, y: 0, width: 420, height: 112)
        let correction = anchor.correction(row: firstRow, viewport: clip.bounds, isFlipped: true)

        #expect(correction == -112)
        #expect(RepoCardScrollAnchor.constrainedRestorationOrigin(CGPoint(x: 0, y: correction), in: clip) == .zero)
        let interior = CGPoint(x: 0, y: 720)
        #expect(RepoCardScrollAnchor.constrainedRestorationOrigin(interior, in: clip) == interior)
    }

    @Test("翻转和非翻转文档均维持半张卡片的视口内偏移")
    func anchorCorrectionUsesDocumentCoordinates() {
        let anchor = RepoCardScrollAnchor.Candidate(id: 40, offset: -17)
        let viewport = CGRect(x: 0, y: 50, width: 400, height: 600)
        let flippedRow = CGRect(x: 0, y: 80, width: 400, height: 100)
        let unflippedRow = CGRect(x: 0, y: 520, width: 400, height: 100)
        #expect(anchor.correction(row: flippedRow, viewport: viewport, isFlipped: true) == 47)
        #expect(anchor.correction(row: unflippedRow, viewport: viewport, isFlipped: false) == -47)
    }

    @Test("新查询从二十项开始，回切保留自己的展开范围")
    func pageWindowsAreIndependent() {
        var windows = RepoCardPageWindows<String>()
        windows.remember(60, for: "A")
        #expect(windows["A"] == 60)
        #expect(windows["B"] == 20)
        windows.remember(40, for: "B")
        windows.remember(20, for: "A")
        #expect(windows["A"] == 60)
        #expect(windows["B"] == 40)
    }

    @Test("短列表和边界索引保持安全")
    func handlesShortListsAndInvalidIndices() {
        #expect(ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 0,
            itemCount: 1,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 0,
            itemCount: 0,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 40,
            itemCount: 40,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldPrefetch(
            appearingIndex: 39,
            itemCount: 40,
            hasMore: false
        ))
    }

    @Test("瀑布流分列后两列都能进入统一预取窗口")
    func prefetchesAcrossMasonryColumnsUsingSourceIndices() {
        let columns = SmartCollectionMasonryDistribution.distribute(
            Array(0..<16),
            columnCount: 2
        )

        #expect(columns == [
            [0, 2, 4, 6, 8, 10, 12, 14],
            [1, 3, 5, 7, 9, 11, 13, 15]
        ])
        #expect(columns.allSatisfy { column in
            column.contains { index in
                ListPaginationPolicy.shouldPrefetch(
                    appearingIndex: index,
                    itemCount: 16,
                    hasMore: true
                )
            }
        })
    }

    @Test("瀑布流追加新页不重排历史卡片")
    func appendsMasonryPageWithoutRebuildingPrefix() {
        var columns = SmartCollectionMasonryDistribution.distribute(
            Array(0..<40),
            columnCount: 3
        )
        let prefixColumns = columns

        SmartCollectionMasonryDistribution.append(
            Array(40..<80),
            startingAt: 40,
            to: &columns
        )

        #expect(columns == SmartCollectionMasonryDistribution.distribute(
            Array(0..<80),
            columnCount: 3
        ))
        #expect(zip(prefixColumns, columns).allSatisfy { prefix, appended in
            Array(appended.prefix(prefix.count)) == prefix
        })
    }

    @Test("宽屏瀑布流按纵向行数判断首屏补页")
    func countsMasonryRowsForVisibleWindowFill() {
        #expect(SmartCollectionMasonryDistribution.rowCount(itemCount: 0, columnCount: 7) == 0)
        #expect(SmartCollectionMasonryDistribution.rowCount(itemCount: 40, columnCount: 7) == 6)
        #expect(SmartCollectionMasonryDistribution.rowCount(itemCount: 80, columnCount: 7) == 12)

        #expect(ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: SmartCollectionMasonryDistribution.rowCount(itemCount: 40, columnCount: 7),
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: SmartCollectionMasonryDistribution.rowCount(itemCount: 80, columnCount: 7),
            hasMore: true
        ))
    }

    @Test("过滤后不足预取窗口时继续补页")
    func fillsFilteredVisibleWindow() {
        #expect(ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: 0,
            hasMore: true
        ))
        #expect(ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: 9,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: 10,
            hasMore: true
        ))
        #expect(!ListPaginationPolicy.shouldFillVisibleWindow(
            visibleItemCount: 0,
            hasMore: false
        ))
    }
}
