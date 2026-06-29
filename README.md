# fee[dB]ack iOS Client

Native iOS companion app for the feedBack server.

---

## What this is

[feedBack](https://github.com/TODO) is a self-contained web application for interactive
music notation and practice, extended by a plugin system. It runs on your local network
and is accessed through a browser.

`fee[dB]ack` is a thin native iOS app that solves three problems that prevent feedBack
from working fully in iOS Safari:

**HTTPS and microphone access.** feedBack serves over plain HTTP. iOS requires a secure
context for `getUserMedia` (microphone and audio interface input), so the built-in browser
blocks it. The app runs a local HTTPS proxy on the device and loads feedBack through that,
making the full audio input path available without any server changes or certificate
installation.

**Web MIDI.** iOS Safari has no implementation of the Web MIDI API and no timeline for
adding one. The app bridges USB and BLE MIDI devices natively via CoreMIDI and injects a
synthetic Web MIDI API into the page, so MIDI keyboards and controllers work with
feedBack's existing plugins without any server-side changes.

**OGG audio stems.** iOS WebKit has no OGG Vorbis codec. The app transcodes OGG stems to
WAV in the proxy layer before they reach the WebView, so sloppak songs play back correctly.

The app works on both iPhone and iPad. It is essentially an enhanced browser scoped to
feedBack — all notation rendering, note detection, and plugin logic run inside the WebView
from the server's own JavaScript.

---

## Requirements

- **Xcode 26** (developed and tested on Xcode 26 / iOS 26 SDK)
- **macOS** compatible with Xcode 26
- **iOS 16.6+** device or simulator (iPhone or iPad)
- A **feedBack server** running on the local network (port 8000 by default)

---

## Build & run

1. Clone this repository
2. Open `FeedbackClient.xcodeproj` in Xcode
3. Under **Signing & Capabilities**, select your development team (a free Apple ID is
   sufficient — no paid developer account required to build and sideload)
4. Build and run on a connected device or simulator (`⌘R`)

SPM packages (`swift-certificates`, `swift-crypto`, `swift-asn1`) resolve automatically
on first build. No other dependencies to install.

> **Sideload expiry:** apps sideloaded with a free Apple Developer account expire after
> 7 days. Rebuild and reinstall from Xcode to continue using the app. A paid account
> ($99/year) extends this to one year per build.

---

## How it works

- **HTTPS proxy.** The app starts a local TLS server on `localhost:8443` using a
  self-signed certificate provisioned at first launch. All HTTP and WebSocket traffic
  from the WebView is forwarded transparently to the feedBack server on the LAN. From
  WebKit's perspective the page is served over HTTPS, so `getUserMedia` is permitted.

- **MIDI bridge.** CoreMIDI (USB) and CoreBluetooth (BLE MIDI) events are captured
  natively and injected into the WebView as a synthetic `navigator.requestMIDIAccess`
  API. feedBack's existing MIDI-consuming plugins work without modification.

- **OGG → WAV transcoding.** When the proxy detects an OGG audio response, it decodes
  it to WAV on-device using a vendored copy of `stb_vorbis` (public domain) before
  forwarding it to the WebView. Instrument and microphone input is not touched — that
  goes directly through WebKit's `getUserMedia` to feedBack's own JavaScript.

---

## Configuration

On first launch the **Settings** screen appears. Enter the IP address and port of your
feedBack server, then tap **Connect**. The app remembers the last-used values across
launches.

### Bonjour discovery

The Settings screen shows a **Discovered on Local Network** list that scans for
`_http._tcp` services on the LAN. Tap any entry to populate the host field. This list
surfaces all HTTP services on the network, not just feedBack — use the `host:port` labels
to identify the right entry.

> **Note:** the feedBack server does not advertise itself via mDNS, so this list will
> typically be empty. Manual host:port entry is the supported path.

---

## MIDI

USB and BLE MIDI devices are bridged into the WebView as a synthetic Web MIDI API.
CoreMIDI and CoreBluetooth are not available in the iOS Simulator.

| Feature | Simulator | Physical device |
|---|---|---|
| USB MIDI | ✗ | ✓ |
| BLE MIDI | ✗ | ✓ |
| Audio interface / microphone via `getUserMedia` | ✓ | ✓ |

The `getUserMedia` row covers both the built-in microphone and external USB audio
interfaces (electric guitar, bass, line input). feedBack's own UI handles input source
selection.

---

## Known limitations

- **Long-form OGG stems do not play.** The OGG → WAV transcoding path buffers the
  complete decoded audio in memory before serving it to the WebView. For long songs
  (roughly 10 minutes or more — think full-length classic rock or classical pieces)
  this causes excessive memory pressure and the audio will not play. The current size
  guard is based on the compressed OGG input rather than the decoded output, so it
  does not reliably protect against this. A streaming transcoding architecture is
  needed to support long-form content. Tracked for a future release.

- **AudioContext after phone call.** If a phone call interrupts an active session, iOS
  may leave the `AudioContext` inside the WebView suspended. Pressing Play produces no
  audio; switching songs recovers playback. A fix requires the feedBack server to call
  `audioContext.resume()` on audio session resumption.

- **CDN-dependent plugins.** Some feedBack plugins load assets from external CDNs (for
  example, the `alphaTab` sheet-music renderer). These require internet access on first
  load and will not function on a LAN-only device until the assets are cached by the
  WebView.

---

## License

MIT — see [LICENSE](LICENSE).
