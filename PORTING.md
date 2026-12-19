# APK -> iOS feature port (v0.1.12)

| Feature (APK) | iOS implementation | Status |
|---|---|---|
| USB goggles video | AccessoryTransport / H264Pipeline (unchanged) | worked before |
| Camera / GPS text, DUML parse | DumlProbe (unchanged) | worked before |
| **RTMP Scanner switch, rescan, port, locked IP** | `RtmpClient.swift` (subnet scan, RTMP publish to `rtmp://host:port/view`, onGvCam/onGvGps) | new, untested on hardware |
| **Bitrate (kbps) + auto-lower on queue overflow** | `Transcoder.swift` (VideoToolbox decode -> re-encode) | new, untested |
| **Map switch / Open / drone + phone position** | `MapPanel.swift` + `PhoneLocation.swift` (GVMap bridge for gvmap.html) | new, untested |
| QR popup, Donate (QRIS), Check for updates, Save log | `GoggleViewRApp.swift` | new |
| Permissions | `project.yml` -> Info.plist (location, local network, ATS local) | done |
| **WebRTC mode** (5-tap switch, address + QR, bitrate) | `WebRtcBroadcaster.swift`: HTTP+WebSocket server on :8080 serving `webrtc-viewer.html`, offer/answer/ice signaling like the APK, video via [stasel/WebRTC](https://github.com/stasel/WebRTC) SPM package | new, untested |
| Wi-Fi goggles receiver, clip recording/replay, rbl download | not ported | missing |
