import Darwin
import Foundation

/// Port of mod.goggleview.WifiRx - receiver for the DJI Goggles 3 Wi-Fi video link.
///
/// Protocol (see GoggleView-WiFi-and-GPS-protocol.md): UDP to 192.168.2.1:9003, 8-byte header
/// (u16 0x8000|len, u16 session, u16 seq<<3, u8 type, u8 xor), type 2 = video fragments,
/// type 4 = ACK/NAK bitmap sent by the phone. Frames are reassembled from fragments and handed
/// to `onFrame` as Annex-B H.264 access units.
final class WifiRx {
    static let shared = WifiRx()

    /// A complete H.264 access unit (Annex-B).
    var onFrame: ((Data) -> Void)?
    /// true = video flowing, false = link lost.
    var onStatus: ((Bool) -> Void)?

    // WifiTune defaults
    private let expireMs = 250.0, ackMs = 10.0, frameWaitMs = 60.0
    private static let remoteIP = "192.168.2.1"
    private static let remotePort: UInt16 = 9003
    private static let localPort: UInt16 = 12346

    private let lock = NSLock()
    private var running = false
    private var _receiving = false
    private var _frames = 0, _dropped = 0, _rtxReq = 0, _pkts = 0, _bad = 0, _probes = 0, _bytes = 0

    var receiving: Bool { lock.lock(); defer { lock.unlock() }; return _receiving }
    var statsLine: String {
        lock.lock(); defer { lock.unlock() }
        return "Wi-Fi: pkts=\(_pkts) bad=\(_bad) frames=\(_frames) dropped=\(_dropped) rtxReq=\(_rtxReq) probes=\(_probes)"
    }

    // MARK: socket + session state (worker thread only)
    private var fd: Int32 = -1
    private var remote = sockaddr_in()
    private var session = 1
    private var gs = 0                       // session id learned from the goggles
    private var haveSess = false, haveSeq = false, haveDel = false
    private var hi = 0
    private var tick = 0
    private var st = [UInt8](repeating: 0, count: 8192)      // 0 unknown, 1 received, 2 missing, 3 expired
    private var fmTick = [Int](repeating: 0, count: 8192)
    private var fmTime = [Double](repeating: 0, count: 8192)
    private var tier = [UInt8](repeating: 0, count: 8192)
    private var t1Tick = [Int](repeating: 0, count: 8192)
    private var lastDel = 0
    private var sId = [Int](repeating: -1, count: 8)
    private var sCnt = [Int](repeating: 0, count: 8)
    private var sGot = [Int](repeating: 0, count: 8)
    private var sTime = [Double](repeating: 0, count: 8)
    private var sFr = [[Data?]](repeating: [Data?](repeating: nil, count: 128), count: 8)
    private var lastProbe = 0.0, lastAck = 0.0, lastVideo = 0.0, lastStatus = 0.0, sessStart = 0.0

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    // MARK: lifecycle

    func start() {
        lock.lock(); let go = !running; running = true; lock.unlock()
        guard go else { return }
        Thread.detachNewThread { [self] in loop() }
    }

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func loop() {
        resetState()
        while isRunning {
            if fd < 0 && !open() { Thread.sleep(forTimeInterval: 1); continue }
            let t = Self.now()
            if !receiving {
                if t - lastProbe >= 1000 {
                    sendProbe(); lastProbe = t
                    if t - sessStart >= 5000 { newSession() }
                }
            } else if t - lastVideo > 3000 {
                post(false); resetState(); continue
            }
            recvOnce()
            pump()
            let t2 = Self.now()
            if haveSess && t2 - lastAck >= ackMs { sendAck(); lastAck = t2 }
            if receiving && t2 - lastStatus >= 1000 { lastStatus = t2 }
        }
        closeSock()
    }

    private func post(_ ok: Bool) { onStatus?(ok) }

    private func newSession() {
        session = Int(UInt16.random(in: 0...65535) | 1)
        sessStart = Self.now()
    }

    private func resetState() {
        closeSock()
        lock.lock(); _receiving = false; lock.unlock()
        haveSess = false; haveSeq = false; haveDel = false
        hi = 0; tick = 0; gs = 0; lastDel = 0
        for i in 0..<8192 { st[i] = 0; tier[i] = 0; fmTick[i] = 0; fmTime[i] = 0; t1Tick[i] = 0 }
        for i in 0..<8 { sId[i] = -1; sCnt[i] = 0; sGot[i] = 0; for j in 0..<128 { sFr[i][j] = nil } }
        lastProbe = 0; lastAck = 0
        newSession()
    }

    // MARK: socket

    /// Needs a local 192.168.2.x address (not .1): i.e. the phone is on the goggles' Wi-Fi.
    private func open() -> Bool {
        var local: UInt32 = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return false }
        var p = ifap
        while let node = p {
            let ifa = node.pointee
            p = ifa.ifa_next
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let n = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let ip = UInt32(bigEndian: n)
            if (ip >> 8) == 0xC0A802 && (ip & 255) != 1 { local = ip; break }
        }
        freeifaddrs(ifap)
        guard local != 0 else { return false }

        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return false }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var big: Int32 = 8 << 20
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 20_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = Self.localPort.bigEndian
        a.sin_addr.s_addr = local.bigEndian
        let r = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else { Darwin.close(s); GvLog.log("wifi: bind failed errno=\(errno)"); return false }
        remote = RtmpSession.makeAddr(Self.remoteIP, Int(Self.remotePort))
        fd = s
        GvLog.log("wifi: socket open, local \(RtmpClient.ipString(local)):\(Self.localPort) -> \(Self.remoteIP):\(Self.remotePort)")
        return true
    }

    private func closeSock() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }

    private func tx(_ b: [UInt8]) {
        guard fd >= 0 else { return }
        var r = remote
        _ = b.withUnsafeBytes { raw in
            withUnsafePointer(to: &r) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, raw.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private var rbuf = [UInt8](repeating: 0, count: 4096)

    private func recvOnce() {
        guard fd >= 0 else { return }
        var from = sockaddr_in()
        var fl = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n: Int = rbuf.withUnsafeMutableBytes { raw in
            withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, raw.baseAddress, 4096, 0, $0, &fl)
                }
            }
        }
        if n < 0 {
            if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                GvLog.log("wifi: recv error errno=\(errno)")
                resetState()
            }
            return
        }
        guard from.sin_addr.s_addr == remote.sin_addr.s_addr else { return }
        onPacket(n)
    }

    // MARK: packets

    private static func xor7(_ b: [UInt8]) -> UInt8 {
        var x: UInt8 = 0
        for i in 0..<7 { x ^= b[i] }
        return x
    }

    private func u16(_ o: Int) -> Int { Int(rbuf[o]) | Int(rbuf[o + 1]) << 8 }

    private func onPacket(_ n: Int) {
        lock.lock(); _pkts += 1; lock.unlock()
        guard n >= 8, (u16(0) & 0x7FFF) == n, Self.xor7(rbuf) == rbuf[7] else {
            lock.lock(); _bad += 1; lock.unlock(); return
        }
        if rbuf[6] == 2 {
            gs = u16(2)
            haveSess = true
            track((u16(4) >> 3) & 8191)
            onVideo(n)
        }
    }

    private func onVideo(_ n: Int) {
        guard n >= 20 else { return }
        let fid = Int(rbuf[16]), b17 = Int(rbuf[17])
        let cnt = b17 & 127, lo = b17 >> 7
        let b18 = Int(rbuf[18])
        var idx = (((Int(rbuf[19]) << 8) | b18) << 1) | lo
        guard cnt > 0 else { return }
        if idx >= cnt { idx = ((b18 & 31) << 1) | lo }
        guard idx >= 0, idx < cnt else { return }
        if !haveDel { lastDel = (fid - 1) & 255; haveDel = true }
        guard ordOf(fid) < 128 else { return }
        var slot = findSlot(fid)
        if slot >= 0 { if sCnt[slot] != cnt { return } } else { slot = newSlot(fid, cnt) }
        if sFr[slot][idx] == nil {
            sFr[slot][idx] = Data(rbuf[20..<n])
            sGot[slot] += 1
        }
        pump()
    }

    // MARK: loss tracking

    private func track(_ seq: Int) {
        if !haveSeq { hi = seq; haveSeq = true; st[seq] = 1; return }
        let d = (seq - hi) & 8191
        if d == 0 { st[seq] = 1; return }
        if d >= 4096 {                                   // older packet (retransmission / reorder)
            if ((hi - seq) & 8191) < 200 { st[seq] = 1 }
            return
        }
        markGap(d)
        st[seq] = 1
        hi = seq
    }

    private func markGap(_ d: Int) {
        let t = Self.now()
        var k = 1
        while k < d {
            if (d - k - 1) < 200 {
                let s = (hi + k) & 8191
                st[s] = 2; fmTick[s] = tick; fmTime[s] = t; tier[s] = 0
            }
            k += 1
        }
    }

    private func expire() {
        tick += 1
        let t = Self.now()
        for k in 0..<200 {
            let s = (hi - k) & 8191
            if st[s] == 2 && (t - fmTime[s]) > expireMs { st[s] = 3 }
        }
    }

    private func oldK() -> Int {
        var k = 199
        while k >= 0 { if st[(hi - k) & 8191] == 2 { return k }; k -= 1 }
        return -1
    }

    private func newK() -> Int {
        for k in 0..<200 where st[(hi - k) & 8191] == 2 { return k }
        return 0
    }

    // MARK: outgoing packets

    private func sendProbe() {
        lock.lock(); _probes += 1; lock.unlock()
        var p: [UInt8] = [0x30, 0x80, 0x3a, 0xdd, 0, 0, 0, 0x57, 0xd0, 0xe9, 0x64, 0, 0x64, 0, 0xc0, 0x05, 0x14, 0, 0, 0x0a,
                          0, 0x64, 0, 0x64, 0, 0xc0, 0x05, 0x14, 0, 0, 0x64, 0, 0x14, 0, 0x64, 0, 0xc0, 0x05, 0x14, 0, 0,
                          0x64, 0, 0x01, 0x01, 0x04, 0x0a, 0x02]
        p[2] = UInt8(session & 255); p[3] = UInt8((session >> 8) & 255)
        p[7] = Self.xor7(p)
        tx(p)
    }

    private func sendAck() {
        expire()
        let k = oldK()
        tx(k < 0 ? ack0() : ackMap(k))
    }

    private func ack0() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 34)
        p[0] = 34; p[1] = 0x80
        p[2] = UInt8(gs & 255); p[3] = UInt8((gs >> 8) & 255)
        p[6] = 4
        let h = (hi << 3) & 0xFFFF
        p[8] = UInt8(h & 255); p[10] = UInt8(h & 255)
        p[9] = UInt8(h >> 8); p[11] = UInt8(h >> 8)
        p[7] = Self.xor7(p)
        return p
    }

    private func ackMap(_ k: Int) -> [UInt8] {
        let v0 = min(98, max(32, k + 1))
        let v1 = min(98, max(64, v0 - newK()))
        let n = v1 > v0 ? v0 : v1
        let base = hi - v0
        var req = [UInt8](repeating: 0, count: n)
        var out = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let seq = (base + i + 1) & 8191
            let s = st[seq]
            if s == 1 { out[i] = 3 }
            else if s == 2 && (v0 - i - 1) >= 4 && (tick - fmTick[seq]) >= 1 {
                let t = tier[seq]
                if t < 2 {
                    if t == 1 { req[i] = (tick - t1Tick[seq]) < 2 ? 1 : 2 } else { req[i] = 1 }
                } else { req[i] = 2 }
            }
        }
        var count = 0
        for level in [UInt8(2), UInt8(1)] {
            for i in 0..<n where count < 24 && req[i] == level {
                out[i] = level; count += 1
                let seq = (base + i + 1) & 8191
                if level != 1 { tier[seq] = level }
                else if tier[seq] == 0 { tier[seq] = 1; t1Tick[seq] = tick }
            }
        }
        lock.lock(); _rtxReq += count; lock.unlock()

        var p = [UInt8](repeating: 0, count: ((n + 3) >> 2) + 34)
        let len = p.count | 0x8000
        p[0] = UInt8(len & 255); p[1] = UInt8((len >> 8) & 255)
        p[2] = UInt8(gs & 255); p[3] = UInt8((gs >> 8) & 255)
        p[6] = 4
        let b = (base << 3) & 0xFFFF, h = (hi << 3) & 0xFFFF
        p[8] = UInt8(b & 255); p[9] = UInt8(b >> 8)
        p[10] = UInt8(h & 255); p[11] = UInt8(h >> 8)
        p[12] = UInt8(n); p[14] = 1
        for i in 0..<n { p[16 + (i >> 2)] |= (out[i] & 3) << UInt8((i & 3) << 1) }
        p[7] = Self.xor7(p)
        return p
    }

    // MARK: frame slots (8 frames in flight)

    private func ordOf(_ f: Int) -> Int { (f - lastDel - 1) & 255 }

    private func findSlot(_ f: Int) -> Int { sId.firstIndex(of: f) ?? -1 }

    private func oldestSlot() -> Int {
        var best = 256, bi = -1
        for i in 0..<8 where sId[i] >= 0 { let o = ordOf(sId[i]); if o < best { best = o; bi = i } }
        return bi
    }

    private func newSlot(_ f: Int, _ cnt: Int) -> Int {
        var s = sId.firstIndex(where: { $0 < 0 }) ?? -1
        if s < 0 { s = oldestSlot(); dropSlot(s) }
        sId[s] = f; sCnt[s] = cnt; sGot[s] = 0; sTime[s] = Self.now()
        for j in 0..<128 { sFr[s][j] = nil }
        return s
    }

    private func dropSlot(_ s: Int) {
        lastDel = sId[s]; sId[s] = -1
        lock.lock(); _dropped += 1; lock.unlock()
    }

    private func anyComplete() -> Bool {
        for i in 0..<8 where sId[i] >= 0 && sGot[i] == sCnt[i] { return true }
        return false
    }

    private func pump() {
        while true {
            let t = Self.now()
            let s = oldestSlot()
            if s < 0 { break }
            if sGot[s] != sCnt[s] {
                let w = t - sTime[s]
                if w <= 300 && (w <= frameWaitMs || !anyComplete()) { break }
                dropSlot(s)
            } else { deliver(s) }
        }
    }

    private func deliver(_ s: Int) {
        var frame = Data()
        for j in 0..<sCnt[s] { if let d = sFr[s][j] { frame.append(d) } }
        lastDel = sId[s]; sId[s] = -1
        lock.lock(); _frames += 1; _bytes += frame.count; lock.unlock()
        onFrame?(frame)
        let t = Self.now()
        lastVideo = t
        if !receiving {
            lock.lock(); _receiving = true; lock.unlock()
            lastStatus = t
            post(true)
        }
    }
}
