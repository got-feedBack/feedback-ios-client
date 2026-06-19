// FeedbackWebView.swift
// FeedbackClient

import WebKit

/// Returns a `WKWebViewConfiguration` with the MIDI shim pre-installed.
///
/// Pass a `MIDIWebBridge` to register it as both the `WKScriptMessageHandler`
/// for the `midiEvent` channel and the message consumer for native → JS dispatch.
@MainActor
func makeFeedbackWebViewConfiguration(midiBridge: MIDIWebBridge? = nil) -> WKWebViewConfiguration {
    let config = WKWebViewConfiguration()
    installMIDIShim(into: config, midiBridge: midiBridge)
    installNoZoomScript(into: config)
    return config
}

@MainActor
private func installNoZoomScript(into config: WKWebViewConfiguration) {
    // Prevents double-tap and pinch zoom on the WKWebView. Modifies (or creates)
    // the page's viewport meta tag to add user-scalable=no. Runs before any page
    // JS so the constraint is in place before feedBack's own scripts execute.
    let source = """
    (function() {
        var m = document.querySelector('meta[name=viewport]');
        if (m) {
            if (!/user-scalable/.test(m.content)) m.content += ', user-scalable=no';
            else m.content = m.content.replace(/user-scalable=[^,]+/, 'user-scalable=no');
        } else {
            var n = document.createElement('meta');
            n.name = 'viewport';
            n.content = 'width=device-width, initial-scale=1.0, user-scalable=no';
            document.head.appendChild(n);
        }
    })();
    """
    let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    config.userContentController.addUserScript(script)
}

@MainActor
private func installMIDIShim(into config: WKWebViewConfiguration, midiBridge: MIDIWebBridge?) {
    guard let url = Bundle.main.url(forResource: "MIDIShim", withExtension: "js"),
          let source = try? String(contentsOf: url, encoding: .utf8) else {
        print("[FeedbackWebView] WARNING: MIDIShim.js not found in bundle — MIDI bridge will be inactive")
        return
    }
    let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    config.userContentController.addUserScript(script)
    if let bridge = midiBridge {
        // WKScriptMessageHandler retains its handler strongly; use WeakMessageHandler
        // to break the cycle between WKUserContentController and MIDIWebBridge.
        config.userContentController.add(WeakMessageHandler(target: bridge), name: "midiEvent")
    }
}

/// Trampoline that prevents `WKUserContentController` from retaining `MIDIWebBridge` strongly.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: MIDIWebBridge?
    init(target: MIDIWebBridge) { self.target = target }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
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
