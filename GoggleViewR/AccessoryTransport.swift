import ExternalAccessory
import Foundation

/// iOS counterpart of the APK's `mod.goggleview.I` (USB accessory reader) plus the
/// hand-off to `mod.goggleview.j` (liveview trigger).
///
/// Android: UsbManager.openAccessory() gives ONE bidirectional pipe.
/// iOS: the goggles show up as an MFi accessory that can expose several protocol
/// strings (DJI Fly opens separate "common" / "control" / "video" sessions, or one
/// multiplexed "logiclink" session). Opening only one of them - and never writing
/// to it - is why earlier builds stayed black. This version:
///   1. opens a session on EVERY protocol the accessory offers and we declared,
///   2. keeps the liveview trigger running (see LiveviewTrigger),
///   3. picks the channel that actually carries H.264 (SPS+PPS) as the video source
///      and feeds the DUML parser from the rest,
///   4. logs per-channel byte counts and first bytes so a failure can be diagnosed
///      from "Save log".
final class AccessoryTransport: NSObject, StreamDelegate {

    /// Same order of preference FreeFCC uses: logiclink first.
    static let protocolPriority = [
        "com.dji.logiclink", "com.dji.protocol", "com.dji.common",
        "com.dji.fly", "com.dji.video",
    ]

    /// Clean H.264 Annex-B bytes from the channel chosen as video source (DUML and wrapper headers removed).
    var onData: ((Data) -> Void)?
    /// Complete DUML frames (telemetry, camera, GPS) from every channel.
    var onAux: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?
    /// Called when the accessory link is torn down, so the decoder can drop its state and wait for a new IDR.
    var onReset: (() -> Void)?
    /// Called every 5 s while connected; the app uses it to log decoder statistics next to the link ones.
    var onDiag: (() -> Void)?

    /// Bytes forwarded to `onData` (i.e. video-source bytes only).
    private(set) var totalBytes = 0

    private final class Channel {
        let proto: String
        let session: EASession
        let input: InputStream
        let output: OutputStream
        var rx = 0
        var tail = [UInt8]()
        var pending = Data()
        let demux = StreamDemux()
        init(proto: String, session: EASession, input: InputStream, output: OutputStream) {
            self.proto = proto; self.session = session
            self.input = input; self.output = output
        }
        var shortName: String { proto.replacingOccurrences(of: "com.dji.", with: "") }
    }

    private var channels = [Channel]()
    private var byStream = [ObjectIdentifier: Channel]()
    private var videoChannel: Channel?
    private var started = false

    private let trigger = LiveviewTrigger()
    private var tickTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var tickCount = 0
    private var openedAt = Date()
    private var lastModeSwitch = Date()

    override init() {
        super.init()
        trigger.write = { [weak self] bytes in self?.sendControl(bytes) ?? false }
        trigger.onStatus = { GvLog.log("usb: " + $0) }
    }

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(accessoryChanged),
                       name: .EAAccessoryDidConnect, object: nil)
        nc.addObserver(self, selector: #selector(accessoryChanged),
                       name: .EAAccessoryDidDisconnect, object: nil)
        EAAccessoryManager.shared().registerForLocalNotifications()
        connect()
        // The accessory can appear before iOS lets us open a session on it, and some adapters never
        // post a connect notification after launch: keep retrying while nothing is open.
        let r = DispatchSource.makeTimerSource(queue: .main)
        r.schedule(deadline: .now() + 3, repeating: 3.0)
        r.setEventHandler { [weak self] in
            guard let self = self, self.started, self.channels.isEmpty else { return }
            self.connect()
        }
        retryTimer = r
        r.resume()
    }

    func stop() {
        retryTimer?.cancel()
        retryTimer = nil
        closeAll()
        started = false
        NotificationCenter.default.removeObserver(self)
        EAAccessoryManager.shared().unregisterForLocalNotifications()
    }

    @objc private func accessoryChanged(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in self?.connect() }
    }

    // MARK: matching (port of AbstractC0017k.o: contains "DJI" / "COM.DJI.")

    static func isDJI(_ a: EAAccessory) -> Bool {
        let text = "\(a.manufacturer) \(a.modelNumber) \(a.name) \(a.protocolStrings.joined(separator: " "))"
            .uppercased()
        if text.contains("VIRTUAL JOYSTICK") { return false }
        return text.contains("DJI") || text.contains("COM.DJI.")
    }

    // MARK: connect

    func connect() {
        guard channels.isEmpty else { return }
        let all = EAAccessoryManager.shared().connectedAccessories
        guard !all.isEmpty else {
            onStatus?("No MFi accessory connected. Plug the phone into the goggles.")
            return
        }
        let declared = Set((Bundle.main.object(forInfoDictionaryKey:
            "UISupportedExternalAccessoryProtocols") as? [String]) ?? [])
        // Prefer anything that says "DJI"; otherwise accept any accessory that offers a protocol we declared
        // (some goggles/adapters report an odd manufacturer or name).
        guard let acc = all.first(where: Self.isDJI)
                ?? all.first(where: { !Set($0.protocolStrings).isDisjoint(with: declared) }) else {
            onStatus?("\(all.count) accessory(ies) visible, none look like DJI.")
            let names = all.map { "\($0.name)/\($0.manufacturer)/\($0.protocolStrings)" }
            GvLog.log("usb: no usable accessory among \(names)")
            return
        }
        GvLog.log("usb: accessory name=\(acc.name) manufacturer=\(acc.manufacturer) model=\(acc.modelNumber) fw=\(acc.firmwareRevision) hw=\(acc.hardwareRevision) protocols=\(acc.protocolStrings)")

        let offered = acc.protocolStrings.filter { declared.contains($0) }
        guard !offered.isEmpty else {
            onStatus?("Accessory advertises \(acc.protocolStrings) - none declared in Info.plist.")
            return
        }
        let ordered = offered.sorted {
            (Self.protocolPriority.firstIndex(of: $0) ?? 99) <
            (Self.protocolPriority.firstIndex(of: $1) ?? 99)
        }

        for proto in ordered {
            guard let s = EASession(accessory: acc, forProtocol: proto),
                  let input = s.inputStream, let output = s.outputStream else {
                GvLog.log("usb: could not open session on \(proto)")
                continue
            }
            let ch = Channel(proto: proto, session: s, input: input, output: output)
            ch.demux.onDuml = { [weak self] d in self?.onAux?(d) }
            ch.demux.onVideo = { [weak self, weak ch] v in
                guard let self = self, let ch = ch else { return }
                self.handleVideo([UInt8](v), from: ch)
            }
            channels.append(ch)
            byStream[ObjectIdentifier(input)] = ch
            byStream[ObjectIdentifier(output)] = ch
            for st in [input, output] as [Stream] {
                st.delegate = self
                st.schedule(in: .main, forMode: .default)
                st.open()
            }
        }
        guard !channels.isEmpty else {
            onStatus?("Could not open a session on \(ordered).")
            return
        }

        videoChannel = nil
        tickCount = 0
        openedAt = Date()
        lastModeSwitch = Date()
        trigger.wrapped = true
        onStatus?("Opened \(channels.map { $0.proto }.joined(separator: ", ")) on \(acc.name) (\(acc.modelNumber))")
        trigger.start()
        startTick()
    }

    private func closeAll() {
        trigger.stop()
        stopTick()
        for ch in channels {
            for st in [ch.input, ch.output] as [Stream] {
                st.close()
                st.remove(from: .main, forMode: .default)
                st.delegate = nil
            }
        }
        channels.removeAll()
        byStream.removeAll()
        videoChannel = nil
    }

    // MARK: periodic housekeeping (1 s)

    private func startTick() {
        stopTick()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 1, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.tick() }
        tickTimer = t
        t.resume()
    }

    private func stopTick() {
        tickTimer?.cancel()
        tickTimer = nil
    }

    private func tick() {
        tickCount += 1
        let now = Date()

        if videoChannel == nil {
            // Fallback: nothing looked like H.264 yet but bytes are flowing -> use the busiest channel
            // (this is what the previous builds effectively did with their single session).
            if now.timeIntervalSince(openedAt) > 6,
               let best = channels.filter({ $0.rx > 0 }).max(by: { $0.rx < $1.rx }) {
                videoChannel = best
                GvLog.log("usb: no SPS/PPS seen yet, falling back to \(best.proto) as video source")
            }
            // No video after a while: alternate between wrapped and bare DUML trigger packets.
            if now.timeIntervalSince(lastModeSwitch) >= 10 {
                trigger.wrapped.toggle()
                lastModeSwitch = now
                GvLog.log("usb: no video yet, trigger wrapped=\(trigger.wrapped)")
            }
        }

        if tickCount % 5 == 0 {
            let rx = channels.map { "\($0.shortName)=\($0.rx)" }.joined(separator: " ")
            let src = videoChannel.map { "video=\($0.shortName)" } ?? "video=?"
            onStatus?("USB rx[\(rx)] \(src) trigger sent=\(trigger.sent) failed=\(trigger.failed)")
            for ch in channels { GvLog.log("usb: \(ch.shortName) \(ch.demux.summary)") }
            onDiag?()
        }
    }

    // MARK: IO

    /// Writes to every control-capable channel: all of them except the video-only
    /// pipe (unless that is all there is). Returns true if at least one accepted it.
    func sendControl(_ bytes: [UInt8]) -> Bool {
        let targets = channels.filter { $0.proto != "com.dji.video" }
        let list = targets.isEmpty ? channels : targets
        var ok = false
        for ch in list {
            if ch.pending.count > 8192 { ch.pending.removeAll() }   // peer not reading: drop stale data
            ch.pending.append(contentsOf: bytes)
            flush(ch)
            ok = true
        }
        return ok
    }

    private func flush(_ ch: Channel) {
        guard ch.output.hasSpaceAvailable, !ch.pending.isEmpty else { return }
        let count = ch.pending.count
        let n = ch.pending.withUnsafeBytes { raw -> Int in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return ch.output.write(base, maxLength: count)
        }
        if n > 0 { ch.pending.removeFirst(n) }
    }

    /// Raw bytes from one channel: log, then split into DUML frames and video.
    private func handle(_ chunk: [UInt8], from ch: Channel) {
        let first = ch.rx == 0
        ch.rx += chunk.count
        if first {
            let hex = chunk.prefix(24).map { String(format: "%02x", $0) }.joined()
            GvLog.log("usb: first bytes on \(ch.proto): \(hex) (\(chunk.count) B)")
        }
        ch.demux.feed(Data(chunk))
    }

    /// Video bytes of one channel (already free of DUML frames / wrapper headers).
    private func handleVideo(_ chunk: [UInt8], from ch: Channel) {
        if videoChannel == nil {
            let hay = ch.tail + chunk
            if Self.looksLikeH264(hay) {
                videoChannel = ch
                GvLog.log("usb: video source = \(ch.proto)")
                forwardVideo(Data(hay))
                return
            }
            ch.tail = Array(hay.suffix(120))
            return
        }
        if videoChannel === ch { forwardVideo(Data(chunk)) }
    }

    private func forwardVideo(_ data: Data) {
        totalBytes += data.count
        onData?(data)
    }

    /// Annex-B SPS (NAL type 7) followed by a PPS (type 8) within ~100 bytes.
    static func looksLikeH264(_ d: [UInt8]) -> Bool {
        let n = d.count
        var i = 0
        while i + 4 < n {
            if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 {
                if (d[i + 3] & 0x1F) == 7 {
                    var j = i + 4
                    let end = min(n - 3, i + 104)
                    while j < end {
                        if d[j] == 0, d[j + 1] == 0, d[j + 2] == 1, (d[j + 3] & 0x1F) == 8 { return true }
                        j += 1
                    }
                }
                i += 3
            } else {
                i += 1
            }
        }
        return false
    }

    func stream(_ aStream: Stream, handle event: Stream.Event) {
        guard let ch = byStream[ObjectIdentifier(aStream)] else { return }
        switch event {
        case .openCompleted:
            GvLog.log("usb: \(ch.proto) \(aStream is InputStream ? "input" : "output") stream open")
        case .hasBytesAvailable:
            guard let input = aStream as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 65536)
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                handle(Array(buf[0..<n]), from: ch)
            }
        case .hasSpaceAvailable:
            flush(ch)
        case .endEncountered, .errorOccurred:
            GvLog.log("usb: \(ch.proto) stream ended (event \(event.rawValue)) \(aStream.streamError?.localizedDescription ?? "") after \(Int(Date().timeIntervalSince(openedAt))) s, rx=\(ch.rx) B; accessories now: \(EAAccessoryManager.shared().connectedAccessories.count)")
            for c in channels { GvLog.log("usb: \(c.shortName) final \(c.demux.summary)") }
            closeAll()
            onReset?()
            onStatus?("Accessory stream ended. Reconnecting...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
        default:
            break
        }
    }
}
