//
//  SubscriptionManager.swift
//  Starcat
//
//  StoreKit 2 订阅协调器。
//

import Foundation
import Observation
import StoreKit

/// StoreKit 2 订阅协调器。
///
/// 设计边界：
/// - 本类是 Pro 订阅状态唯一真相源，业务代码不得直接遍历 `Transaction.currentEntitlements`；
/// - AppSettings 只保留 `isProUser` 只读镜像，便于头像徽章等轻量 UI 继续工作；
/// - v1 不做 App Store Server API 校验，原因记录在
///   `docs/2-产品/需求讨论/正式方案/StoreKit订阅实施决策记录.md`。后续如果服务端要按订阅放行自建 AI 代理，
///   可在本类刷新后追加远端同步，不需要改业务门控。
@MainActor
@Observable
final class SubscriptionManager: ProEntitlementProviding {

    private let productIDs: [String]
    private let settings: AppSettings
    private let readCurrentEntitlement: (@MainActor () async -> ProEntitlement)?
    private var updatesTask: Task<Void, Never>?
    private var productsLoadTask: Task<Void, Never>?
    @ObservationIgnored private var entitlementRefreshTask: Task<Void, Never>?
    #if DEBUG
    @ObservationIgnored private var debugProEnabled = false
    #endif

    private(set) var products: [Product] = []
    private(set) var entitlement: ProEntitlement = .inactive {
        didSet {
            settings.updateProEntitlementMirror(isPro: entitlement.isActive)
            if oldValue != entitlement {
                onEntitlementDidChange?()
            }
        }
    }
    private(set) var isLoadingProducts: Bool = false
    /// 正在购买的商品 ID；为 nil 表示当前没有进行中的购买。
    /// UI 应用这个字段做「只让被点的那一行转圈」，不要再用全局 Bool 让三行同时 busy。
    private(set) var purchasingProductID: String?
    private(set) var isRestoring: Bool = false
    private(set) var lastErrorMessage: String?

    /// 是否有任意 StoreKit 购买进行中（Paywall 禁用入口等仍可用）。
    var isPurchasing: Bool { purchasingProductID != nil }

    /// 权益变化回调（AppDependencies 注入）。StoreKit 异步刷新完成后需重启 MCP 等 Pro 门控服务。
    var onEntitlementDidChange: (@MainActor () -> Void)?

    init(
        settings: AppSettings,
        productIDs: [String] = ProProductID.allIDs,
        startTransactionListener: Bool = true,
        readCurrentEntitlement: (@MainActor () async -> ProEntitlement)? = nil
    ) {
        self.settings = settings
        self.productIDs = productIDs
        self.readCurrentEntitlement = readCurrentEntitlement

        if TestEnvironment.isRunning {
            if readCurrentEntitlement == nil {
                entitlement = .testEnvironment
                settings.updateProEntitlementMirror(isPro: true)
            }
            return
        }

        #if DEBUG
        if DebugFlags.debugProOverride {
            applyDebugProOverride(active: true)
        }
        #endif

        if startTransactionListener {
            start()
        }
    }

    /// 启动订阅监听与首轮权益刷新。
    ///
    /// AppDependencies 构造期调用即可；内部幂等，避免 Settings scene 重建时重复监听。
    /// 注意这里故意不加载商品列表：Xcode 的 StoreKit Testing session 由 Launch 注入，
    /// App 刚初始化时过早调用 `Product.products(for:)` 偶发返回空数组。商品元数据只在
    /// Pro 设置页 / Paywall 真正需要展示购买入口时加载。
    func start() {
        guard updatesTask == nil, !TestEnvironment.isRunning else { return }
        updatesTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshEntitlements()
            await self.listenForTransactionUpdates()
        }
    }

    /// 从 App Store / `.storekit` 读取商品元数据。
    ///
    /// 价格、币种、订阅周期均以 StoreKit 返回为准；Connect 后台调整价格后，代码无需改。
    func loadProducts() async {
        guard !TestEnvironment.isRunning else { return }
        if let productsLoadTask {
            await productsLoadTask.value
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoadProductsWithRetry()
        }
        productsLoadTask = task
        await task.value
        productsLoadTask = nil
    }

    private func performLoadProductsWithRetry() async {
        isLoadingProducts = true
        defer { isLoadingProducts = false }

        if await loadProductsOnce(attempt: 1) {
            return
        }

        // StoreKit Testing session 由 Xcode launch 注入。若首次返回空数组，短暂等待后
        // 再试一次；只重试空结果，不掩盖真实 StoreKit 错误。
        try? await Task.sleep(for: .milliseconds(800))
        _ = await loadProductsOnce(attempt: 2)
    }

    @discardableResult
    private func loadProductsOnce(attempt: Int) async -> Bool {
        let diagnostic = DiagnosticOperation(category: "subscription", name: "products",
            fields: ["attempt": .integer(attempt)])
        do {
            let loaded = try await Product.products(for: productIDs)
            products = loaded.sorted {
                ProProductID.sortOrder(for: $0.id) < ProProductID.sortOrder(for: $1.id)
            }
            if products.isEmpty {
                diagnostic.finish(.partial, fields: ["itemCount": .integer(0)])
                lastErrorMessage = SubscriptionError.productsUnavailable.localizedDescription
                let bundleID = Bundle.main.bundleIdentifier ?? "<missing>"
                let ids = productIDs.joined(separator: ",")
                AppLog.general.error("[subscription] StoreKit returned no products. attempt=\(attempt, privacy: .public), bundle=\(bundleID, privacy: .public), distribution=\(DistributionChannel.current.rawValue, privacy: .public), requestedIDs=\(ids, privacy: .public)")
                return false
            } else {
                diagnostic.finish(fields: ["itemCount": .integer(products.count)])
                lastErrorMessage = nil
                let ids = products.map(\.id).joined(separator: ",")
                AppLog.general.info("[subscription] loaded StoreKit products. attempt=\(attempt, privacy: .public), ids=\(ids, privacy: .public)")
                return true
            }
        } catch {
            diagnostic.finish(.failed, error: error)
            lastErrorMessage = SubscriptionError.unknown(error.localizedDescription).localizedDescription
            let bundleID = Bundle.main.bundleIdentifier ?? "<missing>"
            let ids = productIDs.joined(separator: ",")
            AppLog.general.error("[subscription] loadProducts failed. attempt=\(attempt, privacy: .public), bundle=\(bundleID, privacy: .public), distribution=\(DistributionChannel.current.rawValue, privacy: .public), requestedIDs=\(ids, privacy: .public), error=\(error.localizedDescription, privacy: .public)")
            return true
        }
    }

    /// 购买指定商品。返回 true 表示购买已验证并激活权益。
    @discardableResult
    func purchase(_ product: Product) async -> Bool {
        guard !TestEnvironment.isRunning else {
            entitlement = .testEnvironment
            return true
        }
        purchasingProductID = product.id
        // 不记录交易、收据或账号标识；结果仅反映现有 StoreKit 调用。
        let diagnostic = DiagnosticOperation(category: "subscription", name: "purchase")
        defer { purchasingProductID = nil }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try verifiedTransaction(from: verification)
                await transaction.finish()
                await DiagnosticContext.$current.withValue(diagnostic) { await refreshEntitlements() }
                diagnostic.finish(fields: ["entitlementActive": .boolean(entitlement.isActive)])
                lastErrorMessage = nil
                return entitlement.isActive
            case .pending:
                diagnostic.finish(.partial, fields: ["reason": .string("pending")])
                lastErrorMessage = SubscriptionError.purchasePending.localizedDescription
                return false
            case .userCancelled:
                diagnostic.finish(.cancelled)
                lastErrorMessage = SubscriptionError.purchaseCancelled.localizedDescription
                return false
            @unknown default:
                diagnostic.finish(.failed, fields: ["reason": .string("unknownResult")])
                lastErrorMessage = SubscriptionError.unknown("Unknown purchase result").localizedDescription
                return false
            }
        } catch let error as SubscriptionError {
            diagnostic.finish(.failed, error: error)
            lastErrorMessage = error.localizedDescription
            return false
        } catch {
            diagnostic.finish(.failed, error: error)
            lastErrorMessage = SubscriptionError.unknown(error.localizedDescription).localizedDescription
            AppLog.general.error("[subscription] purchase failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// 主动恢复购买。
    ///
    /// `AppStore.sync()` 会触发 StoreKit 与 App Store 同步交易；完成后再读
    /// `currentEntitlements`，保证 UI 状态与最新交易一致。
    func restorePurchases() async {
        guard !TestEnvironment.isRunning else {
            entitlement = .testEnvironment
            return
        }
        isRestoring = true
        let diagnostic = DiagnosticOperation(category: "subscription", name: "restore")
        defer { isRestoring = false }

        do {
            try await AppStore.sync()
            await DiagnosticContext.$current.withValue(diagnostic) { await refreshEntitlements() }
            diagnostic.finish(entitlement.isActive ? .succeeded : .partial,
                fields: ["entitlementActive": .boolean(entitlement.isActive)])
            lastErrorMessage = entitlement.isActive ? nil : SubscriptionError.restoreFailed.localizedDescription
        } catch {
            diagnostic.finish(.failed, error: error)
            lastErrorMessage = SubscriptionError.restoreFailed.localizedDescription
            AppLog.general.error("[subscription] restore failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 购买、恢复和交易更新后的显式刷新必须读到本次调用之后的交易状态。
    func refreshEntitlements() async {
        await entitlementRefreshTask?.value
        await readAndApplyEntitlement()
    }

    /// 开启 iCloud 时先等已有读取。若仍无有效交易，本次确认只发起一次补查。
    func refreshEntitlementsIfNeeded() async {
        await entitlementRefreshTask?.value
        guard !Task.isCancelled, !hasVerifiedStoreKitEntitlement else { return }
        await readAndApplyEntitlement()
    }

    private var hasVerifiedStoreKitEntitlement: Bool {
        entitlement.isActive && entitlement.source == .storeKit && entitlement.verifiedAt != nil
            && (entitlement.expirationDate.map { $0 > .now } ?? true)
    }

    /// 校验任务由订阅管理器持有，关闭设置窗口也能发布结果并唤醒已有的同步。
    private func readAndApplyEntitlement() async {
        if let entitlementRefreshTask {
            await entitlementRefreshTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.entitlementRefreshTask = nil }
            let refreshed = await self.readEntitlement()
            self.applyRefreshedEntitlement(refreshed)
        }
        entitlementRefreshTask = task
        await task.value
    }

    /// 已验证的当前交易还须匹配 Pro 商品 ID，且未撤销、未过期。此处无需加载商品目录。
    private func readEntitlement() async -> ProEntitlement {
        if let readCurrentEntitlement {
            return await readCurrentEntitlement()
        }
        guard !TestEnvironment.isRunning else { return .testEnvironment }

        let diagnostic = DiagnosticOperation(category: "subscription", name: "entitlements")
        var observedCount = 0
        var rejectedCount = 0
        var best: Transaction?
        for await result in Transaction.currentEntitlements {
            observedCount += 1
            guard let transaction = try? verifiedTransaction(from: result),
                  productIDs.contains(transaction.productID),
                  transaction.revocationDate == nil,
                  isTransactionActive(transaction) else { rejectedCount += 1; continue }

            if let current = best {
                if (transaction.expirationDate ?? .distantFuture) > (current.expirationDate ?? .distantFuture) {
                    best = transaction
                }
            } else {
                best = transaction
            }
        }

        let refreshed: ProEntitlement = if let best {
            ProEntitlement(
                isActive: true,
                productID: best.productID,
                expirationDate: best.expirationDate,
                verifiedAt: Date(),
                source: .storeKit
            )
        } else {
            .inactive
        }
        diagnostic.finish(fields: ["entitlementActive": .boolean(refreshed.isActive),
            "itemCount": .integer(observedCount), "rejectedCount": .integer(rejectedCount)])
        return refreshed
    }

    private func applyRefreshedEntitlement(_ refreshed: ProEntitlement) {
        #if DEBUG
        if debugProEnabled, !refreshed.isActive {
            guard entitlement.source != .debugOverride else { return }
            entitlement = ProEntitlement(isActive: true, productID: "debug.starcat.pro", expirationDate: nil,
                                         verifiedAt: Date(), source: .debugOverride)
            return
        }
        #endif
        entitlement = refreshed
    }

    /// 处理系统兑换结果：新系统先验证并完成交易，旧系统在面板关闭后重新读取权益。
    ///
    /// nil 只代表旧系统没有交易返回值，不能据此授予 Pro；所有入口最终都以有效权益为准。
    @MainActor
    func handleOfferCodeRedemptionResult(
        _ result: Result<VerificationResult<Transaction>?, Error>
    ) async -> Bool {
        let diagnostic = DiagnosticOperation(category: "subscription", name: "offerCodeRedemption")
        do {
            if let verification = try result.get() {
                let transaction = try verifiedTransaction(from: verification)
                await transaction.finish()
            }
            await DiagnosticContext.$current.withValue(diagnostic) { await refreshEntitlements() }
            lastErrorMessage = nil
            diagnostic.finish(entitlement.isActive ? .succeeded : .partial,
                fields: ["entitlementActive": .boolean(entitlement.isActive)])
            return entitlement.isActive
        } catch {
            if Self.isUserCancelledOfferCodeError(error) {
                diagnostic.finish(.cancelled)
                lastErrorMessage = nil
            } else {
                diagnostic.finish(.failed, error: error)
                lastErrorMessage = (error as? SubscriptionError ?? .offerCodeRedemptionFailed).localizedDescription
                let systemError = error as NSError
                AppLog.general.error("[subscription] offer code redemption failed: domain=\(systemError.domain, privacy: .public), code=\(systemError.code), error=\(error.localizedDescription, privacy: .public)")
            }
            return false
        }
    }

    private static func isUserCancelledOfferCodeError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let storeKit = error as? StoreKitError, case .userCancelled = storeKit {
            return true
        }
        let systemError = error as NSError
        return (systemError.domain == NSCocoaErrorDomain && systemError.code == NSUserCancelledError)
            || (systemError.domain == SKErrorDomain && systemError.code == SKError.Code.paymentCancelled.rawValue)
    }

    private func listenForTransactionUpdates() async {
        for await result in Transaction.updates {
            do {
                let transaction = try verifiedTransaction(from: result)
                await transaction.finish()
                await refreshEntitlements()
            } catch {
                lastErrorMessage = SubscriptionError.unverifiedTransaction.localizedDescription
                AppLog.general.error("[subscription] transaction update rejected: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func verifiedTransaction(from result: VerificationResult<Transaction>) throws -> Transaction {
        switch result {
        case .verified(let transaction):
            return transaction
        case .unverified(_, let error):
            AppLog.general.error("[subscription] unverified transaction: \(error.localizedDescription, privacy: .public)")
            throw SubscriptionError.unverifiedTransaction
        }
    }

    private func isTransactionActive(_ transaction: Transaction) -> Bool {
        guard transaction.revocationDate == nil else { return false }
        if let expiration = transaction.expirationDate {
            return expiration > Date()
        }
        return true
    }

    #if DEBUG
    /// 有效 StoreKit 权益始终优先。窗口重建也会调用此方法，必须保留已验证交易。
    func applyDebugProOverride(active: Bool) {
        debugProEnabled = active
        guard !hasVerifiedStoreKitEntitlement, entitlement.source != .testEnvironment else { return }
        applyRefreshedEntitlement(.inactive)
    }
    #endif
}
