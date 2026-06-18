// ConnectingView.swift
// FeedbackClient

import SwiftUI
import WebKit
import Security

/// Manages the `ProxySession` lifecycle and hosts the feedBack web UI in a `WKWebView`.
///
/// Shown when the user taps "Connect" in `SettingsView`. Three states:
/// - **connecting**: spinner while the local HTTPS proxy is initialising.
/// - **ready**: feedBack UI in a full-screen `WKWebView`; navigation bar hidden.
/// - **failed**: error description with a "Go Back" button for user-actionable recovery.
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
                    Button("Go Back") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
            }
        }
        .navigationTitle(titleForState)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(toolbarVisibilityForState, for: .navigationBar)
        .task {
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

    // MARK: - Session lifecycle

    private func startSession() async {
        guard let upstreamURL = config.baseURL else {
            // ConnectingView is only reachable via SettingsView when config.isValid is true,
            // so a nil baseURL here is a logic error — surface it rather than crashing.
            state = .failed(
                "Invalid server configuration — please go back and re-enter the server address."
            )
            return
        }

        let ps = ProxySession(upstreamBaseURL: upstreamURL)
        session = ps

        // Build the WKWebView and transition to .ready before awaiting start().
        // NWListener binds loopback in microseconds; the WebView's first TCP connection
        // attempt is delayed by at least one SwiftUI render cycle (~16 ms), so the listener
        // is ready in practice before WebKit makes its first request.
        let bridge = MIDIWebBridge()
        let wv = WKWebView(frame: .zero, configuration: makeFeedbackWebViewConfiguration(midiBridge: bridge))
        let del = FeedbackUIDelegate()
        let nav = FeedbackNavigationDelegate(onFailure: { message in
            state = .failed(message)
        })
        wv.uiDelegate = del
        wv.navigationDelegate = nav
        webView = wv
        uiDelegate = del
        navDelegate = nav
        midiBridge = bridge
        bridge.attach(to: wv)
        bridge.start()
        state = .ready

        // SAFETY: compile-time string constant — always a valid URL.
        wv.load(URLRequest(url: URL(string: "https://localhost:8443")!))

        do {
            // Blocks until stop() is called from onDisappear or the enclosing Task is cancelled.
            try await ps.start()
        } catch {
            // IdentityProvisionerError or LocalHTTPSServerError from proxy setup.
            state = .failed(error.localizedDescription)
        }
    }
}

// MARK: - WKNavigationDelegate

/// Handles the WebKit server-trust challenge for the app's self-signed certificate, and
/// reports navigation failures back to the caller via `onFailure`.
///
/// `limitsNavigationsToAppBoundDomains = true` permits navigations to `localhost`
/// (listed in `WKAppBoundDomains`), but WebKit still raises a server-trust challenge
/// for the self-signed TLS certificate — confirmed empirically during Task 7. Without
/// this delegate the navigation silently fails and the WKWebView shows a blank page.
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

    init(onFailure: @escaping (String) -> Void) {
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

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        // Logged for diagnostics, and surfaced to ConnectingView's .failed state so
        // navigation failures are visible during testing instead of a silent blank page.
        print("[FeedbackNavigationDelegate] provisional navigation failed: \(error)")
        onFailure(error.localizedDescription)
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
