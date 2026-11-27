//
//  ShareAPI.swift
//  Starcat
//
//  分享 API 客户端。
//
//  R-01 v1.2 改造（2026-06-09）：
//  - endpoint `/share` → `/v1/share`（最终路径 `/api/v1/share`）
//  - 响应改 envelope 形态（`schema_version + data: ShareCreateResponse`）
//  - 强制 Bearer Auth（apiKey 字段 + Authorization 头）
//  - 错误统一走 `StarcatEnvelopeNetworkError`（不再用本地化 ShareAPIError）
//
//  R-03.1 修订（2026-06-11）：
//  - baseURL **不再**含 `/api` 后缀（之前的"特殊语义"已删），与 trending/weekly/wiki 对齐
//  - `Sharing.Paths.share = "/api/v1/share"`（绝对路径），由 `AppEndpoints.appendPath` 拼出
//  - 历史 customServiceURL 末尾 `/api` 由 `ThirdPartyService.normalizedBaseURL(_:)`
//    在保存阶段自动剥除，对本 actor 透明
//
//  R-01 P1-3b 修订（2026-06-10）：
//  - sharing-api 后端 JSON tag 全量改 snake_case，与 trending/weekly 风格一致
//  - 本 actor 的 JSONEncoder/JSONDecoder 同步设 .convertToSnakeCase /
//    .convertFromSnakeCase，Swift 端属性名仍用 camelCase（语言习惯）
//
//  2026-06-12 修订（dong4j 发现「点击分享 → 响应解析失败：未能读取数据」）：
//  - **回滚** P1-3b 加上的 `.convertToSnakeCase` / `.convertFromSnakeCase` 策略，
//    改回与 TrendingAPI / WeeklyAPI / WikiAPI 同款做法——「DTO 写显式 CodingKeys，
//    JSONEncoder/JSONDecoder 不开 strategy」。
//  - 之前注释里"strategy 不影响（CodingKeys 优先级更高）"是错的：实际行为是
//    decoder 先用 strategy 把 JSON key `schema_version` 转成 camelCase 的
//    `schemaVersion`，再去容器里按 `CodingKey.stringValue == "schema_version"`
//    查找 → **查不到** → 抛 `DecodingError.keyNotFound("schemaVersion is missing")`，
//    UI 上展示成「响应解析失败：未能读取数据，因为数据丢失。」
//  - TrendingAPI 88 行 / WeeklyAPI 95 行注释里早就警告过这个坑；ShareAPI 这次回归
//    同款规范，避免再次翻车。
//

import Foundation
import CryptoKit

/// 分享 API 客户端。
actor ShareAPI {

    private static let timeout: TimeInterval = 30

    /// 当前 baseURL；通过 `updateBaseURL(_:)` 热更新（设置页改地址后立即生效）。
    /// actor 串行化保证写入与下一次请求构造之间不会撕裂。
    private var baseURL: URL

    /// 当前 API Key（Bearer Token）；通过 `updateAPIKey(_:)` 热更新。
    /// R-01 v1.2 后端强制 Bearer Auth；nil 或空字符串 = 不带 Authorization 头（后端会 401）。
    private var apiKey: String?

    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// 旧版按正文和 PNG hash 保存的临时缓存，仅用于迁入长期记录。
    private let dailyRadarCacheDirectory: URL
    private let dailyRadarShareDirectory: URL
    private var dailyRadarShares: [String: DailyRadarShareResponse] = [:]
    private var dailyRadarShareTasks: [String: Task<DailyRadarShareResponse, Error>] = [:]
    private let repoShareDirectory: URL
    private var repoShares: [String: ShareCreateResponse] = [:]
    private var repoShareTasks: [String: Task<ShareCreateResponse, Error>] = [:]

    /// - Parameters:
    ///   - baseURL: 后端裸 host（**不含** `/api` 后缀，R-03.1 起与其它自建后端对齐）；
    ///     DI 装配处由 `AppDependencies` 注入，用户在设置页改地址后 `updateBaseURL(_:)` 热更新。
    ///   - apiKey: Bearer Token；DI 装配处由 `AppDependencies` 从 `StarcatAPIKeyResolver`
    ///     解析后注入；用户在设置页改 key 后 `updateAPIKey(_:)` 热更新。
    ///   - session: 注入自定义 URLSession（一般用于单测 mock）；为 nil 走默认配置。
    init(
        baseURL: URL,
        apiKey: String? = nil,
        session: URLSession? = nil,
        dailyRadarCacheDirectory: URL? = nil,
        dailyRadarShareDirectory: URL? = nil,
        repoShareDirectory: URL? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        // 已发布的链接属于长期记录，放 Application Support，避免清理网络缓存后重复发布。
        self.repoShareDirectory = repoShareDirectory ??
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Starcat/RepoShares", isDirectory: true)
        self.dailyRadarCacheDirectory = dailyRadarCacheDirectory ??
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Starcat/DailyRadarShares", isDirectory: true)
        self.dailyRadarShareDirectory = dailyRadarShareDirectory ??
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Starcat/DailyRadarShares", isDirectory: true)
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = Self.timeout
            config.timeoutIntervalForResource = Self.timeout
            self.session = URLSession(configuration: config)
        }
        // 2026-06-12：与 TrendingAPI / WeeklyAPI / WikiAPI 同款做法，**不开**
        // `.convertToSnakeCase` / `.convertFromSnakeCase` 策略——`StarcatEnvelope`
        // 顶层走显式 CodingKeys，开了 strategy 反而会与 CodingKeys 冲突，导致
        // `keyNotFound`（详见文件头 2026-06-12 修订注释 + ShareModels.swift 顶部）。
        // snake_case ↔ camelCase 的映射改由各 DTO 的显式 CodingKeys 保证。
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// 热更新 baseURL（用户在设置页改地址后由 `AppDependencies` 推送进来）。
    /// actor 串行化让 URL 切换无需重启 App。
    func updateBaseURL(_ url: URL) {
        self.baseURL = url
        dailyRadarShares.removeAll()
    }

    /// 热更新 API Key（用户在设置页改 key 后由 `AppDependencies` 推送进来）。
    func updateAPIKey(_ key: String?) {
        self.apiKey = key
        dailyRadarShares.removeAll()
    }

    /// 在 AI 工作开始前读取已有链接；服务地址参与身份，不跨自定义后端复用。
    func cachedRepoShare(fullName: String, repositoryID: Int64? = nil) -> ShareCreateResponse? {
        let key = repoShareKey(fullName: fullName, repositoryID: repositoryID)
        if let cached = repoShares[key], cached.isReusable() { return cached }
        let file = repoShareDirectory.appendingPathComponent(key + ".json")
        guard let bytes = try? Data(contentsOf: file),
              let cached = try? decoder.decode(ShareCreateResponse.self, from: bytes),
              cached.isReusable() else {
            repoShares[key] = nil
            return nil
        }
        repoShares[key] = cached
        return cached
    }

    /// 统计数字与摘要语言变化不改变链接身份，已创建的分享始终复用原公开快照。
    private func repoShareKey(fullName: String, repositoryID: Int64?) -> String {
        let repositoryIdentity = repositoryID.map { "github-id:\($0)" } ?? fullName.lowercased()
        let identity = baseURL.absoluteString + "|" + repositoryIdentity
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 复用本地记录并合并同一仓库正在提交的请求，避免多窗口重复发布。
    func shareRepo(request: ShareRepoRequest) async throws -> ShareCreateResponse {
        try await publishRepoShare(request: request, reusesCachedShare: true)
    }

    /// 显式重建公开分享页。
    ///
    /// 该路径必须绕过本地缓存并覆盖同一仓库身份下的长期记录；旧公开 URL 仍由服务端保留。
    /// 并发调用若已有同仓请求在途，则复用在途请求，避免一次点击产生多个远端快照。
    func recreateRepoShare(request: ShareRepoRequest) async throws -> ShareCreateResponse {
        try await publishRepoShare(request: request, reusesCachedShare: false)
    }

    private func publishRepoShare(
        request: ShareRepoRequest,
        reusesCachedShare: Bool
    ) async throws -> ShareCreateResponse {
        if reusesCachedShare,
           let cached = cachedRepoShare(fullName: request.repo.fullName, repositoryID: request.repo.repositoryID) {
            return cached
        }
        let key = repoShareKey(fullName: request.repo.fullName, repositoryID: request.repo.repositoryID)
        if let pending = repoShareTasks[key] { return try await pending.value }
        let serviceURL = baseURL
        let credential = apiKey
        let pending = Task {
            try await self.createRepoShare(request: request, serviceURL: serviceURL, credential: credential)
        }
        repoShareTasks[key] = pending
        defer { repoShareTasks[key] = nil }
        let result = try await withTaskCancellationHandler {
            try await pending.value
        } onCancel: {
            pending.cancel()
        }
        repoShares[key] = result
        do {
            try FileManager.default.createDirectory(at: repoShareDirectory, withIntermediateDirectories: true)
            try encoder.encode(result).write(to: repoShareDirectory.appendingPathComponent(key + ".json"), options: .atomic)
        } catch {
            // 服务端已经发布成功，保留可复制结果；记录落盘失败，避免静默冒充跨重启可恢复。
            AppLog.network.error("Repo share record persistence failed: \(error.localizedDescription, privacy: .public)")
        }
        return result
    }

    /// 创建分享链接。
    ///
    /// 网络错误统一抛 `StarcatEnvelopeNetworkError`（详见 StarcatEnvelope.swift）。
    /// 401 时 `error.isUnauthorized == true`，UI 应引导用户去设置页检查 API Key。
    private func createRepoShare(request: ShareRepoRequest, serviceURL: URL, credential: String?) async throws -> ShareCreateResponse {
        let url = AppEndpoints.appendPath(AppEndpoints.Sharing.Paths.share, to: serviceURL)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Starcat/1.0", forHTTPHeaderField: "User-Agent")

        // R-01 v1.2：后端强制 Bearer Auth；apiKey 为 nil/空时不发头（后端会 401）。
        if let key = credential, !key.isEmpty {
            urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        StarcatGatewayRouting.applyServiceHeader(to: &urlRequest, service: .sharing)

        do {
            urlRequest.httpBody = try encoder.encode(request)
        } catch {
            throw StarcatEnvelopeNetworkError.decoding(error)
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await DiagnosticHTTP.data(for: urlRequest, using: session, service: "sharing")
        } catch {
            throw StarcatEnvelopeNetworkError.transport(error)
        }

        // envelope 解码 + 错误识别一气呵成（schema_version warning / 401 / 4xx / 5xx 都在内部处理）
        return try StarcatEnvelopeDecoder.decode(
            ShareCreateResponse.self,
            data: data,
            response: response,
            decoder: decoder
        )
    }

    /// 阅读页只按稳定身份查询，不生成封面、不联网；新版本、语言和服务各自保存链接。
    func cachedDailyRadarShare(reportID: String, language: String, revision: String) -> DailyRadarShareResponse? {
        let key = dailyRadarShareKey(reportID: reportID, language: language, revision: revision)
        if let cached = dailyRadarShares[key] { return cached }
        let file = dailyRadarShareDirectory.appendingPathComponent(key + ".json")
        guard let cached = readDailyRadarShare(at: file) else { return nil }
        dailyRadarShares[key] = cached
        return cached
    }

    /// 仅业务上的未发布允许创建。旧服务的路由错误、鉴权失败和超时都继续抛给调用方。
    func lookupDailyRadarShare(reportID: String, language: String, revision: String) async throws -> DailyRadarShareResponse? {
        let cacheKey = dailyRadarShareKey(reportID: reportID, language: language, revision: revision)
        let endpoint = AppEndpoints.appendPath(AppEndpoints.Sharing.Paths.dailyRadarShares, to: baseURL)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw StarcatEnvelopeNetworkError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "report_id", value: reportID),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "revision", value: revision),
        ]
        // Go 按表单规则解析 query，未转义的加号会被解释为空格。
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw StarcatEnvelopeNetworkError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        StarcatGatewayRouting.applyServiceHeader(to: &request, service: .sharing)
        let (data, response) = try await DiagnosticHTTP.data(for: request, using: session, service: "sharing")
        if (response as? HTTPURLResponse)?.statusCode == 404,
           let envelope = try? decoder.decode(StarcatErrorEnvelope.self, from: data),
           envelope.error.code == "DAILY_RADAR_SHARE_NOT_FOUND" {
            return nil
        }
        let found = try StarcatEnvelopeDecoder.decode(
            DailyRadarShareResponse.self, data: data, response: response, decoder: decoder
        ).validated()
        persistDailyRadarShare(found, key: cacheKey)
        return found
    }

    /// 旧文件只有响应，无法反查报告身份；仅在确有旧记录时才需要重建旧 hash。
    func hasLegacyDailyRadarShares() -> Bool {
        let files = try? FileManager.default.contentsOfDirectory(
            at: dailyRadarCacheDirectory, includingPropertiesForKeys: nil
        )
        return files?.contains { $0.pathExtension == "json" } == true
    }

    /// 旧版缓存按原快照和封面精确匹配，迁入成功后删除旧文件，全程不重新发布。
    func cachedDailyRadarShare(request: DailyRadarShareRequest, heroPNG: Data) -> DailyRadarShareResponse? {
        let report = request.report
        if let cached = cachedDailyRadarShare(reportID: report.id, language: report.language, revision: report.revision) {
            return cached
        }
        let canonicalEncoder = JSONEncoder()
        canonicalEncoder.outputFormatting = [.sortedKeys]
        guard let snapshot = try? canonicalEncoder.encode(request) else { return nil }
        let identity = [
            baseURL.absoluteString,
            SHA256.hash(data: snapshot).map { String(format: "%02x", $0) }.joined(),
            SHA256.hash(data: heroPNG).map { String(format: "%02x", $0) }.joined()
        ].joined(separator: "|")
        let legacyKey = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacyFile = dailyRadarCacheDirectory.appendingPathComponent(legacyKey + ".json")
        guard let cached = readDailyRadarShare(at: legacyFile) else { return nil }
        let key = dailyRadarShareKey(reportID: report.id, language: report.language, revision: report.revision)
        if persistDailyRadarShare(cached, key: key) {
            try? FileManager.default.removeItem(at: legacyFile)
        }
        return cached
    }

    /// 身份与服务端唯一约束一致；封面绘制升级不影响已有链接。
    private func dailyRadarShareKey(reportID: String, language: String, revision: String) -> String {
        let identity = [baseURL.absoluteString, reportID, language, revision].joined(separator: "|")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func readDailyRadarShare(at file: URL) -> DailyRadarShareResponse? {
        guard let bytes = try? Data(contentsOf: file) else { return nil }
        return try? decoder.decode(DailyRadarShareResponse.self, from: bytes).validated()
    }

    /// 只记录公开响应；落盘失败仍保留可复制的链接，并留下诊断而不是静默丢失重启恢复能力。
    @discardableResult
    private func persistDailyRadarShare(_ response: DailyRadarShareResponse, key: String) -> Bool {
        dailyRadarShares[key] = response
        do {
            try FileManager.default.createDirectory(at: dailyRadarShareDirectory, withIntermediateDirectories: true)
            try encoder.encode(response).write(
                to: dailyRadarShareDirectory.appendingPathComponent(key + ".json"), options: .atomic
            )
            return true
        } catch {
            AppLog.network.error("Daily Radar share record persistence failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 已发布的同一报告版本始终复用原快照；新发布才编码正文并上传 PNG。
    ///
    /// actor 在 await 期间允许重入，所以运行中请求也按相同身份合并；Sheet 关闭不会取消另一位
    /// 等待者的网络请求。服务地址在 await 前参与身份，完成后不会写进另一服务的记录。
    func shareDailyRadar(request: DailyRadarShareRequest, heroPNG: Data) async throws -> DailyRadarShareResponse {
        if let cached = cachedDailyRadarShare(request: request, heroPNG: heroPNG) { return cached }
        let report = request.report
        let cacheKey = dailyRadarShareKey(reportID: report.id, language: report.language, revision: report.revision)
        if let pending = dailyRadarShareTasks[cacheKey] { return try await pending.value }
        let canonicalEncoder = JSONEncoder()
        canonicalEncoder.outputFormatting = [.sortedKeys]
        let snapshot = try canonicalEncoder.encode(request)
        let boundary = "StarcatDailyRadar-" + UUID().uuidString
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"request\"\r\nContent-Type: application/json\r\n\r\n".utf8))
        body.append(snapshot)
        body.append(Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"hero\"; filename=\"hero.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
        body.append(heroPNG)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        guard heroPNG.count <= 3_145_728, body.count <= 5_242_880 else { throw DailyRadarShareError.tooLarge }
        var upload = URLRequest(url: AppEndpoints.appendPath(AppEndpoints.Sharing.Paths.dailyRadarShares, to: baseURL))
        upload.httpMethod = "POST"
        upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        upload.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            upload.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        StarcatGatewayRouting.applyServiceHeader(to: &upload, service: .sharing)
        upload.httpBody = body
        let pending = Task {
            let (data, response) = try await DiagnosticHTTP.data(for: upload, using: session, service: "sharing")
            return try StarcatEnvelopeDecoder.decode(
                DailyRadarShareResponse.self, data: data, response: response, decoder: decoder
            ).validated()
        }
        dailyRadarShareTasks[cacheKey] = pending
        defer { dailyRadarShareTasks[cacheKey] = nil }
        let result = try await pending.value
        persistDailyRadarShare(result, key: cacheKey)
        return result
    }
}
