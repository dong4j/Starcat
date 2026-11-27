//
//  MarkdownDocumentWebView.swift
//  Starcat
//
//  本机 Markdown → HTML → 共享阅读器。每个阅读区只保留当前文档，准备任务随源文
//  变化取消；显示前核对文档身份，防止快速切换后旧 WebKit 回调揭开新正文。
//

import MarkdownUI
import SwiftUI

/// 来源已有的资源权限必须随阅读器迁移一起保留；本机 Skill 只展示文本，不加载附件。
enum ReadmeResourcePolicy: Equatable {
    case repository
    case localTextOnly

    var contentSecurityPolicy: String {
        switch self {
        case .repository:
            "script-src 'none'; media-src https:; object-src 'none'; base-uri 'none';"
        case .localTextOnly:
            "default-src 'none'; style-src 'unsafe-inline'; img-src 'none'; media-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none';"
        }
    }

    /// 本机预览只允许显式点击 http/https；不把 file、自定义命令等交给 NSWorkspace。
    func allowsUserLink(_ url: URL) -> Bool {
        self == .repository || (["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false)
    }
}

/// 单篇静态文档的阅读宿主，复用字号工具、回到顶部及主题，不承载业务操作。
struct MarkdownDocumentWebView: View {
    let markdown: String
    var baseURL: URL? = nil
    var resourcePolicy: ReadmeResourcePolicy = .repository
    var bodyBaseline: MarkdownTypography.BodyBaseline = .standard
    /// 外层负责整页交接时可以接管骨架和入场，正文仍按自身文档身份等待 WebKit。
    var presentsLoadingState = true
    var onContentReady: ((String) -> Void)? = nil

    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var document: Document?
    @State private var renderedID: String?
    @State private var failedID: String?

    private struct Document {
        let id: String
        let source: String
        let html: String
    }

    private var readyDocumentID: String? {
        guard let document, document.source == markdown,
              renderedID == document.id || failedID == document.id else { return nil }
        return document.id
    }

    var body: some View {
        ZStack {
            if let document {
                if failedID == document.id && document.source == markdown {
                    // 渲染进程失败仍保留原文可读，不重新请求内容或永久显示骨架。
                    ScrollView {
                        Text(verbatim: markdown)
                            .starcatMarkdownBodyFont(baseline: bodyBaseline)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                } else {
                    let isReady = renderedID == document.id && document.source == markdown
                    ReadmeWebView(
                        htmlFragment: document.html, documentID: document.id, baseURL: baseURL,
                        onDocumentReady: { id in
                            guard id == self.document?.id else { return }
                            withAnimation(presentsLoadingState ? .easeOut(duration: reduceMotion ? 0.06 : 0.12) : nil) {
                                renderedID = id
                            }
                        },
                        onDocumentFailed: { id in
                            if id == self.document?.id { failedID = id }
                        },
                        allowsSameDocumentAnchors: true,
                        resourcePolicy: resourcePolicy,
                        bodyBaseline: bodyBaseline
                    )
                    .opacity(isReady ? 1 : 0)
                    .allowsHitTesting(isReady)
                    .accessibilityHidden(!isReady)
                }
            }
            if presentsLoadingState, readyDocumentID == nil {
                ReadmeSkeletonView().transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onChange(of: readyDocumentID, initial: true) { _, readyID in
            guard let readyID, readyID == document?.id else { return }
            onContentReady?(markdown)
        }
        .task(id: markdown) {
            let source = markdown
            let html = await Self.render(source)
            guard !Task.isCancelled else { return }
            document = Document(id: UUID().uuidString, source: source, html: html)
        }
    }

    /// 转换只在内容变化时后台执行；调字号或展开阅读工具不重新解析整篇 Markdown。
    @concurrent
    private static func render(_ markdown: String) async -> String {
        MarkdownContent(markdown).renderHTML()
    }
}
