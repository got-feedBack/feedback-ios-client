// ProxySession.swift
// FeedbackClient

import Foundation
import Network

/// Owns one `LocalHTTPSServer` and dispatches each accepted connection to an
/// `HTTPProxyHandler`, handling connections concurrently.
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
    ///   - urlSession: `URLSession` used for upstream HTTP requests. Defaults to `.shared`.
    ///     Inject a session backed by `MockURLProtocol` in tests.
    init(upstreamBaseURL: URL, urlSession: URLSession = .shared) {
        handler = HTTPProxyHandler(upstreamBaseURL: upstreamBaseURL)
        self.urlSession = urlSession
    }

    /// Start the local HTTPS server and dispatch accepted connections to the proxy handler.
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
    /// Phase 3 note: the `for await` dispatch loop is the natural extension point for
    /// WebSocket routing — inspect the `Upgrade: websocket` header here and dispatch to
    /// `WebSocketProxyHandler` (not yet implemented) before falling through to HTTP.
    /// No restructuring of `ProxySession` is needed when that handler is added.
    ///
    /// - Throws: `IdentityProvisionerError` or `LocalHTTPSServerError` from the
    ///   underlying `LocalHTTPSServer.start()`.
    func start() async throws {
        let newServer = LocalHTTPSServer()
        self.server = newServer

        let stream = try await newServer.start()

        // Hoist isolated properties to local Sendable bindings before the TaskGroup so
        // the addTask closure captures only Sendable values (Swift 6 region isolation).
        let handler = self.handler
        let session = self.urlSession

        // Each connection gets its own child task so a slow or long-lived request does
        // not block the next connection from being accepted and dispatched.
        // cancelAll() is called when the for-await loop exits — which happens when
        // stop() calls server.stop(), finishing the stream continuation — to cancel any
        // still-running handlers before withTaskGroup returns.
        await withTaskGroup(of: Void.self) { group in
            for await connection in stream {
                group.addTask {
                    await handler.handle(connection, urlSession: session)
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
