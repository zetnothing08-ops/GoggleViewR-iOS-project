import CoreMedia
import CryptoKit
import Foundation
import Network
import QuartzCore
import VideoToolbox

/// Port of io.basco.djiaoa.WebRtcBroadcaster + WebRtcGlue (the "WebRTC" mode).
///
/// Same protocol as the APK: an HTTP server on :8080 serves webrtc-viewer.html and a
/// WebSocket at /ws. For every browser that connects, the phone is the offerer
/// (send-only video track); messages are JSON: offer / answer / ice / full.
/// The goggles' H.264 is decoded with VideoToolbox and handed to libwebrtc, which
/// re-encodes it (hardware H.264) for each viewer.
#if canImport(WebRTC)
import WebRTC

final class WebRtcBroadcaster: NSObject {
    static let shared = WebRtcBroadcaster()
    static let httpPort: UInt16 = 8080
    private static let maxViewers = 4

    private let q = DispatchQueue(label: "gvr.webrtc")
    private let lock = NSLock()
    private var _state = "off"
    private var _bytes = 0, _frames = 0, _peerCount = 0
    private var _kbps = UserDefaults.standard.integer(forKey: "wrtc_kbps")
    private var running = false

    // touched only on `q`
    private var listener: NWListener?
    private var conns = [WsConn]()
    private var peers = [WrtPeer]()

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    fileprivate var track: RTCVideoTrack?
    private let decoder = H264Decoder()

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    // MARK: values read by the panel (G.wstate / wstat / wbr)

    var wstate: String { sync { _state } }
    var wstat: String { sync { "\(_bytes)|\(_frames)|\(_peerCount)" } }
    var wbr: Int { sync { _kbps } }

    func setBitrate(_ k: Int) {
        sync { _kbps = max(0, k) }
        UserDefaults.standard.set(max(0, k), forKey: "wrtc_kbps")
        log("bitrate set to \(k > 0 ? "\(k) kbps" : "default")")
        q.async { self.peers.forEach { $0.applyBitrate() } }
    }

    fileprivate var maxBitrateBps: Int {
        let k = sync { _kbps }
        return (k > 0 ? k : 2800) * 1000
    }

    // MARK: on / off

    func toggle() {
        switch wstate {
        case "off": start()
        case "busy": break
        default: stop()
        }
    }

    private func start() {
        sync { _state = "busy"; _bytes = 0; _frames = 0 }
        q.async {
            let src = Self.factory.videoSource()
            self.source = src
            self.capturer = RTCVideoCapturer(delegate: src)
            self.track = Self.factory.videoTrack(with: src, trackId: "gv-video")
            self.decoder.onFrame = { [weak self] pb in self?.emit(pb) }
            do {
                let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: Self.httpPort)!)
                l.stateUpdateHandler = { [weak self] st in
                    guard let self = self else { return }
                    switch st {
                    case .ready:
                        let ip = RtmpClient.localIPv4()
                        self.sync { self._state = "on:\(ip.isEmpty ? "127.0.0.1" : ip):\(Self.httpPort)"; self.running = true }
                        self.log("WebRTC: http://\(ip):\(Self.httpPort)")
                    case .failed(let e):
                        self.log("WebRTC failed: \(e)")
                        self.teardown()
                    default: break
                    }
                }
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                self.listener = l
                l.start(queue: self.q)
            } catch {
                self.log("WebRTC failed: \(error)")
                self.teardown()
            }
        }
    }

    func stop() {
        q.async { self.teardown(); self.log("WebRTC stopped") }
    }

    private func teardown() {
        listener?.cancel(); listener = nil
        conns.forEach { $0.c.cancel() }; conns.removeAll()
        peers.forEach { $0.close() }; peers.removeAll()
        decoder.reset()
        track = nil; source = nil; capturer = nil
        sync { _state = "off"; _peerCount = 0; running = false }
    }

    // MARK: video input (H264Pipeline queue)

    func feed(type: Int, nal: [UInt8]) {
        switch type {
        case 7: decoder.setSps(nal)
        case 8: decoder.setPps(nal)
        case 1, 5:
            let (on, n) = sync { (running, _peerCount) }
            guard on, n > 0 else { return }
            sync { _bytes += nal.count * n }
            decoder.decode(nal)
        default: break
        }
    }

    private func emit(_ pb: CVPixelBuffer) {
        guard let src = source, let cap = capturer else { return }
        let buf = RTCCVPixelBuffer(pixelBuffer: pb)
        let ts = Int64(CACurrentMediaTime() * 1_000_000_000)
        src.capturer(cap, didCapture: RTCVideoFrame(buffer: buf, rotation: ._0, timeStampNs: ts))
        sync { _frames += 1 }
    }

    // MARK: HTTP + WebSocket server

    final class WsConn {
        let c: NWConnection
        var buf = [UInt8]()
        var upgraded = false
        var peer: WrtPeer?
        init(_ c: NWConnection) { self.c = c }
    }

    private func accept(_ c: NWConnection) {
        let w = WsConn(c)
        conns.append(w)
        c.stateUpdateHandler = { [weak self, weak w] st in
            if case .failed = st, let w = w { self?.drop(w) }
            if case .cancelled = st, let w = w { self?.drop(w) }
        }
        c.start(queue: q)
        receive(w)
    }

    private func receive(_ w: WsConn) {
        w.c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self = self else { return }
            if let d = data, !d.isEmpty { w.buf += [UInt8](d); self.process(w) }
            if done || err != nil { self.drop(w); return }
            self.receive(w)
        }
    }

    fileprivate func drop(_ w: WsConn) {
        conns.removeAll { $0 === w }
        if let p = w.peer { peers.removeAll { $0 === p }; p.close(); w.peer = nil; syncPeers() }
        w.c.cancel()
    }

    private func syncPeers() { let n = peers.count; sync { _peerCount = n } }

    private func process(_ w: WsConn) {
        if !w.upgraded {
            guard let end = Self.headerEnd(w.buf) else { return }
            let head = String(decoding: w.buf[..<end], as: UTF8.self)
            w.buf.removeFirst(end + 4)
            handleHttp(w, head)
        }
        if w.upgraded { parseFrames(w) }
    }

    /// Index of the "\r\n\r\n" that ends the HTTP header, if complete.
    private static func headerEnd(_ b: [UInt8]) -> Int? {
        guard b.count >= 4 else { return nil }
        for i in 0...(b.count - 4) where b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10 { return i }
        return nil
    }

    private func handleHttp(_ w: WsConn, _ head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { w.c.cancel(); return }
        var h = [String: String]()
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        let path = String(parts[1]).components(separatedBy: "?")[0]
        if (h["upgrade"] ?? "").lowercased() == "websocket", path == "/ws", let key = h["sec-websocket-key"] {
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let accept = Data(digest).base64EncodedString()
            let resp = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            w.c.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
            w.upgraded = true
            onOpen(w)
            return
        }
        if ["/", "/index.html", "/webrtc-viewer.html"].contains(path),
           let url = Bundle.main.url(forResource: "webrtc-viewer", withExtension: "html", subdirectory: "Web"),
           let body = try? Data(contentsOf: url) {
            let hd = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            w.c.send(content: Data(hd.utf8) + body, completion: .contentProcessed { _ in w.c.cancel() })
        } else {
            let body = "Not found"
            let hd = "HTTP/1.1 404 Not Found\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            w.c.send(content: Data(hd.utf8), completion: .contentProcessed { _ in w.c.cancel() })
        }
    }

    private func parseFrames(_ w: WsConn) {
        while w.buf.count >= 2 {
            let b = w.buf
            let op = Int(b[0] & 0x0F)
            let masked = (b[1] & 0x80) != 0
            var len = Int(b[1] & 0x7F), off = 2
            if len == 126 { guard b.count >= 4 else { return }; len = Int(b[2]) << 8 | Int(b[3]); off = 4 }
            else if len == 127 { guard b.count >= 10 else { return }; len = 0; for i in 2..<10 { len = len << 8 | Int(b[i]) }; off = 10 }
            let ml = masked ? 4 : 0
            guard b.count >= off + ml + len else { return }
            var payload = Array(b[(off + ml)..<(off + ml + len)])
            if masked { let m = Array(b[off..<(off + 4)]); for i in 0..<len { payload[i] ^= m[i & 3] } }
            w.buf.removeFirst(off + ml + len)
            switch op {
            case 1: handleText(w, String(decoding: payload, as: UTF8.self))
            case 8: drop(w); return
            case 9: sendFrame(w, op: 0x8A, payload)
            default: break
            }
        }
    }

    private func sendFrame(_ w: WsConn, op: UInt8, _ payload: [UInt8]) {
        var f: [UInt8] = [op]
        if payload.count < 126 { f.append(UInt8(payload.count)) }
        else if payload.count < 65536 { f += [126, UInt8(payload.count >> 8), UInt8(payload.count & 255)] }
        else { f.append(127); for i in stride(from: 56, through: 0, by: -8) { f.append(UInt8((payload.count >> i) & 255)) } }
        f += payload
        w.c.send(content: Data(f), completion: .contentProcessed { _ in })
    }

    fileprivate func sendJSON(_ w: WsConn, _ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
        sendFrame(w, op: 0x81, [UInt8](d))
    }

    // MARK: signaling

    private func onOpen(_ w: WsConn) {
        guard peers.count < Self.maxViewers, let track = track else {
            sendJSON(w, ["type": "full"])
            q.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.drop(w) }
            return
        }
        let p = WrtPeer(owner: self, conn: w, factory: Self.factory, track: track)
        w.peer = p
        peers.append(p)
        syncPeers()
        p.start()
    }

    private func handleText(_ w: WsConn, _ s: String) {
        guard let d = s.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let type = m["type"] as? String, let p = w.peer else { return }
        switch type {
        case "answer": if let sdp = m["sdp"] as? String { p.setAnswer(sdp) }
        case "ice":
            if let c = m["candidate"] as? String {
                p.addCandidate(c, mid: m["sdpMid"] as? String, index: (m["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0)
            }
        default: break
        }
    }

    fileprivate func peerDied(_ p: WrtPeer) {
        q.async {
            guard self.peers.contains(where: { $0 === p }) else { return }
            if let c = self.conns.first(where: { $0.peer === p }) { self.drop(c) }
        }
    }

    func log(_ s: String) { GvLog.log("webrtc: " + s) }
}

/// One browser (RtmpPeer analogue): a send-only RTCPeerConnection.
final class WrtPeer: NSObject, RTCPeerConnectionDelegate {
    private unowned let owner: WebRtcBroadcaster
    private weak var conn: WebRtcBroadcaster.WsConn?
    private var pc: RTCPeerConnection!
    private var sender: RTCRtpSender?

    init(owner: WebRtcBroadcaster, conn: WebRtcBroadcaster.WsConn, factory: RTCPeerConnectionFactory, track: RTCVideoTrack) {
        self.owner = owner; self.conn = conn
        super.init()
        let cfg = RTCConfiguration()
        cfg.sdpSemantics = .unifiedPlan
        cfg.iceServers = []                                   // LAN only, host candidates
        cfg.continualGatheringPolicy = .gatherOnce
        let cons = RTCMediaConstraints(mandatoryConstraints: nil,
                                       optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue])
        pc = factory.peerConnection(with: cfg, constraints: cons, delegate: self)
        sender = pc.add(track, streamIds: ["gv"])
        for t in pc.transceivers where t.mediaType == .video { t.setDirection(.sendOnly, error: nil) }
    }

    func start() {
        let c = RTCMediaConstraints(mandatoryConstraints: [kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueFalse,
                                                           kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueFalse],
                                    optionalConstraints: nil)
        pc.offer(for: c) { [weak self] sdp, _ in
            guard let self = self, let sdp = sdp else { return }
            self.pc.setLocalDescription(sdp) { [weak self] err in
                guard let self = self, err == nil, let conn = self.conn else { return }
                self.owner.sendJSON(conn, ["type": "offer", "sdp": sdp.sdp])
            }
        }
    }

    func setAnswer(_ sdp: String) {
        pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] err in
            if err == nil { self?.applyBitrate() }
        }
    }

    func addCandidate(_ c: String, mid: String?, index: Int32) {
        pc.add(RTCIceCandidate(sdp: c, sdpMLineIndex: index, sdpMid: mid)) { _ in }
    }

    /// WebRtcGlue.mx / mn / 30 fps caps.
    func applyBitrate() {
        guard let s = sender else { return }
        let p = s.parameters
        for e in p.encodings {
            e.maxBitrateBps = NSNumber(value: owner.maxBitrateBps)
            e.maxFramerate = NSNumber(value: 30)
        }
        s.parameters = p
    }

    func close() { pc?.close() }

    // MARK: RTCPeerConnectionDelegate
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if newState == .failed || newState == .closed || newState == .disconnected { owner.peerDied(self) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let conn = conn else { return }
        owner.sendJSON(conn, ["type": "ice", "candidate": candidate.sdp,
                              "sdpMid": candidate.sdpMid ?? "", "sdpMLineIndex": Int(candidate.sdpMLineIndex)])
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

/// H.264 NAL -> CVPixelBuffer (VideoToolbox), feeding libwebrtc.
final class H264Decoder {
    var onFrame: ((CVPixelBuffer) -> Void)?
    private let queue = DispatchQueue(label: "gvr.wrtc.decode")
    private var sps: [UInt8]?, pps: [UInt8]?
    private var fmt: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    func setSps(_ n: [UInt8]) { queue.async { if self.sps != n { self.sps = n; self.rebuild() } } }
    func setPps(_ n: [UInt8]) { queue.async { if self.pps != n { self.pps = n; self.rebuild() } } }

    func reset() {
        queue.async {
            if let s = self.session { VTDecompressionSessionInvalidate(s) }
            self.session = nil; self.fmt = nil; self.sps = nil; self.pps = nil
        }
    }

    func decode(_ nal: [UInt8]) {
        queue.async {
            guard let s = self.session, let f = self.fmt, let sb = Transcoder.sample(f, nal) else { return }
            VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { [weak self] st, _, img, _, _ in
                if st == noErr, let img = img { self?.onFrame?(img) }
            }
        }
    }

    private func rebuild() {
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        guard let sps = sps, let pps = pps else { return }
        var f: CMVideoFormatDescription?
        let st = sps.withUnsafeBufferPointer { sp in
            pps.withUnsafeBufferPointer { pp -> OSStatus in
                let ptrs: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: ptrs,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &f)
            }
        }
        guard st == noErr, let fd = f else { return }
        fmt = fd
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        var s: VTDecompressionSession?
        if VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd, decoderSpecification: nil,
                                        imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                        decompressionSessionOut: &s) == noErr { session = s }
    }
}

#else

/// Fallback so the project still builds if the WebRTC package is unavailable.
final class WebRtcBroadcaster {
    static let shared = WebRtcBroadcaster()
    var wstate: String { "off" }
    var wstat: String { "0|0|0" }
    var wbr: Int { 0 }
    func setBitrate(_ k: Int) {}
    func toggle() { GvLog.log("webrtc: WebRTC package not linked in this build") }
    func stop() {}
    func feed(type: Int, nal: [UInt8]) {}
}

#endif
