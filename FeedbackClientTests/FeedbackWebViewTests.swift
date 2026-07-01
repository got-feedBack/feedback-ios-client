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

    /// Verifies `FeedbackUIDelegate`'s per-type media-capture decision: `.microphone`
    /// is granted, while `.camera` and `.cameraAndMicrophone` fall back to `.prompt`
    /// (the iOS system dialog) rather than being granted or silently denied.
    ///
    /// `WKSecurityOrigin` and `WKFrameInfo` have no public initializers and cannot be
    /// instantiated in test code. The delegate implementation ignores both parameters
    /// and decides purely on `type`, so we provide stubs by reinterpreting live
    /// `NSObject` pointers via `Unmanaged` / `UnsafeRawPointer`.
    ///
    /// `unsafeBitCast(NSObject(), to: WKSecurityOrigin.self)` triggers a compiler
    /// warning ("can be replaced with `unsafeDowncast`"), but `unsafeDowncast` would
    /// trip its debug precondition because `NSObject()` is not a `WKSecurityOrigin`.
    /// Routing through `Unmanaged` avoids both the warning and the debug assertion.
    ///
    /// SAFETY: the delegate body decides on `type` without calling any method on
    /// `origin` or `frame`. No ObjC messaging to these stubs occurs after the reinterpret.
    @MainActor
    func testMediaCapturePermissionDecisionPerType() async {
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

        func decision(for type: WKMediaCaptureType) async -> WKPermissionDecision {
            await delegate.webView(
                webView,
                decideMediaCapturePermissionsFor: stubOrigin,
                initiatedBy: stubFrame,
                type: type
            )
        }

        let mic = await decision(for: .microphone)
        let camera = await decision(for: .camera)
        let both = await decision(for: .cameraAndMicrophone)

        XCTAssertEqual(mic, .grant, "microphone-only capture must be granted")
        XCTAssertEqual(camera, .prompt, "camera capture must defer to the system prompt")
        XCTAssertEqual(both, .prompt, "camera+mic capture must defer to the system prompt")

        // Keep origObj1 / origObj2 alive past the awaits so the stubs remain valid
        // across the async suspension points.
        withExtendedLifetime((origObj1, origObj2)) {}
    }

    // MARK: - Pull-to-refresh

    /// `WebViewReloader` must attach a refresh control to the scroll view, and must
    /// NOT force `alwaysBounceVertical` — that keeps the pull reachable only where the
    /// page scrolls and inert on viewport-fixed viz plugin views (the agreed scope).
    @MainActor
    func testReloaderAttachesRefreshControlWithoutForcingBounce() {
        let webView = WKWebView()
        // WKWebView defaults alwaysBounceVertical to true, which would make the pull
        // reachable even on fixed-content pages. The reloader must set it false so the
        // pull is reachable only where the page actually scrolls.
        let reloader = WebViewReloader(webView: webView)

        XCTAssertNotNil(
            webView.scrollView.refreshControl,
            "pull-to-refresh control must be attached to the WebView's scroll view"
        )
        XCTAssertFalse(
            webView.scrollView.alwaysBounceVertical,
            "reloader must disable alwaysBounceVertical so refresh stays inert on fixed viz views"
        )
        withExtendedLifetime(reloader) {}
    }
}
