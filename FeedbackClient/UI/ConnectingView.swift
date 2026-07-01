// ConnectingView.swift
// FeedbackClient

import Combine
import SwiftUI
import UIKit
import WebKit
import Security

/// Manages the `ProxySession` lifecycle and hosts the feedBack web UI in a `WKWebView`.
///
/// Shown when the user taps "Connect" in `SettingsView`. Three states:
/// - **connecting**: spinner while the local HTTPS proxy is initialising.
/// - **ready**: feedBack UI in a full-screen `WKWebView`; navigation bar hidden.
/// - **failed**: error description with "Go Back" and "Try Again" buttons.
struct ConnectingView: View {

    // MARK: - Input

    let config: ServerConfig

    // MARK: - State

    private enum ConnectState {
        case connecting
        case ready
        case failed(String)
    }

    @State private var state: ConnectState = .connecting

    /// Kept alive for the view's full lifetime so start() and stop() run on the same instance.
    @State private var session: ProxySession? = nil

    /// Created when the proxy starts; nil until then.
    @State private var webView: WKWebView? = nil

    /// Strong-reference seat for WKWebView.uiDelegate (weak property).
    @State private var uiDelegate: FeedbackUIDelegate? = nil

    /// Strong-reference seat for WKWebView.navigationDelegate (weak property).
    /// Handles the server-trust challenge for the self-signed cert at localhost:8443.
    @State private var navDelegate: FeedbackNavigationDelegate? = nil

    /// Bridges CoreMIDI/CoreBluetooth events into the WKWebView JS context.
    @State private var midiBridge: MIDIWebBridge? = nil

    /// Strong-reference seat for the pull-to-refresh wiring. `UIControl`'s
    /// target-action does not retain its target, so the reloader must be held here
    /// for the WebView's lifetime — same pattern as the delegate seats above.
    @State private var reloader: WebViewReloader? = nil

    /// Incrementing this triggers `.task(id:)` to cancel the current session task and
    /// restart, implementing the "Try Again" reconnect flow without view dismissal.
    @State private var reconnectID = 0

    /// True while `startSession()`'s proxy is running (between `ps.start()` entry and
    /// return). Used by the foreground-return handler to decide whether to reconnect.
    @State private var sessionIsRunning = false

    /// Set to true when the app enters the background; guards the foreground handler
    /// against firing on the initial `.active` state when the view first appears.
    @State private var wasBackgrounded = false

    /// Holds the transient "audio dropout" banner text. Driven by the proxy's
    /// `onDecodeWarning` sink; auto-dismisses and re-arms per stem.
    @StateObject private var decodeBanner = DecodeWarningBanner()

    @Environment(\.dismiss) private var dismiss

    // MARK: - Body

    var body: some View {
        Group {
            switch state {
            case .connecting:
                VStack(spacing: 20) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Connecting to \(config.host):\(config.port)…")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .accessibilityLabel("Connecting to server at \(config.host) port \(config.port)")
                }
                .padding()

            case .ready:
                if let wv = webView {
                    WebViewRepresentable(webView: wv)
                        .ignoresSafeArea()
                }

            case .failed(let message):
                VStack(spacing: 24) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 48))
                        .foregroundStyle(.red)
                    Text("Connection Failed")
                        .font(.title2)
                        .bold()
                    Text(message)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        Button("Go Back") {
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        Button("Try Again") {
                            reconnectID += 1
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding()
            }
        }
        .navigationTitle(titleForState)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(toolbarVisibilityForState, for: .navigationBar)
        .overlay(alignment: .top) {
            if let message = decodeBanner.message {
                decodeBannerView(message)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: decodeBanner.message)
        .task(id: reconnectID) {
            // When reconnectID changes, SwiftUI cancels the previous task automatically,
            // then starts a fresh one here. startSession() stops any live ProxySession
            // before binding a new NWListener on port 8443.
            await startSession()
        }
        .onDisappear {
            // stop() signals ProxySession to finish its connection loop and tear down the
            // NWListener. The .task modifier also cancels the enclosing Task on disappear,
            // but stop() ensures LocalHTTPSServer is gracefully shut down either way.
            let ps = session
            Task { await ps?.stop() }
            midiBridge?.stop()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didEnterBackgroundNotification
        )) { _ in
            wasBackgrounded = true
            midiBridge?.suspend()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification
        )) { _ in
            // Guard against the initial `.active` state when the view first appears;
            // only act on a genuine background → foreground transition.
            guard wasBackgrounded else { return }
            wasBackgrounded = false
            midiBridge?.resume()
            // If the proxy session exited while the app was backgrounded, restart it.
            if !sessionIsRunning {
                reconnectID += 1
            }
        }
    }

    // MARK: - Computed helpers

    private var titleForState: String {
        switch state {
        case .connecting: return "Connecting"
        case .ready:      return ""
        case .failed:     return "Connection Failed"
        }
    }

    private var toolbarVisibilityForState: Visibility {
        if case .ready = state { return .hidden }
        return .visible
    }

    /// Transient top banner for a non-fatal decode dropout. Tapping dismisses it
    /// early; otherwise `DecodeWarningBanner` clears it after a few seconds.
    private func decodeBannerView(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .onTapGesture { decodeBanner.dismiss() }
        .accessibilityIdentifier("decodeWarningBanner")
    }

    // MARK: - Session lifecycle

    private func startSession() async {
        // Stop and clear any existing session before starting a fresh one.
        // Capture references before niling so onDisappear's Task doesn't double-stop.
        let oldSession = session
        let oldBridge = midiBridge
        session = nil
        webView = nil
        uiDelegate = nil
        navDelegate = nil
        midiBridge = nil
        reloader = nil
        sessionIsRunning = false
        state = .connecting

        oldBridge?.stop()
        if let old = oldSession {
            await old.stop()
        }

        guard let upstreamURL = config.baseURL else {
            // ConnectingView is only reachable via SettingsView when config.isValid is true,
            // so a nil baseURL here is a logic error — surface it rather than crashing.
            state = .failed(
                "Invalid server configuration — please go back and re-enter the server address."
            )
            return
        }

        // Capture the banner reference (a @MainActor class, hence Sendable) rather
        // than the view, so the @Sendable warning sink stays concurrency-clean.
        let banner = decodeBanner
        let ps = ProxySession(upstreamBaseURL: upstreamURL, onDecodeWarning: { message in
            Task { @MainActor in banner.show(message) }
        })
        session = ps

        // Build the WKWebView and transition to .ready before awaiting start().
        // NWListener binds loopback in microseconds; the WebView's first TCP connection
        // attempt is delayed by at least one SwiftUI render cycle (~16 ms), so the listener
        // is ready in practice before WebKit makes its first request.
        let bridge = MIDIWebBridge()
        let wv = WKWebView(frame: .zero, configuration: makeFeedbackWebViewConfiguration(midiBridge: bridge))
        let del = FeedbackUIDelegate()
        let nav = FeedbackNavigationDelegate(
            host: config.host,
            port: config.port,
            onFailure: { message in
                state = .failed(message)
            }
        )
        wv.uiDelegate = del
        wv.navigationDelegate = nav
        // Attach pull-to-refresh on the WebView's scroll view. reachable only where
        // the page itself scrolls; naturally inert on viewport-fixed viz plugin views.
        let refresher = WebViewReloader(webView: wv)

        webView = wv
        uiDelegate = del
        navDelegate = nav
        midiBridge = bridge
        reloader = refresher
        bridge.attach(to: wv)
        bridge.start()
        // didFinish fires after every load — including a pull-triggered reload — so end
        // the refresh spinner here (a no-op when the control isn't refreshing).
        nav.onPageLoad = {
            Task { @MainActor in
                bridge.pageDidLoad()
                refresher.endRefreshing()
            }
        }
        state = .ready

        // SAFETY: compile-time string constant — always a valid URL.
        wv.load(URLRequest(url: URL(string: "https://localhost:8443")!))

        sessionIsRunning = true
        defer { sessionIsRunning = false }
        do {
            // Blocks until stop() is called from onDisappear, the enclosing Task is
            // cancelled (reconnectID changed), or the listener errors.
            try await ps.start()
        } catch {
            // IdentityProvisionerError or LocalHTTPSServerError from proxy setup.
            // These are non-recoverable without investigating the device Keychain.
            state = .failed(error.localizedDescription)
        }
    }
}

// MARK: - Decode warning banner state

/// Drives the transient "audio dropout" banner in `ConnectingView`.
///
/// `@MainActor`-isolated, so it is implicitly `Sendable` and can be captured by
/// the proxy's `@Sendable` `onDecodeWarning` sink. Each `show(_:)` replaces the
/// current message and re-arms the auto-dismiss timer, so a burst of dropouts
/// (one per corrupt stem) collapses into a single rolling banner rather than a
/// stack of modals.
@MainActor
final class DecodeWarningBanner: ObservableObject {
    @Published var message: String?

    /// Monotonic token so a later `show(_:)` cancels an earlier pending dismissal.
    private var token = 0

    /// Seconds the banner stays visible after the most recent warning.
    private let visibleDuration: Duration = .seconds(5)

    func show(_ text: String) {
        message = text
        token += 1
        let current = token
        Task {
            try? await Task.sleep(for: visibleDuration)
            // Only clear if no newer warning arrived in the meantime.
            if token == current { message = nil }
        }
    }

    func dismiss() {
        token += 1   // invalidate any pending auto-dismiss
        message = nil
    }
}

// MARK: - Pull-to-refresh

/// Wires a pull-to-refresh gesture on the WebView's scroll view to `webView.reload()`.
///
/// The feedBack web UI updates plugins with a hot-load on the server, but the client
/// interface must be refreshed to pick them up. There is no screen space for a
/// persistent reload control, so this attaches a `UIRefreshControl` that only appears
/// when the user pulls down at the top of a scrollable page.
///
/// ## Reachability
/// A `UIRefreshControl` only triggers when its scroll view can be pulled past its top.
/// `WKWebView` defaults its scroll view's `alwaysBounceVertical` to **true**, which would
/// let the pull fire even on a fixed-content page; the reloader turns it **off** so the
/// gesture is reachable exactly on the pages that scroll at the page level (settings,
/// song/plugin lists — the ones you refresh after a plugin update) and is inert on
/// viewport-fixed viz plugin views. A plugin whose own content scrolls internally
/// (e.g. StaffView) uses a DOM `overflow` element that WebKit scrolls in place; that
/// does not move this outer scroll view, so it can neither trigger nor conflict with a
/// reload. (Final on-device behaviour depends on how WebKit manages the scroll view for
/// the real feedBack DOM — see the PR's manual-verification note.)
///
/// ## Type rationale
/// `class` + `NSObject` because `UIControl`'s target-action requires an ObjC-visible
/// selector target, and `addTarget` does not retain it — `ConnectingView` holds the
/// instance in `@State` for the WebView's lifetime, the same pattern as its delegates.
@MainActor
final class WebViewReloader: NSObject {
    private weak var webView: WKWebView?
    private let control = UIRefreshControl()

    init(webView: WKWebView) {
        self.webView = webView
        super.init()
        control.addTarget(self, action: #selector(handleRefresh), for: .valueChanged)
        webView.scrollView.refreshControl = control
        // WKWebView defaults this to true; turn it off so the pull is reachable only
        // where the page actually scrolls, not on fixed-content viz views.
        webView.scrollView.alwaysBounceVertical = false
    }

    @objc private func handleRefresh() {
        webView?.reload()
    }

    /// Stop the refresh spinner. Safe to call when not refreshing (no-op). Driven by
    /// the navigation delegate's `didFinish`, so the spinner ends when the reload lands.
    func endRefreshing() {
        control.endRefreshing()
    }
}

// MARK: - WKNavigationDelegate

/// Handles the WebKit server-trust challenge for the app's self-signed certificate,
/// intercepts upstream proxy errors (502/503) to show actionable native UI, and
/// reports all other navigation failures back to the caller via `onFailure`.
///
/// `limitsNavigationsToAppBoundDomains` is `false` (to allow CDN plugin traffic such
/// as alphaTab and Google Fonts loaded by feedBack's plugin system). WebKit still raises
/// a server-trust challenge for the self-signed TLS certificate even when the host is
/// `localhost` — confirmed empirically during Phase 2 Task 7. Without this delegate the
/// navigation silently fails and the WKWebView shows a blank page.
///
/// Trust is granted **only** to the certificate produced by `IdentityProvisioner` — not
/// a blanket accept-all handler. Any other certificate at localhost:8443 is rejected.
final class FeedbackNavigationDelegate: NSObject, WKNavigationDelegate {

    /// Invoked with a human-readable message when a navigation fails.
    ///
    /// `WKNavigationDelegate` callbacks are documented by Apple as always delivered on
    /// the main thread/run loop, so this closure may update `@MainActor`-isolated SwiftUI
    /// state (e.g. `ConnectingView`'s `state`) directly — no `await MainActor.run` hop is
    /// needed here, unlike the `NWConnection`/`NWListener` callbacks elsewhere in this
    /// codebase that fire on an internal Network.framework queue (see CLAUDE.md pitfall #3).
    private let onFailure: (String) -> Void

    /// Invoked when a navigation completes successfully. Used to re-push the MIDI device
    /// list to the JS shim after the page's JS context is live (see MIDIWebBridge.pageDidLoad).
    var onPageLoad: (() -> Void)?

    /// Included in user-facing error messages so the user can identify which host failed.
    private let host: String
    private let port: Int

    init(host: String, port: Int, onFailure: @escaping (String) -> Void) {
        self.host = host
        self.port = port
        self.onFailure = onFailure
    }

    // The ObjC selector `didReceiveAuthenticationChallenge:completionHandler:` is bridged to
    // Swift as the async `webView(_:respondTo:)` via WK_SWIFT_ASYNC_NAME. Implementing the
    // async form avoids the "nearly matches" warning that the callback form generates on
    // the iOS 26.5 SDK (same pattern as FeedbackUIDelegate.decideMediaCapturePermissionsFor).
    func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        // Only intercept server-trust challenges for our localhost proxy.
        // External hosts (CDNs, Google Fonts, plugin APIs) must go through
        // standard system certificate validation — cancelling them here was
        // silently breaking all CDN subresource loads (alphaTab, fonts, etc.).
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "localhost",
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }

        // Retrieve the certificate we provisioned at launch to compare DER bytes.
        guard let identity = try? IdentityProvisioner.provisionIdentity() else {
            return (.cancelAuthenticationChallenge, nil)
        }
        var ourCertRef: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &ourCertRef) == errSecSuccess,
              let ourCert = ourCertRef else {
            return (.cancelAuthenticationChallenge, nil)
        }

        // Get the server's leaf certificate via the iOS 15+ API.
        // SAFETY: SecTrustCopyCertificateChain always returns an array of SecCertificate;
        // the force cast is safe — CF arrays of SecCertificate cannot hold other types.
        guard let cfChain = SecTrustCopyCertificateChain(serverTrust),
              (cfChain as NSArray).count > 0 else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let serverLeafCert = (cfChain as NSArray)[0] as! SecCertificate

        let ourData    = SecCertificateCopyData(ourCert) as Data
        let serverData = SecCertificateCopyData(serverLeafCert) as Data

        if ourData == serverData {
            return (.useCredential, URLCredential(trust: serverTrust))
        } else {
            return (.cancelAuthenticationChallenge, nil)
        }
    }

    /// Intercept 502/503 responses from the local proxy and convert them to native
    /// error UI instead of letting WKWebView render the raw error body.
    ///
    /// Only localhost responses are intercepted; external CDN/plugin traffic is allowed
    /// through normally. The `X-Proxy-Error-Code` header (set by `HTTPProxyHandler`) is
    /// used to produce a message specific to the underlying URLError (refused, timeout, etc.).
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        guard let http = navigationResponse.response as? HTTPURLResponse,
              (http.statusCode == 502 || http.statusCode == 503),
              navigationResponse.response.url?.host == "localhost" else {
            return .allow
        }
        let rawCode = http.value(forHTTPHeaderField: "X-Proxy-Error-Code").flatMap(Int.init)
        let code = rawCode.map { URLError.Code(rawValue: $0) }
        onFailure(friendlyUpstreamMessage(for: code))
        return .cancel
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        // Logged for diagnostics, and surfaced to ConnectingView's .failed state so
        // navigation failures are visible during testing instead of a silent blank page.
        print("[FeedbackNavigationDelegate] provisional navigation failed: \(error)")
        let code = (error as? URLError).map { $0.code }
        onFailure(friendlyUpstreamMessage(for: code))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onPageLoad?()
    }

    // MARK: - Error message helper

    /// Map a `URLError.Code` to a message the user can act on.
    ///
    /// Called both from `decidePolicyFor` (proxy 502, code from response header) and
    /// `didFailProvisionalNavigation` (network failure before a response was received).
    private func friendlyUpstreamMessage(for code: URLError.Code?) -> String {
        switch code {
        case .cannotConnectToHost:
            return "Cannot connect to feedBack at \(host):\(port). Check that the address and port are correct, then tap Try Again."
        case .timedOut:
            return "feedBack at \(host):\(port) is not responding. Check that the server is running, then tap Try Again."
        case .networkConnectionLost:
            return "The connection to feedBack was lost. Tap Try Again to reconnect."
        case .notConnectedToInternet:
            return "No network connection. Connect to Wi-Fi and tap Try Again."
        case nil:
            return "Cannot reach feedBack at \(host):\(port). Check the server address and tap Try Again."
        case .some(let c):
            return "Cannot reach feedBack at \(host):\(port) (error \(c.rawValue)). Check the server address and tap Try Again."
        }
    }
}

// MARK: - WKWebView host

/// Hosts an already-configured `WKWebView` in the SwiftUI hierarchy.
///
/// `ConnectingView` owns the view's setup and lifetime; this type only provides
/// the `UIViewRepresentable` bridge.
private struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Preview

#Preview {
    NavigationStack {
        ConnectingView(config: ServerConfig(host: "192.168.1.100", port: 8000))
    }
}
