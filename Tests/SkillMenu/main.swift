// "Run Claude Skill on This" in the page's right-click menu: which skills are listed, the line that goes to the terminal,
// and where the submenu goes. Run by scripts/test-skill-menu.sh. No browser is needed: it is menus and files.
import AppKit

_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); if !ok { failures += 1 } }

MainActor.assumeIsolated {
    // The skills folder: skills, and things that are not.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-menu-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func skill(_ folder: String, _ text: String?) {
        let dir = root.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let text { try? text.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8) }
    }
    skill("case-first-contact", "---\nname: Case First Contact\ndescription: \"Draft the first reply\"\n---\nBody")
    skill("case-queue", "No frontmatter at all")
    skill("alpha-2", "---\nname: Alpha\n---\n")
    skill("alpha-10", "---\nname: Alpha ten\n---\n")
    skill(".installing-x", "---\nname: Half installed\n---\n")      // a download in progress
    skill("Bad Name", "---\nname: Bad\n---\n")                        // not a valid skill id
    skill("no-skill-file", nil)                                       // a folder without SKILL.md
    try? "just a file".write(to: root.appendingPathComponent("readme.md"), atomically: true, encoding: .utf8)

    let skills = SkillContextMenu.installedSkills(in: root)
    check(skills.map(\.id) == ["alpha-2", "alpha-10", "case-first-contact", "case-queue"], "lists only real skills, in natural order (\(skills.map(\.id)))")
    check(skills.first { $0.id == "case-first-contact" }.map { $0.name == "Case First Contact" && $0.summary == "Draft the first reply" } == true, "reads a skill's name and description")
    check(skills.first { $0.id == "case-queue" }.map { $0.name == "case-queue" && $0.summary.isEmpty } == true, "a skill without frontmatter is named after its folder")
    check(SkillContextMenu.installedSkills(in: root.appendingPathComponent("missing")).isEmpty, "a missing skills folder is just empty")

    // The line for the terminal.
    check(SkillContextMenu.commandLine(skill: "case-first-contact", selection: "00123456") == "/case-first-contact 00123456", "a case number goes after the command")
    check(SkillContextMenu.commandLine(skill: "s", selection: "  a\n\n b \t c  ") == "/s a b c", "line breaks and runs of spaces become single spaces")
    check(SkillContextMenu.commandLine(skill: "s", selection: " \n ") == "/s", "an empty selection leaves just the command")
    check(SkillContextMenu.commandLine(skill: "s", selection: String(repeating: "x", count: 50), limit: 10) == "/s " + String(repeating: "x", count: 10), "a very long selection is cut")

    // The menu.
    func menu(_ items: [NSMenuItem]) -> NSMenu { let m = NSMenu(); items.forEach(m.addItem); return m }
    func titles(_ m: NSMenu) -> [String] { m.items.map { $0.isSeparatorItem ? "-" : $0.title } }
    var ran: [String] = []
    func extend(_ m: NSMenu, selection: Bool = true, assistantPage: Bool = false, terminal: Bool = true, with list: [InstalledSkill]? = nil) {
        SkillContextMenu.extend(m, hasSelection: selection, isAssistantPage: assistantPage, hasTerminal: terminal, skills: list ?? skills) { ran.append($0.id) }
    }
    let ask = { NSMenuItem(title: "Ask Claude About This", action: nil, keyEquivalent: "") }
    let back = { NSMenuItem(title: "Back", action: nil, keyEquivalent: "") }

    let withAsk = menu([ask(), .separator(), back()])
    extend(withAsk)
    check(titles(withAsk) == ["Ask Claude About This", "Run Claude Skill on This", "-", "Back"], "the submenu goes inside the assistants' block (\(titles(withAsk)))")

    let alone = menu([back()])
    extend(alone)
    check(titles(alone) == ["Run Claude Skill on This", "-", "Back"], "with no assistants' block it goes on top, with a separator (\(titles(alone)))")

    for (what, m) in [("without a selection", { () -> NSMenu in let m = menu([back()]); extend(m, selection: false); return m }()),
                      ("on an assistant's own page", { () -> NSMenu in let m = menu([back()]); extend(m, assistantPage: true); return m }()),
                      ("without a terminal assistant", { () -> NSMenu in let m = menu([back()]); extend(m, terminal: false); return m }()),
                      ("without skills", { () -> NSMenu in let m = menu([back()]); extend(m, with: []); return m }())] {
        check(titles(m) == ["Back"], "nothing is added \(what)")
    }

    let sub = withAsk.items[1].submenu!
    check(sub.items.map(\.title) == ["/alpha-2", "/alpha-10", "/case-first-contact", "/case-queue"], "each skill is an item named like the command")
    check(sub.items[2].toolTip == "Draft the first reply" && sub.items[3].toolTip == "case-queue", "with its description as the tooltip")
    NSApp.sendAction(sub.items[2].action!, to: sub.items[2].target, from: sub.items[2])
    check(ran == ["case-first-contact"], "choosing one runs that skill")

    let many = (1...35).map { InstalledSkill(id: "skill-\($0)", name: "S\($0)", summary: "") }
    let big = menu([back()])
    extend(big, with: many)
    let bigSub = big.items[0].submenu!
    check(bigSub.items.count == SkillContextMenu.maxShown + 1 && bigSub.items.last?.isEnabled == false && bigSub.items.last?.title.contains("5 more") == true, "a long list stops at \(SkillContextMenu.maxShown) and says how many more")
}
print(failures == 0 ? "All skill menu checks passed." : "\(failures) skill menu check(s) FAILED.")
exit(failures == 0 ? 0 : 1)
