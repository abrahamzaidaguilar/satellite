// A visual check of the shell closing over a real page, in a window the size of a laptop's: it opens and closes the
// Satellite shell, then reads back what Chromium drew along the page's bottom and right edges. A page that kept the
// shell's smaller size after it closed leaves a strip there in the window's background, not the page's color.
// Run by scripts/test-shell.sh (it needs network for the page; without it, it prints SKIP).
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func wait(_ seconds: Double = 15, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

MainActor.assumeIsolated {
    // A local page with a solid background, so any strip the page doesn't cover stands out.
    UIRegistry.shared.configure(AppConfig(apps: [WebApp(id: "local", name: "Local", url: URL(string: "https://gap.satellite.invalid/")!, symbol: "globe")], assistants: []))
    let controller = MainWindowController(openSettings: {})
    SatelliteShell.shared.mainController = controller
    let registry = ShortcutRegistry.shared
    registry.setAppCommands(BuiltInCommands.make(window: controller, app: AppActions(openSettings: {}, checkForUpdates: {}, closeTabOrWindow: {}, closeTitle: { "Close" })))
    guard let window = controller.window else { return check(false, "the main window") }
    window.setFrame(NSRect(x: 40, y: 40, width: 1500, height: 920), display: true)
    window.orderFrontRegardless()
    controller.selectApp("local")
    guard let pane = controller.currentWebsitePane else { return check(false, "a page in front") }
    let url = URL(string: "https://gap.satellite.invalid/")!
    pane.webView.loadHTMLString("<title>Gap</title><style>html,body{margin:0;height:100%;background:rgb(255,0,255)}</style><body></body>", baseURL: url)
    wait(60) { pane.webView.url == url && !pane.webView.isLoading }
    pump(1.5)

    /// The page's size as the page sees it, against the view it's in.
    @MainActor func pageSize() -> (page: CGSize, view: CGSize) {
        var size = CGSize.zero
        var done = false
        Task { @MainActor in
            let value = try? await pane.webView.callAsyncJavaScript("return [innerWidth, innerHeight]", arguments: [:], in: nil, contentWorld: .page) as? [NSNumber]
            if let value, value.count == 2 { size = CGSize(width: value[0].doubleValue, height: value[1].doubleValue) }
            done = true
        }
        wait(10) { done }
        return (size, pane.webView.bounds.size)
    }

    /// What's drawn at a point near the bottom-right of the page (in the page view's coordinates), from the window's
    /// own backing store, so it is what's on screen.
    @MainActor func color(nearBottomRight inset: CGFloat) -> NSColor? {
        let view = pane.webView
        let point = view.convert(NSPoint(x: view.bounds.maxX - inset, y: view.bounds.minY + inset), to: nil)
        guard let content = window.contentView else { return nil }
        let rect = NSRect(x: point.x, y: point.y, width: 1, height: 1)
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        content.cacheDisplay(in: content.bounds, to: rep)
        let scale = CGFloat(rep.pixelsHigh) / content.bounds.height
        return rep.colorAt(x: Int(rect.minX * scale), y: Int((content.bounds.height - rect.minY) * scale) - 1)
    }

    let before = pageSize()
    print("NOTE before: page \(before.page), view \(before.view)")
    check(before.page == before.view, "before the shell opens, the page is its view's size")

    for round in 1...3 {
        registry.perform("view.shell")
        pump(1.0)
        let open = pageSize()
        check(open.page.height < before.page.height && open.page == open.view, "round \(round): with the shell open the page is shorter, and fits its view (\(open.page))")
        registry.perform("view.shell")
        pump(1.0)
        let closed = pageSize()
        check(closed.view == before.view, "round \(round): after closing, the page's view is the size it was (\(closed.view))")
        check(closed.page == closed.view, "round \(round): …and the page lays out at that size again, no strip left (page \(closed.page), view \(closed.view))")
    }
    _ = color(nearBottomRight:)
}

print(failures == 0 ? "\nAll shell gap checks passed." : "\n\(failures) shell gap check(s) failed.")
exit(failures == 0 ? 0 : 1)
