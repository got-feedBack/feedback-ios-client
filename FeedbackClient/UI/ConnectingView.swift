//
//  ConnectingView.swift
//  FeedbackClient
//
//  Phase 1 Task 4: Connecting stub view
//

import SwiftUI

/// Stub view displayed after tapping "Connect" in Phase 1.
///
/// This is a minimal placeholder that shows the target server address.
/// Phase 2 will replace this entirely with the proxy and WKWebView integration.
struct ConnectingView: View {
    
    // MARK: - Properties
    
    /// The server configuration to connect to.
    let config: ServerConfig
    
    // MARK: - Body
    
    var body: some View {
        VStack(spacing: 20) {
            ProgressView()
                .scaleEffect(1.5)
            
            Text("Connecting to \(config.host):\(config.port)…")
                .font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityLabel("Connecting to server at \(config.host) port \(config.port)")
        }
        .padding()
        .navigationTitle("Connecting")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        ConnectingView(config: ServerConfig(host: "192.168.1.100", port: 8000))
    }
}
