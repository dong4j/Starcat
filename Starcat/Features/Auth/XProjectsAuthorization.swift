//
// X 授权的窗口生命周期与本机凭据。只有显式读帖才尝试续期。
//

import Foundation
import Observation

/// Owns the browser session and credential on the main actor. Generation checks keep a cancelled
/// or replaced authorization from being saved by a late browser or HTTP callback.
@MainActor @Observable
final class XProjectsAuthorization {
    enum Status: String {
        case unconfigured, disconnected, connecting, enabled, paused, reauthorizationRequired, disconnecting
    }

    private static let clientIDKey = "xProjects.oauth.clientID"
    private static let enabledKey = "xProjects.oauth.readingEnabled"
    private static let reauthorizationKey = "xProjects.oauth.reauthorizationRequired"
    @ObservationIgnored private let api: XProjectsOfficialAPI
    @ObservationIgnored private let browser: any XProjectsAuthorizationSession
    @ObservationIgnored private let keychain: any KeychainManaging
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var exchangeTask: Task<Void, Never>?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var readGeneration = UUID()
    @ObservationIgnored private var restored = false

    private var credential: XProjectsOAuthCredential?
    private(set) var clientID = ""
    private(set) var readingEnabled = false
    private(set) var needsReauthorization = false
    private(set) var isConnecting = false
    private(set) var isDisconnecting = false
    private(set) var error: XProjectsAuthorizationError?

    var hasConnection: Bool { credential != nil }
    var canConnect: Bool { !isConnecting && !isDisconnecting }

    var status: Status {
        if isDisconnecting { return .disconnecting }
        if isConnecting { return .connecting }
        if clientID.isEmpty { return .unconfigured }
        if !hasConnection { return .disconnected }
        if needsReauthorization { return .reauthorizationRequired }
        return readingEnabled ? .enabled : .paused
    }

    init(api: XProjectsOfficialAPI = XProjectsOfficialAPI(),
         browser: any XProjectsAuthorizationSession = XProjectsLoopbackAuthenticationSession(),
         keychain: any KeychainManaging = KeychainManager.shared, defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init) {
        self.api = api
        self.browser = browser
        self.keychain = keychain
        self.defaults = defaults
        self.now = now
    }

    /// Settings, the X workspace and public status reads restore locally, with no browser or HTTP requests.
    func restore() {
        guard !restored else { return }
        restored = true
        clientID = defaults.string(forKey: Self.clientIDKey) ?? ""
        do {
            guard let saved = try keychain.loadXProjectsCredential() else { return }
            let credential = try JSONDecoder().decode(XProjectsOAuthCredential.self, from: Data(saved.utf8))
            self.credential = credential
            clientID = credential.clientID
            needsReauthorization = defaults.bool(forKey: Self.reauthorizationKey)
            readingEnabled = !needsReauthorization && defaults.bool(forKey: Self.enabledKey)
        } catch {
            self.error = .storage
        }
    }

    /// The draft becomes the current Client ID only after X returns tokens and the credential is saved.
    func connect(clientID: String) {
        restore()
        guard canConnect else { return }
        error = nil
        do {
            let attempt = try api.beginAuthorization(clientID: clientID)
            let id = UUID()
            attemptID = id
            isConnecting = true
            try browser.start(attempt) { [weak self] result in
                self?.receive(result, attempt: attempt, id: id)
            }
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(XProjectsOfficialAPI.authorizationTimeout)) }
                catch { return }
                guard let self, self.attemptID == id else { return }
                self.browser.completeCallback(.failure(.expired))
                self.cancel()
                self.error = .expired
            }
        } catch {
            cancel()
            self.error = (error as? XProjectsAuthorizationError) ?? .connection
        }
    }

    func cancel() {
        browser.cancel()
        exchangeTask?.cancel()
        finishAttempt()
    }

    func clearConnectionError() {
        if error != .revokeFailed { error = nil }
    }

    func setReadingEnabled(_ enabled: Bool) {
        guard !enabled || (hasConnection && canConnect && !needsReauthorization) else { return }
        readGeneration = UUID()
        readingEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    /// Report the local result before any revocation failure. The App stops holding tokens even if X is unavailable.
    func disconnect() async {
        guard !isDisconnecting, let credential else { return }
        cancel()
        setReadingEnabled(false)
        error = nil
        do {
            try keychain.deleteXProjectsCredential()
            self.credential = nil
            defaults.set(clientID, forKey: Self.clientIDKey)
            setReauthorizationRequired(false)
        } catch {
            self.error = .storage
            return
        }
        isDisconnecting = true
        defer { isDisconnecting = false }
        do { try await api.revoke(credential) }
        catch { self.error = .revokeFailed }
    }

    /// The factory reset deletes the full credential file. Invalidate live sessions before that local-only operation.
    func prepareForLocalReset() {
        cancel()
        setReadingEnabled(false)
        setReauthorizationRequired(false)
        credential = nil
        clientID = ""
        defaults.removeObject(forKey: Self.clientIDKey)
        error = nil
        restored = true
    }

    /// A page uses one session identity across author lookup and timeline. The Store cancels the
    /// task on pause and disconnect, and this check also rejects late token or page responses.
    func withAccess<Value: Sendable>(_ operation: @Sendable (XProjectsOfficialAPI, String) async throws -> Value) async throws -> Value {
        restore()
        guard status == .enabled, var credential else { throw readError }
        let generation = readGeneration
        do {
            if credential.expiresAt.timeIntervalSince(now()) <= 60 {
                let renewed = try await api.refresh(credential)
                try checkReading(generation)
                try save(renewed)
                credential = renewed
            }
            try checkReading(generation)
            let result = try await operation(api, credential.accessToken)
            try checkReading(generation)
            return result
        } catch XProjectsFollowingError.authorizationRequired {
            try checkReading(generation)
            setReauthorizationRequired(true)
            setReadingEnabled(false)
            throw XProjectsFollowingError.authorizationRequired
        }
    }

    var readError: XProjectsFollowingError {
        status == .paused ? .paused : .authorizationRequired
    }

    private func checkReading(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard readGeneration == generation, status == .enabled else { throw CancellationError() }
    }

    private func receive(_ result: Result<URL, XProjectsAuthorizationError>, attempt: XProjectsOAuthAttempt, id: UUID) {
        guard attemptID == id, exchangeTask == nil else { return }
        switch result {
        case .failure(let failure):
            finishAttempt()
            error = failure
        case .success(let callback):
            exchangeTask = Task { [weak self, api] in
                do {
                    let credential = try await api.exchange(callback, attempt: attempt)
                    guard let self, self.attemptID == id, !Task.isCancelled else { return }
                    try self.save(credential)
                    self.clientID = credential.clientID
                    self.defaults.set(credential.clientID, forKey: Self.clientIDKey)
                    self.setReauthorizationRequired(false)
                    self.finishAttempt()
                    self.setReadingEnabled(true)
                    self.browser.completeCallback(.success(()))
                } catch {
                    guard let self, self.attemptID == id, !Task.isCancelled else { return }
                    let failure = (error as? XProjectsAuthorizationError) ?? .connection
                    self.finishAttempt()
                    self.error = failure
                    self.browser.completeCallback(.failure(failure))
                }
            }
        }
    }

    private func save(_ next: XProjectsOAuthCredential) throws {
        do {
            let data = try JSONEncoder().encode(next)
            try keychain.storeXProjectsCredential(String(decoding: data, as: UTF8.self))
            credential = next
        } catch {
            throw XProjectsAuthorizationError.storage
        }
    }

    private func setReauthorizationRequired(_ required: Bool) {
        needsReauthorization = required
        defaults.set(required, forKey: Self.reauthorizationKey)
    }

    private func finishAttempt() {
        attemptID = nil
        exchangeTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        isConnecting = false
    }
}

/// Both Settings and the browser result describe the same authorization failure.
extension XProjectsAuthorizationError {
    var messageKey: String {
        switch self {
        case .configuration: "settings.services.xPlatform.enterClientID"
        case .callbackUnavailable: "settings.services.xPlatform.callbackUnavailable"
        case .expired: "settings.services.xPlatform.expired"
        case .denied: "settings.services.xPlatform.denied"
        case .storage: "settings.services.xPlatform.storageFailed"
        case .revokeFailed: "settings.services.xPlatform.revokeFailed"
        case .invalidCallback: "settings.services.xPlatform.invalidCallback"
        case .connection: "settings.services.xPlatform.connectionFailed"
        }
    }
}
