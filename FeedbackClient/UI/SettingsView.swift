//
//  SettingsView.swift
//  FeedbackClient
//
//  Phase 1 Task 4: Settings screen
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
    
    /// Whether the user has tapped "Connect".
    ///
    /// Phase 1 placeholder — used to trigger navigation to `ConnectingView`.
    /// Phase 2 will replace this with actual proxy and WKWebView logic.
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
            Form {
                Section {
                    // Host input field
                    TextField("Host", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityLabel("Server host address")
                        .accessibilityIdentifier("hostField")
                    
                    // Port input field (numeric keyboard via String proxy)
                    TextField("Port", text: $portString)
                        .keyboardType(.numberPad)
                        .accessibilityLabel("Server port number")
                        .accessibilityIdentifier("portField")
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
                } header: {
                    Text("Server Address")
                } footer: {
                    Text("Enter the IP address or hostname of the feedBack server on your local network.")
                }
                
                // Bonjour discovery list: tapping a row sets the host field.
                // Port is left unchanged (resolution is deferred per Phase 1 scope).
                Section {
                    if browser.discoveries.isEmpty {
                        Text("Searching…")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(browser.discoveries) { service in
                            Button {
                                host = service.hostname
                            } label: {
                                Text(service.hostname)
                            }
                        }
                    }
                } header: {
                    Text("Discovered on Local Network")
                }
                
                Section {
                    Button("Connect") {
                        isConnected = true
                    }
                    .disabled(!canConnect)
                    .accessibilityLabel("Connect to server")
                }

                Section {
                    Button(cacheCleared ? "Cache Cleared" : "Clear Web Cache") {
                        clearCache()
                    }
                    .foregroundStyle(cacheCleared ? .secondary : .primary)
                    .disabled(cacheCleared)
                    .accessibilityLabel("Clear web cache")
                } footer: {
                    Text("Clears WebKit's HTTP cache and the proxy's URLSession cache. Useful when the feedBack server has been updated and the app is still serving stale content.")
                }
            }
            .navigationTitle("fee[dB]ack")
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
