// WebSocketHandshakeHandler.swift
// FeedbackClient

import CryptoKit
import Foundation
import Network

// MARK: - Errors

enum WebSocketHandshakeError: Error, LocalizedError {
    case invalidMethod(String)
    case missingUpgradeHeader
    case missingConnectionUpgrade
    case missingSecWebSocketKey
    case unsupportedVersion(String?)

    var errorDescription: String? {
        switch self {
        case .invalidMethod(let m):
            return "WebSocket handshake requires GET; received: \(m)"
        case .missingUpgradeHeader:
            return "Request must include Upgrade: websocket"
        case .missingConnectionUpgrade:
            return "Connection header must include the Upgrade token"
        case .missingSecWebSocketKey:
            return "Sec-WebSocket-Key header is absent"
        case .unsupportedVersion(let v):
            return "Sec-WebSocket-Version must be 13; received: \(v ?? "<absent>")"
        }
    }
}

// MARK: - Parsed handshake request

struct WebSocketHandshakeRequest: Sendable {
    /// The request-target from the upgrade request line (e.g. `/ws/highway/foo.feedpak`).
    let path: String
    let key: String
}

// MARK: - Handler

/// Performs the RFC 6455 §4.2.2 server-side WebSocket handshake on a connection
/// that ProxySession has already started and whose raw HTTP request bytes ProxySession
/// has already consumed from the NWConnection receive buffer.
///
/// On success, leaves the connection open and returns the parsed handshake
/// request (including the path) so `ProxySession` can attach the upstream
/// `URLSessionWebSocketTask` via `WebSocketProxyHandler`.
struct WebSocketHandshakeHandler {

    // MARK: - Upgrade detection

    /// Return true if `rawRequest` begins a WebSocket upgrade request.
    ///
    /// Detection is case-insensitive on both header name and value, per HTTP semantics.
    /// "Upgrade: WebSocket", "UPGRADE: websocket", etc. all return true. Only the
    /// header block (before the first \r\n\r\n) is inspected.
    static func isWebSocketUpgrade(_ rawRequest: Data) -> Bool {
        guard let str = String(data: rawRequest, encoding: .utf8) else { return false }
        let headerBlock: String
        if let range = str.range(of: "\r\n\r\n") {
            headerBlock = String(str[..<range.lowerBound])
        } else {
            headerBlock = str
        }
        for line in headerBlock.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "upgrade" && value == "websocket" { return true }
        }
        return false
    }

    // MARK: - Handle

    /// Perform the RFC 6455 WebSocket handshake on an already-started `NWConnection`.
    ///
    /// - Parameters:
    ///   - connection: An `NWConnection` already started by `ProxySession`.
    ///   - rawRequest: Full HTTP request bytes already read by `ProxySession` for routing.
    ///
    /// On success, sends `HTTP/1.1 101 Switching Protocols` and returns the parsed
    /// handshake request (including the path) so the caller can wire the upstream
    /// `URLSessionWebSocketTask`.
    ///
    /// On any validation failure, writes a 400 response, cancels the connection,
    /// and returns `nil`.
    func handle(_ connection: NWConnection, rawRequest: Data) async -> WebSocketHandshakeRequest? {
        do {
            let request = try Self.parseHandshakeRequest(rawRequest)
            let acceptKey = Self.computeAcceptKey(for: request.key)
            try await sendHandshakeResponse(acceptKey: acceptKey, to: connection)
            return request
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            await writeErrorResponse(status: 400, message: message, to: connection)
            connection.cancel()
            return nil
        }
    }

    // MARK: - RFC 6455 parsing

    /// Parse and validate a WebSocket upgrade request per RFC 6455 §4.2.1.
    ///
    /// Validates: method is GET; `Upgrade: websocket` (case-insensitive value);
    /// `Connection` includes the Upgrade token (comma-separated list per RFC 7230 §6.1);
    /// `Sec-WebSocket-Key` is present and non-empty; `Sec-WebSocket-Version` is "13".
    ///
    /// Exposed as `internal` so unit tests can call it directly with synthetic data.
    static func parseHandshakeRequest(_ data: Data) throws -> WebSocketHandshakeRequest {
        guard let str = String(data: data, encoding: .utf8) else {
            throw WebSocketHandshakeError.missingUpgradeHeader
        }
        let headerStr: String
        if let range = str.range(of: "\r\n\r\n") {
            headerStr = String(str[..<range.lowerBound])
        } else {
            headerStr = str
        }

        var lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw WebSocketHandshakeError.missingUpgradeHeader
        }
        lines.removeFirst()

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        let method = parts.first.map(String.init) ?? ""
        guard method.uppercased() == "GET" else {
            throw WebSocketHandshakeError.invalidMethod(method)
        }
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        // Collect headers with lowercased names for case-insensitive lookup.
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value  // last value wins for duplicates
        }

        guard headers["upgrade"]?.lowercased() == "websocket" else {
            throw WebSocketHandshakeError.missingUpgradeHeader
        }

        // Connection header is a comma-separated token list; "Upgrade" may appear
        // alongside tokens such as "keep-alive" (RFC 7230 §6.1).
        let connectionTokens = (headers["connection"] ?? "")
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard connectionTokens.contains("upgrade") else {
            throw WebSocketHandshakeError.missingConnectionUpgrade
        }

        guard let key = headers["sec-websocket-key"], !key.isEmpty else {
            throw WebSocketHandshakeError.missingSecWebSocketKey
        }

        guard headers["sec-websocket-version"] == "13" else {
            throw WebSocketHandshakeError.unsupportedVersion(headers["sec-websocket-version"])
        }

        return WebSocketHandshakeRequest(path: path, key: key)
    }

    // MARK: - Accept key computation

    /// Compute `Sec-WebSocket-Accept` per RFC 6455 §4.2.2:
    /// `base64(SHA-1(clientKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))`.
    ///
    /// SHA-1 is mandated by the RFC for this specific key-derivation step. It is
    /// not used for confidentiality or authentication — the accept key merely proves
    /// the server understood the upgrade request. `CryptoKit.Insecure.SHA1` is the
    /// correct API here and is not a violation of the project's general crypto
    /// conventions (see PLAN.md Phase 3 write-up).
    ///
    /// Exposed as `internal` so tests can verify the known-answer vector from RFC 6455 §1.3.
    static func computeAcceptKey(for clientKey: String) -> String {
        let input = clientKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
    }

    // MARK: - NWConnection helpers
    //
    // These mirror the private helpers in HTTPProxyHandler. They are intentionally
    // not shared — see PLAN.md Phase 3 "Parser-sharing decision" for the rationale.

    private func sendHandshakeResponse(acceptKey: String, to connection: NWConnection) async throws {
        var response = Data()
        response.append(Data("HTTP/1.1 101 Switching Protocols\r\n".utf8))
        response.append(Data("Upgrade: websocket\r\n".utf8))
        response.append(Data("Connection: Upgrade\r\n".utf8))
        response.append(Data("Sec-WebSocket-Accept: \(acceptKey)\r\n".utf8))
        response.append(Data("\r\n".utf8))
        try await send(data: response, to: connection)
    }

    private func send(data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func writeErrorResponse(status: Int, message: String, to connection: NWConnection) async {
        let body = Data(message.utf8)
        let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
        var response = Data()
        response.append(Data("HTTP/1.1 \(status) \(statusText)\r\n".utf8))
        response.append(Data("Content-Type: text/plain; charset=utf-8\r\n".utf8))
        response.append(Data("Content-Length: \(body.count)\r\n".utf8))
        response.append(Data("Connection: close\r\n".utf8))
        response.append(Data("\r\n".utf8))
        response.append(body)
        try? await send(data: response, to: connection)
    }
}
