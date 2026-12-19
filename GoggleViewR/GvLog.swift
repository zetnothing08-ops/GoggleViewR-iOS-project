import Foundation

/// Tiny in-memory log (port of the APK's GvrCrash/RtmpCli.log ring). Feeds the
/// panel's "Save log" button.
final class GvLog {
    static let shared = GvLog()
    private let q = DispatchQueue(label: "gvr.log")
    private var lines = [String]()
    private let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    static func log(_ s: String) { shared.add(s) }

    func add(_ s: String) {
        let stamp = df.string(from: Date())
        q.async {
            self.lines.append("\(stamp) \(s)")
            if self.lines.count > 3000 { self.lines.removeFirst(1000) }
        }
    }

    func text() -> String { q.sync { lines.joined(separator: "\n") } }

    /// Writes the log into Documents (visible in the Files app) and returns the URL.
    func save() -> URL? {
        let body = "GoggleViewR \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")\n" + text()
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("GoggleViewR-log-\(f.string(from: Date())).txt")
        do { try body.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
    }
}
