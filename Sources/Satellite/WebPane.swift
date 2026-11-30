import AppKit
import AVFoundation
import CEFKit

extension Notification.Name {
    static let webPaneStateChanged = Notification.Name("SatelliteWebPaneStateChanged")
}

/// Owns one web view (Chromium) and answers what it asks for so it behaves like a real browser tab: new windows,
/// alerts, uploads, downloads, permissions, client certificates. Everything runs on the main thread, where
/// Chromium's browser callbacks arrive.
@MainActor
final class WebPane: NSObject, WebViewUIDelegate {
    private(set) var name: String
    private(set) var homeURL: URL?
    /// Names this page for Satellite's local MCP server (`list_open_pages`, `read_page`) for as long as it's open.
    let pageID = String(UUID().uuidString.prefix(8)).lowercased()
    /// The saved page of a tab group this tab is (`GroupMember.id`); nil for an app's tab, or a tab a group's page
    /// opened that hasn't been kept in the group.
    var groupMemberID: String?
    var onClose: (() -> Void)?
    /// The tab group this pane belongs to, for panes of the apps rail.
    weak var tabHost: TabGroup?
    /// One of the assistants of the side panel (which pages are sent to, not from).
    var isAssistant = false

    /// What the tab bar shows: the page title, else the name we gave it.
    var tabTitle: String {
        guard didCreateView, let title = webView.title, !title.isEmpty, title != webView.url?.absoluteString else { return name }
        return title
    }

    /// For a page's new window: CEF creates the browser inside this view and loads the page itself.
    private let isPopup: Bool
    private var didStartLoading = false

    /// Every page web view that currently exists, so extension events can be delivered to them. Main thread only.
    nonisolated(unsafe) static let liveWebViews = NSHashTable<WebView>.weakObjects()

    private(set) var didCreateView = false

    private(set) lazy var webView: WebView = {
        didCreateView = true
        let view = WebView(userContentController: ExtensionManager.shared.userContentController, popup: isPopup)
        view.pane = self
        view.uiDelegate = self
        WebPane.liveWebViews.add(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    private var createdFindBar: FindBar?

    /// The find bar for this page, created the first time it is needed.
    var findBar: FindBar {
        if let createdFindBar { return createdFindBar }
        let bar = FindBar(webView: webView)
        createdFindBar = bar
        return bar
    }

    init(name: String, url: URL?, popup: Bool = false) {
        self.name = name
        self.homeURL = url
        self.isPopup = popup
        super.init()
    }

    func loadIfNeeded() {
        guard !didStartLoading, let homeURL else { return }
        didStartLoading = true
        webView.load(URLRequest(url: homeURL))
    }

    /// Goes back to the address this item started at.
    func goHome() {
        guard let homeURL else { return }
        didStartLoading = true
        webView.load(URLRequest(url: homeURL))
    }

    /// Applies a renamed or re-pointed sidebar item. A page that is already showing moves to the new address.
    func update(name: String, url: URL) {
        self.name = name
        guard url != homeURL else { return }
        homeURL = url
        if didStartLoading { webView.load(URLRequest(url: url)) }
    }

    /// Releases the web view of an item that was removed from the sidebar.
    func teardown() {
        guard didCreateView else { return }
        webView.uiDelegate = nil
        webView.close()
        webView.removeFromSuperview()
    }

    func reloadIfLoaded() {
        guard didStartLoading || isPopup else { return }
        webView.reload()
    }

    fileprivate func stateChanged() {
        NotificationCenter.default.post(name: .webPaneStateChanged, object: self)
    }

    // MARK: Navigation

    func webViewStateChanged(_ webView: WebView) { stateChanged() }

    func webViewDidCommit(_ webView: WebView) { applyStoredZoom() }

    func webViewDidFinish(_ webView: WebView) { createdFindBar?.pageDidChange() }

    func webView(_ webView: WebView, shouldNavigateTo url: URL, userGesture: Bool) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if !["http", "https", "about", "blob", "data", "file", "chrome-error", "devtools", WebRootSchemeHandler.scheme].contains(scheme) {
            // mailto:, tel:, slack:, etc. belong to other apps.
            if userGesture || webView.url == nil { NSWorkspace.shared.open(url) }
            return false
        }
        return true
    }

    func webView(_ webView: WebView, didFailWithCode code: Int, description: String, url: String) {
        // -3 is ERR_ABORTED: cancelled loads, downloads, a page replaced before it finished. Not failures.
        if code == -3 { return }
        // The server refused the certificate we sent (or wanted one and got none): don't send the same one again.
        // ERR_BAD_SSL_CLIENT_AUTH_CERT (-117), ERR_SSL_CLIENT_AUTH_CERT_NEEDED (-110).
        if [-110, -117].contains(code), let host = URL(string: url)?.host {
            ClientCertificateHandler.shared.certificateRejected(host: host)
        }
        let message = description.isEmpty ? "Error \(code)" : description.replacingOccurrences(of: "net::", with: "")
        let html = """
        <html><head><meta name="color-scheme" content="light dark"><title>Can\u{2019}t open this page</title>
        <style>body{font:15px -apple-system,system-ui;display:flex;height:100vh;margin:0;align-items:center;justify-content:center;text-align:center}
        div{max-width:420px}h2{font-weight:600}p{opacity:.7}a{color:LinkText}</style></head>
        <body><div><h2>Can\u{2019}t open this page</h2><p>\(Self.escape(message))</p>
        <p><a href="\(Self.escape(url))">Try again</a></p></div></body></html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    func webViewRenderProcessGone(_ webView: WebView) {
        webView.reload()
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: New windows

    func webView(_ webView: WebView, createWebViewFor request: SATPopupRequest) -> WebView? {
        guard let url = URL(string: request.url) ?? URL(string: "about:blank") else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        if !["http", "https", "about", "blob", "data", WebRootSchemeHandler.scheme].contains(scheme) {
            NSWorkspace.shared.open(url)
            return nil
        }
        // Cross-site links that ask for a new window go to the default browser.
        if request.userGesture, !request.isPopup, tabHost?.opensAllLinksInTabs != true,
           ["http", "https"].contains(scheme), !WebEnvironment.isInternal(url, from: webView.url) {
            NSWorkspace.shared.open(url)
            return nil
        }
        // Inside an app of the rail, a plain new window becomes a tab. Pages that ask for a specific size
        // (sign-in pop-ups and the like) keep their own small window.
        let asksForPopup = request.hasWidth || request.hasHeight
        if let tabHost, !asksForPopup {
            return tabHost.openPopupTab().webView
        }
        let popup = PopupWindowController(request: request)
        popup.show()
        return popup.pane.webView
    }

    /// Cmd-click and middle-click: a tab of its own, with no opener.
    func webView(_ webView: WebView, openInNewTab url: URL, inBackground: Bool) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        if let tabHost, tabHost.opensAllLinksInTabs || WebEnvironment.isInternal(url, from: webView.url) {
            tabHost.openTab(url: url, select: !inBackground)
        } else {
            NSWorkspace.shared.open(url)
        }
        return true
    }

    func webViewDidClose(_ webView: WebView) {
        onClose?()
    }

    // MARK: Dialogs

    func webView(_ webView: WebView, runJavaScriptDialog type: SATJSDialogType, message: String, defaultText: String,
                 origin: String, completion: @escaping (Bool, String?) -> Void) {
        let host = URL(string: origin)?.host ?? name
        switch type {
        case .alert:
            present(makeAlert(message, host: host, buttons: ["OK"]), in: webView) { _ in completion(true, nil) }
        case .confirm:
            present(makeAlert(message, host: host, buttons: ["OK", "Cancel"]), in: webView) { completion($0 == .alertFirstButtonReturn, nil) }
        default:
            let alert = makeAlert(message, host: host, buttons: ["OK", "Cancel"])
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            field.stringValue = defaultText
            alert.accessoryView = field
            present(alert, in: webView) { response in
                let ok = response == .alertFirstButtonReturn
                completion(ok, ok ? field.stringValue : nil)
            }
        }
    }

    func webView(_ webView: WebView, runBeforeUnloadWithMessage message: String, completion: @escaping (Bool) -> Void) {
        let alert = makeAlert("Changes you made may not be saved.", host: webView.url?.host ?? name, buttons: ["Leave", "Stay"])
        alert.messageText = "Leave this page?"
        present(alert, in: webView) { completion($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WebView, runOpenPanel mode: SATFileDialogMode, title: String, defaultPath: String,
                 acceptTypes: [String], completion: @escaping ([String]?) -> Void) {
        if mode == .save {
            let panel = NSSavePanel()
            if !defaultPath.isEmpty { panel.nameFieldStringValue = (defaultPath as NSString).lastPathComponent }
            let handler: (NSApplication.ModalResponse) -> Void = { completion($0 == .OK ? panel.url.map { [$0.path] } : nil) }
            if let window = webView.window { panel.beginSheetModal(for: window, completionHandler: handler) } else { panel.begin(completionHandler: handler) }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = mode != .openFolder
        panel.canChooseDirectories = mode == .openFolder
        panel.allowsMultipleSelection = mode == .openMultiple
        if !title.isEmpty { panel.message = title }
        let handler: (NSApplication.ModalResponse) -> Void = { completion($0 == .OK ? panel.urls.map(\.path) : nil) }
        if let window = webView.window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func makeAlert(_ message: String, host: String, buttons: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = host
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert
    }

    private func present(_ alert: NSAlert, in webView: WebView, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    // MARK: Permissions

    /// Microphone and camera (the softphone, calls, voice input). Satellite asks once per site and kind, like a
    /// browser, and remembers the answer; macOS asks for its own permission the first time on top of that.
    func webView(_ webView: WebView, requestMediaAccessFrom origin: String, audio: Bool, video: Bool, screen: Bool,
                 completion: @escaping (Bool) -> Void) {
        let kinds = [audio ? SitePermissions.Kind.microphone : nil, video ? .camera : nil, screen ? .screen : nil].compactMap { $0 }
        SitePermissions.shared.request(kinds, origin: origin, window: webView.window) { allowed in
            guard allowed else { return completion(false) }
            Self.requestSystemAccess(audio: audio, video: video) { completion($0) }
        }
    }

    func webView(_ webView: WebView, requestPermissions permissions: UInt32, from origin: String,
                 completion: @escaping (SATPermissionResult) -> Void) {
        let kinds = SitePermissions.Kind.kinds(in: permissions)
        guard !kinds.isEmpty else { return completion(.deny) }
        SitePermissions.shared.request(kinds, origin: origin, window: webView.window) { completion($0 ? .accept : .deny) }
    }

    /// macOS's own permission for the microphone and camera, which Chromium needs before it can open them.
    private static func requestSystemAccess(audio: Bool, video: Bool, completion: @escaping (Bool) -> Void) {
        // The checks' fake devices (WebEngine) need no system permission.
        if ProcessInfo.processInfo.environment["SATELLITE_FAKE_MEDIA"] != nil { return completion(true) }
        func ask(_ type: AVMediaType, _ next: @escaping (Bool) -> Void) {
            switch AVCaptureDevice.authorizationStatus(for: type) {
            case .authorized: next(true)
            case .notDetermined: AVCaptureDevice.requestAccess(for: type) { granted in DispatchQueue.main.async { next(granted) } }
            default: next(false)
            }
        }
        let afterAudio: (Bool) -> Void = { audioOK in
            guard audioOK else { return completion(false) }
            if video { ask(.video, completion) } else { completion(true) }
        }
        if audio { ask(.audio, afterAudio) } else { afterAudio(true) }
    }

    // MARK: Client certificates

    func webView(_ webView: WebView, selectClientCertificateFor host: String, certificates: [Data],
                 completion: @escaping (Int) -> Void) {
        ClientCertificateHandler.shared.select(host: host, offered: certificates, window: webView.window, completion: completion)
    }

    // MARK: Context menu

    func webView(_ webView: WebView, runContextMenu request: SATContextMenuRequest, completion: @escaping (Int) -> Void) {
        PageContextMenu.show(request, in: webView, pane: self, completion: completion)
    }

    // MARK: Downloads

    private var downloadDestinations: Set<String> = []

    func webView(_ webView: WebView, destinationForDownload suggestedName: String, url: String) -> String? {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let safeName = (suggestedName as NSString).lastPathComponent
        let destination = Self.uniqueURL(in: downloads, filename: safeName.isEmpty ? "download" : safeName)
        downloadDestinations.insert(destination.path)
        return destination.path
    }

    func webView(_ webView: WebView, downloadFinished path: String, success: Bool) {
        guard downloadDestinations.remove(path) != nil else { return }
        if success {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            NSLog("Satellite: download failed: \(path)")
        }
    }

    private static func uniqueURL(in directory: URL, filename: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(filename)
        let base = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(name)
            n += 1
        }
        return candidate
    }
}

/// A window for script-opened popups (OAuth sign-in, Salesforce record windows).
final class PopupWindowController: NSWindowController, NSWindowDelegate {
    private static var open: [PopupWindowController] = []
    let pane: WebPane

    init(request: SATPopupRequest) {
        pane = WebPane(name: "Popup", url: nil, popup: true)
        let width = request.hasWidth ? request.width : 520
        let height = request.hasHeight ? request.height : 680
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(width, 320), height: max(height, 240)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane.webView
        pane.webView.translatesAutoresizingMaskIntoConstraints = true
        pane.webView.autoresizingMask = [.width, .height]
        super.init(window: window)
        window.delegate = self
        pane.onClose = { [weak self] in self?.window?.close() }
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func show() {
        Self.open.append(self)
        showWindow(nil)
    }

    func windowWillClose(_ notification: Notification) {
        pane.teardown()
        Self.open.removeAll { $0 === self }
    }
}
