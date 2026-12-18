import ExternalAccessory
import Foundation

/// iOS counterpart of the APK's `mod.goggleview.I` (USB accessory reader).
///
/// Android: UsbManager.openAccessory() -> FileInputStream, 64 KiB reads on a
/// "usb-accessory-video-source" thread, bytes handed to the decoder.
/// iOS: the goggles show up as an MFi accessory. We open an EASession on one of
/// the protocol strings declared in Info.plist and read the same byte stream.
final class AccessoryTransport: NSObject, StreamDelegate {

    /// Same order of preference FreeFCC uses: logiclink first.
    static let protocolPriority = [
        "com.dji.logiclink", "com.dji.protocol", "com.dji.common",
        "com.dji.fly", "com.dji.video",
    ]

    var onData: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?

    private var session: EASession?
    private var pending = Data()
    private var started = false
    private(set) var totalBytes = 0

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
    }

    func stop() {
        closeSession()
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
        guard session == nil else { return }
        let all = EAAccessoryManager.shared().connectedAccessories
        guard !all.isEmpty else {
            onStatus?("No MFi accessory connected. Plug the phone into the goggles.")
            return
        }
        guard let acc = all.first(where: Self.isDJI) else {
            onStatus?("\(all.count) accessory(ies) visible, none look like DJI.")
            return
        }
        let declared = Set((Bundle.main.object(forInfoDictionaryKey:
            "UISupportedExternalAccessoryProtocols") as? [String]) ?? [])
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
            if let s = EASession(accessory: acc, forProtocol: proto),
               let input = s.inputStream, let output = s.outputStream {
                session = s
                for st in [input, output] {
                    st.delegate = self
                    st.schedule(in: .main, forMode: .default)
                    st.open()
                }
                onStatus?("Opened \(proto) on \(acc.name) (\(acc.modelNumber))")
                return
            }
        }
        onStatus?("Could not open a session on \(ordered).")
    }

    private func closeSession() {
        guard let s = session else { return }
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) {
            st.close()
            st.remove(from: .main, forMode: .default)
            st.delegate = nil
        }
        session = nil
        pending.removeAll()
    }

    // MARK: IO

    func send(_ data: Data) {
        pending.append(data)
        flush()
    }

    private func flush() {
        guard let out = session?.outputStream, out.hasSpaceAvailable, !pending.isEmpty else { return }
        let n = pending.withUnsafeBytes { out.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: pending.count) }
        if n > 0 { pending.removeFirst(n) }
    }

    func stream(_ aStream: Stream, handle event: Stream.Event) {
        switch event {
        case .hasBytesAvailable:
            guard let input = aStream as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 65536)
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                totalBytes += n
                onData?(Data(buf[0..<n]))
            }
        case .hasSpaceAvailable:
            flush()
        case .endEncountered, .errorOccurred:
            closeSession()
            onStatus?("Accessory stream ended. Reconnecting...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connect() }
        default:
            break
        }
    }
}
