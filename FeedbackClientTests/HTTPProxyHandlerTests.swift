// HTTPProxyHandlerTests.swift
// FeedbackClientTests

import XCTest
import Network
@testable import FeedbackClient

// MARK: - Mock URLProtocol

/// URLProtocol that intercepts all requests in a custom URLSession and returns
/// a caller-configured response, without hitting the network.
///
/// Thread-safety note: `handler` is set from the test's main async context before
/// any URLSession request is sent, and cleared in teardown after the handler task
/// completes. Test cases run serially. The `nonisolated(unsafe)` annotation is
/// appropriate here: the access pattern is safe by construction, and URLProtocol's
/// callback mechanisms do not provide a Sendable-clean alternative.
final class MockURLProtocol: URLProtocol {
    // SAFETY: written before any URLSession use, read only in URLProtocol callbacks,
    // cleared after the handler task finishes. Tests run serially.
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Data, HTTPURLResponse))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Tests

final class HTTPProxyHandlerTests: XCTestCase {

    // MARK: - Helpers

    /// Create a URLSession that intercepts all requests via `MockURLProtocol`.
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// Create a connected plain-TCP pair for testing.
    ///
    /// Uses the same `AsyncStream<State>` bridging pattern as `LocalHTTPSServer` to
    /// avoid capturing `var` bindings inside `@Sendable` callbacks (Swift 6 strict
    /// concurrency). The listener is cancelled after both sides connect; the returned
    /// connections are registered with `addTeardownBlock`.
    ///
    /// The server connection is NOT started — `HTTPProxyHandler.handle(_:)` starts it.
    /// The client connection IS started and reaches `.ready` before this returns.
    ///
    /// The server connection is NOT registered with `addTeardownBlock`. Callers that pass
    /// `server` to `HTTPProxyHandler.handle(_:)` don't need to cancel it separately —
    /// `handle` already calls `defer { connection.cancel() }`. This also avoids Swift 6
    /// region-isolation errors: once `server` is exclusively transferred to a `Task {}`,
    /// no other region (e.g. a teardown closure) may hold a reference to it.
    private func makeConnectedTCPPair() async throws -> (client: NWConnection, server: NWConnection) {
        let listener = try NWListener(using: .tcp)

        // Bridge listener state to an async stream.
        // AsyncStream.makeStream() requires iOS 17+; use the closure form for iOS 16.6.
        var capturedListenerStateCont: AsyncStream<NWListener.State>.Continuation!
        let listenerStateStream = AsyncStream<NWListener.State> { cont in
            // SAFETY: build closure is called synchronously before init returns.
            capturedListenerStateCont = cont
        }
        // SAFETY: synchronous-closure guarantee above.
        let listenerStateCont = capturedListenerStateCont!

        // Bridge accepted connections to an async stream.
        var capturedConnCont: AsyncStream<NWConnection>.Continuation!
        let connStream = AsyncStream<NWConnection> { cont in
            // SAFETY: same synchronous-closure guarantee.
            capturedConnCont = cont
        }
        // SAFETY: synchronous-closure guarantee above.
        let connCont = capturedConnCont!

        listener.stateUpdateHandler = { state in
            listenerStateCont.yield(state)
            switch state {
            case .ready, .failed, .cancelled:
                listenerStateCont.finish()
            default:
                break
            }
        }
        listener.newConnectionHandler = { conn in
            connCont.yield(conn)
        }
        listener.start(queue: .global(qos: .utility))

        // Wait for listener to reach .ready.
        for await state in listenerStateStream {
            switch state {
            case .ready:
                break
            case .failed(let error):
                listener.cancel()
                throw error
            case .cancelled:
                throw XCTSkip("listener cancelled before .ready")
            default:
                continue
            }
            break
        }

        guard let port = listener.port else {
            listener.cancel()
            throw XCTSkip("listener port unavailable")
        }

        // Connect the client side.
        let clientConn = NWConnection(
            to: .hostPort(host: "127.0.0.1", port: port),
            using: .tcp
        )
        addTeardownBlock { clientConn.cancel() }

        var capturedClientStateCont: AsyncStream<NWConnection.State>.Continuation!
        let clientStateStream = AsyncStream<NWConnection.State> { cont in
            // SAFETY: synchronous-closure guarantee.
            capturedClientStateCont = cont
        }
        let clientStateCont = capturedClientStateCont!

        clientConn.stateUpdateHandler = { state in
            clientStateCont.yield(state)
            switch state {
            case .ready, .failed, .cancelled:
                clientStateCont.finish()
            default:
                break
            }
        }
        clientConn.start(queue: .global(qos: .utility))

        // Collect the server-side connection and wait for the client to reach .ready.
        var serverConn: NWConnection?
        for await conn in connStream {
            serverConn = conn
            connCont.finish()
            break
        }

        for await state in clientStateStream {
            switch state {
            case .ready:
                break
            case .failed(let error):
                listener.cancel()
                throw error
            case .cancelled:
                throw XCTSkip("client connection cancelled before .ready")
            default:
                continue
            }
            break
        }

        listener.cancel()

        guard let server = serverConn else {
            throw XCTSkip("no server connection received from listener")
        }
        return (client: clientConn, server: server)
    }

    /// Send `data` over `connection`, waiting for the send to be processed.
    private func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            })
        }
    }

    /// Receive one chunk (up to 65536 bytes) from `connection`. Returns empty `Data` on EOF or error.
    private func receiveChunk(from connection: NWConnection) async -> Data {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
    }

    /// Receive all data from `connection` until it closes (EOF or send-side cancel).
    private func receiveAll(from connection: NWConnection) async -> Data {
        var buffer = Data()
        while true {
            let chunk = await receiveChunk(from: connection)
            if chunk.isEmpty { break }
            buffer.append(chunk)
        }
        return buffer
    }

    // MARK: - Request parsing (unit tests — no network)

    func testParseSimpleGETRequest() throws {
        let raw = "GET /api/songs HTTP/1.1\r\nHost: localhost:8443\r\nAccept: */*\r\n\r\n"
        let parsed = try HTTPProxyHandler.parseRequest(from: Data(raw.utf8))

        XCTAssertEqual(parsed.method, "GET")
        XCTAssertEqual(parsed.path, "/api/songs")
        XCTAssertTrue(parsed.body.isEmpty)
        XCTAssertTrue(parsed.headers.contains(where: { $0.name == "Host" && $0.value == "localhost:8443" }))
        XCTAssertTrue(parsed.headers.contains(where: { $0.name == "Accept" && $0.value == "*/*" }))
    }

    func testParseRequestWithQueryString() throws {
        let raw = "GET /api/songs?page=2&limit=10 HTTP/1.1\r\nHost: localhost:8443\r\n\r\n"
        let parsed = try HTTPProxyHandler.parseRequest(from: Data(raw.utf8))

        XCTAssertEqual(parsed.method, "GET")
        XCTAssertEqual(parsed.path, "/api/songs?page=2&limit=10")
    }

    func testParsePostRequestWithBody() throws {
        let body = "{\"title\":\"test\"}"
        let raw = "POST /api/songs HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n\(body)"
        let parsed = try HTTPProxyHandler.parseRequest(from: Data(raw.utf8))

        XCTAssertEqual(parsed.method, "POST")
        XCTAssertEqual(parsed.path, "/api/songs")
        XCTAssertEqual(String(data: parsed.body, encoding: .utf8), body)
        XCTAssertTrue(parsed.headers.contains(where: {
            $0.name == "Content-Type" && $0.value == "application/json"
        }))
    }

    func testParseMissingHeaderTerminatorThrows() {
        let raw = "GET / HTTP/1.1\r\nHost: localhost:8443\r\n" // no \r\n\r\n
        XCTAssertThrowsError(try HTTPProxyHandler.parseRequest(from: Data(raw.utf8)))
    }

    func testParseMalformedRequestLineThrows() {
        // Single token — no path.
        let raw = "BADTOKEN\r\n\r\n"
        XCTAssertThrowsError(try HTTPProxyHandler.parseRequest(from: Data(raw.utf8)))
    }

    func testParseEmptyBodyWhenNoContentLength() throws {
        let raw = "GET /favicon.ico HTTP/1.1\r\nHost: localhost:8443\r\n\r\n"
        let parsed = try HTTPProxyHandler.parseRequest(from: Data(raw.utf8))
        XCTAssertTrue(parsed.body.isEmpty, "GET with no Content-Length must yield an empty body")
    }

    func testParseHeaderValuesAreTrimmed() throws {
        let raw = "GET / HTTP/1.1\r\nX-Custom:   some value   \r\n\r\n"
        let parsed = try HTTPProxyHandler.parseRequest(from: Data(raw.utf8))
        XCTAssertTrue(parsed.headers.contains(where: {
            $0.name == "X-Custom" && $0.value == "some value"
        }))
    }

    // MARK: - Upstream URL construction (unit tests — no network)

    func testBuildUpstreamURLPreservesPath() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let request = ParsedHTTPRequest(method: "GET", path: "/api/songs", headers: [], body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)
        XCTAssertEqual(urlRequest.url?.absoluteString, "http://192.168.1.10:8000/api/songs")
    }

    func testBuildUpstreamURLPreservesQueryString() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let request = ParsedHTTPRequest(method: "GET", path: "/api/songs?page=2&limit=10", headers: [], body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)
        let components = try XCTUnwrap(
            URLComponents(url: XCTUnwrap(urlRequest.url), resolvingAgainstBaseURL: false)
        )
        XCTAssertEqual(components.host, "192.168.1.10")
        XCTAssertEqual(components.port, 8000)
        XCTAssertEqual(components.path, "/api/songs")
        XCTAssertNotNil(components.query)
    }

    func testBuildUpstreamURLSetsHTTPMethod() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let request = ParsedHTTPRequest(method: "DELETE", path: "/api/songs/1", headers: [], body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)
        XCTAssertEqual(urlRequest.httpMethod, "DELETE")
    }

    func testHopByHopHeadersAreStripped() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let headers: [(name: String, value: String)] = [
            (name: "Transfer-Encoding", value: "chunked"),
            (name: "Connection", value: "keep-alive"),
            (name: "Keep-Alive", value: "timeout=5"),
            (name: "Upgrade", value: "websocket"),
            (name: "Host", value: "localhost:8443"),
        ]
        let request = ParsedHTTPRequest(method: "GET", path: "/", headers: headers, body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)

        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Transfer-Encoding"))
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Connection"))
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Keep-Alive"))
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Upgrade"))
        // URLSession adds the correct upstream Host automatically; we must not pre-set it.
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Host"))
    }

    func testNonHopByHopHeadersAreForwarded() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let headers: [(name: String, value: String)] = [
            (name: "Accept", value: "application/json"),
            (name: "Accept-Language", value: "en-US"),
            (name: "X-Custom-Header", value: "custom-value"),
        ]
        let request = ParsedHTTPRequest(method: "GET", path: "/", headers: headers, body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)

        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Accept-Language"), "en-US")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "X-Custom-Header"), "custom-value")
    }

    func testRequestBodyIsForwarded() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let body = Data("{\"key\":\"value\"}".utf8)
        let request = ParsedHTTPRequest(method: "POST", path: "/api/songs", headers: [], body: body)
        let urlRequest = try handler.buildURLRequest(from: request)
        XCTAssertEqual(urlRequest.httpBody, body)
    }

    func testEmptyBodyIsNotAttached() throws {
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://192.168.1.10:8000")!)
        let request = ParsedHTTPRequest(method: "GET", path: "/", headers: [], body: Data())
        let urlRequest = try handler.buildURLRequest(from: request)
        XCTAssertNil(urlRequest.httpBody)
    }

    // MARK: - Response relay (integration tests — real TCP pair + mock upstream)
    //
    // Approach: a plain (non-TLS) TCP listener provides a connected NWConnection pair.
    // The server side is passed to HTTPProxyHandler.handle(_:). MockURLProtocol
    // intercepts the upstream URLSession call and returns a configured response.
    // This avoids TLS certificate complexities on the test-client side while still
    // exercising the full read / relay / write path.

    func testRelayResponseWithContentLength() async throws {
        let responseBody = Data("Hello, feedBack!".utf8)
        MockURLProtocol.handler = { _ in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/api/test")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json",
                    "Content-Length": "\(responseBody.count)",
                ]
            ))
            return (responseBody, response)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()

        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        // Capture session as a local to avoid implicitly capturing `self` (XCTestCase is
        // not Sendable) inside the `sending` Task closure.
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        // Yield so the handler task starts the server connection before we write.
        await Task.yield()

        try await send(Data("GET /api/test HTTP/1.1\r\nHost: localhost:8443\r\n\r\n".utf8), on: client)

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(responseStr.hasPrefix("HTTP/1.1 200"), "Expected 200 status line")
        XCTAssertTrue(
            responseStr.contains("Content-Length: \(responseBody.count)"),
            "Content-Length must be forwarded verbatim"
        )
        XCTAssertTrue(responseStr.hasSuffix("Hello, feedBack!"), "Body must be relayed intact")
    }

    func testOversizedContentLengthReturns413() async throws {
        // A declared body over maxRequestBodyBytes must be rejected before any of
        // it is read — so no upstream handler is configured; the request must never
        // reach it. Sending only the headers (no body) is enough: the upfront guard
        // throws as soon as Content-Length is parsed.
        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        let oversized = HTTPProxyHandler.maxRequestBodyBytes + 1
        let request = "POST /upload HTTP/1.1\r\nHost: localhost:8443\r\nContent-Length: \(oversized)\r\n\r\n"
        try await send(Data(request.utf8), on: client)

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 413"),
            "Oversized Content-Length must yield 413 Payload Too Large; got: \(responseStr.prefix(40))"
        )
    }

    func testRelayResponseWithoutContentLength() async throws {
        // Simulates the SSE scan-status endpoint: no Content-Length from upstream.
        // data(for:) buffers the full body before writing; the handler always adds
        // Content-Length: body.count (accurate after buffering) and Connection: close.
        // The browser receives a complete response rather than a live SSE feed; this
        // is acceptable because feedBack's startup-status stream completes quickly
        // when the server is already running (the normal integration scenario).
        let responseBody = Data("data: scanning\n\n".utf8)
        MockURLProtocol.handler = { _ in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/status")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            ))
            return (responseBody, response)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        try await send(Data("GET /status HTTP/1.1\r\nHost: localhost:8443\r\n\r\n".utf8), on: client)

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(responseStr.hasPrefix("HTTP/1.1 200"))
        XCTAssertTrue(
            responseStr.lowercased().contains("content-length: \(responseBody.count)"),
            "Must add Content-Length equal to the buffered body size"
        )
        XCTAssertFalse(
            responseStr.lowercased().contains("transfer-encoding:"),
            "Must not add Transfer-Encoding"
        )
        XCTAssertTrue(
            responseStr.lowercased().contains("connection: close"),
            "Must add Connection: close"
        )
        XCTAssertTrue(responseStr.hasSuffix("data: scanning\n\n"), "Body must be relayed intact")
    }

    func testRelayPreservesContentType() async throws {
        let ct = "audio/ogg; codecs=vorbis"
        MockURLProtocol.handler = { _ in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/stems/guitar.ogg")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": ct, "Content-Length": "4"]
            ))
            return (Data([0x4F, 0x67, 0x67, 0x53]), response)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        try await send(
            Data("GET /stems/guitar.ogg HTTP/1.1\r\nHost: localhost:8443\r\n\r\n".utf8),
            on: client
        )

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""
        XCTAssertTrue(
            responseStr.contains("Content-Type: \(ct)"),
            "Content-Type must be forwarded verbatim — got:\n\(responseStr)"
        )
    }

    func testLargeBodyRelayedCorrectly() async throws {
        // Body is 3× the 65536-byte flush threshold in relayResponse.
        // This exercises the chunked-flush path and verifies the full body is
        // delivered correctly — the correctness invariant of non-buffered streaming.
        //
        // Non-buffering design: relayResponse uses URLSession.bytes(for:) (AsyncBytes)
        // rather than data(for:), and flushes to the NWConnection in 64 KiB chunks.
        // Full in-memory buffering would require the entire body before the first byte
        // is written; this implementation begins writing as soon as 64 KiB has arrived.
        let bodySize = 65536 * 3
        let bodyBytes = Data(repeating: 0xAB, count: bodySize)

        MockURLProtocol.handler = { _ in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/stems/large.ogg")!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "audio/ogg",
                    "Content-Length": "\(bodySize)",
                ]
            ))
            return (bodyBytes, response)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        try await send(
            Data("GET /stems/large.ogg HTTP/1.1\r\nHost: localhost:8443\r\n\r\n".utf8),
            on: client
        )

        let response = await receiveAll(from: client)

        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = response.range(of: separator) else {
            XCTFail("Response missing header/body separator")
            return
        }
        let receivedBody = response[sepRange.upperBound...]

        XCTAssertEqual(receivedBody.count, bodySize, "Relayed body length must equal upstream body length")
        XCTAssertEqual(Data(receivedBody), bodyBytes, "Relayed body bytes must be identical to upstream body")
    }

    func testUpstreamUnreachableReturns502() async throws {
        MockURLProtocol.handler = { _ in
            throw URLError(.cannotConnectToHost)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        try await send(Data("GET / HTTP/1.1\r\nHost: localhost:8443\r\n\r\n".utf8), on: client)

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 502"),
            "Upstream connection failure must produce a 502 — got: \(responseStr.prefix(30))"
        )
    }

    func testInvalidHTTPRequestReturns400() async throws {
        // The handler must not crash on an unparseable request; it must write 400
        // and close the connection cleanly.
        MockURLProtocol.handler = nil

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        // Single-token request line: parseRequest throws HTTPProxyHandlerError.invalidRequest.
        try await send(Data("BADTOKEN\r\n\r\n".utf8), on: client)

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 400"),
            "Unparseable request must produce a 400 — got: \(responseStr.prefix(30))"
        )
    }

    // MARK: - Byte-range parsing (pure)

    func testParseByteRangeOpenEnded() {
        let r = HTTPProxyHandler.parseByteRange("bytes=44-", totalLength: 44144)
        XCTAssertEqual(r?.start, 44)
        XCTAssertEqual(r?.end, 44143)
    }

    func testParseByteRangeExplicitEnd() {
        let r = HTTPProxyHandler.parseByteRange("bytes=0-43", totalLength: 44144)
        XCTAssertEqual(r?.start, 0)
        XCTAssertEqual(r?.end, 43)
    }

    func testParseByteRangeSuffix() {
        let r = HTTPProxyHandler.parseByteRange("bytes=-100", totalLength: 1000)
        XCTAssertEqual(r?.start, 900)
        XCTAssertEqual(r?.end, 999)
    }

    func testParseByteRangeClampsEndToLength() {
        let r = HTTPProxyHandler.parseByteRange("bytes=10-99999", totalLength: 1000)
        XCTAssertEqual(r?.start, 10)
        XCTAssertEqual(r?.end, 999)
    }

    func testParseByteRangeRejectsInvalid() {
        XCTAssertNil(HTTPProxyHandler.parseByteRange(nil, totalLength: 1000))
        XCTAssertNil(HTTPProxyHandler.parseByteRange("bytes=abc", totalLength: 1000))       // no dash
        XCTAssertNil(HTTPProxyHandler.parseByteRange("bytes=0-10,20-30", totalLength: 1000)) // multi-range
        XCTAssertNil(HTTPProxyHandler.parseByteRange("bytes=2000-", totalLength: 1000))     // start >= total
        XCTAssertNil(HTTPProxyHandler.parseByteRange("items=0-10", totalLength: 1000))      // wrong unit
        XCTAssertNil(HTTPProxyHandler.parseByteRange("bytes=", totalLength: 1000))          // empty spec
    }

    // MARK: - Range / 206 over the transcoded WAV

    private var tinyOGGURL: URL {
        Bundle(for: type(of: self)).url(forResource: "tiny", withExtension: "ogg")!
    }

    /// Split a raw HTTP response into (headerText, body).
    private func splitResponse(_ response: Data) throws -> (header: String, body: Data) {
        let sep = Data("\r\n\r\n".utf8)
        let range = try XCTUnwrap(response.range(of: sep), "response missing header/body separator")
        let header = String(data: response[..<range.lowerBound], encoding: .utf8) ?? ""
        return (header, Data(response[range.upperBound...]))
    }

    /// Drive one OGG request (optionally with a Range header) through the proxy,
    /// with the real tiny.ogg as the upstream body, and return the raw response.
    private func requestTinyOGG(rangeHeader: String?) async throws -> Data {
        let ogg = try Data(contentsOf: tinyOGGURL)
        MockURLProtocol.handler = { _ in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: URL(string: "http://127.0.0.1:8000/stems/guitar.ogg")!,
                statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "audio/ogg", "Content-Length": "\(ogg.count)"]
            ))
            return (ogg, response)
        }
        defer { MockURLProtocol.handler = nil }

        let (client, server) = try await makeConnectedTCPPair()
        let handler = HTTPProxyHandler(upstreamBaseURL: URL(string: "http://127.0.0.1:8000")!)
        let session = makeMockSession()
        let handlerTask = Task { await handler.handle(server, urlSession: session) }
        defer { handlerTask.cancel() }

        await Task.yield()
        var req = "GET /stems/guitar.ogg HTTP/1.1\r\nHost: localhost:8443\r\n"
        if let rangeHeader { req += "Range: \(rangeHeader)\r\n" }
        req += "\r\n"
        try await send(Data(req.utf8), on: client)
        return await receiveAll(from: client)
    }

    func testNoRangeServesFull200WithAcceptRanges() async throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        let (header, body) = try splitResponse(try await requestTinyOGG(rangeHeader: nil))
        XCTAssertTrue(header.hasPrefix("HTTP/1.1 200"), "no Range → 200; got: \(header.prefix(40))")
        XCTAssertTrue(header.contains("Content-Type: audio/wav"))
        XCTAssertTrue(header.contains("Accept-Ranges: bytes"), "200 must advertise range support")
        XCTAssertTrue(header.contains("Content-Length: \(fullWav.count)"))
        XCTAssertEqual(body, fullWav, "full body is the whole transcoded WAV")
    }

    func testRangeReturns206PartialPCM() async throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        let total = fullWav.count
        let (header, body) = try splitResponse(try await requestTinyOGG(rangeHeader: "bytes=44-"))
        XCTAssertTrue(header.hasPrefix("HTTP/1.1 206"), "Range → 206; got: \(header.prefix(40))")
        XCTAssertTrue(header.contains("Content-Type: audio/wav"))
        XCTAssertTrue(header.contains("Accept-Ranges: bytes"))
        XCTAssertTrue(header.contains("Content-Range: bytes 44-\(total - 1)/\(total)"), "got:\n\(header)")
        XCTAssertTrue(header.contains("Content-Length: \(total - 44)"))
        XCTAssertEqual(body.count, total - 44)
        XCTAssertEqual(body, Data(fullWav[44...]), "PCM slice matches a full decode (seek-accurate)")
    }

    func testRangeWithinHeaderReturnsHeaderBytes() async throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        let (header, body) = try splitResponse(try await requestTinyOGG(rangeHeader: "bytes=0-43"))
        XCTAssertTrue(header.hasPrefix("HTTP/1.1 206"))
        XCTAssertTrue(header.contains("Content-Range: bytes 0-43/\(fullWav.count)"))
        XCTAssertEqual(body.count, 44)
        XCTAssertEqual(body, Data(fullWav[0..<44]), "in-header range returns the 44-byte WAV header")
    }

    func testMidStreamRangeIsSeekAccurate() async throws {
        let ogg = try Data(contentsOf: tinyOGGURL)
        let fullWav = try XCTUnwrap(OGGDecoder.decodeToWAV(ogg))
        // tiny.ogg is mono 16-bit → 2 bytes/sample. Seek to sample 1000.
        let start = 44 + 1000 * 2
        let (header, body) = try splitResponse(try await requestTinyOGG(rangeHeader: "bytes=\(start)-"))
        XCTAssertTrue(header.hasPrefix("HTTP/1.1 206"))
        XCTAssertTrue(header.contains("Content-Range: bytes \(start)-\(fullWav.count - 1)/\(fullWav.count)"))
        XCTAssertEqual(body, Data(fullWav[start...]), "PCM from sample 1000 matches a full decode")
    }
}
