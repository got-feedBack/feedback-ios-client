//
//  SettingsView.swift
//  FeedbackClient
//
//  Phase 1 Task 4: Settings screen
//  Phase 6: restyled to the fee[dB]ack dark theme (design handoff,
//  design_handoff_feedback_client_styling/README.md, mock 1a) — visual only,
//  state/behavior unchanged.
//

import SwiftUI
import WebKit

/// Settings screen for entering and persisting the feedBack server address.
///
/// The user enters a host (IP or hostname) and port, which are persisted via
/// `@AppStorage`. The "Connect" button is enabled only when the configuration is valid.
/// Tapping "Connect" navigates to a stub `ConnectingView` (Phase 1 placeholder).
struct SettingsView: View {

    // MARK: - Persisted State

    /// The server host address, persisted in UserDefaults.
    ///
    /// The key matches the private static key in `ServerConfig.swift` exactly:
    /// `"serverConfig.host"`.
    @AppStorage("serverConfig.host") private var host: String = ServerConfig.defaultHost

    /// The server port number, persisted in UserDefaults.
    ///
    /// The key matches the private static key in `ServerConfig.swift` exactly:
    /// `"serverConfig.port"`.
    @AppStorage("serverConfig.port") private var port: Int = ServerConfig.defaultPort

    // MARK: - Transient State

    /// String proxy for the port field, allowing numeric keyboard input.
    ///
    /// iOS `@AppStorage` with `Int` does not support `.numberPad` keyboard directly
    /// in a `TextField`. This proxy converts between the persisted `Int` and the
    /// TextField's `String` binding on commit.
    @State private var portString: String = ""

    /// Whether the user has tapped "Connect"; drives `navigationDestination`.
    @State private var isConnected: Bool = false

    /// Flips to `true` for 1.5 s after a cache clear to show confirmation feedback.
    @State private var cacheCleared = false

    /// Browses the local network for candidate feedBack servers via Bonjour.
    @StateObject private var browser = BonjourBrowser()

    // MARK: - Computed Properties

    /// The current configuration, constructed from @AppStorage values.
    private var config: ServerConfig {
        ServerConfig(host: host, port: port)
    }

    /// Whether the "Connect" button should be enabled.
    private var canConnect: Bool {
        config.isValid
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                // ~7.8% of width, per the handoff's scaling note (64px margin on the
                // 820pt-wide iPad mock) — proportional so it holds up on iPhone and
                // iPad/Split View rather than a fixed 24pt.
                let margin = geo.size.width * 0.078

                ZStack {
                    BrandBackground(ribbonOpacity: 0.4, glowCenterY: 0.38)

                    ScrollView {
                        VStack(spacing: 0) {
                            headerLockup
                                .padding(.bottom, 44)

                            serverAddressSection

                            Text("Enter the IP address or hostname of the feedBack server on your local network.")
                                .font(.brandFootnote)
                                .foregroundStyle(Color.brandTextMuted)
                                .padding(.top, 12)

                            discoveredSection
                                .padding(.top, 36)

                            connectButton
                                .padding(.top, 28)

                            clearCacheButton
                                .padding(.top, 28)

                            Text("Clears WebKit's HTTP cache and the proxy's URLSession cache. Useful when the feedBack server has been updated and the app is still serving stale content.")
                                .font(.brandFootnote)
                                .foregroundStyle(Color.brandTextMuted)
                                .padding(.top, 12)
                        }
                        .padding(.horizontal, margin)
                        .padding(.top, 25)
                        .padding(.bottom, 24)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) {
                Text("FeedBack logo, name and assets © 2026 got-feedback")
                    .font(.brandFootnote)
                    .foregroundStyle(Color.brandTextMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.brandBgBase)
            }
            .navigationDestination(isPresented: $isConnected) {
                ConnectingView(config: config)
            }
            .onAppear {
                browser.start()
            }
            .onDisappear {
                browser.stop()
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Sections

    private var headerLockup: some View {
        // "Client" isn't laid out beside the wordmark — measured directly from the
        // mock's DOM (design-reference.html #1a), it's absolutely positioned
        // overlapping the wordmark's lower-right: image at x:222 y:24 w:222 h:62,
        // text at x:370 y:80. That's 66.7% across the image width and 90.3% down
        // its height, tucked under the "ack" of the mark like a signature.
        // Height matches 1:1 (62pt here too), so the y-offset (56) carries over
        // unscaled; x is expressed as a fraction of the rendered width since this
        // wordmark is drawn at its true aspect ratio (662.9:164.05) rather than the
        // mock's slightly squeezed 222:62 img box.
        let wordmarkWidth: CGFloat = 62 * (662.9 / 164.05)
        let clientOffsetX = wordmarkWidth * (148.0 / 222.0)

        return ZStack(alignment: .topLeading) {
            Image("WordmarkFeedback")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: 62)
            Text("Client")
                .font(.brandScript(size: 35))
                .foregroundStyle(Color.brandTextPrimary)
                .fixedSize()
                .offset(x: clientOffsetX, y: 56)
        }
        .frame(maxWidth: .infinity)
    }

    private var serverAddressSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Server Address")
                .font(.brandEyebrow)
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(Color.brandTextTertiary)

            VStack(spacing: 0) {
                placeholderField(text: $host, placeholder: "Host", color: Color.brandTextPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityLabel("Server host address")
                    .accessibilityIdentifier("hostField")
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)

                Rectangle()
                    .fill(Color.brandSurfaceCardBorder)
                    .frame(height: 1)
                    .padding(.horizontal, 22)

                placeholderField(text: $portString, placeholder: "Port", color: Color.brandTextSecondary)
                    .keyboardType(.numberPad)
                    .accessibilityLabel("Server port number")
                    .accessibilityIdentifier("portField")
                    .padding(.horizontal, 22)
                    .padding(.vertical, 18)
                    .onAppear {
                        // Initialize portString from the persisted port value
                        portString = String(port)
                    }
                    .onChange(of: portString) { newValue in
                        // Update the persisted Int port when portString changes.
                        // iOS 16-compatible onChange (single parameter, no oldValue).
                        // Range matches ServerConfig.isValid (1...65535) so that only
                        // valid port values are written to UserDefaults.
                        // Known limitation: if `port` @AppStorage is updated externally,
                        // portString will not reflect the change until the view
                        // re-appears. Not currently triggered: Bonjour discovery taps
                        // only set `host`, never `port`. Acceptable for Phase 1.
                        if let newPort = Int(newValue), (1...65535).contains(newPort) {
                            port = newPort
                        }
                    }
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .background(Color.brandSurfaceCard, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.brandSurfaceCardBorder, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A plain-styled `TextField` with a custom-colored placeholder (the system
    /// placeholder color doesn't read well against the brand dark background).
    private func placeholderField(text: Binding<String>, placeholder: String, color: Color) -> some View {
        ZStack(alignment: .leading) {
            if text.wrappedValue.isEmpty {
                Text(placeholder)
                    .font(.brandBody)
                    .foregroundStyle(Color.brandTextMuted)
            }
            TextField("", text: text)
                .font(.brandBody)
                .foregroundStyle(color)
                .textFieldStyle(.plain)
        }
    }

    private var discoveredSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Discovered on Local Network")
                .font(.brandEyebrow)
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(Color.brandTextTertiary)

            if browser.discoveries.isEmpty {
                Text("Searching…")
                    .font(.brandBody)
                    .foregroundStyle(Color.brandTextMuted)
            } else {
                VStack(spacing: 12) {
                    ForEach(browser.discoveries) { service in
                        Button {
                            host = service.hostname
                        } label: {
                            Text(service.hostname)
                                .font(.brandBody)
                                .foregroundStyle(Color.brandTextLink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 18)
                        }
                        .background(Color.brandSurfaceCard, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.brandSurfaceCardBorder, lineWidth: 1))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var connectButton: some View {
        Button {
            isConnected = true
        } label: {
            Text("Connect")
                .font(.brandBodySemibold)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(PrimaryPillButtonStyle(horizontalPadding: 22, verticalPadding: 19))
        .disabled(!canConnect)
        .accessibilityLabel("Connect to server")
    }

    private var clearCacheButton: some View {
        Button {
            clearCache()
        } label: {
            Text(cacheCleared ? "Cache Cleared" : "Clear Web Cache")
                .font(.brandLabel)
                .foregroundStyle(cacheCleared ? Color.brandTextMuted : Color.brandTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
        }
        .background(Color.brandSurfaceCacheButton, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.brandSurfaceCardBorder, lineWidth: 1))
        .disabled(cacheCleared)
        .accessibilityLabel("Clear web cache")
    }

    // MARK: - Actions

    private func clearCache() {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) { }
        URLCache.shared.removeAllCachedResponses()
        cacheCleared = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            cacheCleared = false
        }
    }
}

// MARK: - Preview

#Preview {
    SettingsView()
}
