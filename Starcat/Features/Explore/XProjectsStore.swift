//
// Shared personal following and Discovery directory state. Each window owns its list presentation.
//

import Foundation
import Observation

enum XProjectsMode: String {
    case following, discovery
}

enum XProjectsFollowingAction: String {
    case add, remove, refresh, older

    var readsX: Bool { self == .refresh || self == .older }
}

@MainActor @Observable
final class XProjectsStore {
    private static let followingKey = "xProjects.followedHandles"
    private let discoveryRepository: XProjectsRepository
    private let followingRepository: XProjectsRepository?
    @ObservationIgnored private let defaults: UserDefaults

    let mode: XProjectsMode
    let authorization: XProjectsAuthorization?
    private(set) var providerID: String?
    private(set) var summary: XProjectsSummary?
    private(set) var refreshing = false
    private(set) var failed = false
    private(set) var restored = false
    private(set) var providerGeneration = UUID()
    private(set) var followingHandles: [String]
    /// 按已添加的 handle 记住头像。没有 GitHub 项目的账号不在目录里，侧栏仍用这里的地址。
    private(set) var profileImageURLs: [String: String] = [:]
    private(set) var followingFailures: [String: XProjectsFollowingError] = [:]
    private(set) var followingFetching: Set<String> = []
    private(set) var followingBusy = false
    private var refreshCount = 0
    @ObservationIgnored private var followingTask: Task<XProjectsFollowingUpdate, Error>?

    var supportsPublicProfile: Bool { followingRepository?.supportsPublicProfile == true }
    var canReadFollowing: Bool { followingSource(for: .latest) != nil }
    var canReadOlderFollowing: Bool { followingSource(for: .older) != nil }

    func followingSource(for direction: XProjectsTimelineDirection) -> XProjectsFollowingSource? {
        guard followingRepository != nil else { return nil }
        switch authorization?.status {
        case .enabled:
            return .officialAPI
        case nil, .unconfigured, .disconnected, .paused:
            return direction == .latest && supportsPublicProfile ? .publicProfile : nil
        case .connecting, .disconnecting, .reauthorizationRequired:
            return nil
        }
    }

    var repository: XProjectsRepository {
        mode == .following ? (followingRepository ?? discoveryRepository) : discoveryRepository
    }

    init(repository: XProjectsRepository, following: XProjectsRepository? = nil,
         authorization: XProjectsAuthorization? = nil, defaults: UserDefaults = .standard) {
        discoveryRepository = repository
        followingRepository = following
        self.authorization = authorization
        self.defaults = defaults
        mode = following == nil ? .discovery : .following
        var seen: Set<String> = []
        followingHandles = (defaults.stringArray(forKey: Self.followingKey) ?? [])
            .compactMap(XProjectsContract.followingHandle).filter { seen.insert($0).inserted }
    }

    /// Sidebar prefetch is cache-only. Personal following contacts X only from an explicit action.
    func restore() async {
        let generation = providerGeneration
        let repository = repository
        let provider = await repository.providerIdentity()
        guard generation == providerGeneration, !Task.isCancelled else { return }
        if providerID != provider {
            providerID = provider
            summary = nil
        }
        let cached = try? await repository.summary()
        let images = await repository.profileImages()
        guard !Task.isCancelled, providerGeneration == generation else { return }
        restored = true
        profileImageURLs.merge(images) { current, _ in current }
        if let cached, cached.metadata.key.providerID == provider { apply(cached) }
    }

    /// 侧栏上的关注账号可能还没有任何 GitHub 项目。头像只查公开资料，不读时间线。
    func loadMissingProfileImages() async {
        guard !TestEnvironment.isRunning, canReadOlderFollowing, let authorization, let followingRepository else { return }
        for handle in followingHandles where profileImageURL(for: handle) == nil {
            if Task.isCancelled { return }
            do {
                let account = try await authorization.withAccess { api, token in
                    try await api.publicAccount(handle, token: token)
                }
                guard !Task.isCancelled, let url = account.profileImageURL else { continue }
                try await followingRepository.saveProfileImage(handle: handle, url: url)
                profileImageURLs[handle] = url
            } catch is CancellationError {
                return
            } catch {
                continue
            }
        }
    }

    /// 目录里的头像优先。还没读到项目的账号使用单独保存的资料头像。
    func profileImageURL(for handle: String) -> String? {
        if let account = summary?.accounts.first(where: { $0.handle.caseInsensitiveCompare(handle) == .orderedSame }),
           let url = account.profileImageURL {
            return url
        }
        let key = XProjectsContract.followingHandle(handle) ?? handle
        return profileImageURLs[key]
    }

    /// App and public writer share the active directory. Only explicit personal refresh reads X.
    @discardableResult
    func refresh(force: Bool) async throws -> XProjectsSummary {
        if mode == .following {
            if !force {
                await restore()
                guard let summary else { throw XProjectsCacheError.missingCachedBody }
                return summary
            }
            guard !followingHandles.isEmpty else { throw XProjectsFollowingError.noAccounts }
            let update = try await readFollowing(followingHandles, direction: .latest)
            if let summary = update.summary { return summary }
            throw update.failures.values.first ?? XProjectsFollowingError.unavailable
        }
        await restore()
        try Task.checkCancellation()
        guard mode == .discovery else { throw CancellationError() }
        let generation = providerGeneration
        let repository = repository
        refreshCount += 1
        refreshing = true
        defer {
            if providerGeneration == generation {
                refreshCount -= 1
                refreshing = refreshCount > 0
            }
        }
        do {
            let fresh = try await repository.refresh(force: force)
            guard providerGeneration == generation, fresh.metadata.key.providerID == providerID else { throw CancellationError() }
            apply(fresh)
            failed = false
            return fresh
        } catch {
            if providerGeneration == generation, !Task.isCancelled, !(error is CancellationError) {
                failed = true
            }
            throw error
        }
    }

    func providerDidChange() async {
        guard mode == .discovery else { return }
        resetProvider()
        await restore()
    }

    private func resetProvider() {
        providerGeneration = UUID()
        providerID = nil
        summary = nil
        restored = false
        refreshing = false
        failed = false
        refreshCount = 0
    }

    func followingTarget(_ action: XProjectsFollowingAction, input: String) throws -> String {
        guard let handle = XProjectsContract.followingHandle(input) else { throw XProjectsFollowingError.invalidHandle }
        let exists = followingHandles.contains(handle)
        if action == .add, exists { throw XProjectsFollowingError.duplicate }
        if action != .add, !exists { throw XProjectsFollowingError.notFollowed }
        return handle
    }

    /// Adding an account only changes this Mac's list. Removing also withdraws its cached evidence.
    @discardableResult
    func changeFollowing(_ action: XProjectsFollowingAction, input: String) async throws -> XProjectsFollowingUpdate {
        let handle = try followingTarget(action, input: input)
        guard let followingRepository else { throw XProjectsFollowingError.unavailable }
        guard !followingBusy else { throw XProjectsFollowingError.busy }
        switch action {
        case .add:
            followingHandles.append(handle)
            defaults.set(followingHandles, forKey: Self.followingKey)
            return XProjectsFollowingUpdate(summary: summary, failures: [:])
        case .remove:
            followingBusy = true
            defer { followingBusy = false }
            let update = try await followingRepository.removeFollowing(handle)
            followingHandles.removeAll { $0 == handle }
            defaults.set(followingHandles, forKey: Self.followingKey)
            followingFailures.removeValue(forKey: handle)
            if let fresh = update.summary { apply(fresh) }
            return update
        case .refresh:
            return try await readFollowing([handle], direction: .latest)
        case .older:
            return try await readFollowing([handle], direction: .older)
        }
    }

    func setFollowingReadingEnabled(_ enabled: Bool) {
        if !enabled || followingSource(for: .latest) == .publicProfile { followingTask?.cancel() }
        authorization?.setReadingEnabled(enabled)
    }

    func disconnectFollowing() async {
        followingTask?.cancel()
        await authorization?.disconnect()
    }

    func prepareForLocalReset() {
        followingTask?.cancel()
        authorization?.prepareForLocalReset()
    }

    /// GUI and public tools share one cancellable batch. Pause and disconnect cancel that batch;
    /// the next explicit latest refresh may select the public reader without carrying over OAuth state.
    private func readFollowing(_ handles: [String], direction: XProjectsTimelineDirection) async throws -> XProjectsFollowingUpdate {
        guard let followingRepository else { throw XProjectsFollowingError.unavailable }
        guard !followingBusy else { throw XProjectsFollowingError.busy }
        authorization?.restore()
        guard let source = followingSource(for: direction) else {
            if direction == .older, followingSource(for: .latest) == .publicProfile { throw XProjectsFollowingError.noOlderPosts }
            throw authorization?.readError ?? .authorizationRequired
        }
        followingBusy = true
        followingFetching = Set(handles)
        refreshing = true
        let task = Task { try await followingRepository.readFollowing(handles, direction: direction, source: source) }
        followingTask = task
        defer {
            followingBusy = false
            followingFetching.removeAll()
            refreshing = false
            followingTask = nil
        }
        do {
            let update = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard !task.isCancelled else { throw CancellationError() }
            followingFailures = followingFailures.filter { !followingFetching.contains($0.key) }
            followingFailures.merge(update.failures) { _, current in current }
            providerID = await followingRepository.providerIdentity()
            restored = true
            if let fresh = update.summary { apply(fresh) }
            return update
        } catch {
            await restore()
            throw error
        }
    }

    private func apply(_ candidate: XProjectsSummary) {
        if let summary, summary.metadata.key.providerID == candidate.metadata.key.providerID,
           summary.metadata.key.revision > candidate.metadata.key.revision ||
           (summary.metadata.key == candidate.metadata.key && summary.metadata.checkedAt >= candidate.metadata.checkedAt) { return }
        summary = candidate
        for account in candidate.accounts {
            if let url = account.profileImageURL {
                profileImageURLs[account.handle.lowercased()] = url
            }
        }
    }
}

struct XProjectsListRequest: Hashable {
    let key: XProjectsCatalogKey
    let query: XProjectsQuery

    /// 同一来源更新目录版本时，仍沿用这个账号/筛选的页窗与锚点。
    var presentationQuery: String { "x-projects:\(key.providerID):\(query.hashValue)" }
}

struct XProjectsDetailContext: Hashable {
    let key: XProjectsCatalogKey
    let repoID: Int64
    let sourceCount: Int
}

/// 侧栏里 X 项目当前对应的一行。多个账号同时被筛选时，没有单独的子分类可高亮。
enum XProjectsSidebarScope: Equatable {
    case all
    case handle(String)
    case multiple
}

/// A generation distinguishes A → B → A and prevents an old completion clearing new loading state.
@MainActor @Observable
final class XProjectsListModel {
    var query = XProjectsQuery()
    private(set) var request: XProjectsListRequest?
    private(set) var rows: [XProjectsRow] = []
    private(set) var matchedTotal = 0
    private(set) var nextOffset: Int?
    private(set) var selected: XProjectsRow?
    private(set) var loading = false
    private(set) var failedRequest: XProjectsListRequest?
    private(set) var appendFailed = false
    private var generation = UUID()
    private var selectionGeneration = 0

    var hasActiveFilters: Bool { query.hasFilters || !query.search.isEmpty }

    /// 工具栏摘要和面包屑共用顺序，取消一项后仍能按目录顺序读出其他选择。
    func filterTitles(accounts: [XProjectsAccount]) -> [String] {
        let handles: [String]
        if let pendingHandle = query.pendingHandle {
            handles = ["@\(pendingHandle)"]
        } else {
            handles = accounts.filter { query.authorIDs.contains($0.id) }.map { "@\($0.handle)" }
        }
        return handles + query.languages.sorted()
    }

    /// 侧栏子分类是单选。`nil` 表示全部关注账号，并保留语言和搜索。
    func selectSidebarAccount(_ handle: String?, accounts: [XProjectsAccount]) {
        var next = query
        next.pendingHandle = nil
        next.authorIDs = []
        if let handle {
            if let account = accounts.first(where: { $0.handle.caseInsensitiveCompare(handle) == .orderedSame }) {
                next.authorIDs = [account.id]
            } else {
                next.pendingHandle = handle
            }
        }
        guard next != query else { return }
        query = next
    }

    /// 关注列表使用用户保存的 handle，目录账号使用 X 返回的大小写。高亮必须对上侧栏那一行。
    func sidebarScope(accounts: [XProjectsAccount], following: [String]) -> XProjectsSidebarScope {
        if let pendingHandle = query.pendingHandle {
            guard let handle = following.first(where: { $0.caseInsensitiveCompare(pendingHandle) == .orderedSame }) else {
                return .multiple
            }
            return .handle(handle)
        }
        if query.authorIDs.isEmpty { return .all }
        guard query.authorIDs.count == 1, let authorID = query.authorIDs.first,
              let account = accounts.first(where: { $0.id == authorID }),
              let handle = following.first(where: { $0.caseInsensitiveCompare(account.handle) == .orderedSame })
        else { return .multiple }
        return .handle(handle)
    }

    /// 目录里出现了原先还没有记录的账号时，把侧栏选择换成真实作者，避免继续停在空结果。
    func adoptAccounts(_ accounts: [XProjectsAccount]) {
        var next = query
        if let pendingHandle = next.pendingHandle,
           let account = accounts.first(where: { $0.handle.caseInsensitiveCompare(pendingHandle) == .orderedSame }) {
            next.pendingHandle = nil
            next.authorIDs = [account.id]
        }
        next.authorIDs.formIntersection(Set(accounts.map(\.id)))
        guard next != query else { return }
        query = next
    }

    /// 移除关注账号后，不能继续用它的空结果挡住其他账号。
    func reconcileFollowing(_ handles: [String], accounts: [XProjectsAccount]) {
        var next = query
        if let pendingHandle = next.pendingHandle,
           !handles.contains(where: { $0.caseInsensitiveCompare(pendingHandle) == .orderedSame }) {
            next.pendingHandle = nil
        }
        if next.authorIDs.count == 1, let authorID = next.authorIDs.first,
           let account = accounts.first(where: { $0.id == authorID }),
           !handles.contains(where: { $0.caseInsensitiveCompare(account.handle) == .orderedSame }) {
            next.authorIDs = []
        }
        guard next != query else { return }
        query = next
    }

    var detailContext: XProjectsDetailContext? {
        guard let selected, let request else { return nil }
        return XProjectsDetailContext(key: request.key, repoID: selected.id, sourceCount: selected.sourceCount)
    }

    func select(_ row: XProjectsRow) {
        selectionGeneration &+= 1
        selected = row
    }

    func update(
        _ requested: XProjectsListRequest, visibleLimit: Int, openFirst: Bool,
        load: (_ limit: Int, _ selectedID: Int64?) async throws -> XProjectsPage?
    ) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        // 同一请求回切时先使旧请求失效，同时保留已有分页窗口。
        if request == requested, failedRequest != requested {
            loading = false
            return
        }
        let previousID = request?.key.providerID == requested.key.providerID ? selected?.id : nil
        let previousSelection = selectionGeneration
        loading = true
        failedRequest = nil
        defer { if generation == token { loading = false } }
        do {
            guard let page = try await load(visibleLimit, nil), isCurrent(token, query: requested.query),
                  page.metadata.key == requested.key else { return }
            var retained = page.rows.first(where: { $0.id == previousID })
            if let previousID, retained == nil {
                retained = try await load(1, previousID)?.rows.first
            }
            guard isCurrent(token, query: requested.query) else { return }
            if previousSelection != selectionGeneration, let id = selected?.id {
                retained = page.rows.first(where: { $0.id == id })
            }
            request = requested
            rows = page.rows
            matchedTotal = page.matchedTotal
            nextOffset = page.nextOffset
            appendFailed = false
            selected = retained ?? (openFirst ? rows.first : nil)
        } catch {
            if isCurrent(token, query: requested.query), !(error is CancellationError) { failedRequest = requested }
        }
    }

    func append(_ requested: XProjectsListRequest, load: (Int) async throws -> XProjectsPage?) async {
        guard !Task.isCancelled, request == requested, draftMatches(requested.query), !loading, let offset = nextOffset else { return }
        let token = generation
        loading = true
        appendFailed = false
        defer { if generation == token { loading = false } }
        do {
            guard let page = try await load(offset), isCurrent(token, query: requested.query), request == requested,
                  page.metadata.key == requested.key, page.offset == offset else { return }
            let existing = Set(rows.map(\.id))
            rows += page.rows.filter { !existing.contains($0.id) }
            nextOffset = page.nextOffset
        } catch {
            if isCurrent(token, query: requested.query), !(error is CancellationError) { appendFailed = true }
        }
    }

    /// 历史范围属于窗口请求，不能写回作者/语言/搜索草稿或被重置筛选清掉。
    private func draftMatches(_ requested: XProjectsQuery) -> Bool {
        var expected = requested
        expected.historyWindow = nil
        return self.query == expected
    }

    private func isCurrent(_ token: UUID, query: XProjectsQuery) -> Bool {
        !Task.isCancelled && generation == token && draftMatches(query)
    }
}
