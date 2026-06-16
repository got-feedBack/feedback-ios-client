// LocalHTTPSServer.swift
// FeedbackClient

import Foundation
import Network
import Security

/// Errors thrown during local HTTPS server setup and operation.
enum LocalHTTPSServerError: Error, LocalizedError {
    /// The `NWListener` could not be constructed; the reason is included.
    case listenerConstructionFailed(String)
    /// The listener entered the `.failed` state; the underlying `NWError` is included.
    case listenerFailed(NWError)

    var errorDescription: String? {
        switch self {
        case .listenerConstructionFailed(let reason):
            return "Failed to construct NWListener: \(reason)"
        case .listenerFailed(let error):
            return "NWListener failed: \(error.localizedDescription)"
        }
    }
}

/// Local HTTPS server listening on `127.0.0.1:8443`.
///
/// Single-use: create one per "Connect" attempt, call `start()` to receive the
/// accepted-connection stream, and call `stop()` to tear down. Calling `start()` a
/// second time on an already-started instance, or `stop()` before `start()`, has no
/// defined behaviour beyond "doesn't crash".
actor LocalHTTPSServer {

    private var listener: NWListener?
    private var connectionContinuation: AsyncStream<NWConnection>.Continuation?

    /// Start the HTTPS listener and return a stream of accepted connections.
    ///
    /// Binds exclusively to `127.0.0.1:8443` (loopback only — not all interfaces).
    /// TLS is configured with the Keychain-resident identity from `IdentityProvisioner`.
    /// Returns only after the listener reaches `.ready`.
    ///
    /// - Returns: An `AsyncStream<NWConnection>` that yields each accepted `NWConnection`.
    ///   Iterate with `for await connection in stream { }`. Ends when `stop()` is called.
    /// - Throws: `IdentityProvisionerError` if the TLS identity cannot be provisioned.
    /// - Throws: `LocalHTTPSServerError` if the listener cannot be constructed or reaches `.failed`.
    func start() async throws -> AsyncStream<NWConnection> {
        // Step 1: obtain the TLS identity from the Keychain.
        let identity = try IdentityProvisioner.provisionIdentity()

        // Step 2: configure TLS options with the identity.
        let tlsOptions = NWProtocolTLS.Options()
        guard let secIdentity = sec_identity_create(identity) else {
            throw LocalHTTPSServerError.listenerConstructionFailed(
                "sec_identity_create returned nil for the provisioned SecIdentity"
            )
        }
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)

        // Step 3: build NWParameters — TLS over TCP, loopback only.
        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        // Bind to loopback only; never expose the server on any external interface.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8443)

        // Step 4: construct the listener.
        // Do NOT also pass `on: 8443` here — specifying the port in both the constructor
        // and in requiredLocalEndpoint (above) causes NWError EINVAL. requiredLocalEndpoint
        // is the single source of truth for both the host (127.0.0.1) and the port (8443).
        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            throw LocalHTTPSServerError.listenerConstructionFailed(error.localizedDescription)
        }

        // Step 5a: connection stream.
        // AsyncStream.makeStream() requires iOS 17+; use the build-closure form for iOS 16.6.
        var capturedConnCont: AsyncStream<NWConnection>.Continuation!
        let connectionStream = AsyncStream<NWConnection> { cont in
            // SAFETY: AsyncStream's build closure is called synchronously before init
            // returns, so capturedConnCont is non-nil by the time this statement completes.
            capturedConnCont = cont
        }
        // SAFETY: synchronous closure guarantee above — capturedConnCont is non-nil here.
        let connCont = capturedConnCont!

        // Step 5b: internal state stream for the ready/failed await below.
        // Using AsyncStream<NWListener.State> rather than withCheckedThrowingContinuation
        // avoids the need for NWListener to be Sendable at a @Sendable closure capture site.
        var capturedStateCont: AsyncStream<NWListener.State>.Continuation!
        let stateStream = AsyncStream<NWListener.State> { cont in
            // SAFETY: same synchronous-closure guarantee as above.
            capturedStateCont = cont
        }
        // SAFETY: synchronous closure guarantee above — capturedStateCont is non-nil here.
        let stateCont = capturedStateCont!

        // Store references on the actor before any suspension so stop() can clean up
        // even if called while start() is awaiting the .ready transition below.
        self.connectionContinuation = connCont
        self.listener = newListener

        // Step 6: wire handlers.
        newListener.stateUpdateHandler = { state in
            stateCont.yield(state)
            switch state {
            case .ready, .failed, .cancelled:
                // Terminal or externally-imposed-stop state: end the state stream so
                // the for-await below exits. .waiting and .setup are non-terminal.
                stateCont.finish()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { connection in
            connCont.yield(connection)
        }

        // Step 7: start the listener on a background queue.
        newListener.start(queue: .global(qos: .userInitiated))

        // Step 8: await the first terminal state.
        for await state in stateStream {
            switch state {
            case .ready:
                // Step 9: listener is up — return the connection stream to the caller.
                return connectionStream
            case .failed(let error):
                throw LocalHTTPSServerError.listenerFailed(error)
            case .cancelled:
                // stop() was called before .ready was reached.
                throw LocalHTTPSServerError.listenerConstructionFailed(
                    "Listener was cancelled before reaching .ready"
                )
            default:
                // .setup, .waiting — transient; keep waiting.
                continue
            }
        }

        // Reachable only if the state stream finished without a terminal state (defensive).
        throw LocalHTTPSServerError.listenerConstructionFailed(
            "Listener state stream ended without reaching .ready, .failed, or .cancelled"
        )
    }

    /// Stop the listener and terminate the connection stream.
    ///
    /// The ordering — cancel listener, finish stream, clear references — is intentional.
    /// `AsyncStream.Continuation.finish()` is not called automatically by anything; if
    /// this method does not call it, any `for await` consumer of the stream hangs
    /// indefinitely on shutdown.
    func stop() async {
        listener?.cancel()
        connectionContinuation?.finish()
        listener = nil
        connectionContinuation = nil
    }
}
