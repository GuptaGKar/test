// The iPad app: the page in Resources draws everything, this gives it bluetooth, voices, alarms and notifications.
import SwiftUI
import WebKit
import UserNotifications

@main struct BudsApp: App {
    var body: some Scene {
        WindowGroup {
            Screen().ignoresSafeArea().onOpenURL { Core.shared.open($0) }
        }
    }
}

struct Screen: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { Core.shared.web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

final class Core: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate, UNUserNotificationCenterDelegate {
    static let shared = Core()
    private static let kept = ["saved", "active", "timer"]
    let web: WKWebView
    let link = Link()
    let voice = Voice()
    lazy var plan = Plan(voice: voice, link: link)
    private var loaded = false, wanted: String?

    static var background: Bool { (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []).contains("audio") }

    static func json(_ value: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), let s = String(data: d, encoding: .utf8) else { return "null" }
        return s.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private override init() {
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.userContentController.addUserScript(Core.start())
        web = WKWebView(frame: .zero, configuration: c)
        super.init()
        c.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "buds")
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.137, green: 0.153, blue: 0.192, alpha: 1)
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        UNUserNotificationCenter.current().delegate = self
        link.onEvent = { [weak self] e in self?.js("window.BudsEvent&&BudsEvent(\(Core.json(e)))") }
        if let page = Core.page() { web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent()) }
        else { web.loadHTMLString("<p style='font:20px sans-serif;padding:60px;color:white'>The app's page is missing. Download the app again.</p>", baseURL: nil) }
    }

    /// what the page starts with: everything it saved last time
    private static func start() -> WKUserScript {
        var store: [String: String] = [:]
        for k in kept { if let v = UserDefaults.standard.string(forKey: "buds." + k) { store[k] = v } }
        let all: [String: Any] = ["store": store, "background": background, "known": UserDefaults.standard.string(forKey: "buds.key") != nil, "system": UIDevice.current.systemName + " " + UIDevice.current.systemVersion]
        return WKUserScript(source: "window.BudsApp=" + json(all), injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    private static func page() -> URL? {
        #if SWIFT_PACKAGE
        if let u = Bundle.module.url(forResource: "index", withExtension: "html") { return u }
        #endif
        return Bundle.main.url(forResource: "index", withExtension: "html")
    }

    func js(_ code: String) { web.evaluateJavaScript(code, completionHandler: nil) }

    /// budscontrol://mode/Study, so the Shortcuts app can switch modes
    func open(_ url: URL) {
        guard url.host == "mode" else { return }
        wanted = String(url.path.dropFirst())
        if loaded { useWanted() }
    }
    private func useWanted() { if let w = wanted { wanted = nil; js("window.openMode&&openMode(\(Core.json(w)))") } }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; useWanted(); SelfTest.run(self) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let u = action.request.url, u.scheme == "https" { UIApplication.shared.open(u); decisionHandler(.cancel) } else { decisionHandler(.allow) }
    }
    /// ios sometimes ends the page's process in the background, load it again instead of showing an empty screen
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false
        link.drop()
        let c = webView.configuration.userContentController
        c.removeAllUserScripts()
        c.addUserScript(Core.start())
        webView.reload()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([]) }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage, replyHandler reply: @escaping (Any?, String?) -> Void) {
        guard let m = message.body as? [String: Any], let op = m["op"] as? String else { reply(nil, "bad message"); return }
        switch op {
        case "store":
            if let k = m["key"] as? String, Core.kept.contains(k), let v = m["value"] as? String { UserDefaults.standard.set(v, forKey: "buds." + k) }
            reply(true, nil)
        case "find": link.find(all: m["all"] as? Bool ?? false, asked: m["asked"] as? Bool ?? true) { name, error in reply(name, error) }
        case "connect": link.connect { error in reply(error == nil ? true : nil, error) }
        case "write": link.write((m["bytes"] as? [NSNumber] ?? []).map { $0.uint8Value }) { error in reply(error == nil ? true : nil, error) }
        case "drop": link.drop(); reply(true, nil)
        case "available": reply(link.available, nil)
        case "voice": voice.settings = m["settings"] as? [String: Any] ?? [:]; reply(true, nil)
        case "say": voice.play(m["text"] as? String ?? "", ring: m["ring"] as? Bool ?? false, seconds: (m["seconds"] as? NSNumber)?.doubleValue ?? 0); reply(true, nil)
        case "hush": voice.stop(); reply(true, nil)
        case "voices": reply(voice.list(), nil)
        case "plan": plan.set(m["events"] as? [[String: Any]] ?? [], keep: m["keep"] as? Bool ?? false); reply(true, nil)
        case "share": share(m["text"] as? String ?? "", file: m["file"] as? String); reply(true, nil)
        default: reply(nil, "unknown " + op)
        }
    }

    var top: UIViewController? {
        var v = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first { $0.isKeyWindow }?.rootViewController
        while let next = v?.presentedViewController { v = next }
        return v
    }

    func present(_ v: UIViewController) {
        guard let t = top else { return }
        if let p = v.popoverPresentationController { p.sourceView = t.view; p.sourceRect = CGRect(x: t.view.bounds.midX, y: t.view.bounds.midY, width: 1, height: 1); p.permittedArrowDirections = [] }
        t.present(v, animated: true)
    }

    private func share(_ text: String, file: String?) {
        var item: Any = text
        if let f = file, ["buds-backup.json"].contains(f) {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent(f)
            if (try? text.write(to: u, atomically: true, encoding: .utf8)) != nil { item = u }
        }
        present(UIActivityViewController(activityItems: [item], applicationActivities: nil))
    }
}

/// Only for the automatic build check: writes down whether each part answered.
enum SelfTest {
    static func run(_ core: Core) {
        guard ProcessInfo.processInfo.environment["BUDS_SELFTEST"] == "1" else { return }
        let code = "const v=await webkit.messageHandlers.buds.postMessage({op:'voices'});await webkit.messageHandlers.buds.postMessage({op:'store',key:'timer',value:'{}'});const t=Date.now()+2000;await webkit.messageHandlers.buds.postMessage({op:'plan',keep:true,events:[{at:t,text:'Test',ring:true,seconds:0,only:false}]});let find='';try{find=await webkit.messageHandlers.buds.postMessage({op:'find',all:false,asked:true})}catch(e){find='error '+e.message}return JSON.stringify({title:document.title,modes:document.querySelectorAll('.mode').length,tabs:document.querySelectorAll('#dock button').length,voices:v.length,find,phase:Native.snapshot().phase,width:innerWidth,errors:window.pageErrors||[]})"
        core.web.callAsyncJavaScript(code, arguments: [:], in: nil, in: .page) { r in
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                var out: String
                switch r { case .success(let v): out = "\(v)"; case .failure(let e): out = "FAILED \(e)" }
                out += "\nspoken \(core.voice.played), waiting \(core.plan.count), background \(Core.background)\n"
                if let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first { try? out.write(to: d.appendingPathComponent("selftest.txt"), atomically: true, encoding: .utf8) }
            }
        }
    }
}
