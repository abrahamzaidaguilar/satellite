import AppKit
import CEFKit

// Satellite's web engine: Chromium, through the Chromium Embedded Framework (CEFKit). This file gives the rest of
// the app the handful of things it used from WebKit, under similar names:
//
// - `WebView`, one browser (a page and its frames), in a view;
// - `ContentWorld`, a JavaScript world: the page's own, or an isolated one pages can't see into;
// - `UserScript` and `UserContentController`, scripts injected into every document, and message handlers a script
//   can call (`window.__satelliteHandlers.<name>.postMessage(body)`, which returns a promise of the reply);
// - `FrameInfo`, a frame of a page, which code can be run in (`callAsyncJavaScript`, `evaluateJavaScript`).
//
// All of it runs over the Chrome DevTools Protocol (CDP), spoken to the browser in-process (no port is opened).
// Frames of other sites run in their own processes; each is a CDP "session" of its own, found with auto-attach,
// and given the same scripts and handlers before it runs any code. Everything happens on the main thread.

// MARK: - Worlds, scripts, handlers

/// A JavaScript world. `.page` is the page's own; any other is isolated: it sees the same DOM, but none of the
/// page's variables, and the page can't see its own.
struct ContentWorld: Hashable {
    let name: String
    static let page = ContentWorld(name: "")
    static func world(name: String) -> ContentWorld { ContentWorld(name: name) }
    var isPage: Bool { name.isEmpty }
}

struct UserScript {
    enum InjectionTime {
        /// Before the page's own scripts.
        case atDocumentStart
        /// Once the document is parsed (DOMContentLoaded).
        case atDocumentEnd
    }

    let source: String
    let injectionTime: InjectionTime
    let forMainFrameOnly: Bool
    let world: ContentWorld

    init(source: String, injectionTime: InjectionTime, forMainFrameOnly: Bool, in world: ContentWorld) {
        self.source = source
        self.injectionTime = injectionTime
        self.forMainFrameOnly = forMainFrameOnly
        self.world = world
    }

    /// The script as registered with the browser: limited to the top frame and delayed to the end of parsing
    /// as asked.
    var registeredSource: String {
        var body = source
        if injectionTime == .atDocumentEnd {
            body = """
            (function () {
              const __satelliteRun = function () {
            \(body)
              };
              if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', __satelliteRun, { once: true });
              else __satelliteRun();
            })();
            """
        }
        if forMainFrameOnly { body = "if (window.top === window) {\n\(body)\n}" }
        return body
    }
}

/// A page's origin, as the browser reports it for the frame (never what the page claims).
struct SecurityOrigin {
    let `protocol`: String
    let host: String
    /// 0 for the scheme's default port.
    let port: Int

    init(_ origin: String) {
        let url = URL(string: origin)
        `protocol` = url?.scheme?.lowercased() ?? ""
        host = url?.host?.lowercased() ?? ""
        port = url?.port ?? 0
    }
}

/// A frame of a page. Frames keep their identity across navigations (also when they move to another process), so
/// a `FrameInfo` stays usable until the frame itself goes away.
final class FrameInfo {
    private(set) weak var webView: WebView?
    let frameID: String
    let isMainFrame: Bool
    let url: URL?
    let securityOrigin: SecurityOrigin

    init(webView: WebView, frameID: String, isMainFrame: Bool, url: URL?, securityOrigin: SecurityOrigin) {
        self.webView = webView
        self.frameID = frameID
        self.isMainFrame = isMainFrame
        self.url = url
        self.securityOrigin = securityOrigin
    }
}

struct ScriptMessage {
    let name: String
    let body: Any
    let frameInfo: FrameInfo
    let world: ContentWorld
    var webView: WebView? { frameInfo.webView }
}

protocol ScriptMessageHandler: AnyObject {
    func userContentController(_ userContentController: UserContentController, didReceive message: ScriptMessage)
}

protocol ScriptMessageHandlerWithReply: AnyObject {
    /// Call `replyHandler` once, with a JSON value (or nil) or an error message, which rejects the page's promise.
    func userContentController(_ userContentController: UserContentController, didReceive message: ScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void)
}

/// The scripts and message handlers of a set of web views. Changing them reaches every view using this
/// controller, for the documents they load next (like WebKit, a document already showing keeps what it had).
final class UserContentController {
    struct Handler {
        let name: String
        let world: ContentWorld
        /// The global function the browser installs in the world, which the world's shim hides from pages.
        let binding: String
        let plain: ScriptMessageHandler?
        let withReply: ScriptMessageHandlerWithReply?
    }

    static let changed = Notification.Name("SatelliteUserContentChanged")

    private(set) var userScripts: [UserScript] = []
    private(set) var handlers: [Handler] = []
    private var changeScheduled = false

    func addUserScript(_ script: UserScript) {
        userScripts.append(script)
        scheduleChange()
    }

    func removeAllUserScripts() {
        userScripts.removeAll()
        scheduleChange()
    }

    func add(_ handler: ScriptMessageHandler, contentWorld world: ContentWorld, name: String) {
        removeScriptMessageHandler(forName: name, contentWorld: world)
        handlers.append(Handler(name: name, world: world, binding: Self.bindingName(world: world, name: name), plain: handler, withReply: nil))
        scheduleChange()
    }

    func addScriptMessageHandler(_ handler: ScriptMessageHandlerWithReply, contentWorld world: ContentWorld, name: String) {
        removeScriptMessageHandler(forName: name, contentWorld: world)
        handlers.append(Handler(name: name, world: world, binding: Self.bindingName(world: world, name: name), plain: nil, withReply: handler))
        scheduleChange()
    }

    func removeScriptMessageHandler(forName name: String, contentWorld world: ContentWorld) {
        handlers.removeAll { $0.name == name && $0.world == world }
        scheduleChange()
    }

    func removeAllScriptMessageHandlers(from world: ContentWorld) {
        handlers.removeAll { $0.world == world }
        scheduleChange()
    }

    func handler(binding: String) -> Handler? { handlers.first { $0.binding == binding } }

    /// Every world that has scripts or handlers, page world first.
    var worlds: [ContentWorld] {
        var seen: [ContentWorld] = []
        for world in handlers.map(\.world) + userScripts.map(\.world) where !seen.contains(world) { seen.append(world) }
        return seen.sorted { $0.isPage && !$1.isPage }
    }

    /// Changes come in bursts (an extension reload replaces everything), so views update once, afterwards.
    private func scheduleChange() {
        guard !changeScheduled else { return }
        changeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.changeScheduled = false
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }

    /// The name a binding has in the browser: unique per world and handler (one browser-wide namespace).
    private static func bindingName(world: ContentWorld, name: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in "\(world.name)\u{0}\(name)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return "__satb_" + String(hash, radix: 36)
    }

    /// The name of the (hidden) function each world answers replies through. Random per launch.
    static let replyFunction = "__satr_" + String(UInt64.random(in: 0...UInt64.max), radix: 36)

    /// The script that runs first in `world`: turns the browser's bindings into `__satelliteHandlers` (and, in an
    /// isolated world, the `webkit.messageHandlers` scripts written for WebKit expect), and removes the bindings
    /// themselves from the global object, so the page can't call them behind the shim's back.
    func shim(for world: ContentWorld) -> String {
        let list = handlers.filter { $0.world == world }.map { [$0.name, $0.binding] }
        let json = (try? JSONSerialization.data(withJSONObject: list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return """
        (function () {
          if (Object.prototype.hasOwnProperty.call(globalThis, '\(Self.replyFunction)')) return;
          const pending = new Map();
          let next = 1;
          const handlers = Object.create(null);
          for (const [name, binding] of \(json)) {
            const send = globalThis[binding];
            if (typeof send !== 'function') continue;
            try { delete globalThis[binding]; } catch (e) {}
            handlers[name] = Object.freeze({
              postMessage(body) {
                const id = next++;
                return new Promise((resolve, reject) => {
                  pending.set(id, { resolve, reject });
                  let text;
                  try { text = JSON.stringify({ id, body: body === undefined ? null : body }); }
                  catch (error) { pending.delete(id); reject(error); return; }
                  send(text);
                });
              },
            });
          }
          Object.defineProperty(globalThis, '\(Self.replyFunction)', {
            value: function (id, ok, value) {
              const entry = pending.get(id);
              if (!entry) return;
              pending.delete(id);
              if (ok) entry.resolve(value); else entry.reject(new Error(String(value)));
            },
          });
          Object.defineProperty(globalThis, '__satelliteHandlers', { value: Object.freeze(handlers) });
          \(world.isPage ? "" : "globalThis.webkit = Object.freeze({ messageHandlers: globalThis.__satelliteHandlers });")
        })();
        """
    }
}

struct JavaScriptError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Engine

enum WebEngine {
    /// Starts Chromium. Call once, before any web view, with the application object already created.
    static func start() -> Bool {
        // Resolved: CEF compares the profile path with the root by text, and /tmp, say, is a symlink to /private/tmp.
        // A mismatch silently keeps everything in memory (sign-ins lost on quit).
        let unresolved = AppPaths.support.appendingPathComponent("Chromium", isDirectory: true)
        try? FileManager.default.createDirectory(at: unresolved, withIntermediateDirectories: true)
        // realpath, not resolvingSymlinksInPath: Foundation turns /private/tmp back into /tmp, Chromium doesn't.
        let cache = realpath(unresolved.path, nil).map { pointer -> URL in
            defer { free(pointer) }
            return URL(fileURLWithPath: String(cString: pointer), isDirectory: true)
        } ?? unresolved
        var switches: [String: String] = [
            // Media plays without a click first (calls ring, assistants read answers aloud), as before.
            "autoplay-policy": "no-user-gesture-required",
        ]
        // For the checks in Tests/: a fake microphone and camera, so capture can be checked without hardware and
        // without macOS's permission prompt. Never set in the app.
        if ProcessInfo.processInfo.environment["SATELLITE_FAKE_MEDIA"] != nil {
            switches["use-fake-device-for-media-stream"] = ""
        }
        let ok = SATCEF.start(withCachePath: cache.path, logPath: cache.appendingPathComponent("chromium.log").path, switches: switches)
        if ok { SATCEF.setSchemeHandler(WebRootSchemeHandler.shared) }
        return ok
    }

    /// For the checks in Tests/: starts the engine, or ends the process saying why. The checks pump the run loop
    /// themselves (`RunLoop.main.run`) instead of running Chromium's message loop, which leaves some of the
    /// engine's work undone (DevTools answers, for one), so a timer does that work while they run.
    static func startForChecks() {
        guard start() else {
            FileHandle.standardError.write(Data("FAIL: the web engine didn't start (run through scripts/test-lib.sh's bundle)\n".utf8))
            exit(1)
        }
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in SATCEF.doMessageLoopWork() }
        RunLoop.main.add(timer, forMode: .common)
    }
}

// MARK: - Web view

/// One browser: a page with its frames, its history and its scripts. Its view goes wherever the page should show.
final class WebView: NSView {
    weak var pane: WebPane?
    let userContentController: UserContentController
    let browser: SATBrowserView

    /// Every web view that exists, for extension events and reloads.
    static let all = NSHashTable<WebView>.weakObjects()

    /// Nil until something was asked to load (the browser starts on a blank page of its own).
    var url: URL? {
        guard didRequestLoad, let text = browser.url, !text.isEmpty else { return nil }
        return URL(string: text)
    }
    var title: String? { browser.title }
    var isLoading: Bool { browser.isLoading || pendingLoad != nil }
    var canGoBack: Bool { browser.canGoBack }
    var canGoForward: Bool { browser.canGoForward }

    /// The zoom factor (1 is 100%). Chromium counts zoom in steps of 20%: factor = 1.2^level.
    var pageZoom: CGFloat {
        get { CGFloat(pow(1.2, browser.zoomLevel)) }
        set { browser.zoomLevel = log(Double(max(newValue, 0.1))) / log(1.2) }
    }

    /// Keeps nothing on disk and shares no cookies with the other web views.
    let isEphemeral: Bool
    /// Filled by CEF as a page's new window (window.open, target=_blank) rather than loaded by Satellite.
    let isPopup: Bool
    /// The page-level events (dialogs, new windows, permissions...). Without one, they are refused.
    weak var uiDelegate: WebViewUIDelegate?

    init(userContentController: UserContentController, ephemeral: Bool = false, popup: Bool = false) {
        self.userContentController = userContentController
        isEphemeral = ephemeral
        isPopup = popup
        didRequestLoad = popup
        browser = SATBrowserView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), ephemeral: ephemeral)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        browser.delegate = self
        browser.autoresizingMask = [.width, .height]
        browser.frame = bounds
        addSubview(browser)
        Self.all.add(self)
        NotificationCenter.default.addObserver(self, selector: #selector(contentChanged(_:)), name: UserContentController.changed, object: userContentController)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        // The page's own view takes the keys.
        DispatchQueue.main.async { [weak self] in self?.browser.focusPage() }
        return true
    }

    // MARK: Navigation

    /// A navigation asked for before the page's scripts were in place; it starts once they are.
    private var pendingLoad: (() -> Void)?
    private(set) var isReady = false
    private var didRequestLoad: Bool

    func load(_ request: URLRequest) {
        guard let url = request.url else { return }
        didRequestLoad = true
        whenReady { [weak self] in self?.browser.loadURL(url.absoluteString) }
    }

    /// Shows `html` as the page at `baseURL` (or as a blank page when there is none).
    func loadHTMLString(_ html: String, baseURL: URL?) {
        didRequestLoad = true
        whenReady { [weak self] in
            guard let self else { return }
            if let baseURL, ["http", "https"].contains(baseURL.scheme?.lowercased() ?? "") {
                self.browser.loadHTML(html, baseURL: baseURL.absoluteString)
            } else {
                var allowed = CharacterSet.alphanumerics
                allowed.insert(charactersIn: "-._~ ")
                let encoded = html.addingPercentEncoding(withAllowedCharacters: allowed)?.replacingOccurrences(of: " ", with: "%20") ?? ""
                self.browser.loadURL("data:text/html;charset=utf-8," + encoded)
            }
        }
    }

    func goBack() { browser.goBack() }
    func goForward() { browser.goForward() }
    func reload() { browser.reload() }
    func reloadFromOrigin() { browser.reloadIgnoringCache() }
    func stopLoading() { pendingLoad = nil; browser.stopLoading() }

    private func whenReady(_ action: @escaping () -> Void) {
        if !browser.hasBrowser { browser.createBrowser() }
        if isReady { action() } else { pendingLoad = action }
    }

    /// Closes the browser for good.
    func close() {
        pendingLoad = nil
        browser.closeBrowser()
        NotificationCenter.default.removeObserver(self)
    }

    /// Edit > Paste and Match Style sends the selector text views use; Chromium's view answers another one.
    @objc func pasteAsPlainText(_ sender: Any?) {
        NSApp.sendAction(Selector(("pasteAndMatchStyle:")), to: nil, from: sender)
    }

    /// Opens Chromium's developer tools for the page, in a window of their own.
    func showInspector() { browser.showDevTools() }

    func printPage() { browser.print() }

    // MARK: Running code

    /// Runs `script` (an expression, or statements whose last value is the result) in a frame (the main frame when
    /// nil) without waiting for promises.
    func evaluateJavaScript(_ script: String, in frame: FrameInfo? = nil, in world: ContentWorld = .page,
                            completionHandler: ((Any?, Error?) -> Void)? = nil) {
        Task { @MainActor in
            do {
                let result = try await withFreshContext(frame: frame, world: world) { context in
                    try await self.devTools.send("Runtime.evaluate", [
                        "expression": script, "contextId": context.id, "returnByValue": true,
                    ], session: context.session)
                }
                completionHandler?(try Self.value(of: result), nil)
            } catch {
                completionHandler?(nil, error)
            }
        }
    }

    /// Runs `body` with the frame's context in `world`, again with a new one if that context went away in between
    /// (a frame that navigated, a page redirecting through sign-in): the browser can forget a context before it
    /// says so. Every context recorded for that frame and world is dropped before trying again.
    private func withFreshContext(frame: FrameInfo?, world: ContentWorld,
                                  _ body: ((id: Int, session: String?)) async throws -> [String: Any]) async throws -> [String: Any] {
        var attempt = 0
        while true {
            let context = try await contextID(frame: frame, world: world)
            do {
                return try await body(context)
            } catch let error as JavaScriptError where error.errorDescription?.contains("Cannot find context") == true && attempt < 4 {
                attempt += 1
                let frameID = frame?.frameID ?? mainFrameID
                contexts = contexts.filter { !($0.value.frameID == frameID && $0.value.world == world.name) }
                try await Task.sleep(nanoseconds: 150_000_000 * UInt64(attempt))
            }
        }
    }

    /// Runs `body` as the body of an async function, with each of `arguments` as a local constant of that name, in
    /// a frame (the main frame when nil), and returns what it returns, once its promise settles.
    func callAsyncJavaScript(_ body: String, arguments: [String: Any] = [:], in frame: FrameInfo?,
                             contentWorld world: ContentWorld) async throws -> Any? {
        let names = arguments.keys.sorted()
        let declaration = "async function (\(names.joined(separator: ", "))) {\n\(body)\n}"
        let values = names.map { ["value": Self.jsonSafe(arguments[$0]!)] }
        let result = try await withFreshContext(frame: frame, world: world) { context in
            try await self.devTools.send("Runtime.callFunctionOn", [
                "functionDeclaration": declaration, "executionContextId": context.id,
                "arguments": values, "awaitPromise": true, "returnByValue": true,
            ], session: context.session)
        }
        return try Self.value(of: result)
    }

    private static func value(of result: [String: Any]) throws -> Any? {
        if let details = result["exceptionDetails"] as? [String: Any] {
            let exception = details["exception"] as? [String: Any]
            let text = exception?["description"] as? String ?? details["text"] as? String ?? "JavaScript error"
            throw JavaScriptError(text)
        }
        guard let object = result["result"] as? [String: Any] else { return nil }
        if object["type"] as? String == "undefined" { return nil }
        let value = object["value"]
        return value is NSNull ? nil : value
    }

    /// Values as JSON can carry them (dates and the like become strings).
    private static func jsonSafe(_ value: Any) -> Any {
        if JSONSerialization.isValidJSONObject([value]) { return value }
        return String(describing: value)
    }

    // MARK: DevTools

    fileprivate lazy var devTools = DevToolsClient(view: self)

    /// Sends a browser-wide CDP command (Network, Storage...) through a page of the persistent profile, opening a
    /// hidden one when no page is open.
    @MainActor
    static func sendProfileCommand(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let view: WebView
        var temporary = false
        if let open = all.allObjects.first(where: { !$0.isEphemeral && $0.isReady }) {
            view = open
        } else {
            view = WebView(userContentController: UserContentController())
            temporary = true
            view.browser.createBrowser()
            for _ in 0..<50 where !view.isReady { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        defer { if temporary { view.close() } }
        return try await view.devTools.send(method, params)
    }

    /// One process the page runs in: the page itself (session nil) or a frame of another site.
    fileprivate final class Session {
        let id: String?
        var scriptIdentifiers: [String] = []
        var bindings: [String] = []
        init(id: String?) { self.id = id }
    }

    fileprivate struct Frame {
        let id: String
        var parentID: String?
        var url: String
        var origin: String
        var session: String?
    }

    fileprivate struct Context {
        let id: Int
        let session: String?
        let frameID: String
        /// "" for the page's own world.
        let world: String
    }

    fileprivate var sessions: [String: Session] = [:]   // "" is the page itself
    fileprivate var frames: [String: Frame] = [:]
    fileprivate var contexts: [String: Context] = [:]   // "session|id"
    fileprivate var mainFrameID: String?

    private static func key(_ session: String?) -> String { session ?? "" }
    private static func contextKey(_ session: String?, _ id: Int) -> String { "\(session ?? "")|\(id)" }

    /// The frames of the page (the main one first), as they are now.
    var currentFrames: [FrameInfo] {
        frames.values.map(frameInfo).sorted { $0.isMainFrame && !$1.isMainFrame }
    }

    private func frameInfo(_ frame: Frame) -> FrameInfo {
        FrameInfo(webView: self, frameID: frame.id, isMainFrame: frame.parentID == nil && frame.session == nil,
                  url: URL(string: frame.url), securityOrigin: SecurityOrigin(frame.origin))
    }

    private func contextID(frame: FrameInfo?, world: ContentWorld) async throws -> (id: Int, session: String?) {
        guard isReady else { throw JavaScriptError("The page isn\u{2019}t ready yet.") }
        guard let frameID = frame?.frameID ?? mainFrameID, let record = frames[frameID] else {
            throw JavaScriptError("The frame isn\u{2019}t on the page any more.")
        }
        func find() -> Context? {
            contexts.values.first { $0.frameID == frameID && $0.session == record.session && $0.world == world.name }
        }
        if let found = find() { return (found.id, found.session) }
        if !world.isPage {
            let result = try await devTools.send("Page.createIsolatedWorld", ["frameId": frameID, "worldName": world.name], session: record.session)
            guard let id = (result["executionContextId"] as? NSNumber)?.intValue else { throw JavaScriptError("The frame refused a script world.") }
            return (id, record.session)
        }
        // The document is still being created: give it a moment.
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let found = find() { return (found.id, found.session) }
        }
        throw JavaScriptError("The frame has no document to run code in.")
    }

    /// Prepares the page itself once the browser exists: frames and contexts are tracked, other sites' frames are
    /// attached before they run, and the scripts and handlers are installed. Navigations wait for this.
    fileprivate func browserCreated(isPopup: Bool) {
        let root = Session(id: nil)
        sessions[""] = root
        Task { @MainActor in
            await configure(root, runImmediately: isPopup)
            isReady = true
            if let pendingLoad {
                self.pendingLoad = nil
                pendingLoad()
            }
            uiDelegate?.webViewStateChanged(self)
        }
    }

    private func configure(_ session: Session, runImmediately: Bool) async {
        let id = session.id
        _ = try? await devTools.send("Page.enable", session: id)
        _ = try? await devTools.send("Runtime.enable", session: id)
        _ = try? await devTools.send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session: id)
        if let tree = try? await devTools.send("Page.getFrameTree", session: id), let root = tree["frameTree"] as? [String: Any] {
            record(tree: root, session: id)
        }
        await install(into: session, runImmediately: runImmediately)
    }

    private func record(tree: [String: Any], session: String?) {
        if let frame = tree["frame"] as? [String: Any] { record(frame: frame, session: session) }
        for child in tree["childFrames"] as? [[String: Any]] ?? [] { record(tree: child, session: session) }
    }

    private func record(frame: [String: Any], session: String?) {
        guard let id = frame["id"] as? String else { return }
        let parent = frame["parentId"] as? String
        frames[id] = Frame(id: id, parentID: parent, url: frame["url"] as? String ?? "",
                           origin: frame["securityOrigin"] as? String ?? "", session: session)
        if session == nil, parent == nil { mainFrameID = id }
    }

    /// Puts the controller's handlers and scripts into a session: shims first (one per world), then the scripts in
    /// the order they were added.
    private func install(into session: Session, runImmediately: Bool) async {
        let id = session.id
        let controller = userContentController
        for binding in session.bindings { _ = try? await devTools.send("Runtime.removeBinding", ["name": binding], session: id) }
        for identifier in session.scriptIdentifiers {
            _ = try? await devTools.send("Page.removeScriptToEvaluateOnNewDocument", ["identifier": identifier], session: id)
        }
        session.bindings = []
        session.scriptIdentifiers = []

        for handler in controller.handlers {
            var params: [String: Any] = ["name": handler.binding]
            if !handler.world.isPage { params["executionContextName"] = handler.world.name }
            if (try? await devTools.send("Runtime.addBinding", params, session: id)) != nil { session.bindings.append(handler.binding) }
        }
        var sources: [(String, ContentWorld)] = controller.worlds.map { (controller.shim(for: $0), $0) }
        sources += controller.userScripts.map { ($0.registeredSource, $0.world) }
        for (source, world) in sources {
            var params: [String: Any] = ["source": source]
            if !world.isPage { params["worldName"] = world.name }
            if runImmediately { params["runImmediately"] = true }
            if let result = try? await devTools.send("Page.addScriptToEvaluateOnNewDocument", params, session: id),
               let identifier = result["identifier"] as? String {
                session.scriptIdentifiers.append(identifier)
            }
        }
    }

    @objc private func contentChanged(_ note: Notification) {
        guard isReady else { return }
        Task { @MainActor in
            for session in sessions.values { await install(into: session, runImmediately: false) }
        }
    }

    // MARK: Events

    fileprivate func handleEvent(_ method: String, _ params: [String: Any], session: String?) {
        switch method {
        case "Target.attachedToTarget":
            guard let child = params["sessionId"] as? String else { return }
            let type = (params["targetInfo"] as? [String: Any])?["type"] as? String
            if type == "iframe" {
                let record = Session(id: child)
                sessions[child] = record
                Task { @MainActor in
                    await configure(record, runImmediately: false)
                    _ = try? await devTools.send("Runtime.runIfWaitingForDebugger", session: child)
                }
            } else {
                // Workers and the like: let them run, and don't follow them.
                Task { @MainActor in
                    _ = try? await devTools.send("Runtime.runIfWaitingForDebugger", session: child)
                    _ = try? await devTools.send("Target.detachFromTarget", ["sessionId": child], session: session)
                }
            }

        case "Target.detachedFromTarget":
            guard let child = params["sessionId"] as? String else { return }
            sessions[child] = nil
            frames = frames.filter { $0.value.session != child }
            contexts = contexts.filter { $0.value.session != child }

        case "Page.frameAttached":
            guard let id = params["frameId"] as? String, frames[id] == nil else { return }
            frames[id] = Frame(id: id, parentID: params["parentFrameId"] as? String, url: "", origin: "", session: session)

        case "Page.frameNavigated":
            if let frame = params["frame"] as? [String: Any] { record(frame: frame, session: session) }

        case "Page.frameDetached":
            guard let id = params["frameId"] as? String else { return }
            // "swap" means it moved to another process (a session of its own), where it is recorded again.
            if params["reason"] as? String == "swap" { return }
            if frames[id]?.session == session { frames[id] = nil }

        case "Runtime.executionContextCreated":
            guard let context = params["context"] as? [String: Any], let id = (context["id"] as? NSNumber)?.intValue,
                  let aux = context["auxData"] as? [String: Any], let frameID = aux["frameId"] as? String else { return }
            let isDefault = aux["isDefault"] as? Bool ?? false
            let type = aux["type"] as? String ?? ""
            guard isDefault || type == "isolated" else { return }
            contexts[Self.contextKey(session, id)] = Context(id: id, session: session, frameID: frameID,
                                                             world: isDefault ? "" : context["name"] as? String ?? "")

        case "Runtime.executionContextDestroyed":
            if let id = (params["executionContextId"] as? NSNumber)?.intValue { contexts[Self.contextKey(session, id)] = nil }

        case "Runtime.executionContextsCleared":
            contexts = contexts.filter { $0.value.session != session }

        case "Runtime.bindingCalled":
            bindingCalled(params, session: session)

        default:
            break
        }
    }

    private func bindingCalled(_ params: [String: Any], session: String?) {
        guard let name = params["name"] as? String, let payload = params["payload"] as? String,
              let contextID = (params["executionContextId"] as? NSNumber)?.intValue,
              let handler = userContentController.handler(binding: name),
              let context = contexts[Self.contextKey(session, contextID)],
              context.world == handler.world.name,   // only the world it was given to
              let frame = frames[context.frameID],
              let data = payload.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
              let callID = (message["id"] as? NSNumber)?.intValue else { return }

        let scriptMessage = ScriptMessage(name: handler.name, body: message["body"] ?? NSNull(), frameInfo: frameInfo(frame), world: handler.world)
        var replied = false
        let reply: (Any?, String?) -> Void = { [weak self] value, error in
            guard let self, !replied else { return }
            replied = true
            let ok = error == nil
            var result: Any = error ?? (value ?? NSNull())
            if ok, !JSONSerialization.isValidJSONObject([result]) { result = NSNull() }
            Task { @MainActor in
                _ = try? await self.devTools.send("Runtime.callFunctionOn", [
                    "functionDeclaration": "function (id, ok, value) { const r = globalThis['\(UserContentController.replyFunction)']; if (r) r(id, ok, value); }",
                    "executionContextId": contextID,
                    "arguments": [["value": callID], ["value": ok], ["value": result]],
                ], session: session)
            }
        }
        if let withReply = handler.withReply {
            withReply.userContentController(userContentController, didReceive: scriptMessage, replyHandler: reply)
        } else {
            handler.plain?.userContentController(userContentController, didReceive: scriptMessage)
            reply(nil, nil)
        }
    }
}

// MARK: - DevTools client

/// Sends CDP commands to one browser and matches the answers; events go to the web view.
private final class DevToolsClient {
    private weak var view: WebView?
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<[String: Any], Error>] = [:]

    init(view: WebView) { self.view = view }

    @MainActor
    func send(_ method: String, _ params: [String: Any] = [:], session: String? = nil) async throws -> [String: Any] {
        guard let view else { throw JavaScriptError("The page was closed.") }
        let id = nextID
        nextID += 1
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        let data = try JSONSerialization.data(withJSONObject: message)
        return try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            view.browser.sendDevToolsMessage(data)
        }
    }

    func receive(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = (message["id"] as? NSNumber)?.intValue {
            guard let continuation = waiting.removeValue(forKey: id) else { return }
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: JavaScriptError(error["message"] as? String ?? "DevTools error"))
            } else {
                continuation.resume(returning: message["result"] as? [String: Any] ?? [:])
            }
        } else if let method = message["method"] as? String {
            view?.handleEvent(method, message["params"] as? [String: Any] ?? [:], session: message["sessionId"] as? String)
        }
    }

    /// The browser is gone: nothing more will answer.
    func failAll() {
        let all = waiting
        waiting.removeAll()
        for continuation in all.values { continuation.resume(throwing: JavaScriptError("The page was closed.")) }
    }
}

// MARK: - Page-level events

/// What a web view asks of whoever shows it (`WebPane`). Called on the main thread.
@MainActor
protocol WebViewUIDelegate: AnyObject {
    func webViewStateChanged(_ webView: WebView)
    func webViewDidCommit(_ webView: WebView)
    func webViewDidFinish(_ webView: WebView)
    func webView(_ webView: WebView, didFailWithCode code: Int, description: String, url: String)
    func webViewDidClose(_ webView: WebView)
    func webViewRenderProcessGone(_ webView: WebView)
    func webView(_ webView: WebView, shouldNavigateTo url: URL, userGesture: Bool) -> Bool
    /// A web view for a new window the page asked for, which the browser then fills; nil refuses it.
    func webView(_ webView: WebView, createWebViewFor request: SATPopupRequest) -> WebView?
    func webView(_ webView: WebView, openInNewTab url: URL, inBackground: Bool) -> Bool
    func webView(_ webView: WebView, runJavaScriptDialog type: SATJSDialogType, message: String, defaultText: String,
                 origin: String, completion: @escaping (Bool, String?) -> Void)
    func webView(_ webView: WebView, runBeforeUnloadWithMessage message: String, completion: @escaping (Bool) -> Void)
    func webView(_ webView: WebView, runOpenPanel mode: SATFileDialogMode, title: String, defaultPath: String,
                 acceptTypes: [String], completion: @escaping ([String]?) -> Void)
    func webView(_ webView: WebView, requestMediaAccessFrom origin: String, audio: Bool, video: Bool, screen: Bool,
                 completion: @escaping (Bool) -> Void)
    func webView(_ webView: WebView, requestPermissions permissions: UInt32, from origin: String,
                 completion: @escaping (SATPermissionResult) -> Void)
    func webView(_ webView: WebView, destinationForDownload suggestedName: String, url: String) -> String?
    func webView(_ webView: WebView, downloadFinished path: String, success: Bool)
    func webView(_ webView: WebView, selectClientCertificateFor host: String, certificates: [Data],
                 completion: @escaping (Int) -> Void)
    func webView(_ webView: WebView, runContextMenu request: SATContextMenuRequest, completion: @escaping (Int) -> Void)
}

extension WebView: SATBrowserDelegate {
    func browserViewDidCreateBrowser(_ view: SATBrowserView) { browserCreated(isPopup: isPopup) }

    func browserViewDidClose(_ view: SATBrowserView) {
        devTools.failAll()
        sessions.removeAll()
        frames.removeAll()
        contexts.removeAll()
        isReady = false
        uiDelegate?.webViewDidClose(self)
    }

    func browserViewStateChanged(_ view: SATBrowserView) { uiDelegate?.webViewStateChanged(self) }
    func browserViewDidCommitMainFrame(_ view: SATBrowserView) { uiDelegate?.webViewDidCommit(self) }
    func browserViewDidFinishMainFrame(_ view: SATBrowserView, status: Int) { uiDelegate?.webViewDidFinish(self) }

    func browserView(_ view: SATBrowserView, didFailLoadWithCode code: Int, text: String, url: String, mainFrame: Bool) {
        if mainFrame { uiDelegate?.webView(self, didFailWithCode: code, description: text, url: url) }
    }

    func browserView(_ view: SATBrowserView, shouldNavigateTo url: String, mainFrame: Bool, userGesture: Bool, redirect: Bool) -> Bool {
        guard let parsed = URL(string: url) else { return true }
        return uiDelegate?.webView(self, shouldNavigateTo: parsed, userGesture: userGesture) ?? true
    }

    func browserView(_ view: SATBrowserView, createPopup request: SATPopupRequest) -> SATBrowserView? {
        uiDelegate?.webView(self, createWebViewFor: request)?.browser
    }

    func browserView(_ view: SATBrowserView, openInNewTab request: SATPopupRequest) -> Bool {
        guard let url = URL(string: request.url) else { return false }
        return uiDelegate?.webView(self, openInNewTab: url, inBackground: request.inBackground) ?? false
    }

    func browserView(_ view: SATBrowserView, devToolsMessage message: Data) { devTools.receive(message) }

    func browserViewRenderProcessGone(_ view: SATBrowserView) {
        // Contexts are gone; frames are reported again by the next document.
        frames = frames.filter { $0.value.session == nil && $0.value.parentID == nil }
        contexts.removeAll()
        uiDelegate?.webViewRenderProcessGone(self)
    }

    func browserView(_ view: SATBrowserView, run type: SATJSDialogType, message: String, defaultText: String,
                     origin: String, completion: @escaping (Bool, String?) -> Void) {
        guard let uiDelegate else { return completion(false, nil) }
        uiDelegate.webView(self, runJavaScriptDialog: type, message: message, defaultText: defaultText, origin: origin, completion: completion)
    }

    func browserView(_ view: SATBrowserView, runBeforeUnloadDialog message: String, isReload: Bool, completion: @escaping (Bool) -> Void) {
        guard let uiDelegate else { return completion(true) }
        uiDelegate.webView(self, runBeforeUnloadWithMessage: message, completion: completion)
    }

    func browserView(_ view: SATBrowserView, runFileDialog mode: SATFileDialogMode, title: String, defaultPath: String,
                     acceptTypes: [String], completion: @escaping ([String]?) -> Void) {
        guard let uiDelegate else { return completion(nil) }
        uiDelegate.webView(self, runOpenPanel: mode, title: title, defaultPath: defaultPath, acceptTypes: acceptTypes, completion: completion)
    }

    func browserView(_ view: SATBrowserView, requestMediaAccessFrom origin: String, audio: Bool, video: Bool, screen: Bool,
                     completion: @escaping (Bool) -> Void) {
        guard let uiDelegate else { return completion(false) }
        uiDelegate.webView(self, requestMediaAccessFrom: origin, audio: audio, video: video, screen: screen, completion: completion)
    }

    func browserView(_ view: SATBrowserView, requestPermissions permissions: UInt32, from origin: String,
                     completion: @escaping (SATPermissionResult) -> Void) {
        guard let uiDelegate else { return completion(.deny) }
        uiDelegate.webView(self, requestPermissions: permissions, from: origin, completion: completion)
    }

    func browserView(_ view: SATBrowserView, destinationForDownload suggestedName: String, url: String) -> String? {
        uiDelegate?.webView(self, destinationForDownload: suggestedName, url: url)
    }

    func browserView(_ view: SATBrowserView, downloadFinished path: String, success: Bool) {
        uiDelegate?.webView(self, downloadFinished: path, success: success)
    }

    func browserView(_ view: SATBrowserView, selectClientCertificateForHost host: String, certificates: [Data],
                     completion: @escaping (Int) -> Void) {
        guard let uiDelegate else { return completion(-1) }
        uiDelegate.webView(self, selectClientCertificateFor: host, certificates: certificates, completion: completion)
    }

    func browserView(_ view: SATBrowserView, runContextMenu request: SATContextMenuRequest, completion: @escaping (Int) -> Void) {
        guard let uiDelegate else { return completion(-1) }
        uiDelegate.webView(self, runContextMenu: request, completion: completion)
    }
}
