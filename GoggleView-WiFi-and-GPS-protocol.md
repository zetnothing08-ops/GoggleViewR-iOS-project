# Goggles Wi-Fi stream + GPS layout (for GoggleView-R)

Sources: static analysis of DJI Fly 1.16.0 (iOS, arm64) and the working Android `WifiRx` / `DumlProbe`.
"[Fly]" = confirmed in the Fly disassembly. "[APK]" = taken from the Android code, which works against real goggles.
All multi-byte fields are **little-endian**.

## 1. Transport [Fly + APK]
- UDP. Goggles at **192.168.2.1, port 9003** (Fly's `WifiServicePort` constructor stores exactly this host/port as defaults;
  it also accepts 9000 as an alternative port). Phone joins the goggles' Wi-Fi and gets a 192.168.2.x address.
- Android binds local UDP **12346**, receive timeout 20 ms, buffer 4096. Fly's max datagram size is **1472** (0x5C0).
- Fly names the two logical streams `sw_v1` (control / command stream) and `sw_video`.
- Packets from any address other than 192.168.2.1 are ignored.

## 2. Common 8-byte header [Fly + APK]
| Off | Size | Meaning |
|---|---|---|
| 0 | u16 | bits 15..14 = version (**must be 2**), bits 13..0 = total packet length. Written as `0x8000 \| len`. Must equal the datagram length |
| 2 | u16 | session id |
| 4 | u16 | on data packets: sequence number in bits 15..3 (13 bits, wraps at 8192); low 3 bits are flags. 0 on ACK/probe |
| 6 | u8 | packet type |
| 7 | u8 | checksum = XOR of bytes 0..6 |
Packets shorter than 8 bytes, with a bad length or a bad checksum are dropped.

Types: `0` management / session request (type & 0x7F == 0), `1` control stream (`sw_v1`), `2` **video**, `3` other,
`4` **ACK/NAK report** (phone -> goggles). Fly additionally checks a "TransVer" byte at offset 8 on management packets.

## 3. Session start [APK; Fly confirms a session-id negotiation]
1. Phone picks `session = (random16 | 1)`.
2. Every 1000 ms until video arrives, send this 48-byte probe, patching bytes 2-3 with the session and byte 7 with the XOR:
   `30 80 SS SS 00 00 00 XX d0 e9 64 00 64 00 c0 05 14 00 00 0a 00 64 00 64 00 c0 05 14 00 00 64 00 14 00 64 00 c0 05 14 00 00 64 00 01 01 04 0a 02`
   (`64 00` = 100, `c0 05` = 1472, `14 00` = 20: link parameters; Fly's init struct holds the same 100 / 1472 / 20 values.
   Individual field names are not known; sending the blob as-is is what the Android app does.)
3. The first valid type-2 packet sets "session established"; the phone adopts the session id from the goggles' packet
   (bytes 2-3) and starts ACKs.

## 4. Video packet (type 2, goggles -> phone) [APK]
- Length >= 20. Payload = bytes **20 .. len-1**.
- byte 16: frame id (u8, wraps at 256; frames are delivered in order, up to 8 frames in flight)
- byte 17: bits 6..0 = number of fragments in the frame (1..127); bit 7 = low bit of the fragment index
- bytes 18-19 (u16): fragment index = `((u16 << 1) | bit7 of byte 17)`; if that is >= count, use `((byte18 & 0x1F) << 1) | bit7`
- Reassembly: concatenate fragments 0..count-1 of one frame id -> an H.264 Annex-B access unit (SPS/PPS appear in-stream).
- Sequence number (header bytes 4-5 >> 3, 13 bits) is used for loss tracking.

## 5. ACK / NAK report (type 4, phone -> goggles) [APK; Fly has matching `Nak_Bitmap` / receive-window code]
```
0   u16  0x8000 | totalLen        (totalLen = ((n+3)>>2) + 34, n = number of tracked seqs)
2   u16  session id
4   u16  0
6   u8   4
7   u8   xor(bytes 0..6)
8   u16  lowestSeq  << 3          (left edge of the receive window)
10  u16  highestSeq << 3          (highest sequence seen)
12  u8   n
14  u8   1
16..     2 bits per sequence (4 per byte, LSB first): receive state 0..3, starting at the window's left edge
```
Idle ACK (no gaps): 34 bytes, `34 80 SS SS 00 00 04 XX HH HH HH HH 00 ...` where HH = highestSeq << 3 in both fields.
Cadence: Android sends an ACK every `WifiTune.ack` ms once the session exists.

## 6. GPS [APK DumlProbe + Fly]
Over USB the goggles interleave DUML frames in the video byte stream (verified by the working iOS/Android parser).
Whether the Wi-Fi link carries the same frames (probably in the type-1 / `sw_v1` stream) is NOT verified.
Frame: byte0 `0x55`; byte1 len low 8 bits; byte2 bits 1..0 = len bits 9..8 and `(byte2 & 0xFC) == 0x04`; byte3 crc8 of bytes 0..2;
bytes 4-8 src/dst/seq/flags; byte 9 = cmd set, byte 10 = cmd id (msg = set<<8 | id); payload from byte 11; last 2 bytes crc16.
Drone position = cmd set 3 / id 0x43 (= 835, FC "OSD general" push, `dji_fc_osd_push` exists in Fly):
| Payload off | Type | Field |
|---|---|---|
| 0 | f64 | longitude, **radians** (x 180/pi) |
| 8 | f64 | latitude, **radians** |
| 16 | i16 | height, 0.1 m (public dji-firmware-tools layout) |
| 18,20,22 | i16 | speed x,y,z, 0.1 m/s (same source) |
| 24,26,28 | i16 | pitch, roll, yaw, 0.1 deg (same source) |
Frame offsets used by DumlProbe: lon at frame byte 11, lat at 19 (payload starts at byte 11). Reject 0/0 and out-of-range values.
Status: lon/lat offsets are confirmed by the app that already works; the fields after latitude are from public docs, not yet
verified in Fly's parser.
CRC8: init 0x77 poly 0x8C (reflected) over 3 bytes; CRC16: init 0x3692 poly 0x8408 (reflected) over len-2 bytes.

## 7. Not verified
- Meaning of bytes 8-15 / 21+ of the probe and of video header bytes 8-15, 20-27 (Android ignores them).
- Types 1 and 3 payload formats, and Fly's full management handshake (Android skips it and works).
