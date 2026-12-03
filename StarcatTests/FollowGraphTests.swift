//
//  FollowGraphTests.swift
//  StarcatTests
//
//  覆盖有向图、刷新删除、账户隔离与迟到响应。测试根目录全部为临时目录，
//  不读取当前登录用户或 Keychain，不产生 GitHub 请求。
//

import AppKit
import Foundation
import SwiftUI
import Testing
import WebKit
@testable import Starcat

private func node(_ id: Int) -> FollowGraphNode {
    .init(id: String(id), login: "user\(id)", name: nil, avatarURL: nil)
}

private func page(_ source: Int, _ targets: [Int], next: String? = nil, remaining: Int = 5_000) -> FollowGraphPage {
    .init(source: node(source), nodes: targets.map(node), cursor: next, hasNextPage: next != nil,
          totalCount: targets.count, remaining: remaining,
          resetAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600)))
}

/// 用不显示的 AppKit 窗口验证布局回调与覆盖层挂载的先后顺序。
@MainActor
@Suite("图谱覆盖层挂载")
struct FollowGraphWindowOverlayTests {
    @Test("图谱挂载等当前布局结束，已关闭的覆盖层不会迟到挂载")
    func mountsAfterLayoutAndCancelsPendingPresentation() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        let content = try #require(window.contentView)
        let container = try #require(content.superview)
        let probe = FollowGraphWindowOverlay<EmptyView>.Probe()
        let coordinator = FollowGraphWindowOverlay<EmptyView>.Coordinator()
        content.addSubview(probe)
        defer { coordinator.detach() }

        coordinator.update(AnyView(EmptyView()), from: probe)
        coordinator.detach()
        await afterQueuedMount()
        #expect(coordinator.host == nil)

        let windowFrame = window.frame
        coordinator.update(AnyView(EmptyView()), from: probe)
        #expect(coordinator.host == nil)
        await afterQueuedMount()
        let host = try #require(coordinator.host)
        #expect(host.superview === container)
        #expect(host.frame == container.bounds)
        #expect(window.frame == windowFrame)
        window.setContentSize(NSSize(width: 920, height: 660))
        #expect(host.frame == container.bounds)
        coordinator.detach()
        #expect(host.superview == nil)
    }

    private func afterQueuedMount() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// 用离屏普通主窗检查覆盖层几何与事件，不依赖真实用户窗口或系统桌面。
@MainActor
@Suite("主窗口工作区整窗覆盖")
struct MainWindowWorkspaceOverlayTests {
    @Test("全窗挂载随 resize 对齐原生按钮，按钮不可见时回退且不重建宿主")
    func followsWindowAndPreservesNativeControls() async throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1440, height: 878),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        let container = try #require(content.superview)
        let probe = MainWindowWorkspaceOverlay<Color>.Probe()
        let coordinator = MainWindowWorkspaceOverlay<Color>.Coordinator()
        content.addSubview(probe)
        defer {
            coordinator.detach()
            window.close()
        }
        var controlsGeometry = MainWindowWorkspaceControlsGeometry()
        var toolbarRow: NSView?
        func update(_ isPresented: Bool) {
            coordinator.update(from: probe, isPresented: isPresented) { geometry in
                controlsGeometry = geometry
                return AnyView(
                    VStack(spacing: 0) {
                        MainWindowWorkspaceToolbarLayout(centerFromTop: geometry.centerFromTop) {
                            ToolbarRowProbe { toolbarRow = $0 }.frame(width: 120, height: 24)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                )
            }
        }

        // 首次打开前就要有同一宿主：分面入场的起点是收起态，而不是直接出现在顶边。
        update(false)
        await nextLayout()
        let cover = coordinator.cover
        let host = try #require(cover.subviews.first)
        #expect(cover.hitTest(NSPoint(x: container.bounds.midX, y: container.bounds.midY)) == nil)
        update(true)
        await nextLayout()
        #expect(cover.subviews.first === host)
        #expect(cover.superview === container)
        #expect(cover.frame == container.bounds)
        #expect(host.frame == cover.bounds)
        #expect(cover.hitTest(NSPoint(x: container.bounds.midX, y: container.bounds.midY)) != nil)
        let close = try #require(window.standardWindowButton(.closeButton))
        let closeCenter = NSPoint(x: close.bounds.midX, y: close.bounds.midY)
        let buttons = [close, try #require(window.standardWindowButton(.miniaturizeButton)),
                       try #require(window.standardWindowButton(.zoomButton))]
        func expectToolbarCenter(alignedToNative: Bool) throws {
            container.layoutSubtreeIfNeeded()
            let row = try #require(toolbarRow)
            let rowCenterFromTop = cover.bounds.maxY - row.convert(row.bounds, to: cover).midY
            if alignedToNative {
                let native = buttons.reduce(CGRect.null) { $0.union($1.convert($1.bounds, to: cover)) }
                let measured = try #require(controlsGeometry.centerFromTop)
                #expect(abs(measured - (cover.bounds.maxY - native.midY)) < 0.1)
                #expect(abs(rowCenterFromTop - measured) < 1)
                #expect(cover.trafficLightFrame.contains(close.convert(closeCenter, to: cover)))
                #expect(cover.hitTest(close.convert(closeCenter, to: container)) == nil)
            } else {
                #expect(controlsGeometry == MainWindowWorkspaceControlsGeometry())
                #expect(abs(rowCenterFromTop - 20) < 1) // 原本的 8pt 顶边距 + 24pt 按钮的一半。
                #expect(cover.trafficLightFrame.isNull)
            }
        }
        try expectToolbarCenter(alignedToNative: true)

        window.setContentSize(NSSize(width: 1580, height: 763))
        container.layoutSubtreeIfNeeded()
        await nextLayout()
        #expect(cover.frame == container.bounds)
        #expect(host.frame == cover.bounds)
        try expectToolbarCenter(alignedToNative: true)

        // 不重新注入 SwiftUI 根，模拟原生按钮显隐后由 AppKit 几何更新直接触发回退。
        buttons.forEach { $0.isHidden = true }
        coordinator.scheduleLayout(from: probe)
        await nextLayout()
        try expectToolbarCenter(alignedToNative: false)
        buttons.forEach { $0.isHidden = false }
        coordinator.scheduleLayout(from: probe)
        await nextLayout()
        try expectToolbarCenter(alignedToNative: true)

        update(false)
        await nextLayout()
        #expect(cover.hitTest(NSPoint(x: container.bounds.midX, y: container.bounds.midY)) == nil)
        #expect(cover.subviews.first === host)
        update(true)
        await nextLayout()
        #expect(cover.subviews.first === host)
        coordinator.detach()
        #expect(cover.superview == nil)
    }

    @Test("开关反转保留宿主和底层绘制，只在最终退场后交回鼠标命中")
    func reversesWithoutExposingOldInteraction() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        let container = try #require(content.superview)
        let probe = MainWindowWorkspaceOverlay<Color>.Probe()
        let coordinator = MainWindowWorkspaceOverlay<Color>.Coordinator()
        let lowerProbe = MainWindowContentOverlay<Color>.ProbeView(frame: CGRect(x: 160, y: 0, width: 640, height: 600))
        let lowerCoordinator = MainWindowContentOverlay<Color>.Coordinator()
        content.addSubview(probe)
        content.addSubview(lowerProbe)
        defer {
            coordinator.detach()
            lowerCoordinator.detach()
            window.close()
        }
        let cover = coordinator.cover
        var reveals = 0
        var collapses = 0
        func update(_ presented: Bool, reduceMotion: Bool = false) {
            coordinator.update(from: probe, isPresented: presented, reduceMotion: reduceMotion,
                               onReveal: { reveals += 1 }, onCollapse: { collapses += 1 }) { _ in AnyView(Color.red) }
        }
        update(false)
        await nextLayout()
        let host = try #require(cover.subviews.first)
        let layer = try #require(cover.layer)
        #expect(layer.sublayerTransform.m42 == -cover.bounds.height)
        await nextLayout()
        #expect(reveals == 0)

        // 日报／洞察也可能在整窗宿主之后挂载，确认其始终位于下层且保持绘制。
        let lowerRoot = MainWindowContentOverlayBody(isPresented: true, reduceMotion: true,
                                                     environment: EnvironmentValues()) { Color.green }
        lowerCoordinator.update(from: lowerProbe, rootView: lowerRoot, interceptsEvents: false)
        let coverIndex = try #require(container.subviews.firstIndex(of: cover))
        let lowerHost = container.subviews[coverIndex - 1]
        #expect(lowerHost.frame.width == 640)
        #expect(!lowerHost.isHidden)
        #expect(lowerHost.hitTest(NSPoint(x: 420, y: 300)) == nil)

        update(true)
        await nextLayout()
        let opening = try #require(layer.animation(forKey: "workspaceSlide") as? CABasicAnimation)
        #expect((opening.fromValue as? CGFloat) == -cover.bounds.height)
        #expect((opening.toValue as? CGFloat) == 0)
        let center = NSPoint(x: container.bounds.midX, y: container.bounds.midY)
        #expect(cover.hitTest(center) === cover)
        await nextLayout()
        #expect(reveals == 1)

        // 先确认入场已就位，再发起真正有位移的退场，避免“刚打开就归零”的短路。
        update(true, reduceMotion: true)
        await nextLayout()
        update(false)
        await nextLayout()
        #expect(layer.animation(forKey: "workspaceSlide") != nil)
        #expect(cover.hitTest(center) === cover)
        #expect(collapses == 0)
        update(true, reduceMotion: true)
        await nextLayout()
        await nextLayout()
        try await Task.sleep(for: .milliseconds(300))
        #expect(collapses == 0)
        #expect(cover.subviews.first === host)
        #expect(layer.sublayerTransform.m42 == 0)
        #expect(cover.acceptsPanelEvents)
        #expect(!lowerHost.isHidden)

        update(false, reduceMotion: true)
        await nextLayout()
        #expect(collapses == 1)
        #expect(cover.hitTest(center) == nil)
        #expect(layer.sublayerTransform.m42 == -cover.bounds.height)
        #expect(cover.subviews.first === host)
    }

    @Test("工作区进出时，标题栏下的三栏基准和已滚动的仓库列表固定在窗口原位")
    func keepsUnderlyingColumnsBelowToolbar() async throws {
        let state = NavigationFixtureState()
        let main = NSHostingController(rootView: UnderlyingNavigation(state: state))
        main.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 878),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = main
        window.setContentSize(NSSize(width: 1440, height: 878))
        defer { window.close() }
        let content = try #require(window.contentView)
        let container = try #require(content.superview)
        func layout() async {
            await nextLayout()
            container.layoutSubtreeIfNeeded()
            await nextLayout()
            container.layoutSubtreeIfNeeded()
        }
        await layout()
        let toolbar = try #require(window.toolbar)
        let inset = content.safeAreaInsets.top
        let outer = window.frame
        let usable = window.contentLayoutRect
        #expect(inset > 0 && toolbar.isVisible)
        let markers = try ["profile", "list", "detail"].map { try #require(state.markers[$0]) }
        func frames() -> [CGRect] { markers.map { $0.convert($0.bounds, to: nil) } }
        let baseline = frames()
        #expect(baseline.allSatisfy { abs($0.maxY - usable.maxY) < 1 })
        let scroll = try #require(state.markers["rows"]?.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 180))
        scroll.reflectScrolledClipView(scroll.contentView)
        let origin = scroll.contentView.bounds.origin
        let viewport = scroll.convert(scroll.bounds, to: nil)
        #expect(origin.y > 0)

        func expectUnmoved(_ stage: String) {
            #expect(frames() == baseline, "\(stage)：头像、中栏标题和仓库详情的实际窗口坐标")
            #expect(window.frame == outer && window.contentLayoutRect == usable, "\(stage)：窗口与内容布局区")
            #expect(content.safeAreaInsets.top == inset && window.toolbar === toolbar && toolbar.isVisible)
            #expect(scroll.convert(scroll.bounds, to: nil) == viewport, "\(stage)：列表可见区域")
            #expect(scroll.contentView.bounds.origin == origin, "\(stage)：列表滚动位置")
            #expect(markers.allSatisfy { $0.isDescendant(of: content) })
        }
        state.installShell = true
        await layout()
        let cover = try #require(container.subviews.compactMap { $0 as? MainWindowWorkspaceCoverView }.first)
        let middle = container.convert(CGPoint(x: viewport.midX, y: viewport.midY), from: nil)
        expectUnmoved("首次挂壳")
        state.blocksInput = true
        state.presented = true
        await layout()
        #expect(container.hitTest(middle) === cover)
        expectUnmoved("开场")
        state.reduceMotion = true // 离屏窗口不依赖屏幕刷新帧；将生产过渡结算到打开态。
        await layout()
        #expect(cover.acceptsPanelEvents)
        expectUnmoved("已打开")
        state.reduceMotion = false
        state.presented = false
        await layout()
        #expect(cover.blocksInteraction && !cover.acceptsPanelEvents)
        expectUnmoved("退场")
        state.reduceMotion = true
        await layout()
        #expect(!state.blocksInput && !cover.blocksInteraction)
        #expect(container.hitTest(middle)?.isDescendant(of: content) == true)
        expectUnmoved("已关闭")
    }

    /// 不创建业务依赖：只驱动与 HomeView 相同的输入守卫、真实三栏工具栏和工作区宿主。
    @MainActor private final class NavigationFixtureState: ObservableObject {
        @Published var installShell = false
        @Published var blocksInput = false
        @Published var presented = false
        @Published var reduceMotion = false
        var markers: [String: NSView] = [:]
    }

    private struct UnderlyingNavigation: View {
        @ObservedObject var state: NavigationFixtureState

        private func header(_ name: String) -> some View {
            Text(verbatim: name).background(ToolbarRowProbe { state.markers[name] = $0 })
        }

        var body: some View {
            NavigationSplitView {
                VStack { header("profile"); Spacer() }
            } content: {
                VStack {
                    header("list")
                    ScrollView { Color.clear.frame(height: 1800).background(ToolbarRowProbe { state.markers["rows"] = $0 }) }
                }
                .navigationTitle("Repositories").navigationSubtitle("All repositories")
                .toolbar { Button("List action") {} }
            } detail: {
                VStack { header("detail"); Spacer() }.toolbar { Button("Detail action") {} }
            }
            .mainWindowNavigationInteraction(graphPresented: false, workspaceBlocksInput: state.blocksInput)
            .background {
                if state.installShell {
                    MainWindowWorkspaceOverlay(isPresented: state.presented, blocksInteraction: state.blocksInput,
                                               reduceMotion: state.reduceMotion, onCollapse: { state.blocksInput = false }) { _ in
                        Color.red
                    }.frame(width: 0, height: 0)
                }
            }
        }
    }

    /// 把 SwiftUI 顶栏的实际布置结果转回 AppKit 坐标，避免测试只重复生产公式。
    private struct ToolbarRowProbe: NSViewRepresentable {
        let onMake: (NSView) -> Void

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            onMake(view)
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private func nextLayout() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// 离屏窗口复现图谱覆盖层的挂载方式，测试原生移动经过 WebKit 和真实拾取画布后的结果。
@MainActor
@Suite("星标图谱悬停")
struct StarHistoryCanvasHoverTests {
    @Test("鼠标移入仓库只放大节点，移出后恢复原尺寸")
    func forwardsMouseMoveToLiveCanvas() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = try #require(window.contentView?.superview)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // 离屏 WebKit 会停掉显示帧并延迟拾取画布的计时器。两者共用测试时钟，
        // 命中和绘制仍由打包后的真实画布完成。
        configuration.userContentController.addUserScript(WKUserScript(source: """
            Object.defineProperty(document, 'hidden', {value: false});
            const getContext = HTMLCanvasElement.prototype.getContext;
            HTMLCanvasElement.prototype.getContext = function (kind, options) {
                const context = getContext.apply(this, arguments);
                if (kind === '2d' && options?.willReadFrequently) window.testPickingContext = context;
                return context;
            };
            let now = performance.now();
            const timeOrigin = Date.now() - now;
            Object.defineProperty(performance, 'now', {value: () => now});
            Date.now = () => timeOrigin + now;
            const queuedFrames = new Map();
            const timers = new Map();
            let lastHandle = 0;
            window.requestAnimationFrame = callback => {
                queuedFrames.set(++lastHandle, callback);
                return lastHandle;
            };
            window.cancelAnimationFrame = id => queuedFrames.delete(id);
            window.setTimeout = (callback, delay = 0, ...args) => {
                timers.set(++lastHandle, {at: now + delay, run: () => callback(...args)});
                return lastHandle;
            };
            window.clearTimeout = id => timers.delete(id);
            window.renderTestFrame = () => {
                now += 32;
                for (const [id, timer] of [...timers]) {
                    if (timer.at <= now && timers.delete(id)) timer.run();
                }
                for (const [id, callback] of [...queuedFrames]) {
                    if (queuedFrames.delete(id)) callback(now);
                }
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let events = CanvasEvents()
        configuration.userContentController.add(events, name: "followGraph")
        let web = StarHistoryTrackingWebView(frame: container.bounds, configuration: configuration)
        container.addSubview(web, positioned: .above, relativeTo: nil)
        web.updateTrackingAreas()
        #expect(web.trackingAreas.contains { ($0.owner as? WKWebView) === web && $0.options.contains(.mouseMoved) })
        defer {
            web.evaluateJavaScript("window.followGraph?.destroy()")
            web.stopLoading()
            web.removeFromSuperview()
        }

        let pageURL = try #require(Bundle.main.url(forResource: "follow-graph", withExtension: "html"))
        web.loadFileURL(pageURL, allowingReadAccessTo: pageURL.deletingLastPathComponent())
        for _ in 0..<150 where !events.ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(events.ready)
        _ = try await web.evaluateJavaScript("""
            const canvas = document.querySelector('#graph canvas');
            const context = canvas.getContext('2d');
            const movePointer = window.followGraph.movePointer;
            window.followGraph.movePointer = location => {
                window.testPointer = location;
                movePointer(location);
            };
            const drawImage = context.drawImage;
            context.drawImage = function (image, left, top, width, height) {
                const centerX = left + width / 2, centerY = top + height / 2;
                if (Math.hypot(centerX, centerY) > 1) {
                    const transform = this.getTransform();
                    const scale = window.devicePixelRatio;
                    window.repoDraw = [
                        (centerX * transform.a + transform.e) / scale,
                        (centerY * transform.d + transform.f) / scale,
                        width
                    ];
                }
                return drawImage.apply(this, arguments);
            };
            window.testRepoSample = () => {
                const sample = window.repoDraw;
                if (!sample || !window.testPickingContext) return null;
                const [centerX, centerY] = sample;
                const pixel = window.testPickingContext.getImageData(
                    centerX * devicePixelRatio, centerY * devicePixelRatio, 1, 1
                );
                return pixel.data[3] > 0 ? sample : null;
            };
            window.followGraph.update({
                sequence: 1, session: 'hover-test', root: 'account', kind: 'stars',
                revision: 1, dark: true, reduceMotion: false, active: true,
                nodes: [{id: 'account', name: 'Viewer'}, {id: 'repo', name: 'owner/repo', position: 1}],
                links: []
            });
            for (let frame = 0; frame < 4; frame++) window.renderTestFrame();
            window.followGraph.update({
                sequence: 2, session: 'hover-test', root: 'account', kind: 'stars',
                starSeek: {fraction: 1, revision: 1}
            });
            for (let frame = 0; frame < 32; frame++) window.renderTestFrame();
            true;
            """)

        let baseline = try await waitForDraw(in: web, phase: "节点入场") { $0 > 0 }
        let point = CGPoint(x: baseline[0], y: web.isFlipped ? baseline[1] : web.bounds.height - baseline[1])
        let movement = try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: web.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0
        ))
        web.mouseMoved(with: movement)
        let expanded = try await waitForDraw(in: web, phase: "悬停放大") { abs($0 - baseline[2] * 1.15) < 0.01 }
        #expect(expanded[2] > baseline[2])
        #expect(events.selectionCount == 0)

        web.mouseExited(with: movement)
        _ = try await waitForDraw(in: web, phase: "移出恢复") { abs($0 - baseline[2]) < 0.01 }
        #expect(events.selectionCount == 0)
    }

    private func waitForDraw(in web: WKWebView, phase: String, matching: (Double) -> Bool) async throws -> [Double] {
        var sample: [Double]?
        for _ in 0..<150 {
            sample = try await web.evaluateJavaScript("window.renderTestFrame(); window.testRepoSample()") as? [Double]
            if let sample, sample.count == 3, matching(sample[2]) { return sample }
            try await Task.sleep(for: .milliseconds(20))
        }
        let trace = try await web.evaluateJavaScript("JSON.stringify({draw: window.repoDraw, pointer: window.testPointer})")
        try #require(
            sample.map { $0.count == 3 && matching($0[2]) } == true,
            "\(phase)的画布采样为 \(String(describing: trace))"
        )
        return try #require(sample)
    }

    private final class CanvasEvents: NSObject, WKScriptMessageHandler {
        var ready = false
        var selectionCount = 0

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let type = (message.body as? [String: Any])?["type"] as? String
            if type == "ready" { ready = true }
            if type == "select" { selectionCount += 1 }
        }
    }
}

@Suite("FollowGraph graph semantics")
struct FollowGraphEngineTests {
    @Test("加载数量只统计当前投影的对应方向，关系总数优先于资料卡", arguments: FollowGraphRelation.allCases)
    func relationLoadCounts(relation: FollowGraphRelation) {
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...27)))
        let initial = graph.presentation()
        let counts = initial.relationLoadCounts(for: "2", fallbackTotal: 99)
        #expect(counts.loaded == relation.defaultSampleCount)
        #expect(counts.total == 25)
        #expect(graph.relationLoadCounts(for: "2").loaded == 25)
        let expanded = graph.presentation(expanded: ["2": 1])
        #expect(expanded.relationLoadCounts(for: "2").loaded == 1)
        #expect(expanded.relationLoadCounts(for: "2").total == 25)
        #expect(expanded.progress["2"]?.complete == false)
    }

    @Test("未知总数用资料卡回退，真实零值不能被旧资料覆盖")
    func relationLoadCountFallback() {
        var graph = FollowGraphSnapshot(root: node(1))
        #expect(graph.relationLoadCounts(for: "1").total == nil)
        #expect(graph.relationLoadCounts(for: "1", fallbackTotal: 76).total == 76)
        #expect(graph.relationLoadCounts(for: "1", fallbackTotal: 0).total == 0)
        graph.merge(page(1, []))
        #expect(graph.relationLoadCounts(for: "1", fallbackTotal: 76).total == 0)
        #expect(graph.relationLoadCounts(for: "1").loaded == 0)
    }

    @Test("加载人数等于总人数也不能代替分页完整状态")
    func relationLoadCountDoesNotComplete() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2], next: "more"))
        let counts = graph.relationLoadCounts(for: "1")
        #expect(counts.loaded == counts.total)
        #expect(graph.progress["1"]?.complete == false)
    }

    @Test("Followers 沿入边默认展示三层，第四层只按需展开")
    func followersProjection() {
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, [2, 10]))
        graph.merge(page(2, [3, 4]))
        graph.merge(page(10, [4]))
        graph.merge(page(4, [2, 5]))
        #expect(graph.path(to: "4") == ["4", "2", "1"])
        #expect(graph.edges.contains(.init(source: "2", target: "1")))
        #expect(!graph.edges.contains(.init(source: "1", target: "2")))
        #expect(Set(graph.presentation().nodes.keys) == ["1", "2", "3", "4", "10"])
        #expect(graph.presentation().nodes["5"] == nil)
        #expect(graph.presentation().progress["2"]?.complete == true)
        #expect(graph.presentation(expanded: ["4": 50]).path(to: "5") == ["5", "4", "2", "1"])
        #expect(graph.presentation(expanded: ["2": 50]).path(to: "3") == ["3", "2", "1"])
        #expect(graph.presentation(selectedID: "4").path(to: "4") == ["4", "2", "1"])
    }

    @Test("55 位关注者均分第三层预算，缓存和网络共享上限且不改变真实方向")
    func followersDefaultBudget() {
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, Array(2...56)))
        for owner in 2...56 { graph.merge(page(owner, Array((owner * 100)...(owner * 100 + 29)))) }
        let budgets = graph.defaultExpansionBudgets
        #expect(budgets.count == 55)
        #expect(budgets.values.reduce(0, +) == 1_000)
        #expect(budgets.values.allSatisfy { (18...19).contains($0) })
        let displayed = graph.presentation()
        #expect(displayed.nodes.count == 1_056)
        #expect(displayed.edges.allSatisfy { $0.target == "1" || budgets[$0.target] != nil })
        #expect(!graph.needsDefaultExpansion)
        #expect(graph.presentation().nodes == displayed.nodes)
    }

    @Test("超多关注者的默认第三层预算仍不超过一千，未完成样本可补齐")
    func followersSparseBudget() {
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, Array(2...1_101)))
        #expect(graph.defaultExpansionBudgets.values.reduce(0, +) == 1_000)
        #expect(graph.defaultExpansionBudgets.values.allSatisfy { (0...1).contains($0) })
        #expect(graph.needsDefaultExpansion)
        graph.merge(page(2, [2_000], next: "next"))
        #expect(graph.defaultExpansionBudgets["2"] == 1)
        #expect(graph.presentation().nodes["2000"] != nil)
    }

    @Test("Followers 回关和取消回关保留粉丝边及本人入边计数")
    func followersFollowAction() {
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, [2]))
        graph.merge(page(2, [3]))
        graph.setFollowing(true, node: node(2))
        #expect(graph.edges.contains(.init(source: "1", target: "2")))
        #expect(graph.progress["1"]?.totalCount == 1)
        #expect(graph.progress["2"]?.totalCount == 2)
        graph.setFollowing(false, node: node(2))
        #expect(graph.path(to: "3") == ["3", "2", "1"])
        #expect(graph.edges.contains(.init(source: "2", target: "1")))
        #expect(graph.progress["1"]?.totalCount == 1)
        #expect(graph.progress["2"]?.totalCount == 1)
        graph.setFollowing(true, node: node(99))
        #expect(graph.nodes["99"] == nil)
    }

    @Test("Followers 完整刷新替换入边，不误删本人已确认的出边")
    func followersRefresh() {
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, [2, 3]))
        graph.merge(page(3, [2]))
        graph.setFollowing(true, node: node(2))
        graph.merge(page(1, [3]), replacing: ["3"])
        graph.pruneUnreachable()
        #expect(!graph.edges.contains(.init(source: "2", target: "1")))
        #expect(graph.edges.contains(.init(source: "1", target: "2")))
        #expect(graph.path(to: "2") == ["2", "3", "1"])
    }

    @Test("缺少方向字段的旧 JSON 只能解码为 following")
    func legacySnapshot() throws {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(graph)) as! [String: Any]
        json.removeValue(forKey: "relation")
        let restored = try JSONDecoder().decode(FollowGraphSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(restored.relation == .following)
        #expect(restored.path(to: "2") == ["1", "2"])
    }

    @Test("关注缩短路径，取消后保留间接可达用户并清理失联分量")
    func confirmedFollowChanges() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, [4, 5]))
        graph.merge(page(3, [4]))
        graph.setFollowing(true, node: node(4))
        graph.setFollowing(true, node: node(4))
        #expect(graph.path(to: "4") == ["1", "4"])
        #expect(graph.progress["1"]?.totalCount == 3)
        graph.setFollowing(false, node: node(4))
        #expect(graph.path(to: "4") == ["1", "2", "4"])
        graph.setFollowing(false, node: node(2))
        #expect(graph.nodes["2"] == nil)
        #expect(graph.nodes["5"] == nil)
        #expect(graph.path(to: "4") == ["1", "3", "4"])
        #expect(graph.progress["1"]?.totalCount == 1)
        let before = graph
        graph.setFollowing(true, node: node(1))
        #expect(graph == before)
    }

    @Test("取消直接关注后，选中用户仍沿已知间接路径展示，不受二层样本截断")
    func selectionSurvivesUnfollow() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 100]))
        graph.merge(page(2, Array(3...100)))
        graph.setFollowing(false, node: node(100))
        #expect(graph.presentation().nodes["100"] == nil)
        let displayed = graph.presentation(selectedID: "100")
        #expect(displayed.path(to: "100") == ["1", "2", "100"])
        #expect(!displayed.edges.contains(.init(source: "1", target: "100")))
    }

    @Test("高出度缓存默认恢复两层样本，显式展开复用缓存且不修改原快照")
    func boundedPresentation() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, Array(4...6_003)))
        graph.merge(page(3, [2, 6_004]))
        let displayed = graph.presentation()
        #expect(displayed.nodes.count == 24)
        #expect(displayed.edges.contains(.init(source: "3", target: "2")))
        #expect(displayed.progress["2"]?.complete == false)
        #expect(graph.nodes.count == 6_004)
        #expect(graph.progress["2"]?.complete == true)
        let expanded = graph.presentation(expanded: ["2": 70])
        #expect(expanded.nodes.count == 74)
        #expect(Set(displayed.nodes.keys).isSubset(of: Set(expanded.nodes.keys)))
        #expect(expanded.edges.allSatisfy { expanded.nodes[$0.source] != nil && expanded.nodes[$0.target] != nil })
        #expect(graph.presentation() == displayed)
    }

    @Test("大图的手动名额用于所选分支，不被其他默认分支抢占")
    func manualExpansionReservesCapacity() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, Array(2...301)))
        for owner in 2...301 {
            graph.merge(page(owner, Array((owner * 100)...(owner * 100 + 19))))
        }
        let before = graph.presentation()
        #expect(before.nodes.count == 5_000)
        #expect(before.relationCount(for: "301") == 0)
        let after = graph.presentation(expanded: ["301": 70])
        #expect(after.relationCount(for: "301") == 20)
        #expect(Set(before.nodes.keys).isSubset(of: Set(after.nodes.keys)))
        #expect(after.nodes.count == 5_020)
        // 第三层节点的展开也使用新增容量，不被排在它前面的默认分支占满。
        let source = 20_000
        graph.merge(page(200, [source]))
        graph.merge(page(source, Array(40_000...40_049)))
        let nested = graph.presentation(expanded: ["20000": 50], selectedID: "20000")
        #expect(nested.relationCount(for: "20000") == 50)
        #expect(nested.path(to: "40000") == ["1", "200", "20000", "40000"])
    }

    @Test("手动展开可超过一万节点，默认采样仍停在五千软停")
    func expandedBeyondLegacyCap() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...20_003)))
        let automatic = graph.presentation()
        #expect(automatic.nodes.count == 22)
        #expect(automatic.relationCount(for: "2") == 20)
        let expanded = graph.presentation(expanded: ["2": 20_001])
        #expect(expanded.nodes.count == 20_003)
        #expect(expanded.relationCount(for: "2") == 20_001)
    }

    @Test("二维视口保留平移缩放，拒绝三维相机、非有限值与越界缩放")
    func viewportValidation() throws {
        let viewport = try #require(FollowGraphViewport(values: [120, -80, 1.5]))
        #expect(viewport.values == [120, -80, 1.5])
        for values: [Double] in [
            [], [0, 0, 200, 0, 0, 0], [0, 0, 0], [0, 0, -1],
            [0, 0, 8.01], [0, 0, 0.049], [.nan, 0, 1], [0, .infinity, 1],
            [0, 0, .infinity], [1_000_000, 0, 1]
        ] {
            #expect(FollowGraphViewport(values: values) == nil)
        }
        #expect(FollowGraphViewport(values: [0, 0, 0.05]) != nil)
        #expect(FollowGraphViewport(values: [0, 0, 8]) != nil)
    }

    @Test("重复分页、反向边与环路保持有向身份")
    func deduplicationAndCycles() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [1, 2, 3]))
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, [1, 3]))
        graph.merge(page(3, [2]))
        #expect(graph.nodes.count == 3)
        #expect(graph.edges.count == 5)
        #expect(!graph.edges.contains(.init(source: "1", target: "1")))
        #expect(graph.path(to: "2") == ["1", "2"])
        #expect(graph.path(to: "404").isEmpty)
    }

    @Test("等长路径按数值 ID 稳定选择，新增关系可缩短层级")
    func stableShortestPath() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [10, 2]))
        graph.merge(page(10, [4]))
        graph.merge(page(2, [4]))
        #expect(graph.path(to: "4") == ["1", "2", "4"])
        graph.merge(page(1, [4]))
        #expect(graph.path(to: "4") == ["1", "4"])
        #expect(graph.path(to: "1") == ["1"])
    }

    @Test("末页替换后移除不可达节点，保留仍可达的交叉关系")
    func refreshPruning() {
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, [4]))
        graph.merge(page(3, [4]))
        graph.merge(page(1, [3]), replacing: ["3"])
        graph.pruneUnreachable()
        #expect(graph.nodes["2"] == nil)
        #expect(graph.nodes["4"] != nil)
        #expect(graph.path(to: "4") == ["1", "3", "4"])
    }

    @Test("一万节点三万边的路径计算仍正确")
    func largeGraph() {
        var graph = FollowGraphSnapshot(root: node(1))
        for id in 2...10_000 {
            graph.nodes[String(id)] = node(id)
            graph.edges.insert(.init(source: String(id / 2), target: String(id)))
            if id > 3 {
                graph.edges.insert(.init(source: String(id), target: String(id - 1)))
                graph.edges.insert(.init(source: String(id - 2), target: String(id)))
            }
        }
        #expect(graph.nodes.count == 10_000)
        #expect(graph.edges.count < 30_000)
        let path = graph.path(to: "10000")
        #expect(path.first == "1")
        #expect(path.last == "10000")
        #expect(path.count < 16)
    }
}

/// 有序脚本可模拟成功首批后失败，验证不能把部分刷新当成完整结果。
private actor ScriptedFollowGraphProvider: FollowGraphProviding {
    var pages: [FollowGraphPage]
    var calls = 0
    var requestedCounts: [Int] = []
    init(_ pages: [FollowGraphPage]) { self.pages = pages }
    func page(login: String, cursor: String?, count: Int) async throws -> FollowGraphPage {
        calls += 1
        requestedCounts.append(count)
        guard !pages.isEmpty else { throw URLError(.notConnectedToInternet) }
        return pages.removeFirst()
    }
}

/// 第一次请求返回正常分页，后续请求模拟 GitHub 真实 429 限流响应。
private actor RateLimitedFollowGraphProvider: FollowGraphProviding {
    private let first: FollowGraphPage
    private(set) var calls = 0
    init(first: FollowGraphPage) { self.first = first }
    func page(login: String, cursor: String?, count: Int) async throws -> FollowGraphPage {
        calls += 1
        if calls == 1 { return first }
        throw NetworkError.rateLimited(retryAfter: 3_600)
    }
}

/// 故意忽略 Task 取消的网络替身，验证返回点的 generation 校验才是最终写入屏障。
private actor SuspendedFollowGraphProvider: FollowGraphProviding {
    private var response: CheckedContinuation<FollowGraphPage, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var requested = false
    func page(login: String, cursor: String?, count: Int) async throws -> FollowGraphPage {
        await withCheckedContinuation { continuation in
            response = continuation
            requested = true
            waiter?.resume()
            waiter = nil
        }
    }
    func waitForRequest() async {
        if requested { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release(_ page: FollowGraphPage) {
        requested = false
        response?.resume(returning: page)
        response = nil
    }
}

@Suite("FollowGraph store and cache")
struct FollowGraphStoreTests {
    @Test("展示预算独立存储，按账户与方向隔离且恢复出厂清理", arguments: FollowGraphRelation.allCases)
    func savedRangeIsolation(relation: FollowGraphRelation) async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let range = FollowGraphSavedRange(expandedSources: ["2": 70])
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        try await cache.save(graph)
        try await cache.saveRange(range, account: "1", relation: relation)
        #expect(await cache.loadRange(account: "1", relation: relation) == range)
        let opposite: FollowGraphRelation = relation == .following ? .followers : .following
        #expect(await cache.loadRange(account: "1", relation: opposite) == nil)
        #expect(await cache.loadRange(account: "3", relation: relation) == nil)
        #expect(await cache.loadRange(account: "../1", relation: relation) == nil)
        // 单源预算不再有旧的一万上限，仍要拒绝明显异常的巨大数值。
        #expect(FollowGraphSavedRange(expandedSources: ["2": 10_001]).isValid)
        #expect(!FollowGraphSavedRange(expandedSources: ["2": 1_000_001]).isValid)
        #expect(!FollowGraphSavedRange(expandedSources: ["2": -1]).isValid)
        #expect(!FollowGraphSavedRange(expandedSources: ["../2": 70]).isValid)
        #expect(!FollowGraphSavedRange(formatVersion: 2, expandedSources: [:]).isValid)
        let url = root.appendingPathComponent("1/\(relation.rawValue)-range.json")
        try Data("broken".utf8).write(to: url)
        #expect(await cache.loadRange(account: "1", relation: relation) == nil)
        try await cache.remove(account: "1")
        try await cache.saveRange(range, account: "1", relation: relation)
        #expect(await cache.loadRange(account: "1", relation: relation) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("1").path))
    }

    @Test("已完成分页不再从空 cursor 重读第一页，显式刷新仍请求远端")
    func completedPaginationDoesNotRequest() async throws {
        let (folder, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: folder) }
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        let provider = ScriptedFollowGraphProvider([page(1, [3])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(graph, session: session)
        #expect(try await store.load(userID: "1", session: session) == graph)
        #expect(await provider.calls == 0)
        let refreshed = try await store.load(userID: "1", session: session, refresh: true)
        #expect(await provider.calls == 1)
        #expect(refreshed.edges == [.init(source: "1", target: "3")])
    }

    @Test("真实限流进入冷却后，已完整缓存仍可离线读取")
    func completedCacheDuringQuotaCooldown() async throws {
        let (folder, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = RateLimitedFollowGraphProvider(first: page(1, [2]))
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1)), session: session)
        let completed = try await store.load(userID: "1", session: session)
        #expect(completed.progress["1"]?.complete == true)
        // 第二次刷新请求触发真实 429，进入冷却。
        do {
            _ = try await store.load(userID: "1", session: session, refresh: true)
            Issue.record("expected quota error")
        } catch let error as FollowGraphStoreError {
            guard case .quota = error else {
                Issue.record("expected quota case, got \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(await provider.calls == 2)
        // 已完成的缓存不经过网络，也不受冷却影响。
        let cached = try await store.load(userID: "1", session: session)
        #expect(cached.progress["1"]?.complete == true)
        #expect(await provider.calls == 2)
    }

    private func temporaryCache() throws -> (URL, FollowGraphDiskCache) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, FollowGraphDiskCache(root: root))
    }

    @Test("双方向缓存共存，关注确认同步出边，恢复出厂也删除仅 followers 的目录")
    func relationCacheIsolation() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        var following = FollowGraphSnapshot(root: node(1))
        following.merge(page(1, [9]))
        var followers = FollowGraphSnapshot(root: node(1), relation: .followers)
        followers.merge(page(1, [2]))
        try await cache.save(following)
        try await cache.save(followers)
        #expect(await cache.load(account: "1") == following)
        #expect(await cache.load(account: "1", relation: .followers) == followers)
        try await cache.setFollowing(true, node: node(2), accountID: "1")
        #expect(await cache.load(account: "1")?.path(to: "2") == ["1", "2"])
        #expect(await cache.load(account: "1", relation: .followers)?.path(to: "2") == ["2", "1"])
        try await cache.setFollowing(false, node: node(2), accountID: "1")
        #expect(await cache.load(account: "1", relation: .followers)?.edges.contains(.init(source: "2", target: "1")) == true)
        try FileManager.default.removeItem(at: root.appendingPathComponent("1/snapshot.json"))
        #expect(await cache.bytes(account: "1", relation: .followers) > 0)
        try await cache.remove(account: "1")
        #expect(await cache.load(account: "1", relation: .followers) == nil)
    }

    @Test("Followers 分页只创建入边，完整刷新清理已离开的关注者")
    func followersPagination() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [2], next: "next"), page(1, [3]), page(1, [3])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1), relation: .followers), session: session)
        _ = try await store.load(userID: "1", session: session)
        let value = try await store.load(userID: "1", session: session)
        #expect(value.edges == [.init(source: "2", target: "1"), .init(source: "3", target: "1")])
        _ = try await store.load(userID: "1", session: session, refresh: true)
        let refreshed = try await store.finishRefresh(session: session)
        #expect(refreshed?.nodes["2"] == nil)
        #expect(refreshed?.path(to: "3") == ["3", "1"])
    }

    @Test("切换方向后的旧分页响应不能污染新快照")
    func lateResponseAcrossRelation() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = SuspendedFollowGraphProvider()
        let store = FollowGraphStore(provider: provider, cache: cache)
        let first = UUID()
        await store.begin(.init(root: node(1)), session: first)
        let loading = Task { try await store.load(userID: "1", session: first) }
        await provider.waitForRequest()
        let second = UUID()
        await store.begin(.init(root: node(1), relation: .followers), session: second)
        await provider.release(page(1, [2]))
        await #expect(throws: FollowGraphStoreError.self) { try await loading.value }
        #expect(await store.read(session: second)?.edges.isEmpty == true)
        #expect(await store.read(session: second)?.relation == .followers)
    }

    @Test("已确认关注同步缓存，其他账户无法写入")
    func followingPersistence() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FollowGraphStore(provider: ScriptedFollowGraphProvider([]), cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        graph.merge(page(2, [3]))
        await store.begin(graph, session: UUID())
        let followed = try await store.setFollowing(true, node: node(3), accountID: "1")
        #expect(followed.path(to: "3") == ["1", "3"])
        #expect(await cache.load(account: "1") == followed)
        let unfollowed = try await store.setFollowing(false, node: node(3), accountID: "1")
        #expect(unfollowed.path(to: "3") == ["1", "2", "3"])
        #expect(await cache.load(account: "1") == unfollowed)
        await #expect(throws: FollowGraphStoreError.self) {
            _ = try await store.setFollowing(true, node: node(4), accountID: "99")
        }
        #expect(await store.read(accountID: "1") == unfollowed)
        #expect(await cache.load(account: "99") == nil)
    }

    @Test("重开画布时较旧缓存不能覆盖已确认的关注关系")
    func reopenDuringFollow() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FollowGraphStore(provider: ScriptedFollowGraphProvider([]), cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        graph.savedAt = .distantPast
        await store.begin(graph, session: UUID())
        let confirmed = try await store.setFollowing(true, node: node(3), accountID: "1")
        let current = await store.begin(graph, session: UUID())
        #expect(current == confirmed)
        #expect(current.path(to: "3") == ["1", "3"])
    }

    @Test("变更前已开始的刷新不能恢复取消的边或删除刚关注的边", arguments: [true, false])
    func followDuringRefresh(following: Bool) async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = SuspendedFollowGraphProvider()
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, following ? [2] : [2, 3]))
        graph.merge(page(2, [3]))
        let session = UUID()
        await store.begin(graph, session: session)
        let request = Task { try await store.load(userID: "1", session: session, refresh: true) }
        await provider.waitForRequest()
        _ = try await store.setFollowing(following, node: node(3), accountID: "1")
        await provider.release(page(1, following ? [2] : [2, 3]))
        let value = try await request.value
        #expect(value.edges.contains(.init(source: "1", target: "3")) == following)
        #expect(value.path(to: "3") == (following ? ["1", "3"] : ["1", "2", "3"]))
        #expect(await cache.load(account: "1") == value)
    }

    @Test("写操作之后新发起的刷新仍可反映 GitHub 的后续变化")
    func laterRefreshIsAuthoritative() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FollowGraphStore(provider: ScriptedFollowGraphProvider([page(1, [2])]), cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        graph.merge(page(2, [3]))
        let session = UUID()
        await store.begin(graph, session: session)
        _ = try await store.setFollowing(true, node: node(3), accountID: "1")
        let value = try await store.load(userID: "1", session: session, refresh: true)
        #expect(!value.edges.contains(.init(source: "1", target: "3")))
        #expect(value.path(to: "3") == ["1", "2", "3"])
    }

    @Test("跨页刷新完成时不恢复前一页已取消的关系，且保留中途新增关注")
    func followDuringMultipageRefresh() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = SuspendedFollowGraphProvider()
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 4]))
        graph.merge(page(4, [2, 3]))
        let session = UUID()
        await store.begin(graph, session: session)
        let request = Task { try await store.load(userID: "1", session: session, refresh: true) }
        await provider.waitForRequest()
        await provider.release(page(1, [2], next: "cursor"))
        await provider.waitForRequest()
        _ = try await store.setFollowing(false, node: node(2), accountID: "1")
        _ = try await store.setFollowing(true, node: node(3), accountID: "1")
        await provider.release(page(1, [4]))
        let value = try await request.value
        #expect(!value.edges.contains(.init(source: "1", target: "2")))
        #expect(value.path(to: "2") == ["1", "4", "2"])
        #expect(value.path(to: "3") == ["1", "3"])
        #expect(await cache.load(account: "1") == value)
    }

    @Test("原子快照可恢复，其他账号与不安全路径无法读取")
    func accountIsolation() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        try await cache.save(graph)
        #expect(await cache.load(account: "1") == graph)
        #expect(await cache.load(account: "2") == nil)
        #expect(await cache.load(account: "../1") == nil)
        #expect(await cache.load(account: "01") == nil)
        #expect(await cache.bytes(account: "1") > 0)
        try await cache.remove(account: "1")
        #expect(await cache.load(account: "1") == nil)
    }

    @Test("损坏和未知格式快照安全降级")
    func invalidCache() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        var graph = FollowGraphSnapshot(root: node(1))
        graph.formatVersion = 99
        try await cache.save(graph)
        #expect(await cache.load(account: "1") == nil)
        let url = root.appendingPathComponent("1/snapshot.json")
        try Data("broken".utf8).write(to: url)
        #expect(await cache.load(account: "1") == nil)
    }

    @Test("关注与粉丝快照首读自动压缩旧 JSON", arguments: [FollowGraphRelation.following, .followers])
    func upgradesLegacyGraph(relation: FollowGraphRelation) async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let graph = FollowGraphSnapshot(root: node(1), relation: relation)
        let name = relation == .following ? "snapshot.json" : "followers-snapshot.json"
        let directory = root.appendingPathComponent("1", isDirectory: true)
        let file = directory.appendingPathComponent(name)
        let oldJSON = try JSONEncoder().encode(graph)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try oldJSON.write(to: file)

        #expect(await cache.load(account: "1", relation: relation) == graph)
        let migrated = try Data(contentsOf: file)
        #expect(CacheJSONCodec.isCompressed(migrated))
        #expect(try CacheJSONCodec.unpack(migrated) == oldJSON)
        #expect(await cache.load(account: "1", relation: relation) == graph)
    }

    @Test("单页追加保持 cursor，末页才标记完整")
    func pagination() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [2], next: "cursor"), page(1, [3])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1)), session: session)
        let first = try await store.load(userID: "1", session: session)
        #expect(first.progress["1"]?.cursor == "cursor")
        #expect(first.progress["1"]?.complete == false)
        let last = try await store.load(userID: "1", session: session)
        #expect(last.progress["1"]?.complete == true)
        #expect(last.edges.count == 2)
    }

    @Test("样本刷新只请求展示预算，不追着高出度用户翻至末页且保留缓存")
    func boundedRefresh() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([
            page(2, Array(4...23), next: "more"),
            page(2, Array(24...123), next: "still-more")
        ])
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(4...6_003)))
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(graph, session: session)
        let refreshed = try await store.load(userID: "2", session: session, count: 100,
                                             refresh: true, refreshLimit: 20)
        #expect(await provider.calls == 1)
        #expect(await provider.requestedCounts == [20])
        #expect(refreshed.nodes.count == graph.nodes.count)
        #expect(refreshed.edges == graph.edges)
        #expect(refreshed.progress["2"]?.complete == false)
    }

    @Test("刷新中途失败不删除旧边，也不标记完整")
    func partialRefresh() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [3], next: "next")])
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        let session = UUID()
        await store.begin(graph, session: session)
        await #expect(throws: (any Error).self) {
            _ = try await store.load(userID: "1", session: session, refresh: true)
        }
        let value = await store.read(session: session)
        #expect(value?.edges.contains(.init(source: "1", target: "2")) == true)
        #expect(value?.edges.contains(.init(source: "1", target: "3")) == true)
        #expect(value?.progress["1"]?.complete == false)
    }

    @Test("完整刷新替换出边并清理不可达节点")
    func fullRefresh() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [3], next: "next"), page(1, [4])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2]))
        let session = UUID()
        await store.begin(graph, session: session)
        _ = try await store.load(userID: "1", session: session, refresh: true)
        let value = try await store.finishRefresh(session: session)
        #expect(value?.nodes["2"] == nil)
        #expect(value?.edges == [.init(source: "1", target: "3"), .init(source: "1", target: "4")])
        #expect(value?.progress["1"]?.complete == true)
    }

    @Test("低 GraphQL 配额不再提前停止，整页照常合并保存")
    func lowQuotaDoesNotStop() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [2], next: "more", remaining: 0)])
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1)), session: session)
        let value = try await store.load(userID: "1", session: session)
        #expect(value.nodes["2"] != nil)
        #expect(await provider.calls == 1)
        #expect(await cache.load(account: "1")?.nodes["2"] != nil)
    }

    @Test("真实 429 才进入冷却并暴露恢复时间，冷却期不再发请求")
    func quotaAfterRealRateLimit() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = RateLimitedFollowGraphProvider(first: page(1, [2], next: "more"))
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1)), session: session)
        do {
            _ = try await store.load(userID: "1", session: session, refresh: true)
            Issue.record("expected quota error")
        } catch let error as FollowGraphStoreError {
            guard case .quota(let resetAt) = error else {
                Issue.record("expected quota case, got \(error)")
                return
            }
            #expect(ISO8601DateFormatter().date(from: resetAt) != nil)
            #expect(await store.quotaResetAt != nil)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(await provider.calls == 2)
        // 429 之前的第一页已经合并并落盘。
        #expect(await cache.load(account: "1")?.nodes["2"] != nil)
        do {
            _ = try await store.load(userID: "1", session: session)
            Issue.record("expected cooldown quota error")
        } catch let error as FollowGraphStoreError {
            guard case .quota = error else {
                Issue.record("expected cooldown quota case, got \(error)")
                return
            }
        } catch {
            Issue.record("unexpected cooldown error: \(error)")
        }
        #expect(await provider.calls == 2)
    }

    @Test("超过一万节点的分页照常合并并落盘，不再被人为上限拒绝")
    func noHardNodeLimit() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [10_001])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        for id in 2...10_000 { graph.nodes[String(id)] = node(id) }
        let session = UUID()
        await store.begin(graph, session: session)
        let value = try await store.load(userID: "1", session: session)
        #expect(value.nodes["10001"] != nil)
        #expect(value.edges.contains(.init(source: "1", target: "10001")))
        // 超过旧一万节点门槛的快照仍能保存并恢复。
        #expect(await cache.load(account: "1")?.nodes["10001"] != nil)
    }

    @Test("超过三百次分页请求不再被人为预算拒绝")
    func manyRequestsAllowed() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let pages = (1...301).map { index in
            page(1, [1_000 + index], next: index < 301 ? "cursor\(index)" : nil)
        }
        let provider = ScriptedFollowGraphProvider(pages)
        let store = FollowGraphStore(provider: provider, cache: cache)
        let session = UUID()
        await store.begin(.init(root: node(1)), session: session)
        let value = try await store.load(userID: "1", session: session, refresh: true)
        #expect(await provider.calls == 301)
        #expect(value.relationCount(for: "1") == 301)
    }

    @Test("切换会话后拒绝旧调用")
    func sessionIsolation() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [2])])
        let store = FollowGraphStore(provider: provider, cache: cache)
        let old = UUID()
        await store.begin(.init(root: node(1)), session: old)
        await store.begin(.init(root: node(3)), session: UUID())
        await #expect(throws: (any Error).self) { _ = try await store.load(userID: "1", session: old) }
        #expect(await provider.calls == 0)
        #expect(await store.read(session: old) == nil)
    }

    @Test("迟到网络响应不能跨账户写入，取消后也不能保存", arguments: [true, false])
    func lateResponse(changeAccount: Bool) async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = SuspendedFollowGraphProvider()
        let store = FollowGraphStore(provider: provider, cache: cache)
        let old = UUID()
        await store.begin(.init(root: node(1)), session: old)
        let request = Task { try await store.load(userID: "1", session: old) }
        await provider.waitForRequest()
        if changeAccount { await store.begin(.init(root: node(3)), session: UUID()) }
        else { request.cancel() }
        await provider.release(page(1, [2]))
        await #expect(throws: (any Error).self) { _ = try await request.value }
        #expect(await cache.load(account: "1") == nil)
        #expect(await cache.load(account: "3") == nil)
    }

    @Test("重复 cursor 不得导致分页循环")
    func repeatedCursor() async throws {
        let (root, cache) = try temporaryCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedFollowGraphProvider([page(1, [3], next: "same")])
        let store = FollowGraphStore(provider: provider, cache: cache)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2], next: "same"))
        let session = UUID()
        await store.begin(graph, session: session)
        await #expect(throws: (any Error).self) { _ = try await store.load(userID: "1", session: session) }
        #expect(await store.read(session: session)?.nodes["3"] == nil)
    }
}

@Suite("FollowGraph GraphQL mapping", .serialized)
struct FollowGraphAPITests {
    @MainActor
    @Test("两种图谱选中节点不展开，只有加载更多才读取缓存或网络",
          arguments: FollowGraphRelation.allCases, [false, true])
    func selectionRequiresExplicitLoad(relation: FollowGraphRelation, cached: Bool) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, [3]))
        // 第四层既可能尚未请求，也可能已有缓存；选中都不能扩大当前展示范围。
        if cached { graph.merge(page(3, [4])) }
        try await cache.save(graph)
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            #expect((json["variables"] as? [String: Any])?["login"] as? String == "user3")
            let body = """
            {"data":{"user":{"databaseId":3,"login":"user3",
            "\(relation.rawValue)":{"totalCount":1,"pageInfo":{"endCursor":null,"hasNextPage":false},
            "nodes":[{"databaseId":4,"login":"user4"}]}},
            "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                    headerFields: nil)!, Data(body.utf8))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil),
                   client: client, relation: relation)
        try await settle()
        #expect(URLProtocolStub.receivedRequests.isEmpty)
        #expect(model.displayedSnapshot?.nodes.count == 3)
        let revision = model.revision

        model.select("3")
        #expect(model.selectedID == "3")
        #expect(model.path == (relation == .following ? ["1", "2", "3"] : ["3", "2", "1"]))
        #expect(!model.isLoading)
        #expect(model.revision == revision)
        #expect(model.displayedSnapshot?.nodes["4"] == nil)
        model.select(nil)
        model.select("3")
        #expect(!model.isLoading)
        #expect(URLProtocolStub.receivedRequests.isEmpty)

        model.loadMore("3")
        try await settle()
        #expect(model.displayedSnapshot?.nodes["4"] != nil)
        #expect(model.snapshot?.progress["3"]?.complete == true)
        #expect(URLProtocolStub.receivedRequests.count == (cached ? 0 : 1))
    }

    @MainActor
    @Test("刷新结果区分用户与关系净变化，失败或停止不显示成功", arguments: FollowGraphRelation.allCases, ["users", "edges", "failure"])
    func refreshResultFeedback(relation: FollowGraphRelation, scenario: String) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, [4]))
        graph.merge(page(3, []))
        try await cache.save(graph)
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        // Cached indexes must match the graph contract before and after edge replacement,
        // in both exploration directions, even while per-frame counts keep changing.
        func checkPresentationIndexes() {
            guard let shown = model.displayedSnapshot else {
                Issue.record("Missing presentation")
                return
            }
            for id in shown.nodes.keys {
                model.select(id)
                #expect(model.path == shown.path(to: id))
                let count = shown.relationCount(for: id)
                for visible in 0...count {
                    model.reportRenderedCounts(nodes: shown.nodes.count, edges: shown.edges.count,
                                               revision: model.revision, renderer: model.rendererRevision,
                                               selectedID: id, selectionRevision: model.selectionRevision,
                                               selectedCount: visible)
                    #expect(model.renderedRelationCount(for: id) == visible)
                    #expect(model.isRevealingRelations(for: id) == (visible < count))
                }
            }
            model.select(nil)
            #expect(model.path.isEmpty)
        }
        checkPresentationIndexes()
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let login = (json["variables"] as! [String: Any])["login"] as! String
            let id = Int(login.dropFirst(4))!
            if scenario == "failure", id == 2 { throw URLError(.notConnectedToInternet) }
            let targets: [Int]
            if id == 1 { targets = scenario == "edges" ? [2, 3] : [2, 5] }
            else if id == 2 { targets = scenario == "edges" ? [3, 4] : [4] }
            else { targets = [] }
            let body: [String: Any] = ["data": [
                "user": ["databaseId": id, "login": login, relation.rawValue: [
                    "totalCount": targets.count,
                    "nodes": targets.map { ["databaseId": $0, "login": "user\($0)"] as [String: Any] },
                    "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]]],
                "rateLimit": ["remaining": 4_000, "resetAt": "2099-11-05T12:00:00Z"]
            ]]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: body))
        }
        model.refresh()
        try await settle()
        checkPresentationIndexes()
        if scenario == "failure" {
            #expect(model.toastMessage == "followGraph.toast.loadFailed" && model.toastIsError)
        } else {
            let userChange: Int64 = scenario == "users" ? 1 : 0
            let removedEdges: Int64 = scenario == "users" ? 1 : 0
            let expected = String(format: String.l10n("followGraph.toast.refreshed"),
                                  locale: LocaleStore.shared.selection.effectiveLocale,
                                  userChange, userChange, Int64(1), removedEdges)
            #expect(model.toastMessage == expected && !model.toastIsError)
            #expect(model.toastMessage?.contains("+1") == true)
            #expect(model.displayedSnapshot?.nodes.count == 4)
            if scenario == "users" {
                #expect(model.displayedSnapshot?.nodes["3"] == nil && model.displayedSnapshot?.nodes["5"] != nil)
            }
        }
        model.refresh()
        model.stop()
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.toastMessage == nil && model.statusKey == "followGraph.status.stopped")
    }

    @MainActor
    @Test("无变化刷新更新分页时间，保持图版本、已绘制人数和视角", arguments: FollowGraphRelation.allCases)
    func unchangedRefreshKeepsCanvas(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, []))
        graph.progress["1"]?.fetchedAt = .distantPast
        try await cache.save(graph)
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let login = (json["variables"] as! [String: Any])["login"] as! String
            let id = login == "user1" ? 1 : 2
            let users = id == 1 ? [["databaseId": 2, "login": "user2"] as [String: Any]] : []
            let body: [String: Any] = ["data": [
                "user": ["databaseId": id, "login": login,
                         relation.rawValue: ["totalCount": users.count, "nodes": users,
                                            "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]]],
                "rateLimit": ["remaining": 4_000, "resetAt": "2099-11-05T12:00:00Z"]
            ]]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: body))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        model.select("2")
        model.reportRenderedCounts(nodes: 2, edges: 1, revision: model.revision, renderer: model.rendererRevision,
                                   selectedID: "2", selectionRevision: model.selectionRevision, selectedCount: 0)
        model.viewport = FollowGraphViewport(values: [123, -45, 2])
        model.rendererPresented = true
        let revision = model.revision, renderer = model.rendererRevision, viewport = model.viewport
        model.refresh()
        try await settle()
        #expect(model.snapshot?.progress["1"]?.fetchedAt != .distantPast)
        #expect(model.revision == revision && model.rendererRevision == renderer)
        #expect(model.renderedCounts?.nodes == 2 && model.renderedCounts?.edges == 1)
        #expect(model.selectedID == "2" && model.viewport == viewport && model.rendererPresented)
        #expect(model.toastMessage == "followGraph.toast.refreshUnchanged")
        #expect(!model.toastIsError)
    }

    @MainActor
    @Test("部分图谱恢复不补采，确认初始化才补齐缺少的默认层级", arguments: FollowGraphRelation.allCases)
    func initializePartialRange(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        try await cache.save(graph)
        try await cache.saveRange(.init(expandedSources: [:]), account: "1", relation: relation)
        URLProtocolStub.requestHandler = { _ in
            Issue.record("恢复上次部分范围不能自动采集")
            throw URLError(.notConnectedToInternet)
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        #expect(model.displayedSnapshot?.nodes.count == 2)
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            #expect((json["variables"] as? [String: Any])?["login"] as? String == "user2")
            let body = """
            {"data":{"user":{"databaseId":2,"login":"user2",
            "\(relation.rawValue)":{"totalCount":1,"pageInfo":{"endCursor":null,"hasNextPage":false},
            "nodes":[{"databaseId":3,"login":"user3"}]}},
            "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let renderer = model.rendererRevision
        model.initialize()
        try await settle()
        #expect(model.displayedSnapshot?.nodes.count == 3)
        #expect(model.rendererRevision > renderer && !model.rendererPresented)
        #expect(model.snapshot?.needsDefaultExpansion == false)
        #expect(await cache.load(account: "1", relation: relation)?.nodes.count == 3)
    }

    @MainActor
    @Test("两方向重开与新模型恢复已展开范围，保持初始视角和新画布", arguments: FollowGraphRelation.allCases)
    func restoreLoadedRange(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...82)))
        try await cache.save(graph)
        URLProtocolStub.requestHandler = { _ in
            Issue.record("已有范围恢复不得触发关系网络请求")
            throw URLError(.notConnectedToInternet)
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let user = GitHubUserDTO(id: 1, login: "user1", name: nil, avatarUrl: nil)
        func settle(_ model: FollowGraphViewModel) async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(!model.isPreparing)
            #expect(model.errorText == nil)
        }
        let model = FollowGraphViewModel(cache: cache)
        model.open(user: user, client: client, relation: relation)
        try await settle(model)
        #expect(model.displayedSnapshot?.relationCount(for: "2") == 20)
        model.loadMore("2")
        let visible = try #require(model.displayedSnapshot)
        #expect(visible.relationCount(for: "2") == 70)
        model.selectedID = "2"
        model.search = "user"
        model.viewport = FollowGraphViewport(values: [100, 50, 4])
        model.rendererPresented = true
        let renderer = model.rendererRevision
        model.open(user: user, client: client, relation: relation)
        try await settle(model)
        #expect(model.displayedSnapshot?.nodes == visible.nodes)
        #expect(model.displayedSnapshot?.edges == visible.edges)
        #expect(model.selectedID == nil && model.search.isEmpty && model.viewport == nil)
        #expect(model.rendererRevision > renderer && !model.rendererPresented)
        let restarted = FollowGraphViewModel(cache: FollowGraphDiskCache(root: folder))
        restarted.open(user: user, client: client, relation: relation)
        try await settle(restarted)
        #expect(restarted.displayedSnapshot?.nodes == visible.nodes)
        #expect(restarted.snapshot?.nodes.count == 82)
        // 初始化必须写在之前排队的展开记录之后，立即重开不能再次恢复 70 人。
        let oldRenderer = restarted.rendererRevision
        restarted.rendererPresented = true
        restarted.initialize()
        #expect(restarted.displayedSnapshot?.relationCount(for: "2") == 20)
        #expect(restarted.snapshot?.nodes.count == 82)
        #expect(restarted.rendererRevision > oldRenderer && !restarted.rendererPresented)
        #expect(restarted.selectedID == nil && restarted.viewport == nil)
        restarted.open(user: user, client: client, relation: relation)
        try await settle(restarted)
        #expect(restarted.displayedSnapshot?.relationCount(for: "2") == 20)
        #expect(await cache.loadRange(account: "1", relation: relation)?.expandedSources.isEmpty == true)
    }

    @MainActor
    @Test("旧首层缓存自动补齐55个分支的一千条样本，重开不再次请求或递归")
    func followersUpgradesFirstLevelCache() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: .followers)
        graph.merge(page(1, Array(2...56)))
        try await cache.save(graph)
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = json["variables"] as! [String: Any]
            let login = variables["login"] as! String
            let owner = Int(login.dropFirst(4))!
            let count = variables["first"] as! Int
            #expect((2...56).contains(owner))
            #expect((18...19).contains(count))
            let users = (0..<count).map { offset in
                ["databaseId": owner * 100 + offset, "login": "user\(owner * 100 + offset)"] as [String: Any]
            }
            let body: [String: Any] = ["data": [
                "user": ["databaseId": owner, "login": login,
                         "followers": ["totalCount": 100, "pageInfo": ["endCursor": "next", "hasNextPage": true],
                                       "nodes": users]],
                "rateLimit": ["remaining": 4_000, "resetAt": "2099-11-05T12:00:00Z"]
            ]]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: body))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        let user = GitHubUserDTO(id: 1, login: "user1", name: nil, avatarUrl: nil)
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: user, client: client, relation: .followers)
        try await settle()
        #expect(model.snapshot?.progress.count == 56)
        #expect(model.displayedSnapshot?.nodes.count == 1_056)
        #expect(model.snapshot?.needsDefaultExpansion == false)
        URLProtocolStub.requestHandler = { _ in
            Issue.record("默认样本已满足预算时重开不能重复请求")
            throw URLError(.notConnectedToInternet)
        }
        model.open(user: user, client: client, relation: .followers)
        try await settle()
        #expect(model.displayedSnapshot?.nodes.count == 1_056)
    }

    @MainActor
    @Test("缓存先展开，是否继续分页以接口末页标记为准", arguments: FollowGraphRelation.allCases, [false, true])
    func loadMoreAvailability(relation: FollowGraphRelation, complete: Bool) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2, 3]))
        graph.merge(page(2, Array(3...52), next: complete ? nil : "more"))
        graph.merge(page(3, []))
        try await cache.save(graph)
        URLProtocolStub.requestHandler = { _ in
            Issue.record("已有足够缓存或人数已满时不应发送分页请求")
            throw URLError(.notConnectedToInternet)
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        let deadline = Date().addingTimeInterval(5)
        while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isLoading)
        #expect(model.canLoadMore("2"))
        #expect(!model.canLoadMore("3", fallbackTotal: 100))
        model.select("2")
        #expect(model.isRevealingRelations(for: "2"))
        model.loadMore("2")
        #expect(!model.isLoading)
        #expect(model.displayedSnapshot?.relationCount(for: "2") == 50)
        #expect(model.toastMessage == nil)
        #expect(model.canLoadMore("2") == !complete)
        #expect(model.showsLoadMore("2"))
        #expect(model.snapshot?.progress["2"]?.complete == complete)
        if complete {
            model.loadMore("2")
            #expect(model.toastMessage == "followGraph.toast.complete")
        }
        model.reportRenderedCounts(nodes: 52, edges: 52, revision: model.revision, renderer: model.rendererRevision,
                                   selectedID: "2", selectionRevision: model.selectionRevision, selectedCount: 50)
        #expect(!model.isRevealingRelations(for: "2"))
        #expect(model.renderedRelationCount(for: "2") == 50)
        #expect(model.showsLoadMore("2") == !complete)
        model.select("4")
        #expect(!model.canLoadMore("4", fallbackTotal: 0))
        #expect(model.canLoadMore("4"))
        model.resetCanvas()
        #expect(model.toastMessage == nil)
    }

    @MainActor
    @Test("87 人末页在只绘制 78 人时保留按钮，人数补齐后隐藏", arguments: FollowGraphRelation.allCases)
    func completedPageStillRevealing(relation: FollowGraphRelation) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...89)))
        try await cache.save(graph)
        try await cache.saveRange(.init(expandedSources: ["2": 100]), account: "1", relation: relation)
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        let deadline = Date().addingTimeInterval(5)
        while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isLoading)
        model.select("2")
        model.reportRenderedCounts(nodes: 80, edges: 79, revision: model.revision, renderer: model.rendererRevision,
                                   selectedID: "2", selectionRevision: model.selectionRevision, selectedCount: 78)
        #expect(model.renderedRelationCount(for: "2") == 78)
        #expect(!model.canLoadMore("2"))
        #expect(model.showsLoadMore("2"))
        #expect(model.isRevealingRelations(for: "2"))
        #expect(!model.needsRelationReload("2"))
        model.reportRenderedCounts(nodes: 89, edges: 88, revision: model.revision, renderer: model.rendererRevision,
                                   selectedID: "2", selectionRevision: model.selectionRevision, selectedCount: 87)
        #expect(model.renderedRelationCount(for: "2") == 87)
        #expect(!model.showsLoadMore("2"))
        #expect(!model.isRevealingRelations(for: "2"))
    }

    @MainActor
    @Test("末页缓存 78 / 87 可从头刷新，仍不足或失败时保留重试", arguments: FollowGraphRelation.allCases, [0, 78, 87])
    func incompleteLastPageReload(relation: FollowGraphRelation, returned: Int) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...80)))
        graph.progress["2"]?.totalCount = 87
        graph.progress["2"]?.cursor = "old-final"
        try await cache.save(graph)
        try await cache.saveRange(.init(expandedSources: ["2": 100]), account: "1", relation: relation)
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        model.select("2")
        model.reportRenderedCounts(nodes: 80, edges: 79, revision: model.revision, renderer: model.rendererRevision,
                                   selectedID: "2", selectionRevision: model.selectionRevision, selectedCount: 78)
        #expect(!model.showsLoadMore("2"))
        #expect(model.needsRelationReload("2"))
        #expect(model.snapshot?.progress["2"]?.totalCount == 87)
        // 末页不能再用旧游标续读；失败也必须保留原来的 78 条真实关系。
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = json["variables"] as! [String: Any]
            #expect(variables["login"] as? String == "user2")
            #expect(variables["after"] == nil)
            if returned == 0 { throw URLError(.notConnectedToInternet) }
            let users = (3...(returned + 2)).map { ["databaseId": $0, "login": "user\($0)"] as [String: Any] }
            let body: [String: Any] = ["data": [
                "user": ["databaseId": 2, "login": "user2",
                         relation.rawValue: ["totalCount": 87, "nodes": users,
                                             "pageInfo": ["hasNextPage": false, "endCursor": NSNull()]]],
                "rateLimit": ["remaining": 4_000, "resetAt": "2099-11-05T12:00:00Z"]
            ]]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    try JSONSerialization.data(withJSONObject: body))
        }
        model.reloadRelations("2")
        try await settle()
        #expect(model.snapshot?.relationCount(for: "2") == (returned == 87 ? 87 : 78))
        #expect(model.needsRelationReload("2") == (returned != 87))
        if returned == 78 {
            #expect(model.toastMessage == "followGraph.status.countMismatch")
            #expect(model.toastIsError)
        } else if returned == 0 {
            #expect(model.toastMessage == "followGraph.toast.loadFailed")
        } else {
            #expect(model.toastMessage != "followGraph.status.countMismatch")
            #expect(model.showsLoadMore("2"))
        }
    }

    @MainActor
    @Test("分页只补充关系、重复用户、完成和失败都有明确 Toast")
    func loadMoreFeedback() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1))
        graph.merge(page(1, [2, 3, 4]))
        graph.merge(page(2, [3], next: "first"))
        graph.progress["2"]?.totalCount = 10
        try await cache.save(graph)
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client)
        try await settle()
        model.select("2")
        for (cursor, hasNext, expected) in [
            ("second", true, "followGraph.toast.relationshipsAdded"),
            ("third", true, "followGraph.toast.alreadyVisible"),
            ("last", false, "followGraph.status.countMismatch")
        ] {
            URLProtocolStub.requestHandler = { request in
                let body = """
                {"data":{"user":{"databaseId":2,"login":"user2","name":null,"avatarUrl":null,
                "following":{"totalCount":10,"pageInfo":{"endCursor":"\(cursor)","hasNextPage":\(hasNext)},
                "nodes":[{"databaseId":4,"login":"user4","name":null,"avatarUrl":null}]}},
                "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            model.loadMore("2")
            try await settle()
            #expect(model.toastMessage == expected)
            #expect(model.toastIsError == !hasNext)
            #expect(model.displayedSnapshot?.nodes.count == 4)
        }
        URLProtocolStub.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        model.select("3")
        model.loadMore("3")
        try await settle()
        #expect(model.toastMessage == "followGraph.toast.loadFailed")
        #expect(model.toastIsError)
        #expect(model.canLoadMore("3"))
        URLProtocolStub.requestHandler = { request in
            let headers = [
                "X-RateLimit-Limit": "5000",
                "X-RateLimit-Remaining": "0",
                "X-RateLimit-Reset": String(Int(Date().addingTimeInterval(3_600).timeIntervalSince1970))
            ]
            let body = Data("{\"message\":\"API rate limit exceeded\"}".utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: headers)!, body)
        }
        model.loadMore("3")
        try await settle()
        #expect(model.statusKey == "followGraph.status.quota")
        #expect(model.toastIsError)
        // 提示必须带本地化恢复时间，而不是原始 ISO 字符串或状态 key。
        let year = String(Calendar.current.component(.year, from: Date()))
        #expect(model.toastMessage?.contains(year) == true)
        #expect(model.toastMessage?.contains("T12:00:00Z") != true)
        // 真实 429 不会合并任何关系。
        #expect(model.snapshot?.edges.contains(.init(source: "3", target: "4")) == false)
        model.stop()
        #expect(model.toastMessage == nil)
    }

    @MainActor
    @Test("画布实际人数逐步增加，拒绝旧批次、旧画布和切回同一用户的旧选择", arguments: FollowGraphRelation.allCases)
    func renderedSelectionCounts(relation: FollowGraphRelation) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var graph = FollowGraphSnapshot(root: node(1), relation: relation)
        graph.merge(page(1, [2]))
        graph.merge(page(2, Array(3...52)))
        try await cache.save(graph)
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        let deadline = Date().addingTimeInterval(5)
        while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isLoading)
        model.select("2")
        let selection = model.selectionRevision, revision = model.revision, renderer = model.rendererRevision
        #expect(model.renderedRelationCount(for: "2") == 0)
        func report(_ count: Int, version: Int? = nil, frame: Int? = nil, graph: Int? = nil) {
            model.reportRenderedCounts(nodes: 10, edges: 9, revision: graph ?? revision,
                                       renderer: frame ?? renderer, selectedID: "2",
                                       selectionRevision: version ?? selection, selectedCount: count)
        }
        report(2)
        #expect(model.renderedRelationCount(for: "2") == 2)
        report(4)
        #expect(model.renderedRelationCount(for: "2") == 4)
        report(8, graph: revision - 1)
        report(8, frame: renderer - 1)
        report(-1)
        report(99)
        #expect(model.renderedRelationCount(for: "2") == 4)
        model.select("1")
        model.select("2")
        report(9)
        #expect(model.renderedRelationCount(for: "2") == 0)
        report(3, version: model.selectionRevision)
        #expect(model.renderedRelationCount(for: "2") == 3)
        #expect(model.revision == revision)
        model.resetCanvas()
        model.select("2")
        report(9, version: model.selectionRevision, graph: model.revision)
        #expect(model.renderedRelationCount(for: "2") == 0)
    }

    @MainActor
    @Test("刷新会完成中断的本人首层，而不是仅重复已有样本", arguments: FollowGraphRelation.allCases)
    func refreshCompletesPartialRoot(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = FollowGraphDiskCache(root: folder)
        var cached = FollowGraphSnapshot(root: node(1), relation: relation)
        cached.merge(page(1, [2], next: "old"))
        try await cache.save(cached)
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = json["variables"] as! [String: Any]
            let owner = variables["login"] as! String
            if owner != "user1" {
                let id = Int(owner.dropFirst(4))!
                let body = """
                {"data":{"user":{"databaseId":\(id),"login":"\(owner)","name":null,"avatarUrl":null,
                "\(relation.rawValue)":{"totalCount":0,"pageInfo":{"endCursor":null,"hasNextPage":false},"nodes":[]}},
                "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
                """
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            let lastPage = variables["after"] as? String == "next"
            let id = lastPage ? 3 : 2
            let body = """
            {"data":{"user":{"databaseId":1,"login":"user1","name":null,"avatarUrl":null,
            "\(relation.rawValue)":{"totalCount":2,
            "pageInfo":{"endCursor":\(lastPage ? "null" : "\"next\""),"hasNextPage":\(lastPage ? "false" : "true")},
            "nodes":[{"databaseId":\(id),"login":"user\(id)","name":null,"avatarUrl":null}]}},
            "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        #expect(model.snapshot?.progress["1"]?.complete == (relation == .followers))
        model.refresh()
        try await settle()
        #expect(model.snapshot?.progress["1"]?.complete == true)
        #expect(model.displayedSnapshot?.relationLoadCounts(for: "1").loaded == 2)
    }

    @MainActor
    @Test("移除继续按钮后，首次加载失败仍可由刷新重新开始", arguments: FollowGraphRelation.allCases)
    func refreshRestartsMissingRoot(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let model = FollowGraphViewModel(cache: FollowGraphDiskCache(root: folder))
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
        }
        URLProtocolStub.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        model.open(user: .init(id: 1, login: "user1", name: nil, avatarUrl: nil), client: client, relation: relation)
        try await settle()
        #expect(model.snapshot?.progress["1"] == nil)
        #expect(model.errorText != nil)
        URLProtocolStub.requestHandler = { request in
            let body = """
            {"data":{"user":{"databaseId":1,"login":"user1","name":null,"avatarUrl":null,
            "\(relation.rawValue)":{"totalCount":0,"pageInfo":{"endCursor":null,"hasNextPage":false},"nodes":[]}},
            "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        model.refresh()
        try await settle()
        #expect(model.errorText == nil)
        #expect(model.snapshot?.progress["1"]?.complete == true)
        #expect(model.snapshot?.progress["1"]?.totalCount == 0)
    }

    @MainActor
    @Test("Followers 默认采集三层，第四层按需展开，重开缓存方向隔离")
    func followersLifecycle() async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = FollowGraphDiskCache(root: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = json["variables"] as! [String: Any]
            let owner = variables["login"] as! String
            let source = Int(owner.dropFirst(4))!
            let body = """
            {"data":{"user":{"databaseId":\(source),"login":"\(owner)","name":null,"avatarUrl":null,
            "followers":{"totalCount":1,"pageInfo":{"endCursor":null,"hasNextPage":false},
            "nodes":[{"databaseId":\(source + 1),"login":"user\(source + 1)","name":null,"avatarUrl":null}]}},
            "rateLimit":{"remaining":4000,"resetAt":"2099-11-05T12:00:00Z"}}}
            """
            #expect((json["query"] as? String)?.contains("followers(first:") == true)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(), tokenProvider: StubTokenProvider(token: "test"))
        let user = GitHubUserDTO(id: 1, login: "user1", name: nil, avatarUrl: nil)
        let model = FollowGraphViewModel(cache: cache)
        defer { model.stop() }
        func settle() async throws {
            let deadline = Date().addingTimeInterval(5)
            while model.isLoading && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.isLoading)
            #expect(model.errorText == nil)
        }
        model.open(user: user, client: client, relation: .followers)
        try await settle()
        #expect(model.snapshot?.nodes.count == 3)
        #expect(model.snapshot?.progress.count == 2)
        model.select("2")
        #expect(!model.isLoading)
        #expect(model.path == ["2", "1"])
        #expect(model.displayedSnapshot?.nodes["3"] != nil)
        model.select("3")
        #expect(model.path == ["3", "2", "1"])
        #expect(!model.isLoading)
        model.loadMore("3")
        try await settle()
        #expect(model.displayedSnapshot?.path(to: "4") == ["4", "3", "2", "1"])
        // 重开恢复手动展开的第四层；搜索、选中和视角仍重置。
        URLProtocolStub.requestHandler = { _ in
            Issue.record("缓存重开不应采集网络")
            throw URLError(.notConnectedToInternet)
        }
        model.open(user: user, client: client, relation: .followers)
        try await settle()
        #expect(model.displayedSnapshot?.nodes.count == 4)
        #expect(model.displayedSnapshot?.nodes["4"] != nil)
        #expect(model.selectedID == nil)
        var following = FollowGraphSnapshot(root: node(1))
        following.merge(page(1, [9]))
        following.merge(page(9, []))
        try await cache.save(following)
        model.open(user: user, client: client, relation: .following)
        try await settle()
        #expect(model.snapshot?.path(to: "9") == ["1", "9"])
        #expect(model.snapshot?.nodes["2"] == nil)
        model.open(user: user, client: client, relation: .followers)
        try await settle()
        #expect(model.snapshot?.path(to: "3") == ["3", "2", "1"])
        #expect(model.snapshot?.nodes["9"] == nil)
    }

    @Test("GraphQL 双方向变量、头像和完整性映射遵循接口契约", arguments: FollowGraphRelation.allCases)
    func mapping(relation: FollowGraphRelation) async throws {
        URLProtocolStub.reset()
        defer { URLProtocolStub.reset() }
        URLProtocolStub.requestHandler = { request in
            let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = json["variables"] as! [String: Any]
            #expect(request.url?.path == "/graphql")
            #expect(variables["login"] as? String == "user1")
            #expect(variables["after"] as? String == "previous")
            #expect(variables["first"] as? Int == 100)
            #expect((json["query"] as? String)?.contains("\(relation.rawValue)(first:") == true)
            let body = """
            {"data":{"user":{"databaseId":1,"login":"user1","name":null,"avatarUrl":null,
            "\(relation.rawValue)":{"totalCount":2,"pageInfo":{"endCursor":"next","hasNextPage":true},
            "nodes":[{"databaseId":2,"login":"user2","name":"Two","avatarUrl":"https://avatars.githubusercontent.com/u/2"}]}},
            "rateLimit":{"remaining":4000,"resetAt":"2026-11-05T12:00:00Z"}}}
            """
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data(body.utf8))
        }
        let client = GitHubAPIClient(baseURL: URL(string: "https://api.test.invalid")!,
                                    session: URLProtocolStub.ephemeralSession(),
                                    tokenProvider: StubTokenProvider(token: "test"))
        let result = try await FollowGraphAPI(client: client, relation: relation).page(login: "user1", cursor: "previous", count: 200)
        #expect(result.source.id == "1")
        #expect(result.nodes.first?.name == "Two")
        #expect(result.cursor == "next")
        #expect(result.hasNextPage)
        #expect(result.remaining == 4_000)
    }
}
