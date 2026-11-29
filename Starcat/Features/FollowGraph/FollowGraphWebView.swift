//
//  FollowGraphWebView.swift
//  Starcat
//
//  离线渲染桥：只接受当前页面主 frame 的受控消息。GitHub 网络请求和所有业务规则
//  留在原生侧；JSON 通过 callAsyncJavaScript 参数传递，禁止字符串拼接执行。
//

import SwiftUI
import WebKit

/// 共用的离线 2D 画布。每个遮盖层有独立 WebKit 会话，数据由各自的宿主提供。
struct FollowGraphWebView: NSViewRepresentable {
    struct StarSeek {
        let fraction: Double
        let revision: Int
    }

    struct Input {
        enum Kind: String { case follow, tags, stars }

        /// 所有图都从显式的根节点入场，图类型单独决定展示顺序。
        let rootID: String
        var kind: Kind = .follow
        var relation: FollowGraphRelation? = nil
        let revision: Int
        var selectedID: String? = nil
        var selectionRevision = 0
        var path: [String] = []
        var viewport: FollowGraphViewport? = nil
        var viewportRevision = 0
        var focusID: String? = nil
        var avatarUpdate: (revision: Int, id: String, source: String)? = nil
        var starSeek: StarSeek? = nil
        var starListHoverID: String? = nil
        // 只在图版本改变时编码节点和边。搜索、主题、计数或悬停变化不应遍历整图。
        let graph: () -> (nodes: [[String: Any]], links: [[String: String]])
    }

    struct Events {
        let isCurrent: () -> Bool
        let onPresented: () -> Void
        let onError: (Bool) -> Void
        var onSelect: ((String?) -> Input?)? = nil
        var onViewport: ((FollowGraphViewport) -> Void)? = nil
        var onProgress: ((Int, Int, Int, String?, Int, Int) -> Void)? = nil
        var onStarProgress: ((Double, Int, Int) -> Void)? = nil
    }

    let input: Input?
    let events: Events
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// 星标与标签都从离线的渠道图标开始，不占用远程头像请求。
    static func appLogoNode(id: String) -> [String: Any] {
        var node: [String: Any] = ["id": id, "kind": "app", "name": "Starcat"]
        node["glyph"] = Bundle.main.url(
            forResource: "starcat-\(DistributionChannel.current.rawValue)-r", withExtension: "png"
        )?.absoluteString
        return node
    }

    func makeCoordinator() -> Coordinator { Coordinator(events: events) }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator.avatars, forURLScheme: FollowGraphAvatarURL.scheme)
        configuration.userContentController.add(context.coordinator, name: "followGraph")
        let web: WKWebView = input?.kind == .stars
            ? StarHistoryTrackingWebView(frame: .zero, configuration: configuration)
            : WKWebView(frame: .zero, configuration: configuration)
        // 复用 README WebView 的透明底色策略，文档首次提交前不绘制 WebKit 默认白底。
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        if let url = Bundle.main.url(forResource: "follow-graph", withExtension: "html") {
            context.coordinator.initialURL = url
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in coordinator?.reportFailure() }
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        context.coordinator.input = input
        context.coordinator.events = events
        context.coordinator.dark = colorScheme == .dark
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.active = scenePhase == .active
        context.coordinator.flush()
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.invalidate()
        coordinator.avatars.cancelAll()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "followGraph")
        web.evaluateJavaScript("window.followGraph?.destroy()")
        web.stopLoading()
        web.navigationDelegate = nil
    }

    /// Coordinator 不持有 WebView；避免 userContentController → handler → web 的保留环。
    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var web: WKWebView?
        let avatars = FollowGraphAvatarSchemeHandler()
        var input: Input?
        var events: Events
        var initialURL: URL?
        var ready = false
        var dark = false
        var reduceMotion = false
        var active = true
        private let session = UUID().uuidString
        private var invalidated = false
        private var sentRevision = -1
        private var sentSelection: String?
        private var sentSelectionRevision = -1
        private var sentAvatarRevision = 0
        private var sentViewportRevision = -1
        private var sentStarSeekRevision = 0
        private var sentStarListHoverID: String?
        private var sentAppearance = ""
        private var initialNavigationAllowed = false
        private var sequence = 0
        private var pendingPayload: [String: Any] = [:]
        private var isSending = false

        init(events: Events) {
            self.events = events
        }

        private var isCurrent: Bool { !invalidated && events.isCurrent() }

        func invalidate() {
            invalidated = true
            ready = false
            pendingPayload = [:]
        }

        func reportFailure() {
            guard isCurrent else { return }
            events.onError(true)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard isCurrent, message.webView === web, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            if type == "ready" {
                guard !ready else { return }
                ready = true
                events.onError(false)
                flush()
                return
            }
            guard ready, body["session"] as? String == session else { return }
            switch type {
            case "presented":
                // ready 只表示脚本装载完成。宿主等真实首帧后才显示画布。
                events.onPresented()
            case "select":
                guard let onSelect = events.onSelect else { return }
                let id = body["id"] as? String
                guard id.map({ $0.count < 64 }) ?? (body["id"] is NSNull), let next = onSelect(id) else { return }
                // 卡片选择和画布高亮使用同一选择版本，迟到的进度不会写回新卡片。
                input = next
                flush()
            case "viewport":
                if let values = body["value"] as? [Double],
                   let viewport = FollowGraphViewport(values: values) { events.onViewport?(viewport) }
            case "progress":
                if let nodes = body["nodes"] as? Int, let edges = body["edges"] as? Int,
                   let revision = body["revision"] as? Int,
                   let selectionRevision = body["selectionRevision"] as? Int,
                   let selectedCount = body["selectedCount"] as? Int,
                   body["selected"] is NSNull || body["selected"] is String {
                    events.onProgress?(nodes, edges, revision, body["selected"] as? String,
                                       selectionRevision, selectedCount)
                }
            case "starHistory":
                if let fraction = body["fraction"] as? Double, (0...1).contains(fraction),
                   let count = body["count"] as? Int, let revision = body["seekRevision"] as? Int {
                    events.onStarProgress?(fraction, count, revision)
                }
            case "error": reportFailure()
            default: break
            }
        }

        /// 每批数据最多一次序列化；选择、主题和视口指令不重复传整图。
        func flush() {
            guard ready, isCurrent, let input else { return }
            sequence += 1
            var payload: [String: Any] = [
                "session": session, "root": input.rootID, "kind": input.kind.rawValue, "sequence": sequence
            ]
            if let update = input.avatarUpdate, sentAvatarRevision != update.revision {
                payload["avatarReady"] = ["id": update.id, "source": update.source, "revision": update.revision] as [String: Any]
                sentAvatarRevision = update.revision
            }
            if sentRevision != input.revision {
                payload["revision"] = input.revision
                payload["relation"] = input.relation?.rawValue
                let graph = input.graph()
                payload["nodes"] = graph.nodes
                payload["links"] = graph.links
                sentRevision = input.revision
            }
            if let seek = input.starSeek, seek.revision != sentStarSeekRevision {
                payload["starSeek"] = ["fraction": seek.fraction, "revision": seek.revision] as [String: Any]
                sentStarSeekRevision = seek.revision
            }
            if input.kind == .stars, sentStarListHoverID != input.starListHoverID {
                payload["starListHover"] = input.starListHoverID as Any? ?? NSNull()
                sentStarListHoverID = input.starListHoverID
            }
            // 标签图的归属更新不覆盖 Canvas 刚发生的点击。只在选择版本变化时发送标签选中态。
            if sentSelection != input.selectedID || sentSelectionRevision != input.selectionRevision ||
                (input.kind == .follow && payload["nodes"] != nil) {
                payload["selected"] = input.selectedID as Any? ?? NSNull()
                payload["selectionRevision"] = input.selectionRevision
                payload["path"] = input.path
                sentSelection = input.selectedID
                sentSelectionRevision = input.selectionRevision
            }
            if sentViewportRevision != input.viewportRevision {
                // 首帧没有显式指令时使用固定初始镜头；只有主动重置才发送空 focus 做全图适配。
                if sentViewportRevision != -1 || input.focusID != nil {
                    payload["focus"] = input.focusID as Any? ?? NSNull()
                }
                if sentViewportRevision == -1, let viewport = input.viewport {
                    payload["viewport"] = viewport.values
                }
                sentViewportRevision = input.viewportRevision
            }
            let appearance = "\(dark)-\(reduceMotion)-\(active)"
            if appearance != sentAppearance {
                payload["dark"] = dark
                payload["reduceMotion"] = reduceMotion
                payload["active"] = active
                sentAppearance = appearance
            }
            // 合并尚未发出的字段并串行发送，防止较新的选择消息越过包含节点的旧批次。
            // 仅靠序号丢弃旧消息会同时丢掉那批节点，因此不能并发调用渲染桥。
            // 坐标更新仅影响 SwiftUI 浮层，不能反向触发空批次形成桥接重绘循环。
            guard payload.count > 4 else { return }
            pendingPayload.merge(payload) { _, new in new }
            sendNext()
        }

        private func sendNext() {
            guard ready, isCurrent, !isSending, !pendingPayload.isEmpty, let web else { return }
            let payload = pendingPayload
            pendingPayload = [:]
            isSending = true
            Task { @MainActor [weak self, weak web] in
                guard let web else { return }
                do {
                    _ = try await web.callAsyncJavaScript(
                        "window.followGraph.update(payload)", arguments: ["payload": payload],
                        in: nil, contentWorld: .page
                    )
                } catch {
                    self?.reportFailure()
                }
                self?.isSending = false
                self?.sendNext()
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let allowed = !initialNavigationAllowed && navigationAction.targetFrame?.isMainFrame == true &&
                navigationAction.request.url == initialURL
            if allowed { initialNavigationAllowed = true }
            decisionHandler(allowed ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reportFailure() }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 构造 Canvas renderer 可能在 ready 消息之前失败；避免留下没有恢复入口的空画布。
            Task { @MainActor [weak self, weak webView] in
                guard let webView else { return }
                let initialized = try? await webView.evaluateJavaScript("Boolean(window.followGraph)")
                if initialized as? Bool != true { self?.reportFailure() }
            }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            reportFailure()
        }
    }
}

/// 全窗覆盖层挂在 contentView 的外侧，WebKit 内部用 contentView 命中测试时会漏掉
/// 鼠标移动。单独把星标图谱的移动坐标交回原画布命中流程，点击和拖动仍由 WebKit 处理。
final class StarHistoryTrackingWebView: WKWebView {
    private lazy var pointerTracking = NSTrackingArea(
        rect: .zero,
        options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
        owner: self,
        userInfo: nil
    )
    private var pointerLocation: CGPoint?
    private var sentLocation: CGPoint?
    private var isSendingPointer = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if !trackingAreas.contains(pointerTracking) { addTrackingArea(pointerTracking) }
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        let location = event.locationInWindow
        let localPoint = convert(location, from: nil)
        if bounds.contains(localPoint),
           let container = window?.contentView?.superview,
           let hit = container.hitTest(container.superview?.convert(location, from: nil) ?? location),
           hit.isDescendant(of: self) {
            pointerLocation = CGPoint(
                x: localPoint.x - bounds.minX,
                y: isFlipped ? localPoint.y - bounds.minY : bounds.maxY - localPoint.y
            )
        } else {
            pointerLocation = nil
        }
        sendPointerIfNeeded()
    }

    override func mouseExited(with event: NSEvent) {
        pointerLocation = nil
        sendPointerIfNeeded()
    }

    /// 只保留一个在途调用，快速移动时用最新坐标替换等待中的位置。
    private func sendPointerIfNeeded() {
        guard window != nil, !isSendingPointer, sentLocation != pointerLocation else { return }
        sentLocation = pointerLocation
        isSendingPointer = true
        let location = pointerLocation.map { [Double($0.x), Double($0.y)] } as Any? ?? NSNull()
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await callAsyncJavaScript(
                "window.followGraph?.movePointer(location)",
                arguments: ["location": location], in: nil, contentWorld: .page
            )
            isSendingPointer = false
            sendPointerIfNeeded()
        }
    }
}
