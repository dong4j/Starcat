//
//  FollowGraphWindowOverlay.swift
//  Starcat
//
//  覆盖整个主窗口 theme frame，而非每日热点的中右两栏。宿主不参与窗口尺寸计算，
//  关闭时立即拆除并恢复原 first responder，不修改 toolbar、交通灯或窗口几何。
//

import AppKit
import SwiftUI

/// 同窗口覆盖层；环境必须跨 NSHostingView 显式传递，避免语言 / 主题丢失。
@MainActor
struct FollowGraphWindowOverlay<Content: View>: NSViewRepresentable {
    let isPresented: Bool
    let onEscape: () -> Void
    var onFind: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.changed = { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.scheduleAttach(view) }
        }
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        let coordinator = context.coordinator
        coordinator.onEscape = onEscape
        coordinator.onFind = onFind
        guard isPresented else { coordinator.detach(); return }
        let root = AnyView(content().environment(\.self, context.environment).appLocaleEnvironment())
        coordinator.update(root, from: view)
    }

    static func dismantleNSView(_ nsView: Probe, coordinator: Coordinator) {
        nsView.changed = nil
        coordinator.detach()
    }

    /// 按键监听跟随覆盖层，只处理所属窗口并将关闭顺序交给内容。
    @MainActor final class Coordinator {
        private(set) var host: NSHostingView<AnyView>?
        var onEscape: (() -> Void)?
        var onFind: (() -> Void)?
        private var pendingRoot: AnyView?
        private var attachScheduled = false
        private weak var window: NSWindow?
        private weak var previousResponder: NSResponder?
        private var monitor: Any?

        func update(_ root: AnyView, from probe: Probe) {
            pendingRoot = root
            scheduleAttach(probe)
        }

        /// SwiftUI 正在布局导航树时，挂载另一个 hosting tree 和转移焦点可能重入窗口布局。
        /// 等当前布局结束再应用最新内容。挂载后由 autoresizing 跟随窗口尺寸。
        func scheduleAttach(_ probe: Probe) {
            guard !attachScheduled, let container = probe.window?.contentView?.superview,
                  pendingRoot != nil || (host != nil && host?.superview !== container) else { return }
            attachScheduled = true
            DispatchQueue.main.async { [weak self, weak probe] in
                guard let self else { return }
                attachScheduled = false
                if let probe { attach(probe) }
            }
        }

        private func attach(_ probe: Probe) {
            guard let window = probe.window, let container = window.contentView?.superview else { return }
            if let root = pendingRoot {
                pendingRoot = nil
                if let host {
                    host.rootView = root
                } else {
                    let view = NSHostingView(rootView: root)
                    view.sizingOptions = []
                    view.safeAreaRegions = []
                    view.autoresizingMask = [.width, .height]
                    host = view
                }
            }
            guard let host, host.superview !== container else { return }
            host.frame = container.bounds
            if self.window !== window {
                if let monitor { NSEvent.removeMonitor(monitor) }
                self.window = window
                previousResponder = window.firstResponder
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, event.window === self.window else { return event }
                    if event.keyCode == 53 {
                        // 含搜索框时，先让输入法用 Esc 取消未上屏的候选词。
                        if self.onFind != nil,
                           (event.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
                        self.onEscape?()
                        return nil
                    }
                    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                    if let onFind = self.onFind, modifiers == .command,
                       event.charactersIgnoringModifiers?.lowercased() == "f" {
                        if !event.isARepeat { onFind() }
                        return nil
                    }
                    return event
                }
            }
            container.addSubview(host, positioned: .above, relativeTo: nil)
            window.makeFirstResponder(host)
        }

        func detach() {
            pendingRoot = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            let wasMounted = host?.superview != nil
            host?.removeFromSuperview()
            host = nil
            if wasMounted { window?.makeFirstResponder(previousResponder) }
            previousResponder = nil
            window = nil
        }
    }

    /// 零交互探针只提供所属窗口，不参与布局尺寸或事件命中。
    @MainActor final class Probe: NSView {
        var changed: (() -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); changed?() }
        override func layout() { super.layout(); changed?() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
