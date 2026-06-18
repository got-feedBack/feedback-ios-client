// FeedbackWebViewTests.swift
// FeedbackClientTests

import XCTest
import WebKit
@testable import FeedbackClient

final class FeedbackWebViewTests: XCTestCase {

    // MARK: - Configuration tests

    // Phase 3 (branch phase-3/cdn-access, commit ac1a767) intentionally removed
    // `limitsNavigationsToAppBoundDomains = true` so that WKWebView can reach CDN
    // hosts used by feedBack plugins (alphaTab, Google Fonts). The property now
    // holds its WebKit default of `false`. This test guards against accidentally
    // re-enabling the restriction, which would silently break all CDN subresource loads.
    @MainActor
    func testLimitsNavigationsToAppBoundDomains() {
        let config = makeFeedbackWebViewConfiguration()
        XCTAssertFalse(config.limitsNavigationsToAppBoundDomains)
    }

    // MARK: - WKUIDelegate tests

    /// Verifies that `FeedbackUIDelegate` returns `.grant` for any media capture request.
    ///
    /// `WKSecurityOrigin` and `WKFrameInfo` have no public initializers and cannot be
    /// instantiated in test code. The delegate implementation ignores both parameters
    /// and returns `.grant` unconditionally, so we provide stubs by reinterpreting
    /// live `NSObject` pointers via `Unmanaged` / `UnsafeRawPointer`.
    ///
    /// `unsafeBitCast(NSObject(), to: WKSecurityOrigin.self)` triggers a compiler
    /// warning ("can be replaced with `unsafeDowncast`"), but `unsafeDowncast` would
    /// trip its debug precondition because `NSObject()` is not a `WKSecurityOrigin`.
    /// Routing through `Unmanaged` avoids both the warning and the debug assertion.
    ///
    /// SAFETY: the delegate body returns `.grant` without calling any method on `origin`
    /// or `frame`. No ObjC messaging to these stubs occurs after the pointer reinterpret.
    @MainActor
    func testMediaCapturePermissionDecisionReceivesGrant() async {
        let delegate = FeedbackUIDelegate()

        let origObj1 = NSObject()
        let origObj2 = NSObject()
        let stubOrigin = Unmanaged<WKSecurityOrigin>.fromOpaque(
            Unmanaged.passUnretained(origObj1).toOpaque()
        ).takeUnretainedValue()
        let stubFrame = Unmanaged<WKFrameInfo>.fromOpaque(
            Unmanaged.passUnretained(origObj2).toOpaque()
        ).takeUnretainedValue()

        let webView = WKWebView()

        let decision = await delegate.webView(
            webView,
            decideMediaCapturePermissionsFor: stubOrigin,
            initiatedBy: stubFrame,
            type: .microphone
        )

        XCTAssertEqual(decision, .grant)
        // Keep origObj1 / origObj2 alive past the await so the stubs remain valid
        // across the async suspension point.
        withExtendedLifetime((origObj1, origObj2)) {}
    }
}
