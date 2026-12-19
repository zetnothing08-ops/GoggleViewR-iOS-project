# Changelog

## 0.1.14
- USB: new `StreamDemux` - removes the `55 CC 49 57` logiclink wrapper frames and CRC-valid DUML frames from the video bytes
  (they were being fed into the H.264 parser). DUML now reaches `DumlProbe` as complete frames.
- H.264: slices of one picture are submitted to VideoToolbox as ONE sample (access-unit assembly) instead of one sample per slice.
- Decoder resets when the accessory drops; display-layer failure recovery no longer races the decode queue.
- Log: demux statistics, wrapper `kind` samples, decoder statistics every 5 s, end-of-stream details.
- CI: runs `tools/test_demux.py` before building.

## 0.1.13
- USB: `LiveviewTrigger` (hello packets + camera requests), all MFi protocols opened, video-channel detection, reconnect watchdog.

## 0.1.12
- Wi-Fi goggles receiver (`WifiRx`), WebRTC mode, RTMP scanner, map, QR/donate/update check.
