//
//  RepositoryAccessService.swift
//  Starcat
//
//  Verifies repository identity for the current account and coordinates limited background rechecks.
//

import Foundation

/// Access evidence changes what can go to GitHub. Local notes, history and repository identity
/// survive permission changes, and a missing README or release is only a reason to check the repo.
@MainActor
final class RepositoryAccessService {
    private let repository: any RepoRepositoryProtocol
    private let accountID: @MainActor () -> Int64?
    private let clientForRepository: @MainActor (Repo) async throws -> any GitHubAPIClientProtocol
    private var pendingChecks = Set<Int64>()
    private var activeAccount: Int64?
    private var attempts: [Int64: Date] = [:]

    init(
        repository: any RepoRepositoryProtocol,
        accountID: @escaping @MainActor () -> Int64?,
        clientForRepository: @escaping @MainActor (Repo) async throws -> any GitHubAPIClientProtocol
    ) {
        self.repository = repository
        self.accountID = accountID
        self.clientForRepository = clientForRepository
    }

    /// Select credentials for this account, then make a fresh ID-based request. Only a successful
    /// response for the same ID or a repository-level missing response can change stored evidence.
    func verify(_ repo: Repo) async throws -> Repo {
        guard let user = accountID() else { throw NetworkError.unauthorized }
        scope(to: user)
        let start = Date()
        attempts[repo.id] = start
        let client = try await clientForRepository(repo)
        guard accountID() == user else { throw CancellationError() }

        let dto: GitHubRepoDTO
        do {
            dto = try await client.repo(id: repo.id, owner: repo.owner, name: repo.name)
        } catch {
            guard accountID() == user else { throw CancellationError() }
            try Task.checkCancellation()
            guard Self.isMissing(error) else { throw error }
            let reason = (error as? NetworkError).flatMap { error in
                if case .clientError(let code, _) = error { return String(code) }
                return nil
            } ?? "404"
            try await repository.updateAccessState(repoId: repo.id, state: .unavailable, reason: reason, checkedAt: start)
            var unavailable = repo
            unavailable.accessState = .unavailable
            unavailable.accessReason = reason
            unavailable.accessCheckedAt = ISO8601DateFormatter.shared.string(from: start)
            return try await repository.findById(repo.id) ?? unavailable
        }

        guard accountID() == user else { throw CancellationError() }
        try Task.checkCancellation()
        guard dto.id == repo.id else { throw NetworkError.invalidResponse }
        if let saved = try await repository.recordVerifiedRepository(dto, checkedAt: start) { return saved }

        let stamp = ISO8601DateFormatter.shared.string(from: start)
        var verified = GRDBRepoRepository.repoFromDTO(dto, starredAt: repo.starredAt, cachedAt: stamp, isStarred: repo.isStarred)
        verified.accessCheckedAt = stamp
        return verified
    }

    /// Resolve the current local identity at execution time. Queued work can outlive the snapshot
    /// it was created with, so a stored unavailable state wins over the queued `Repo` value.
    func accessibleRepository(_ repo: Repo) async throws -> Repo {
        let user = accountID()
        if user == nil {
            guard !repo.isPrivate else { throw NetworkError.unauthorized }
            guard repo.accessState == .accessible else { throw NetworkError.notFound }
            return repo
        }
        let current = try await repository.findById(repo.id) ?? repo
        guard accountID() == user else { throw CancellationError() }
        guard current.accessState == .accessible else { throw NetworkError.notFound }
        return current
    }

    func client(for repo: Repo) async throws -> any GitHubAPIClientProtocol {
        let user = accountID()
        let client = try await clientForRepository(repo)
        guard accountID() == user else { throw CancellationError() }
        return client
    }

    /// A short cooldown coalesces missing subresources across consumers without turning a missing
    /// file or tag into a repository-level failure. Explicit rechecks can always run immediately.
    func observeMissing(_ error: Error, for repo: Repo) async {
        guard let user = accountID(), repo.id > 0 else { return }
        switch error {
        case CodeFlowError.branchNotFound, SharedSnapshotError.branchNotFound,
             CodeFlowError.requestFailed(404), SharedSnapshotError.requestFailed(404),
             CodeFlowError.requestFailed(410), SharedSnapshotError.requestFailed(410),
             CodeFlowError.requestFailed(451), SharedSnapshotError.requestFailed(451):
            break
        default:
            guard Self.isMissing(error) else { return }
        }
        let current = (try? await repository.findById(repo.id)) ?? repo
        guard current.accessState == .accessible, accountID() == user else { return }
        scope(to: user)
        guard attempts[repo.id].map({ Date().timeIntervalSince($0) < 300 }) != true else { return }
        _ = try? await verify(current)
    }

    func scheduleChecks(forMissingStars ids: Set<Int64>, account: Int64) {
        guard accountID() == account else { return }
        scope(to: account)
        pendingChecks.formUnion(ids)
    }

    /// The Stars follow-up owns cancellation and bounds requests per run. It also samples known
    /// unavailable rows so a restored repo can recover without requiring a click or a new Star.
    func recheckPending(account: Int64) async {
        guard accountID() == account else { return }
        scope(to: account)
        let due = (try? await repository.repositoriesDueForAccessCheck(
            before: Date().addingTimeInterval(-24 * 3600), limit: 8
        )) ?? []
        guard accountID() == account else { return }
        pendingChecks.formUnion(due.map(\.id))
        let candidates = pendingChecks.sorted().filter {
            attempts[$0].map { Date().timeIntervalSince($0) >= 300 } ?? true
        }.prefix(8)
        for id in candidates {
            guard !Task.isCancelled, accountID() == account else { return }
            guard let repo = try? await repository.findById(id) else {
                pendingChecks.remove(id)
                continue
            }
            guard !Task.isCancelled, accountID() == account else { return }
            do {
                _ = try await verify(repo)
                guard accountID() == account else { return }
                pendingChecks.remove(id)
            } catch {
                // Keep transient failures queued for a future sync. Stop the batch on rate limits.
                if case NetworkError.rateLimited = error { return }
                if case NetworkError.unauthorized = error { return }
            }
        }
    }

    nonisolated static func isMissing(_ error: Error) -> Bool {
        switch error {
        case NetworkError.notFound, NetworkError.clientError(410, _), NetworkError.clientError(451, _):
            return true
        default:
            return false
        }
    }

    private func scope(to user: Int64) {
        guard activeAccount != user else { return }
        activeAccount = user
        attempts.removeAll()
        pendingChecks.removeAll()
    }
}
