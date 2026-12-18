<div align="center">

# GoggleView

**A lightweight live-video viewer for DJI Goggles on DJI RC2.**

![Version](https://img.shields.io/badge/version-0.3.4-blue)
![Platform](https://img.shields.io/badge/platform-Android%208.0%2B-green)
![License](https://img.shields.io/badge/license-CC%20BY%204.0-lightgrey)

<img width="510" height="285" img src="Images/main menu.jpg" />

</div>

> [!IMPORTANT]
> **GoggleView is an independent, unofficial project. It is not a DJI product.**
> It is not made, endorsed, sponsored, certified or supported by SZ DJI Technology Co., Ltd. or any of its affiliates. See the [Disclaimer](#disclaimer).

---

## Table of contents

- [Overview](#overview)
- [Features](#features)
- [How it works](#how-it-works)
- [Compatibility](#compatibility)
- [Permissions](#permissions)
- [Repository layout](#repository-layout)
- [Changelog](#changelog)
- [Support the project](#support-the-project)
- [Disclaimer](#disclaimer)
- [License](#license)

## Overview

GoggleView shows the live video feed from DJI Goggles on an Android device. It is built to stay small and fast, and it adds practical tools around the video: a map overlay, instant replay, a replay that saves itself when the signal is lost, and ways to share the feed to other screens.

## Features

| Feature | What it does |
|---|---|
| **USB live view** | Shows the goggles' video on the DJI RC2 over a USB cable, using hardware H.264 decoding. |
| **Wi-Fi Liveview** | Receives the video wirelessly from DJI Goggles 3, with packet-loss recovery and a selectable performance mode. |
| **WebRTC wireless stream** | Shares the feed to any browser on the same Wi-Fi network, by address or QR code. |
| **RTMP Server** | Accepts an H.264 RTMP stream from another device and plays it in the app. |
| **Map Overlay** | Shows the aircraft and DJI RC2 position on a map above the video, with a SAVE MAP option. |
| **Instant Replay** | Replays the last seconds of the feed and saves the clip. |
| **Replay Before Loss** | Automatically saves the moments before the live feed is lost. |
| **Waiting Feed** | Shows your own logo or video, with Blink or Retro effects, while no live video is available. |
| **Lens Feed** | Lens Feed is a set of picture adjustments applied to the live video. |
| **RAM cleaner** | Frees memory before streaming by stopping background apps. |
| **Updates and release notes** | Checks for new builds, downloads them and shows what's new. |
| **GoggleView-R link** | Stats, RTMP Server and Map Overlay stay in sync with the companion app [GoggleView-R.](https://github.com/K-i-k-i-k/GoggleView-R) |

## How it works

### USB live view
The goggles present themselves to the DJI RC2 as a USB accessory. After you allow USB access, GoggleView reads the video data from the cable, detects the stream's key frames and feeds the stream to the device's hardware H.264 decoder. If the decoder loses sync, it waits for the next key frame before continuing, so the picture recovers on its own.

### Wi-Fi Liveview
With DJI Goggles 3, you can use the goggles' Share Liveview to Mobile Device over Wi-Fi. GoggleView connects to the goggles' hotspot, receives the video as network packets and rebuilds the frames. When packets are lost, it asks the goggles to resend them.
The **Wi-Fi performance mode** panel lets you trade delay against smoothness:

- **Receive buffer**: larger absorbs bursts of packets.
- **Loss wait**: shorter means less delay, longer means smoother video.
- **Resend speed**: how often lost packets are requested again (Gentle, Normal or Fast).
- **Frame wait**: how long to wait for resends before giving up on a frame.

A live stats line shows how the link is performing. Pressing **Apply** restarts the app so every setting takes effect. While using Share Liveview over Wi-Fi, some USB-only features are not available; the app warns you about this.

### WebRTC wireless stream
Turn on **Wireless stream** and the app starts a small web server on the DJI RC2. Open the shown address, or scan the QR code, from any device on the same Wi-Fi, and the feed plays in the browser with no app needed. Minimum and maximum bitrate (100 to 20,000 kbps) are adjustable and apply when the next viewer connects. The viewer page also detects the picture's aspect ratio (for example 16:9 or 4:3).

### RTMP Server
Turn on **RTMP Server** and the app listens on port 4321. Point any RTMP encoder or camera app at the address shown in the panel, and the stream opens in GoggleView automatically. Only H.264 video is supported, and one publisher is accepted at a time.
The **Advanced** section lets you tune:

- Receive buffer and flow window
- Latency catch-up (skips ahead to the next key frame when the video falls too far behind)
- Connection timeout (drops a publisher that sends nothing)
- Replace-current-stream behavior
- Wi-Fi performance mode and Auto startup

### Map Overlay
The map is drawn on top of the video and uses OpenStreetMap data, with a small offline placeholder map so it can start without a download. It waits for the aircraft's home point, then shows the aircraft track and your DJI RC2's position (location permission required). Controls include Center, Track, DJI RC2 position, Replay and a **Transparency** slider; double-tap toggles the full-screen map.
**SAVE MAP** stores the current coordinates together with the last 28 seconds of replay while the live feed keeps running. **DISCARD** only cancels, so you can press SAVE MAP again. Saved data is erased when you exit the app.

### Instant Replay and Replay Before Loss
GoggleView keeps a rolling buffer of the most recent video. **Instant Replay** plays it back on demand and can save it to your Downloads folder as `GoggleView_replay_...`.
**Replay Before Loss** watches for the goggles' no-signal banner and standby picture. When the live feed is lost, it saves the clip from just before the loss, and you can export the last clip to Downloads. The clip is only saved once the app no longer receives a live feed from the aircraft.

### Waiting Feed
While no live video is available, the screen shows what you choose: a custom logo (size adjustable with a slider) or a looping video from your DJI RC2, optionally with Blink or Retro screen effects. It has its own on/off checkbox.

### Lens Feed
Lens Feed is a set of picture adjustments applied to the live video before it is shown on screen. It fixes the two things that usually look wrong with a wide-angle FPV/action-camera feed: the wrong aspect ratio and the fisheye distortion. It also adds a highlight-tone adjustment.

### RAM cleaner
Before streaming, the app can free memory by stopping background apps, while leaving screen-recording and gallery tools running.

### Updates and release notes
**Check Updates** looks for a newer build, downloads it and starts the install (you must allow GoggleView to install apps). **Release Notes** shows what changed in the installed version.

### GoggleView-R link
The companion app for GoggleView. It finds GoggleView on your network, links up with it and sends your goggles' live video across. Check [GoggleView-R.](https://github.com/K-i-k-i-k/GoggleView-R)

## Compatibility

| Item | Details |
|---|---|
| Android | 8.0 (API 26) or newer |
| Devices | DJI RC2 |
| Goggles (USB live view) | DJI Goggles 2, Goggles 3, Goggles N3, Goggles Integra |
| Goggles (Wi-Fi Liveview) | DJI Goggles 3 |
| CPU | armeabi-v7a (32-bit) |

Product names are used only to describe compatibility. Actual results depend on goggles firmware, the DJI RC2 and the Wi-Fi environment.

## Permissions

| Permission | Why it is needed |
|---|---|
| Internet, network and Wi-Fi state | WebRTC, RTMP, Wi-Fi Liveview, update checks and map tiles |
| Fine and coarse location | Showing the DJI RC2's position on the map |
| Network state change | Keeping the connection to the goggles' hotspot |
| Request install packages | Installing updates from inside the app |
| Query all packages and kill background processes | RAM cleaner |

## Repository layout

```
app/src/main/assets/   WebRTC, RTMP and Wi-Fi panels, map, viewer page, offline map placeholder
app/src/main/res/      menu icons, popup background, launcher icon, USB accessory filter
CHANGELOG.md           full version history
LICENSE                CC BY 4.0 legal code
```

This repository contains the app's resources and documentation. Compiled APKs are not committed.

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for the complete history from v0.1.4.

## Support the project

GoggleView is free and developed in spare time. If it is useful to you and you would like to support its development, you can do so here:

<img width="180" height="180" alt="kikik_sociabuzz_qr_with_logo" src="https://github.com/user-attachments/assets/05601499-fc23-4abd-be2f-06cdc3d8b5b3" />

**[sociabuzz.com/msf_kikik/tribe](https://sociabuzz.com/msf_kikik/tribe)**

Support is entirely optional and does not unlock any features. Thank you!

## Disclaimer

- **Not affiliated with DJI.** GoggleView is an independent project. It is not a DJI product and is not made, authorized, endorsed, sponsored or supported by SZ DJI Technology Co., Ltd. or its affiliates.
- **Trademarks.** DJI, DJI Goggles, DJI RC and related names and logos are trademarks of their respective owners. They are used here only to identify compatible hardware.
- **Use at your own risk.** The software is provided "as is", without warranty of any kind. The authors are not liable for any damage, data loss, loss of equipment or injury arising from its use.
- **Not a safety tool.** GoggleView is a convenience viewer. Video can be delayed, freeze or drop, and the map can be inaccurate or unavailable. Do not rely on it for flight safety, navigation or decision-making. Always keep visual line of sight and use the official DJI app and equipment for flight-critical information.
- **Warranty.** Using third-party software with your equipment may affect your warranty or support eligibility. Check the manufacturer's terms.
- **Laws and privacy.** You are responsible for following local drone, aviation, recording and privacy laws, including when you save or share video and location data.

## License

Licensed under the [Creative Commons Attribution 4.0 International](https://creativecommons.org/licenses/by/4.0/) license (CC BY 4.0). See [LICENSE](LICENSE). You may share and adapt this material, including commercially, as long as you give appropriate credit, link to the license and indicate if changes were made.
