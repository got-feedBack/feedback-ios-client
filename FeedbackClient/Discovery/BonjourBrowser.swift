//
//  BonjourBrowser.swift
//  FeedbackClient
//
//  Phase 1 Task 5: Bonjour/mDNS discovery
//

import Combine
import Foundation
import Network

/// A Bonjour service discovered on the local network.
///
/// `hostname` is a best-effort mDNS hostname derived from the advertised
/// service name (`"<name>.local"`). It is not resolved to an IP address or
/// port: per the Phase 1 scope, resolution is deferred. The host field is
/// expected to be resolvable by the system at connection time, and the port
/// remains whatever the user has configured (default `ServerConfig.defaultPort`).
struct DiscoveredService: Identifiable, Equatable {
    let id: UUID
    let name: String
    let domain: String

    /// Best-effort mDNS hostname for this service, e.g. `"My Mac.local"`.
    var hostname: String {
        "\(name).local"
    }
}

/// Browses the local network for `_http._tcp` Bonjour services.
///
/// Used by `SettingsView` to surface candidate feedBack servers without
/// requiring the user to know the host's IP address. Per Phase 1 scope,
/// discovered services are not resolved to an IP:port pair — tapping a
/// discovered entry only populates the host field with its mDNS hostname.
///
/// `ObservableObject` is used instead of the `@Observable` macro because the
/// app's deployment target is iOS 16.6; `@Observable` requires iOS 17.
@MainActor
final class BonjourBrowser: ObservableObject {

    /// Services discovered so far in the current browse session.
    @Published private(set) var discoveries: [DiscoveredService] = []

    /// Whether the browser is currently active.
    @Published private(set) var isRunning: Bool = false

    private var browser: NWBrowser?

    /// Starts browsing for `_http._tcp` services on the local network.
    ///
    /// Calling `start()` while already running is a no-op.
    func start() {
        guard browser == nil else { return }

        let descriptor = NWBrowser.Descriptor.bonjour(type: "_http._tcp", domain: nil)
        let parameters = NWParameters()
        parameters.includePeerToPeer = false

        let newBrowser = NWBrowser(for: descriptor, using: parameters)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handleResultsChanged(results)
            }
        }
        newBrowser.start(queue: .main)
        browser = newBrowser
        isRunning = true
    }

    /// Stops browsing and clears discovered results.
    func stop() {
        browser?.cancel()
        browser = nil
        isRunning = false
        discoveries = []
    }

    private func handleResultsChanged(_ results: Set<NWBrowser.Result>) {
        var seenNames = Set<String>()
        var updated: [DiscoveredService] = []

        for result in results {
            guard case let .service(name, _, domain, interface) = result.endpoint else {
                continue
            }
            // Skip loopback-only results; not useful for cross-device discovery.
            if interface?.type == .loopback {
                continue
            }
            guard !seenNames.contains(name) else { continue }
            seenNames.insert(name)
            updated.append(DiscoveredService(id: UUID(), name: name, domain: domain))
        }

        discoveries = updated
    }
}
