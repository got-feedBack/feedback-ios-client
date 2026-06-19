# fee[dB]ack iOS Client

Native iOS client for the feedBack music learning platform.

---

## What this is

`fee[dB]ack` is a thin native iOS app that connects to a feedBack server running on your
local network and renders the full feedBack UI inside a `WKWebView`. It bridges MIDI input
(USB and BLE) into the WebView so that a piano or MIDI keyboard connected to your iPad can
be used with feedBack's note-detection plugins — something iOS Safari cannot do natively.

**Architecture in brief:** the app runs a local HTTPS server on `localhost:8443`, loads
`https://localhost:8443` in a `WKWebView` (a trusted secure context), and proxies all HTTP
and WebSocket traffic to the feedBack server on your LAN (`http://<host>:8000`). No audio
processing happens in native code.

---

## Requirements

- **Xcode 15** or later (Xcode 26 / SDK iOS 26 used in development)
- **macOS 14** or later
- **iOS 16.6+** device or simulator (iPhone or iPad)
- A **feedBack server** running on the local network (port 8000 by default)

---

## Build & run

1. Clone this repository
2. Open `FeedbackClient.xcodeproj` in Xcode
3. Under **Signing & Capabilities**, select your development team
4. Build and run on a connected device or simulator (`⌘R`)

No additional dependencies to install — SPM packages (`swift-certificates`, `swift-crypto`,
`swift-asn1`) resolve automatically on first build.

---

## Configuration

On first launch the **Settings** screen appears. Enter the IP address and port of your
feedBack server, then tap **Connect**.

The app remembers the last-used values across launches.

### Bonjour discovery

The Settings screen shows a **Discovered on Local Network** list that scans for all
`_http._tcp` services on the LAN. Tap any entry to populate the host field. This list
surfaces every HTTP service on the network, not just feedBack — use the `host:port` labels
to identify the right entry.

> **Note:** the feedBack server does not currently advertise itself via mDNS, so the
> Bonjour list will typically be empty. Manual host:port entry is the supported path.

---

## MIDI

USB and BLE MIDI devices connected to your iPad are bridged into the WKWebView as a
synthetic Web MIDI API (iOS Safari has no native `navigator.requestMIDIAccess`).

| Feature | Simulator | Physical device |
|---|---|---|
| USB MIDI | ✗ | ✓ |
| BLE MIDI | ✗ | ✓ |
| Audio interface via `getUserMedia` | ✓ | ✓ |

CoreMIDI and CoreBluetooth are not available in the iOS Simulator.

---

## Known limitations

- **AudioContext after phone call:** if a phone call interrupts an active session, the
  `AudioContext` inside the WKWebView may be left suspended by iOS. Pressing Play may
  produce no audio; switching songs recovers playback. This requires a server-side fix
  (feedBack JS should call `audioContext.resume()` on `visibilitychange`).

- **Free-tier sideload expiry:** builds sideloaded with a free Apple Developer account
  expire after 7 days. Rebuild and reinstall from Xcode to continue using the app.

- **CDN-dependent plugins:** some feedBack plugins load assets from external CDNs (e.g.
  `alphaTab` sheet-music renderer). These require internet access on first load; they
  will not function on a LAN-only device until the assets are cached.

---

## License

MIT — see [LICENSE](LICENSE).
