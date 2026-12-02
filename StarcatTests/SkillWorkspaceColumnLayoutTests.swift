//
//  SkillWorkspaceColumnLayoutTests.swift
//  StarcatTests
//
//  验证真实 Skill 三栏参与 NSWindow 尺寸协商时能够收敛。
//  只创建不显示的测试窗口，不扫描用户目录、不操作运行中的应用。
//

import AppKit
import SwiftUI
import Testing
@testable import Starcat

/// 保留 HostingController 默认尺寸协商，避免固定 host 尺寸掩盖布局约束循环。
@Suite("Skill 工作台原生分栏", .serialized)
@MainActor
struct SkillWorkspaceColumnLayoutTests {
    @Test("窄窗采用评估紧凑画布，受宿主可用空间限制")
    func compactReviewFitsParent() {
        let view = SkillReviewWindowController.fittedSize(
            SkillReviewWindowController.evaluationSize, compact: SkillReviewWindowController.compactEvaluationSize,
            parent: NSSize(width: 1040, height: 700), screen: NSSize(width: 1440, height: 876)
        )
        #expect(view == NSSize(width: 864, height: 596))
        let shorter = SkillReviewWindowController.fittedSize(
            NSSize(width: 760, height: 640), compact: nil,
            parent: NSSize(width: 1040, height: 640), screen: NSSize(width: 1280, height: 670)
        )
        #expect(shorter.height == 576)
    }

    @Test("首次打开原生窗口后尺寸收敛", arguments: [480.0, 720.0, 820.0, 1100.0])
    func initialWindowLayoutConverges(detailWidth: Double) async throws {
        try await verifyInitialLayout(detailWidth: detailWidth, inspectorPresented: true)
    }

    @Test("隐藏详情时原生窗口尺寸收敛")
    func hiddenInspectorLayoutConverges() async throws {
        try await verifyInitialLayout(detailWidth: 820, inspectorPresented: false)
    }

    @Test("列表有数据而未选择时尺寸收敛")
    func populatedWindowLayoutConverges() async throws {
        try await verifyInitialLayout(detailWidth: 820, inspectorPresented: true, populated: true)
    }

    @Test("详情显示正文时尺寸收敛")
    func selectedWindowLayoutConverges() async throws {
        try await verifyInitialLayout(detailWidth: 820, inspectorPresented: true, populated: true, selected: true)
    }

    @Test("最小窗口与宽窗口反复显隐仍保持边界", arguments: [false, true])
    func visibilityAndResizingPreserveFrame(selected: Bool) async throws {
        try await verifyInitialLayout(
            detailWidth: 1100, inspectorPresented: true, populated: selected, selected: selected,
            exerciseTransitions: true
        )
    }

    @Test("真实分隔条拖动后显隐和重新读取缓存仍保留阅读宽度")
    func draggedWidthSurvivesToggling() async throws {
        try await verifyInitialLayout(
            detailWidth: 820, inspectorPresented: true, populated: true, selected: true,
            exerciseDrag: true
        )
    }

    @Test("原型的标准浅色和紧凑深色布局保留目录宽度与原生渲染图", arguments: [false, true])
    func prototypeWindow(compact: Bool) async throws {
        try await verifyInitialLayout(detailWidth: 864, inspectorPresented: true, populated: true, selected: true,
                                      prototype: compact ? .dark : .light)
    }

    @Test("内嵌目录在宽窗填满折叠空间，保留阅读栏宽度和批量页")
    func embeddedColumnsFillAfterCollapsing() async throws {
        try await verifyInitialLayout(
            detailWidth: SkillWorkspaceWindowMetrics.columnLayout.right.ideal, inspectorPresented: true,
            populated: true, exerciseEmbedded: true
        )
    }

    /// 对比 Inspector 可见性与恢复宽度，隔离尺寸反馈发生在哪条原生分栏路径。
    private func verifyInitialLayout(
        detailWidth: Double, inspectorPresented: Bool, populated: Bool = false, selected: Bool = false,
        exerciseTransitions: Bool = false, exerciseDrag: Bool = false, prototype: ColorScheme? = nil,
        exerciseEmbedded: Bool = false
    ) async throws {
        let suite = "SkillWorkspace.Layout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let layout = SkillWorkspaceWindowMetrics.columnLayout
        defaults.set(detailWidth, forKey: layout.right.defaultsKey)
        let widths = WorkspaceColumnWidthPersistence(layout: layout, isEmbedded: exerciseEmbedded, defaults: defaults)
        let model = SkillWorkspaceViewModel()
        if populated {
            let items = SkillWorkspacePreviewFixtures.items()
            model.applySnapshot(items)
            model.selectedIDs = selected ? [items[0].id] : []
        }
        let chromeState = WorkspaceChromeState()
        chromeState.isRightColumnPresented = inspectorPresented
        if prototype == .dark { chromeState.isLeftColumnCollapsed = true }
        let reference = WorkspaceSceneWindowReference()
        // 独立测试窗口不继承 App Scene 的环境；详情正文需要设置和会话来渲染真实 WebView。
        let keychain = InMemoryKeychain()
        let settings = AppSettings(defaults: defaults, keychain: keychain)
        let session = AuthSession(
            oauthService: MockGithubOAuthService(simulatedDelay: 0),
            apiClient: MockGitHubAPIClient(),
            keychain: keychain
        )
        // 详情页的刷新命令修饰器会读取命令路由；用独立实例隔离，不污染进程级共享路由。
        let commandRouter = StarcatCommandRouter()
        let controller = NSHostingController(rootView: SkillWorkspaceView(
            viewModel: model, chromeState: chromeState, isEmbedded: exerciseEmbedded, columnWidths: widths
        )
        .defaultAppStorage(defaults)
        .environment(settings)
        .environment(session)
        .starcatCommandRouterEnvironment(commandRouter)
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .modifier(WorkspaceWindowSizing(
            reference: reference,
            minimumContentSize: SkillWorkspaceWindowMetrics.minimumContentSize
        ))
        .ignoresSafeArea(.container, edges: prototype == nil ? [] : .top))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        defer {
            window.close()
            widths.cancelPendingPersistence()
            defaults.removePersistentDomain(forName: suite)
        }
        let canvas = prototype == .dark ? CGSize(width: 1040, height: 700) : SkillWorkspaceWindowMetrics.defaultContentSize
        if let prototype {
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: prototype == .dark ? .darkAqua : .aqua)
        }
        window.setContentSize(canvas)
        window.setFrameOrigin(NSPoint(x: 100, y: 100))
        let expectedFrame = window.frame
        #expect(abs(expectedFrame.width - canvas.width) < 1)

        // 必须推进真实约束及主线程事务；仅检查栏宽常量无法发现首次打开时的循环。
        try await expectStableFrame(expectedFrame, window: window, content: controller.view)
        #expect(reference.window === window)
        let minimumContentSize = SkillWorkspaceWindowMetrics.minimumContentSize
        if let prototype {
            // 全尺寸内容视图下，默认 HostingController 尺寸协商把系统标题栏安全区计入窗口下限。
            // 从原生布局区域量出这段保留高度，核对最小可用内容区，不硬编码标题栏高度。
            let titlebarHeight = window.frame.height - window.contentLayoutRect.height
            let minimumFrameSize = CGSize(
                width: minimumContentSize.width, height: minimumContentSize.height + titlebarHeight
            )
            #expect(window.contentMinSize == minimumFrameSize)
            #expect(window.minSize == minimumFrameSize)
            let split = try #require(contentSplit(in: controller.view))
            let catalogWidth = split.arrangedSubviews[0].frame.width
            let sidebar = prototype == .dark ? CGFloat(0) : widths.initialLeftColumnWidth
            let rawCatalog = canvas.width - sidebar - CGFloat(detailWidth) - 2
            let expectedWidth = min(
                max(rawCatalog, SkillWorkspaceWindowMetrics.list.minimum),
                SkillWorkspaceWindowMetrics.list.maximum
            )
            #expect(abs(catalogWidth - expectedWidth) < 1, "目录实测 \(catalogWidth)，期望 \(expectedWidth)")
            let reading = try #require(readingContent(in: split))
            let topInset = window.frame.height - reading.convert(reading.bounds, to: nil).maxY
            #expect(abs(topInset) < 1, "阅读栏顶栏与窗口顶部间隔 \(topInset) 点")
            // 只绘制此测试进程的 fixture 内容，附件可直接与画板逐列比对，不截取桌面。
            let content = controller.view
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let image = try #require(bitmap.representation(using: .png, properties: [:]))
            Attachment.record(image, named: prototype == .dark ? "R18-native-dark.png" : "R01-native-light.png")

            // 截取原型后再缩到精确下限，确认未遮挡的内容区域仍满足设计尺寸且窗口不会回弹。
            var minimumFrame = expectedFrame
            minimumFrame.size = minimumFrameSize
            window.setFrame(minimumFrame, display: false)
            try await expectStableFrame(minimumFrame, window: window, content: controller.view)
            #expect(window.contentLayoutRect.size == minimumContentSize)
        } else {
            #expect(window.contentMinSize == minimumContentSize)
        }
        if inspectorPresented, detailWidth <= 820 {
            let split = try #require(contentSplit(in: controller.view))
            let measured = split.arrangedSubviews[1].frame.width
            #expect(abs(measured - detailWidth) < 1, "期望 \(detailWidth)，实测 \(measured)，可用宽 \(split.bounds.width)")
        }

        if exerciseTransitions {
            for size in [
                SkillWorkspaceWindowMetrics.minimumContentSize,
                CGSize(width: 1880, height: 900),
                SkillWorkspaceWindowMetrics.defaultContentSize
            ] {
                window.setContentSize(size)
                let resizedFrame = window.frame
                #expect(abs(resizedFrame.width - size.width) < 1)
                for (leftCollapsed, rightCollapsed) in [
                    (true, false), (false, false), (false, true),
                    (true, true), (false, true), (false, false)
                ] {
                    WorkspaceColumnVisibility.leftBinding(for: chromeState).wrappedValue =
                        leftCollapsed ? .detailOnly : .all
                    WorkspaceColumnVisibility.rightBinding(for: chromeState).wrappedValue = !rightCollapsed
                    try await expectStableFrame(resizedFrame, window: window, content: controller.view)
                    #expect((contentSplit(in: controller.view) != nil) == !rightCollapsed)
                    #expect(window.contentMinSize == SkillWorkspaceWindowMetrics.minimumContentSize)
                }
                model.setLoadState(.loading)
                try await expectStableFrame(resizedFrame, window: window, content: controller.view)
                model.setLoadState(.failed("Permission denied: /ExampleHome/.claude/skills"))
                try await expectStableFrame(resizedFrame, window: window, content: controller.view)
                model.setLoadState(.ready)
            }
        }

        if exerciseEmbedded {
            let sidebar = try #require(contentSplit(in: controller.view, identifier: "skills.sidebarSplit"))
            #expect(abs(sidebar.arrangedSubviews[0].frame.width - RAGWorkspaceLayoutMetrics.leftIdealWidth) < 1)
            window.setContentSize(CGSize(width: 1720, height: 878))
            let resizedFrame = window.frame
            let content = controller.view
            try await expectStableFrame(resizedFrame, window: window, content: content)
            let openSplit = try #require(contentSplit(in: content))
            let detailWidthBeforeCollapse = openSplit.arrangedSubviews[1].frame.width
            for leftCollapsed in [false, true] {
                WorkspaceColumnVisibility.leftBinding(for: chromeState, reduceMotion: true).wrappedValue =
                    leftCollapsed ? .detailOnly : .all
                WorkspaceColumnVisibility.rightBinding(for: chromeState, reduceMotion: true).wrappedValue = false
                try await expectStableFrame(resizedFrame, window: window, content: content)
                #expect(contentSplit(in: content) == nil)
                // 右栏已移除，只有目录（及可选侧栏）包含滚动容器；最右的即目录。
                let catalog = try #require(rightmostScrollFrame(in: content, relativeTo: content))
                #expect(catalog.width > SkillWorkspaceWindowMetrics.list.maximum)
                #expect(abs(catalog.maxX - content.bounds.maxX) < 2, "目录应一直铺到宿主右边缘")
            }

            model.batch = .update([])
            try await expectStableFrame(resizedFrame, window: window, content: content)
            #expect(contentSplit(in: content) != nil, "批处理借用右栏，不受折叠偏好影响")
            #expect(chromeState.isRightColumnCollapsed)
            model.batch = nil
            try await expectStableFrame(resizedFrame, window: window, content: content)
            #expect(contentSplit(in: content) == nil)

            WorkspaceColumnVisibility.rightBinding(for: chromeState, reduceMotion: true).wrappedValue = true
            try await expectStableFrame(resizedFrame, window: window, content: content)
            let reopened = try #require(contentSplit(in: content))
            #expect(abs(reopened.arrangedSubviews[1].frame.width - detailWidthBeforeCollapse) < 1)
        }

        if exerciseDrag {
            window.setContentSize(CGSize(width: 1880, height: 900))
            let resizedFrame = window.frame
            try await expectStableFrame(resizedFrame, window: window, content: controller.view)
            let split = try #require(contentSplit(in: controller.view))
            let before = split.arrangedSubviews[1].frame.width
            split.setPosition(split.bounds.width - 880 - split.dividerThickness, ofDividerAt: 0)
            try await expectStableFrame(resizedFrame, window: window, content: controller.view)
            let dragged = split.arrangedSubviews[1].frame.width
            #expect(abs(dragged - before) > 20, "必须真的调整了原生分隔条")
            for _ in 0..<2 {
                WorkspaceColumnVisibility.rightBinding(for: chromeState).wrappedValue = false
                try await expectStableFrame(resizedFrame, window: window, content: controller.view)
                WorkspaceColumnVisibility.rightBinding(for: chromeState).wrappedValue = true
                try await expectStableFrame(resizedFrame, window: window, content: controller.view)
                let reopened = try #require(contentSplit(in: controller.view))
                #expect(abs(reopened.arrangedSubviews[1].frame.width - dragged) < 1)
            }
            widths.persistLastMeasuredWidths()
            let reopened = WorkspaceColumnWidthPersistence(
                layout: SkillWorkspaceWindowMetrics.columnLayout, defaults: defaults
            )
            #expect(abs(reopened.initialRightColumnWidth - dragged) < 1)
        }
    }

    /// 持续采样覆盖共享 0.2 秒过渡，不能只在最终布局结束后检查一次。
    private func expectStableFrame(_ expected: CGRect, window: NSWindow, content: NSView) async throws {
        for _ in 0..<16 {
            window.updateConstraintsIfNeeded()
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
            #expect(window.frame == expected, "窗口边界变化：\(expected) → \(window.frame)")
        }
    }

    /// 左侧与阅读区都由原生分栏承载，通过实际阅读区的标识核对它的尺寸。
    private func contentSplit(in view: NSView, identifier: String = "skills.readingSplit") -> NSSplitView? {
        if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2,
           split.identifier?.rawValue == identifier {
            return split
        }
        return view.subviews.lazy.compactMap { contentSplit(in: $0, identifier: identifier) }.first
    }

    private func readingContent(in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "skills.readingContent" { return view }
        return view.subviews.lazy.compactMap { readingContent(in: $0) }.first
    }

    private func rightmostScrollFrame(in view: NSView, relativeTo root: NSView) -> CGRect? {
        if view is NSScrollView { return view.convert(view.bounds, to: root) }
        return view.subviews.compactMap { rightmostScrollFrame(in: $0, relativeTo: root) }
            .max { $0.maxX < $1.maxX }
    }
}
