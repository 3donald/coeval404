import UIKit
import WebKit
import AVFoundation

// COEVAL World as an iPhone app: the whole game (page, libraries, 3D files, images, sound)
// is inside the app, served to the web view from the bundle, so it runs with no connection.

let appScheme = "cw"
let appHost = "world"

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.backgroundColor = .black
        w.rootViewController = GameViewController()
        w.makeKeyAndVisible()
        window = w
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])   // sound plays with the silent switch on too
        application.isIdleTimerDisabled = true   // the screen stays on while playing
        return true
    }
}

/// Serves files of the bundled `web` folder at cw://world/…, with byte ranges for audio and video.
final class BundleSchemeHandler: NSObject, WKURLSchemeHandler {
    private let root: URL
    private var stopped = Set<ObjectIdentifier>()
    var onRequest: ((String) -> Void)?

    init(root: URL) { self.root = root.standardizedFileURL }

    private func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json"
        case "wasm": return "application/wasm"
        case "glb": return "model/gltf-binary"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "mp4": return "video/mp4"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        var path = url.path.removingPercentEncoding ?? url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        let file = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = (attrs[.size] as? NSNumber)?.intValue else {
            let r = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                                    headerFields: ["Content-Type": "text/plain", "Content-Length": "0"])!
            onRequest?("404 \(path)")
            task.didReceive(r); task.didReceive(Data()); task.didFinish()
            return
        }
        var headers = [
            "Content-Type": mime(file.pathExtension),
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache",
        ]
        var status = 200
        var start = 0
        var end = size - 1
        if let range = task.request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes="), size > 0 {
            let parts = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let a = parts.count > 0 ? Int(parts[0]) : nil
            let b = parts.count > 1 ? Int(parts[1]) : nil
            if let a = a {
                start = a
                if let b = b { end = min(b, size - 1) }
            } else if let b = b {            // "bytes=-N": the last N bytes
                start = max(0, size - b)
            }
            if start > end || start >= size {
                let r = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Range": "bytes */\(size)", "Content-Length": "0"])!
                task.didReceive(r); task.didReceive(Data()); task.didFinish()
                return
            }
            status = 206
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        let length = size == 0 ? 0 : end - start + 1
        headers["Content-Length"] = String(length)

        onRequest?("\(status) \(path) \(length)")
        let id = ObjectIdentifier(task)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var data = Data()
            if length > 0, let h = try? FileHandle(forReadingFrom: file) {
                try? h.seek(toOffset: UInt64(start))
                data = (try? h.read(upToCount: length)) ?? Data()
                try? h.close()
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.stopped.remove(id) != nil { return }   // the page dropped this request meanwhile
                let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                task.didReceive(r)
                task.didReceive(data)
                task.didFinish()
                self.running.remove(id)
            }
        }
        running.insert(id)
    }

    private var running = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        if running.remove(id) != nil { stopped.insert(id) }
    }
}

final class GameViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private var webView: WKWebView!
    private var handler: BundleSchemeHandler!
    private let home = URL(string: "\(appScheme)://\(appHost)/index.html")!
    private var logURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("log.txt") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        try? "".write(to: logURL, atomically: true, encoding: .utf8)

        let web = Bundle.main.resourceURL!.appendingPathComponent("web", isDirectory: true)
        handler = BundleSchemeHandler(root: web)

        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: appScheme)
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()   // keeps the chosen city and the custom avatar between launches

        // Page errors go to a small log file (used to check the build; nothing leaves the phone)
        let probe = """
        window.addEventListener('error', function (e) { try { webkit.messageHandlers.log.postMessage('error: ' + (e.message || '') + ' ' + (e.filename || (e.target && (e.target.src || e.target.href)) || '') + ':' + (e.lineno || '') + ' ' + (e.target && e.target.outerHTML ? e.target.outerHTML.slice(0, 160) : '')); } catch (x) {} }, true);
        window.addEventListener('unhandledrejection', function (e) { try { webkit.messageHandlers.log.postMessage('rejection: ' + (e.reason && (e.reason.stack || e.reason.message) || e.reason)); } catch (x) {} });
        """
        cfg.userContentController.addUserScript(WKUserScript(source: probe, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController.add(self, name: "log")

        // Build check only: `-autoenter` walks into the city by itself so a screenshot can be taken
        if CommandLine.arguments.contains("-autoenter") {
            handler.onRequest = { [weak self] line in self?.note(line) }
            let diag = """
            (function () { var L = function (m) { try { webkit.messageHandlers.log.postMessage(m); } catch (x) {} };
              L('importmap support: ' + (window.HTMLScriptElement && HTMLScriptElement.supports ? HTMLScriptElement.supports('importmap') : 'unknown') + ', secure: ' + window.isSecureContext + ', origin: ' + location.origin);
              try { var c = document.createElement('canvas'); L('webgl2: ' + !!c.getContext('webgl2') + ', webgl: ' + !!c.getContext('webgl')); } catch (e) { L('webgl check failed: ' + e); }
              fetch('./vendor/three/build/three.module.js').then(function (r) { L('fetch three: ' + r.status + ' ' + r.headers.get('content-type')); }).catch(function (e) { L('fetch three failed: ' + e); });
              ['./vendor/three/build/three.module.js', './vendor/three/examples/jsm/libs/meshopt_decoder.module.js'].forEach(function (u) {
                import(new URL(u, location.href).href).then(function (m) { L('import ok: ' + u + ' ' + Object.keys(m).length); }).catch(function (e) { L('import failed: ' + u + ' ' + e); }); });
              ['three', 'three/addons/loaders/GLTFLoader.js', 'three/addons/loaders/DRACOLoader.js', 'three/addons/utils/BufferGeometryUtils.js', 'three/addons/utils/SkeletonUtils.js', 'three-mesh-bvh'].forEach(function (u) {
                var s = document.createElement('script'); s.type = 'module';
                s.textContent = "import('" + u + "').then(function (m) { webkit.messageHandlers.log.postMessage('bare import ok: " + u + "'); }).catch(function (e) { webkit.messageHandlers.log.postMessage('bare import failed: " + u + " ' + e); });";
                document.head.appendChild(s); });
            })();
            """
            cfg.userContentController.addUserScript(WKUserScript(source: diag, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            let auto = """
            (function () { var n = 0; var t = setInterval(function () {
              var p = document.getElementById('pick'), b = document.getElementById('enter'), ti = document.getElementById('title');
              if (ti && ti.classList.contains('hidden')) { clearInterval(t); webkit.messageHandlers.log.postMessage('entered the city'); return; }
              if (p && p.classList.contains('ready') && b && n++ % 6 === 0) { webkit.messageHandlers.log.postMessage('menu ready'); b.click(); }
            }, 500); })();
            """
            cfg.userContentController.addUserScript(WKUserScript(source: auto, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }

        webView = WKWebView(frame: view.bounds, configuration: cfg)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        view.addSubview(webView)
        webView.load(URLRequest(url: home))
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) { note("\(message.body)") }

    private func note(_ text: String) {
        let line = text + "\n"
        NSLog("COEVALWORLD %@", line)
        if let h = try? FileHandle(forWritingTo: logURL) {
            _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close()
        }
    }

    // Pages of the game stay in the app; anything on the internet opens in Safari
    private func isLocal(_ url: URL) -> Bool { url.scheme == appScheme || url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" }

    private func openOutside(_ url: URL) {
        if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" { UIApplication.shared.open(url) }
    }

    private func showDocument(_ url: URL) {
        let vc = DocumentViewController(url: url, handler: handler)
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
        if isLocal(url) {
            if url.pathExtension.lowercased() == "pdf" { showDocument(url); decisionHandler(.cancel); return }
            decisionHandler(.allow); return
        }
        openOutside(url)
        decisionHandler(.cancel)
    }

    // Links that ask for a new window (target="_blank", window.open)
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if isLocal(url) {
                if url.pathExtension.lowercased() == "pdf" { showDocument(url) } else { webView.load(URLRequest(url: url)) }
            } else { openOutside(url) }
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.load(URLRequest(url: home)) }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }
}

/// The press kit, shown over the game with a Done button and a share button.
final class DocumentViewController: UIViewController {
    private let url: URL
    private let handler: BundleSchemeHandler
    init(url: URL, handler: BundleSchemeHandler) { self.url = url; self.handler = handler; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Press kit"
        view.backgroundColor = .black
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: appScheme)
        let w = WKWebView(frame: view.bounds, configuration: cfg)
        w.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(w)
        w.load(URLRequest(url: url))
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(close))
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .action, target: self, action: #selector(share))
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func share() {
        let path = url.path.removingPercentEncoding ?? url.path
        let file = Bundle.main.resourceURL!.appendingPathComponent("web").appendingPathComponent(String(path.dropFirst()))
        let s = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        s.popoverPresentationController?.barButtonItem = navigationItem.leftBarButtonItem
        present(s, animated: true)
    }
}
