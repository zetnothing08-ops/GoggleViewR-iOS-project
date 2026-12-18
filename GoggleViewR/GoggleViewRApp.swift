import AVFoundation
import SwiftUI

final class ViewModel: ObservableObject {
    @Published var status = "Starting..."
    @Published var bytes = 0
    @Published var size = ""
    @Published var duml = DumlStats()
    @Published var showInfo = true

    let transport = AccessoryTransport()
    let pipeline = H264Pipeline()
    private var lastUI = Date.distantPast

    init() {
        transport.onStatus = { [weak self] s in self?.status = s }
        transport.onData = { [weak self] data in
            guard let self = self else { return }
            self.pipeline.feed(data)
            DumlProbe.scan(data, into: &self.duml)
            if Date().timeIntervalSince(self.lastUI) > 0.5 {
                self.lastUI = Date()
                self.bytes = self.transport.totalBytes
            }
        }
        pipeline.onSize = { [weak self] w, h in self?.size = "\(w)x\(h)" }
    }

    func start() { transport.start() }

    /// Same idea as FreeFCC's "Release": give the link back (e.g. to DJI Fly).
    func release() { transport.stop(); pipeline.reset(); status = "Released." }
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

struct ContentView: View {
    @StateObject private var vm = ViewModel()
    var body: some View {
        ZStack(alignment: .topLeading) {
            VideoView(pipeline: vm.pipeline).ignoresSafeArea()
            if vm.showInfo {
                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.status)
                    Text("rx \(vm.bytes / 1024) KiB  video \(vm.size)")
                    Text("DUML cand \(vm.duml.candidates) crc8 \(vm.duml.crc8Ok) crc16 \(vm.duml.crc16Ok)")
                    if vm.duml.positions > 0 {
                        Text(String(format: "Goggle GPS %.6f, %.6f", vm.duml.lat, vm.duml.lon))
                    }
                    HStack {
                        Button("Reconnect") { vm.transport.stop(); vm.pipeline.reset(); vm.start() }
                        Button("Release") { vm.release() }
                    }.buttonStyle(.bordered)
                }
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.white)
                .padding(8)
                .background(.black.opacity(0.55))
                .cornerRadius(8)
                .padding()
            }
        }
        .background(Color.black)
        .onTapGesture(count: 2) { vm.showInfo.toggle() }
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
