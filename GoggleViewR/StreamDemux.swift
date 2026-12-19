import Foundation

/// Splits the byte stream of one goggles accessory channel into
///   * DUML frames (telemetry / camera / GPS)  -> `onDuml`
///   * everything else, i.e. H.264 Annex-B video -> `onVideo`
///
/// Why this exists (v0.1.14): the goggles interleave DUML frames with the video bytes. On the
/// `com.dji.logiclink` pipe every DUML frame is additionally wrapped as
///
///     55 CC 49 57 | len16 LE | kind16 | payload (len bytes)
///
/// (the first bytes ever received from the goggles are exactly such a wrapper around a DUML frame).
/// Up to v0.1.13 these bytes went straight into the H.264 NAL splitter. They end up appended to the
/// slice that precedes them, which VideoToolbox - unlike Android's MediaCodec - does not forgive:
/// the picture turns into a few decodable rows plus flat green (see docs/USB-link.md).
///
/// The demuxer is deliberately conservative:
///   * wrapped frames are recognised by the 4-byte magic only,
///   * bare DUML frames are only stripped when BOTH the CRC8 and the CRC16 match (a false hit inside
///     video data is then practically impossible),
///   * wrapped payloads that are not DUML are forwarded as video once one of them has been seen to start
///     with an Annex-B NAL start code (so a wrapped-video variant of logiclink also works),
///   * everything else is passed through untouched, so a plain raw stream still works.
///
/// Not thread safe: use from one queue (the EA streams live on the main run loop).
final class StreamDemux {

    var onVideo: ((Data) -> Void)?
    var onDuml: ((Data) -> Void)?

    // MARK: diagnostics (written to the log by AccessoryTransport)

    private(set) var wrappedFrames = 0
    private(set) var wrappedDuml = 0
    private(set) var wrappedVideo = 0
    private(set) var wrappedOther = 0
    private(set) var bareDuml = 0
    private(set) var videoBytes = 0
    private(set) var strayBytes = 0
    /// Number of wrapper frames per (kind) value, and the first bytes of the first non-DUML payload per kind.
    private(set) var kinds = [UInt16: Int]()
    private(set) var samples = [UInt16: String]()
    /// true once a non-DUML wrapped payload started with an Annex-B start code.
    private(set) var wrappedVideoSeen = false

    var summary: String {
        let k = kinds.sorted { $0.key < $1.key }
            .map { String(format: "%04x:%d", $0.key, $0.value) }.joined(separator: ",")
        return "demux wrapped=\(wrappedFrames) (duml=\(wrappedDuml) video=\(wrappedVideo) other=\(wrappedOther)) bare-duml=\(bareDuml) video=\(videoBytes)B stray=\(strayBytes)B kinds=[\(k)]"
    }

    // MARK: state

    private static let maxWrapped = 1 << 20
    private var buf = [UInt8]()

    func reset() {
        buf.removeAll(keepingCapacity: true)
    }

    // MARK: feed

    func feed(_ chunk: Data) {
        buf.append(contentsOf: chunk)
        let n = buf.count
        var i = 0
        var rawStart = 0

        scan: while i < n {
            if buf[i] != 0x55 { i += 1; continue }
            // Need at least the first 4 bytes to decide what this is.
            if n - i < 4 { break scan }

            // 1) wrapper: 55 CC 49 57
            if buf[i + 1] == 0xCC && buf[i + 2] == 0x49 && buf[i + 3] == 0x57 {
                if n - i < 8 { break scan }
                let len = Int(buf[i + 4]) | (Int(buf[i + 5]) << 8)
                if len <= Self.maxWrapped {
                    if n - i < 8 + len { break scan }          // wait for the rest
                    flushRaw(rawStart, i)
                    let kind = UInt16(buf[i + 6]) | (UInt16(buf[i + 7]) << 8)
                    handleWrapped(kind: kind, payload: Array(buf[(i + 8)..<(i + 8 + len)]))
                    i += 8 + len
                    rawStart = i
                    continue
                }
                i += 1
                continue
            }

            // 2) bare DUML frame: 55 | len | (len>>8 & 3)|04 | crc8 ...
            let hi = buf[i + 2]
            if (hi & 0xFC) == 0x04 {
                let len = Int(buf[i + 1]) | (Int(hi & 3) << 8)
                if len >= 13, Self.crc8(buf, i, 3) == buf[i + 3] {
                    if n - i < len { break scan }              // wait for the rest
                    let want = UInt16(buf[i + len - 2]) | (UInt16(buf[i + len - 1]) << 8)
                    if Self.crc16(buf, i, len - 2) == want {
                        flushRaw(rawStart, i)
                        bareDuml += 1
                        onDuml?(Data(buf[i..<(i + len)]))
                        i += len
                        rawStart = i
                        continue
                    }
                }
            }
            i += 1
        }

        flushRaw(rawStart, i)
        if i > 0 { buf.removeSubrange(0..<i) }
        // Safety: never hold more than a wrapped frame's worth of unparsed bytes.
        if buf.count > Self.maxWrapped + 16 { buf.removeAll() }
    }

    // MARK: helpers

    private func flushRaw(_ from: Int, _ to: Int) {
        guard to > from else { return }
        // Once the link is known to carry its video inside wrapper frames, loose bytes in between are noise.
        if wrappedVideoSeen { strayBytes += to - from; return }
        videoBytes += to - from
        onVideo?(Data(buf[from..<to]))
    }

    private func handleWrapped(kind: UInt16, payload: [UInt8]) {
        wrappedFrames += 1
        kinds[kind, default: 0] += 1

        if Self.isDuml(payload) {
            wrappedDuml += 1
            onDuml?(Data(payload))
            return
        }
        if samples[kind] == nil {
            samples[kind] = payload.prefix(24).map { String(format: "%02x", $0) }.joined()
            GvLog.log("usb: wrapper kind \(String(format: "%04x", kind)) non-DUML payload (\(payload.count) B): \(samples[kind] ?? "")")
        }
        if !wrappedVideoSeen && Self.startsWithNal(payload) {
            wrappedVideoSeen = true
            GvLog.log("usb: video is carried inside wrapper frames (kind \(String(format: "%04x", kind)))")
        }
        if wrappedVideoSeen {
            wrappedVideo += 1
            videoBytes += payload.count
            onVideo?(Data(payload))
        } else {
            wrappedOther += 1
        }
    }

    /// A complete DUML frame: 55 | len | ver/len | crc8 ... crc16, both CRCs valid.
    static func isDuml(_ p: [UInt8]) -> Bool {
        guard p.count >= 13, p[0] == 0x55, (p[2] & 0xFC) == 0x04 else { return false }
        let len = Int(p[1]) | (Int(p[2] & 3) << 8)
        guard len >= 13, len <= p.count, crc8(p, 0, 3) == p[3] else { return false }
        let want = UInt16(p[len - 2]) | (UInt16(p[len - 1]) << 8)
        return crc16(p, 0, len - 2) == want
    }

    /// Annex-B start code followed by a plausible NAL header (slice, IDR, SEI, SPS, PPS, AUD).
    static func startsWithNal(_ p: [UInt8]) -> Bool {
        var o = -1
        if p.count > 4, p[0] == 0, p[1] == 0, p[2] == 0, p[3] == 1 { o = 4 }
        else if p.count > 3, p[0] == 0, p[1] == 0, p[2] == 1 { o = 3 }
        guard o >= 0 else { return false }
        let h = p[o]
        if h & 0x80 != 0 { return false }
        switch h & 0x1F {
        case 1, 5, 6, 7, 8, 9: return true
        default: return false
        }
    }

    // Same CRCs as DumlProbe (CRC8 init 0x77 poly 0x8C, CRC16 init 0x3692 poly 0x8408), on UInt8 results.
    static func crc8(_ b: [UInt8], _ off: Int, _ len: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: DumlProbe.crc8(b, off, len))
    }

    static func crc16(_ b: [UInt8], _ off: Int, _ len: Int) -> UInt16 {
        UInt16(truncatingIfNeeded: DumlProbe.crc16(b, off, len))
    }
}
