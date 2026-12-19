import SwiftUI
import UIKit
import WebKit

/// Web view for the flight map (gvmap.html). Outside split / fullscreen mode it
/// overlays the video, so touches outside the map box are passed through.
final class MapWebView: WKWebView {
    var passAll = false
    var box: CGRect?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if passAll { return super.hitTest(point, with: event) }
        guard let r = box else { return nil }
        let hit = CGRect(x: r.minX - 8, y: r.minY - 8, width: r.width + 16, height: r.height + 8 + 60)
        return hit.contains(point) ? super.hitTest(point, with: event) : nil
    }
}

/// iOS replacement for GvMapBridge (the `GVMap` JS object). Sync getters read the
/// cached `window.__GVS` that Swift refreshes; async ones (pbf*) use the reply handler.
final class MapHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var vm: ViewModel?
    init(_ vm: ViewModel) { self.vm = vm }

    static func shimJS() -> String {
        let saved = UserDefaults.standard.string(forKey: "gvmap_saved") ?? ""
        let arr = (try? JSONSerialization.data(withJSONObject: [saved])).flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return """
        (function(){
          var S = window.__GVS = {phone:"", pos:"", split:false, saved:\(arr)[0], clip:false, live:true};
          window.__gvSet = function(o){ for (var k in o) S[k]=o[k]; };
          function post(n,a){ try{ return window.webkit.messageHandlers.GVMap.postMessage({n:n,a:(a===undefined?null:a)}); }catch(e){ return Promise.resolve(null); } }
          window.GVMap = {
            pbfRead:function(p,o,l){ return post('pbfRead',{p:p,o:o,l:l}); },
            pbfSize:function(p){ return post('pbfSize',{p:p}); },
            phone:function(){ post('phoneWant'); return S.phone; },
            pos:function(){ return S.pos; },
            split:function(){ return !!S.split; },
            hasClip:function(){ return !!S.clip; }, live:function(){ return !!S.live; },
            loadMap:function(){ return S.saved; },
            saveMap:function(s){ S.saved=s; post('saveMap',s); },
            unsave:function(){ S.saved=""; post('unsave'); },
            unpin:function(){ post('unpin'); }, replay:function(){ post('replay'); },
            log:function(m){ post('log',String(m)); },
            fs:function(on){ post('fs',!!on); },
            boxRect:function(l,t,w,h){ post('boxRect',[l,t,w,h]); }
          };
        })();
        """
    }

    private func resolve(_ name: String) -> URL? {
        let fm = FileManager.default
        if name.hasPrefix("/") { return fm.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let u = docs.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        if let web = Bundle.main.url(forResource: "Web", withExtension: nil) {
            let u = web.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let d = m.body as? [String: Any], let n = d["n"] as? String else { replyHandler(nil, nil); return }
        let a = d["a"]
        switch n {
        case "pbfSize":
            let p = (a as? [String: Any])?["p"] as? String ?? ""
            let size = resolve(p).flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber }
            replyHandler(size ?? 0, nil); return
        case "pbfRead":
            let x = a as? [String: Any] ?? [:]
            let p = x["p"] as? String ?? ""
            let off = (x["o"] as? NSNumber)?.uint64Value ?? 0
            let len = (x["l"] as? NSNumber)?.intValue ?? 0
            guard len > 0, let url = resolve(p), let fh = try? FileHandle(forReadingFrom: url) else { replyHandler("", nil); return }
            defer { try? fh.close() }
            try? fh.seek(toOffset: off)
            let data = (try? fh.read(upToCount: len)) ?? Data()
            replyHandler(data.base64EncodedString(), nil); return
        case "saveMap": if let s = a as? String { UserDefaults.standard.set(s, forKey: "gvmap_saved") }
        case "unsave": UserDefaults.standard.removeObject(forKey: "gvmap_saved")
        case "phoneWant": DispatchQueue.main.async { PhoneLocation.shared.start() }
        case "fs": DispatchQueue.main.async { self.vm?.mapFs = (a as? Bool) ?? false }
        case "boxRect":
            if let r = a as? [NSNumber], r.count == 4 {
                let rect = CGRect(x: r[0].doubleValue, y: r[1].doubleValue, width: r[2].doubleValue, height: r[3].doubleValue)
                DispatchQueue.main.async { self.vm?.mapWeb?.box = rect }
            }
        case "log": if let s = a as? String { GvLog.log("map: " + s) }
        default: break
        }
        replyHandler(nil, nil)
    }
}

struct MapPanel: UIViewRepresentable {
    let vm: ViewModel

    func makeUIView(context: Context) -> MapWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: MapHandler.shimJS(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addScriptMessageHandler(MapHandler(vm), contentWorld: .page, name: "GVMap")
        cfg.userContentController = ucc
        let wv = MapWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        if let page = Bundle.main.url(forResource: "gvmap", withExtension: "html", subdirectory: "Web") {
            wv.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        vm.mapWeb = wv
        return wv
    }

    func updateUIView(_ v: MapWebView, context: Context) {
        v.passAll = vm.mapSplit || vm.mapFs
    }
}
