//
//  AnnualReportWebView.swift
//  Starcat
//
//  七章使用随 App 安装的离线文档。每个 WebView 只接受自己主文档发来的阅读操作。
//

import SwiftUI
import WebKit

struct AnnualReportWebView: NSViewRepresentable {
    let json: String
    let revision: UUID
    let localeID: String
    let dark, reduceMotion: Bool
    let scale: Double
    let onAction: (String, String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        return makeWebView(context.coordinator)
    }

    /// 测试在独立、无窗口的 WebKit 中加载同一份 App 资源，不需要桌面账户或外部服务。
    func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(coordinator, name: "annualReport")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.annualSession = '\(coordinator.session)';", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = coordinator
        coordinator.web = web
        if let file = Bundle.main.url(forResource: "StarcatAnnualReport", withExtension: "html") {
            coordinator.document = file
            web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        } else {
            Task { @MainActor in coordinator.failed() }
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        context.coordinator.input = self
        context.coordinator.deliver()
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.web = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "annualReport")
        web.navigationDelegate = nil
        web.stopLoading()
    }

    /// 快照与外观在 ready 后成对传入。消息须来自当前文件和同一次导航；废弃页面不能发起分享或 AI。
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var input: AnnualReportWebView
        weak var web: WKWebView?
        var document: URL?
        let session = UUID().uuidString
        private var ready = false
        private var sent = ""

        init(_ input: AnnualReportWebView) { self.input = input }

        func deliver() {
            guard ready, let web else { return }
            let signature = "\(input.revision)|\(input.localeID)|\(input.dark)|\(input.reduceMotion)|\(input.scale)"
            guard signature != sent else { return }
            sent = signature
            let args: [String: Any] = ["json": input.json, "labels": AnnualReportLabels.web,
                "locale": input.localeID, "dark": input.dark, "reduce": input.reduceMotion, "scale": input.scale]
            Task { @MainActor [weak self, weak web] in
                guard let self, let web, self.sent == signature else { return }
                do {
                    _ = try await web.callAsyncJavaScript("window.renderAnnual(JSON.parse(json), labels, locale, dark, reduce, scale); return true;",
                                                          arguments: args, in: nil, contentWorld: .page)
                } catch {
                    if self.sent == signature { self.failed() }
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let web, message.webView === web, message.frameInfo.isMainFrame,
                  let file = message.frameInfo.request.url, file.standardizedFileURL == document?.standardizedFileURL,
                  let payload = message.body as? [String: String], payload["session"] == session,
                  let action = payload["action"] else { return }
            switch action {
            case "ready": ready = true; deliver()
            case "painted", "share", "interpret", "repository": input.onAction(action, payload["id"])
            default: break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = !ready && navigationAction.targetFrame?.isMainFrame == true
                && navigationAction.request.url?.standardizedFileURL == document?.standardizedFileURL
            decisionHandler(allowed ? .allow : .cancel)
        }

        func failed() { if web != nil { input.onAction("failed", nil) } }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed() }
    }
}

/// 网页与公开封面取 App 当前语言的同一套词条，用户选择的界面语言优先于系统语言。
enum AnnualReportLabels {
    static let metricKeys = ["starActions": "insights.profile.starActions", "distinctStarredRepos": "insights.profile.starredProjects",
                             "reposWithWriting": "insights.profile.writingProjects", "contributions": "contribution.title"]
    static var web: [String: String] {
        var keys = metricKeys
        for name in ["title", "intro", "footprint", "interests", "journey", "knowledge", "reading", "cover", "begin",
                     "publicPreview", "through", "classified", "collectionStart", "partial", "complete", "unknown",
                     "consent", "interpret", "disclosure", "previous", "next", "added", "used", "stoppedUsing",
                     "offline", "denied", "quarter", "restricted", "githubDates", "wroteNote", "editedNote",
                     "recordedContributions", "recordedStars", "recordedWriting"] {
            keys[name] = "insights.annual." + name
        }
        keys.merge(["topics": "insights.profile.githubTopics", "language": "insights.profile.mainLanguage",
            "unclassified": "trending.language.uncategorized", "close": "common.close", "evidence": "ai.usage.detail.title",
            "empty": "insights.repo.state.noData", "all": "insights.drilldown.viewAll", "star": "activity.category.star", "unstar": "activity.category.undoStar",
            "enteredLibrary": "library.action.add", "leftLibrary": "library.action.remove", "startedUsing": "insights.metric.using",
            "github_sync": "toolbar.status.sync.title", "currentStar": "insights.scope.starred", "autoLibrary": "search.anysearch.zone.auto",
            "aiNote": "repo.notes.ai.generate", "unstarCleanup": "activity.category.undoStar", "starcat": "githubStarLists.editor.section.starcat",
            "commits": "widget.contribution.radar.commit", "issues": "widget.contribution.radar.issue",
            "pullRequests": "widget.contribution.radar.pullRequest", "reviews": "widget.contribution.radar.review",
            "repositories": "widget.contribution.radar.repository", "rateLimited": "menubar.status.rateLimited",
            "unavailable": "project.access.state.unavailable.title"], uniquingKeysWith: { first, _ in first })
        return keys.mapValues { String.l10n($0) }
    }
}
