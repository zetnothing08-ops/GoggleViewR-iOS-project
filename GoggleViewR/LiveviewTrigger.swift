import Foundation

/// Port of the APK's `mod.goggleview.j` ("dji-liveview-trigger" thread) and the
/// DUML framer `a.e`.
///
/// The goggles do not start pushing video by themselves. While the APK has the
/// USB accessory open it writes, from a background thread:
///   * every 1 s : two fixed "app attached" packets (`hello1`, `hello2`)
///   * every 5 s : four empty camera requests (DUML set 0x02, ids 25/31/41/43)
/// Until those arrive the accessory stream stays silent, which is exactly the
/// "no live feed" symptom of the first iOS builds (they only ever listened).
///
/// Packet layout (verified against the APK constants, CRC8 + CRC16 both match):
///   55 CC 49 57 | len16 LE | 00 00 | DUML frame
///   DUML frame  : 55 | len&FF | (len>>8 & 3)|04 | crc8 | sender | receiver |
///                 seq hi | seq lo | 40 | cmdSet | cmdId | payload | crc16 LE
///
/// Use on the main thread only (the EA streams live on the main run loop).
final class LiveviewTrigger {

    /// Copied byte-for-byte from `mod.goggleview.j.k` / `.l`.
    static let hello1: [UInt8] = LiveviewTrigger.hex(
        "55cc49572d000000552d04f20228f3fe40009902020000d507000000000013000d0063616d6361705f636f6d6d6f6e00000000d093923a")
    static let hello2: [UInt8] = LiveviewTrigger.hex(
        "55cc49571b000000551b0475023cf4fe400088170000230041505000000000000258a63418")
    static let settingIds: [UInt8] = [25, 31, 41, 43]

    /// Writes one packet to the goggles. Returns true when some channel accepted it.
    var write: (([UInt8]) -> Bool)?
    var onStatus: ((String) -> Void)?

    /// true  = packets wrapped in `55 CC 49 57 ...` exactly like the Android USB link.
    /// false = bare DUML frames (fallback the transport tries if wrapped ones get no answer).
    var wrapped = true

    private(set) var sent = 0
    private(set) var failed = 0
    private(set) var settings = 0

    private var seq: UInt16 = 1
    private var timer: DispatchSourceTimer?
    private var lastSettings = Date.distantPast
    private var lastReport = Date()

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        sent = 0; failed = 0; settings = 0
        lastSettings = .distantPast
        lastReport = Date()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 1.0)
        t.setEventHandler { [weak self] in self?.fire() }
        timer = t
        t.resume()
        onStatus?("Liveview trigger started")
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    // MARK: loop (APK: j.j())

    private func fire() {
        let a = send(Self.hello1)
        let b = send(Self.hello2)
        if a && b { sent += 1 } else { failed += 1 }

        let now = Date()
        if now.timeIntervalSince(lastSettings) >= 5 {
            if sendSettings() { settings += 1 }
            lastSettings = now
        }
        if now.timeIntervalSince(lastReport) >= 5 {
            onStatus?("Liveview trigger sent=\(sent) failed=\(failed) settings=\(settings) wrapped=\(wrapped)")
            lastReport = now
        }
    }

    /// APK: j.f() - all four are always built (sequence advances) even if a write fails.
    private func sendSettings() -> Bool {
        var any = false
        for id in Self.settingIds {
            if send(frame(id: id)) { any = true }
        }
        return any
    }

    private func send(_ packet: [UInt8]) -> Bool {
        guard let w = write else { return false }
        if wrapped { return w(packet) }
        // Strip the 8-byte wrapper (and any trailing bytes after the DUML frame).
        guard packet.count > 8 else { return false }
        let len = Int(packet[4]) | (Int(packet[5]) << 8)
        let end = min(packet.count, 8 + len)
        return w(Array(packet[8..<end]))
    }

    // MARK: framing (APK: a.e.d + a.e.g)

    /// Wrapped DUML frame: sender 0x02, receiver 0x01, type 0x40, set 0x02, empty payload.
    func frame(id: UInt8) -> [UInt8] {
        let n = 13
        let s = seq
        seq &+= 1
        var d = [UInt8](repeating: 0, count: n)
        d[0] = 0x55
        d[1] = UInt8(n & 0xFF)
        d[2] = UInt8(((n >> 8) & 3) | 4)
        d[3] = UInt8(DumlProbe.crc8(d, 0, 3))
        d[4] = 2
        d[5] = 1
        d[6] = UInt8(s >> 8)
        d[7] = UInt8(s & 0xFF)
        d[8] = 0x40
        d[9] = 2
        d[10] = id
        let c = DumlProbe.crc16(d, 0, 11)
        d[11] = UInt8(c & 0xFF)
        d[12] = UInt8((c >> 8) & 0xFF)
        return [0x55, 0xCC, 0x49, 0x57, UInt8(n & 0xFF), UInt8((n >> 8) & 0xFF), 0, 0] + d
    }

    private static func hex(_ s: String) -> [UInt8] {
        var out = [UInt8]()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }
}
