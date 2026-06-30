// WebSocketProxyHandler.swift
// FeedbackClient

import Foundation
import Network

/// Relays a WebSocket session between a WKWebView client (`NWConnection`) and
/// the feedBack upstream server (`URLSessionWebSocketTask`).
///
/// Called by `ProxySession` after `WebSocketHandshakeHandler` has completed the
/// RFC 6455 handshake with the client and sent the `101 Switching Protocols`
/// response. At that point the `NWConnection` is in raw WebSocket frame mode.
///
/// ## Frame relay direction
/// - **Client → upstream**: raw RFC 6455 frames arrive on `NWConnection`
///   (always masked, per RFC 6455 §5.3); the codec unmasks them and forwards
///   via `URLSessionWebSocketTask.send()`.
/// - **Upstream → client**: `URLSessionWebSocketTask.receive()` returns whole
///   decoded messages; the codec re-frames them as unmasked server→client frames
///   and writes them to `NWConnection`.
///
/// ## No frame buffering
/// Each `task.receive()` result is written to the `NWConnection` immediately.
/// Frames from the client are forwarded as soon as a complete frame is parsed
/// from the receive buffer. Neither direction accumulates frames in an array.
/// This is required because the highway WebSocket streams large sequential
/// payloads before sending `ready` — see PLAN.md Phase 3 "Key implementation
/// constraint".
struct WebSocketProxyHandler {
    let upstreamBaseURL: URL

    /// Maximum bytes buffered while waiting for a complete frame from the client.
    ///
    /// Matches `WebSocketFrameCodec.maxPayloadBytes` plus enough headroom for the
    /// largest possible frame header (10-byte extended + 4-byte mask = 14 bytes)
    /// and one full 65 536-byte receive chunk already in flight.
    private static let maxFrameBufferBytes = WebSocketFrameCodec.maxPayloadBytes + 65_536

    /// Relay frames between the already-handshaked client connection and the
    /// upstream WebSocket endpoint at `path`.
    ///
    /// - Parameters:
    ///   - connection: `NWConnection` to the WKWebView client. Must already be
    ///     started and have completed the WS handshake (101 sent).
    ///   - path: Request-target from the upgrade request (e.g. `/ws/highway/foo.sloppak`).
    ///   - urlSession: Used to create the upstream `URLSessionWebSocketTask`.
    ///
    /// Returns when either side closes cleanly or the enclosing `Task` is cancelled.
    /// The caller is responsible for cancelling `connection` after this returns.
    func relay(_ connection: NWConnection, path: String, urlSession: URLSession) async {
        guard let wsURL = makeUpstreamURL(path: path) else { return }

        let task = urlSession.webSocketTask(with: wsURL)
        task.resume()

        await withTaskGroup(of: Void.self) { group in
            // Child A: client → upstream
            group.addTask {
                await relayClientToUpstream(connection: connection, task: task)
                task.cancel(with: .normalClosure, reason: nil)
            }

            // Child B: upstream → client
            group.addTask {
                await relayUpstreamToClient(task: task, connection: connection)
            }

            // The first child to return triggers cancellation of the other.
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - URL construction

    private func makeUpstreamURL(path: String) -> URL? {
        guard var components = URLComponents(url: upstreamBaseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        // Swap the HTTP scheme to WebSocket scheme. feedBack upstream is plain HTTP/WS.
        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        if let targetComponents = URLComponents(string: path) {
            components.path = targetComponents.path.isEmpty ? "/" : targetComponents.path
            components.query = targetComponents.query
        } else {
            components.path = path
            components.query = nil
        }
        return components.url
    }

    // MARK: - Client → upstream relay

    private func relayClientToUpstream(
        connection: NWConnection,
        task: URLSessionWebSocketTask
    ) async {
        var frameBuffer = Data()

        while !Task.isCancelled {
            let chunk = await receiveChunk(from: connection)
            if chunk.isEmpty { break }
            // Disconnect if the client is forcing more buffering than one max frame.
            guard frameBuffer.count + chunk.count <= Self.maxFrameBufferBytes else { break }
            frameBuffer.append(chunk)

            // Track how many bytes have been consumed so we can trim in one pass
            // rather than copying the entire remaining buffer after each frame.
            var offset = 0
            while let (frame, consumed) = WebSocketFrameCodec.parseFrame(from: frameBuffer.dropFirst(offset)) {
                offset += consumed

                switch frame.opcode {
                case .text:
                    let text = String(decoding: frame.payload, as: UTF8.self)
                    guard (try? await task.send(.string(text))) != nil else { return }

                case .binary:
                    guard (try? await task.send(.data(frame.payload))) != nil else { return }

                case .ping:
                    // RFC 6455 §5.5.2: respond with a pong immediately.
                    let pong = WebSocketFrameCodec.encodeFrame(opcode: .pong, payload: frame.payload)
                    guard (try? await send(data: pong, to: connection)) != nil else { return }

                case .close:
                    // Echo the close frame to the client, then close the upstream.
                    let echo = WebSocketFrameCodec.closeFrame(code: closeCode(from: frame.payload))
                    try? await send(data: echo, to: connection)
                    return

                case .pong, .continuation:
                    // Pong: unsolicited pongs are valid (RFC 6455 §5.5.3); ignore.
                    // Continuation: WKWebView does not fragment messages; safe to drop.
                    break
                }
            }
            if offset > 0 { frameBuffer.removeFirst(offset) }
        }
    }

    // MARK: - Upstream → client relay

    private func relayUpstreamToClient(
        task: URLSessionWebSocketTask,
        connection: NWConnection
    ) async {
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                // Upstream closed or errored — send a clean close frame to the client.
                let close = WebSocketFrameCodec.closeFrame(code: 1001)
                try? await send(data: close, to: connection)
                return
            }

            let frame: Data
            switch message {
            case .string(let text):
                let payload = Data(text.utf8)
                frame = WebSocketFrameCodec.encodeFrame(opcode: .text, payload: payload)
            case .data(let payload):
                frame = WebSocketFrameCodec.encodeFrame(opcode: .binary, payload: payload)
            @unknown default:
                continue
            }

            guard (try? await send(data: frame, to: connection)) != nil else { return }
        }
    }

    // MARK: - NWConnection helpers

    private func receiveChunk(from connection: NWConnection) async -> Data {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
    }

    private func send(data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    // MARK: - Close code extraction

    /// Extract the RFC 6455 close status code from a close frame's payload.
    /// Returns 1000 (Normal Closure) if the payload is absent or malformed.
    private func closeCode(from payload: Data) -> UInt16 {
        guard payload.count >= 2 else { return 1000 }
        return (UInt16(payload[payload.startIndex]) << 8) | UInt16(payload[payload.startIndex + 1])
    }
}
