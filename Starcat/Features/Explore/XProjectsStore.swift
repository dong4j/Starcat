//
// Shared catalog summary and one window's list presentation. Source data
// remains in the repository, separate from user account state.
//

import Foundation
import Observation

@MainActor @Observable
final class XProjectsStore {
    let repository: XProjectsRepository
    private(set) var providerID: String?
    private(set) var summary: XProjectsSummary?
    private(set) var refreshing = false
    private(set) var failed = false
    private var providerGeneration = UUID()
    private var refreshCount = 0

    init(repository: XProjectsRepository) { self.repository = repository }

    /// Sidebar prefetch is cache-only; opening X Projects starts its own conditional validation.
    func restore() async {
        let generation = providerGeneration
        let provider = await repository.providerIdentity()
        guard generation == providerGeneration, !Task.isCancelled else { return }
        if providerID != provider {
            providerID = provider
            summary = nil
        }
        guard let cached = try? await repository.summary(), !Task.isCancelled,
              providerGeneration == generation, cached.metadata.key.providerID == provider else { return }
        apply(cached)
    }

    /// App and public writer share the same refresh so the sidebar and CLI see the same published revision.
    @discardableResult
    func refresh(force: Bool) async throws -> XProjectsSummary {
        await restore()
        try Task.checkCancellation()
        let generation = providerGeneration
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
        providerGeneration = UUID()
        providerID = nil
        summary = nil
        refreshing = false
        failed = false
        refreshCount = 0
        await restore()
    }

    private func apply(_ candidate: XProjectsSummary) {
        if let summary, summary.metadata.key.providerID == candidate.metadata.key.providerID,
           summary.metadata.key.revision > candidate.metadata.key.revision ||
           (summary.metadata.key == candidate.metadata.key && summary.metadata.checkedAt >= candidate.metadata.checkedAt) { return }
        summary = candidate
    }
}

struct XProjectsListRequest: Hashable {
    let key: XProjectsCatalogKey
    let query: XProjectsQuery
}

struct XProjectsDetailContext: Hashable {
    let key: XProjectsCatalogKey
    let repoID: Int64
    let sourceCount: Int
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
    private(set) var presentationID = 0
    private var generation = UUID()
    private var selectionGeneration = 0

    var hasActiveFilters: Bool { query.authorID != nil || query.language != nil || !query.search.isEmpty }

    var detailContext: XProjectsDetailContext? {
        guard let selected, let request else { return nil }
        return XProjectsDetailContext(key: request.key, repoID: selected.id, sourceCount: selected.sourceCount)
    }

    func select(_ row: XProjectsRow) {
        selectionGeneration &+= 1
        selected = row
    }

    func update(
        _ requested: XProjectsListRequest, openFirst: Bool, load: (Int, Int64?) async throws -> XProjectsPage?
    ) async {
        guard !Task.isCancelled else { return }
        if request == requested, !loading, failedRequest != requested { return }
        let token = UUID()
        generation = token
        let isNewPresentation = request?.query != requested.query || request?.key.providerID != requested.key.providerID
        let previousID = request?.key.providerID == requested.key.providerID ? selected?.id : nil
        let previousSelection = selectionGeneration
        loading = true
        failedRequest = nil
        defer { if generation == token { loading = false } }
        do {
            guard let page = try await load(0, nil), isCurrent(token, query: requested.query),
                  page.metadata.key == requested.key else { return }
            var retained = page.rows.first(where: { $0.id == previousID })
            if let previousID, retained == nil {
                retained = try await load(0, previousID)?.rows.first
            }
            guard isCurrent(token, query: requested.query) else { return }
            if previousSelection != selectionGeneration, let id = selected?.id {
                retained = page.rows.first(where: { $0.id == id })
            }
            if isNewPresentation { presentationID &+= 1 }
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
        guard !Task.isCancelled, request == requested, query == requested.query, !loading, let offset = nextOffset else { return }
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

    private func isCurrent(_ token: UUID, query: XProjectsQuery) -> Bool {
        !Task.isCancelled && generation == token && self.query == query
    }
}
