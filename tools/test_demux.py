#!/usr/bin/env python3
"""Reference model + self-test for GoggleViewR/StreamDemux.swift and the access-unit logic in
GoggleViewR/H264Pipeline.swift.  The Swift code is a line-by-line port of the functions below; this
script proves the algorithm on synthetic goggles streams (wrapped DUML, bare DUML, wrapped video,
random chunking, false-positive resistance).  Run:  python3 tools/test_demux.py
"""
import random, struct, sys

# ---------------------------------------------------------------- CRCs (same as DumlProbe.swift)
def crc8(b, off, n):
    c = 119
    for i in range(n):
        c ^= b[off + i]
        for _ in range(8):
            c = (c >> 1) ^ 140 if c & 1 else c >> 1
    return c & 0xFF

def crc16(b, off, n):
    c = 13970
    for i in range(n):
        c ^= b[off + i]
        for _ in range(8):
            c = (c >> 1) ^ 33800 if c & 1 else c >> 1
    return c & 0xFFFF

def duml(sender, receiver, seq, cmd_set, cmd_id, payload=b"", ctype=0x40):
    n = 13 + len(payload)
    d = bytearray([0x55, n & 0xFF, ((n >> 8) & 3) | 4, 0, sender, receiver, seq >> 8, seq & 0xFF, ctype, cmd_set, cmd_id])
    d += payload
    d[3] = crc8(d, 0, 3)
    d += struct.pack("<H", crc16(d, 0, len(d)))
    return bytes(d)

def wrap(payload, kind=0):
    return b"\x55\xCC\x49\x57" + struct.pack("<HH", len(payload), kind) + payload

# ---------------------------------------------------------------- StreamDemux.swift
class Demux:
    MAXW = 1 << 20
    def __init__(self):
        self.buf = bytearray(); self.video = bytearray(); self.duml = []
        self.wrapped_video_seen = False
        self.wrapped = self.wrapped_duml = self.wrapped_video = self.wrapped_other = self.bare = self.stray = 0

    @staticmethod
    def is_duml(p):
        if len(p) < 13 or p[0] != 0x55 or (p[2] & 0xFC) != 4: return False
        n = p[1] | ((p[2] & 3) << 8)
        if n < 13 or n > len(p) or crc8(p, 0, 3) != p[3]: return False
        return crc16(p, 0, n - 2) == p[n - 2] | (p[n - 1] << 8)

    @staticmethod
    def starts_with_nal(p):
        o = -1
        if len(p) > 4 and p[:4] == b"\0\0\0\1": o = 4
        elif len(p) > 3 and p[:3] == b"\0\0\1": o = 3
        if o < 0: return False
        h = p[o]
        return not (h & 0x80) and (h & 0x1F) in (1, 5, 6, 7, 8, 9)

    def flush_raw(self, a, b):
        if b <= a: return
        if self.wrapped_video_seen: self.stray += b - a; return
        self.video += self.buf[a:b]

    def handle_wrapped(self, kind, payload):
        self.wrapped += 1
        if self.is_duml(payload):
            self.wrapped_duml += 1; self.duml.append(bytes(payload)); return
        if not self.wrapped_video_seen and self.starts_with_nal(payload): self.wrapped_video_seen = True
        if self.wrapped_video_seen: self.wrapped_video += 1; self.video += payload
        else: self.wrapped_other += 1

    def feed(self, chunk):
        self.buf += chunk
        b = self.buf; n = len(b); i = 0; raw = 0
        while i < n:
            if b[i] != 0x55: i += 1; continue
            if n - i < 4: break
            if b[i+1] == 0xCC and b[i+2] == 0x49 and b[i+3] == 0x57:
                if n - i < 8: break
                ln = b[i+4] | (b[i+5] << 8)
                if ln <= self.MAXW:
                    if n - i < 8 + ln: break
                    self.flush_raw(raw, i)
                    self.handle_wrapped(b[i+6] | (b[i+7] << 8), bytes(b[i+8:i+8+ln]))
                    i += 8 + ln; raw = i; continue
                i += 1; continue
            hi = b[i+2]
            if (hi & 0xFC) == 4:
                ln = b[i+1] | ((hi & 3) << 8)
                if ln >= 13 and crc8(b, i, 3) == b[i+3]:
                    if n - i < ln: break
                    if crc16(b, i, ln - 2) == b[i+ln-2] | (b[i+ln-1] << 8):
                        self.flush_raw(raw, i); self.bare += 1
                        self.duml.append(bytes(b[i:i+ln])); i += ln; raw = i; continue
            i += 1
        self.flush_raw(raw, i)
        del self.buf[:i]

# ---------------------------------------------------------------- H264Pipeline.swift (NAL split + AU assembly)
def extract_nals(d):
    starts = []; i = 0
    while i + 2 < len(d):
        if d[i] == 0 and d[i+1] == 0:
            if i + 3 < len(d) and d[i+2] == 0 and d[i+3] == 1: starts.append((i, i+4)); i += 4; continue
            if d[i+2] == 1: starts.append((i, i+3)); i += 3; continue
        i += 1
    if not starts: return [], d
    nals = []
    for k in range(len(starts) - 1):
        end = starts[k+1][0]
        while end > starts[k][1] and d[end-1] == 0: end -= 1
        if end > starts[k][1]: nals.append(bytes(d[starts[k][1]:end]))
    return nals, bytes(d[starts[-1][0]:])

class Pipeline:
    def __init__(self):
        self.carry = b""; self.pending = []; self.have_sps = self.have_pps = False; self.saw_key = False
        self.pictures = []; self.dropped = 0
    def feed(self, data):
        nals, self.carry = extract_nals(self.carry + data)
        for n in nals: self.handle(n)
    def handle(self, nal):
        if not nal or nal[0] & 0x80: return
        t = nal[0] & 0x1F
        if t in (7, 8):
            self.flush(); 
            if t == 7: self.have_sps = True
            else: self.have_pps = True
        elif t in (6, 9): self.flush()
        elif t in (5, 1):
            starts = len(nal) > 1 and nal[1] & 0x80 != 0
            if starts: self.flush()
            if not (self.have_sps and self.have_pps): return
            if t == 5 and starts: self.saw_key = True
            if not self.saw_key: self.dropped += 1; return
            self.pending.append(nal)
    def flush(self):
        if self.pending: self.pictures.append(self.pending); self.pending = []

# ---------------------------------------------------------------- synthetic stream
def slice_nal(kind, first_mb0, size, rnd):
    hdr = 0x65 if kind == 5 else 0x41
    first = 0x80 if first_mb0 else 0x40         # ue(0) = "1", otherwise a leading 0 bit
    body = bytes(rnd.choice([0x55, 0x11, 0xCC, 0x49, 0x57, 0x80, 0x37]) if rnd.random() < .25 else rnd.randrange(2, 256) for _ in range(size))
    body = body.replace(b"\0\0", b"\x01\x01")  # no accidental start codes (emulation prevention)
    return bytes([hdr, first]) + body

SPS = bytes([0x67, 0x64, 0, 0x28, 0xAC, 0xD9, 0x40, 0x78, 0x02, 0x27, 0xE5, 0xC0, 0x44, 0, 0, 3, 0, 4, 0, 0, 3, 0, 0xF0, 0x3C, 0x60, 0xC6, 0x58])
PPS = bytes([0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0])

def make_pictures(rnd, n=40, slices=4):
    pics = []
    for f in range(n):
        kind = 5 if f % 10 == 0 else 1
        nals = []
        if kind == 5: nals += [SPS, PPS]
        for s in range(slices):
            nals.append(slice_nal(kind, s == 0, rnd.randrange(300, 2500), rnd))
        pics.append(nals)
    return pics

def annexb(nals):
    return b"".join(b"\0\0\0\1" + n for n in nals)

def chunked(data, rnd, lo=1, hi=4096):
    i = 0
    while i < len(data):
        k = rnd.randrange(lo, hi); yield data[i:i+k]; i += k

def run(stream, rnd):
    d = Demux(); p = Pipeline()
    for c in chunked(stream, rnd):
        before = len(d.video); d.feed(c)
        if len(d.video) > before: p.feed(bytes(d.video[before:]))
    p.feed(b"\0\0\0\1\x09\xf0\0\0\0\1\x09\xf0")   # a following AUD (the NAL splitter holds the last NAL until the next start code) flushes the last picture
    return d, p

def ok(cond, msg):
    print(("PASS " if cond else "FAIL ") + msg)
    return cond

def main():
    rnd = random.Random(7); good = True
    pics = make_pictures(rnd)
    video = b"".join(annexb(p) for p in pics)
    nslices = sum(1 for p in pics for n in p if n[0] & 0x1F in (1, 5))

    # 1) wrapped DUML between NAL units (what the goggles log shows), random chunking
    seq = 0; parts = []; frames = []
    for p in pics:
        for n in p:
            parts.append(b"\0\0\0\1" + n)
            if rnd.random() < .6:
                f = duml(2, 1, seq, 9, 0x36, bytes(rnd.randrange(256) for _ in range(rnd.randrange(0, 40)))); seq += 1
                parts.append(wrap(f)); frames.append(f)
    d, pl = run(b"".join(parts), rnd)
    good &= ok(bytes(d.video) == video, "wrapped DUML between NALs: video bytes identical to the encoder output")
    good &= ok(d.duml == frames, f"all {len(frames)} DUML frames recovered, in order")
    good &= ok(len(pl.pictures) == len(pics) and all(len(x) == 4 for x in pl.pictures), "4-slice pictures assembled into one sample each")

    # 2) DUML injected INSIDE a NAL (worst case: raw splice at arbitrary byte offsets)
    out = bytearray(video); frames = []; seq = 0
    cuts = sorted(rnd.sample(range(50, len(video) - 50), 60), reverse=True)
    for c in cuts:
        f = duml(2, 1, seq, 3, 0x43, bytes(24)); seq += 1
        out[c:c] = wrap(f); frames.append(f)
    d, pl = run(bytes(out), rnd)
    good &= ok(bytes(d.video) == video, "wrapped DUML spliced mid-NAL: video restored byte-exact")
    good &= ok(sorted(d.duml) == sorted(frames), "mid-NAL DUML frames all recovered")

    # 3) bare (unwrapped) DUML frames
    out = bytearray(video); frames = []
    for c in sorted(rnd.sample(range(50, len(video) - 50), 60), reverse=True):
        f = duml(2, 1, 1, 2, 25); out[c:c] = f; frames.append(f)
    d, _ = run(bytes(out), rnd)
    good &= ok(bytes(d.video) == video and len(d.duml) == 60, "bare DUML spliced into video: stripped, video byte-exact")

    # 4) video carried inside wrapper frames (kind != 0) + wrapped DUML
    parts = []; frames = []; seq = 0; i = 0
    while i < len(video):
        k = rnd.randrange(200, 3000); parts.append(wrap(video[i:i+k], 1)); i += k
        if rnd.random() < .3:
            f = duml(2, 1, seq, 9, 0x36); seq += 1; parts.append(wrap(f, 0)); frames.append(f)
    d, _ = run(b"".join(parts), rnd)
    good &= ok(bytes(d.video) == video and d.duml == frames, "wrapped-video variant: payloads re-joined, DUML separated")

    # 5) pure raw stream untouched
    d, pl = run(video, rnd)
    good &= ok(bytes(d.video) == video and not d.duml, "raw Annex-B stream passes through unchanged")

    # 6) false positives: random data full of 0x55 / CC 49 57 must never be eaten
    junk = bytes(rnd.choice([0x55, 0xCC, 0x49, 0x57, 0x04, 0x0D, 0x01, 0x80]) if rnd.random() < .5 else rnd.randrange(256) for _ in range(300000))
    junk = junk.replace(b"\x55\xCC\x49\x57", b"\x55\xCC\x49\x58")           # not the magic
    d = Demux()
    for c in chunked(junk, rnd): d.feed(c)
    good &= ok(bytes(d.video) + bytes(d.buf) == junk and not d.duml, "300 kB of 0x55-heavy junk: nothing stripped (no false DUML)")

    # 8) real packets: the APK's hello frames and the test vectors from docs/USB-link.md are valid wrapped DUML
    real = ["55cc49572d000000552d04f20228f3fe40009902020000d507000000000013000d0063616d6361705f636f6d6d6f6e00000000d093923a",
            "55cc49571b000000551b0475023cf4fe400088170000230041505000000000000258a63418",
            "55cc49570d000000550d0433020100014002194f53", "55cc49570d000000550d04330201000240021fb413",
            "55cc49570d000000550d043302010003400229ba5b", "55cc49570d000000550d04330201000440022b892f"]
    d = Demux()
    for h in real: d.feed(bytes.fromhex(h))
    # (the APK's hello1/hello2 constants carry 2 loose bytes after the wrapped frame: 92 3a / 34 18)
    good &= ok(d.wrapped_duml == len(real) and bytes(d.video) == bytes.fromhex("923a3418"),
               f"{len(real)} real APK / documented wrapped DUML packets parse (CRC8+CRC16 valid)")
    # the first packet the goggles sent in the user's log (24 of 25 bytes were logged; last byte unknown)
    first = bytes.fromhex("55cc495711000000551104920e02fe020009360000000025")
    good &= ok(first[:4] == b"\x55\xCC\x49\x57" and (first[4] | first[5] << 8) == 17 and crc8(first, 8, 3) == first[11],
               "goggles' first packet from the log is a wrapper around DUML (len 17, CRC8 ok)")

    # 7) old behaviour for comparison: slices as separate samples
    sep = sum(1 for p in pics for n in p if n[0] & 0x1F in (1, 5))
    print(f"INFO old pipeline would submit {sep} samples for {len(pics)} pictures ({sep/len(pics):.1f} slices each)")
    print("ALL PASS" if good else "FAILURES")
    return 0 if good else 1

if __name__ == "__main__":
    sys.exit(main())
