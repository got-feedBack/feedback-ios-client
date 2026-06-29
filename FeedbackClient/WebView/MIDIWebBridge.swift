import WebKit

/// Bridges `MIDIBridge` (CoreMIDI + CoreBluetooth) into the WKWebView JS context.
///
/// Lifecycle:
///   1. Create the bridge before building the `WKWebViewConfiguration`.
///   2. Pass it to `makeFeedbackWebViewConfiguration(midiBridge:)` so the MIDI shim
///      and `midiEvent` message handler are installed on the configuration.
///   3. After the `WKWebView` is created, call `attach(to:)` and then `start()`.
///   4. Call `stop()` when the view is dismissed.
@MainActor
final class MIDIWebBridge: NSObject {

    private weak var webView: WKWebView?
    private let midiActor = MIDIBridge()
    private var knownIDs: Set<String> = []

    func attach(to webView: WKWebView) {
        self.webView = webView
    }

    func start() {
        Task {
            do {
                try await midiActor.start(delegate: self)
            } catch {
                // CoreMIDI setup failure is non-fatal; log and continue without MIDI.
                print("[MIDIWebBridge] MIDIBridge.start failed: \(error)")
            }
        }
    }

    func stop() {
        Task { await midiActor.stop() }
    }

    /// Stops BLE scanning. Call when the app enters the background.
    func suspend() {
        Task { await midiActor.suspendBLEScan() }
    }

    /// Resumes BLE scanning. Call when the app returns to the foreground.
    func resume() {
        Task { await midiActor.resumeBLEScan() }
    }

    /// Re-pushes the full current device list to the JS shim.
    ///
    /// Call this from `WKNavigationDelegate.webView(_:didFinish:)`. The initial
    /// `midiDevicesChanged` delegate callback fires at CoreMIDI startup, before the
    /// WKWebView has a live JS context. Resetting `knownIDs` here ensures every device
    /// is re-advertised to the shim once the page is actually ready to receive it.
    func pageDidLoad() {
        knownIDs = []
        Task {
            let devices = await midiActor.currentDevices
            applyDeviceList(devices)
        }
    }

    // MARK: WKScriptMessageHandler (called by WeakMessageHandler trampoline)

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        // Reserved for future JS→native MIDI events (e.g. port open/close acknowledgement).
        _ = message
    }

    // MARK: Private @MainActor helpers

    private func applyDeviceList(_ devices: [MIDIDeviceInfo]) {
        let newIDs = Set(devices.map { $0.id })
        for device in devices where !knownIDs.contains(device.id) {
            let id  = jsString(device.id)
            let nm  = jsString(device.name)
            let mfr = jsString(device.manufacturer)
            evaluate("window.__midiShim.addDevice(\(id),\(nm),\(mfr))")
        }
        for id in knownIDs where !newIDs.contains(id) {
            evaluate("window.__midiShim.removeDevice(\(jsString(id)))")
        }
        knownIDs = newIDs
    }

    private func dispatchMessage(id: String, bytes: [UInt8]) {
        // Build the byte array literal directly — simpler and avoids JSONSerialization
        // bridging quirks with [UInt8] on device.
        let bytesLiteral = "[" + bytes.map { String($0) }.joined(separator: ",") + "]"
        evaluate("window.__midiShim.receiveMessage(\(jsString(id)),\(bytesLiteral))")
    }

    private func evaluate(_ js: String) {
        webView?.evaluateJavaScript(js, in: nil, in: .page, completionHandler: nil)
    }

    /// Returns a JSON string literal (with surrounding double quotes) safe for inline JS.
    ///
    /// Uses JSONEncoder rather than JSONSerialization: JSONSerialization rejects a bare
    /// String as a top-level value by throwing an ObjC NSException, which try? cannot
    /// catch. JSONEncoder encodes String directly and uses Swift error semantics.
    private func jsString(_ s: String) -> String {
        if let data = try? JSONEncoder().encode(s),
           let lit = String(data: data, encoding: .utf8) {
            return lit
        }
        // Fallback: manual escape (should never be reached for valid UTF-8).
        let esc = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(esc)\""
    }
}

// MARK: - MIDIBridgeDelegate

extension MIDIWebBridge: MIDIBridgeDelegate {

    /// Called from `MIDIBridge` actor context; must not access @MainActor state directly.
    nonisolated func midiDevicesChanged(_ devices: [MIDIDeviceInfo]) {
        Task { @MainActor [weak self] in self?.applyDeviceList(devices) }
    }

    /// Called from `MIDIBridge` actor context; must not access @MainActor state directly.
    nonisolated func midiMessage(fromDevice id: String, bytes: [UInt8]) {
        Task { @MainActor [weak self] in self?.dispatchMessage(id: id, bytes: bytes) }
    }
}
