import Foundation

/// Port of mod.goggleview.DumlProbe. The goggles interleave DUML frames
/// (0x55 header, CRC8 over 3 bytes, CRC16 trailer) with the video bytes.
/// Message 0x0343 (set 3 / id 0x43, OSD) carries lon/lat as radians (float64 LE)
/// at offsets 11 and 19.
struct DumlStats {
    var candidates = 0, crc8Ok = 0, crc16Ok = 0
    var seen = [Int: Int]()
    var lat = Double.nan, lon = Double.nan, positions = 0
}

enum DumlProbe {
    static func crc16(_ b: [UInt8], _ off: Int, _ len: Int) -> Int {
        var c = 13970
        for i in 0..<len {
            c ^= Int(b[off + i])
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 33800 : c >> 1 }
        }
        return c & 0xFFFF
    }

    static func crc8(_ b: [UInt8], _ off: Int, _ len: Int) -> Int {
        var c = 119
        for i in 0..<len {
            c ^= Int(b[off + i])
            for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 140 : c >> 1 }
        }
        return c & 0xFF
    }

    private static func f64(_ b: [UInt8], _ off: Int) -> Double {
        var v: UInt64 = 0
        for i in stride(from: 7, through: 0, by: -1) { v = (v << 8) | UInt64(b[off + i]) }
        return Double(bitPattern: v)
    }

    /// Scans one chunk (frames split across chunks are ignored, like the original).
    static func scan(_ chunk: Data, into s: inout DumlStats) {
        let b = [UInt8](chunk)
        var i = 0
        while i + 13 <= b.count {
            guard b[i] == 0x55 else { i += 1; continue }
            let hi = Int(b[i + 2])
            let len = Int(b[i + 1]) | ((hi & 3) << 8)
            guard (hi & 0xFC) == 4, len >= 13, len <= 1023, i + len <= b.count else { i += 1; continue }
            s.candidates += 1
            guard crc8(b, i, 3) == Int(b[i + 3]) else { i += 1; continue }
            s.crc8Ok += 1
            let msg = Int(b[i + 10]) | (Int(b[i + 9]) << 8)
            s.seen[msg, default: 0] += 1
            let want = Int(b[i + len - 2]) | (Int(b[i + len - 1]) << 8)
            if crc16(b, i, len - 2) == want { s.crc16Ok += 1 }
            if msg == 835 && len >= 29 {
                let lon = f64(b, i + 11) * 180 / .pi
                let lat = f64(b, i + 19) * 180 / .pi
                if abs(lat) <= 90, abs(lon) <= 180, lat != 0 || lon != 0 {
                    s.lat = lat; s.lon = lon; s.positions += 1
                }
            }
            i += len
        }
    }
}
