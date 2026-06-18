// FeedbackWebView.swift
// FeedbackClient

import WebKit

/// Returns a `WKWebViewConfiguration` suitable for hosting the feedBack web UI.
///
/// `limitsNavigationsToAppBoundDomains` is intentionally NOT set. That flag, combined
/// with `WKAppBoundDomains`, restricts subresource loading to listed domains — blocking
/// CDN assets that feedBack plugins load (alphaTab from jsdelivr, Google Fonts, etc.).
/// The feedBack UI is a SPA that naturally stays on `localhost:8443`; no navigation
/// guard is needed. The `WKAppBoundDomains` key has been removed from Info.plist.
///
/// JavaScript is enabled by default in `WKWebView` and is not set explicitly here.
/// `WKPreferences.javaScriptEnabled` is deprecated since iOS 14; its replacement,
/// `WKWebpagePreferences.allowsContentJavaScript`, defaults to `true` and is set
/// per-navigation by WebKit. Relying on the default avoids both the deprecated API
/// and the need for a `WKNavigationDelegate` at this stage.
@MainActor
func makeFeedbackWebViewConfiguration() -> WKWebViewConfiguration {
    let config = WKWebViewConfiguration()
    return config
}

/// `WKUIDelegate` that grants microphone access to all origins in the feedBack WebView.
///
/// ## Type rationale
/// `class` is required here because `WKWebView.uiDelegate` is a weak reference —
/// the same constraint that `URLSessionDelegate` imposes throughout this codebase.
/// A `struct` value assigned to a weak property is released immediately, leaving
/// WebKit calling back on a nil delegate.
final class FeedbackUIDelegate: NSObject, WKUIDelegate {

    /// Grants microphone capture permission unconditionally.
    ///
    /// feedBack's note-detection plugin calls `navigator.mediaDevices.getUserMedia({audio:true})`.
    /// Without this delegate the WKWebView presents a system dialog on every navigation
    /// or silently denies depending on the iOS version. The OS-level microphone permission
    /// (governed by `NSMicrophoneUsageDescription`) is checked by iOS before this delegate
    /// is consulted; granting here only takes effect after the user has approved OS access.
    ///
    /// Implemented as the async variant (`decideMediaCapturePermissionsFor`) rather than
    /// the callback-based `requestMediaCapturePermissionFor`. On the iOS 26.5 SDK the async
    /// form is the preferred protocol requirement; the callback form triggers a "nearly
    /// matches" compiler warning, which fails CI under strict warning-as-error settings.
    /// Swift's concurrency bridge synthesises the ObjC completion-handler selector
    /// automatically from the async implementation.
    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .grant
    }
}
