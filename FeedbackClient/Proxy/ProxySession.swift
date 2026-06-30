// ProxySession.swift
// FeedbackClient

import Foundation
import Network

/// Owns one `LocalHTTPSServer` and dispatches each accepted connection to either
/// `WebSocketHandshakeHandler` (when `Upgrade: websocket` is present) or
/// `HTTPProxyHandler` (all other requests), handling connections concurrently.
///
/// ## Type rationale
/// `actor` is the right primitive here for two reasons. First, reference semantics
/// are required: a SwiftUI view must share one stable `ProxySession` identity across
/// `.task` (which calls `start()`) and `.onDisappear` (which calls `stop()`). A `struct`
/// copy per call site would give each an independent instance with independent state.
/// Second, `server` is mutable state written by `start()` and cleared by `stop()`, which
/// run in different async contexts. Actor isolation handles that safely without manual
/// locking — the pattern `LocalHTTPSServer` itself follows.
actor ProxySession {

    private let upstreamBaseURL: URL
    private let handler: HTTPProxyHandler
    private let urlSession: URLSession
    private var server: LocalHTTPSServer?

    /// Create a proxy session targeting the given upstream base URL.
    ///
    /// - Parameters:
    ///   - upstreamBaseURL: Base URL of the feedBack server (`http://<host>:<port>`).
    ///     Matches the non-nil value of `ServerConfig.baseURL`; the caller must unwrap
    ///     and validate before constructing `ProxySession` — same convention as
    ///     `HTTPProxyHandler.init(upstreamBaseURL:)`.
    ///   - urlSession: `URLSession` used for upstream HTTP and WebSocket connections.
    ///     Defaults to `.shared`. Inject a session backed by `MockURLProtocol` in tests.
    ///   - onDecodeWarning: Optional sink for non-fatal OGG decode warnings, forwarded
    ///     to `HTTPProxyHandler`. Invoked off the main actor — the receiver must hop to
    ///     `@MainActor` for UI. Defaults to `nil`.
    init(
        upstreamBaseURL: URL,
        urlSession: URLSession = .shared,
        onDecodeWarning: (@Sendable (String) -> Void)? = nil
    ) {
        self.upstreamBaseURL = upstreamBaseURL
        handler = HTTPProxyHandler(upstreamBaseURL: upstreamBaseURL, onDecodeWarning: onDecodeWarning)
        self.urlSession = urlSession
    }

    /// Start the local HTTPS server and dispatch accepted connections to the proxy handler.
    ///
    /// For each accepted connection, reads the full HTTP request to detect
    /// `Upgrade: websocket` before routing:
    /// - WebSocket upgrade requests → `WebSocketHandshakeHandler.handle(_:rawRequest:)`
    /// - All other requests → `HTTPProxyHandler.handle(_:rawRequest:urlSession:)`
    ///
    /// Both handlers receive the already-started connection and the already-read raw
    /// request bytes, so neither needs to start the connection or read from it again.
    ///
    /// Blocks until `stop()` finishes the connection stream (or the enclosing `Task` is
    /// cancelled), then cancels any in-flight per-connection tasks and returns. Designed
    /// for SwiftUI's `.task` modifier:
    ///
    /// ```swift
    /// .task { try? await proxySession.start() }
    /// ```
    ///
    /// with `stop()` called from `.onDisappear`.
    ///
    /// - Throws: `IdentityProvisionerError` or `LocalHTTPSServerError` from the
    ///   underlying `LocalHTTPSServer.start()`.
    func start() async throws {
        let newServer = LocalHTTPSServer()
        self.server = newServer

        let stream = try await newServer.start()

        // Hoist isolated properties to local Sendable bindings before the TaskGroup so
        // the addTask closure captures only Sendable values (Swift 6 region isolation).
        let upstreamURL = self.upstreamBaseURL
        let handler = self.handler
        let session = self.urlSession
        let wsHandler = WebSocketHandshakeHandler()

        // Each connection gets its own child task so a slow or long-lived request does
        // not block the next connection from being accepted and dispatched.
        // cancelAll() is called when the for-await loop exits — which happens when
        // stop() calls server.stop(), finishing the stream continuation — to cancel any
        // still-running handlers before withTaskGroup returns.
        await withTaskGroup(of: Void.self) { group in
            for await connection in stream {
                group.addTask {
                    // Start the connection and read the full raw request before routing.
                    // Both downstream handlers expect an already-started connection with
                    // rawRequest already consumed from the NWConnection receive buffer.
                    connection.start(queue: .global(qos: .userInitiated))
                    guard let rawRequest = try? await readHTTPRequestForRouting(from: connection) else {
                        connection.cancel()
                        return
                    }
                    if WebSocketHandshakeHandler.isWebSocketUpgrade(rawRequest) {
                        if let req = await wsHandler.handle(connection, rawRequest: rawRequest) {
                            await WebSocketProxyHandler(upstreamBaseURL: upstreamURL)
                                .relay(connection, path: req.path, urlSession: session)
                            connection.cancel()
                        }
                        // nil → handle() already sent 400 and cancelled the connection.
                    } else {
                        await handler.handle(connection, rawRequest: rawRequest, urlSession: session)
                    }
                }
            }
            group.cancelAll()
        }
    }

    /// Stop the session: stop the HTTPS server and cancel in-flight connection handlers.
    ///
    /// Stopping the server finishes the connection stream, which causes `start()`'s
    /// `for await` loop to exit. `TaskGroup.cancelAll()` then runs inside `start()`,
    /// cancelling any remaining handlers before `start()` returns.
    ///
    /// Safe to call before `start()` or after `start()` has already returned.
    func stop() async {
        await server?.stop()
        server = nil
    }
}

// MARK: - Routing helpers

/// Read a complete HTTP/1.1 request (headers + body) from `connection` for routing.
///
/// Mirrors `HTTPProxyHandler.readRawRequest(from:)`. Called by `ProxySession.start()`'s
/// dispatch loop before routing to either handler. Intentionally not shared with
/// `HTTPProxyHandler` — see PLAN.md Phase 3 "Parser-sharing decision" for the rationale.
///
/// Returns the full raw request bytes (header block + \r\n\r\n + body), or throws on
/// malformed input or connection error.
private func readHTTPRequestForRouting(from connection: NWConnection) async throws -> Data {
    var buffer = Data()
    let headerTerminator = Data("\r\n\r\n".utf8)

    while buffer.range(of: headerTerminator) == nil {
        let chunk = try await receiveRoutingChunk(from: connection)
        if chunk.isEmpty { break }
        buffer.append(chunk)
        if buffer.count > 1_048_576 {
            throw ProxyRoutingError.requestTooLarge
        }
    }

    guard let terminatorRange = buffer.range(of: headerTerminator) else {
        throw ProxyRoutingError.malformedRequest
    }

    let headerBlock = buffer[..<terminatorRange.lowerBound]
    let bodyStart = buffer[terminatorRange.upperBound...]

    // Parse Content-Length so we read the full body before routing.
    let headerString = String(data: headerBlock, encoding: .utf8) ?? ""
    let contentLength: Int = headerString
        .components(separatedBy: "\r\n")
        .dropFirst()
        .compactMap { line -> Int? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "content-length" else { return nil }
            return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        .first ?? 0

    // Reject an oversized body before buffering it — same ceiling as the
    // HTTPProxyHandler reader (shared constant). On the routing path there is no
    // HTTP response to write; the caller cancels the connection on a thrown error.
    guard contentLength <= HTTPProxyHandler.maxRequestBodyBytes else {
        throw ProxyRoutingError.bodyTooLarge
    }

    var body = Data(bodyStart)
    while body.count < contentLength {
        let chunk = try await receiveRoutingChunk(from: connection)
        if chunk.isEmpty { break }
        body.append(chunk)
    }

    var full = Data(headerBlock)
    full.append(headerTerminator)
    full.append(body)
    return full
}

private func receiveRoutingChunk(from connection: NWConnection) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
            if let error { continuation.resume(throwing: error) }
            else if let data, !data.isEmpty { continuation.resume(returning: data) }
            else { continuation.resume(returning: Data()) }
        }
    }
}

private enum ProxyRoutingError: Error {
    case requestTooLarge
    case malformedRequest
    case bodyTooLarge
}
