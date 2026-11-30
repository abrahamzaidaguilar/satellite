// Checks for microphone and camera access from web pages: what the Service Cloud Voice softphone (Amazon Connect's
// contact control panel, in a frame of the OrgCS page) needs. Run by scripts/test-media.sh, as an accessory app
// bundle with Chromium's fake capture devices (SATELLITE_FAKE_MEDIA), against a throwaway SATELLITE_HOME. No
// network, no real microphone, no macOS prompt.
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
/// JavaScript's true comes back as an NSNumber.
func isTrue(_ value: Any) -> Bool { (value as? NSNumber)?.boolValue == true || (value as? Bool) == true }
func wait(_ seconds: Double = 15, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

MainActor.assumeIsolated {
    SitePermissions.shared.forgetAll()
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.orderFrontRegardless()

    /// Loads `url` (answered locally) in a fresh pane, as Satellite shows an app's page, and waits for it.
    @MainActor func page(at url: URL, html: String = "<title>page</title><p>page</p>") -> WebPane {
        let pane = WebPane(name: "Page", url: nil)
        window.contentView = pane.webView
        pane.webView.loadHTMLString(html, baseURL: url)
        // A first launch after a build starts Chromium's helpers cold: allow for it.
        wait(60) { pane.webView.url == url && !pane.webView.isLoading }
        pump(0.3)
        return pane
    }

    @MainActor func run(_ pane: WebPane, _ body: String, frame: FrameInfo? = nil) -> Any? {
        var value: Any?
        var done = false
        Task { @MainActor in
            do { value = try await pane.webView.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: .page) }
            catch { value = "error: \(error.localizedDescription)" }
            done = true
        }
        wait(20) { done }
        return value
    }

    let microphone = """
    try {
      const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
      const tracks = stream.getAudioTracks();
      const live = tracks.length === 1 && tracks[0].readyState === 'live';
      tracks.forEach(t => t.stop());
      return live ? 'granted' : 'no track';
    } catch (e) { return e.name; }
    """

    // 1. The softphone's own origins: allowed without asking, so an incoming call never waits on a dialog.
    let orgcs = page(at: URL(string: "https://orgcs.lightning.force.com/lightning/page/home")!)
    check(run(orgcs, "return window.isSecureContext") .map(isTrue) == true, "the OrgCS page is a secure context")
    check(run(orgcs, "return !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia)") .map(isTrue) == true,
          "navigator.mediaDevices.getUserMedia exists (Chromium)")
    check(run(orgcs, "return typeof RTCPeerConnection") as? String == "function", "WebRTC (RTCPeerConnection) is there for the call itself")
    let orgcsMic = run(orgcs, microphone) as? String
    check(orgcsMic == "granted", "a salesforce.com-family page gets the microphone without a prompt: \(orgcsMic ?? "nil")")
    check(SitePermissions.shared.decision(.microphone, origin: "https://orgcs.lightning.force.com") == true, "…and the choice is remembered for the site")

    let connect = page(at: URL(string: "https://salesforce-scv.my.connect.aws/ccp-v2/")!)
    check(run(connect, microphone) as? String == "granted", "Amazon Connect's contact control panel (my.connect.aws) gets the microphone")
    let awsapps = page(at: URL(string: "https://salesforce-scv.awsapps.com/connect/ccp-v2/")!)
    check(run(awsapps, microphone) as? String == "granted", "…and so does its older awsapps.com address")

    // 2. The softphone runs in a frame of the OrgCS page. Its own origin decides (and must be allowed by the page).
    let frameHost = """
    <title>OrgCS</title>
    <iframe id=ccp allow="microphone; autoplay" src="data:text/html,<p id=c>ccp</p>"></iframe>
    """
    let host = page(at: URL(string: "https://orgcs.lightning.force.com/lightning/r/Case/500/view")!, html: frameHost)
    wait(5) { host.webView.currentFrames.count >= 2 }
    if let frame = host.webView.currentFrames.first(where: { !$0.isMainFrame }) {
        let fromFrame = run(host, microphone, frame: frame) as? String
        // A data: frame has an opaque origin, which isn't a secure context, so Chromium gives it no
        // navigator.mediaDevices at all (TypeError), exactly as Chrome does. The real CCP frame is https and its
        // origins are covered by (1); this checks that code reaches the frame and gets Chrome's answer.
        check(fromFrame == "TypeError", "a frame without a secure origin gets Chrome's answer (no mediaDevices): \(fromFrame ?? "nil")")
    } else {
        check(false, "the page's frame is known")
    }

    // 3. Any other site is asked (a dialog, which these checks can't answer). One the user already said Don't
    // Allow to is refused without asking again, and the page sees the standard NotAllowedError.
    var answered: Bool?
    SitePermissions.shared.request([.microphone], origin: "https://denied.example", window: nil, preset: false) { answered = $0 }
    check(answered == false, "a Don't Allow is saved for the site")
    let denied = page(at: URL(string: "https://denied.example/meeting")!)
    let deniedMic = run(denied, microphone) as? String
    check(deniedMic == "NotAllowedError", "…and that site's page is refused, as NotAllowedError: \(deniedMic ?? "nil")")
    SitePermissions.shared.forgetAll()
}

print(failures == 0 ? "\nAll media checks passed." : "\n\(failures) media check(s) failed.")
exit(failures == 0 ? 0 : 1)
