// Checks that the extensions of satellite-extensions (and orgcs-remote) expose their commands in Satellite. Run by
// scripts/test-store-commands.sh, which copies them into a throwaway SATELLITE_HOME. Their pages are OrgCS, which
// these checks don't sign in to, so the page here is a local stand-in at an OrgCS address: the extensions load and
// expose their commands; the ones that need the real page (Omni-Channel, case lists) are only checked to fail
// cleanly, with a message, rather than hang or pretend to work. No network.
import AppKit

let app = SatelliteApplication.shared
app.setActivationPolicy(.accessory)
WebEngine.startForChecks()
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); fflush(stdout); if !ok { failures += 1 } }
func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
func wait(_ seconds: Double = 15, until done: () -> Bool) { let end = Date().addingTimeInterval(seconds); while !done(), Date() < end { pump(0.05) } }

/// The commands each extension should expose, by extension id.
let expected: [String: Set<String>] = [
    "astroverse": ["toggle-chat", "reset-bubble", "read-messages", "send-message"],
    "customer-sentinent-analysis": ["show-details", "get-sentiment"],
    "declutter": ["followups-open", "followups-refresh", "followups-due", "tabs-close-others", "tabs-close-all",
                  "missing-summaries", "sidebar-toggle", "cards-expand-all"],
    "hello-badge": ["visits", "toggle-badge", "reset-visits"],
    "quick-link": ["open", "set-link"],
    "orgcs-remote": ["link-device", "schedule", "remote-info", "close-tab", "refresh-list", "search-list",
                     "omni-available-case", "omni-available-voice", "omni-break", "omni-lunch", "omni-meeting", "omni-offline",
                     "omni-set", "omni-status", "schedule-list", "devices"],
]

MainActor.assumeIsolated {
    ExtensionManager.shared.reload()
    for info in ExtensionManager.shared.extensions {
        check(info.error == nil, "\(info.id) loads (\(info.error ?? "ok"))")
    }
    let present = Set(ExtensionManager.shared.extensions.map(\.id))
    for id in expected.keys where !present.contains(id) { check(false, "\(id) is installed for the checks") }

    // An OrgCS address, answered locally, and a Salesforce one for Hello Badge (which also matches it).
    let pane = WebPane(name: "OrgCS", url: nil)
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = pane.webView
    window.orderFrontRegardless()
    ExtensionCommands.shared.frontWebView = { pane.webView }
    let orgcs = URL(string: "https://orgcs.lightning.force.com/lightning/page/home")!
    pane.webView.loadHTMLString("<title>Home | Salesforce</title><body><p>OrgCS stand-in</p></body>", baseURL: orgcs)

    @MainActor func exposed(_ id: String) -> Set<String> { Set(ExtensionCommands.shared.commands.filter { $0.owner == id }.map(\.id)) }
    wait(60) { expected.allSatisfy { present.contains($0.key) ? expected[$0.key]!.isSubset(of: exposed($0.key)) : true } }
    for (id, names) in expected.sorted(by: { $0.key < $1.key }) where present.contains(id) {
        let got = exposed(id)
        check(names.isSubset(of: got), "\(id) exposes \(names.count) commands (missing: \(names.subtracting(got).sorted()))")
        for command in ExtensionCommands.shared.commands where command.owner == id {
            check(!command.description.isEmpty, "\(id)/\(command.id) says what it does")
        }
    }
    check(ShortcutRegistry.shared.combo(for: "orgcs-remote/omni-available-case")?.text == "Ctrl+Alt+1",
          "orgcs-remote's status commands keep their shortcuts (Ctrl+Alt+1)")
    check(!ShortcutRegistry.shared.describe(for: "orgcs-remote").contains { $0["id"] as? String == "omni-break" },
          "\u{2026}as commands, not as shortcuts too")

    @MainActor func run(_ id: String, _ arguments: [String: Any] = [:], caller: ExtensionCommands.Caller = .agent) -> (value: Any?, error: String?) {
        var outcome: (Any?, String?) = (nil, "no answer")
        var done = false
        Task { @MainActor in
            do { outcome = (try await ExtensionCommands.shared.run(id, arguments: arguments, caller: caller), nil) }
            catch { outcome = (nil, error.localizedDescription) }
            done = true
        }
        wait(45) { done }
        return outcome
    }

    // Commands that need nothing from the real OrgCS.
    let visits = run("hello-badge/visits").value as? [String: Any]
    check((visits?["visits"] as? Int ?? 0) >= 1, "Hello Badge: visits returns the count (\(visits?["visits"] ?? "nil"))")
    check(run("hello-badge/toggle-badge", ["visible": false]).value as? String == "The badge is hidden.", "Hello Badge: toggle-badge hides it")
    check(run("hello-badge/reset-visits").value as? String == "Visit count reset."
          && (run("hello-badge/visits").value as? [String: Any])?["visits"] as? Int == 0, "Hello Badge: reset-visits resets it")

    check(run("astroverse/toggle-chat", ["open": true]).value as? String == "The Astroverse chat is open.", "Astroverse: toggle-chat opens the chat")
    check(run("astroverse/toggle-chat", ["open": false]).value as? String == "The Astroverse chat is closed.", "\u{2026}and closes it")
    let recent = run("astroverse/read-messages", ["count": 5]).value as? [String: Any]
    check(recent?["messages"] is [Any], "Astroverse: read-messages returns the recent messages")
    check(run("astroverse/send-message", ["text": "hi"]).error?.contains("only be run by a person") == true, "Astroverse: agents can't post in the public room")

    let schedule = run("orgcs-remote/schedule-list").value as? [String: Any]
    check(schedule?["rules"] is [Any], "orgcs-remote: schedule-list returns the schedule")
    let status = run("orgcs-remote/omni-status").value as? [String: Any]
    check(status?["loaded"] as? Bool == false && (status?["statuses"] as? [String])?.contains("Break") == true,
          "orgcs-remote: omni-status says Omni-Channel isn't loaded here, and lists the statuses")
    check(run("orgcs-remote/omni-set", ["status": "Break"]).error?.contains("Omni-Channel isn’t loaded") == true,
          "orgcs-remote: omni-set fails with a reason where Omni-Channel isn't loaded")
    check(run("orgcs-remote/omni-set", ["status": "Coffee"]).error?.hasPrefix("Argument \u{201C}status\u{201D} must be one of") == true,
          "orgcs-remote: omni-set only takes real statuses")
    check(run("orgcs-remote/refresh-list").error == "No list view is on screen in OrgCS.", "orgcs-remote: refresh-list says when there's no list")
    check((run("orgcs-remote/remote-info").value as? [String: Any])?["state"] != nil, "orgcs-remote: remote-info returns the connection state")
    check(run("orgcs-remote/link-device").error?.contains("only be run by a person") == true, "orgcs-remote: agents can't start linking a device")

    check(run("declutter/sidebar-toggle", ["side": "left", "collapsed": true]).value as? String == "The left sidebar collapsed.", "Declutter: sidebar-toggle collapses a sidebar")
    check(run("declutter/sidebar-toggle", ["side": "left", "collapsed": false]).value as? String == "The left sidebar expanded.", "\u{2026}and expands it")
    check(run("declutter/cards-expand-all").value as? String == "No cards were collapsed.", "Declutter: cards-expand-all")
    check(run("declutter/tabs-close-others").error?.contains("No console tab") == true, "Declutter: tabs-close-others says when there are no console tabs")
    check(run("declutter/tabs-close-all").error?.contains("only be run by a person") == true, "Declutter: agents can't close every tab")
    // These query Salesforce, which these checks aren't signed in to: they must fail with a message, not hang.
    let due = run("declutter/followups-due")
    check(due.error != nil && due.error != "no answer", "Declutter: followups-due fails cleanly without a Salesforce session (\(due.error ?? "no error"))")
    let sentiment = run("customer-sentinent-analysis/get-sentiment")
    check(sentiment.error?.contains("isn’t a Case or Contact page") == true, "Customer Sentiment: get-sentiment needs a case page or number")
    check(run("customer-sentinent-analysis/get-sentiment", ["caseNumber": "abc"]).error == "“abc” isn’t a case number.", "\u{2026}and a real case number")

    // Quick Link runs in its background page, with no page open.
    let quick = run("quick-link/set-link", ["url": "http://not-https.example"])
    check(quick.error == "The address must start with https://", "Quick Link: set-link checks the address (runs in its background script)")

    // What agents see, all of it.
    let listing = ExtensionCommands.shared.listing(forAgents: true)
    check(listing.contains("`orgcs-remote/omni-set`") && listing.contains("`declutter/followups-due`") && !listing.contains("`orgcs-remote/link-device`"),
          "list_commands lists every extension's agent commands")
    print("\n" + listing.split(separator: "\n").prefix(12).joined(separator: "\n") + "\n\u{2026}")
}

print(failures == 0 ? "\nAll store command checks passed." : "\n\(failures) store command check(s) failed.")
exit(failures == 0 ? 0 : 1)
