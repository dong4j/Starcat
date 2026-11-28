//
//  DisclosureScrolling.swift
//  Starcat
//
//  让纵向滚动区内由用户主动展开的分组进入视口。
//  滚动请求以容器为作用域，展开状态仍由各页面持有。
//

import SwiftUI

/// 分组整体可容纳时交给 SwiftUI 做最小位移，过高时从标题开始露出内容。
enum DisclosureScrollAlignment: Equatable {
    case nearest
    case top
}

/// 每个滚动容器只消费最近一次展开请求。手动滚动或另一次点击会让旧回调失效。
@MainActor
final class DisclosureScrollRequests {
    var viewportHeight: CGFloat = 0
    private var pending: UUID?
    private var isUserScrolling = false

    func begin(expanding: Bool) -> UUID? {
        pending = expanding && !isUserScrolling ? UUID() : nil
        return pending
    }

    func isPending(_ request: UUID) -> Bool {
        pending == request
    }

    func cancel() {
        pending = nil
    }

    func updatePhase(_ phase: ScrollPhase) {
        isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        if isUserScrolling { cancel() }
    }

    /// 消费后，分组后续的异步内容和尺寸变化都不会再次拉动视口。
    func consume(_ request: UUID, sectionHeight: CGFloat) -> DisclosureScrollAlignment? {
        guard isPending(request), sectionHeight > 0 else { return nil }
        cancel()
        return viewportHeight > 0 && sectionHeight > viewportHeight ? .top : .nearest
    }
}

private extension EnvironmentValues {
    @Entry var disclosureScrollContext: DisclosureScrollContext?
}

private struct DisclosureScrollContext {
    let proxy: ScrollViewProxy
    let requests: DisclosureScrollRequests
}

/// 必须挂在拥有目标的纵向 Form 或 ScrollView 上，内部的折叠才能获得同一视口和代理。
private struct DisclosureScrollScope: ViewModifier {
    let proxy: ScrollViewProxy
    @State private var requests = DisclosureScrollRequests()

    func body(content: Content) -> some View {
        content
            .environment(\.disclosureScrollContext, DisclosureScrollContext(proxy: proxy, requests: requests))
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { requests.viewportHeight = $0 }
            .onScrollPhaseChange { _, phase in requests.updatePhase(phase) }
            .onDisappear {
                requests.cancel()
                requests.updatePhase(.idle)
            }
    }
}

extension View {
    /// 已有深链定位的容器复用自己的 reader，避免增加一层竞争滚动的代理。
    func disclosureScrolling(using proxy: ScrollViewProxy) -> some View {
        modifier(DisclosureScrollScope(proxy: proxy))
    }

    func disclosureScrolling() -> some View {
        ScrollViewReader { proxy in
            disclosureScrolling(using: proxy)
        }
    }
}

/// 将标题和正文作为一个定位目标。只有调用标题的切换动作时才登记滚动请求。
struct DisclosureScrollTarget<GroupContent: View>: View {
    @Binding var isExpanded: Bool
    var animation: Animation = .easeInOut(duration: 0.18)
    @ViewBuilder let content: (_ toggleExpansion: @escaping () -> Void) -> GroupContent

    @Environment(\.disclosureScrollContext) private var scrollContext
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var anchor = UUID()
    @State private var layoutRequest: UUID?

    var body: some View {
        if let scrollContext {
            content(toggleExpansion)
                .id(anchor)
                .background {
                    if let request = layoutRequest, isExpanded {
                        Color.clear
                            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                                reveal(request, sectionHeight: height, in: scrollContext)
                            }
                            .id(request)
                    }
                }
                .onChange(of: isExpanded) { _, expanded in
                    if !expanded { layoutRequest = nil }
                }
        } else {
            content(toggleExpansion)
        }
    }

    private func toggleExpansion() {
        let expanding = !isExpanded
        let request = scrollContext?.requests.begin(expanding: expanding)
        layoutRequest = nil
        withAnimation(reduceMotion ? nil : animation, completionCriteria: .removed) {
            isExpanded = expanding
        } completion: {
            guard let request, isExpanded, scrollContext?.requests.isPending(request) == true else { return }
            // 动效关闭时完成回调可能先于布局。插入一次性测量视图，等实际尺寸后再定位。
            layoutRequest = request
        }
    }

    private func reveal(_ request: UUID, sectionHeight: CGFloat, in context: DisclosureScrollContext) {
        guard layoutRequest == request, isExpanded, sectionHeight > 0 else { return }
        layoutRequest = nil
        guard let alignment = context.requests.consume(request, sectionHeight: sectionHeight) else { return }

        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            context.proxy.scrollTo(anchor, anchor: alignment == .top ? .top : nil)
        }
    }
}
