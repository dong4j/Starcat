//
//  DiscoveryDetailPresentation.swift
//  Starcat
//
//  探索详情的展示快照与公共资料补齐状态。Hero 可见性和 README 生命周期
//  由宿主分别管理，资料请求不能成为整页展示的前置条件。
//

import Foundation
import Observation

/// 先发布列表快照，再原位补齐资料；请求身份同时区分切仓和同仓重试。
@MainActor
@Observable
final class DiscoveryDetailPresentation {
    var repo: Repo?
    private(set) var metadataFailed = false
    private(set) var metadataRequestID: UUID?

    /// Hero 随选中行更新。正文退场期间仍持有原仓库，不能用它覆盖新选中的标题或计数。
    func heroRepo(for item: DiscoveryRepoDTO, requiresCompleteMetadata: Bool, registry: StarredRegistry) -> Repo {
        if let repo, repo.id == item.repoID { return repo }
        return registry.applyingDisplayState(to: Self.listSnapshot(item, requiresCompleteMetadata: requiresCompleteMetadata))
    }

    /// 正文完成退场后提交快照，同仓推荐保留补齐的字段，普通探索接受列表刷新的字段。
    func present(
        item: DiscoveryRepoDTO,
        requiresCompleteMetadata: Bool,
        registry: StarredRegistry
    ) {
        if requiresCompleteMetadata, let repo, repo.id == item.repoID {
            self.repo = registry.applyingDisplayState(to: repo)
        } else {
            repo = registry.applyingDisplayState(to: Self.listSnapshot(item, requiresCompleteMetadata: requiresCompleteMetadata))
        }
        metadataFailed = false
        metadataRequestID = requiresCompleteMetadata ? UUID() : nil
    }

    private static func listSnapshot(_ item: DiscoveryRepoDTO, requiresCompleteMetadata: Bool) -> Repo {
        var snapshot = item.toEphemeralRepo(isStarred: false)
        // 推荐列表缺少 Issue 计数，先让 Hero 显示未知占位。
        if requiresCompleteMetadata { snapshot.openIssuesCount = nil }
        return snapshot
    }

    /// 仅重试资料，不替换 Hero，也不重载 README 或重播详情切换。
    func retryMetadata() {
        guard repo != nil else { return }
        metadataFailed = false
        metadataRequestID = UUID()
    }

    /// 只允许当前请求发布结果。A → B → A 时仓库 ID 相同也不能接收第一次 A 的回包。
    ///
    /// resolve 仍复用公共资料解析器的缓存、账号检查和持久化规则；
    /// 此处只管理展示，取消不显示错误，失败不清空已有快照。
    func resolveMetadata(
        requestID: UUID,
        registry: StarredRegistry,
        resolve: () async throws -> Repo
    ) async {
        guard metadataRequestID == requestID else { return }
        do {
            let resolved = try await resolve()
            guard !Task.isCancelled, metadataRequestID == requestID else { return }
            repo = registry.applyingDisplayState(to: resolved)
            metadataFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, metadataRequestID == requestID else { return }
            metadataFailed = true
        }
    }
}
