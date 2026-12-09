//
//  DailyRecommendationWebView.swift
//  Starcat
//
//  将本地每日发现页面嵌入透明覆盖层。原生发送完整展示快照，网页回传受限操作，
//  不复用 README 导航，也不让网页加载外部文档或持久化另一份业务状态。
//

import AppKit
import SwiftUI
import WebKit

/// WebKit 生命周期独立于推荐 Store；更新内容不能重新加载页面或丢失当前阅读位置。
struct DailyRecommendationWebView: NSViewRepresentable {
    let snapshot: DailyRecommendationWebSnapshot
    let onAction: (DailyRecommendationWebAction) -> Bool
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(snapshot: snapshot, onAction: onAction, onFailure: onFailure)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "dailyDiscovery")
        let web = WKWebView(frame: .zero, configuration: configuration)
        // 与项目现有 WebView 一致：首次文档提交前也保持透明，让 AppKit 材质采样真实主窗。
        web.setValue(false, forKey: "drawsBackground")
        web.underPageBackgroundColor = .clear
        web.navigationDelegate = context.coordinator
        context.coordinator.web = web
        if let url = Bundle.main.url(forResource: "daily-discovery", withExtension: "html") {
            context.coordinator.initialURL = url
            web.loadFileURL(url, allowingReadAccessTo: url)
        } else {
            let coordinator = context.coordinator
            DispatchQueue.main.async { coordinator.onFailure() }
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let captureContextChanged = coordinator.snapshot.context != snapshot.context
            || coordinator.snapshot.dark != snapshot.dark || coordinator.snapshot.scale != snapshot.scale
            || coordinator.snapshot.locale != snapshot.locale || snapshot.reduceMotion
        if captureContextChanged { coordinator.cancelStarCapture() }
        coordinator.snapshot = snapshot
        coordinator.onAction = onAction
        coordinator.onFailure = onFailure
        coordinator.flush()
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.ready = false
        coordinator.sendTask?.cancel()
        coordinator.cancelStarCapture()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "dailyDiscovery")
        web.evaluateJavaScript("window.starcatDiscovery?.destroy()")
        web.stopLoading()
        web.navigationDelegate = nil
    }

    /// weak WebView 打断 userContentController → handler → WebView 的保留环。
    /// 完整快照串行发送；发送期间产生的新快照合并为最新值，避免旧数据越过新数据。
    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var web: WKWebView?
        var snapshot: DailyRecommendationWebSnapshot
        var onAction: (DailyRecommendationWebAction) -> Bool
        var onFailure: () -> Void
        var initialURL: URL?
        var ready = false
        var sendTask: Task<Void, Never>?
        private var starCaptureTask: Task<Void, Never>?
        private var sentSnapshot: DailyRecommendationWebSnapshot?
        private var sending = false
        private var initialNavigationAllowed = false

        init(snapshot: DailyRecommendationWebSnapshot,
             onAction: @escaping (DailyRecommendationWebAction) -> Bool,
             onFailure: @escaping () -> Void) {
            self.snapshot = snapshot
            self.onAction = onAction
            self.onFailure = onFailure
        }

        /// 只接受本页面主 frame 的消息；动作解析再次校验账户/批次身份与真实候选 ID。
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.webView === web, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any] else { return }
            if body["type"] as? String == "ready" {
                guard !ready else { return }
                ready = true
                flush()
                return
            }
            guard ready else { return }
            if body["type"] as? String == "error" { onFailure(); return }
            let action = DailyRecommendationWebAction(
                body: body, context: snapshot.context,
                allowedIDs: Set(snapshot.items.compactMap { Int64($0.id) })
            )
            if body["type"] as? String == "star" {
                if let action, case let .star(id, requestID, context) = action, onAction(action) {
                    captureStarCard(id: id, requestID: requestID, context: context, body: body)
                } else {
                    rejectStar(body)
                }
            } else if let action {
                _ = onAction(action)
            }
        }

        /// 桥接消息可能在同步筛掉候选后才到达。用原请求身份让网页解除该次点击的忙碌态。
        private func rejectStar(_ body: [String: Any]) {
            guard let web, let context = body["context"] as? String, let id = body["id"] as? String,
                  let requestID = body["requestID"] as? String else { return }
            Task { @MainActor [weak web] in
                _ = try? await web?.callAsyncJavaScript(
                    "window.starcatDiscovery?.rejectStar(context, id, requestID)",
                    arguments: ["context": context, "id": id, "requestID": requestID],
                    in: nil, contentWorld: .page
                )
            }
        }

        /// 只取当前卡面作折射纹理。取图与 Star 请求并行，结果来不及也能照常切卡。
        private func captureStarCard(id: Int64, requestID: String, context: String, body: [String: Any]) {
            guard !snapshot.reduceMotion, let web,
                  let bounds = body["cardRect"] as? [String: Double],
                  let x = bounds["x"], let y = bounds["y"],
                  let width = bounds["width"], let height = bounds["height"],
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { return }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            guard web.bounds.contains(rect.integral) else { return }

            cancelStarCapture()
            let configuration = WKSnapshotConfiguration()
            configuration.rect = rect
            configuration.snapshotWidth = NSNumber(value: min(width, 820))
            starCaptureTask = Task { @MainActor [weak self, weak web] in
                guard let web, !Task.isCancelled,
                      let image = try? await web.takeSnapshot(configuration: configuration),
                      !Task.isCancelled, let self, ready, snapshot.context == context,
                      let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let data = NSBitmapImageRep(cgImage: bitmap).representation(using: .png, properties: [:])
                else { return }
                _ = try? await web.callAsyncJavaScript(
                    "window.starcatDiscovery?.prepareStarImage(context, id, requestID, source)",
                    arguments: ["context": context, "id": String(id), "requestID": requestID,
                                "source": "data:image/png;base64,\(data.base64EncodedString())"],
                    in: nil, contentWorld: .page
                )
            }
        }

        func cancelStarCapture() {
            starCaptureTask?.cancel()
            starCaptureTask = nil
        }

        /// 通过结构化参数传值，仓库简介中的引号、HTML 或脚本片段都只是文本。
        func flush() {
            guard ready, !sending, snapshot != sentSnapshot, let web else { return }
            let next = snapshot
            sending = true
            sendTask = Task { @MainActor [weak self, weak web] in
                guard let self, let web else { return }
                do {
                    let data = try JSONEncoder().encode(next)
                    let payload = try JSONSerialization.jsonObject(with: data)
                    _ = try await web.callAsyncJavaScript(
                        "window.starcatDiscovery.update(payload)",
                        arguments: ["payload": payload], in: nil, contentWorld: .page
                    )
                    guard !Task.isCancelled, ready else { return }
                    sentSnapshot = next
                    sending = false
                    flush()
                } catch {
                    sending = false
                    if !Task.isCancelled, ready { onFailure() }
                }
            }
        }

        /// 只放行一次初始本地文档；详情由原生回调打开，不在卡片 WebView 中导航。
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let allowed = !initialNavigationAllowed && navigationAction.targetFrame?.isMainFrame == true
                && navigationAction.request.url == initialURL
            if allowed { initialNavigationAllowed = true }
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 文档可能成功加载而脚本未初始化，必须提供重试入口，不能留下透明空页。
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                do {
                    let initialized = try await webView.evaluateJavaScript("Boolean(window.starcatDiscovery)")
                    if initialized as? Bool == true {
                        // 本地页面装载后接收左右键与 S；不依赖用户先点击 WebView。
                        if webView.window?.isKeyWindow == true { webView.window?.makeFirstResponder(webView) }
                    } else { onFailure() }
                } catch {
                    onFailure()
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onFailure()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFailure()
        }
    }
}
