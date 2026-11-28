// 验证当前星标快照在日期缺失、同刻入场和不同时区下仍能准确回放。
import Foundation
import Testing
@testable import Starcat

@Suite("个人星标历史快照")
struct PersonalStarHistorySnapshotTests {
    @Test("按真实收藏时间与稳定 ID 入场，日期缺失只计入总数")
    func stableOrderAndCoverage() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 8 * 3_600))
        let snapshot = PersonalStarHistorySnapshot(repos: [
            repo(41, "2023-12-31T16:00:00.000Z"),
            repo(21, "2024-01-03T00:00:00+08:00"),
            repo(12, "2024-01-01T00:00:00+08:00"),
            repo(25, nil),
            repo(26, "unknown")
        ], calendar: calendar)

        #expect(snapshot.entries.map(\.repo.id) == [12, 41, 21])
        #expect(snapshot.entries.map(\.position) == [0, 0, 1])
        #expect(snapshot.totalCount == 5)
        #expect(snapshot.undatedCount == 2)
        #expect(snapshot.bars.reduce(0, +) == 3)
        let first = try #require(snapshot.date(at: 0))
        let middle = try #require(snapshot.date(at: 0.5))
        let last = try #require(snapshot.date(at: 1))
        #expect(snapshot.count(on: first) == 2)
        #expect(snapshot.count(on: middle) == 0)
        #expect(snapshot.count(on: last) == 1)
    }

    @Test("单个收藏日期与无日期快照都有确定的停点")
    func singleAndUndatedSnapshots() {
        let calendar = Calendar(identifier: .gregorian)
        let single = PersonalStarHistorySnapshot(repos: [repo(1, "2024-01-01T00:00:00Z")], calendar: calendar)
        #expect(single.entries.map(\.position) == [0])
        #expect(single.date(at: 0) == single.date(at: 1))
        let undated = PersonalStarHistorySnapshot(repos: [repo(2, nil)], calendar: calendar)
        #expect(undated.entries.isEmpty)
        #expect(undated.undatedCount == 1)
        #expect(undated.date(at: 1) == nil)
    }

    private func repo(_ id: Int64, _ starredAt: String?) -> Repo {
        var value = Repo.makeMinimal(owner: "test", name: "repo-\(id)")
        value.id = id
        value.isStarred = true
        value.starredAt = starredAt
        return value
    }
}

/// 详情选择须让出 WebKit 当前回调，空白点击和仓库点击都遵守最后一次操作优先。
@Suite("星标历史详情选择")
@MainActor
struct PersonalStarHistoryDetailRequestsTests {
    @Test("同轮连续点击只在下一轮处理最后一次选择")
    func appliesLatestSelectionAfterCallback() async {
        let requests = PersonalStarHistoryDetailRequests()
        var opened = [String]()
        requests.schedule { opened.append("first") }
        requests.schedule { opened.append("second") }

        #expect(opened.isEmpty)
        await afterMainQueueTurn()
        #expect(opened == ["second"])
    }

    @Test("同轮点完仓库再点空白，不会迟到打开详情")
    func blankClickSupersedesOpening() async {
        let requests = PersonalStarHistoryDetailRequests()
        var selection: String? = "previous"
        requests.schedule { selection = "clicked" }
        requests.schedule { selection = nil }

        #expect(selection == "previous")
        await afterMainQueueTurn()
        #expect(selection == nil)
    }

    @Test("关闭时取消待打开详情，重开后仍可选择")
    func cancelsPendingOpen() async {
        let requests = PersonalStarHistoryDetailRequests()
        var opened = [String]()
        requests.schedule { opened.append("closed") }
        requests.cancel()
        await afterMainQueueTurn()
        #expect(opened.isEmpty)

        requests.schedule { opened.append("reopened") }
        await afterMainQueueTurn()
        #expect(opened == ["reopened"])
    }

    private func afterMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
