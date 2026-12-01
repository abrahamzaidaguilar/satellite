import AppKit

/// A Claude Code skill found in the personal skills folder (`~/.claude/skills/<id>/SKILL.md`).
struct InstalledSkill: Equatable {
    /// The folder name, which is what is typed after the slash (`/case-first-contact`).
    let id: String
    let name: String
    let summary: String
}

/// "Run Claude Skill on This" in a page's right-click menu: with text selected, pick one of the skills you have
/// installed and Satellite puts `/<skill> <the selection>` at the prompt of the Claude terminal in the side panel,
/// instead of copying the text and typing the command there. Like "Ask About This", it never presses Return.
enum SkillContextMenu {
    /// How many skills the submenu lists (the rest are typed by hand).
    static let maxShown = 30

    /// The skills in `root`, by folder name. Folders that start with a dot, or without a SKILL.md, are not skills.
    static func installedSkills(in root: URL = AppPaths.skills) -> [InstalledSkill] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            let id = folder.lastPathComponent
            let file = folder.appendingPathComponent("SKILL.md")
            guard !id.hasPrefix("."), isValidSkillID(id), fm.fileExists(atPath: file.path) else { return nil }
            let meta = SkillMeta.read(file)
            return InstalledSkill(id: id, name: meta.name ?? id, summary: meta.description ?? "")
        }
        .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// The line that goes to the terminal: the command, then the selection on one line (a case number, a name). Line
    /// breaks and runs of spaces become single spaces, and anything past `limit` characters is dropped.
    static func commandLine(skill: String, selection: String, limit: Int = 2000) -> String {
        let words = selection.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        let text = words.count > limit ? String(words.prefix(limit)) : words
        return text.isEmpty ? "/\(skill)" : "/\(skill) \(text)"
    }

    /// Adds the submenu after the assistants' "Ask About This" items (or at the top when there are none). Nothing is
    /// added without a selection, on an assistant's own page, without a terminal to run it in, or without skills.
    static func extend(_ menu: NSMenu, hasSelection: Bool, isAssistantPage: Bool, hasTerminal: Bool, skills: [InstalledSkill],
                       run: @escaping (InstalledSkill) -> Void) {
        guard hasSelection, !isAssistantPage, hasTerminal, !skills.isEmpty else { return }
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for skill in skills.prefix(maxShown) {
            let item = ClosureMenuItem(title: "/\(skill.id)") { run(skill) }
            item.toolTip = skill.summary.isEmpty ? skill.name : skill.summary
            submenu.addItem(item)
        }
        if skills.count > maxShown {
            let more = NSMenuItem(title: "\u{2026}and \(skills.count - maxShown) more (type them in the terminal)", action: nil, keyEquivalent: "")
            more.isEnabled = false
            submenu.addItem(more)
        }
        let holder = NSMenuItem(title: "Run Claude Skill on This", action: nil, keyEquivalent: "")
        holder.submenu = submenu
        // The assistants' block ("Ask ... About This", then a separator) comes first, when it is there.
        if let first = menu.items.first, first.title.hasPrefix("Ask "), let end = menu.items.firstIndex(where: { $0.isSeparatorItem }) {
            menu.insertItem(holder, at: end)
        } else {
            menu.insertItem(holder, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
    }
}
