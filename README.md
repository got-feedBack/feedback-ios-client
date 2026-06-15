# fee[dB]ack iOS Client

Native iOS client for the [feedBack / Slopsmith](https://github.com/your-org/slopsmith-src) music learning platform.

> **Status:** Early development — Phase 1 in progress.

---

## What this is

`fee[dB]ack` is a thin native iOS app that connects to a feedBack server running on your local network and renders the full feedBack UI inside a `WKWebView`. It also bridges MIDI input (USB and BLE) into the WebView so that a piano or MIDI keyboard connected to your iPad can be used with feedBack's note-detection plugins — something iOS Safari cannot do natively.

---

## Requirements

- Xcode 15 or later
- iOS 16.0+ device or simulator
- A feedBack server running on the local network (see [slopsmith-src](https://github.com/your-org/slopsmith-src))

---

## Build & run

1. Clone this repository
2. Open `FeedbackClient/FeedbackClient.xcodeproj` in Xcode
3. Select your development team under **Signing & Capabilities**
4. Build and run on a simulator or connected device

---

## Configuration

On first launch, enter the IP address and port of your feedBack server in the Settings screen. The app will remember the last-used values. You can also tap a discovered server from the Bonjour list if your network supports mDNS.

---

## Notes

- Free-tier Apple Developer accounts: sideloaded builds expire after 7 days and must be rebuilt.
- MIDI bridge features (Phase 4) require a physical device — CoreMIDI and CoreBluetooth are not available in the simulator.

---

## License

MIT — see [LICENSE](LICENSE).
