// ProxySessionTests.swift
// FeedbackClientTests

import XCTest
import Network
@testable import FeedbackClient

// MARK: - TLS trust bypass delegate

/// `URLSessionDelegate` that accepts any certificate presented by `127.0.0.1`.
///
/// `LocalHTTPSServer` presents a self-signed cert generated at first launch.
/// This delegate lets the test-client `URLSession` complete the TLS handshake
/// without a system trust anchor — equivalent to clicking "Trust" on a
/// certificate warning.
///
/// `@unchecked Sendable`: delegate has no mutable state; thread-safe by inspection.
private final class LocalTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.host == "127.0.0.1",
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

// MARK: - Concurrency test URLProtocol

/// Custom `URLProtocol` for `testTwoConnectionsHandledConcurrently`.
///
/// `MockURLProtocol.startLoading()` is synchronous — blocking inside it occupies
/// URLProtocol's internal thread pool and prevents other requests' `startLoading()`
/// from being dispatched (even when those requests are on separate handler Tasks).
/// This subclass always returns from `startLoading()` immediately; response delivery
/// runs on `DispatchQueue.global()`, keeping the URLProtocol thread pool unblocked.
///
/// `@unchecked Sendable`: static vars are written in test setup (before any URLSession
/// use) and read from URLProtocol callbacks. Thread safety is ensured by the
/// semaphore ordering that the test enforces.
private final class ConcurrencyTestURLProtocol: URLProtocol, @unchecked Sendable {
    // SAFETY: written in test setup before any URLSession use; read only after that.
    nonisolated(unsafe) static var blockFirstRequest: DispatchSemaphore!
    nonisolated(unsafe) static var firstRequestReached: DispatchSemaphore!
    nonisolated(unsafe) static var responseBody: Data!
    nonisolated(unsafe) static var responseHeaders: HTTPURLResponse!

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let isSlow = self.request.url?.path == "/slow"
        DispatchQueue.global().async { [self] in
            if isSlow {
                Self.firstRequestReached.signal()
                Self.blockFirstRequest.wait()
            }
            self.client?.urlProtocol(
                self,
                didReceive: Self.responseHeaders,
                cacheStoragePolicy: .notAllowed
            )
            self.client?.urlProtocol(self, didLoad: Self.responseBody)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

// MARK: - Tests

final class ProxySessionTests: XCTestCase {

    // MARK: - Helpers

    /// `URLSession` whose upstream calls are intercepted by `MockURLProtocol`.
    /// Inject into `ProxySession.init(upstreamBaseURL:urlSession:)`.
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// `URLSession` that connects to `https://127.0.0.1:8443` and accepts the
    /// app's self-signed TLS certificate.
    private func makeClientSession() -> URLSession {
        URLSession(
            configuration: .ephemeral,
            delegate: LocalTrustDelegate(),
            delegateQueue: nil
        )
    }

    /// Pause for 300 ms — a generous upper bound for `LocalHTTPSServer` to reach
    /// `.ready`. Empirically the listener reaches `.ready` in well under 100 ms on
    /// the iOS Simulator (confirmed in `LocalHTTPSServerTests`).
    private func waitForServerReady() async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    // MARK: - Lifecycle: start() brings up the server

    /// Verifies that `start()` starts the underlying `LocalHTTPSServer` and the session
    /// is ready to accept connections on port 8443 without throwing.
    func testStartBringsUpServerOnPort8443() async throws {
        let upstreamURL = URL(string: "http://127.0.0.1:8000")!
        let proxySession = ProxySession(upstreamBaseURL: upstreamURL)
        let startTask = Task { try await proxySession.start() }
        addTeardownBlock {
            await proxySession.stop()
            try? await startTask.value
        }

        try await waitForServerReady()

        // Confirm the port is bound by completing a TCP handshake (plain TCP probe;
        // TLS negotiation follows on the server side but is irrelevant for this check).
        var capturedCont: AsyncStream<NWConnection.State>.Continuation!
        let stateStream = AsyncStream<NWConnection.State> { cont in
            // SAFETY: build closure runs synchronously before init returns.
            capturedCont = cont
        }
        let stateCont = capturedCont!

        let probe = NWConnection(to: .hostPort(host: "127.0.0.1", port: 8443), using: .tcp)
        addTeardownBlock { probe.cancel() }
        probe.stateUpdateHandler = { state in
            stateCont.yield(state)
            switch state {
            case .ready, .failed, .cancelled:
                stateCont.finish()
            default:
                break
            }
        }
        probe.start(queue: .global(qos: .utility))

        let portAcceptsConnections = expectation(description: "probe reaches .ready")
        for await state in stateStream {
            if case .ready = state {
                portAcceptsConnections.fulfill()
                break
            }
            if case .failed = state { break }
            if case .cancelled = state { break }
        }
        await fulfillment(of: [portAcceptsConnections], timeout: 5)
    }

    // MARK: - End-to-end: connection dispatched and response proxied

    /// Verifies that a connection accepted by the listener is dispatched to
    /// `HTTPProxyHandler` and produces the correct proxied response.
    ///
    /// `MockURLProtocol` intercepts the upstream leg. The client uses a custom
    /// `URLSessionDelegate` to accept the self-signed TLS certificate.
    func testConnectionIsProxiedEndToEnd() async throws {
        let expectedBody = Data("Hello from upstream".utf8)
        MockURLProtocol.handler = { _ in
            let response = HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/api/test")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/plain",
                    "Content-Length": "\(expectedBody.count)",
                ]
            )!
            return (expectedBody, response)
        }
        defer { MockURLProtocol.handler = nil }

        let mockSession = makeMockSession()
        let clientSession = makeClientSession()
        let upstreamURL = URL(string: "http://127.0.0.1:8000")!
        let proxySession = ProxySession(upstreamBaseURL: upstreamURL, urlSession: mockSession)
        let startTask = Task { try await proxySession.start() }
        addTeardownBlock {
            await proxySession.stop()
            try? await startTask.value
        }

        try await waitForServerReady()

        let (data, response) = try await clientSession.data(
            from: URL(string: "https://127.0.0.1:8443/api/test")!
        )
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)

        XCTAssertEqual(httpResponse.statusCode, 200)
        XCTAssertEqual(data, expectedBody)
    }

    // MARK: - Concurrency: two connections handled simultaneously

    /// Verifies that two connections are dispatched concurrently — one slow upstream
    /// response does not block a second connection from being handled.
    ///
    /// Uses `ConcurrencyTestURLProtocol` (defined above) rather than `MockURLProtocol`
    /// because `MockURLProtocol.startLoading()` is synchronous. Blocking inside a
    /// synchronous `startLoading()` occupies URLProtocol's internal thread pool and
    /// prevents the fast request's `startLoading()` from being dispatched, regardless
    /// of how `ProxySession` schedules its handlers. `ConcurrencyTestURLProtocol`
    /// returns from `startLoading()` immediately and does all blocking on a separate
    /// `DispatchQueue.global()` thread, keeping URLProtocol's pool free.
    ///
    /// With that constraint removed, the test proves: if `ProxySession` dispatched
    /// connections serially (e.g. via a serial queue instead of `withTaskGroup.addTask`),
    /// `/fast` could never start while `/slow` is blocked at the upstream GCD thread.
    func testTwoConnectionsHandledConcurrently() async throws {
        let mockBody = Data("ok".utf8)
        ConcurrencyTestURLProtocol.blockFirstRequest = DispatchSemaphore(value: 0)
        ConcurrencyTestURLProtocol.firstRequestReached = DispatchSemaphore(value: 0)
        ConcurrencyTestURLProtocol.responseBody = mockBody
        ConcurrencyTestURLProtocol.responseHeaders = HTTPURLResponse(
            url: URL(string: "http://127.0.0.1:8000/")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(mockBody.count)"]
        )!

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ConcurrencyTestURLProtocol.self]
        let upstreamSession = URLSession(configuration: config)

        let clientSession = makeClientSession()
        let upstreamURL = URL(string: "http://127.0.0.1:8000")!
        let proxySession = ProxySession(upstreamBaseURL: upstreamURL, urlSession: upstreamSession)
        let startTask = Task { try await proxySession.start() }
        addTeardownBlock {
            ConcurrencyTestURLProtocol.blockFirstRequest.signal()  // unblock if still waiting
            await proxySession.stop()
            try? await startTask.value
        }

        try await waitForServerReady()

        let slowTask = Task {
            try await clientSession.data(from: URL(string: "https://127.0.0.1:8443/slow")!)
        }

        // Wait (on a GCD thread, not a Swift concurrency thread) for the slow request to
        // reach the upstream mock. `DispatchSemaphore.wait()` must not run on a cooperative
        // Task thread — it would permanently block one of the Swift runtime's worker threads.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                ConcurrencyTestURLProtocol.firstRequestReached.wait()
                cont.resume()
            }
        }

        // The slow upstream is now holding at `blockFirstRequest.wait()` on a GCD thread.
        // The fast request can only complete if it is handled in a separate Task — proof
        // that ProxySession dispatches connections concurrently via withTaskGroup.addTask.
        let (fastData, fastResponse) = try await clientSession.data(
            from: URL(string: "https://127.0.0.1:8443/fast")!
        )
        let fastHTTP = try XCTUnwrap(fastResponse as? HTTPURLResponse)
        XCTAssertEqual(fastHTTP.statusCode, 200, "/fast must complete while /slow is blocked upstream")
        XCTAssertEqual(fastData, mockBody)

        ConcurrencyTestURLProtocol.blockFirstRequest.signal()
        let (slowData, slowResponse) = try await slowTask.value
        let slowHTTP = try XCTUnwrap(slowResponse as? HTTPURLResponse)
        XCTAssertEqual(slowHTTP.statusCode, 200)
        XCTAssertEqual(slowData, mockBody)
    }

    // MARK: - Stop terminates session cleanly

    /// Verifies that `stop()` causes `start()` to return without hanging.
    ///
    /// `stop()` calls `LocalHTTPSServer.stop()`, which finishes the connection stream.
    /// `start()`'s `for await` loop exits, `withTaskGroup.cancelAll()` runs, and
    /// `start()` returns. This mirrors `LocalHTTPSServerTests.testStopTerminatesConnectionStream`.
    func testStopTerminatesSessionCleanly() async throws {
        let upstreamURL = URL(string: "http://127.0.0.1:8000")!
        let proxySession = ProxySession(upstreamBaseURL: upstreamURL)
        let startTask = Task { try await proxySession.start() }

        try await waitForServerReady()

        await proxySession.stop()

        let startReturned = expectation(description: "start() returns after stop()")
        // Hoist startTask to a local before Task {} to satisfy Swift 6 region isolation
        // (XCTestCase is not Sendable; startTask is a Sendable Task value).
        let localStartTask = startTask
        Task {
            try? await localStartTask.value
            startReturned.fulfill()
        }
        await fulfillment(of: [startReturned], timeout: 5)
    }
}
