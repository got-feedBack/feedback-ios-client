// WebSocketHandshakeHandlerTests.swift
// FeedbackClientTests

import XCTest
import Network
@testable import FeedbackClient

final class WebSocketHandshakeHandlerTests: XCTestCase {

    // MARK: - Helpers

    /// Create a connected plain-TCP pair for integration tests.
    ///
    /// Mirrors the same helper in HTTPProxyHandlerTests. The server connection is NOT
    /// started — the test is responsible for starting it (and registering it for
    /// teardown, since WebSocketHandshakeHandler.handle() does NOT cancel the
    /// connection on success, unlike HTTPProxyHandler.handle()).
    /// The client connection IS started and reaches .ready before this returns.
    private func makeConnectedTCPPair() async throws -> (client: NWConnection, server: NWConnection) {
        let listener = try NWListener(using: .tcp)

        var capturedListenerStateCont: AsyncStream<NWListener.State>.Continuation!
        let listenerStateStream = AsyncStream<NWListener.State> { cont in
            // SAFETY: build closure runs synchronously before init returns.
            capturedListenerStateCont = cont
        }
        let listenerStateCont = capturedListenerStateCont!

        var capturedConnCont: AsyncStream<NWConnection>.Continuation!
        let connStream = AsyncStream<NWConnection> { cont in
            // SAFETY: same synchronous-closure guarantee.
            capturedConnCont = cont
        }
        let connCont = capturedConnCont!

        listener.stateUpdateHandler = { state in
            listenerStateCont.yield(state)
            switch state {
            case .ready, .failed, .cancelled: listenerStateCont.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { conn in connCont.yield(conn) }
        listener.start(queue: .global(qos: .utility))

        for await state in listenerStateStream {
            switch state {
            case .ready: break
            case .failed(let error): listener.cancel(); throw error
            case .cancelled: throw XCTSkip("listener cancelled before .ready")
            default: continue
            }
            break
        }

        guard let port = listener.port else {
            listener.cancel(); throw XCTSkip("listener port unavailable")
        }

        let clientConn = NWConnection(to: .hostPort(host: "127.0.0.1", port: port), using: .tcp)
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
            case .ready, .failed, .cancelled: clientStateCont.finish()
            default: break
            }
        }
        clientConn.start(queue: .global(qos: .utility))

        var serverConn: NWConnection?
        for await conn in connStream {
            serverConn = conn
            connCont.finish()
            break
        }

        for await state in clientStateStream {
            switch state {
            case .ready: break
            case .failed(let error): listener.cancel(); throw error
            case .cancelled: throw XCTSkip("client connection cancelled before .ready")
            default: continue
            }
            break
        }

        listener.cancel()
        guard let server = serverConn else { throw XCTSkip("no server connection received") }
        return (client: clientConn, server: server)
    }

    /// Receive one chunk (up to 65536 bytes) from `connection`. Returns empty `Data` on EOF or error.
    private func receiveChunk(from connection: NWConnection) async -> Data {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
    }

    /// Receive data from `connection` until the HTTP header block terminator (\r\n\r\n) appears.
    ///
    /// Used by integration tests that verify the 101 response: because the handshake handler
    /// leaves the connection open after sending 101, `receiveAll` would hang waiting for EOF.
    private func receiveResponseHeaders(from connection: NWConnection) async -> Data {
        var buffer = Data()
        let terminator = Data("\r\n\r\n".utf8)
        while buffer.range(of: terminator) == nil {
            let chunk = await receiveChunk(from: connection)
            if chunk.isEmpty { break }
            buffer.append(chunk)
        }
        return buffer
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

    // MARK: - Upgrade detection (unit tests — no network)

    func testIsWebSocketUpgradeBasicCase() {
        let raw = "GET /ws/test HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 13\r\n\r\n"
        XCTAssertTrue(WebSocketHandshakeHandler.isWebSocketUpgrade(Data(raw.utf8)))
    }

    func testIsWebSocketUpgradeCaseInsensitiveHeaderName() {
        // Header name in uppercase must still match.
        let raw = "GET /ws/test HTTP/1.1\r\nUPGRADE: websocket\r\n\r\n"
        XCTAssertTrue(WebSocketHandshakeHandler.isWebSocketUpgrade(Data(raw.utf8)))
    }

    func testIsWebSocketUpgradeCaseInsensitiveHeaderValue() {
        // Header value in mixed case must still match.
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: WebSocket\r\n\r\n"
        XCTAssertTrue(WebSocketHandshakeHandler.isWebSocketUpgrade(Data(raw.utf8)))
    }

    func testIsNotWebSocketUpgradeForPlainHTTPRequest() {
        let raw = "GET /api/songs HTTP/1.1\r\nHost: localhost:8443\r\nAccept: */*\r\n\r\n"
        XCTAssertFalse(WebSocketHandshakeHandler.isWebSocketUpgrade(Data(raw.utf8)))
    }

    func testIsNotWebSocketUpgradeForH2Upgrade() {
        // "Upgrade: h2c" must not match.
        let raw = "GET / HTTP/1.1\r\nUpgrade: h2c\r\n\r\n"
        XCTAssertFalse(WebSocketHandshakeHandler.isWebSocketUpgrade(Data(raw.utf8)))
    }

    // MARK: - Handshake request parsing (unit tests — no network)

    func testParseHandshakeRequestSuccess() throws {
        let raw = "GET /ws/highway/test.feedpak HTTP/1.1\r\nHost: localhost:8443\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        let request = try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))
        XCTAssertEqual(request.path, "/ws/highway/test.feedpak")
        XCTAssertEqual(request.key, "dGhlIHNhbXBsZSBub25jZQ==")
    }

    func testParseHandshakeRequestRejectsNonGETMethod() {
        let raw = "POST /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 13\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.invalidMethod = error else {
                XCTFail("Expected .invalidMethod, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestRejectsMissingUpgradeHeader() {
        // No Upgrade header at all.
        let raw = "GET /ws/test HTTP/1.1\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 13\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.missingUpgradeHeader = error else {
                XCTFail("Expected .missingUpgradeHeader, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestRejectsMissingConnectionUpgrade() {
        // Connection header absent.
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 13\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.missingConnectionUpgrade = error else {
                XCTFail("Expected .missingConnectionUpgrade, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestConnectionWithMultipleTokens() throws {
        // "keep-alive, Upgrade" must be accepted — the Upgrade token is present.
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 13\r\n\r\n"
        let request = try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))
        XCTAssertEqual(request.key, "abc")
    }

    func testParseHandshakeRequestRejectsMissingSecWebSocketKey() {
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.missingSecWebSocketKey = error else {
                XCTFail("Expected .missingSecWebSocketKey, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestRejectsWrongVersion() {
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 14\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.unsupportedVersion = error else {
                XCTFail("Expected .unsupportedVersion, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestRejectsAbsentVersion() {
        let raw = "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\n\r\n"
        XCTAssertThrowsError(try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))) { error in
            guard case WebSocketHandshakeError.unsupportedVersion = error else {
                XCTFail("Expected .unsupportedVersion, got \(error)")
                return
            }
        }
    }

    func testParseHandshakeRequestHeadersAreCaseInsensitive() throws {
        // All required header names in uppercase.
        let raw = "GET /ws/test HTTP/1.1\r\nUPGRADE: websocket\r\nCONNECTION: Upgrade\r\nSEC-WEBSOCKET-KEY: abc123\r\nSEC-WEBSOCKET-VERSION: 13\r\n\r\n"
        let request = try WebSocketHandshakeHandler.parseHandshakeRequest(Data(raw.utf8))
        XCTAssertEqual(request.key, "abc123")
    }

    // MARK: - Accept key computation (unit tests — RFC 6455 known-answer)

    /// RFC 6455 §1.3 specifies a concrete example:
    ///   Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==
    ///   → Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=
    ///
    /// This is a fixed, specification-mandated test vector — not a loose assertion.
    func testComputeAcceptKeyRFC6455KnownAnswer() {
        let key = "dGhlIHNhbXBsZSBub25jZQ=="
        let expected = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        XCTAssertEqual(
            WebSocketHandshakeHandler.computeAcceptKey(for: key),
            expected,
            "RFC 6455 §1.3 known-answer test failed"
        )
    }

    // MARK: - Integration: successful handshake over loopback TCP pair

    /// Verifies that a valid WS upgrade request produces a well-formed
    /// HTTP/1.1 101 response with the correct Sec-WebSocket-Accept over a
    /// real loopback NWConnection pair (plain TCP, no TLS).
    ///
    /// `WebSocketHandshakeHandler.handle()` is called directly here — ProxySession's
    /// routing and request-reading steps are simulated by passing rawRequest directly,
    /// matching how ProxySession will call the handler in production.
    func testHandshakeOverLoopbackTCPPair() async throws {
        let clientKey = "dGhlIHNhbXBsZSBub25jZQ=="  // RFC 6455 §1.3 test vector
        let rawRequest = Data(
            "GET /ws/test HTTP/1.1\r\nHost: localhost:8443\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(clientKey)\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8
        )

        let (client, server) = try await makeConnectedTCPPair()
        // handle() leaves the connection open on success — register server for teardown.
        addTeardownBlock { server.cancel() }

        server.start(queue: .global(qos: .userInitiated))

        let handler = WebSocketHandshakeHandler()
        // Hoist handler to a local let before Task{} — XCTestCase is not Sendable.
        let localHandler = handler
        let localRawRequest = rawRequest
        let handlerTask = Task {
            await localHandler.handle(server, rawRequest: localRawRequest)
        }
        addTeardownBlock { handlerTask.cancel() }

        // Wait for the handler to send the 101 response headers.
        let responseData = await receiveResponseHeaders(from: client)
        let responseStr = String(data: responseData, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 101 Switching Protocols"),
            "Expected 101 status line; got: \(responseStr.prefix(60))"
        )
        XCTAssertTrue(
            responseStr.lowercased().contains("upgrade: websocket"),
            "101 response must include Upgrade: websocket"
        )
        XCTAssertTrue(
            responseStr.lowercased().contains("connection: upgrade"),
            "101 response must include Connection: Upgrade"
        )

        let expectedAccept = WebSocketHandshakeHandler.computeAcceptKey(for: clientKey)
        XCTAssertTrue(
            responseStr.contains("Sec-WebSocket-Accept: \(expectedAccept)"),
            "Sec-WebSocket-Accept must equal base64(SHA-1(key + GUID)); expected \(expectedAccept)"
        )
    }

    // MARK: - Integration: invalid request produces 400 and closes connection

    /// Verifies that a WebSocket upgrade request missing Sec-WebSocket-Key produces
    /// a 400 response and closes the connection cleanly.
    func testHandshakeMissingKeyProduces400() async throws {
        let rawRequest = Data(
            "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8
        )

        let (client, server) = try await makeConnectedTCPPair()
        // handle() cancels the connection on failure — server teardown is handled by cancel().
        server.start(queue: .global(qos: .userInitiated))

        let handler = WebSocketHandshakeHandler()
        let localHandler = handler
        let localRawRequest = rawRequest
        let handlerTask = Task {
            await localHandler.handle(server, rawRequest: localRawRequest)
        }
        defer { handlerTask.cancel() }

        // handle() writes 400 and cancels the connection; receiveAll returns when closed.
        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 400"),
            "Missing Sec-WebSocket-Key must produce 400; got: \(responseStr.prefix(30))"
        )
    }

    /// Verifies that a WebSocket upgrade request with an unsupported version produces 400.
    func testHandshakeWrongVersionProduces400() async throws {
        let rawRequest = Data(
            "GET /ws/test HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: abc\r\nSec-WebSocket-Version: 8\r\n\r\n".utf8
        )

        let (client, server) = try await makeConnectedTCPPair()
        server.start(queue: .global(qos: .userInitiated))

        let handler = WebSocketHandshakeHandler()
        let localHandler = handler
        let localRawRequest = rawRequest
        let handlerTask = Task {
            await localHandler.handle(server, rawRequest: localRawRequest)
        }
        defer { handlerTask.cancel() }

        let response = await receiveAll(from: client)
        let responseStr = String(data: response, encoding: .utf8) ?? ""

        XCTAssertTrue(
            responseStr.hasPrefix("HTTP/1.1 400"),
            "Wrong Sec-WebSocket-Version must produce 400; got: \(responseStr.prefix(30))"
        )
    }
}
