//
//  DisclosureScrollRequestsTests.swift
//  StarcatTests
//
//  验证展开滚动的定位规则，以及连点、手动滚动和容器离开后的请求失效。
//

import SwiftUI
import Testing
@testable import Starcat

/// 确定性验证容器状态，实际 Form 与 ScrollView 动效由界面验收。
@MainActor
@Suite("展开滚动请求")
struct DisclosureScrollRequestsTests {
    @Test("能完整显示时最小滚动，超出视口时对齐顶部")
    func choosesAlignmentForExpandedHeight() throws {
        let requests = DisclosureScrollRequests()
        requests.viewportHeight = 420

        let fittingRequest = try #require(requests.begin(expanding: true))
        #expect(requests.consume(fittingRequest, sectionHeight: 420) == .nearest)

        let oversizedRequest = try #require(requests.begin(expanding: true))
        #expect(requests.consume(oversizedRequest, sectionHeight: 421) == .top)
    }

    @Test("等到有真实高度才消费，并且每次请求只消费一次")
    func consumesOnlyOnceAfterLayout() throws {
        let requests = DisclosureScrollRequests()
        let request = try #require(requests.begin(expanding: true))

        #expect(requests.consume(request, sectionHeight: 0) == nil)
        #expect(requests.consume(request, sectionHeight: 100) == .nearest)
        #expect(requests.consume(request, sectionHeight: 200) == nil)
    }

    @Test("新展开接替旧请求，收起和离开容器取消定位")
    func cancelsSupersededRequests() throws {
        let requests = DisclosureScrollRequests()
        let first = try #require(requests.begin(expanding: true))
        let second = try #require(requests.begin(expanding: true))
        #expect(!requests.isPending(first))
        #expect(requests.isPending(second))

        #expect(requests.begin(expanding: false) == nil)
        #expect(!requests.isPending(second))

        let last = try #require(requests.begin(expanding: true))
        requests.cancel()
        #expect(!requests.isPending(last))
    }

    @Test("用户滚动期间不接管视口，程序化滚动不影响请求",
          arguments: [ScrollPhase.tracking, .interacting, .decelerating])
    func respectsUserScroll(phase: ScrollPhase) throws {
        let requests = DisclosureScrollRequests()
        let interrupted = try #require(requests.begin(expanding: true))
        requests.updatePhase(phase)
        #expect(!requests.isPending(interrupted))
        #expect(requests.begin(expanding: true) == nil)

        requests.updatePhase(.idle)
        let later = try #require(requests.begin(expanding: true))
        requests.updatePhase(.animating)
        #expect(requests.consume(later, sectionHeight: 100) == .nearest)
    }
}
