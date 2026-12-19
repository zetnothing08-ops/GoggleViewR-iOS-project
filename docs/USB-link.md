# USB goggles link (v0.1.13 trigger, v0.1.14 demux + picture assembly)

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

## v0.1.14 - "link is up but the picture is garbage"

Field log of v0.1.13 (`GoggleViewR-log-20261219-212455.txt` + screenshot):

* accessory `DJI_GOGGLES / GLS_MODEL`, single protocol `com.dji.logiclink`, trigger `failed=0`
* ~2 MB/s (19.2 Mbps) received, `video source = com.dji.logiclink`, SPS parsed -> `1920x1080 H.264`, 4099 DUML frames
* picture: a thin strip of image at the top, the rest flat green  -> the bytes arrive, the decoder is fed wrongly
* first bytes received: `55cc4957 1100 0000 | 55 11 04 92 0e 02 ...` -> the goggles' own packets are
  `55 CC 49 57 | len16 | kind16 | DUML frame`, i.e. the logiclink wrapper, in the receive direction too
* the "LIVE LINK  Bitrate / FPS / Link" boxes are the RTMP publisher's statistics; `--` is normal while RTMP is off

Two defects in the v0.1.13 receive path, both fixed in v0.1.14:

| # | defect | effect | fix |
|---|---|---|---|
| 1 | The channel's raw bytes (video **and** the wrapped DUML frames that are interleaved with it) went straight into the Annex-B splitter. The wrapper/DUML bytes ended up appended to the preceding slice NAL. | MediaCodec (Android) ignores trailing junk, VideoToolbox does not: the slice decodes into garbage / is rejected. | `StreamDemux` strips `55 CC 49 57 ..` wrapper frames and CRC8+CRC16-valid bare DUML frames, delivering DUML to `DumlProbe` and only clean video to `H264Pipeline`. |
| 2 | Every slice NAL was enqueued as its **own** sample. | A picture that is split in several slices is decoded as several mostly-empty pictures: a few rows of image, the rest green. | `H264Pipeline` assembles access units (new picture at `first_mb_in_slice == 0`, SEI, AUD, SPS, PPS) and enqueues all slices of a picture as one AVCC sample. |

Other changes: decoder state is reset when the accessory drops (`onReset`), failed display layers wait for the next IDR
without a data race, the log now records why/when the stream ended and how many accessories remain.

### The stream ended at 21:24:35 (event 16)
`NSStreamEventEndEncountered` with no error text, followed by `No MFi accessory connected`: iOS itself removed the accessory
(`EAAccessoryDidDisconnect`), i.e. the Lightning/USB link dropped or the goggles reset it. The receive rate had already halved
in the last 5 s window. This is below the app (cable/adapter power, goggles USB mode, thermal), not a parsing problem, and the
log cannot tell which. v0.1.14 logs the uptime, rx bytes and remaining accessories at that moment; if it repeats, compare with a
different cable/adapter and with the goggles' USB/"phone" mode.

### What to look for in the next log (`Save log`)
```
usb: wrapper kind XXXX non-DUML payload (N B): <hex>     <- only if the goggles also wrap non-DUML data; send me this line
usb: video is carried inside wrapper frames (kind XXXX)   <- video itself is wrapped; demux unwraps it
usb: logiclink demux wrapped=.. (duml=.. video=.. other=..) bare-duml=.. video=..B stray=..B kinds=[0000:..]
video: h264 pictures=.. multiSlice=.. droppedBeforeIDR=.. layerFailures=.. nal=[1:..,5:..,6:..,7:..,8:..]
```
* `multiSlice` close to `pictures` confirms defect #2 was the cause of the green picture.
* `wrapped ... other>0` with no `video is carried inside wrapper frames` means the goggles send a third kind of wrapped data;
  the printed sample bytes identify it.
* `layerFailures>0` means VideoToolbox rejected samples: send the `h264` line.

### How DJI Fly does it (unpacked DJI Fly iOS app, static analysis; the binary is stripped)
* `DJIMFIEAAccessoryManager` + `DJIMFIService initWithProtocolString:withVideoFlag:readOnly:` - one service object per
  protocol string; `DJIServicePortMFI` owns separate control (`mfiControlService`) and video (`mfiVideoService`) services,
  `DJIServicePortLogicLink` owns a single `mfiCommonService` - the multiplexed `com.dji.logiclink` pipe.
* The C++ layer (`dji::core::MfiServicePort::Impl::Initialize(MfiProtocolType)`) hands every received packet to a callback
  tagged with a `DatalinkAdapterDataType`, which indicates that Fly sorts the multiplexed pipe by packet type instead of treating it as one raw video stream (inferred from the symbol names, the code itself was not traced).
* Fly's Wi-Fi path: `WifiServicePort` 192.168.2.1:9003 (alt. 9000) - already covered by `WifiRx` and the protocol document.
* The binary is stripped; the exact `kind` values of the logiclink wrapper could not be read from it, which is why the demuxer
  learns them at run time and logs what it sees.

### Tests
`python3 tools/test_demux.py` - reference model of `StreamDemux` and of the access-unit assembly, run in CI before the build.
It checks, on synthetic multi-slice streams with random chunking: byte-exact video recovery with wrapped DUML between and
inside NALs, bare DUML, wrapped-video variant, raw passthrough, no false DUML in 300 kB of junk, and that the real packets
from the APK / this log parse. The Swift sources are not compiled by this script; CI's `xcodebuild` step does that.
