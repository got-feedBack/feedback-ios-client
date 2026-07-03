# Changelog

All notable changes to this project will be documented in this file.

---

## [Unreleased]

### Added

**Official brand identity — app icon and dark theme restyle**
Replaces the placeholder app icon and the plain light-mode `Form`/system UI on the
Configuration, Loading, and Connection Failed screens with the official fee[dB]ack
brand: the symbol mark (app icon, composited onto the brand's dark background with
its signature radial glow), the wordmark + "Client" script lockup, a shared dark
background (radial glow + decorative "ribbon lines" motif) across all three screens,
and a bar-for-bar recreation of the web app's loading waveform — including a
traveling luminosity glow synced across the bars, not present in the original
design handoff, added after review. No behavior changes: all persistence, Bonjour
discovery, session lifecycle, and error-recovery logic is untouched. Closes #11, #12.

**HTTP Range / 206 support for transcoded WAV stems**
The proxy now honours a client `Range` request on the OGG→WAV transcode path,
serving `206 Partial Content` with `Content-Range` (and advertising
`Accept-Ranges: bytes` on both full and partial responses). Because the virtual
WAV is a 44-byte header followed by linear PCM, a byte range maps directly to a
sample range: the decoder **seeks** to the target sample (new
`feedbc_ogg_seek` / `OGGDecoder.StreamDecoder.seekToFrame`) rather than decoding
from 0, and only the requested slice is streamed — so the decoded PCM stays
block-bounded. This makes stem **seeks O(1)** for the streaming `stems` plugin
(which sends a range and uses the `206` when present, falling back to
re-streaming from the start otherwise) and gives the core `<audio>` seek bar
real range support too. stb_vorbis still needs the whole OGG, so the upstream
fetch is unchanged (upstream `Range` is still stripped).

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

**OGG → WAV transcoding (streaming)**
iOS WebKit has no OGG Vorbis codec. The proxy detects OGG audio responses and decodes
them to WAV on-device using a vendored copy of `stb_vorbis` (public domain, v1.22) before
forwarding to the WebView. Range requests are collapsed to a single full fetch so the
complete file is available for decoding. Decoding is **incremental**: the proxy reads the
stream's total length up front, commits an exact `Content-Length` and WAV header, then
pumps decoded PCM to the connection one block at a time, so the full decoded audio is
never held in memory. Peak memory is the compressed OGG plus a single block (~tens of KB)
rather than the entire decoded PCM (~100 MB for a 10-minute stereo stem). Streams whose
length cannot be read up front fall back to whole-file decode; any decode failure falls
back to serving the raw OGG.

**CoreMIDI and BLE MIDI bridge**
USB MIDI devices are enumerated via CoreMIDI. BLE MIDI peripherals are discovered and
connected via CoreBluetooth (service UUID `03B80E5A-EDE8-4B33-A751-6CE34EC4C700`). Events
from both paths are injected into the WebView as a synthetic `navigator.requestMIDIAccess`
API, covering the surface consumed by feedBack's existing piano and highway plugins: device
enumeration, hotplug state changes, and Note On / Note Off / sustain CC64 messages. iOS
Safari has no Web MIDI implementation; this bridge has no browser-side workaround.

### Known issues

- **AudioContext suspension after phone call.** A phone call interrupts the iOS audio
  session and leaves the WebView `AudioContext` in a suspended state. Pressing Play after
  the call produces no audio; switching songs recovers playback. A fix requires the
  feedBack server to call `audioContext.resume()` on audio session resumption.

- **CDN-dependent plugins require internet on first load.** Plugins that fetch assets from
  external CDNs (for example, `alphaTab` at `cdn.jsdelivr.net`) will not function on a
  LAN-only device until the WebView has cached those assets from a previous online session.
