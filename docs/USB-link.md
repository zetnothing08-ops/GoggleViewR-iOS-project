# USB goggles link (v0.1.13)

Sources: decompiled `GoggleViewR_v0_1_12.apk` (`mod.goggleview.I` accessory reader, `mod.goggleview.j`
liveview trigger, `a.e` DUML framer) and static analysis of DJI Fly 1.16.0 iOS (`DJIMFIService`,
`com.dji.*` protocol strings, `isLogicLink`).

## Why earlier iOS builds got no video
The goggles stay silent until the app announces itself. The APK writes, while the accessory is open:

| every | packet |
|---|---|
| 1 s | `hello1`, `hello2` - two fixed wrapped DUML frames (set 0x00, ids 0x99 "camcap_common" and 0x88 "APP") |
| 5 s | four empty camera requests: set 0x02, ids 25 / 31 / 41 / 43 |

Wire format: `55 CC 49 57 | len16 LE | 00 00 | DUML frame`; DUML frame = `55 | len | (len>>8&3)|4 | crc8 | 02 | 01 | seq(BE) | 40 | set | id | payload | crc16 LE`
(CRC8 init 0x77 poly 0x8C, CRC16 init 0x3692 poly 0x8408; both verified against the APK constants).
The first iOS builds only listened, so nothing was ever sent.

Test vectors (seq counter starts at 1, shared by the four requests):
```
25 -> 55cc49570d000000550d0433020100014002194f53
31 -> 55cc49570d000000550d04330201000240021fb413
41 -> 55cc49570d000000550d043302010003400229ba5b
43 -> 55cc49570d000000550d04330201000440022b892f
```

## iOS differences handled in `AccessoryTransport`
* Goggles are an MFi accessory with up to four protocol strings (`com.dji.logiclink` = one multiplexed pipe,
  or separate `common` / `protocol` / `video` sessions like DJI Fly's `DJIMFIService`s). All offered ones are opened.
* The channel that shows Annex-B SPS+PPS becomes the video source; other channels only feed the DUML parser.
  If none shows SPS/PPS within 6 s the busiest channel is used.
* Trigger packets go to every channel except `com.dji.video`. If no video arrives, wrapped / bare DUML
  packets alternate every 10 s.
* Reconnect watchdog every 3 s; accessory with an unusual name is accepted if it offers a declared protocol.
* "Save log" now contains accessory name/protocols, first bytes per channel, per-channel byte counts, chosen source.
