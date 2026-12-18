import SwiftUI
import WebKit

/// iOS replacement for the APK's `RtmpCli.Bridge` (the `G` object that
/// rtmpc-panel.html talks to through addJavascriptInterface).
///
/// WKWebView message handlers are async, but the panel calls `G.info()` etc.
/// synchronously. So: getters read a cached state object (`window.__GS`) that
/// Swift refreshes twice a second, and setters post a message to Swift.
enum GShim {
    static let js = """
    (function(){
      var S = window.__GS = {
        info:"0|Off||0|0|0||0||0|0|", ver:"v0.1.12", source:"Source: None",
        video:"", cam:"", land:false, port:4321, portBtn:false, logOn:false,
        mapSlot:0, mapSplit:false, wmode:false, wstate:"off", wstat:"0|0|0", wbr:0
      };
      window.__setGS = function(o){ for (var k in o) S[k]=o[k]; };
      function post(n,a){ try{ window.webkit.messageHandlers.G.postMessage({n:n,a:(a===undefined?null:a)}); }catch(e){} }
      window.G = {
        info:function(){return S.info;}, ver:function(){return S.ver;},
        source:function(){return S.source;}, video:function(){return S.video;},
        cam:function(){return S.cam;}, isLand:function(){return !!S.land;},
        getPort:function(){return S.port;}, portBtn:function(){return !!S.portBtn;},
        logOn:function(){return !!S.logOn;}, mapSlot:function(){return S.mapSlot|0;},
        mapSplit:function(){return !!S.mapSplit;}, wmode:function(){return !!S.wmode;},
        wstate:function(){return S.wstate;}, wstat:function(){return S.wstat;},
        wbr:function(){return S.wbr|0;}, report:function(){return "Log unavailable";},
        toggle:function(){post('toggle');}, rescan:function(){post('rescan');},
        full:function(i){post('full',i);}, hideHead:function(){post('hideHead');},
        setPort:function(i){post('setPort',i);}, setPortBtn:function(){post('setPortBtn');},
        setWmode:function(b){post('setWmode',b);}, setBitrate:function(i){post('setBitrate',i);},
        wsetbr:function(i){post('wsetbr',i);}, wtoggle:function(){post('wtoggle');},
        qr:function(s){post('qr',s);}, donate:function(){post('donate');},
        checkUpd:function(){post('checkUpd');}, saveLog:function(){post('saveLog');},
        logActivated:function(){post('logActivated');}, mapToggle:function(){post('mapToggle');},
        mapOpen:function(){post('mapOpen');}
      };
    })();
    """
}

final class GHandler: NSObject, WKScriptMessageHandler {
    weak var vm: ViewModel?
    init(_ vm: ViewModel) { self.vm = vm }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let d = m.body as? [String: Any], let n = d["n"] as? String, let vm = vm else { return }
        switch n {
        case "full":     vm.full = ((d["a"] as? Int) ?? 0) == 1
        case "hideHead": vm.headHidden = true
        case "setPort":  if let p = d["a"] as? Int { UserDefaults.standard.set(p, forKey: "rport") }
        case "logActivated": UserDefaults.standard.set(true, forKey: "log")
        default: break   // RTMP / WebRTC / map actions are not ported yet
        }
    }
}

/// One of the three web views the APK stacks: #head, #radar, #lower.
struct WebPanel: UIViewRepresentable {
    let vm: ViewModel
    let mode: String

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: GShim.js, injectionTime: .atDocumentStart,
                                       forMainFrameOnly: true))
        ucc.add(GHandler(vm), name: "G")
        cfg.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.bounces = false
        wv.scrollView.showsVerticalScrollIndicator = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.isScrollEnabled = (mode == "lower")

        if let page = Bundle.main.url(forResource: "rtmpc-panel", withExtension: "html",
                                      subdirectory: "Web"),
           let url = URL(string: page.absoluteString + "#" + mode) {
            wv.loadFileURL(url, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        vm.register(wv)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
