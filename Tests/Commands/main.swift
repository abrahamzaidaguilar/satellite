// Checks for commands extensions expose (satellite.commands): exposing, running with arguments and getting the
// result back, argument checking, errors, who may run what, the menu and palette entries, and the MCP tools'
// listing. Run by scripts/test-commands.sh, as an accessory app bundle, against a throwaway SATELLITE_HOME. A test
// extension runs on a local page; no network.
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func wait(_ seconds: Double = 15, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

// Two extensions on example.com: one exposes commands, the other only runs them.
let fm = FileManager.default
func install(_ id: String, manifest: String, script: String) {
    let folder = AppPaths.extensions.appendingPathComponent(id)
    try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try! manifest.write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    try! script.write(to: folder.appendingPathComponent("content.js"), atomically: true, encoding: .utf8)
}
install("cmd-test", manifest: #"""
{"name":"Command Test","version":"1.0.0","author":"Test","description":"Exposes commands.","matches":["https://example.com/*"],
 "js":["content.js"],"permissions":["commands","shortcuts"]}
"""#, script: #"""
let counter = 0;
await satellite.commands.expose({
  id: 'greet', title: 'Greet someone', description: 'Says hello to a name.',
  arguments: [{ name: 'name', type: 'string', description: 'Who to greet', required: true },
              { name: 'times', type: 'number', description: 'How often' },
              { name: 'loud', type: 'boolean' },
              { name: 'mood', type: 'string', choices: ['happy', 'sad'] }],
}, ({ name, times, loud, mood }, context) => {
  counter += 1;
  const text = ('Hello, ' + name + '!').repeat(times || 1);
  return { text: loud ? text.toUpperCase() : text, mood: mood || null, caller: context.caller, counter, page: location.pathname };
});
await satellite.commands.expose({ id: 'fail', title: 'Always fails' }, async () => { throw new Error('nope, on purpose'); });
await satellite.commands.expose({ id: 'slow', title: 'Slow', agents: false }, async () => { await new Promise(r => setTimeout(r, 300)); return 'slow done'; });
await satellite.commands.expose({ id: 'mark', title: 'Mark the page', shortcut: 'Cmd+Ctrl+Alt+Shift+9' }, () => {
  document.documentElement.dataset.marked = String(Number(document.documentElement.dataset.marked || 0) + 1);
  return 'marked';
});
await satellite.shortcuts.register({ id: 'plain', title: 'A plain shortcut' }, () => {});
document.documentElement.dataset.ready = 'yes';
"""#)
install("cmd-caller", manifest: #"""
{"name":"Command Caller","version":"1.0.0","author":"Test","description":"Runs another extension's command.","matches":["https://example.com/*"],
 "js":["content.js"],"run_at":"document_idle","permissions":["commands"]}
"""#, script: #"""
// Waits for the other extension's commands, then runs and lists them, and writes what it got onto the page.
const report = (key, value) => { document.documentElement.dataset[key] = typeof value === 'string' ? value : JSON.stringify(value); };
for (let i = 0; i < 100 && !(await satellite.commands.list()).some(c => c.id === 'cmd-test/mark'); i++) await new Promise(r => setTimeout(r, 100));
try { report('callerRun', await satellite.commands.run('cmd-test/greet', { name: 'Cy' })); } catch (e) { report('callerRun', 'E ' + e.message); }
report('callerList', (await satellite.commands.list()).map(c => c.id).sort().join(','));
try { await satellite.commands.run('cmd-test/fail'); report('callerFail', 'resolved'); } catch (e) { report('callerFail', e.message); }
// Unexposing is its owner's: asking to unexpose another extension's command does nothing.
await satellite.commands.unexpose('mark');
report('callerDone', 'yes');
"""#)
install("cmd-nopermission", manifest: #"""
{"name":"No Permission","version":"1.0.0","author":"Test","description":"Has no commands permission.","matches":["https://example.com/*"],
 "js":["content.js"]}
"""#, script: #"""
try { await satellite.commands.expose({ id: 'x', title: 'X' }, () => 1); document.documentElement.dataset.noperm = 'exposed'; }
catch (e) { document.documentElement.dataset.noperm = String(e.message || e); }
"""#)

MainActor.assumeIsolated {
    ExtensionManager.shared.reload()
    for id in ["cmd-test", "cmd-caller", "cmd-nopermission"] {
        check(ExtensionManager.shared.info(id)?.error == nil, "\(id) loads (\(ExtensionManager.shared.info(id)?.error ?? "ok"))")
    }

    let pane = WebPane(name: "Example", url: nil)
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = pane.webView
    window.orderFrontRegardless()
    ExtensionCommands.shared.frontWebView = { pane.webView }
    let url = URL(string: "https://example.com/case/42")!
    pane.webView.loadHTMLString("<title>Example</title><p>page</p>", baseURL: url)
    // A first launch after a build starts Chromium's helpers cold (macOS checks their new signatures): allow for it.
    let loadStart = Date()
    wait(60) { ExtensionCommands.shared.command("cmd-test/mark") != nil }
    if ExtensionCommands.shared.command("cmd-test/mark") == nil {
        print("NOTE: the page didn't expose its commands within \(Int(Date().timeIntervalSince(loadStart)))s: url=\(pane.webView.url?.absoluteString ?? "nil") ready=\(pane.webView.isReady) loading=\(pane.webView.isLoading)")
    }

    func run(_ id: String, _ arguments: [String: Any] = [:], caller: ExtensionCommands.Caller = .agent) -> (value: Any?, error: String?) {
        var outcome: (Any?, String?) = (nil, "no answer")
        var done = false
        Task { @MainActor in
            do { outcome = (try await ExtensionCommands.shared.run(id, arguments: arguments, caller: caller), nil) }
            catch { outcome = (nil, error.localizedDescription) }
            done = true
        }
        wait(40) { done }
        return outcome
    }
    func page(_ body: String, in frame: FrameInfo? = nil, world: ContentWorld = .page) -> Any? {
        var value: Any?
        var done = false
        Task { @MainActor in
            value = try? await pane.webView.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: world)
            done = true
        }
        wait(40) { done }
        return value
    }

    // Exposing.
    let names = Set(ExtensionCommands.shared.commands.filter { $0.owner == "cmd-test" }.map(\.id))
    check(names == ["greet", "fail", "slow", "mark"], "the extension's commands are known: \(names.sorted())")
    check(page("return document.documentElement.dataset.noperm") as? String == "Permission denied: add \u{201C}commands\u{201D} to \u{201C}permissions\u{201D} in manifest.json",
          "without the commands permission, expose is refused")

    // Running, with arguments and a result.
    let greeted = run("cmd-test/greet", ["name": "Ada", "times": 2, "loud": true, "mood": "happy"])
    let result = greeted.value as? [String: Any]
    check(result?["text"] as? String == "HELLO, ADA!HELLO, ADA!", "a command runs with its arguments and returns its result: \(result?["text"] ?? greeted.error ?? "nil")")
    check(result?["caller"] as? String == "agent" && result?["page"] as? String == "/case/42", "the handler knows who called, and ran in the page in front")
    let counter = { (name: String) in run("cmd-test/greet", ["name": name]).value.flatMap { ($0 as? [String: Any])?["counter"] as? Int } ?? -1 }
    wait(20) { page("return document.documentElement.dataset.callerDone") as? String == "yes" }   // the other extension calls it too
    let first = counter("Bo"), second = counter("Bo")
    check(first > 0 && second == first + 1, "the handler runs once per call (\(first) then \(second))")

    // Arguments are checked before the handler runs.
    check(run("cmd-test/greet").error == "Missing argument \u{201C}name\u{201D}.", "a missing required argument is refused")
    check(run("cmd-test/greet", ["name": 3]).error == "Argument \u{201C}name\u{201D} must be text.", "a wrong type is refused")
    check(run("cmd-test/greet", ["name": "x", "times": "2"]).error == "Argument \u{201C}times\u{201D} must be a number.", "a number must be a number")
    check(run("cmd-test/greet", ["name": "x", "loud": 1]).error == "Argument \u{201C}loud\u{201D} must be true or false.", "a boolean must be true or false")
    check(run("cmd-test/greet", ["name": "x", "mood": "meh"]).error?.hasPrefix("Argument \u{201C}mood\u{201D} must be one of") == true, "a value outside the choices is refused")
    check(run("cmd-test/greet", ["name": "x", "colour": "red"]).error?.hasPrefix("Unknown argument \u{201C}colour\u{201D}") == true, "an unknown argument is refused")

    // Errors and who may run what.
    check(run("cmd-test/fail").error == "nope, on purpose", "a handler's error comes back as the error")
    check(run("cmd-test/nothing").error?.hasPrefix("No command \u{201C}cmd-test/nothing\u{201D}") == true, "an unknown command says so")
    check(run("cmd-test/slow").error?.contains("only be run by a person") == true, "a command with agents: false refuses agents")
    check(run("cmd-test/slow", caller: .person).value as? String == "slow done", "\u{2026}and runs for a person")

    // Another extension runs it, through satellite.commands.run, and lists it (it writes what it got on the page).
    wait(20) { page("return document.documentElement.dataset.callerDone") as? String == "yes" }
    let fromExtension = page("return document.documentElement.dataset.callerRun") as? String
    check(fromExtension?.contains("\"caller\":\"extension:cmd-caller\"") == true && fromExtension?.contains("Hello, Cy!") == true,
          "another extension runs it with satellite.commands.run and gets the result: \(fromExtension ?? "nil")")
    let listed = page("return document.documentElement.dataset.callerList") as? String
    check(listed?.contains("cmd-test/greet") == true && listed?.contains("cmd-test/mark") == true, "satellite.commands.list shows every extension's commands")
    check(page("return document.documentElement.dataset.callerFail") as? String == "nope, on purpose", "a failing command rejects the other extension's promise")
    check(ExtensionCommands.shared.command("cmd-test/mark") != nil, "an extension can't unexpose another extension's command")

    // The menu, Settings > Shortcuts and the palette (with the app's own commands, as the app sets them).
    let registry = ShortcutRegistry.shared
    let controller = MainWindowController(openSettings: {})
    registry.setAppCommands(BuiltInCommands.make(window: controller, app: AppActions(openSettings: {}, checkForUpdates: {}, closeTabOrWindow: {}, closeTitle: { "Close" })))
    check(registry.command("cmd-test/greet")?.title == "Greet someone" && registry.isExposedCommand("cmd-test/greet"),
          "each command is an entry of the Extensions menu and Settings > Shortcuts")
    check(registry.combo(for: "cmd-test/mark")?.text == "Cmd+Ctrl+Alt+Shift+9", "a command gets the default shortcut it asked for")
    check(registry.describe(for: "cmd-test").map { $0["id"] as? String } == ["plain"], "satellite.shortcuts.list still lists only shortcuts")
    registry.perform("cmd-test/mark")
    wait(5) { page("return document.documentElement.dataset.marked") as? String == "1" }
    check(page("return document.documentElement.dataset.marked") as? String == "1", "its menu entry (or shortcut) runs it, with no arguments")
    let entries = CommandPalette.entries()
    check(entries.first?.id.contains("/") == true, "the palette lists extensions' commands first")
    check(CommandPalette.filter(entries, "greet").first?.id == "cmd-test/greet", "typing finds a command by its title")
    check(CommandPalette.filter(entries, "command test mark").first?.id == "cmd-test/mark", "\u{2026}and by its extension's name")
    check(CommandPalette.filter(entries, "palette").contains { $0.id == "app.commandPalette" } && CommandPalette.filter(entries, "reload").contains { $0.id == "nav.reload" },
          "the palette also has the app's own commands")
    check(registry.combo(for: "app.commandPalette")?.text == "Cmd+Shift+P", "the palette opens with Cmd+Shift+P")

    // What agents see.
    let listing = ExtensionCommands.shared.listing(forAgents: true)
    check(listing.contains("`cmd-test/greet` \u{2014} Greet someone: Says hello to a name.") && listing.contains("`name` (string, required): Who to greet")
          && listing.contains("one of \u{201C}happy\u{201D}, \u{201C}sad\u{201D}"), "list_commands describes each command and its arguments")
    check(!listing.contains("cmd-test/slow"), "\u{2026}and leaves out commands agents can't run")
    check(ExtensionCommands.text(of: ["a": 1]).contains("\"a\" : 1") && ExtensionCommands.text(of: "plain") == "plain" && ExtensionCommands.text(of: nil) == "Done.",
          "results reach agents as text: strings as they are, objects as JSON")

    // Unexposing and turning the extension off.
    ExtensionCommands.shared.remove(owner: "cmd-test", id: "fail")   // what satellite.commands.unexpose('fail') asks for
    check(ExtensionCommands.shared.command("cmd-test/fail") == nil && registry.command("cmd-test/fail") == nil, "unexpose removes it, from the menu too")
    ExtensionManager.shared.setEnabled("cmd-test", false)
    check(ExtensionCommands.shared.commands.allSatisfy { $0.owner != "cmd-test" } && registry.command("cmd-test/greet") == nil,
          "turning the extension off removes its commands")
    ExtensionManager.shared.setEnabled("cmd-test", true)
    for id in ["cmd-test", "cmd-caller", "cmd-nopermission"] { try? fm.removeItem(at: AppPaths.extensions.appendingPathComponent(id)) }
}

print(failures == 0 ? "\nAll command checks passed." : "\n\(failures) command check(s) failed.")
exit(failures == 0 ? 0 : 1)
