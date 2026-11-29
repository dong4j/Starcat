//
//  Gist 的账号作用域与读写用例。主窗口和公共工具共享这一层。
//

import Foundation
import Observation

/// 所有网络请求携带不可更换的凭据和缓存代次。账号切换先停止旧操作，
/// 再切换活跃数据库，避免旧任务将「读取当前 writer」误用成新账号的缓存。
@MainActor
@Observable
final class GistService {
    private(set) var scopeRevision: UInt64 = 0
    private(set) var isChangingAccount = false
    private(set) var cacheRevision: UInt64 = 0
    private(set) var fileCacheRevision: UInt64 = 0

    let api: GistAPI
    private let database: any DatabaseManaging
    private let credential: () -> GistCredential?
    private var verifiedIdentity: (GistCredential, GistIdentity)?

    private struct Request {
        let cancel: () -> Void
        let wait: () async -> Void
    }
    private var requests: [UUID: Request] = [:]
    private var isMutating = false
    private var isWriting = false
    private var mutationRevision: UInt64 = 0

    struct Context: Sendable {
        let credential: GistCredential
        let cache: GistCache
        let scopeRevision: UInt64
    }

    init(database: any DatabaseManaging, api: GistAPI, credential: @escaping () -> GistCredential?) {
        self.database = database
        self.api = api
        self.credential = credential
    }

    func prepareForAccountChange() async {
        isChangingAccount = true
        scopeRevision &+= 1
        verifiedIdentity = nil
        let active = Array(requests.values)
        for request in active { request.cancel() }
        for request in active { await request.wait() }
    }

    func finishAccountChange(succeeded: Bool) {
        isChangingAccount = !succeeded
    }

    func isPAT() -> Bool { credential()?.isPAT == true }
    func owns(_ document: GistDocument) -> Bool {
        guard let accountID = database.currentUserId else { return false }
        return !isChangingAccount && credential()?.accountID == accountID && document.owner?.id == accountID
    }

    func permission() async throws -> GistPermission {
        try await request { context in
            let identity = try await self.identity(context)
            return identity.permission(for: context.credential)
        }
    }

    /// 只读本地成员数。未登录由调用方显示 0；不发网络请求，也不因同步未完成而留空。
    func cachedCount(_ collection: GistCollection) async throws -> Int {
        try await local { context in try await context.cache.count(collection) }
    }

    func cachedPage(_ collection: GistCollection, query: String = "", offset: Int = 0, limit: Int = 50,
                    publicOnly: Bool = false, newestFirst: Bool = true) async throws -> GistCachePage {
        try await local { context in
            try await context.cache.page(collection: collection, query: query, offset: offset, limit: limit,
                                         publicOnly: publicOnly, newestFirst: newestFirst)
        }
    }

    func cachedDetail(_ id: GistID) async throws -> GistCachedDetail? {
        try await local { context in try await context.cache.detail(id) }
    }

    func cachedFile(_ name: String, in document: GistDocument) async throws -> String? {
        let id = try GistID(document.id)
        return try await local { context in try await context.cache.file(id, name: name, document: document) }
    }

    func cachedStarred(_ id: GistID) async throws -> Bool {
        try await local { context in try await context.cache.isStarred(id) }
    }

    /// 远端和屏幕分页保持独立。只有最后一页成功且账号未变化才更新覆盖时间并删失效成员。
    func refresh(_ collection: GistCollection) async throws {
        try await mutate(changesContent: false) { context in
            let syncID = UUID()
            var page = 1
            while true {
                try self.validate(context)
                let response = try await self.api.list(collection, page: page, credential: context.credential)
                try self.validate(context)
                let records = collection == .mine
                    ? response.documents.filter { $0.owner?.id == context.credential.accountID }
                    : response.documents
                try await self.persist(context) { try await context.cache.acceptPage(records, collection: collection, syncID: syncID) }
                guard let next = response.next else { break }
                page = next
            }
            try await self.persist(context) { try await context.cache.finishRefresh(collection, syncID: syncID) }
        }
    }

    func detail(_ id: GistID) async throws -> GistDocument {
        try await request { context in
            let revision = try self.beginContentRead()
            try await self.requireAccess(context)
            let document = try await self.api.detail(id, credential: context.credential)
            try self.validateRead(context, mutation: revision)
            try await self.persist(context) { try await context.cache.saveDetail(document) }
            try self.validateRead(context, mutation: revision)
            return document.metadata
        }
    }

    /// 完整正文优先从磁盘读取；远端 fetch 必须绑定调用方当前展示的文件版本。
    func file(_ name: String, in document: GistDocument) async throws -> String {
        let id = try GistID(document.id)
        guard let file = document.files[name] else { throw GistError.fileUnavailable }
        return try await request { context in
            let revision = try self.beginContentRead()
            if let cached = try await context.cache.file(id, name: name, document: document) {
                try self.validateRead(context, mutation: revision)
                return cached
            }
            try self.validateRead(context, mutation: revision)
            try await self.requireAccess(context)
            let text = try await self.api.fileText(file, id: id)
            try self.validateRead(context, mutation: revision)
            try await self.persist(context, notify: false) {
                try await context.cache.saveFile(text, named: name, for: document)
            }
            self.fileCacheRevision &+= 1
            return text
        }
    }

    /// 远端操作可被调用方取消，也可在切号时统一取消并等待退出。
    func request<Result: Sendable>(
        _ operation: @escaping @MainActor (Context) async throws -> Result
    ) async throws -> Result {
        let context = try makeContext()
        let id = UUID()
        let task = Task { @MainActor in
            try await self.local(context: context, operation)
        }
        requests[id] = Request(cancel: { task.cancel() }, wait: { _ = await task.result })
        defer { requests[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 同步和写入互斥，以保证一次完整刷新不会移除刚确认的新增记录。
    func mutate<Result: Sendable>(
        changesContent: Bool = true,
        _ operation: @escaping @MainActor (Context) async throws -> Result
    ) async throws -> Result {
        try await request { context in
            guard !self.isMutating else { throw GistError.busy }
            self.isMutating = true
            self.isWriting = changesContent
            if changesContent { self.mutationRevision &+= 1 }
            defer {
                self.isMutating = false
                self.isWriting = false
            }
            try await self.requireAccess(context)
            return try await operation(context)
        }
    }

    func requireAccess(_ context: Context) async throws {
        let identity = try await identity(context)
        try validate(context)
        guard identity.permission(for: context.credential) != .missingScope else { throw GistError.missingScope }
    }

    func validate(_ context: Context) throws {
        try Task.checkCancellation()
        guard !isChangingAccount, scopeRevision == context.scopeRevision,
              database.currentUserId == context.credential.accountID, credential() == context.credential
        else { throw GistError.accountChanged }
    }

    func persist(_ context: Context, notify: Bool = true, _ write: () async throws -> Void) async throws {
        try validate(context)
        try await write()
        try validate(context)
        if notify { cacheRevision &+= 1 }
    }

    private func makeContext() throws -> Context {
        guard !isChangingAccount else { throw GistError.accountChanged }
        guard let credential = credential() else { throw GistError.notSignedIn }
        guard database.currentUserId == credential.accountID else { throw GistError.accountChanged }
        return Context(credential: credential, cache: GistCache(writer: database.writer), scopeRevision: scopeRevision)
    }

    private func local<Result: Sendable>(
        context: Context? = nil, _ operation: (Context) async throws -> Result
    ) async throws -> Result {
        let context = try context ?? makeContext()
        do {
            try validate(context)
            let result = try await operation(context)
            try validate(context)
            return result
        } catch let error as GistError {
            if error == .expired { verifiedIdentity = nil }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GistError.localStorage
        }
    }

    private func identity(_ context: Context) async throws -> GistIdentity {
        if let (credential, identity) = verifiedIdentity, credential == context.credential { return identity }
        let identity = try await api.identity(context.credential)
        try validate(context)
        verifiedIdentity = (context.credential, identity)
        return identity
    }

    private func beginContentRead() throws -> UInt64 {
        guard !isWriting else { throw GistError.busy }
        return mutationRevision
    }

    private func validateRead(_ context: Context, mutation: UInt64) throws {
        try validate(context)
        guard mutation == mutationRevision, !isWriting else { throw GistError.busy }
    }
}
