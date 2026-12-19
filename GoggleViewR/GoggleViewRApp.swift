import AVFoundation
import SwiftUI
import WebKit

enum ActiveSheet: Identifiable {
    case donate, qr(String), share(URL)
    var id: String {
        switch self {
        case .donate: return "donate"
        case .qr(let s): return "qr:\(s)"
        case .share(let u): return "share:\(u.path)"
        }
    }
}

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String, message: String
    var url: URL?
}

/// Thread-safe text cache read by the RTMP sender thread.
private final class TextCache {
    private let l = NSLock()
    private var _cam = "", _gps = ""
    var cam: String { get { l.lock(); defer { l.unlock() }; return _cam } set { l.lock(); _cam = newValue; l.unlock() } }
    var gps: String { get { l.lock(); defer { l.unlock() }; return _gps } set { l.lock(); _gps = newValue; l.unlock() } }
}

final class ViewModel: ObservableObject {
    // UI state (mirrors GvrHome: head / stage / lower, `hid`, `full`)
    @Published var full = false
    @Published var headHidden = false
    @Published var landscape = false
    @Published var hasVideo = false
    @Published var mapSplit = false
    @Published var mapFs = false
    @Published var portBtn = false
    @Published var wmode = UserDefaults.standard.bool(forKey: "wmode")
    @Published var sheet: ActiveSheet?
    @Published var alertInfo: AlertInfo?

    // link state
    private(set) var status = "Starting..."
    private(set) var size = ""
    private(set) var mbps = 0.0
    private var duml = DumlStats()
    private var wifiOn = false
    private var wifiBytes = 0
    private var lastUsb = Date.distantPast

    let transport = AccessoryTransport()
    let pipeline = H264Pipeline()
    weak var mapWeb: MapWebView?

    private var panels = [WeakWeb]()
    private var lastBytes = 0
    private var lastTick = Date()
    private var timer: Timer?
    private let cache = TextCache()
    private struct WeakWeb { weak var v: WKWebView? }

    init() {
        transport.onStatus = { [weak self] s in self?.status = s; GvLog.log("usb: " + s) }
        transport.onData = { [weak self] data in
            guard let self = self else { return }
            self.lastUsb = Date()
            self.pipeline.feed(data)      // clean H.264 only: StreamDemux already removed DUML / wrapper bytes
        }
        // Complete DUML frames (any channel, wrapped or bare) for camera / GPS parsing.
        transport.onAux = { [weak self] data in
            guard let self = self else { return }
            DumlProbe.scan(data, into: &self.duml)
        }
        // Link dropped: forget SPS/PPS and partial pictures so the next connection starts on a clean IDR.
        transport.onReset = { [weak self] in self?.pipeline.reset() }
        transport.onDiag = { [weak self] in
            guard let self = self else { return }
            GvLog.log("video: " + self.pipeline.summary + " duml crc8=\(self.duml.crc8Ok) crc16=\(self.duml.crc16Ok) cand=\(self.duml.candidates)")
        }
        pipeline.onSize = { [weak self] w, h in self?.size = "\(w)x\(h)" }
        // Goggles 3 Wi-Fi link (WifiRx). USB wins when both are present so the streams never interleave.
        WifiRx.shared.onFrame = { [weak self] frame in
            guard let self = self, Date().timeIntervalSince(self.lastUsb) > 2 else { return }
            self.wifiBytes += frame.count
            self.pipeline.feed(frame)
        }
        WifiRx.shared.onStatus = { [weak self] ok in
            DispatchQueue.main.async { self?.wifiOn = ok }
            GvLog.log("wifi: link \(ok ? "receiving video" : "lost")")
        }
        pipeline.onNal = { type, nal in
            RtmpClient.shared.feed(type: type, nal: nal)
            WebRtcBroadcaster.shared.feed(type: type, nal: nal)
        }
        let c = cache
        RtmpClient.shared.camProvider = { c.cam }
        RtmpClient.shared.gpsProvider = { c.gps }
    }

    func register(_ w: WKWebView) { panels.append(WeakWeb(v: w)) }

    func start() {
        transport.start()
        WifiRx.shared.start()
        RtmpClient.shared.restore()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    // MARK: map / dialogs / update check (Bridge actions)

    func toggleMapSplit() {
        mapSplit.toggle()
        if !mapSplit { mapFs = false }
        mapWeb?.evaluateJavaScript("window.__gvSet&&window.__gvSet({split:\(mapSplit)});window.gvSplit&&window.gvSplit(\(mapSplit))")
    }

    func setWmode(_ on: Bool) {
        wmode = on
        UserDefaults.standard.set(on, forKey: "wmode")
    }

    func openMapFs() {
        mapWeb?.evaluateJavaScript("window.gvOpenFs&&window.gvOpenFs()")
    }

    func saveLog() {
        if let url = GvLog.shared.save() { sheet = .share(url) }
        else { alertInfo = AlertInfo(title: "Log", message: "Could not write the log file.") }
    }

    func checkUpdate() {
        let cur = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard let api = URL(string: "https://api.github.com/repos/K-i-k-i-k/GoggleView-R/releases/latest") else { return }
        var req = URLRequest(url: api, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            var info = AlertInfo(title: "Update check failed", message: "Could not reach GitHub.")
            if let data = data,
               let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tag = j["tag_name"] as? String {
                if Self.isNewer(tag, cur) {
                    info = AlertInfo(title: "Update available", message: "\(tag) is available (you have v\(cur)).",
                                     url: (j["html_url"] as? String).flatMap { URL(string: $0) })
                } else {
                    info = AlertInfo(title: "You're up to date", message: "Version v\(cur) is the latest.")
                }
            }
            DispatchQueue.main.async { self.alertInfo = info }
        }.resume()
    }

    private static func isNewer(_ tag: String, _ cur: String) -> Bool {
        func nums(_ s: String) -> [Int] { s.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0.filter { $0.isNumber }) ?? 0 } }
        let a = nums(tag), b = nums(cur)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: text blocks shown in the panel ("LIVE STREAM" / "CAMERA SETTINGS")

    private func videoText() -> String {
        var lines = [status]
        if !size.isEmpty { lines.append("\(size)  H.264") }
        if hasVideo { lines.append(String(format: "%.2f Mbps in", mbps)) }
        return lines.joined(separator: "\n")
    }

    private func camText() -> String {
        guard duml.crc8Ok > 0 else { return "" }
        var s = "DUML frames: \(duml.crc8Ok)"
        if duml.positions > 0 { s += String(format: "\nGPS %.5f, %.5f", duml.lat, duml.lon) }
        return s
    }

    private func jsonString(_ o: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: o) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func tick() {
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        let total = transport.totalBytes + wifiBytes
        let delta = total - lastBytes
        lastBytes = total; lastTick = now
        mbps = dt > 0 ? Double(delta) * 8 / dt / 1_000_000 : 0
        let receiving = delta > 0 && !size.isEmpty
        if receiving != hasVideo { hasVideo = receiving }

        let cam = camText()
        let pos = duml.positions > 0 ? String(format: "%.7f,%.7f,%d", duml.lat, duml.lon, duml.positions) : ""
        cache.cam = cam; cache.gps = pos

        let state: [String: Any] = [
            "source": receiving ? (Date().timeIntervalSince(lastUsb) <= 2 ? "Source: DJI Goggles (USB)" : (wifiOn ? "Source: DJI Goggles 3 (Wi-Fi)" : "Source: DJI Goggles (USB)")) : "Source: None",
            "video": videoText(),
            "cam": cam,
            "land": landscape,
            "port": RtmpClient.shared.port,
            "logOn": UserDefaults.standard.bool(forKey: "log"),
            "info": RtmpClient.shared.info(),
            "portBtn": portBtn,
            "mapSplit": mapSplit,
            "mapSlot": 0,
            "wmode": wmode,
            "wstate": WebRtcBroadcaster.shared.wstate,
            "wstat": WebRtcBroadcaster.shared.wstat,
            "wbr": WebRtcBroadcaster.shared.wbr,
        ]
        panels.removeAll { $0.v == nil }
        if let json = jsonString(state) {
            for p in panels { p.v?.evaluateJavaScript("window.__setGS&&window.__setGS(\(json))") }
        }
        if let m = mapWeb, let json = jsonString(["phone": PhoneLocation.shared.snapshot(), "pos": pos, "split": mapSplit]) {
            m.evaluateJavaScript("window.__gvSet&&window.__gvSet(\(json))")
        }
    }
}

final class DisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

struct VideoView: UIViewRepresentable {
    let pipeline: H264Pipeline
    func makeUIView(context: Context) -> DisplayView {
        let v = DisplayView()
        v.backgroundColor = .black
        v.displayLayer.videoGravity = .resizeAspect
        pipeline.layer = v.displayLayer
        return v
    }
    func updateUIView(_ uiView: DisplayView, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

/// DonateDialog: shows the QRIS code bundled with the APK.
struct DonateView: View {
    @Environment(\.presentationMode) private var pm
    var body: some View {
        VStack(spacing: 16) {
            Text("Support GoggleView").font(.headline)
            if let p = Bundle.main.path(forResource: "donate_qris", ofType: "png", inDirectory: "Web"),
               let img = UIImage(contentsOfFile: p) {
                Image(uiImage: img).resizable().scaledToFit().padding(8).background(Color.white).cornerRadius(10)
            }
            Text("Scan with any QRIS-enabled banking or wallet app.").font(.footnote).foregroundColor(.secondary)
            Button("Close") { pm.wrappedValue.dismiss() }
        }
        .padding()
    }
}

/// GvrQr: qr-popup.html renders the QR for `?u=<text>`.
struct QrView: UIViewRepresentable {
    let text: String
    func makeUIView(context: Context) -> WKWebView {
        let wv = WKWebView(frame: .zero)
        wv.isOpaque = false
        wv.backgroundColor = .black
        if let page = Bundle.main.url(forResource: "qr-popup", withExtension: "html", subdirectory: "Web"),
           var c = URLComponents(url: page, resolvingAgainstBaseURL: false) {
            c.queryItems = [URLQueryItem(name: "u", value: text)]
            if let url = c.url { wv.loadFileURL(url, allowingReadAccessTo: page.deletingLastPathComponent()) }
        }
        return wv
    }
    func updateUIView(_ v: WKWebView, context: Context) {}
}

/// Same stacking as GvrHome.wrap(): head panel (100), 16:9 stage with the radar
/// over the video, then the scrolling lower panel. The map (gvmap.html) floats
/// over the stage; "split" gives it its own band above the lower panel and
/// "open" makes it fullscreen.
struct ContentView: View {
    @StateObject private var vm = ViewModel()

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let land = w > h
            let base = min(w * 9 / 16, h / 2)
            let stageH = (vm.headHidden && land) ? min(w * 9 / 16, h * 3 / 4) : base
            let showHead = !vm.full && !(land && vm.headHidden)
            let headH: CGFloat = showHead ? 100 : 0
            let stageShown: CGFloat = vm.full ? 0 : stageH
            let splitOn = vm.mapSplit && !vm.full
            let slotH = max(120, min((h - headH - stageShown) * 0.5, h * 0.4))
            let mapRect: CGRect = vm.mapFs
                ? CGRect(x: 0, y: 0, width: w, height: h)
                : (splitOn ? CGRect(x: 0, y: headH + stageShown, width: w, height: slotH)
                           : CGRect(x: 0, y: headH, width: w, height: stageShown))

            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    WebPanel(vm: vm, mode: "head")
                        .frame(height: headH).clipped()

                    ZStack {
                        VideoView(pipeline: vm.pipeline)
                        WebPanel(vm: vm, mode: "radar")
                            .opacity(vm.hasVideo ? 0 : 1)
                            .allowsHitTesting(false)
                    }
                    .frame(height: stageShown).clipped()
                    .onTapGesture(count: 2) { vm.headHidden.toggle() }

                    if splitOn { Color.clear.frame(height: slotH) }

                    WebPanel(vm: vm, mode: "lower")
                }
                .frame(width: w, height: h)

                MapPanel(vm: vm)
                    .frame(width: mapRect.width, height: mapRect.height)
                    .position(x: mapRect.midX, y: mapRect.midY)
                    .opacity(vm.full && !vm.mapFs ? 0 : 1)
            }
            .frame(width: w, height: h)
            .onAppear { vm.landscape = land }
            .onChange(of: land) { vm.landscape = $0 }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            vm.start()
        }
        .sheet(item: $vm.sheet) { s in
            switch s {
            case .donate: DonateView()
            case .qr(let t): QrView(text: t).background(Color.black.ignoresSafeArea())
            case .share(let u): ShareSheet(url: u)
            }
        }
        .alert(item: $vm.alertInfo) { a in
            if let u = a.url {
                return Alert(title: Text(a.title), message: Text(a.message),
                             primaryButton: .default(Text("Open")) { UIApplication.shared.open(u) },
                             secondaryButton: .cancel(Text("Later")))
            }
            return Alert(title: Text(a.title), message: Text(a.message), dismissButton: .default(Text("OK")))
        }
    }
}

@main
struct GoggleViewRApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
