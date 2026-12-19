import Darwin
import Foundation

/// Port of mod.goggleview.RtmpCli ("RTMP Scanner").
///
/// While the switch is on it scans the local subnet for a host that accepts TCP
/// on the chosen port (default 4321), locks onto it and publishes the goggles'
/// H.264 feed to rtmp://<host>:<port>/view over RTMP. Extra `onGvCam` / `onGvGps`
/// data messages carry the camera text and the drone position, like the APK.
final class RtmpClient {
    static let shared = RtmpClient()

    // MARK: state (guarded by `lock`)
    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private var _on = false
    private var _status = "Off"
    private var _stone: String?
    private var _scanning = false
    private var _scanDone = 0
    private var _scanTotal = 0
    private var _found = [String]()
    private var _net = ""
    private var _kbps = 0
    private var _bytes = 0
    private var _frames = 0
    private var _lastVideoAt: TimeInterval = 0
    private var srcSps: [UInt8]?, srcPps: [UInt8]?
    private var outSps: [UInt8]?, outPps: [UInt8]?
    private var spsGen = 0
    private var cur: RtmpSession?
    private var loopRunning = false
    private var lockFails = 0
    private var transcoder: Transcoder?

    // RtmpAuto: drop the bitrate when the send queue overflows, creep back up later
    private var autoActive = false, autoCap = 0, autoExpected = 0
    private var autoChanged: TimeInterval = 0

    /// Text blocks pushed to the viewer as onGvCam / onGvGps (set by the ViewModel).
    var camProvider: () -> String = { "" }
    var gpsProvider: () -> String = { "" }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    var port: Int {
        get {
            let p = defaults.object(forKey: "rport") as? Int ?? 4321
            return (1000...9999).contains(p) ? p : 4321
        }
        set { if (1000...9999).contains(newValue) { defaults.set(newValue, forKey: "rport") } }
    }

    // MARK: lifecycle

    /// Restores the saved switch / locked IP / bitrate (RtmpCli.init).
    func restore() {
        _kbps = defaults.integer(forKey: "rtmpcli_kbps")
        _stone = defaults.string(forKey: "rtmpcli_ip")
        if _kbps > 0 { transcoder = makeTranscoder(_kbps) }
        if defaults.bool(forKey: "rtmpcli_on") { setOn(true) }
    }

    func toggle() { setOn(!sync { _on }) }

    private func setOn(_ v: Bool) {
        sync { _on = v }
        defaults.set(v, forKey: "rtmpcli_on")
        log("RTMP Scanner \(v ? "ON" : "OFF")")
        if v {
            sync { _status = "Waiting for video feed" }
            startLoop()
        } else {
            let s = sync { () -> RtmpSession? in let c = cur; cur = nil; return c }
            s?.close("disabled")
            setStone(nil)
            sync { _found = []; _scanDone = 0; _scanTotal = 0; _scanning = false; _status = "Off" }
        }
    }

    func rescan() {
        let s = sync { () -> RtmpSession? in let c = cur; cur = nil; return c }
        s?.close("rescan")
        setStone(nil)
        sync { _found = []; _scanDone = 0; _scanTotal = 0; lockFails = 0; if _on { _status = "Scanning network" } }
    }

    func setBitrate(_ k: Int) { applyKbps(k, persist: true) }

    private func applyKbps(_ k: Int, persist: Bool) {
        let changed: Bool = sync {
            if k == _kbps { return false }
            _kbps = k
            return true
        }
        guard changed else { return }
        if persist { defaults.set(k, forKey: "rtmpcli_kbps"); autoActive = false }
        log("bitrate set to \(k != 0 ? "\(k) kbps" : "original")")
        sync {
            transcoder?.stop()
            transcoder = k > 0 ? makeTranscoder(k) : nil
            if k > 0 {
                outSps = nil; outPps = nil; spsGen += 1
                if let s = srcSps, let p = srcPps { transcoder?.setParams(sps: s, pps: p) }
            } else if let s = srcSps, let p = srcPps {
                outSps = s; outPps = p; spsGen += 1
            }
            cur?.needKey = true
        }
    }

    private func makeTranscoder(_ k: Int) -> Transcoder {
        let t = Transcoder(kbps: k)
        t.onOutput = { [weak self] avcc, key, sps, pps in
            guard let self = self else { return }
            self.sync {
                if self.outSps != sps || self.outPps != pps { self.outSps = sps; self.outPps = pps; self.spsGen += 1 }
            }
            self.offer(avcc, key: key)
        }
        return t
    }

    // MARK: info string for the panel (RtmpCli.Bridge.info)

    func info() -> String {
        let ip = Self.localIPv4()
        return sync {
            let on = _on
            return [on ? "1" : "0", on ? _status : "Off", _stone ?? "", _scanning ? "1" : "0",
                    "\(_scanDone)", "\(_scanTotal)", _found.joined(separator: ","), "\(_kbps)",
                    _net, "\(_bytes)", "\(_frames)", ip].joined(separator: "|")
        }
    }

    // MARK: video input (called from the H.264 pipeline queue)

    var feedLive: Bool { sync { Date().timeIntervalSince1970 - _lastVideoAt < 3.0 } }
    fileprivate var lastVideoAtMs: Int64 { sync { Int64(_lastVideoAt * 1000) } }

    func feed(type: Int, nal: [UInt8]) {
        switch type {
        case 7:
            sync {
                srcSps = nal
                if _kbps == 0, outSps != nal { outSps = nal; spsGen += 1 }
                if _kbps > 0, let p = srcPps { transcoder?.setParams(sps: nal, pps: p) }
            }
        case 8:
            sync {
                srcPps = nal
                if _kbps == 0, outPps != nal { outPps = nal; spsGen += 1 }
                if _kbps > 0, let s = srcSps { transcoder?.setParams(sps: s, pps: nal) }
            }
        case 1, 5:
            let (on, k, tc) = sync { () -> (Bool, Int, Transcoder?) in
                _lastVideoAt = Date().timeIntervalSince1970
                return (_on, _kbps, transcoder)
            }
            guard on else { return }
            if k == 0 {
                var avcc = [UInt8](repeating: 0, count: 4 + nal.count)
                let n = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: n) { avcc.replaceSubrange(0..<4, with: $0) }
                avcc.replaceSubrange(4..., with: nal)
                offer(avcc, key: type == 5)
            } else {
                tc?.input(nal: nal, key: type == 5)
            }
        default: break
        }
    }

    private func offer(_ avcc: [UInt8], key: Bool) {
        guard let s = sync({ cur }), !s.dead else { return }
        autoTick()
        s.offer(avcc, key: key, ts: Self.nowMs())
    }

    fileprivate func header() -> ([UInt8]?, [UInt8]?, Int) { sync { (outSps, outPps, spsGen) } }
    fileprivate func addStats(bytes: Int) { sync { _bytes += bytes; _frames += 1 } }

    // MARK: RtmpAuto

    fileprivate func autoDown() {
        let now = ProcessInfo.processInfo.systemUptime
        var target: Int?
        sync {
            guard now - autoChanged >= 3 else { return }
            if _kbps > 0 {
                if !autoActive { autoCap = _kbps }
                var t = _kbps * 3 / 4
                if t < 950 { t = 950 }
                if t == _kbps { return }
                target = t
            } else { autoCap = 7000; target = 5000 }
            autoActive = true; autoChanged = now
        }
        if let t = target { autoExpected = t; applyKbps(t, persist: false) }
    }

    private func autoTick() {
        var target: Int?
        sync {
            guard autoActive else { return }
            if _kbps != autoExpected { autoActive = false; return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - autoChanged >= 45 else { return }
            if _kbps < autoCap {
                target = min(_kbps + _kbps / 10 + 1, autoCap)
                autoChanged = now
            } else { autoActive = false }
        }
        if let t = target { autoExpected = t; applyKbps(t, persist: false) }
    }

    // MARK: connect loop (RtmpCli.connectNow)

    private func startLoop() {
        let start = sync { () -> Bool in if loopRunning { return false }; loopRunning = true; return true }
        guard start else { return }
        Thread.detachNewThread { [self] in
            while sync({ _on }) {
                if let s = sync({ cur }) {
                    if s.dead {
                        sync { cur = nil; if _on, let st = _stone { _status = "Locked \(st), reconnecting" } }
                    } else { usleep(300_000); continue }
                }
                connectNow()
                for _ in 0..<20 where sync({ _on }) { usleep(100_000) }
            }
            sync { loopRunning = false }
        }
    }

    private func connectNow() {
        if let stone = sync({ _stone }) {
            if feedLive {
                if publishTo(stone) { sync { lockFails = 0 } }
                else {
                    let fails = sync { () -> Int in lockFails += 1; return lockFails }
                    if fails >= 5 { log("locked IP unreachable, rescanning"); setStone(nil); sync { lockFails = 0 } }
                }
            } else {
                sync { if _on { _status = "Locked \(stone), waiting for video feed" } }
            }
            return
        }
        sync { _status = "Scanning network" }
        let hosts = scan()
        if hosts.isEmpty {
            log("scan: no RTMP server found on port \(port)")
            sync { if _on { _status = "No server found, retrying" } }
            return
        }
        for h in hosts {
            guard sync({ _on && _stone == nil }) else { break }
            if !feedLive {
                let s = RtmpSession(host: h, port: port, owner: self)
                do {
                    try s.probe()
                    setStone(h)
                    sync { _status = "Locked \(h), waiting for video feed" }
                    s.close("probe done")
                } catch {
                    log("probe \(h) failed: \(error)")
                    s.close("probe done")
                }
            } else if publishTo(h) { break }
        }
        sync { if _on && _stone == nil { _status = "No RTMP server answered, retrying" } }
    }

    private func publishTo(_ host: String) -> Bool {
        sync { _status = "Connecting to \(host)" }
        let s = RtmpSession(host: host, port: port, owner: self)
        do { try s.open() } catch {
            log("connect \(host) failed: \(error)")
            s.close("failed")
            sync { if _on { _status = "Locked \(host), server not reachable" } }
            return false
        }
        guard sync({ _on }) else { s.close("disabled"); return true }
        if sync({ _stone }) != host { setStone(host) }
        sync { cur = s; _status = "Publishing to \(host)"; transcoder?.requestSync() }
        log("publishing to rtmp://\(host):\(port)/view")
        s.startSender()
        return true
    }

    private func setStone(_ ip: String?) {
        sync { _stone = ip }
        if let ip = ip { defaults.set(ip, forKey: "rtmpcli_ip") } else { defaults.removeObject(forKey: "rtmpcli_ip") }
        log(ip != nil ? "locked IP set: \(ip!)" : "locked IP cleared")
    }

    // MARK: subnet scan (RtmpCli.scan + RtmpCli$2)

    private func scan() -> [String] {
        sync { _found = []; _scanDone = 0 }
        var cands = [String](), net = ""
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            var ptr = ifap
            while let node = ptr {
                let ifa = node.pointee
                ptr = ifa.ifa_next
                guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), let nm = ifa.ifa_netmask else { continue }
                let flags = Int32(ifa.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
                let name = String(cString: ifa.ifa_name)
                guard name.hasPrefix("en") || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }
                let ipN = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let mkN = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let ip = UInt32(bigEndian: ipN), mask = UInt32(bigEndian: mkN)
                if (ip >> 16) == 0xA9FE { continue }                       // link-local
                var prefix = mask.nonzeroBitCount
                prefix = min(30, max(24, prefix))
                let pm: UInt32 = 0xFFFF_FFFF << UInt32(32 - prefix)
                let base = ip & pm
                let size = UInt32(1) << UInt32(32 - prefix)
                if net.isEmpty { net = "\(Self.ipString(base))/\(prefix)" }
                var i: UInt32 = 1
                while i < size - 1 { let h = base + i; if h != ip { cands.append(Self.ipString(h)) }; i += 1 }
            }
            freeifaddrs(ifap)
        }
        guard !cands.isEmpty else { log("scan: no local network address"); return [] }
        sync { _net = net; _scanTotal = cands.count; _scanning = true }
        log("scan: probing \(cands.count) addresses on port \(port)")

        let p = port, idxLock = NSLock(), group = DispatchGroup()
        var next = 0
        for _ in 0..<min(48, cands.count) {
            group.enter()
            Thread.detachNewThread { [self] in
                while true {
                    idxLock.lock(); let i = next; next += 1; idxLock.unlock()
                    if i >= cands.count || !sync({ _on }) { break }
                    let ok = RtmpSession.portOpen(cands[i], p, timeoutMs: 350)
                    sync { if ok { _found.append(cands[i]) }; _scanDone += 1 }
                }
                group.leave()
            }
        }
        group.wait()
        let result = sync { () -> [String] in _scanning = false; return _found }
        log("scan: \(result.count) host(s) with port \(p) open")
        return result
    }

    static func ipString(_ v: UInt32) -> String { "\(v >> 24 & 255).\(v >> 16 & 255).\(v >> 8 & 255).\(v & 255)" }

    static func localIPv4() -> String {
        var out = ""
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return "" }
        var ptr = ifap
        while let node = ptr {
            let ifa = node.pointee
            ptr = ifa.ifa_next
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            let n = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            out = ipString(UInt32(bigEndian: n))
            if name.hasPrefix("en") { break }
        }
        freeifaddrs(ifap)
        return out
    }

    func log(_ s: String) { GvLog.log("rtmp: " + s) }
    fileprivate func camText() -> String { camProvider() }
    fileprivate func gpsText() -> String { gpsProvider() }
}

// MARK: - one RTMP connection (RtmpCli$Session)

enum RtmpError: Error { case msg(String) }

final class RtmpSession {
    let host: String, port: Int
    private unowned let owner: RtmpClient
    private var fd: Int32 = -1
    private let flagLock = NSLock()
    private var _dead = false
    private var connectOk = false, createdOk = false, publishOk = false, publishErr = false
    private var streamId = 0
    private var outChunk = 128, inChunk = 128
    private let wlock = NSLock()
    private let qCond = NSCondition()
    private var queue = [(avcc: [UInt8], key: Bool, ts: Int64)]()
    var needKey = true
    private var t0: Int64 = -1
    private var hdrGen = -1
    private var camAt: TimeInterval = 0, gpsAt: TimeInterval = 0
    private var gpsLast = ""
    private var frames = 0, sent = 0

    init(host: String, port: Int, owner: RtmpClient) { self.host = host; self.port = port; self.owner = owner }

    var dead: Bool { flagLock.lock(); defer { flagLock.unlock() }; return _dead }

    // MARK: sockets

    static func makeAddr(_ host: String, _ port: Int) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        inet_pton(AF_INET, host, &a.sin_addr)
        return a
    }

    /// Non-blocking connect with a timeout. Returns a connected, blocking fd or -1.
    static func dial(_ host: String, _ port: Int, timeoutMs: Int32) -> Int32 {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(s, F_GETFL)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        var addr = makeAddr(host, port)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 {
            guard errno == EINPROGRESS else { Darwin.close(s); return -1 }
            var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, timeoutMs) > 0 else { Darwin.close(s); return -1 }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else { Darwin.close(s); return -1 }
        }
        _ = fcntl(s, F_SETFL, flags)
        return s
    }

    static func portOpen(_ host: String, _ port: Int, timeoutMs: Int32) -> Bool {
        let s = dial(host, port, timeoutMs: timeoutMs)
        if s >= 0 { Darwin.close(s); return true }
        return false
    }

    private func setRecvTimeout(_ ms: Int) {
        var tv = timeval(tv_sec: ms / 1000, tv_usec: Int32((ms % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readFully(_ n: Int) throws -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { throw RtmpError.msg("closed") }
            got += r
        }
        return buf
    }

    private func writeAll(_ data: [UInt8]) throws {
        wlock.lock(); defer { wlock.unlock() }
        var off = 0
        while off < data.count {
            let r = data.withUnsafeBytes { send(fd, $0.baseAddress! + off, data.count - off, 0) }
            if r <= 0 { throw RtmpError.msg("closed") }
            off += r
        }
    }

    func connectSock() throws {
        fd = Self.dial(host, port, timeoutMs: 2500)
        guard fd >= 0 else { throw RtmpError.msg("connect failed") }
        try handshake()
    }

    func probe() throws { try connectSock() }

    private func handshake() throws {
        var c = [UInt8](repeating: 0, count: 1537)
        for i in 9..<c.count { c[i] = UInt8.random(in: 0...255) }
        c[0] = 3
        try writeAll(c)
        setRecvTimeout(3000)
        let s0 = try readFully(1)[0]
        guard s0 == 3 else { throw RtmpError.msg("not RTMP (S0=\(s0))") }
        let s1 = try readFully(1536)
        try writeAll(s1)
        _ = try readFully(1536)
        setRecvTimeout(0)
    }

    // MARK: publish sequence (Session.open)

    func open() throws {
        try connectSock()
        Thread.detachNewThread { [self] in readLoop() }
        var cs = [UInt8](repeating: 0, count: 4); put32(&cs, 0, 4096)
        try sendMsg(csid: 2, type: 1, sid: 0, ts: 0, data: cs)
        outChunk = 4096
        let con = Amf().str("connect").num(1).objStart()
            .prop("app", "view").prop("type", "nonprivate")
            .prop("flashVer", "FMLE/3.0 (compatible; GoggleView)")
            .prop("tcUrl", "rtmp://\(host):\(port)/view").objEnd()
        try sendMsg(csid: 3, type: 20, sid: 0, ts: 0, data: con.b)
        waitFor({ self.connectOk }, 4000)
        guard connectOk else { throw RtmpError.msg("connect rejected or no reply") }
        var ws = [UInt8](repeating: 0, count: 4); put32(&ws, 0, 2_500_000)
        try sendMsg(csid: 2, type: 5, sid: 0, ts: 0, data: ws)
        try sendMsg(csid: 3, type: 20, sid: 0, ts: 0, data: Amf().str("releaseStream").num(2).nul().str("").b)
        try sendMsg(csid: 3, type: 20, sid: 0, ts: 0, data: Amf().str("FCPublish").num(3).nul().str("").b)
        try sendMsg(csid: 3, type: 20, sid: 0, ts: 0, data: Amf().str("createStream").num(4).nul().b)
        waitFor({ self.createdOk }, 4000)
        guard createdOk else { throw RtmpError.msg("createStream failed") }
        try sendMsg(csid: 4, type: 20, sid: streamId, ts: 0, data: Amf().str("publish").num(5).nul().str("").str("live").b)
        waitFor({ self.publishOk || self.publishErr }, 4000)
        if publishErr { throw RtmpError.msg("publish rejected") }
        if !publishOk { owner.log("no explicit publish status; continuing") }
        let meta = Amf().str("@setDataFrame").str("onMetaData").ecmaStart(2).prop("videocodecid", 7.0).prop("stereo", false).ecmaEnd()
        try sendMsg(csid: 5, type: 18, sid: streamId, ts: 0, data: meta.b)
    }

    private func waitFor(_ cond: () -> Bool, _ ms: Int) {
        let end = Date().addingTimeInterval(Double(ms) / 1000)
        while Date() < end && !dead {
            flagLock.lock(); let ok = cond(); flagLock.unlock()
            if ok { return }
            usleep(20_000)
        }
    }

    private func put32(_ b: inout [UInt8], _ o: Int, _ v: Int) {
        b[o] = UInt8((v >> 24) & 255); b[o + 1] = UInt8((v >> 16) & 255)
        b[o + 2] = UInt8((v >> 8) & 255); b[o + 3] = UInt8(v & 255)
    }

    // MARK: chunk writer (Session.sendMsg)

    func sendMsg(csid: Int, type: Int, sid: Int, ts: Int64, data: [UInt8]) throws {
        if dead { throw RtmpError.msg("closed") }
        let ext = ts >= 0xFFFFFF
        let t = ext ? 0xFFFFFF : Int(ts)
        var out = [UInt8]()
        out.reserveCapacity(data.count + 32 + data.count / max(outChunk, 1) * 5)
        out.append(UInt8(csid))
        out += [UInt8((t >> 16) & 255), UInt8((t >> 8) & 255), UInt8(t & 255)]
        out += [UInt8((data.count >> 16) & 255), UInt8((data.count >> 8) & 255), UInt8(data.count & 255)]
        out.append(UInt8(type))
        out += [UInt8(sid & 255), UInt8((sid >> 8) & 255), UInt8((sid >> 16) & 255), UInt8((sid >> 24) & 255)]
        var extBytes = [UInt8]()
        if ext {
            let e = Int(ts)
            extBytes = [UInt8((e >> 24) & 255), UInt8((e >> 16) & 255), UInt8((e >> 8) & 255), UInt8(e & 255)]
            out += extBytes
        }
        var off = 0
        while off < data.count {
            let n = min(outChunk, data.count - off)
            out += data[off..<(off + n)]
            off += n
            if off < data.count { out.append(UInt8(csid | 0xC0)); out += extBytes }
        }
        try writeAll(out)
    }

    // MARK: reader (server replies)

    private struct ChunkStream { var len = 0, type = 0, sid = 0, ext = false; var buf = [UInt8]() }

    private func readLoop() {
        var streams = [Int: ChunkStream]()
        do {
            while !dead {
                let b0 = Int(try readFully(1)[0])
                let fmt = b0 >> 6
                var csid = b0 & 63
                if csid == 0 { csid = Int(try readFully(1)[0]) + 64 }
                else if csid == 1 { let x = try readFully(2); csid = Int(x[1]) * 256 + Int(x[0]) + 64 }
                var cs = streams[csid] ?? ChunkStream()
                if fmt <= 2 {
                    let h = try readFully(fmt == 0 ? 11 : (fmt == 1 ? 7 : 3))
                    cs.ext = (Int(h[0]) << 16 | Int(h[1]) << 8 | Int(h[2])) == 0xFFFFFF
                    if fmt <= 1 { cs.len = Int(h[3]) << 16 | Int(h[4]) << 8 | Int(h[5]); cs.type = Int(h[6]) }
                    if fmt == 0 { cs.sid = Int(h[7]) | Int(h[8]) << 8 | Int(h[9]) << 16 | Int(h[10]) << 24 }
                }
                if cs.ext { _ = try readFully(4) }
                let want = min(inChunk, max(0, cs.len - cs.buf.count))
                if want > 0 { cs.buf += try readFully(want) }
                if cs.buf.count >= cs.len {
                    let msg = cs.buf; cs.buf = []
                    streams[csid] = cs
                    handle(type: cs.type, msg)
                } else { streams[csid] = cs }
            }
        } catch {
            if !dead { owner.log("read ended: \(error)") }
            close("read ended")
        }
    }

    private func be32(_ d: [UInt8], _ o: Int) -> Int {
        Int(d[o]) << 24 | Int(d[o + 1]) << 16 | Int(d[o + 2]) << 8 | Int(d[o + 3])
    }

    private func handle(type: Int, _ d: [UInt8]) {
        switch type {
        case 1 where d.count >= 4:
            inChunk = be32(d, 0) & 0x7FFFFFFF
            if inChunk < 1 { inChunk = 128 }
        case 4 where d.count >= 6:
            if (Int(d[0]) << 8 | Int(d[1])) == 6 {                  // ping request -> pong
                var pong: [UInt8] = [0, 7, 0, 0, 0, 0]
                pong.replaceSubrange(2..<6, with: d[2..<6])
                try? sendMsg(csid: 2, type: 4, sid: 0, ts: 0, data: pong)
            }
        case 20:
            let text = String(decoding: d, as: UTF8.self)
            let latin = String(data: Data(d), encoding: .isoLatin1) ?? text
            if latin.contains("_error") { owner.log("server error reply") }
            flagLock.lock(); defer { flagLock.unlock() }
            if d.count >= 19, d[0] == 2, latin.contains("_result"), d[10] == 0 {
                let txn = Int(Double(bitPattern: UInt64(be32(d, 11)) << 32 | UInt64(be32(d, 15))))
                if txn == 1 { connectOk = true }
                else if txn == 4 {
                    var i = 19
                    while i < d.count && d[i] != 0 { i += 1 }
                    if i + 9 <= d.count {
                        streamId = Int(Double(bitPattern: UInt64(be32(d, i + 1)) << 32 | UInt64(be32(d, i + 5))))
                        createdOk = true
                    }
                }
            }
            if latin.contains("NetStream.Publish.Start") { publishOk = true }
            else if latin.contains("NetStream.Publish.BadName") || latin.contains("NetStream.Publish.Denied")
                        || latin.contains("NetStream.Publish.Rejected") { publishErr = true }
        default: break
        }
    }

    // MARK: sender (Session.runSender)

    func offer(_ avcc: [UInt8], key: Bool, ts: Int64) {
        guard !dead else { return }
        qCond.lock()
        if queue.count >= 60 {
            queue.removeAll(); needKey = true
            owner.log("send queue full - dropping to next keyframe")
            qCond.unlock()
            owner.autoDown()
            return
        }
        queue.append((avcc, key, ts))
        qCond.signal()
        qCond.unlock()
    }

    func startSender() { Thread.detachNewThread { [self] in runSender() } }

    private func runSender() {
        var lastStat = Date()
        do {
            while !dead {
                var item: (avcc: [UInt8], key: Bool, ts: Int64)?
                qCond.lock()
                if queue.isEmpty { _ = qCond.wait(until: Date().addingTimeInterval(0.25)) }
                if !queue.isEmpty { item = queue.removeFirst() }
                qCond.unlock()
                try sendCam(); try sendGps()
                if Self.nowMs() - owner.lastVideoAtMs > 10_000 { close("video feed stopped"); return }
                guard let it = item else { continue }
                if needKey { if it.key { needKey = false } else { continue } }
                if t0 < 0 { t0 = it.ts }
                let ts = max(0, it.ts - t0)
                let (sps, pps, gen) = owner.header()
                if hdrGen != gen, let s = sps, let p = pps, s.count >= 4 {
                    var h: [UInt8] = [0x17, 0, 0, 0, 0, 1, s[1], s[2], s[3], 0xFF, 0xE1,
                                      UInt8(s.count >> 8), UInt8(s.count & 255)]
                    h += s
                    h += [1, UInt8(p.count >> 8), UInt8(p.count & 255)]
                    h += p
                    try sendMsg(csid: 6, type: 9, sid: streamId, ts: ts, data: h)
                    hdrGen = gen
                    owner.log("sent AVC sequence header (SPS \(s.count) B, PPS \(p.count) B)")
                }
                guard hdrGen == gen, sps != nil else { continue }
                var tag: [UInt8] = [it.key ? 0x17 : 0x27, 1, 0, 0, 0]
                tag += it.avcc
                try sendMsg(csid: 6, type: 9, sid: streamId, ts: ts, data: tag)
                sent += tag.count; frames += 1
                owner.addStats(bytes: tag.count)
                if Date().timeIntervalSince(lastStat) > 10 {
                    lastStat = Date()
                    owner.log("client stats: \(frames) frames, \(sent / 1024) KiB sent to \(host)")
                }
            }
        } catch {
            owner.log("send ended: \(error)")
            close("send error")
        }
        close("sender done")
    }

    private func sendCam() throws {
        guard Date().timeIntervalSince1970 - camAt >= 1 else { return }
        camAt = Date().timeIntervalSince1970
        let t = owner.camText()
        if !t.isEmpty { try sendMsg(csid: 5, type: 18, sid: streamId, ts: 0, data: Amf().str("onGvCam").str(t).b) }
    }

    private func sendGps() throws {
        guard Date().timeIntervalSince1970 - gpsAt >= 0.25 else { return }
        gpsAt = Date().timeIntervalSince1970
        let t = owner.gpsText()
        if !t.isEmpty && t != gpsLast {
            gpsLast = t
            try sendMsg(csid: 5, type: 18, sid: streamId, ts: 0, data: Amf().str("onGvGps").str(t).b)
        }
    }

    func close(_ why: String) {
        flagLock.lock()
        if _dead { flagLock.unlock(); return }
        _dead = true
        flagLock.unlock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        qCond.lock(); queue.removeAll(); qCond.broadcast(); qCond.unlock()
        owner.log("client closed (\(why)) host=\(host) frames=\(frames)")
    }

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}

// MARK: - AMF0 writer (RtmpCli$Amf)

final class Amf {
    var b = [UInt8]()
    private func u16(_ v: Int) { b.append(UInt8((v >> 8) & 255)); b.append(UInt8(v & 255)) }
    private func key(_ k: String) { let u = Array(k.utf8); u16(u.count); b += u }
    @discardableResult func str(_ s: String) -> Amf { let u = Array(s.utf8); b.append(2); u16(u.count); b += u; return self }
    @discardableResult func num(_ v: Double) -> Amf {
        b.append(0)
        let bits = v.bitPattern
        for i in stride(from: 56, through: 0, by: -8) { b.append(UInt8((bits >> UInt64(i)) & 255)) }
        return self
    }
    @discardableResult func nul() -> Amf { b.append(5); return self }
    @discardableResult func objStart() -> Amf { b.append(3); return self }
    @discardableResult func objEnd() -> Amf { b += [0, 0, 9]; return self }
    @discardableResult func ecmaStart(_ n: Int) -> Amf {
        b.append(8); b += [UInt8((n >> 24) & 255), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]; return self
    }
    @discardableResult func ecmaEnd() -> Amf { b += [0, 0, 9]; return self }
    @discardableResult func prop(_ k: String, _ v: String) -> Amf { key(k); return str(v) }
    @discardableResult func prop(_ k: String, _ v: Double) -> Amf { key(k); return num(v) }
    @discardableResult func prop(_ k: String, _ v: Bool) -> Amf { key(k); b.append(1); b.append(v ? 1 : 0); return self }
}
