// 星标历史全窗口覆盖层。SwiftUI 持有本地快照与控件，离线 2D 画布持有播放时钟。
import AppKit
import SwiftUI

/// 每次打开读取当前账户一份星标快照，关窗时随共用 WebView 一起释放播放任务。
struct PersonalStarHistoryView: View {
    private static let rootID = "account"
    private static let searchControlHeight: CGFloat = 28

    let repository: any RepoRepositoryProtocol
    let user: GitHubUserDTO
    let isCurrent: () -> Bool
    let escape: Int
    let find: Int
    let onClose: () -> Void

    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion

    @State private var snapshot: PersonalStarHistorySnapshot?
    @State private var reloadRevision = 0
    @State private var rendererPresented = false
    @State private var failed = false
    @State private var position = 0.0
    @State private var visibleCount = 0
    @State private var seek: FollowGraphWebView.StarSeek?
    @State private var recentCount = 0
    @State private var recentUpdatedAt: ContinuousClock.Instant?
    @State private var hoveredRecentRepoID: String?
    @State private var repoFocusID: String?
    @State private var repoFocusRevision = 0
    @State private var searchOpen = false
    @State private var selectedRepo: Repo?
    @State private var detailRequests = PersonalStarHistoryDetailRequests()
    @FocusState private var timelineFocused: Bool

    var body: some View {
        GeometryReader { proxy in
            graphContent
                .overlay(alignment: .trailing) {
                    StarHistoryDetailDrawer(repo: selectedRepo, windowSize: proxy.size, onClose: dismissDetail)
                }
                .clipped()
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: rendererPresented)
        .task(id: reloadRevision) { await load() }
        .onChange(of: escape) {
            if selectedRepo != nil {
                dismissDetail()
            } else if searchOpen {
                searchOpen = false
            } else {
                onClose()
            }
        }
        .onChange(of: find) {
            if canSearch { searchOpen = true }
        }
        .onDisappear { detailRequests.cancel() }
    }

    private var graphContent: some View {
        ZStack {
            Color(white: colorScheme == .dark ? 28.0 / 255 : 245.0 / 255).ignoresSafeArea()
            if let snapshot, !snapshot.entries.isEmpty, !failed {
                canvas(snapshot)
                    .id(reloadRevision)
                    .ignoresSafeArea()
                    .opacity(rendererPresented ? 1 : 0)
                    .allowsHitTesting(rendererPresented)
                    .accessibilityHidden(!rendererPresented)
            }
            centerStatus
            VStack(spacing: 0) {
                header
                    .zIndex(1)
                if let snapshot, rendererPresented {
                    summary(snapshot)
                        .padding(.top, 12)
                }
                Spacer(minLength: 0)
                if let snapshot, rendererPresented {
                    PersonalStarHistoryRecentList(
                        entries: snapshot.entries.prefix(recentCount),
                        seekRevision: seek?.revision ?? 0,
                        hoveredRepoID: $hoveredRecentRepoID,
                        onLocate: locate
                    )
                    timeline(snapshot)
                }
            }
            .padding(20)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label {
                Text("starHistory.window.title")
            } icon: {
                Image(nsImage: DockIconStyle.originalImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 28, height: 28)
            }
            .font(interfaceScale.font(.panelTitle))
            .lineLimit(1)
            Spacer(minLength: 8)
            searchControl
            Link(destination: GitHubURLs.userStarsTab(login: user.login)) {
                Image("github")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .toolbarIconHover()
            .help("sidebar.openGithubStarred")
            .accessibilityLabel(Text("sidebar.openGithubStarred"))
            SheetCloseButton(action: onClose, frameSize: Self.searchControlHeight)
                .toolbarIconHover()
                .accessibilityLabel(Text("common.close"))
        }
    }

    private var canSearch: Bool {
        rendererPresented && !failed && snapshot?.entries.isEmpty == false
    }

    private var searchControl: some View {
        HStack(spacing: 4) {
            if searchOpen, let snapshot, canSearch {
                PersonalStarHistorySearchView(
                    snapshot: snapshot,
                    focusRequest: selectedRepo == nil ? find : nil,
                    controlHeight: Self.searchControlHeight,
                    onLocate: locateSearchResult
                )
                .frame(width: 196, height: Self.searchControlHeight)
                .transition(reduceMotion ? .opacity : .offset(x: 6).combined(with: .opacity))
            }
            Button {
                searchOpen.toggle()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(interfaceScale.font(.body))
                    .foregroundStyle(searchOpen ? .primary : .secondary)
                    .frame(width: Self.searchControlHeight, height: Self.searchControlHeight)
                    .background(Color.accentColor.opacity(searchOpen ? 0.12 : 0),
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .toolbarIconHover()
            .help(Text("list.quickSearch.open"))
            .accessibilityLabel(Text("list.quickSearch.open"))
            .disabled(!canSearch)
        }
        .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.2), value: searchOpen)
    }

    @ViewBuilder private var centerStatus: some View {
        if failed {
            VStack(spacing: 10) {
                Label("starHistory.state.failed", systemImage: "exclamationmark.circle")
                Button("action.retry", action: reload)
                    .buttonStyle(.bordered)
            }
        } else if let snapshot, snapshot.entries.isEmpty {
            VStack(spacing: 8) {
                Label("starHistory.state.empty", systemImage: "star")
                undatedLabel(snapshot)
            }
        } else if !rendererPresented {
            let palette = SkeletonPalette.forColorScheme(colorScheme)
            SkeletonAnimatedPhase { phase in
                Circle()
                    .fill(palette.base)
                    .skeletonShimmer(phase: phase, palette: palette)
                    .frame(width: 36, height: 36)
            }
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }

    /// WebKit 按图版本收一次节点，后续只发送变化的交互状态。进度以实际入场数为准。
    private func canvas(_ snapshot: PersonalStarHistorySnapshot) -> some View {
        let revision = reloadRevision
        return FollowGraphWebView(
            input: .init(
                rootID: Self.rootID,
                kind: .stars,
                revision: revision,
                selectedID: selectedRepo.map { String($0.id) },
                viewportRevision: repoFocusRevision,
                focusID: repoFocusID,
                starSeek: seek,
                starListHoverID: hoveredRecentRepoID
            ) {
                let account: [String: Any] = [
                    "id": Self.rootID,
                    "name": user.name ?? user.login,
                    "login": user.login,
                    "avatar": FollowGraphAvatarURL.source(user.avatarUrl)
                ]
                let nodes = snapshot.entries.map { entry -> [String: Any] in
                    [
                        "id": entry.id,
                        "name": entry.repo.fullName,
                        "login": entry.repo.name,
                        "avatar": FollowGraphAvatarURL.source(entry.repo.ownerAvatar),
                        "position": entry.position
                    ]
                }
                return ([account] + nodes, [])
            },
            events: .init(
                isCurrent: { isCurrent() && reloadRevision == revision && !failed },
                onPresented: { rendererPresented = true },
                onError: { rendererFailed in
                    guard rendererFailed else { return }
                    rendererPresented = false
                    failed = true
                    searchOpen = false
                    selectedRepo = nil
                },
                onSelect: { id in
                    detailRequests.schedule {
                        guard isCurrent(), reloadRevision == revision, !failed else { return }
                        if let id {
                            guard let entry = snapshot.entries.first(where: { $0.id == id }),
                                  entry.repo.id != selectedRepo?.id else { return }
                            selectedRepo = entry.repo
                        } else {
                            selectedRepo = nil
                        }
                    }
                    return nil
                },
                onStarProgress: { fraction, count, seekRevision in
                    // 拖动期间只接受最后一次跳转的进度，旧帧不能把日期拖回去。
                    guard seekRevision == (seek?.revision ?? 0) else { return }
                    updateProgress(fraction, count: count, snapshot: snapshot)
                }
            )
        )
    }

    private func summary(_ snapshot: PersonalStarHistorySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let date = snapshot.date(at: position) {
                Text(date, format: .dateTime.year().month(.abbreviated).day().locale(locale))
                    .font(interfaceScale.font(.workspaceTitle))
                    .monospacedDigit()
            }
            HStack(spacing: 12) {
                if let date = snapshot.date(at: position) {
                    HStack(spacing: 6) {
                        Text("starHistory.summary.added")
                        Text(snapshot.count(on: date), format: .number.locale(locale))
                            .monospacedDigit()
                    }
                }
                HStack(spacing: 4) {
                    RollingCountText(count: visibleCount)
                    Text(verbatim: "/")
                    Text(snapshot.totalCount, format: .number.locale(locale))
                        .monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("starHistory.summary.visible"))
                .accessibilityValue(Text(verbatim: "\(formatted(visibleCount)) / \(formatted(snapshot.totalCount))"))
            }
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
            undatedLabel(snapshot)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func undatedLabel(_ snapshot: PersonalStarHistorySnapshot) -> some View {
        if snapshot.undatedCount > 0 {
            HStack(spacing: 6) {
                Text("starHistory.summary.undated")
                Text(snapshot.undatedCount, format: .number.locale(locale))
                    .monospacedDigit()
            }
            .font(interfaceScale.font(.caption))
            .foregroundStyle(.secondary)
        }
    }

    /// 拖动和键盘共用日期定位。手动停住后时间轴保留当前日期，重开才重新播放。
    private func timeline(_ snapshot: PersonalStarHistorySnapshot) -> some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                Canvas { context, size in
                    let step = size.width / CGFloat(snapshot.bars.count)
                    let peak = CGFloat(max(1, snapshot.bars.max() ?? 0))
                    for (index, count) in snapshot.bars.enumerated() where count > 0 {
                        let height = max(2, (size.height - 5) * CGFloat(count) / peak)
                        let rect = CGRect(
                            x: CGFloat(index) * step,
                            y: size.height - height,
                            width: max(1, step - 2),
                            height: height
                        )
                        let elapsed = Double(index) / Double(snapshot.bars.count) <= position
                        context.fill(Path(rect), with: .color(.secondary.opacity(elapsed ? 0.6 : 0.2)))
                    }
                    let cursorWidth: CGFloat = timelineFocused ? 3 : 2
                    let cursor = max(0, min(size.width - cursorWidth, size.width * position - cursorWidth / 2))
                    let line = CGRect(x: cursor, y: 0, width: cursorWidth, height: size.height)
                    context.fill(Path(line), with: .color(.accentColor))
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    seekTo(Double(value.location.x / max(1, proxy.size.width)))
                })
            }
            .frame(height: 38)
            .focusable()
            .focused($timelineFocused)
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) { seekTo(position - 0.02); return .handled }
            .onKeyPress(.rightArrow) { seekTo(position + 0.02); return .handled }
            .accessibilityLabel(Text("starHistory.timeline.position"))
            .accessibilityValue(Text(snapshot.date(at: position) ?? .distantPast,
                                     format: .dateTime.year().month(.abbreviated).day().locale(locale)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: seekTo(position + 0.02)
                case .decrement: seekTo(position - 0.02)
                @unknown default: break
                }
            }
            if let first = snapshot.entries.first?.date, let last = snapshot.entries.last?.date {
                HStack {
                    Text(first, format: .dateTime.year().locale(locale))
                    Spacer()
                    Text(last, format: .dateTime.year().locale(locale))
                }
                .font(interfaceScale.font(.captionSmall))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityHidden(true)
            }
        }
    }

    private func seekTo(_ fraction: Double) {
        seek = .init(fraction: max(0, min(1, fraction)), revision: (seek?.revision ?? 0) + 1)
    }

    private func locate(_ id: String) {
        repoFocusID = id
        repoFocusRevision += 1
    }

    private func locateSearchResult(_ entry: PersonalStarHistorySnapshot.Entry) {
        guard searchOpen, canSearch, selectedRepo == nil else { return }
        searchOpen = false
        dismissDetail()
        // 使用待生效的时间轴位置，避免手动拖动的旧进度判断把目标留在可见范围之外。
        // 跳转和定位同批送给画布，先让目标入场，再移动镜头。
        if entry.position > (seek?.fraction ?? position) || (seek == nil && visibleCount == 0) {
            seekTo(entry.position)
        }
        locate(entry.id)
    }

    /// 密集入场时合并名称列表的变化，给每批图标和文字足够的淡入淡出时间。
    private func updateProgress(_ fraction: Double, count: Int, snapshot: PersonalStarHistorySnapshot) {
        guard (0...snapshot.entries.count).contains(count) else { return }
        position = fraction
        visibleCount = count
        guard count != recentCount else { return }
        let now = ContinuousClock.now
        if seek == nil, fraction < 1, count < snapshot.entries.count,
           let recentUpdatedAt, recentUpdatedAt.duration(to: now) < .milliseconds(240) { return }
        recentUpdatedAt = now
        withAnimation(.easeInOut(duration: reduceMotion ? 0.08 : 0.22)) {
            recentCount = count
        }
    }

    private func formatted(_ count: Int) -> String {
        count.formatted(.number.locale(locale))
    }

    /// 主动关闭也撤销已排队的点选，防止下一轮回调把详情重新打开。
    private func dismissDetail() {
        detailRequests.cancel()
        selectedRepo = nil
    }

    private func reload() {
        dismissDetail()
        snapshot = nil
        failed = false
        rendererPresented = false
        seek = nil
        position = 0
        visibleCount = 0
        recentCount = 0
        recentUpdatedAt = nil
        hoveredRecentRepoID = nil
        repoFocusID = nil
        repoFocusRevision = 0
        searchOpen = false
        reloadRevision += 1
    }

    /// 读取前后校验账号，关闭或切换之后的迟到查询不再发布内容。
    private func load() async {
        guard isCurrent() else { return }
        let revision = reloadRevision
        do {
            let loaded = try await PersonalStarHistorySnapshot.load(from: repository, calendar: calendar)
            guard isCurrent(), !Task.isCancelled, reloadRevision == revision else { return }
            snapshot = loaded
        } catch {
            guard isCurrent(), !Task.isCancelled, reloadRevision == revision else { return }
            failed = true
        }
    }
}

/// 五行视口随播放扩展历史。局部跟踪滚动位置，只将光标下变化的仓库 ID 送给画布。
private struct PersonalStarHistoryRecentList: View {
    private static let visibleRows = 5
    private static let rowHeight: CGFloat = 20
    private static let rowSpacing: CGFloat = 5
    private static let rowStride = rowHeight + rowSpacing

    let entries: ArraySlice<PersonalStarHistorySnapshot.Entry>
    let seekRevision: Int
    @Binding var hoveredRepoID: String?
    let onLocate: (String) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var interfaceScale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition(idType: String.self, edge: .top)
    @State private var scrollOffset: CGFloat = 0
    @State private var pointerY: CGFloat?

    var body: some View {
        let viewportHeight = CGFloat(Self.visibleRows) * Self.rowStride - Self.rowSpacing
        let contentHeight = CGFloat(entries.count) * Self.rowStride - Self.rowSpacing
        let scrollHeight = max(0, min(viewportHeight, contentHeight))
        let hoveredID = repoUnderPointer
        let topOverflow = scrollOffset > 0.5
        let bottomOverflow = scrollOffset + scrollHeight < contentHeight - 0.5
        let edgeFraction = min(0.25, 12 / max(1, scrollHeight))
        let edgeBlur: CGFloat = reduceMotion ? 0 : 1.5

        ScrollView {
            LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                ForEach(entries.reversed()) { entry in
                    row(entry, hovered: entry.id == hoveredID)
                        .scrollTransition(
                            topLeading: topOverflow ? .interactive : .identity,
                            bottomTrailing: bottomOverflow ? .interactive : .identity,
                            axis: .vertical
                        ) { content, phase in
                            content.blur(radius: edgeBlur * abs(phase.value))
                        }
                }
            }
            .frame(maxWidth: .infinity)
            .scrollTargetLayout()
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($scrollPosition, anchor: .top)
        .frame(height: scrollHeight)
        .mask {
            LinearGradient(stops: [
                .init(color: topOverflow ? .clear : .black, location: 0),
                .init(color: .black, location: edgeFraction),
                .init(color: .black, location: 1 - edgeFraction),
                .init(color: bottomOverflow ? .clear : .black, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case let .active(point): pointerY = point.y
            case .ended: pointerY = nil
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.visibleRect.minY
        } action: { _, offset in
            scrollOffset = offset
        }
        .onChange(of: entries.count) {
            if scrollOffset <= 0.5 { scrollPosition.scrollTo(edge: .top) }
        }
        .onChange(of: seekRevision) { scrollPosition.scrollTo(edge: .top) }
        .onChange(of: hoveredID) { hoveredRepoID = hoveredID }
        .onDisappear { hoveredRepoID = nil }
        .frame(width: 260, height: viewportHeight, alignment: .bottomLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 8)
    }

    /// 滚轮及惯性滚动期间光标可能没有移动，使用视口内坐标与内容偏移重新命中。
    private var repoUnderPointer: String? {
        guard let pointerY else { return nil }
        let contentY = pointerY + scrollOffset
        guard contentY >= 0, contentY < CGFloat(entries.count) * Self.rowStride,
              contentY.truncatingRemainder(dividingBy: Self.rowStride) < Self.rowHeight else { return nil }
        let row = Int(contentY / Self.rowStride)
        return entries[entries.endIndex - row - 1].id
    }

    private func row(_ entry: PersonalStarHistorySnapshot.Entry, hovered: Bool) -> some View {
        Button {
            onLocate(entry.id)
        } label: {
            HStack(spacing: 8) {
                RemoteAvatar(
                    urlString: entry.repo.ownerAvatar,
                    size: Self.rowHeight,
                    fallbackSymbol: "book.closed",
                    showBorder: false
                )
                .accessibilityHidden(true)
                Text(verbatim: entry.repo.fullName)
                    .font(interfaceScale.font(.captionStrong))
                    .foregroundStyle(hovered ? .primary : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: entry.compactStars(locale: locale))
                    .font(interfaceScale.font(.captionSmall))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel(Text("repo.stats.stars"))
                    .accessibilityValue(Text(entry.repo.starsCount, format: .number.locale(locale)))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .background(Color.accentColor.opacity(hovered ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .transition(.opacity)
    }
}

/// 拖拽状态独立于画布。改变宽度只重排详情，外露的画布仍可点选节点或空白。
private struct StarHistoryDetailDrawer: View {
    let repo: Repo?
    let windowSize: CGSize
    let onClose: () -> Void

    @Environment(AppDependencies.self) private var dependencies
    @Environment(HomeViewModel.self) private var homeViewModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var preferredWidth: CGFloat?
    @GestureState private var horizontalDrag: CGFloat? = nil

    var body: some View {
        let panelShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let inset = RepoDetailOverlayLayout.starHistoryDrawerTrailingInset

        ZStack(alignment: .trailing) {
            if let repo {
                HStack(spacing: 0) {
                    RepoPanelResizeHandle(horizontalDrag: $horizontalDrag) { translation in
                        preferredWidth = drawerWidth(drag: translation)
                    }
                    VStack(spacing: 0) {
                        SheetCloseButton(action: onClose)
                            .accessibilityLabel(Text("common.close"))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.top, 8)
                            .padding(.trailing, 12)
                        RepoDetailHostedContent(
                            repo: repo,
                            dependencies: dependencies,
                            homeViewModel: homeViewModel
                        )
                    }
                }
                .frame(width: drawerWidth(drag: horizontalDrag ?? 0), height: max(0, windowSize.height - 2 * inset))
                .clipShape(panelShape)
                .background {
                    panelShape.fill(StarcatSurface.panel(colorScheme: colorScheme))
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.3 : 0.16), radius: 10, y: 3)
                }
                .overlay {
                    panelShape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .contentShape(panelShape)
                .padding([.vertical, .trailing], inset)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .allowsHitTesting(repo != nil)
        .accessibilityHidden(repo == nil)
        .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.24), value: repo != nil)
        .onChange(of: repo == nil) { _, isClosed in
            if isClosed { preferredWidth = nil }
        }
    }

    private func drawerWidth(drag: CGFloat) -> CGFloat {
        RepoDetailOverlayLayout.starHistoryDrawerWidth(
            windowWidth: windowSize.width,
            preferredWidth: preferredWidth,
            horizontalDrag: drag
        )
    }
}

/// 等 WebKit 当前回调退出再更新详情布局。同一轮只处理最后一次点选或关闭。
@MainActor
final class PersonalStarHistoryDetailRequests {
    private var pendingSelection: (() -> Void)?
    private var scheduled = false

    func schedule(_ selection: @escaping () -> Void) {
        pendingSelection = selection
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let selection = pendingSelection
            pendingSelection = nil
            scheduled = false
            selection?()
        }
    }

    func cancel() {
        pendingSelection = nil
    }
}
