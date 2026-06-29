# Changelog

All notable changes to this project will be documented in this file.

---

## [0.1.0] — 2026-06-27

Initial release.

### Added

**Local HTTPS proxy**
The app runs a local TLS server on `localhost:8443` and loads the feedBack UI inside a
`WKWebView`. All HTTP and WebSocket traffic is forwarded transparently to the feedBack
server on the LAN. The self-signed certificate is provisioned at first launch and stored
in the Keychain; no certificate installation is required on the device. This makes
`getUserMedia` (microphone and audio interface input) available in the WebView, which iOS
Safari refuses on plain HTTP origins.

**WebSocket proxy**
WebSocket upgrade requests from the WebView (`wss://localhost:8443/ws/...`) are relayed
to the upstream server as plain WebSocket connections (`ws://<host>:8000/ws/...`). Full
RFC 6455 framing is handled by the proxy; frames are relayed without buffering. Both the
song highway (`/ws/highway/{filename}`) and pitch-retune (`/ws/retune`) endpoints are
supported.

**OGG → WAV transcoding**
iOS WebKit has no OGG Vorbis codec. The proxy detects OGG audio responses and decodes
them to WAV on-device using a vendored copy of `stb_vorbis` (public domain, v1.22) before
forwarding to the WebView. Range requests are collapsed to a single full fetch so the
complete file is available for decoding. This approach buffers the full decoded audio in
memory; see Known issues for the implication for long-form content.

**CoreMIDI and BLE MIDI bridge**
USB MIDI devices are enumerated via CoreMIDI. BLE MIDI peripherals are discovered and
connected via CoreBluetooth (service UUID `03B80E5A-EDE8-4B33-A751-6CE34EC4C700`). Events
from both paths are injected into the WebView as a synthetic `navigator.requestMIDIAccess`
API, covering the surface consumed by feedBack's existing piano and highway plugins: device
enumeration, hotplug state changes, and Note On / Note Off / sustain CC64 messages. iOS
Safari has no Web MIDI implementation; this bridge has no browser-side workaround.

### Known issues

- **Long-form OGG stems do not play.** The OGG → WAV transcoding path uses
  `stb_vorbis` to decode the complete OGG file into a PCM buffer before serving it.
  This approach buffers the entire decoded audio in memory — a 10-minute stereo stem at
  44.1 kHz decodes to roughly 100 MB of uncompressed PCM. For long-form content (classic
  rock full-lengths, classical pieces) this causes memory pressure sufficient to prevent
  playback. The existing input-size guard (`maxInputBytes`) measures the compressed OGG,
  not the decoded output, and does not reliably protect against this. A streaming
  transcoding architecture is required to support long-form content.

- **AudioContext suspension after phone call.** A phone call interrupts the iOS audio
  session and leaves the WebView `AudioContext` in a suspended state. Pressing Play after
  the call produces no audio; switching songs recovers playback. A fix requires the
  feedBack server to call `audioContext.resume()` on audio session resumption.

- **CDN-dependent plugins require internet on first load.** Plugins that fetch assets from
  external CDNs (for example, `alphaTab` at `cdn.jsdelivr.net`) will not function on a
  LAN-only device until the WebView has cached those assets from a previous online session.
