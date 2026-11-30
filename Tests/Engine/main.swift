// Checks for the web engine layer itself (WebEngine.swift over CEF): pages load, scripts run in the page's world and
// in isolated ones, message handlers round-trip from the main frame and from a frame of another origin, user
// scripts inject at the right time and stay out of worlds they weren't given. Run by scripts/test-engine.sh, as an
// accessory app bundle, against a throwaway SATELLITE_HOME. Uses only local pages (no network).
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func wait(_ seconds: Double = 10, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

final class Collector: NSObject, ScriptMessageHandlerWithReply {
    var messages: [(body: Any, frame: FrameInfo, world: ContentWorld)] = []
    func userContentController(_ c: UserContentController, didReceive m: ScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        messages.append((m.body, m.frameInfo, m.world))
        if let text = m.body as? String, text == "fail" { replyHandler(nil, "refused") } else { replyHandler(["echo": m.body], nil) }
    }
}

MainActor.assumeIsolated {
    let collector = Collector()
    let controller = UserContentController()
    let isolated = ContentWorld.world(name: "satellite.checks")
    controller.addScriptMessageHandler(collector, contentWorld: .page, name: "probe")
    controller.addScriptMessageHandler(collector, contentWorld: isolated, name: "private")
    controller.addUserScript(UserScript(source: "window.__early = document.readyState;", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    controller.addUserScript(UserScript(source: "window.__isolatedMark = 'here';", injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: isolated))

    let view = WebView(userContentController: controller)
    view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.orderFrontRegardless()

    view.loadHTMLString("<title>Engine</title><p id=p>hello</p>", baseURL: URL(string: "https://checks.satellite.invalid/")!)
    check(view.browser.hasBrowser, "the browser is created")
    // A first launch after a build starts Chromium's helpers cold (macOS checks their new signatures): allow for it.
    wait(60) { view.url?.host == "checks.satellite.invalid" && !view.isLoading }
    check(view.isReady, "the browser is ready")
    check(view.url?.absoluteString == "https://checks.satellite.invalid/", "a local document shows at its base address: \(view.url?.absoluteString ?? "nil")")
    wait(3) { view.title == "Engine" }
    check(view.title == "Engine", "its title is reported: \(view.title ?? "nil")")

    func run(_ body: String, world: ContentWorld = .page, frame: FrameInfo? = nil, _ arguments: [String: Any] = [:]) -> Any? {
        var value: Any?
        var done = false
        Task { @MainActor in
            do { value = try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: world) }
            catch { value = "error: \(error.localizedDescription)" }
            done = true
        }
        wait { done }
        return value
    }

    check(run("return document.getElementById('p').textContent") as? String == "hello", "code runs in the page")
    check(run("return a + b", ["a": 2, "b": 3]) as? Int == 5, "arguments are passed by name")
    check(run("await new Promise(r => setTimeout(r, 50)); return 'later'") as? String == "later", "async code is awaited")
    check((run("throw new Error('boom')") as? String)?.contains("boom") == true, "a thrown error comes back as an error")
    check(run("return window.__early") as? String == "loading", "a document-start script runs before the page is parsed: \(run("return window.__early") ?? "nil")")

    // Worlds: the page can't see an isolated world's globals, nor its handler.
    check(run("return window.__isolatedMark", world: isolated) as? String == "here", "a document-end script runs in its isolated world")
    check(run("return typeof window.__isolatedMark") as? String == "undefined", "…and the page can't see that world's globals")
    check(run("return Object.keys(window.__satelliteHandlers).join(',')") as? String == "probe", "the page sees only its own handler")
    check(run("return Object.keys(window.__satelliteHandlers).join(',')", world: isolated) as? String == "private", "the isolated world sees only its own")
    check(run("return Object.keys(window).filter(k => k.startsWith('__satb_') || k.startsWith('__satr_')).length") as? Int == 0, "the raw bindings aren't left on the page's window")

    // Message handlers: replies, errors, and the frame and world they came from.
    let reply = run("return await window.__satelliteHandlers.probe.postMessage({ n: 1 })") as? [String: Any]
    check((reply?["echo"] as? [String: Any])?["n"] as? Int == 1, "a handler's reply resolves the page's promise")
    check((run("try { await window.__satelliteHandlers.probe.postMessage('fail'); return 'resolved' } catch (e) { return e.message }") as? String) == "refused",
          "a handler's error rejects it")
    check(collector.messages.last?.frame.isMainFrame == true && collector.messages.last?.frame.securityOrigin.host == "checks.satellite.invalid",
          "the browser reports the main frame and its origin")
    _ = run("return await window.webkit.messageHandlers.private.postMessage('x')", world: isolated)
    check(collector.messages.last?.world == isolated, "an isolated world's message is told apart from the page's")
    check(run("return typeof window.webkit") as? String == "undefined", "the page world gets no webkit.messageHandlers alias")

    // A frame with an opaque origin of its own (data:), so it can run in its own process. Code can be run in it,
    // by its FrameInfo. (A real cross-site frame, OrgCS's login.salesforce.com one, is checked by hand: these
    // checks use no network.)
    let parent = "<iframe id=f src=\"data:text/html,<p id=c>inside</p>\"></iframe>"
    view.loadHTMLString(parent, baseURL: URL(string: "https://checks.satellite.invalid/two")!)
    wait { view.url?.path == "/two" && !view.isLoading }
    wait(5) { view.currentFrames.count >= 2 }
    let frames = view.currentFrames
    check(frames.count >= 2, "the page's frames are known (\(frames.count))")
    if let sub = frames.first(where: { !$0.isMainFrame }) {
        var inFrame: Any?
        wait(5) {
            inFrame = run("const c = document.getElementById('c'); return c ? c.textContent : null", frame: sub)
            return inFrame as? String == "inside"
        }
        check(inFrame as? String == "inside", "code runs inside the frame it targets: \(inFrame ?? "nil")")
    } else {
        check(false, "a frame to run code in")
    }

    // Navigations and history.
    view.loadHTMLString("<title>Three</title>", baseURL: URL(string: "https://checks.satellite.invalid/three")!)
    wait { view.url?.path == "/three" && !view.isLoading }
    check(view.canGoBack, "history goes back")
    view.goBack()
    wait { view.url?.path == "/two" }
    check(view.url?.path == "/two", "going back shows the previous page")

    // Zoom.
    view.pageZoom = 1.5
    check(abs(view.pageZoom - 1.5) < 0.01, "zoom is set and read back as a factor: \(view.pageZoom)")
}

print(failures == 0 ? "\nAll engine checks passed." : "\n\(failures) engine check(s) failed.")
exit(failures == 0 ? 0 : 1)
