import AVFoundation
import SwiftUI
import WebKit

final class ViewModel: ObservableObject {
    // UI state (mirrors GvrHome: head / stage / lower, `hid`, `full`)
    @Published var full = false
    @Published var headHidden = false
    @Published var landscape = false
    @Published var hasVideo = false

    // link state
    private(set) var status = "Starting..."
    private(set) var size = ""
    private(set) var mbps = 0.0
    private var duml = DumlStats()

    let transport = AccessoryTransport()
    let pipeline = H264Pipeline()

    private var panels = [WeakWeb]()
    private var lastBytes = 0
    private var lastTick = Date()
    private var timer: Timer?
    private struct WeakWeb { weak var v: WKWebView? }

    init() {
        transport.onStatus = { [weak self] s in self?.status = s }
        transport.onData = { [weak self] data in
            guard let self = self else { return }
            self.pipeline.feed(data)
            DumlProbe.scan(data, into: &self.duml)
        }
        pipeline.onSize = { [weak self] w, h in self?.size = "\(w)x\(h)" }
    }

    func register(_ w: WKWebView) { panels.append(WeakWeb(v: w)) }

    func start() {
        transport.start()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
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

    private func tick() {
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        let total = transport.totalBytes
        let delta = total - lastBytes
        lastBytes = total; lastTick = now
        mbps = dt > 0 ? Double(delta) * 8 / dt / 1_000_000 : 0
        let receiving = delta > 0 && !size.isEmpty
        if receiving != hasVideo { hasVideo = receiving }

        let state: [String: Any] = [
            "source": receiving ? "Source: DJI Goggles (USB)" : "Source: None",
            "video": videoText(),
            "cam": camText(),
            "land": landscape,
            "port": UserDefaults.standard.object(forKey: "rport") as? Int ?? 4321,
            "logOn": UserDefaults.standard.bool(forKey: "log"),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state),
              let json = String(data: data, encoding: .utf8) else { return }
        panels.removeAll { $0.v == nil }
        for p in panels { p.v?.evaluateJavaScript("window.__setGS&&window.__setGS(\(json))") }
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

/// Same stacking as GvrHome.wrap(): head panel (100), 16:9 stage with the radar
/// over the video, then the scrolling lower panel.
struct ContentView: View {
    @StateObject private var vm = ViewModel()

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let land = w > h
            let base = min(w * 9 / 16, h / 2)
            let stageH = (vm.headHidden && land) ? min(w * 9 / 16, h * 3 / 4) : base
            let showHead = !vm.full && !(land && vm.headHidden)

            VStack(spacing: 0) {
                WebPanel(vm: vm, mode: "head")
                    .frame(height: showHead ? 100 : 0).clipped()

                ZStack {
                    VideoView(pipeline: vm.pipeline)
                    WebPanel(vm: vm, mode: "radar")
                        .opacity(vm.hasVideo ? 0 : 1)
                        .allowsHitTesting(false)
                }
                .frame(height: vm.full ? 0 : stageH).clipped()
                .onTapGesture(count: 2) { vm.headHidden.toggle() }

                WebPanel(vm: vm, mode: "lower")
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
    }
}

@main
struct GoggleViewRApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
