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
    func completeCallback(_ result: Result<Void, XProjectsAuthorizationError>)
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
    private var callbackConnection: NWConnection?
    private var attempt: XProjectsOAuthAttempt?
    private var completion: XProjectsAuthorizationCompletion?

    init(openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openBrowser = openBrowser
    }

    func start(_ attempt: XProjectsOAuthAttempt, completion: @escaping XProjectsAuthorizationCompletion) throws {
        guard listener == nil, callbackConnection == nil, let port = attempt.callback.port, let rawPort = UInt16(exactly: port),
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

    /// X's redirect only supplies a code. Render the outcome after the app has exchanged it and saved the credential.
    func completeCallback(_ result: Result<Void, XProjectsAuthorizationError>) {
        guard let connection = callbackConnection else { return }
        callbackConnection = nil
        reply(to: connection, status: "200 OK", page: Self.resultPage(result))
    }

    /// Cancel is synchronous so a retry cannot accept a request from the previous attempt.
    func cancel() {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        callbackConnection?.cancel()
        callbackConnection = nil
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
        guard let attempt, let completion, let firstLine = headers.split(separator: 10, maxSplits: 1).first else {
            reply(to: connection, status: "400 Bad Request")
            return
        }
        let fields = String(decoding: firstLine, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: " ")
        guard fields.count == 3, fields[0] == "GET",
              let target = URLComponents(string: String(fields[1])), target.scheme == nil, target.host == nil,
              target.fragment == nil,
              var callback = URLComponents(url: attempt.callback, resolvingAgainstBaseURL: false),
              target.percentEncodedPath == callback.percentEncodedPath else {
            reply(to: connection, status: "404 Not Found")
            return
        }
        callback.percentEncodedQuery = target.percentEncodedQuery
        guard let url = callback.url else {
            reply(to: connection, status: "400 Bad Request", page: Self.resultPage(.failure(.invalidCallback)))
            return
        }
        do {
            _ = try attempt.authorizationCode(from: url, now: Date())
        } catch XProjectsAuthorizationError.denied {
            // Denial with matching state still belongs to this attempt. The app handles the error without exchanging a code.
        } catch {
            let failure = (error as? XProjectsAuthorizationError) ?? .invalidCallback
            reply(to: connection, status: "400 Bad Request", page: Self.resultPage(.failure(failure)))
            return
        }

        // Stop accepting requests after a matching redirect, keeping only its connection alive during the exchange.
        connections.removeValue(forKey: ObjectIdentifier(connection))
        cancel()
        callbackConnection = connection
        completion(.success(url))
    }

    private func finish(_ result: Result<URL, XProjectsAuthorizationError>) {
        let completion = completion
        cancel()
        completion?(result)
    }

    private func reply(to connection: NWConnection, status: String, page: String = "") {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        let body = Data(page.utf8)
        var response = Data((
            "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"
            + "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'\r\n"
            + "Connection: close\r\n\r\n"
        ).utf8)
        response.append(body)
        // Keep this connection alive until its final response flushes, even after the listener stops.
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// The page is self-contained and takes only an app result, so callback query values cannot enter the HTML.
    private static func resultPage(_ result: Result<Void, XProjectsAuthorizationError>) -> String {
        let outcome: String
        let symbol: String
        let title: String
        let nextStep: String
        let reason: String
        switch result {
        case .success:
            outcome = "success"
            symbol = "✓"
            title = localizedHTML("settings.services.xPlatform.browserSuccess")
            nextStep = localizedHTML("settings.services.xPlatform.browserReturn")
            reason = ""
        case .failure(let failure):
            outcome = "failure"
            symbol = "!"
            title = localizedHTML("settings.services.xPlatform.browserFailure")
            nextStep = localizedHTML("settings.services.xPlatform.browserRetry")
            reason = "<p>\(localizedHTML(failure.messageKey))</p>"
        }
        let selection = LocaleStore.shared.selection
        let language = selection == .system ? Bundle.main.preferredLocalizations.first ?? "en" : selection.rawValue
        return """
        <!doctype html>
        <html lang="\(language)">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="color-scheme" content="light dark">
          <title>\(title) · Starcat</title>
          <style>
            :root {
              color-scheme: light dark;
              --canvas: #f5f5f7; --panel: #fff; --line: #d9dce1; --text: #1c1c1e; --muted: #51565d;
              --success: #176842; --success-fill: #e4f4eb; --failure: #923e2d; --failure-fill: #faebe6;
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --canvas: #1c1c1e; --panel: #2c2c2e; --line: #46464b; --text: #f5f5f7; --muted: #c2c3c8;
                --success: #94ddb3; --success-fill: #233f32; --failure: #ffb7a7; --failure-fill: #4a302b;
              }
            }
            * { box-sizing: border-box; }
            body {
              min-height: 100vh; margin: 0; padding: 24px; display: grid; place-items: center;
              background: var(--canvas); color: var(--text); font: 1rem/1.5 system-ui, sans-serif;
            }
            main {
              width: min(100%, 28rem); padding: clamp(24px, 6vw, 40px); text-align: center;
              background: var(--panel); border: 1px solid var(--line); border-radius: 16px;
            }
            .brand { color: var(--muted); font-size: .875rem; font-weight: 600; }
            .status {
              display: grid; place-items: center; width: 48px; height: 48px; margin: 20px auto 12px;
              border-radius: 50%; background: var(--success-fill); color: var(--success);
              font-size: 1.5rem; font-weight: 700;
            }
            [data-outcome="failure"] .status { background: var(--failure-fill); color: var(--failure); }
            h1 { margin: 0; font-size: 1.375rem; line-height: 1.3; }
            p { margin: 8px 0 0; color: var(--muted); font-size: .9375rem; }
          </style>
        </head>
        <body>
          <main data-outcome="\(outcome)">
            <div class="brand">Starcat · 𝕏</div>
            <div class="status" aria-hidden="true">\(symbol)</div>
            <h1>\(title)</h1>
            \(reason)
            <p>\(nextStep)</p>
          </main>
        </body>
        </html>
        """
    }

    private static func localizedHTML(_ key: String) -> String {
        String.l10n(key)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
