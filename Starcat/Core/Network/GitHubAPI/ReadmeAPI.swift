//
//  ReadmeAPI.swift
//  Starcat
//
//  README 抓取与缓存协调层（Phase 2 SWR 拆分版）。
//
//  端点：
//  - GET /repos/{owner}/{repo}/readme
//    Accept: application/vnd.github.html  → 直接返回 GitHub 服务端渲染好的 HTML 片段
//
//  Phase 2 关键改动（2026-05-30，见 docs/3-设计/详细设计/readme.md-渲染设计.md §12.2 / §13）：
//  把原 `fetchHTML(for:forceRefresh:)` 拆为：
//  - `cachedReadme(for:)` 纯读本地（不发网络）
//  - `refreshReadme(for:)` 走网络刷新（所有错误包到 `.failed`，不抛出）
//
//  HOM-201 P0-1（2026-06-14）：`cachedReadme(for:)` 由 `(repoId:)` 改为 `(for repo:)`,
//  manage 表（`readmes` PK=`repo_id`）未命中时兜底查 `trending_readmes`（PK=`full_name`）
//  并 promote 到 manage 表 —— 用户在 trending 详情读过 README + star + 切到 manage
//  详情时零网络复用。详见方法注释。
//
//  这样 ViewModel 可以实现 "先读缓存立即 loaded → 判断 softTtl → 后台 fire-and-forget refresh"
//  的 stale-while-revalidate 模式，不再需要 API 层吃下 softTtl 短路。
//
//  refresh 路径详细步骤：
//  1. 读本地缓存（拿 etag / last_modified）
//  2. 带 If-None-Match / If-Modified-Since 发条件请求
//  3. 304 → 仅 touch cached_at，返回 `.notModified(refreshed)`
//     （refreshed.cachedAt 已被更新为现在，便于 UI 显示"刚刚刷新"）
//  4. 200 → upsert 新 HTML，返回 `.updated(readme)`
//  5. 404 → 保留本地旧缓存，按仓库 ID 核验访问状态，返回 `.notFound`
//  6. 边缘：304 + 本地缓存丢失 → 走 `refreshUnconditional` 不带 validator 重拉
//  7. 任何其他错误（transport / decoding / rate limit / 5xx）→ `.failed(error)`
//
//  设计意图：
//  - 选用 GitHub 服务端渲染的 HTML 而非 raw markdown，理由：
//    a) 100% GFM 兼容（任务列表 / 表格 / mermaid 等），客户端零渲染负担
//    b) 减少客户端 markdown 解析器依赖，降低安全攻击面
//    c) GitHub 已把相对图片 URL 处理成绝对 camo CDN URL，WebView 直接显示
//  - `refreshReadme` 不抛错而是返回 enum：让调用方能优雅处理"刷新失败但旧缓存还能用"的场景
//    （SWR 的核心体验：网络挂了也不打扰用户）
//
//  线程模型：调用方可在任意 actor 调用，内部所有 IO 都 async
//

import Foundation

// D-02：README 抓取从直接 `client.getBytes(path: "/repos/...")` 改为业务端点
// `client.readmeHTML(owner:repo:...)`（实现见 ReadmeHTMLAPI.swift），不再需要本文件持有
// path / accept 等底层细节。原 `readmeHTMLAccept` 常量已迁移到 ReadmeHTMLAPI.swift。

/// `refreshReadme` 的返回值。
///
/// 用 enum 而非 throws 是为了让调用方在"刷新失败但旧缓存还能用"时静默回退，
/// 不必把网络错误传到 UI 打扰用户（SWR 模式）。
///
/// HOM-201 P0-3（2026-06-14）：标 `@unchecked Sendable` 是为了让本枚举能放进
/// `Task<ReadmeRefreshResult, Never>`、跨 `ReadmeInflightTracker` actor 边界传递。
/// `.failed(Error)` 让自动 Sendable 推导失败（Error 协议没标 Sendable），但实际
/// 入参都是 `NetworkError` enum / GRDB error 等不可变值类型，跨线程读取安全。
enum ReadmeRefreshResult: @unchecked Sendable {
    /// 200：拿到新 HTML，已 upsert 到本地。
    case updated(Readme)
    /// 304：本地缓存仍有效，cached_at 已 touch（readme.cachedAt 已是最新）。
    case notModified(Readme)
    /// 404：该 repo 没有 README，本地旧缓存（若有）已被删除。
    case notFound
    /// 其他错误（transport / decoding / rate limit / 5xx / Repository 写入失败）。
    /// 调用方应优先复用 `cachedReadme` 拿到的旧值；若没有则展示 error 态。
    case failed(Error)
}

/// README API。
struct ReadmeAPI {

    /// D-02：依赖协议而非具体 actor 类型，便于单测注入 Mock。
    let client: any GitHubAPIClientProtocol
    let repository: ReadmeRepository
    /// W7+ 引入：Trending README 持久化（与 manage 路径独立的 `trending_readmes` 表）。
    /// 用 owner/repo 作 PK，与 manage 的 `repo_id` PK 路径互不污染。
    let trendingRepository: TrendingReadmeRepository
    /// HOM-201 P0-3（2026-06-14）：网络刷新 in-flight 去重器。
    ///
    /// 由 `AppDependencies` 持有单例。同一 `repo.id`（manage 路径）或 `owner/repo`
    /// （trending 路径）并发进入 `refreshReadme(for:)` / `refreshTrendingReadme(...)`
    /// 时，第二个及之后的请求 await 首发 Task 的结果，不再额外打 GitHub。
    /// 详见 `ReadmeInflightTracker.swift` 文件头。
    let inflightTracker: ReadmeInflightTracker

    /// HOM-201 P2-3（2026-06-14）：README 缓存命中 / 刷新结果计数器。
    ///
    /// 在 SWR 状态机的所有终态(cachedHit / refresh-200 / 304 / 404 / failed)
    /// 各埋一次,提供后续优化判断的事实证据(命中率 / 304 占比 / 失败率)。
    /// 进程级,不持久化;由 `AppDependencies` 持有单例。
    /// 详见 `ReadmeMetrics.swift` 文件头。
    let metrics: ReadmeMetrics
    private let repositoryAccess: RepositoryAccessService?

    /// 软过期阈值。
    ///
    /// **Phase 2 后语义变化**：本常量不再被 ReadmeAPI 自身使用，
    /// 而是供 ViewModel 通过 `isWithinSoftTtl(...)` 判断"本次自动加载是否需要后台刷新"。
    /// API 层只暴露能力，不再吃缓存决策。
    ///
    /// 选 6h 的理由：
    /// - 多数仓库 README 一天内不会变化
    /// - 用户主动"刷新"按钮可绕过（ViewModel 层 `forceRefresh: true` 时跳过本判断）
    ///
    /// 暂硬编码，Settings 面板调节留到 P2。
    static let softTtl: TimeInterval = 6 * 3600

    init(
        client: any GitHubAPIClientProtocol,
        repository: ReadmeRepository,
        trendingRepository: TrendingReadmeRepository,
        inflightTracker: ReadmeInflightTracker,
        metrics: ReadmeMetrics,
        repositoryAccess: RepositoryAccessService? = nil
    ) {
        self.client = client
        self.repository = repository
        self.trendingRepository = trendingRepository
        self.inflightTracker = inflightTracker
        self.metrics = metrics
        self.repositoryAccess = repositoryAccess
    }

    // MARK: - Public

    /// 纯读本地缓存，不发网络。
    ///
    /// SWR 模式的"第一阶段"：拿到旧 HTML 立即上屏。
    ///
    /// 只读与这个 GitHub ID 关联的内容。Trending 旧缓存仅有路径，复用路径时无法证明身份。
    func cachedReadme(for repo: Repo) async throws -> Readme? {
        if let manageHit = try await repository.find(repoId: repo.id) {
            let repaired = repairCachedReadmeIfNeeded(manageHit, owner: repo.owner, repo: repo.name)
            if repaired.renderedHtml != manageHit.renderedHtml {
                try? await repository.upsert(repaired)
            }
            // HOM-201 P2-3:manage 表直接命中计入 cachedHit
            await metrics.recordCachedHit()
            return repaired
        }

        return nil
    }

    /// 读缓存时也补跑当前图片与视频 URL 修复规则。
    ///
    /// 仅靠 200/304 刷新路径修复会漏掉 softTtl 内的旧缓存：详情页第一阶段会先把
    /// cached HTML 上屏，若缓存仍新鲜则不会进入网络刷新。这里在 cache hit 边界做一次
    /// cheap rewrite，确保 `.github/README.md` 旧错图与过期视频签名不需要用户手动刷新才恢复。
    private func repairCachedReadmeIfNeeded(_ readme: Readme, owner: String, repo: String) -> Readme {
        guard let html = readme.renderedHtml else { return readme }
        let repairedHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: owner, repo: repo)
        guard repairedHtml != html else { return readme }
        var repaired = readme
        repaired.renderedHtml = repairedHtml
        repaired.size = repairedHtml.utf8.count
        return repaired
    }

    /// 走网络刷新 README HTML 并同步本地缓存。
    ///
    /// 所有错误（含 transport / decoding / rate limit / 5xx / Repository 写入失败）
    /// 都包到 `.failed(error)` 返回，**不抛出**。
    /// 这是为了支持 SWR 模式："刷新失败但旧缓存还能用"时静默回退，不打扰用户。
    ///
    /// 本方法不做 softTtl 短路 —— 调用方应用 `isWithinSoftTtl` 自己判断是否调本方法。
    ///
    /// HOM-201 P0-3（2026-06-14）：外层包了 `ReadmeInflightTracker.dedupeManage` ——
    /// 同 `repo.id` 的并发请求复用首发 Task，返回完全相同的 result。
    /// `refreshReadme` 不区分调用方的 forceRefresh（语义都是带 If-None-Match 条件请求）,
    /// 共享 Task 是安全的；A 期望"refresh 一次"和 B 期望"refresh 一次"等价于两人一起
    /// 等同一次结果。
    ///
    /// - Parameter repo: 目标仓库
    /// - Returns: `ReadmeRefreshResult` —— `.updated` / `.notModified` / `.notFound` / `.failed`
    func refreshReadme(for repo: Repo, requestTimeout: TimeInterval? = nil) async -> ReadmeRefreshResult {
        await inflightTracker.dedupeManage(repoId: repo.id) {
            await self.performRefreshReadme(for: repo, requestTimeout: requestTimeout)
        }
    }

    /// `refreshReadme(for:)` 的真实业务实现，由 `inflightTracker.dedupeManage` 包装调用。
    ///
    /// HOM-201 P2-3:各终态末尾 record metrics(refresh200 / 304 / 404 / failed)。
    /// 调用 `refreshUnconditional` 兜底时不在本方法 record(让兜底自身 record),
    /// 避免一次刷新计入两次。
    private func performRefreshReadme(for repo: Repo, requestTimeout: TimeInterval?) async -> ReadmeRefreshResult {
        let existing: Readme?
        do {
            existing = try await repository.find(repoId: repo.id)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        let raw: BytesResponse
        do {
            raw = try await fetchManageReadme(
                for: repo, markdown: false,
                ifNoneMatch: existing?.etag,
                ifModifiedSince: existing?.lastModified,
                requestTimeout: requestTimeout
            )
        } catch where RepositoryAccessService.isMissing(error) {
            await metrics.recordRefresh404()
            return .notFound
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        // 304 命中 → touch cached_at，并对旧缓存补跑当前 HTML 修复规则。
        if raw.notModified {
            guard let cached = existing else {
                // 极端 case：本地缓存被清掉但服务端仍 304 → 兜底无条件重拉
                // 不在此处 record,refreshUnconditional 自己处理
                AppLog.network.warning("README 304 但本地缓存丢失，无条件重拉 repoId=\(repo.id)")
                return await refreshUnconditional(repo: repo, requestTimeout: requestTimeout)
            }
            let now = Date()
            var refreshed = cached
            refreshed.cachedAt = ISO8601DateFormatter.shared.string(from: now)
            if let html = refreshed.renderedHtml {
                let repairedHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: repo.owner, repo: repo.name)
                if repairedHtml != html {
                    refreshed.renderedHtml = repairedHtml
                    refreshed.size = repairedHtml.utf8.count
                    try? await repository.upsert(refreshed)
                } else {
                    try? await repository.touchCachedAt(repoId: repo.id, at: now)
                }
            } else {
                try? await repository.touchCachedAt(repoId: repo.id, at: now)
            }
            await metrics.recordRefresh304()
            return .notModified(refreshed)
        }

        // 200 → 写新缓存
        // upsert 前统一修复图片路径与 GitHub attachment 视频地址，一次性落库；
        // ReadmeWebView 渲染层不再每次切 repo 重跑正则。
        let html = String(data: raw.data, encoding: .utf8) ?? ""
        let rewrittenHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: repo.owner, repo: repo.name)
        let now = Date()
        let readme = Readme(
            repoId: repo.id,
            renderedHtml: rewrittenHtml,
            etag: raw.etag,
            lastModified: raw.lastModified,
            cachedAt: ISO8601DateFormatter.shared.string(from: now),
            // size 仍按重写后字节数,与 rendered_html 实际占用对齐(后续 LRU 淘汰按 size 判)
            size: rewrittenHtml.utf8.count
        )
        do {
            try await repository.upsert(readme)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }
        await metrics.recordRefresh200()
        return .updated(readme)
    }

    /// 纯读本地 trending README 缓存（SWR 第一阶段：立即上屏）。
    ///
    /// - Parameter fullName: `owner/repo` 格式
    /// - Returns: 缓存命中返回 `Readme`（用 repoId=0 占位以复用 ReadmeViewModel 的 SWR 模板）；
    ///   未命中或读失败返回 nil
    ///
    /// 注意：返回类型仍是 `Readme`（manage 路径的模型），是为了让 `ReadmeViewModel.loadTrending`
    /// 与 `loadInternal` 的 SWR 状态机共用 `LoadState.loaded(html:cachedAt:)` 渲染分支，
    /// `repoId` 这个字段 ViewModel 完全不读，置 0 不影响。
    func cachedTrendingReadme(fullName: String) async -> Readme? {
        do {
            guard let cached = try await trendingRepository.find(fullName: fullName) else {
                return nil
            }
            return Self.bridgeToReadme(cached)
        } catch {
            AppLog.network.warning("Trending README cache read failed for \(fullName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 走网络刷新 Trending README HTML 并同步本地缓存（SWR 第二阶段：后台覆盖）。
    ///
    /// 与 manage 路径的 `refreshReadme(for:)` 行为一致：
    /// - 带本地 `etag` / `last_modified` 做条件请求 → 304 仅 touch cached_at
    /// - 200 → upsert 新 HTML
    /// - 404 → 删本地旧缓存 + 返回 `.notFound`
    /// - 其他错误 → 包到 `.failed(error)` 不抛出（SWR 模式下 ViewModel 层做"刷新失败但缓存还能用"兜底）
    ///
    /// 与 manage 路径的差异：
    /// - 走 `TrendingReadmeRepository`（PK = full_name）而非 `ReadmeRepository`（PK = repo_id）
    /// - 返回 `Readme`（repoId=0 占位）让 ReadmeViewModel 的 SWR 模板能复用
    ///
    /// HOM-201 P0-3（2026-06-14）：外层包了 `ReadmeInflightTracker.dedupeTrending` ——
    /// 同 `owner/repo` 并发请求复用首发 Task。同 manage 路径一样不抛错、所有错误包到
    /// `.failed`，Task value 共享语义安全。
    func refreshTrendingReadme(owner: String, repo: String) async -> ReadmeRefreshResult {
        let fullName = "\(owner)/\(repo)"
        return await inflightTracker.dedupeTrending(fullName: fullName) {
            await self.performRefreshTrendingReadme(owner: owner, repo: repo, fullName: fullName)
        }
    }

    /// `refreshTrendingReadme(...)` 的真实业务实现，由 `inflightTracker.dedupeTrending` 包装调用。
    ///
    /// HOM-201 P2-3:与 `performRefreshReadme` 同款 metrics 埋点;trending 路径 304
    /// 返回的是 `.updated(...)`(因为 cachedAt 已更新),但**实际网络层面**是 304,
    /// 仍 record 为 refresh304 不是 refresh200,与 manage 路径口径一致。
    private func performRefreshTrendingReadme(
        owner: String,
        repo: String,
        fullName: String
    ) async -> ReadmeRefreshResult {

        // 第一步：取本地缓存的 ETag / Last-Modified 做条件请求
        let existing: TrendingReadme?
        do {
            existing = try await trendingRepository.find(fullName: fullName)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        // 第二步：发 HTTP 请求（带 If-None-Match / If-Modified-Since）
        let raw: BytesResponse
        do {
            raw = try await client.readmeHTML(
                owner: owner,
                repo: repo,
                ifNoneMatch: existing?.etag,
                ifModifiedSince: existing?.lastModified
            )
        } catch NetworkError.notFound {
            // GitHub 返回 404 → 该 repo 没有 README；清掉本地旧缓存避免误显示
            if existing != nil {
                try? await trendingRepository.delete(fullName: fullName)
            }
            await metrics.recordRefresh404()
            return .notFound
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        // 第三步：304 → touch cached_at，并对旧缓存补跑当前 HTML 修复规则。
        if raw.notModified {
            guard let cached = existing else {
                // 极端 case：本地缓存被清掉但服务端仍 304 → 兜底无条件重拉
                // 不在此处 record,refreshTrendingUnconditional 自己处理
                AppLog.network.warning("Trending README 304 但本地缓存丢失，无条件重拉 \(fullName, privacy: .public)")
                return await refreshTrendingUnconditional(owner: owner, repo: repo)
            }
            let now = Date()
            var refreshed = cached
            refreshed.cachedAt = ISO8601DateFormatter.shared.string(from: now)
            if let html = refreshed.renderedHtml {
                let repairedHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: owner, repo: repo)
                if repairedHtml != html {
                    refreshed.renderedHtml = repairedHtml
                    refreshed.size = repairedHtml.utf8.count
                    try? await trendingRepository.upsert(refreshed)
                } else {
                    try? await trendingRepository.touchCachedAt(fullName: fullName, at: now)
                }
            } else {
                try? await trendingRepository.touchCachedAt(fullName: fullName, at: now)
            }
            await metrics.recordRefresh304()
            return .updated(Self.bridgeToReadme(refreshed))
        }

        // 第四步：200 → 写新缓存
        // upsert 前统一修复图片与视频资源地址，与 manage 路径对齐。
        let html = String(data: raw.data, encoding: .utf8) ?? ""
        let rewrittenHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: owner, repo: repo)
        let now = Date()
        let record = TrendingReadme(
            fullName: fullName,
            renderedHtml: rewrittenHtml,
            etag: raw.etag,
            lastModified: raw.lastModified,
            cachedAt: ISO8601DateFormatter.shared.string(from: now),
            size: rewrittenHtml.utf8.count
        )
        do {
            try await trendingRepository.upsert(record)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }
        await metrics.recordRefresh200()
        return .updated(Self.bridgeToReadme(record))
    }

    // MARK: - Raw Markdown 按需懒补全（决策 E3，向量索引改进 2026-06-12）

    /// 按需补全 raw Markdown 文本到独立表 `readme_contents`(HOM-201 P2-2)。
    ///
    /// 触发时机：
    /// - 向量索引 / AI 摘要 / AI 标签等需要"纯文本"的下游服务发现 markdown 为 nil 时；
    /// - 后台预拉服务 `SemanticIndexBuilder` 在拉完所有 HTML 后逐个补 Markdown。
    ///
    /// 与 `refreshReadme(for:)` 的关系：
    /// - HTML 路径仍是 WebView 主路径，本方法**不**触碰 `rendered_html` / `etag` / `last_modified`；
    /// - 只在 `readme_contents` 表对应行不存在 / content 为空时发请求；
    ///   已有 Markdown 直接复用，不浪费 API 配额；
    /// - HTML 行不存在时（404 / 第一次访问该 repo）直接 noop 跳过，避免误建孤立 markdown；
    /// - 所有错误包到 `.failed(error)`，不抛出（与 SWR 模式一致）。
    ///
    /// - Returns: `.updated(readme)` 表示落库成功；`.notFound` 表示 GitHub 没有该 README；
    ///   `.notModified` 表示已有 content / HTML 行不存在；`.failed(error)` 网络或落库失败。
    func refreshMarkdownIfNeeded(for repo: Repo, requestTimeout: TimeInterval? = nil) async -> ReadmeRefreshResult {
        await inflightTracker.dedupeMarkdown(repoId: repo.id) {
            await self.performRefreshMarkdownIfNeeded(for: repo, requestTimeout: requestTimeout)
        }
    }

    /// `refreshMarkdownIfNeeded(for:)` 的真实实现，由 `ReadmeInflightTracker` 合并同 repo 并发请求。
    private func performRefreshMarkdownIfNeeded(for repo: Repo, requestTimeout: TimeInterval?) async -> ReadmeRefreshResult {
        let existing: Readme?
        do {
            existing = try await repository.find(repoId: repo.id)
        } catch {
            return .failed(error)
        }

        // 边界:HTML 行不存在(还没抓过)直接跳过,不为孤立 markdown 建行
        guard let cached = existing else {
            return .notModified(Readme(
                repoId: repo.id,
                renderedHtml: nil,
                etag: nil,
                lastModified: nil,
                cachedAt: ISO8601DateFormatter.shared.string(from: Date()),
                size: 0
            ))
        }

        // HOM-201 P2-2:content 拆到独立表后,这里显式查 readme_contents,
        // 非空就 short-circuit;查询失败容错(当作 content 不存在,继续拉)
        let cachedMarkdown = try? await repository.findContent(repoId: repo.id)
        if let cachedMarkdown, !cachedMarkdown.isEmpty {
            return .notModified(cached)
        }

        let raw: BytesResponse
        do {
            raw = try await fetchManageReadme(
                for: repo, markdown: true,
                ifNoneMatch: nil,           // 强制拿原文，不与 HTML 路径共用 ETag
                ifModifiedSince: nil,
                requestTimeout: requestTimeout
            )
        } catch where RepositoryAccessService.isMissing(error) {
            return .notFound
        } catch {
            return .failed(error)
        }

        let markdown = String(data: raw.data, encoding: .utf8) ?? ""
        // 2026-06-13 dong4j 决策：`readme_contents.content` 唯一消费者是机器
        // (向量化 / AI 摘要),HTML 标签 / entity 都是噪声 → 落库前过一遍
        // `ReadmePreprocessor.sanitize(markdown:)`,不截断(截断由消费方按各自的
        // `maxLength` 决定),下游零 strip 开销。详见 `ReadmePreprocessor.swift`
        // 头注释中的 A3 决策修订。
        let sanitized = ReadmePreprocessor.sanitize(markdown: markdown)
        do {
            try await repository.upsertContent(
                repoId: repo.id,
                content: sanitized,
                at: Date()
            )
        } catch {
            return .failed(error)
        }

        return .updated(cached)
    }

    // MARK: - Private

    /// Resolve state just before the request. An unavailable row can still serve local HTML and Markdown.
    private func fetchManageReadme(
        for repo: Repo, markdown: Bool, ifNoneMatch: String?, ifModifiedSince: String?, requestTimeout: TimeInterval?
    ) async throws -> BytesResponse {
        let current = try await repositoryAccess?.accessibleRepository(repo) ?? repo
        guard current.accessState == .accessible else { throw NetworkError.notFound }
        do {
            return try await client.repositoryReadme(
                for: current, markdown: markdown, ifNoneMatch: ifNoneMatch,
                ifModifiedSince: ifModifiedSince, requestTimeout: requestTimeout
            )
        } catch {
            await repositoryAccess?.observeMissing(error, for: current)
            throw error
        }
    }

    /// 不带 validator 的强制刷新（304 但本地缓存丢失时的兜底）。
    /// 所有错误同样包到 `.failed`，保持与 `refreshReadme` 一致的语义。
    private func refreshUnconditional(repo: Repo, requestTimeout: TimeInterval?) async -> ReadmeRefreshResult {
        let raw: BytesResponse
        do {
            raw = try await fetchManageReadme(
                for: repo, markdown: false,
                ifNoneMatch: nil,
                ifModifiedSince: nil,
                requestTimeout: requestTimeout
            )
        } catch where RepositoryAccessService.isMissing(error) {
            await metrics.recordRefresh404()
            return .notFound
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        // HOM-201 P1-2：兜底无条件刷新也 rewrite,与正常 200 分支对齐,避免不同分支
        // 落库内容不一致。
        let html = String(data: raw.data, encoding: .utf8) ?? ""
        let rewrittenHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: repo.owner, repo: repo.name)
        let now = Date()
        let readme = Readme(
            repoId: repo.id,
            renderedHtml: rewrittenHtml,
            etag: raw.etag,
            lastModified: raw.lastModified,
            cachedAt: ISO8601DateFormatter.shared.string(from: now),
            size: rewrittenHtml.utf8.count
        )
        do {
            try await repository.upsert(readme)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }
        await metrics.recordRefresh200()
        return .updated(readme)
    }

    /// Trending README 不带 validator 的强制刷新（304 但本地缓存丢失时的兜底）。
    private func refreshTrendingUnconditional(owner: String, repo: String) async -> ReadmeRefreshResult {
        let fullName = "\(owner)/\(repo)"
        let raw: BytesResponse
        do {
            raw = try await client.readmeHTML(
                owner: owner,
                repo: repo,
                ifNoneMatch: nil,
                ifModifiedSince: nil
            )
        } catch NetworkError.notFound {
            await metrics.recordRefresh404()
            return .notFound
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }

        // HOM-201 P1-2：trending 兜底无条件刷新也 rewrite,与正常 200 分支对齐。
        let html = String(data: raw.data, encoding: .utf8) ?? ""
        let rewrittenHtml = ReadmeAssetURLRewriter.rewrite(in: html, owner: owner, repo: repo)
        let now = Date()
        let record = TrendingReadme(
            fullName: fullName,
            renderedHtml: rewrittenHtml,
            etag: raw.etag,
            lastModified: raw.lastModified,
            cachedAt: ISO8601DateFormatter.shared.string(from: now),
            size: rewrittenHtml.utf8.count
        )
        do {
            try await trendingRepository.upsert(record)
        } catch {
            await metrics.recordRefreshFailed()
            return .failed(error)
        }
        await metrics.recordRefresh200()
        return .updated(Self.bridgeToReadme(record))
    }

    /// 把 trending 路径的 `TrendingReadme` 桥接到 manage 路径的 `Readme`，
    /// 让 ReadmeViewModel 的 SWR 模板（`LoadState.loaded(html:cachedAt:)`）能直接消费。
    ///
    /// 注：repoId 置 0（trending 没真实 GitHub repo id），ViewModel 不读这字段。
    /// trending 链路不缓存原始 markdown(P2-2 拆表后 markdown 走 readme_contents,
    /// trending 路径不参与)。
    private static func bridgeToReadme(_ trending: TrendingReadme) -> Readme {
        Readme(
            repoId: 0,
            renderedHtml: trending.renderedHtml,
            etag: trending.etag,
            lastModified: trending.lastModified,
            cachedAt: trending.cachedAt,
            size: trending.size
        )
    }

    // MARK: - Prefetch（HOM-201 P1-1）

    /// 列表 hover 触发的 README 预拉（manage / active 路径）。
    ///
    /// 设计：
    /// - 命中 softTtl 内的本地缓存 → 直接返回**不发任何请求**，避免 hover 路过批量浪费配额；
    /// - 缓存缺失 / 已过期 → 走 `refreshReadme(for:)`（被 `ReadmeInflightTracker` 去重，
    ///   并发 hover 同一 repo 只发一次 GitHub）。
    /// - 错误静默吞掉（包括读缓存失败、网络失败等）—— 这只是预热，失败不该打扰用户；
    ///   用户真进详情时 `loadInternal` 走正常 SWR 流程会再尝试一次并展示错误。
    ///
    /// **不接受**调用方传 TTL —— 与 ViewModel `loadInternal` 用同一个 `Self.softTtl=6h`，
    /// 保证 prefetch 和"自动加载是否短路网络"两条判定永远对齐，不会出现"prefetch
    /// 走网络 / 详情页又判 fresh 不复用刚拉到的数据"这种内部错位。
    func prefetch(for repo: Repo) async {
        // `try?` 套在返回 Optional 的 throws 调用上会得到 `T??`，先平坦化再 if-let
        let cached: Readme? = (try? await cachedReadme(for: repo)) ?? nil
        if let cached,
           Self.isWithinSoftTtl(cachedAt: cached.cachedAt, now: Date(), softTtl: Self.softTtl) {
            return
        }
        _ = await refreshReadme(for: repo)
    }

    /// 列表 hover 触发的 README 预拉（trending / weekly 路径）。
    ///
    /// 与 `prefetch(for:)` 同套 softTtl 短路语义；trending 路径在 HOM-201 P1-4 之前
    /// 详情页 `loadTrending` 本身不读 softTtl 强制每次走网络，但**本预拉方法**仍按
    /// softTtl 短路 —— 否则 hover trending 列表会批量打 GitHub 304；P1-4 落地后
    /// 详情页也对齐 softTtl，整条路径就完全闭环了。
    func prefetchTrending(owner: String, repo: String) async {
        let fullName = "\(owner)/\(repo)"
        // `try?` 套在返回 Optional 的 throws 调用上会得到 `T??`，先平坦化再 if-let
        let cached: TrendingReadme? = (try? await trendingRepository.find(fullName: fullName)) ?? nil
        if let cached,
           Self.isWithinSoftTtl(cachedAt: cached.cachedAt, now: Date(), softTtl: Self.softTtl) {
            return
        }
        _ = await refreshTrendingReadme(owner: owner, repo: repo)
    }

    // MARK: - 纯逻辑工具（可独立单测）

    /// 判断 `cached_at`（ISO8601 字符串）距 `now` 是否仍在 `softTtl` 内。
    ///
    /// 设计：
    /// - 用半开区间 `<` 判断，恰好等于 softTtl 视为已过期（保守走网络）
    /// - 字符串无法解析 → 返回 false（数据库脏数据 / 未来格式变化时保守失效）
    /// - 时钟漂移导致 cached_at 在未来 → `now - cached_at` 为负数，仍 < softTtl
    ///   → 视为命中（不去打扰 GitHub；用户系统时间错也是用户的事）
    ///
    /// 提取为静态函数是为了无依赖单测（不需要 GitHubAPIClient mock）。
    /// Phase 2 起，本函数由 `ReadmeViewModel` 直接调用决定是否需要后台 refresh。
    static func isWithinSoftTtl(cachedAt: String, now: Date, softTtl: TimeInterval) -> Bool {
        guard let cachedDate = ISO8601DateFormatter.shared.date(from: cachedAt) else {
            return false
        }
        return now.timeIntervalSince(cachedDate) < softTtl
    }

    /// 拉取同仓任意 Markdown 的 GitHub 渲染 HTML，只进会话内存，不写 `readmes` 表。
    ///
    /// 关键约束：默认 README 缓存是 `repo_id` 一对一。语言文件如果 upsert 进去，
    /// 刷新 / SWR / 翻译 / AI 都会把默认 README 污染掉。
    func fetchRenderedRepositoryMarkdown(
        owner: String,
        repo: String,
        path: String,
        ref: String,
        forceRefresh: Bool = false,
        cache: RepositoryMarkdownSessionCache = .shared
    ) async throws -> String {
        let target = RepositoryMarkdownLinkTarget(owner: owner, repo: repo, ref: ref, path: path)
        if !forceRefresh, let cached = await cache.html(for: target.cacheKey) {
            return cached
        }

        let response = try await client.repositoryFileHTML(
            owner: owner,
            repo: repo,
            path: path,
            ref: ref,
            ifNoneMatch: nil,
            requestTimeout: nil
        )
        guard !response.notModified else {
            throw NetworkError.invalidResponse
        }
        guard let html = String(data: response.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !html.isEmpty
        else {
            throw NetworkError.invalidResponse
        }

        let rewritten = ReadmeAssetURLRewriter.rewriteFileAssets(
            in: html, owner: owner, repo: repo, ref: ref, filePath: path
        )
        await cache.store(rewritten, for: target.cacheKey)
        return rewritten
    }
}

/// 同仓 Markdown 的进程内缓存。不落盘，避免和默认 README 表抢 key。
actor RepositoryMarkdownSessionCache {
    static let shared = RepositoryMarkdownSessionCache()

    private var htmlByKey: [String: String] = [:]

    func html(for key: String) -> String? {
        htmlByKey[key]
    }

    func store(_ html: String, for key: String) {
        htmlByKey[key] = html
    }
}
