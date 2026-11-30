//
//  主窗口中栏、详情和任务共享的 Gist 展示状态。网络结果须匹配账号、选择和当前文件。
//

import Foundation
import Observation

/// 中栏页边界与右侧选择独立，刷新不丢选中项，换账号时立即清空可见数据。
@MainActor
@Observable
final class GistWorkspace {
    struct ListKey: Equatable, Hashable {
        let scope: UInt64
        let cache: UInt64
        let fileCache: UInt64
        let collection: GistCollection
        let query: String
        let newestFirst: Bool

        func matchesPresentation(of other: Self) -> Bool {
            scope == other.scope && collection == other.collection && query == other.query && newestFirst == other.newestFirst
        }
    }

    struct DetailKey: Equatable {
        let scope: UInt64
        let revision: UInt64
        let id: String?
    }

    struct FileKey: Equatable {
        let detail: DetailKey
        let document: GistDocument?
        let name: String?
    }

    let service: GistService
    var collection: GistCollection = .mine
    var query = ""
    var timeSort: ActivityTimeSort = .newestFirst
    private(set) var rows: [GistDocument] = []
    private(set) var total: Int?
    private(set) var refreshedAt: Date?
    private(set) var hasMore = false
    private(set) var publishedListKey: ListKey?
    private(set) var loadedFirstPage = false
    private(set) var isAppending = false
    private(set) var listError: GistError?
    private(set) var appendError: GistError?
    private(set) var refreshingCollection: GistCollection?
    private(set) var permission: GistPermission?
    private(set) var ownedCount: Int?

    private(set) var selectedID: String?
    private(set) var document: GistDocument?
    private(set) var lastReadAt: Date?
    private(set) var detailError: GistError?
    private(set) var isStarred: Bool?
    private(set) var isWorking = false
    var mutationError: GistError?
    var selectedFileName: String?
    private(set) var fileText: String?
    private(set) var resolvedFile: FileKey?
    private(set) var fileError: GistError?
    private(set) var isDownloading = false

    @ObservationIgnored private var attemptedRefreshes: Set<GistCollection> = []
    @ObservationIgnored private var authorizationRevision: Int?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private var selectionRevision: UInt64 = 0
    private var selectedListDocument: GistDocument?
    private var detailToRevalidate: DetailKey?
    private var isLinkPreview = false
    private var listRequest: UUID?
    private var refreshRequest: UUID?
    private var writeRequest: UUID?

    init(service: GistService) { self.service = service }

    var listKey: ListKey {
        ListKey(scope: service.scopeRevision, cache: service.cacheRevision,
                fileCache: query.isEmpty ? 0 : service.fileCacheRevision, collection: collection,
                query: query, newestFirst: timeSort == .newestFirst)
    }

    var detailKey: DetailKey { DetailKey(scope: service.scopeRevision, revision: selectionRevision, id: selectedID) }
    var fileKey: FileKey { FileKey(detail: detailKey, document: document, name: selectedFileName) }
    var canWrite: Bool { permission != nil && permission != .missingScope && !service.isChangingAccount }

    /// Hero 在选中时即可显示列表元数据，随后原位补齐详情。搜索和翻页替换列表时仍保留这份快照。
    var heroDocument: GistDocument? {
        guard !service.isChangingAccount else { return nil }
        return document ?? selectedListDocument
    }

    func canEdit(_ document: GistDocument) -> Bool {
        canWrite && service.owns(document) && document.truncated != true && document.editRevision != nil
    }

    /// 元数据换版和正文索引更新保留当前滚动容器与已加载页，只有来源或筛选变动才清空。
    var matchesList: Bool {
        publishedListKey?.matchesPresentation(of: listKey) == true
    }

    /// 自动同步只由进入页面或补权触发。查找、排序和分页始终只读 SQLite。
    func activate(credentialRevision: Int) async {
        let scope = service.scopeRevision
        let target = collection
        if authorizationRevision != credentialRevision {
            authorizationRevision = credentialRevision
            attemptedRefreshes.removeAll()
            permission = nil
            listError = nil
        }
        do {
            let grant = try await service.permission()
            guard !Task.isCancelled, scope == service.scopeRevision, target == collection else { return }
            permission = grant
            if grant == .missingScope {
                listError = .missingScope
                return
            }
            // 集合切换不会取消同账号的同步。等待旧集合释放服务后，再检查新集合的缺页。
            if let refreshTask { await refreshTask.value }
            let cached = try await service.cachedPage(target, limit: 1)
            guard !Task.isCancelled, scope == service.scopeRevision, target == collection,
                  !cached.isComplete, attemptedRefreshes.insert(target).inserted
            else { return }
            await refresh(revalidateDetail: false)
        } catch is CancellationError {
        } catch {
            if scope == service.scopeRevision, target == collection { listError = Self.error(error) }
        }
    }

    func refresh(revalidateDetail: Bool = true) async {
        guard refreshingCollection == nil else { return }
        let target = collection
        let scope = service.scopeRevision
        let request = UUID()
        refreshRequest = request
        refreshingCollection = target
        listError = nil
        let task = Task {
            defer {
                if refreshRequest == request {
                    refreshingCollection = nil
                    refreshRequest = nil
                    refreshTask = nil
                }
            }
            do {
                try await service.refresh(target)
                let grant = try await service.permission()
                guard !Task.isCancelled, scope == service.scopeRevision, target == collection else { return }
                permission = grant
                if revalidateDetail { retryDetail() }
            } catch is CancellationError {
                if scope == service.scopeRevision { attemptedRefreshes.remove(target) }
            } catch {
                if scope == service.scopeRevision, target == collection { listError = Self.error(error) }
            }
        }
        refreshTask = task
        await task.value
    }

    func loadList(_ key: ListKey, autoSelect: Bool) async {
        let request = UUID()
        listRequest = request
        isAppending = false
        appendError = nil
        if !matchesList {
            loadedFirstPage = false
            rows = []
            total = nil
            hasMore = false
        }
        do {
            // 新查询取一页；同一查询的缓存更新保留已展示的范围，避免滚动位置跳回首批。
            let limit = max(ListPaginationPolicy.repoCardPageSize, rows.count)
            let page = try await service.cachedPage(
                key.collection, query: key.query, limit: limit, newestFirst: key.newestFirst
            )
            guard !Task.isCancelled, listRequest == request, key == listKey else { return }
            rows = page.items
            total = page.total
            refreshedAt = page.refreshedAt
            hasMore = page.hasMore
            publishedListKey = key
            loadedFirstPage = true
            if key.collection == .mine && key.query.isEmpty { ownedCount = page.total }
            if selectedID == nil, autoSelect, let first = page.items.first { select(first.id) }
        } catch is CancellationError {
        } catch {
            if listRequest == request, key == listKey {
                loadedFirstPage = true
                listError = Self.error(error)
            }
        }
    }

    func append(_ key: ListKey) async {
        guard !isAppending, hasMore, publishedListKey == key, key == listKey else { return }
        let request = listRequest
        isAppending = true
        appendError = nil
        defer { if listRequest == request { isAppending = false } }
        do {
            let page = try await service.cachedPage(
                key.collection, query: key.query, offset: rows.count,
                limit: ListPaginationPolicy.repoCardPageSize, newestFirst: key.newestFirst
            )
            guard !Task.isCancelled, listRequest == request, listKey == key else { return }
            let known = Set(rows.map(\.id))
            rows.append(contentsOf: page.items.filter { !known.contains($0.id) })
            hasMore = page.hasMore
        } catch is CancellationError {
        } catch {
            if listRequest == request, listKey == key { appendError = Self.error(error) }
        }
    }

    func switchCollection(_ target: GistCollection) {
        guard target != collection else { return }
        collection = target
        listError = nil
        if !isLinkPreview { select(nil) }
    }

    /// 同一行已在阅读时只切回集合语义，避免清正文、重跑请求及入场。
    func selectListItem(_ id: String) {
        if selectedID == id {
            isLinkPreview = false
        } else {
            select(id)
        }
    }

    func select(_ id: String?) {
        selectionRevision &+= 1
        detailToRevalidate = nil
        selectedID = id
        selectedListDocument = matchesList ? rows.first { $0.id == id } : nil
        document = nil
        lastReadAt = nil
        detailError = nil
        isStarred = nil
        mutationError = nil
        isLinkPreview = false
        selectedFileName = nil
        clearFile()
    }

    func retryDetail() {
        guard selectedID != nil else { return }
        let priorFile = fileKey
        selectionRevision &+= 1
        detailToRevalidate = detailKey
        if resolvedFile == priorFile { resolvedFile = fileKey }
        detailError = nil
        mutationError = nil
        isDownloading = false
    }

    func loadDetail(_ key: DetailKey) async {
        let isRevalidating = detailToRevalidate == key
        guard key == detailKey, isRevalidating || document == nil,
              let rawID = key.id, let id = try? GistID(rawID) else { return }
        defer {
            if !Task.isCancelled, detailToRevalidate == key { detailToRevalidate = nil }
        }
        do {
            // 刷新集合可能已淘汰旧正文。保留当前右栏快照，等详情请求成功才替换它。
            if document == nil {
                let cached = try await service.cachedDetail(id)
                let starred = try await service.cachedStarred(id)
                guard !Task.isCancelled, key == detailKey else { return }
                if let cached { present(cached.document, at: cached.fetchedAt) }
                isStarred = starred
            }
            let document = try await service.detail(id)
            guard !Task.isCancelled, key == detailKey else { return }
            present(document)
            if !service.owns(document), let checked = try? await service.starStatus(id),
               !Task.isCancelled, key == detailKey { isStarred = checked }
        } catch is CancellationError {
        } catch {
            if key == detailKey {
                let issue = Self.error(error)
                if issue == .unavailable {
                    selectedListDocument = nil
                    document = nil
                    clearFile()
                }
                detailError = issue
            }
        }
    }

    func loadFile(_ key: FileKey, fetch: Bool = false) async {
        guard let name = key.name, let document = key.document, key == fileKey else { return }
        if !fetch, resolvedFile == key { return }
        if fetch { isDownloading = true }
        defer { if key == fileKey { isDownloading = false } }
        fileError = nil
        do {
            let text: String?
            if fetch {
                text = try await service.file(name, in: document)
            } else {
                text = try await service.cachedFile(name, in: document)
            }
            guard !Task.isCancelled, key == fileKey else { return }
            fileText = text
            resolvedFile = key
        } catch is CancellationError {
        } catch {
            if key == fileKey {
                fileError = Self.error(error)
                resolvedFile = key
            }
        }
    }

    func chooseFile(_ name: String) {
        guard name != selectedFileName else { return }
        selectedFileName = name
        clearFile()
    }

    func open(_ input: String) async throws {
        let scope = service.scopeRevision
        let id = try GistID(input)
        let detail = try await service.detail(id)
        let starred = try? await service.starStatus(id)
        try Task.checkCancellation()
        guard scope == service.scopeRevision else { throw GistError.accountChanged }
        select(detail.id)
        isLinkPreview = true
        present(detail)
        isStarred = starred
    }

    func didSave(_ document: GistDocument, created: Bool) {
        let previousFile = created ? nil : selectedFileName
        if created {
            collection = .mine
            query = ""
        }
        select(document.id)
        selectedFileName = previousFile
        present(document)
    }

    func delete(_ document: GistDocument) async {
        await write {
            let id = try GistID(document.id)
            let source = self.listKey
            let index = self.matchesList ? self.rows.firstIndex { $0.id == id.value } : nil
            let neighbours = index.map { index in
                self.rows.dropFirst(index + 1).first?.id ?? self.rows.prefix(index).last?.id
            } ?? nil
            try await self.service.delete(id)
            guard self.selectedID == id.value else { return }
            self.select(source.matchesPresentation(of: self.listKey) ? neighbours : nil)
        }
    }

    func toggleStar(_ document: GistDocument) async {
        await write {
            let id = try GistID(document.id)
            let starred = try await self.service.setStarred(self.isStarred != true, id: id)
            guard self.selectedID == id.value else { return }
            self.isStarred = starred
            if !starred && self.collection == .starred { self.isLinkPreview = true }
        }
    }

    func reset() {
        select(nil)
        collection = .mine
        query = ""
        timeSort = .newestFirst
        rows = []
        total = nil
        refreshedAt = nil
        hasMore = false
        publishedListKey = nil
        loadedFirstPage = false
        permission = nil
        listError = nil
        appendError = nil
        ownedCount = nil
        attemptedRefreshes.removeAll()
        authorizationRevision = nil
        listRequest = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshRequest = nil
        refreshingCollection = nil
        writeRequest = nil
        isWorking = false
    }

    static func error(_ error: any Error) -> GistError { error as? GistError ?? .rejected }

    private func present(_ document: GistDocument, at date: Date = Date()) {
        let name = selectedFileName.flatMap { document.files[$0] == nil ? nil : $0 } ?? document.fileNames.first
        if self.document != document || name != selectedFileName { clearFile() }
        self.document = document
        lastReadAt = date
        selectedFileName = name
    }

    private func clearFile() {
        fileText = nil
        resolvedFile = nil
        fileError = nil
        isDownloading = false
    }

    private func write(_ operation: () async throws -> Void) async {
        guard writeRequest == nil else { return }
        let request = UUID()
        writeRequest = request
        isWorking = true
        mutationError = nil
        defer {
            if writeRequest == request {
                writeRequest = nil
                isWorking = false
            }
        }
        do { try await operation() }
        catch is CancellationError {}
        catch { if writeRequest == request { mutationError = Self.error(error) } }
    }
}
