//
//  ReleaseWorkspaceAssets.swift
//  Starcat
//
//  当前版本的构建产物浏览器：组合筛选、本机匹配分组和真正的文件下载入口。
//

import CoreGraphics
import SwiftUI

struct ReleaseWorkspaceAssets: View {
    let assets: [ReleaseAsset]
    @Binding var filter: ReleaseArtifactFilter
    let downloads: ReleaseWorkspaceDownloads
    @Environment(\.starcatInterfaceScale) private var scale

    var body: some View {
        if assets.isEmpty {
            EmptyStateView(systemImage: "shippingbox", title: "releases.workspace.noAssets")
        } else {
            VStack(spacing: 0) {
                controls.padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                let builds = assets.map(ReleaseBuildArtifact.init).filter(filter.matches)
                if builds.isEmpty {
                    EmptyStateView(systemImage: "magnifyingglass", title: "releases.row.noMatchingAsset") {
                        Button("ai.usage.empty.clearFilters") { filter = ReleaseArtifactFilter() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let machine: ReleaseBuildArtifact.Architecture = LocalAIHardwareSupport.isAppleSilicon ? .arm64 : .intel
                    let recommended = builds.filter { $0.isRecommended(for: machine) }
                    let others = builds.filter { !$0.isRecommended(for: machine) }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            group(recommended, heading: "releases.workspace.recommended", recommended: true)
                            group(others, heading: recommended.isEmpty ? nil : "releases.workspace.otherFiles", recommended: false)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                    }
                }
            }
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                searchField.frame(minWidth: scale.scaled(200))
                filterMenus.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                searchField
                filterMenus
            }
        }
    }

    private var searchField: some View {
        ReleaseSearchField(label: "releases.assetFilter.placeholder", text: $filter.query)
    }

    private var filterMenus: some View {
        HStack(spacing: 14) {
            Picker("releases.workspace.platform", selection: $filter.platform) {
                Text("general.all").tag(nil as ReleaseBuildArtifact.Platform?)
                ForEach(ReleaseBuildArtifact.Platform.allCases, id: \.self) { platform in
                    Text(verbatim: platform.rawValue).tag(Optional(platform))
                }
            }
            Picker("releases.workspace.architecture", selection: $filter.architecture) {
                Text("general.all").tag(nil as ReleaseBuildArtifact.Architecture?)
                ForEach(ReleaseBuildArtifact.Architecture.allCases, id: \.self) { architecture in
                    Text(verbatim: architecture.rawValue).tag(Optional(architecture))
                }
            }
        }.controlSize(.small).font(scale.font(.caption))
    }

    @ViewBuilder private func group(_ builds: [ReleaseBuildArtifact], heading: LocalizedStringKey?, recommended: Bool) -> some View {
        if !builds.isEmpty {
            if let heading {
                Label(heading, systemImage: recommended ? "desktopcomputer" : "shippingbox")
                    .font(scale.font(.captionStrong)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 5)
            }
            ForEach(Array(builds.enumerated()), id: \.element.id) { index, build in
                ReleaseWorkspaceAssetRow(build: build, index: index, downloads: downloads)
            }
        }
    }
}

/// 文件名优先，次行给出大小与识别出的目标；成功后保留 Finder 操作，同时允许再次下载。
struct ReleaseWorkspaceAssetRow: View {
    enum Layout {
        case workspace
        case compact
    }

    let build: ReleaseBuildArtifact
    let index: Int
    let downloads: ReleaseWorkspaceDownloads
    var layout: Layout = .workspace
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var scale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale
    @State private var rowSize: CGSize = .zero
    @State private var isVisible = false
    @State private var completion: CompletionPresentation?

    private var state: ReleaseWorkspaceDownloads.State? { downloads.states[build.id] }
    private var isCompact: Bool { layout == .compact }
    private var actionSide: CGFloat { isCompact ? 18 : 28 }
    private var cornerRadius: CGFloat { isCompact ? 4 : 7 }
    private var savedFillOpacity: Double { colorScheme == .dark ? 0.17 : 0.11 }
    private var percentFormat: FloatingPointFormatStyle<Double>.Percent {
        .percent.precision(.fractionLength(0)).locale(locale)
    }
    private var progressAppearance: SIMD2<Float> {
        SIMD2(colorScheme == .dark ? 1 : 0, layoutDirection == .rightToLeft ? 1 : 0)
    }

    /// 释放波纹快照时保留本次下载的身份，避免再次触发关键帧。
    private struct CompletionPresentation {
        let attempt: UUID
        var snapshot: CompletionSnapshot?
    }

    /// SwiftUI 快照只记录前景。冻结扫光相位后，下载侧底板由原着色逻辑重建。
    private struct CompletionSnapshot {
        let foreground: CGImage
        let sweepPhase: Float
    }

    @ViewBuilder private func fileBadge(isSaved: Bool) -> some View {
        if isCompact {
            BusinessIcon(source: ReleaseAssetIcon.iconSource(for: build.asset.name), pointSize: 16)
                .foregroundStyle(.secondary)
                .overlay(alignment: .bottomTrailing) {
                    if isSaved { savedCheckmark }
                }
        } else {
            let style = ReleaseAssetIcon.workspaceStyle(for: build.asset.name)
            RepoFileIcon(source: style.source, size: 19, templateTint: style.templateTint)
                .frame(width: 29, height: 29)
                .background(style.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .bottomTrailing) {
                    if isSaved { savedCheckmark }
                }
        }
    }

    private var savedCheckmark: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: isCompact ? 9 : 12, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .green)
            .background(.background, in: Circle())
            .offset(x: 2, y: 1)
            .accessibilityHidden(true)
    }

    var body: some View {
        presentedRow
            .onScrollVisibilityChange(threshold: 0.1) { visible in
                isVisible = visible
                if !visible { completion = nil }
            }
    }

    @ViewBuilder private var presentedRow: some View {
        if isCompact {
            row(state: state, interactive: true)
                .background { rowBackground(state: state) }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .listRowSurface(index: index, cornerRadius: cornerRadius)
        } else {
            waveRow
        }
    }

    private var waveRow: some View {
        let size = rowSize
        let appearance = progressAppearance
        let opacity = savedFillOpacity
        let outline = RoundedRectangle(cornerRadius: cornerRadius)
        let before = completion?.snapshot
        let showsDownloadProgress = state?.progress != nil
        let showsSaved = savedURL(in: state) != nil

        // 动画分支在前景与背景上共用相位。完成波纹自行绘制底色，不能再叠一层满铺的完成底板。
        return row(state: state, interactive: true)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { measured in
                rowSize = measured
                completion?.snapshot = nil
            }
            .keyframeAnimator(initialValue: 1.0, trigger: completion?.attempt) { live, phase in
                if let before, phase < 1 {
                    live
                        .drawingGroup()
                        .layerEffect(
                            ShaderLibrary.default.starcatReleaseDownloadCompletion(
                                .float2(size), .float(phase), .color(.green),
                                .image(Image(decorative: before.foreground, scale: 1)),
                                .float(before.sweepPhase), .float2(appearance.x, appearance.y), .float(opacity)
                            ),
                            maxSampleOffset: CGSize(width: 24, height: 12)
                        )
                } else {
                    live.background {
                        if showsSaved { Color.green.opacity(opacity) }
                    }
                }
            } keyframes: { _ in
                MoveKeyframe(0)
                LinearKeyframe(1, duration: 0.75)
            }
            .background {
                if showsDownloadProgress { rowBackground(state: state) }
            }
            .clipShape(outline)
            .listRowSurface(index: index, cornerRadius: cornerRadius)
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { completion = nil }
            }
            .onChange(of: downloads.completedAttempts[build.id]) { _, attempt in
                guard let attempt, isVisible, !reduceMotion else { return }
                completion = CompletionPresentation(attempt: attempt, snapshot: transitionSource())
            }
            .onChange(of: savedURL(in: state)) { _, url in
                if url == nil { completion = nil }
            }
            .task(id: completion?.attempt) { [attempt = completion?.attempt] in
                guard let attempt, completion?.snapshot != nil else { return }
                // 这里只释放转场贴图。点击、Finder 与结果提示在落盘时已经生效。
                do {
                    try await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled, completion?.attempt == attempt { completion?.snapshot = nil }
                } catch {}
            }
    }

    /// 快照仅提供下载态像素，行的 VoiceOver 与按钮始终来自当前真实状态。
    private func transitionSource() -> CompletionSnapshot? {
        guard rowSize.width > 0, rowSize.height > 0 else { return nil }
        let renderer = ImageRenderer(
            content: row(state: .running(1), interactive: false)
                .frame(width: rowSize.width, height: rowSize.height)
                .environment(\.locale, locale)
                .environment(\.starcatInterfaceScale, scale)
                .environment(\.colorScheme, colorScheme)
                .environment(\.layoutDirection, layoutDirection)
        )
        renderer.scale = displayScale
        guard let foreground = renderer.cgImage else { return nil }
        return CompletionSnapshot(foreground: foreground, sweepPhase: Self.sweepPhase(at: .now))
    }

    private static func sweepPhase(at date: Date) -> Float {
        let period = 2.5
        return Float(date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period)
    }

    @ViewBuilder
    private func progressFill(state: ReleaseWorkspaceDownloads.State?, fraction: Double) -> some View {
        if case .running = state, fraction > 0, isVisible, !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                progressFill(sweepPhase: Self.sweepPhase(at: context.date))
            }
        } else {
            progressFill(sweepPhase: -1)
        }
    }

    private func progressFill(sweepPhase: Float) -> some View {
        let appearance = progressAppearance
        return Rectangle()
            .fill(Color.orange.opacity(colorScheme == .dark ? 0.26 : 0.17))
            .colorEffect(ShaderLibrary.default.starcatReleaseDownloadProgress(
                .boundingRect, .float(sweepPhase), .float2(appearance.x, appearance.y)
            ))
    }

    /// 当前交互与离场画面使用同一布局，副本只绘制图形和文本。
    private func row(state: ReleaseWorkspaceDownloads.State?, interactive: Bool) -> some View {
        let saved = savedURL(in: state)
        return HStack(spacing: isCompact ? 8 : 9) {
            fileBadge(isSaved: saved != nil)
            details(state: state, isSaved: saved != nil, interactive: interactive)
            if isCompact {
                Text(verbatim: formattedSize)
                    .font(scale.font(.captionSmall, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            statusSlot(progress: state?.progress, saved: saved)
            if interactive {
                CopyFeedbackButton(providesContent: { build.asset.browserDownloadUrl }, tooltip: "releases.copyDownloadLink") { copied in
                    actionIcon(copied ? "checkmark.circle.fill" : "link", color: copied ? .green : .secondary)
                }
                .accessibilityLabel(Text("releases.copyDownloadLink"))
                downloadButton(state: state)
            } else {
                actionIcon("link")
                actionIcon("stop.circle.fill", color: .red)
            }
        }
        .padding(.horizontal, isCompact ? 6 : 8)
        .padding(.vertical, isCompact ? 4 : 6)
    }

    @ViewBuilder private func rowBackground(state: ReleaseWorkspaceDownloads.State?) -> some View {
        if let fraction = state?.progress {
            GeometryReader { geometry in
                progressFill(state: state, fraction: fraction)
                    .frame(width: geometry.size.width * fraction)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(reduceMotion ? nil : .linear(duration: 0.12), value: fraction)
            }
            .background(Color.primary.opacity(0.04))
            .allowsHitTesting(false)
        } else if savedURL(in: state) != nil {
            Color.green.opacity(savedFillOpacity)
        }
    }

    private var formattedSize: String {
        Int64(build.asset.size).formatted(.byteCount(style: .file).locale(locale))
    }

    @ViewBuilder
    private func details(state: ReleaseWorkspaceDownloads.State?, isSaved: Bool, interactive: Bool) -> some View {
        let filename = Text(verbatim: build.asset.name)
            .font(scale.font(isCompact ? .caption : .body, weight: isCompact ? .semibold : .medium))
            .lineLimit(isCompact ? 1 : 2)
            .truncationMode(.middle)
        if isCompact {
            filename
                .help(Text(verbatim: build.asset.name))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let metadata = [formattedSize, build.platform?.rawValue, build.architecture?.rawValue]
                .compactMap { $0 }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 3) {
                if interactive {
                    filename.textSelection(.enabled).help(Text(verbatim: build.asset.name))
                } else {
                    filename
                }
                HStack(spacing: 4) {
                    if isSaved {
                        Text("releases.download.success").fontWeight(.medium)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    Text(verbatim: metadata)
                }
                .lineLimit(1)
                .font(scale.font(.captionSmall)).foregroundStyle(.secondary)
                if case .failed(let reason) = state {
                    Text(verbatim: reason).font(scale.font(.captionSmall)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 百分比与 Finder 共用固定宽度，首位数字增长和保存成功都不会挤动文件名。
    private func statusSlot(progress: Double?, saved: URL?) -> some View {
        ZStack(alignment: .trailing) {
            percentage(1).hidden().accessibilityHidden(true)
            if let progress {
                percentage(progress).accessibilityHidden(true)
            } else if let saved {
                Button { ReleaseAssetDownloadToastSupport.revealInFinder(saved) } label: {
                    actionIcon("folder")
                }
                .buttonStyle(.plain).focusEffectDisabled()
                .help("settings.storage.revealInFinder")
                .accessibilityLabel(Text("settings.storage.revealInFinder"))
            }
        }
        .frame(minWidth: actionSide, alignment: .trailing)
        .frame(height: actionSide)
    }

    private func percentage(_ fraction: Double) -> some View {
        Text(fraction, format: percentFormat)
            .font(scale.font(.captionStrong)).monospacedDigit().foregroundStyle(.secondary)
            .fixedSize()
    }

    private func actionIcon(_ name: String, color: Color = .secondary) -> some View {
        Image(systemName: name).foregroundStyle(color)
            .font(isCompact ? scale.font(.captionSmall) : nil)
            .frame(width: actionSide, height: actionSide).contentShape(Rectangle())
    }

    private func savedURL(in state: ReleaseWorkspaceDownloads.State?) -> URL? {
        if case .saved(let url) = state { return url }
        return nil
    }

    private func downloadButton(state: ReleaseWorkspaceDownloads.State?) -> some View {
        let label: LocalizedStringKey
        let icon: String
        let isCancelling: Bool
        switch state {
        case .running, .cancelling:
            label = "repo.files.cancelDownload"
            icon = "stop.circle.fill"
            if case .cancelling = state { isCancelling = true } else { isCancelling = false }
        case .failed:
            label = "action.retry"
            icon = "arrow.clockwise"
            isCancelling = false
        default:
            label = "repo.files.inspector.download"
            icon = "arrow.down.circle"
            isCancelling = false
        }
        return Button {
            if state?.progress != nil {
                downloads.cancel(build.id)
            } else {
                Task { await downloads.start(build.asset) }
            }
        } label: {
            actionIcon(icon, color: state?.progress == nil ? .secondary : .red)
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .disabled(isCancelling)
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityValue(state?.progress.map { Text($0, format: percentFormat) } ?? Text(verbatim: ""))
    }
}
