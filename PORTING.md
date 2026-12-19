# APK -> iOS feature port (v0.1.14)

| Feature (APK) | iOS implementation | Status |
|---|---|---|
| USB goggles video | `AccessoryTransport` (all MFi protocols, video-channel detection, retry) + `LiveviewTrigger` (APK `j` thread: wake-up packets) -> `H264Pipeline`. See `docs/USB-link.md` | v0.1.13: link comes up. v0.1.14: `StreamDemux` + access-unit assembly for the garbled/green picture - untested on hardware |
| Camera / GPS text, DUML parse | DumlProbe (unchanged) | worked before |
| **RTMP Scanner switch, rescan, port, locked IP** | `RtmpClient.swift` (subnet scan, RTMP publish to `rtmp://host:port/view`, onGvCam/onGvGps) | new, untested on hardware |
| **Bitrate (kbps) + auto-lower on queue overflow** | `Transcoder.swift` (VideoToolbox decode -> re-encode) | new, untested |
| **Map switch / Open / drone + phone position** | `MapPanel.swift` + `PhoneLocation.swift` (GVMap bridge for gvmap.html) | new, untested |
| QR popup, Donate (QRIS), Check for updates, Save log | `GoggleViewRApp.swift` | new |
| Permissions | `project.yml` -> Info.plist (location, local network, ATS local) | done |
| **WebRTC mode** (5-tap switch, address + QR, bitrate) | `WebRtcBroadcaster.swift`: HTTP+WebSocket server on :8080 serving `webrtc-viewer.html`, offer/answer/ice signaling like the APK, video via [stasel/WebRTC](https://github.com/stasel/WebRTC) SPM package | new, untested |
| **Wi-Fi goggles receiver** (Goggles 3, auto-starts when the phone is on the goggles' 192.168.2.x Wi-Fi) | `WifiRx.swift` - port of `WifiRx`: session probe, ACK/NAK bitmap, fragment reassembly, ordered delivery into `H264Pipeline`. Format documented in `docs/GoggleView-WiFi-and-GPS-protocol.md` | new, untested on hardware |
| Wi-Fi tuning panel (`wifi-panel.html`), clip recording/replay, rbl download | not ported | missing |


## Notes
- Wi-Fi mode: join the goggles' Wi-Fi in iOS Settings first (automatic joining needs the Hotspot Configuration entitlement,
  which free sideload certificates do not have). USB wins if both links deliver data.
- Wi-Fi tuning uses the APK defaults (expire 250 ms, ACK every 10 ms, frame wait 60 ms).
- Everything marked "untested" was written without a compiler or the hardware: expect to fix a few build errors on the first
  GitHub Actions run, then verify each switch on the goggles.
