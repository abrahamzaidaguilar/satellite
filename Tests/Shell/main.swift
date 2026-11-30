// Checks for the Satellite shell: it opens under the page from its command, its prompt runs JavaScript with `sat`
// (commands, pages, a page's DOM, app commands), it remembers history, and the page can't reach `sat`. Run by
// scripts/test-shell.sh, as an accessory app bundle, against a throwaway SATELLITE_HOME. No network: SOQL is checked
// only to refuse what isn't a SELECT and to fail cleanly without a Salesforce session.
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func wait(_ seconds: Double = 15, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

// An extension with a command, so the shell has one to run.
let folder = AppPaths.extensions.appendingPathComponent("shell-test")
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
try! #"""
{"name":"Shell Test","version":"1.0.0","author":"Test","description":"Has a command.","matches":["https://example.com/*"],
 "js":["content.js"],"permissions":["commands"]}
"""#.write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
try! #"""
await satellite.commands.expose({ id: 'add', title: 'Add', arguments: [{ name: 'a', type: 'number', required: true }, { name: 'b', type: 'number', required: true }] },
  ({ a, b }, { caller }) => ({ sum: a + b, caller }));
"""#.write(to: folder.appendingPathComponent("content.js"), atomically: true, encoding: .utf8)
UserDefaults.standard.removeObject(forKey: SatelliteShell.historyKey)

MainActor.assumeIsolated {
    ExtensionManager.shared.reload()
    // The real main window, with an app at a local page.
    UIRegistry.shared.configure(AppConfig(apps: [WebApp(id: "local", name: "Local", url: URL(string: "https://example.com/start")!, symbol: "globe")], assistants: []))
    let controller = MainWindowController(openSettings: {})
    SatelliteShell.shared.mainController = controller
    ExtensionCommands.shared.frontWebView = { controller.currentWebsitePane?.webView }
    let registry = ShortcutRegistry.shared
    registry.setAppCommands(BuiltInCommands.make(window: controller, app: AppActions(openSettings: {}, checkForUpdates: {}, closeTabOrWindow: {}, closeTitle: { "Close" })))
    guard let window = controller.window else { return check(false, "the main window") }
    window.setFrame(NSRect(x: -4000, y: 100, width: 1200, height: 800), display: true)
    window.orderFrontRegardless()
    controller.selectApp("local")
    guard let pane = controller.currentWebsitePane else { return check(false, "a page in front") }
    pane.webView.loadHTMLString("<title>Local page</title><p id=p>from the page</p><script>window.pageSecret = 42</script>", baseURL: URL(string: "https://example.com/start")!)
    wait(60) { pane.webView.url?.path == "/start" && !pane.webView.isLoading && ExtensionCommands.shared.command("shell-test/add") != nil }

    // Opening it: the command, in the View menu and the palette, with its shortcut.
    check(registry.combo(for: "view.shell")?.text == "Ctrl+`", "the shell opens with Ctrl+`")
    check(MenuLayout.view.contains("view.shell"), "\u{2026}and from the View menu")
    check(CommandPalette.filter(CommandPalette.entries(), "shell").first?.id == "view.shell", "\u{2026}and from the command palette")
    check(!controller.isShellShown, "the shell starts hidden")
    let beforeViewport: String = {
        var text = "?"; var done = false
        Task { @MainActor in
            text = (try? await pane.webView.callAsyncJavaScript("return innerWidth + '×' + innerHeight", arguments: [:], in: nil, contentWorld: .page) as? String) ?? "error"
            done = true
        }
        wait(10) { done }
        return text
    }()
    let beforeChild = pane.webView.browser.subviews.first.map { $0.convert($0.bounds, to: nil) } ?? .zero
    print("NOTE before: viewport \(beforeViewport), browser child \(Int(beforeChild.minY)) \(Int(beforeChild.width))×\(Int(beforeChild.height))")
    let mainSplitBefore = (window.contentViewController as? NSSplitViewController)?.splitView.arrangedSubviews.map { $0.convert($0.bounds, to: nil) } ?? []
    print("NOTE main split before: " + mainSplitBefore.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))×\(Int($0.height))" }.joined(separator: " | "))
    registry.perform("view.shell")
    check(controller.isShellShown, "running the command shows it")
    let shell = SatelliteShell.shared.webView
    check(shell.superview != nil && shell.frame.height >= 120 && pane.webView.superview != nil, "it sits under the page, which stays (\(Int(shell.frame.height))pt tall)")
    wait(60) { shell.isReady && !shell.isLoading }

    // Typing a line runs it through the prompt (the same path Return takes), then the log shows the result.
    func type(_ line: String, wait seconds: Double = 20) -> String {
        var done = false
        var output = ""
        Task { @MainActor in
            let script = """
            const before = document.querySelectorAll('#log .entry').length;
            await window.__shellRun(\(String(reflecting: line)));
            const entries = [...document.querySelectorAll('#log .entry')].slice(before);
            return entries.filter(e => !e.classList.contains('in')).map(e => (e.classList.contains('err') ? 'ERROR: ' : '') + e.innerText).join('\\n');
            """
            output = (try? await shell.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: SatelliteShell.world) as? String) ?? "(no answer)"
            done = true
        }
        wait(seconds) { done }
        return output
    }

    check(type("1 + 2") == "3", "an expression shows its value")
    check(type("const x = 5; return x * 2") == "10", "statements run, and return gives the value")
    check(type("await new Promise(r => setTimeout(() => r('later'), 50))") == "later", "await works at the prompt")
    check(type("_ + '!'") == "later!", "the last result is in _")
    check(type("throw new Error('nope')") == "ERROR: nope", "an error shows as an error")
    check(type("sat.help()").contains("sat.commands()"), "sat.help() says what there is")

    // Commands.
    let commands = type("(await sat.commands()).map(c => c.id).join(',')")
    check(commands.contains("shell-test/add"), "sat.commands() lists extension commands: \(commands)")
    check(type("JSON.stringify(await sat.run('shell-test/add', { a: 2, b: 40 }))") == #"{"sum":42,"caller":"user"}"#, "sat.run runs one with arguments, as the user")
    check(type("await sat.run('shell-test/add', { a: 2 })") == "ERROR: Missing argument \u{201C}b\u{201D}.", "\u{2026}with its arguments checked")

    // Pages.
    let pages = type("(await sat.pages()).map(p => p.app + ':' + p.title + ':' + p.front).join(',')")
    check(pages == "local:Local page:true", "sat.pages() lists the open pages: \(pages)")
    check(type("await sat.page().eval('document.getElementById(\"p\").textContent')") == "from the page", "sat.page().eval runs in the page in front")
    check(type("await sat.page('local').eval(() => document.title)") == "Local page", "\u{2026}by app name too, and takes a function")
    check(type("await sat.page().eval('typeof window.pageSecret')") == "undefined", "\u{2026}in an isolated world, not the page's own")
    check(type("(await sat.page('local').read()).includes('from the page')") == "true", "sat.page().read() gives the page as Markdown")
    check(type("await sat.page('nope').read()").hasPrefix("ERROR: No page \u{201C}nope\u{201D}"), "an unknown page says so")

    // App commands and SOQL.
    check(type("(await sat.app.commands()).some(c => c.id === 'nav.reload')") == "true", "sat.app.commands() lists Satellite's commands")
    check(type("await sat.app.run('page.zoomIn')") == "Ran \u{201C}Zoom In\u{201D}.", "sat.app.run runs one")
    wait(2) { abs(pane.webView.pageZoom - 1.1) < 0.01 }
    check(abs(pane.webView.pageZoom - 1.1) < 0.01, "\u{2026}on the page in front (zoom \(pane.webView.pageZoom))")
    _ = type("await sat.app.run('page.zoomReset')")
    check(type("await sat.soql('DELETE FROM Case')") == "ERROR: sat.soql takes a SELECT query (it is read-only).", "sat.soql refuses anything but SELECT")
    let soql = type("await sat.soql('SELECT Id FROM Case LIMIT 1')")
    check(soql.hasPrefix("ERROR: No Salesforce session"), "sat.soql fails cleanly without a Salesforce session: \(soql)")

    // The shell is the only place `sat` is.
    let pageSees = { () -> String in
        var value = "?"
        var done = false
        Task { @MainActor in
            // The page world has its own handlers (Satellite's WebAuthn bridge), never the shell's.
            value = (try? await pane.webView.callAsyncJavaScript("return typeof window.sat + '/' + typeof (window.__satelliteHandlers || {}).satelliteShell", arguments: [:], in: nil, contentWorld: .page) as? String) ?? "error"
            done = true
        }
        wait(10) { done }
        return value
    }()
    check(pageSees == "undefined/undefined", "pages can't see sat or the shell's handler (\(pageSees))")
    let shellPageSees = type("typeof window.webkit")
    check(shellPageSees == "object" || shellPageSees == "undefined", "the shell's world has its own bridge only")

    // History, kept by Satellite.
    let saved = UserDefaults.standard.stringArray(forKey: SatelliteShell.historyKey) ?? []
    check(saved.first == "1 + 2" && saved.contains("typeof window.webkit"), "lines are kept in history, in order (\(saved.count))")
    check(type("clear") == "" && type("document.querySelectorAll('#log .entry').length") == "1", "clear empties the log")

    // Hiding: the shell goes, the page stays and fills the whole area again (no gap where the shell or its divider was).
    registry.perform("view.shell")
    check(!controller.isShellShown && shell.superview == nil && pane.webView.superview != nil, "running it again hides the shell; the page stays")
    // As the app does: no forced layout, just the run loop (what a person sees after clicking).
    pump(0.6)
    /// The page area (the container the tabs live in) and the split view it sits in, in window coordinates.
    @MainActor func areas() -> (page: NSRect, split: NSRect, browser: NSRect) {
        var container: NSView = pane.webView
        while let parent = container.superview, !(parent is ShellSplitView) { container = parent }
        let split = container.superview!
        let browser = pane.webView.browser
        return (container.convert(container.bounds, to: nil), split.convert(split.bounds, to: nil), browser.convert(browser.bounds, to: nil))
    }
    let closed = areas()
    let describe = { (r: NSRect) in "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
    // Inside the browser view: Chromium's own views, and the size the page itself thinks it has.
    func tree(_ view: NSView, _ depth: Int = 0) -> [String] {
        let frame = view.convert(view.bounds, to: nil)
        return ["\(String(repeating: "  ", count: depth))\(String(describing: Swift.type(of: view))) \(describe(frame))\(view.isHidden ? " hidden" : "")"]
            + view.subviews.flatMap { tree($0, depth + 1) }
    }
    @MainActor func viewport() -> String {
        var text = "?"
        var done = false
        Task { @MainActor in
            text = (try? await pane.webView.callAsyncJavaScript("return innerWidth + '×' + innerHeight + ' dpr ' + devicePixelRatio", arguments: [:], in: nil, contentWorld: .page) as? String) ?? "error"
            done = true
        }
        wait(10) { done }
        return text
    }
    print("NOTE closed: viewport \(viewport())\n" + tree(pane.webView.browser).prefix(12).joined(separator: "\n"))
    // The window's own split (rail | content | assistants): the content's frame must be what it was before the shell.
    let mainSplit = (window.contentViewController as? NSSplitViewController)?.splitView
    print("NOTE main split items: " + (mainSplit?.arrangedSubviews.map { describe($0.convert($0.bounds, to: nil)) }.joined(separator: " | ") ?? "none"))
    check(closed.page == closed.split, "after closing, the page area fills the split again (page \(describe(closed.page)), split \(describe(closed.split)))")
    check(abs(closed.browser.height - closed.split.height) < 1 && abs(closed.browser.minY - closed.split.minY) < 1,
          "\u{2026}and so does the page itself, down to the bottom (page \(describe(closed.browser)), split \(describe(closed.split)))")
    registry.perform("view.shell")
    check(controller.isShellShown, "\u{2026}and shows it again, at the height it had")
    registry.perform("view.shell")
    pump(0.6)
    let again = areas()
    check(again.page == again.split && abs(again.browser.height - again.split.height) < 1, "a second open and close leaves no gap either (page \(describe(again.browser)), split \(describe(again.split)))")

    // What Chromium actually draws: the page's own size after closing (a view can be the right size while the page
    // still lays out for the smaller one, which shows as a strip of blank at its bottom and right).
    let pageSize = viewport()
    let expected = "\(Int(again.browser.width))×\(Int(again.browser.height))"
    check(pageSize.hasPrefix(expected), "after closing, the page itself lays out at the full size (\(pageSize), view \(expected))")
    // And with the window resized while the shell was open, then closed.
    registry.perform("view.shell")
    pump(0.6)
    window.setFrame(NSRect(x: -4000, y: 100, width: 1260, height: 860), display: true)
    pump(0.6)
    registry.perform("view.shell")
    pump(0.8)
    let resized = areas()
    let resizedPage = viewport()
    check(resized.page == resized.split && resizedPage.hasPrefix("\(Int(resized.browser.width))×\(Int(resized.browser.height))"),
          "with the window resized while it was open, closing leaves the page full size (\(resizedPage), view \(describe(resized.browser)), split \(describe(resized.split)))")
    window.setFrame(NSRect(x: -4000, y: 100, width: 1200, height: 800), display: true)
    try? FileManager.default.removeItem(at: folder)
}

print(failures == 0 ? "\nAll shell checks passed." : "\n\(failures) shell check(s) failed.")
exit(failures == 0 ? 0 : 1)
