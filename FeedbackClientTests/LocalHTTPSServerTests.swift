// LocalHTTPSServerTests.swift
// FeedbackClientTests

import XCTest
@testable import FeedbackClient

final class LocalHTTPSServerTests: XCTestCase {

    // MARK: - .ready in Simulator

    /// Verifies that `LocalHTTPSServer.start()` returns without throwing and that
    /// `NWListener` configured with TLS via a Keychain `SecIdentity` reaches `.ready`
    /// in the iOS Simulator.
    ///
    /// This is the empirical resolution of a planning open question: it was not verified
    /// in advance whether `NWListener` + TLS via `SecIdentity` actually reaches `.ready`
    /// in the Simulator (vs. requiring a physical device). If this test fails or hangs,
    /// the failure reason (timeout, thrown error, specific `NWListener.State` observed)
    /// is new information that affects the project's Phase 2 testing strategy.
    func testListenerReachesReadyInSimulator() async throws {
        let server = LocalHTTPSServer()
        addTeardownBlock { await server.stop() }

        // start() returns only after the listener reaches .ready; any other terminal
        // state (.failed, .cancelled) causes start() to throw instead.
        let _ = try await server.start()
    }

    // MARK: - stop() terminates the stream

    /// Verifies that `stop()` causes any `for await` loop over the connection stream to
    /// exit cleanly.
    ///
    /// This is the most important correctness property of `LocalHTTPSServer`: if
    /// `connectionContinuation.finish()` is not called (or is called in the wrong order),
    /// any consumer's `for await` loop hangs indefinitely on shutdown. The test uses a
    /// timeout-guarded expectation rather than an unguarded loop to ensure the suite
    /// cannot hang even if the property is violated.
    func testStopTerminatesConnectionStream() async throws {
        let server = LocalHTTPSServer()
        let stream = try await server.start()

        await server.stop()

        // The for-await loop must exit because stop() called connectionContinuation.finish().
        // Race it against a 5-second timeout: the test fails cleanly instead of hanging.
        let terminated = expectation(description: "connection stream terminates after stop()")
        Task {
            for await _ in stream { }
            terminated.fulfill()
        }
        await fulfillment(of: [terminated], timeout: 5)
    }
}
