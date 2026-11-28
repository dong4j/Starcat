//
// X Native App 授权通过默认浏览器返回本机。仅在用户连接时短暂监听 IPv4 回环地址。
//

import AppKit
import Foundation
import Network

typealias XProjectsAuthorizationCompletion = @MainActor (Result<URL, XProjectsAuthorizationError>) -> Void

@MainActor
protocol XProjectsAuthorizationSession: AnyObject {
    func start(_ attempt: XProjectsOAuthAttempt, completion: @escaping XProjectsAuthorizationCompletion) throws
    func cancel()
}

/// Owns the one-time HTTP callback. The browser opens only after the registered port has bound.
@MainActor
final class XProjectsLoopbackAuthenticationSession: XProjectsAuthorizationSession {
    private static let maximumHeaderBytes = 16 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)

    private let openBrowser: (URL) -> Bool
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var attempt: XProjectsOAuthAttempt?
    private var completion: XProjectsAuthorizationCompletion?

    init(openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openBrowser = openBrowser
    }

    func start(_ attempt: XProjectsOAuthAttempt, completion: @escaping XProjectsAuthorizationCompletion) throws {
        guard listener == nil, let port = attempt.callback.port, let rawPort = UInt16(exactly: port),
              let endpointPort = NWEndpoint.Port(rawValue: rawPort) else {
            throw XProjectsAuthorizationError.callbackUnavailable
        }
        let parameters = NWParameters.tcp
        // Keep the loopback address and port together. Passing the port to NWListener as well
        // can fail the bind on macOS, as documented by the MCP listener.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: .any)
        } catch {
            throw XProjectsAuthorizationError.callbackUnavailable
        }

        self.listener = listener
        self.attempt = attempt
        self.completion = completion
        // Network.framework owns the callback queue. Hop explicitly before touching session state
        // and use listener identity to discard events queued before cancellation or a retry.
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    if !self.openBrowser(attempt.authorizationURL) { self.finish(.failure(.connection)) }
                case .waiting, .failed:
                    self.finish(.failure(.callbackUnavailable))
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor in
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.connections[ObjectIdentifier(connection)] = connection
                connection.start(queue: .main)
                self.receive(from: connection)
            }
        }
        listener.start(queue: .main)
    }

    /// Cancel is synchronous so a retry cannot accept a request from the previous attempt.
    func cancel() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        attempt = nil
        completion = nil
    }

    private func receive(from connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumHeaderBytes - buffered.count) {
            [weak self, weak connection] chunk, _, isComplete, error in
            Task { @MainActor in
                guard let self, let connection, self.connections[ObjectIdentifier(connection)] != nil else { return }
                var data = buffered
                if let chunk { data.append(chunk) }
                if let end = data.range(of: Self.headerEnd) {
                    self.handle(data[..<end.lowerBound], from: connection)
                } else if isComplete || error != nil || data.count == Self.maximumHeaderBytes {
                    self.reply(to: connection, status: "400 Bad Request")
                } else {
                    self.receive(from: connection, buffered: data)
                }
            }
        }
    }

    /// Ignore unrelated browser requests and invalid states without consuming the pending authorization.
    private func handle(_ headers: Data, from connection: NWConnection) {
        guard let attempt, let firstLine = headers.split(separator: 10, maxSplits: 1).first else {
            reply(to: connection, status: "400 Bad Request")
            return
        }
        let fields = String(decoding: firstLine, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: " ")
        guard fields.count == 3, fields[0] == "GET",
              let target = URLComponents(string: String(fields[1])), target.scheme == nil, target.host == nil,
              target.fragment == nil, let query = target.percentEncodedQuery,
              var callback = URLComponents(url: attempt.callback, resolvingAgainstBaseURL: false),
              target.percentEncodedPath == callback.percentEncodedPath else {
            reply(to: connection, status: "404 Not Found")
            return
        }
        callback.percentEncodedQuery = query
        guard let url = callback.url else {
            reply(to: connection, status: "400 Bad Request")
            return
        }
        do {
            _ = try attempt.authorizationCode(from: url, now: Date())
        } catch XProjectsAuthorizationError.denied {
            // Denial with matching state is a completed browser response. The App presents the outcome.
        } catch {
            reply(to: connection, status: "400 Bad Request")
            return
        }
        reply(to: connection, status: "200 OK", message: String.l10n("settings.services.xPlatform.returnFromBrowser"))
        finish(.success(url))
    }

    private func finish(_ result: Result<URL, XProjectsAuthorizationError>) {
        let completion = completion
        cancel()
        completion?(result)
    }

    private func reply(to connection: NWConnection, status: String, message: String = "") {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        let body = Data(message.utf8)
        var response = Data((
            "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        ).utf8)
        response.append(body)
        // Keep this connection alive until its final response flushes, even after the listener stops.
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}
