import UIKit
import WebKit
import Network

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

final class WebViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private static let bridgeName = "dctm"
    private static let primaryPort: UInt16 = 46821
    private static let inkBlue = UIColor(red: 78.0 / 255.0, green: 105.0 / 255.0, blue: 154.0 / 255.0, alpha: 1.0)

    private var webView: WKWebView!
    private var server: LocalHTTPServer!
    private var hotManager: WebHotUpdateManager!
    private var pdfStore: PdfStore!
    private var networkMonitor: NWPathMonitor?
    private let bridgeQueue = DispatchQueue(label: "org.gipsythesheller.dctm.bridge", qos: .userInitiated)

    private var currentNetworkType = "unknown"
    private var currentPort: UInt16 = 0
    private var portAttempt = 0
    private var pageLoaded = false
    private var isActive = false
    private var observingLifecycle = false

    override var preferredStatusBarStyle: UIStatusBarStyle {
        .lightContent
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        server?.stop()
        networkMonitor?.cancel()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        let fm = FileManager.default
        let appSupport = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.1"
        let buildString = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let build = Int(buildString) ?? 1

        hotManager = WebHotUpdateManager(filesRoot: appSupport, appVersion: version, appVersionCode: build)
        pdfStore = PdfStore(baseDir: appSupport)
        startNetworkMonitor()
        installLifecycleObservers()
        NotificationCenter.default.addObserver(self, selector: #selector(handleOpenPDFNotification(_:)), name: .dctmOpenPDFURL, object: nil)

        let configuration = makeWebConfiguration(appVersion: version)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        webView.scrollView.keyboardDismissMode = .interactive
        webView.allowsBackForwardNavigationGestures = true
        self.webView = webView

        let statusBarBackground = UIView()
        statusBarBackground.translatesAutoresizingMaskIntoConstraints = false
        statusBarBackground.backgroundColor = Self.inkBlue
        view.addSubview(statusBarBackground)
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            statusBarBackground.topAnchor.constraint(equalTo: view.topAnchor),
            statusBarBackground.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBarBackground.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBarBackground.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),

            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])

        hotManager.onStatusChange = { [weak self] json in
            DispatchQueue.main.async {
                self?.pushHotStatus(json)
            }
        }

        server = LocalHTTPServer { [weak self] path in
            self?.resolveFile(path: path)
        }
        server.onReady = { [weak self] port in
            guard let self = self else { return }
            self.currentPort = port
            guard let url = URL(string: "http://127.0.0.1:\(port)/dctm/index.html") else { return }
            self.webView.load(URLRequest(url: url))
        }
        server.onFailure = { [weak self] message in
            guard let self = self else { return }
            if self.portAttempt < 8 {
                self.portAttempt += 1
                let nextPort = Self.primaryPort + UInt16(self.portAttempt)
                self.server.start(port: nextPort)
            } else {
                self.showFatalError("本地页面服务启动失败：\(message)")
            }
        }
        server.start(port: Self.primaryPort)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isActive = true
        notifyWeb("onForeground")
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isActive = false
    }

    // MARK: - Configuration / bridge shim

    private func makeWebConfiguration(appVersion: String) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let controller = configuration.userContentController
        controller.add(WeakScriptMessageHandler(target: self), name: Self.bridgeName)
        let shim = Self.bridgeShimScript(
            appVersion: appVersion,
            networkType: currentNetworkType,
            hotStatus: hotManager.statusJSONString()
        )
        controller.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        return configuration
    }

    private static func bridgeShimScript(appVersion: String, networkType: String, hotStatus: String) -> String {
        let appVersionLiteral = jsStringLiteral(appVersion)
        let networkLiteral = jsStringLiteral(networkType)
        let hotStatusLiteral = jsStringLiteral(hotStatus)
        return """
        (function () {
          if (window.DctmAndroid && typeof window.DctmAndroid.isNativeApp === 'function') { return; }
          var pending = {};
          var nextId = 1;
          function send(method, args) {
            return new Promise(function (resolve, reject) {
              var id = nextId++;
              pending[id] = { resolve: resolve, reject: reject };
              try {
                window.webkit.messageHandlers.dctm.postMessage({ id: id, method: method, args: args || [] });
              } catch (e) {
                delete pending[id];
                reject(e);
              }
            });
          }
          window.__dctmBridgeResolve = function (id, ok, result, statusJson) {
            var p = pending[id];
            if (!p) { return; }
            delete pending[id];
            if (typeof statusJson === 'string' && statusJson) {
              window.__dctmHotStatusJson = statusJson;
            }
            if (ok) { p.resolve(result); } else { p.reject(new Error(result || 'native error')); }
          };
          window.__dctmNetworkType = \(networkLiteral);
          window.__dctmAppVersion = \(appVersionLiteral);
          window.__dctmHotStatusJson = \(hotStatusLiteral);
          window.DctmAndroid = {
            isNativeApp: function () { return true; },
            getAppVersion: function () { return window.__dctmAppVersion || ''; },
            getNetworkType: function () { return window.__dctmNetworkType || 'unknown'; },
            getHotUpdateStatus: function () { return window.__dctmHotStatusJson || '{}'; },
            startHotUpdateCheck: function () { return send('startHotUpdateCheck', []); },
            resetHotUpdate: function () { return send('resetHotUpdate', []); },
            shareJson: function (filename, json) { return send('shareJson', [filename, json]); },
            listPdfs: function () { return send('listPdfs', []); },
            importPdfBase64: function (name, base64) { return send('importPdfBase64', [name, base64]); },
            readPdfBase64: function (id) { return send('readPdfBase64', [id]); },
            deletePdf: function (id) { return send('deletePdf', [id]); },
            renamePdf: function (id, title) { return send('renamePdf', [id, title]); },
            consumePendingOpenPdf: function () { return send('consumePendingOpenPdf', []); }
          };
        })();
        """
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              var wrapped = String(data: data, encoding: .utf8),
              wrapped.hasPrefix("["), wrapped.hasSuffix("]") else {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
            return "\"\(escaped)\""
        }
        wrapped.removeFirst()
        wrapped.removeLast()
        return wrapped.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func jsValueLiteral(_ value: Any) -> String {
        if value is NSNull { return "null" }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              var wrapped = String(data: data, encoding: .utf8),
              wrapped.hasPrefix("["), wrapped.hasSuffix("]") else {
            return "null"
        }
        wrapped.removeFirst()
        wrapped.removeLast()
        return wrapped.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private func resolveFile(path: String) -> URL? {
        if let hot = hotManager.findHotFile(path) {
            return hot
        }
        return WebAssets.resolve(path)
    }

    // MARK: - Bridge message handling

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.bridgeName,
              let body = message.body as? [String: Any] else { return }
        let id = (body["id"] as? NSNumber)?.intValue ?? 0
        let method = (body["method"] as? String) ?? ""
        let args = (body["args"] as? [Any]) ?? []
        bridgeQueue.async { [weak self] in
            self?.handleBridgeMessage(id: id, method: method, args: args)
        }
    }

    private func handleBridgeMessage(id: Int, method: String, args: [Any]) {
        switch method {
        case "startHotUpdateCheck":
            let started = hotManager.startCheck()
            let status = hotManager.statusJSONString()
            sendBridgeResult(id: id, ok: true, result: started, statusJson: status)
        case "resetHotUpdate":
            let ok = hotManager.reset()
            let status = hotManager.statusJSONString()
            sendBridgeResult(id: id, ok: true, result: ok, statusJson: status)
        case "shareJson":
            let filename = (args.first as? String) ?? "dctm-overlay.json"
            let content = args.count > 1 ? ((args[1] as? String) ?? "") : ""
            let ok = shareJsonFile(filename: filename, json: content)
            sendBridgeResult(id: id, ok: true, result: ok)
        case "listPdfs":
            sendBridgeResult(id: id, ok: true, result: pdfStore.listPdfsJSON())
        case "importPdfBase64":
            let name = (args.first as? String) ?? "document.pdf"
            let base64 = args.count > 1 ? ((args[1] as? String) ?? "") : ""
            sendBridgeResult(id: id, ok: true, result: pdfStore.importPdfBase64(name: name, base64: base64))
        case "readPdfBase64":
            let pdfId = (args.first as? String) ?? ""
            sendBridgeResult(id: id, ok: true, result: pdfStore.readPdfBase64(id: pdfId))
        case "deletePdf":
            let pdfId = (args.first as? String) ?? ""
            sendBridgeResult(id: id, ok: true, result: pdfStore.deletePdf(id: pdfId))
        case "renamePdf":
            let pdfId = (args.first as? String) ?? ""
            let title = args.count > 1 ? ((args[1] as? String) ?? "") : ""
            sendBridgeResult(id: id, ok: true, result: pdfStore.renamePdf(id: pdfId, title: title))
        case "consumePendingOpenPdf":
            sendBridgeResult(id: id, ok: true, result: pdfStore.consumePendingOpenPdf())
        default:
            sendBridgeResult(id: id, ok: false, result: "unknown bridge method: \(method)")
        }
    }

    private func sendBridgeResult(id: Int, ok: Bool, result: Any?, statusJson: String? = nil) {
        let resultLiteral = Self.jsValueLiteral(result ?? NSNull())
        let statusLiteral = statusJson.map { Self.jsStringLiteral($0) } ?? "null"
        let okLiteral = ok ? "true" : "false"
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let webView = self.webView else { return }
            let js = "window.__dctmBridgeResolve && window.__dctmBridgeResolve(\(id), \(okLiteral), \(resultLiteral), \(statusLiteral));"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func pushHotStatus(_ json: String) {
        guard let webView = webView else { return }
        let literal = Self.jsStringLiteral(json)
        webView.evaluateJavaScript("window.__dctmHotStatusJson = \(literal);", completionHandler: nil)
    }

    private func pushNetworkType(_ type: String) {
        guard let webView = webView else { return }
        let literal = Self.jsStringLiteral(type)
        webView.evaluateJavaScript("window.__dctmNetworkType = \(literal);", completionHandler: nil)
    }

    private func notifyWeb(_ method: String) {
        guard isActive, pageLoaded, let webView = webView else { return }
        let js = """
        (function(){
          var o = window.DctmOffline;
          if (o && typeof o.\(method) === 'function') { o.\(method)(); }
          var h = window.DctmHotUpdate;
          if (h && typeof h.\(method) === 'function') { h.\(method)(); }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Share / PDF opening

    private func shareJsonFile(filename: String, json: String) -> Bool {
        let fm = FileManager.default
        guard let cacheRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return false }
        let shareDir = cacheRoot.appendingPathComponent("share", isDirectory: true)
        do {
            try fm.createDirectory(at: shareDir, withIntermediateDirectories: true)
        } catch {
            return false
        }
        var safeName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        safeName = safeName.replacingOccurrences(of: "[\\\\/:*?\"<>|]+", with: "_", options: .regularExpression)
        if safeName.isEmpty { safeName = "dctm-overlay.json" }
        if safeName.count > 90 { safeName = String(safeName.prefix(90)) }
        let fileURL = shareDir.appendingPathComponent(safeName)
        do {
            try Data(json.utf8).write(to: fileURL, options: .atomic)
        } catch {
            return false
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
            if let popover = activity.popoverPresentationController {
                popover.sourceView = self.view
                popover.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.maxY - 80, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            self.present(activity, animated: true, completion: nil)
        }
        return true
    }

    @objc private func handleOpenPDFNotification(_ note: Notification) {
        let url = (note.object as? URL) ?? consumePendingOpenURL()
        _ = consumePendingOpenURL()
        if let url = url {
            importOpenedPDF(url)
        }
    }

    private func consumePendingOpenURL() -> URL? {
        guard let delegate = UIApplication.shared.delegate as? AppDelegate else { return nil }
        return delegate.consumePendingOpenURL()
    }

    private func importOpenedPDF(_ url: URL) {
        guard let raw = pdfStore.importFile(at: url),
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else {
            return
        }
        pdfStore.setPendingOpen(id: id)
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.pageLoaded else { return }
            self.webView.evaluateJavaScript("window.dctmOnPdfOpened && window.dctmOnPdfOpened();", completionHandler: nil)
        }
    }

    // MARK: - Networking / lifecycle

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let type: String
            if path.status != .satisfied {
                type = "none"
            } else if path.usesInterfaceType(.wifi) {
                type = "wifi"
            } else if path.usesInterfaceType(.wiredEthernet) {
                type = "ethernet"
            } else if path.usesInterfaceType(.cellular) {
                type = "cellular"
            } else {
                type = "other"
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let changed = type != self.currentNetworkType
                self.currentNetworkType = type
                if self.pageLoaded {
                    self.pushNetworkType(type)
                    if changed && self.isActive {
                        self.notifyWeb("onNetworkChange")
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.gipsythesheller.dctm.network"))
        networkMonitor = monitor
    }

    private func installLifecycleObservers() {
        guard !observingLifecycle else { return }
        observingLifecycle = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
    }

    @objc private func appDidBecomeActive() {
        guard isViewLoaded, view.window != nil else { return }
        isActive = true
        notifyWeb("onForeground")
    }

    @objc private func appWillResignActive() {
        isActive = false
    }

    private func showFatalError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let label = UILabel()
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .darkGray
            label.font = UIFont.systemFont(ofSize: 15)
            label.text = message
            label.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerYAnchor.constraint(equalTo: self.view.centerYAnchor),
                label.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 24),
                label.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -24)
            ])
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        pushNetworkType(currentNetworkType)
        if let url = consumePendingOpenURL() {
            importOpenedPDF(url)
        } else if pdfStore.hasPendingOpen() {
            webView.evaluateJavaScript("window.dctmOnPdfOpened && window.dctmOnPdfOpened();", completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if scheme == "http" || scheme == "https" {
            if host == "127.0.0.1" || host == "localhost" {
                decisionHandler(.allow)
                return
            }
            if isMainFrame {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }
        if scheme == "mailto" || scheme == "tel" {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel)
            return
        }
        if scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            let host = url.host?.lowercased() ?? ""
            if (url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https") && (host == "127.0.0.1" || host == "localhost") {
                webView.load(URLRequest(url: url))
            } else {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
        return nil
    }

    // MARK: - WKUIDelegate (JS dialogs)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
            self.present(alert, animated: true, completion: nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            self.present(alert, animated: true, completion: nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        DispatchQueue.main.async {
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { field in
                field.text = defaultText
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text ?? defaultText)
            })
            self.present(alert, animated: true, completion: nil)
        }
    }
}
