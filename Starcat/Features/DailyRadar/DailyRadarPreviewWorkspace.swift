//
//  DailyRadarPreviewWorkspace.swift
//  Starcat
//
//  每日热点专题首页、文章上滑与相关项目返回。
//  首页和文章在上层路由打开时保留挂载，依靠各自 ScrollView 保存滚动位置；
//  文稿读取独立日报 API；相关项目不更改主窗口仓库选择。
//

import SwiftUI

/// 在主窗口中右联合区域内运行的日报工作区。
struct DailyRadarPreviewWorkspace: View {
    let onExit: () -> Void
    @Bindable var model: DailyRadarWorkspaceViewModel
    let historyBounds: DailyRadarHistoryBounds?
    @Environment(AppDependencies.self) private var dependencies
    @Environment(\.locale) private var locale
    @Environment(\.starcatInterfaceScale) private var scale
    @Environment(\.starcatReduceMotion) private var reduceMotion
    @State private var project: DailyRadarReport.Project?
    @State private var projectStore = DailyRadarProjectStore()
    @State private var translationVM: ReadmeTranslationViewModel
    /// 历史区折叠态：初始与分类切换时按规则重置——总分类「全部主题」目录最长，
    /// 默认收起避免把首屏专题挤出可视区域；子分类报告少，默认展开方便回看。
    /// 同分类内手动切换不受影响（见 body 内 onChange）。
    @State private var isHistoryExpanded = false
    @State private var interactionController = ListInteractionSuppressionController()
    @FocusState private var workspaceFocused: Bool

    /// 翻译状态独立于主窗口原选中仓库；宿主在文章与项目往返时保持稳定。
    init(
        readmeTranslationService: ReadmeTranslationService,
        model: DailyRadarWorkspaceViewModel,
        historyBounds: DailyRadarHistoryBounds? = nil,
        onExit: @escaping () -> Void
    ) {
        self.model = model
        self.historyBounds = historyBounds
        self.onExit = onExit
        _translationVM = State(initialValue: ReadmeTranslationViewModel(service: readmeTranslationService))
    }

    private var stories: [DailyRadarReport] {
        guard model.category == nil else { return model.stories }
        // 总分类的周报由独立专题承载，日报统一缩为小卡；OpenClaw 保持网格首位。
        let daily = model.stories.filter { $0.category != "ai-weekly-events" }
        return daily.filter { $0.category == "ai-agents" } + daily.filter { $0.category != "ai-agents" }
    }
    private var story: DailyRadarReport? { model.selection }
    private var isWeeklyTopicVisible: Bool {
        !dependencies.settings.exploreCatalogPreferences.hiddenDailyRadarCategories.contains("ai-weekly-events")
    }
    private var showsWeeklyTopic: Bool { model.category == nil && isWeeklyTopicVisible }
    /// scope 配置前后必须改变身份，否则先启动的 task 退出后不会重新拉取。
    /// 不包含日历选择，周报专题始终展示最近几期，不能跟着日报日期变空。
    private var weeklyTopicIdentity: String {
        "\(workspaceScope)|\(model.scope)|\(model.category ?? "")|\(isWeeklyTopicVisible)|\(model.historyIdentity)"
    }
    private var isRefreshingHome: Bool {
        model.isLoading || (showsWeeklyTopic && model.weeklyTopicIsLoading)
    }
    private var workspaceScope: String {
        "\(dependencies.databaseScopeRevision)|\(dependencies.dailyRadarConfigurationRevision)|\(locale.identifier)"
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                home(width: geometry.size.width)
                    .allowsHitTesting(story == nil)
                    .disabled(story != nil)
                    .accessibilityHidden(story != nil)

                if let story {
                    DailyRadarPreviewReader(
                        story: story, detail: model.detail,
                        workspaceTitle: model.workspaceTitle,
                        workspaceCategory: model.category,
                        availableWidth: geometry.size.width,
                        failed: model.detailFailed,
                        projectStore: projectStore,
                        retry: { Task { await model.open(story) } },
                        onClose: closeStory, onProject: openProject
                    )
                        .id(story.contentIdentity)
                        .allowsHitTesting(project == nil)
                        .disabled(project != nil)
                        .accessibilityHidden(project != nil)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .zIndex(1)
                }

                // 容器始终挂载，让项目滑入与下拉时都裁切在横条下方，
                // 遮罩也使用同一边界，避免盖住阅读页标题和语言信息。
                ZStack {
                    // 项目属于当前文章会话；文章关闭时立即移除面板与遮罩，
                    // 不等待 onChange 清理局部状态，避免分类切换后短暂盖住新首页。
                    if story != nil, let project {
                        Button(action: closeProject) {
                            Color.black.opacity(0.10)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .accessibilityLabel(Text("dailyRadar.backToStory"))
                        .transition(.opacity)

                        DailyRadarPreviewProjectView(project: project, store: projectStore, onBack: closeProject)
                            .id(project.id)
                            .frame(width: projectSheetWidth(in: geometry.size.width))
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                            .zIndex(1)
                    }
                }
                .frame(
                    width: geometry.size.width,
                    height: max(0, geometry.size.height - DailyRadarReaderLayout.headerHeight - DailyRadarReaderLayout.headerDividerHeight)
                )
                .clipped()
                .frame(maxHeight: .infinity, alignment: .bottom)
                .zIndex(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .clipped()
        }
        .focusable()
        .focusEffectDisabled()
        .focused($workspaceFocused)
        .onAppear { workspaceFocused = true }
        .task(id: workspaceScope + (historyBounds.map { "|\($0.from)|\($0.to)" } ?? "")) {
            guard !Task.isCancelled else { return }
            project = nil
            model.configure(repository: dependencies.dailyRadarRepository, scope: workspaceScope, locale: locale, historyBounds: historyBounds)
        }
        .task(id: model.identity) {
            guard !model.scope.isEmpty else { return }
            await model.reload()
        }
        .task(id: weeklyTopicIdentity) {
            guard !model.scope.isEmpty, model.scope == workspaceScope, showsWeeklyTopic else { return }
            await model.reloadWeeklyTopic()
        }
        .onChange(of: story?.contentIdentity) { _, _ in
            // 工作区会跨分类保留挂载，文章会话结束或替换时必须同步清理项目，
            // 否则下一篇文章可能重新带出上一会话的仓库详情。
            project = nil
        }
        // 往期内容默认展开规则：仅「每日热点」总分类下默认折叠，选中子分类时
        // 默认展开。initial 覆盖挂载入口（父级 / 子分类进入时 category 已就绪），
        // onChange 覆盖已挂载时的分类切换。
        .onChange(of: model.category, initial: true) { _, newCategory in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                isHistoryExpanded = newCategory != nil
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.32), value: model.selection?.contentIdentity)
        .onExitCommand(perform: goBack)
        // 分享任务与翻译付费墙属于整个热点工作区，关闭一个项目不会销毁分享宿主。
        .environment(translationVM)
        .modifier(RepoShareHost())
        .modifier(DailyRadarShareHost())
        .sheet(item: Binding(
            get: { translationVM.paywallContext },
            set: { if $0 == nil { translationVM.dismissPaywall() } }
        )) { context in
            ProPaywallSheet.hosted(context: context, dependencies: dependencies)
        }
    }

    /// 标准宽度保留两侧文章，宽屏不无限拉伸；窄窗口仍留下边距并保证面板不越界。
    private func projectSheetWidth(in availableWidth: CGFloat) -> CGFloat {
        let preferred = min(760, max(520, availableWidth * 0.64))
        let sideInset: CGFloat = availableWidth < 600 ? 16 : 40
        return min(preferred, max(0, availableWidth - sideInset * 2))
    }

    /// 自适应列数只由可用内容宽度决定，不假设侧栏或主窗口的固定尺寸。
    private func home(width: CGFloat) -> some View {
        // 行闭包只捕获本轮快照，避免每行的 count / last 再次全量筛选历史集合。
        let stories = self.stories
        let olderStories = model.olderStories
        let historyCount = olderStories.count
        let lastHistoryID = olderStories.last?.id
        let loadedItemCount = model.items.count
        let hasMore = model.nextCursor != nil
        let isPaginationLoading = model.isLoading || model.isLoadingMore || model.failed
        let paginationIdentity = model.identity

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label {
                    Text(verbatim: model.workspaceTitle)
                } icon: {
                    DailyRadarCategoryIcon(categoryID: model.category, size: 17 * scale.multiplier)
                }
                    .font(scale.font(size: 17, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                SyncIconButton(
                    isRefreshing: isRefreshingHome, disabled: isRefreshingHome,
                    tooltip: String.l10n("settings.general.shortcuts.refreshCurrentContent.title")
                ) { Task { await reloadHome() } }
                SheetCloseButton(action: onExit, helpKey: "dailyRadar.close")
                    .accessibilityLabel(Text("dailyRadar.close"))
            }
            .padding(.horizontal, 24)
            .frame(height: 52)
            // 局部宿主盖住原 titlebar 后，标题空白处继续提供系统窗口拖动，
            // 手势放在背景，避免抢刷新 / 关闭按钮的点击。
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents()
            }
            Divider()

            ScrollView {
                // 首页包含专题卡与可无限增长的历史行；惰性容器确保未滚到的
                // 历史行不实体化，也不会用 onAppear 提前触发下一页。
                LazyVStack(alignment: .leading, spacing: 24) {
                    heading
                    if model.failed {
                        HStack {
                            if model.isShowingCachedContent {
                                Label("dailyRadar.cachedContent", systemImage: "exclamationmark.triangle")
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Label("error.loadFailed", systemImage: "exclamationmark.triangle")
                            }
                            Spacer()
                            Button("action.retry") { Task { await reloadHome() } }
                        }
                        .font(scale.font(size: 12))
                        .foregroundStyle(.secondary)
                    }

                    if showsWeeklyTopic {
                        DailyRadarWeeklyTopicCard(
                            reports: model.weeklyTopicReports,
                            isLoading: model.weeklyTopicIsLoading,
                            availableWidth: min(1120, max(0, width - (width < 600 ? 40 : 64)))
                        ) {
                            // 整张叠卡仅进入分类；封面悬停和键盘预览均不打开文章。
                            model.selectCategory("ai-weekly-events")
                        }
                    }

                    if let featured = stories.first {
                        if model.category != nil {
                            DailyRadarStoryCard(story: featured, featured: true) { openStory(featured) }
                        }
                        let gridStories = model.category == nil ? stories : Array(stories.dropFirst())
                        if !gridStories.isEmpty {
                            Text("dailyRadar.more")
                                .font(scale.font(size: 17, weight: .semibold))
                            LazyVGrid(columns: columns(width: width), spacing: 20) {
                                ForEach(gridStories) { item in
                                    DailyRadarStoryCard(story: item, featured: false) { openStory(item) }
                                }
                            }
                        }
                    } else if model.isLoading && stories.isEmpty {
                        // 加载中且没有可展示的本期内容：显示骨架。用 stories 而非
                        // items 判断——切分类/切期次后 items 虽被 reload 清空，但
                        // publish 当期缺失（如后端断更）时 items 可能只有往期条目，
                        // 此时同样应保持骨架而不是闪「暂无匹配专题」。
                        DailyRadarSkeletonView(width: width)
                    } else if !model.failed || !model.items.isEmpty {
                        ContentUnavailableView("dailyRadar.empty", systemImage: "newspaper")
                            .frame(minHeight: 200)
                    }

                    if historyCount > 0 || hasMore {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                isHistoryExpanded.toggle()
                            }
                        } label: {
                            // 让边界明确覆盖整行点击区；hover 状态留在局部表面，
                            // 避免光标进出时连带刷新整个日报及历史列表。
                            LocalHoverSurface(
                                normalBackground: Color.primary.opacity(0.03),
                                hoveredBackground: Color.primary.opacity(0.06),
                                normalBorder: Color(nsColor: .separatorColor),
                                hoveredBorder: Color.primary.opacity(0.22),
                                cornerRadius: 8
                            ) {
                                HStack {
                                    Text("dailyRadar.history")
                                        .font(scale.font(size: 17, weight: .semibold))
                                    Spacer()
                                    Image(systemName: isHistoryExpanded ? "chevron.down" : "chevron.forward")
                                        .font(scale.font(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 20, height: 20)
                                        .accessibilityHidden(true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .pointerStyle(.link)
                        .accessibilityValue(Text(isHistoryExpanded
                                                 ? "settings.general.disclosure.expanded"
                                                 : "settings.general.disclosure.collapsed"))
                        // 历史行必须直接位于惰性容器中。若包在普通 VStack 里，
                        // SwiftUI 会一次实体化整页行，尾部 onAppear 会连环触发下一页。
                        if isHistoryExpanded {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(olderStories.enumerated()), id: \.element.id) { index, item in
                                    let hue = DailyRadarCoverComposition.dominantHue(category: item.category, seed: item.id)
                                    let coverTint = Color(hue: hue, saturation: 0.55, brightness: 0.70)
                                    Button { openStory(item) } label: {
                                        // 底色来自报告封面身份，不用像素取色，避免缩略图尺寸影响行底色。
                                        LocalHoverSurface(
                                            normalBackground: coverTint.opacity(index.isMultiple(of: 2) ? 0.045 : 0.065),
                                            hoveredBackground: coverTint.opacity(0.10),
                                            normalBorder: coverTint.opacity(0.09),
                                            hoveredBorder: coverTint.opacity(0.18),
                                            cornerRadius: 10
                                        ) {
                                            HStack(spacing: 16) {
                                                DailyRadarCoverView(cover: item.cover,
                                                                    category: item.category, seed: item.id)
                                                    .frame(width: 88, height: 56)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                                    .accessibilityHidden(true)
                                                VStack(alignment: .leading, spacing: 6) {
                                                    Text(verbatim: item.title.replacingOccurrences(of: "\n", with: ""))
                                                        .font(scale.font(size: 14, weight: .medium))
                                                        .lineLimit(1)
                                                    Text(verbatim: DailyRadarDateFormatting.label(item.editionDate, locale: locale))
                                                        .font(scale.font(size: 11))
                                                        .foregroundStyle(.secondary)
                                                }
                                                Spacer(minLength: 8)
                                                if let badges = item.relatedProjectBadges, !badges.isEmpty {
                                                    DailyRadarProjectBadgeCluster(
                                                        badges: badges, maxVisible: 4,
                                                        avatarSize: 30 * scale.multiplier, style: .surface
                                                    )
                                                }
                                            }
                                            // 行内留白：封面不与列表左缘相切，右侧徽标去掉箭头后
                                            // 保持与右缘的距离，hover 表面仍铺满整行。
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 12)
                                            .contentShape(Rectangle())
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .focusEffectDisabled()
                                    .pointerStyle(.link)
                                    .automaticListPagination(
                                        appearingIndex: index, visibleItemCount: historyCount,
                                        loadedItemCount: loadedItemCount, hasMore: hasMore,
                                        isLoading: isPaginationLoading,
                                        identity: paginationIdentity
                                    ) { await model.loadMore() }
                                    if item.id != lastHistoryID { Divider() }
                                }
                            }
                        }
                    }

                    if model.isLoadingMore { ProgressView().frame(maxWidth: .infinity) }
                    Text("dailyRadar.generatedNotice")
                        .font(scale.font(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
                .frame(maxWidth: 1120, alignment: .leading)
                .padding(width < 600 ? 20 : 32)
                .frame(maxWidth: .infinity)
                .environment(\.starcatListInteractionSuppressed, interactionController.isSuppressed)
            }
            // 连续滚轮事件由共享控制器防抖；只发布开始 / 结束，不逐帧刷新首页。
            .onScrollPhaseChange { _, phase in
                interactionController.update(isActive: phase != .idle)
            }
            .onDisappear { interactionController.cancel() }
            // 只有筛选变化才重置首页滚动；打开/关闭阅读不会改变此身份。
            .id(model.identity)
            // 筛选切换时旧页面淡出、新页面淡入，替代生硬的整树跳变。
            .transition(reduceMotion ? .identity : .opacity)
            .automaticListPaginationFill(
                visibleItemCount: historyCount, loadedItemCount: loadedItemCount,
                hasMore: isHistoryExpanded && hasMore,
                isLoading: isPaginationLoading,
                identity: paginationIdentity
            ) { await model.loadMore() }
        }
        // 筛选身份变化（.id 重建）与当期内容到达（骨架→内容、期次切换）都走
        // 同一套轻量淡入淡出；分页追加不改变这两个值，不受动画影响。
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.identity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.edition)
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: model.edition.map { DailyRadarDateFormatting.label($0, locale: locale) } ?? String.l10n("dailyRadar.title"))
                    .font(scale.font(size: 26, weight: .bold))
                    .lineLimit(1)
                Text("dailyRadar.subtitle")
                    .font(scale.font(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            DailyRadarEditionCalendarPicker(
                availableDates: model.availableDates,
                selectedDate: model.selectedEdition,
                // 每个主题有自己的最新出刊日；dates[0] 可能属于其他主题，
                // 不能拿来当作当前筛选的“本期精选”。
                latestDate: model.edition,
                onSelectLatest: { model.selectedEdition = nil },
                onSelect: { model.selectedEdition = $0 }
            )
        }
    }

    private func columns(width: CGFloat) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 20, alignment: .top), count: width >= 780 ? 2 : 1)
    }

    /// 两份内容独立更新，周报请求不改变主列表、日历筛选或阅读会话。
    private func reloadHome() async {
        if showsWeeklyTopic {
            async let daily: Void = model.reload(force: true)
            async let weekly: Void = model.reloadWeeklyTopic(force: true)
            _ = await (daily, weekly)
        } else {
            await model.reload(force: true)
        }
    }

    /// 路由仅更改预览状态；底层首页和文章保持挂载以保留原位置。
    private func openStory(_ value: DailyRadarReport) {
        Task { await model.open(value) }
        workspaceFocused = true
    }

    private func closeStory() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.28)) { model.close() }
        workspaceFocused = true
    }

    private func openProject(_ value: DailyRadarReport.Project) {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.32)) { project = value }
        workspaceFocused = true
    }

    private func closeProject() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.28)) { project = nil }
        workspaceFocused = true
    }

    private func goBack() {
        if project != nil { closeProject() }
        else if story != nil { closeStory() }
        else { onExit() }
    }
}
