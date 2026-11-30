import AppKit

/// The command palette (View > Command Palette, Cmd+Shift+P): type to find any command Satellite has, the app's own
/// and those extensions add (with `satellite.shortcuts` and `satellite.commands`), then Return to run it. Each row
/// shows where the command comes from and its shortcut. Esc or a click outside closes it.
@MainActor
final class CommandPalette: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = CommandPalette()

    struct Entry {
        let id: String
        let title: String
        /// The group ("Navigation") or, for an extension's command, the extension's name.
        let detail: String
        let shortcut: String?
        let isEnabled: Bool
        /// What the search matches against: title, detail and the extension's id.
        let haystack: String
    }

    private var panel: NSPanel?
    private let field = NSSearchField()
    private let table = NSTableView()
    private var all: [Entry] = []
    private(set) var shown: [Entry] = []
    private weak var previousKey: NSWindow?

    var isShowing: Bool { panel?.isVisible == true }

    // MARK: Entries

    /// Every command that can run now, the extensions' first (they are what the palette is for), then the app's.
    static func entries(_ registry: ShortcutRegistry = .shared) -> [Entry] {
        registry.commands.compactMap { command -> Entry? in
            if command.isFixed, case .responder = command.action { return nil }   // Copy, Paste... act on a text field
            let detail: String
            if let owner = command.owner {
                detail = ExtensionManager.shared.info(owner)?.displayName ?? owner
            } else {
                detail = command.group
            }
            let probe = NSMenuItem(title: command.title, action: nil, keyEquivalent: "")
            let enabled = command.validate.map { $0(probe) } ?? true
            let title = probe.title.isEmpty ? command.title : probe.title
            return Entry(id: command.id, title: title, detail: detail, shortcut: registry.combo(for: command.id)?.glyphs,
                         isEnabled: enabled, haystack: [title, detail, command.owner ?? ""].joined(separator: " ").lowercased())
        }
        .sorted { ($0.id.contains("/") ? 0 : 1) < ($1.id.contains("/") ? 0 : 1) }
    }

    /// The entries that match `query`: every word in it appears somewhere (title, source), best first: title starts
    /// with the query, then a word of the title does, then anywhere.
    static func filter(_ entries: [Entry], _ query: String) -> [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return entries }
        let matches = entries.filter { entry in words.allSatisfy { entry.haystack.contains($0) } }
        func rank(_ entry: Entry) -> Int {
            let title = entry.title.lowercased()
            let joined = words.joined(separator: " ")
            if title.hasPrefix(joined) { return 0 }
            if title.split(separator: " ").contains(where: { $0.hasPrefix(words[0]) }) { return 1 }
            return 2
        }
        return matches.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    // MARK: Showing

    func show(over window: NSWindow?) {
        if isShowing { return close() }
        previousKey = window ?? NSApp.keyWindow
        all = Self.entries()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        field.stringValue = ""
        apply()
        if let parent = previousKey {
            let frame = parent.frame
            let size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 90))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func close() {
        panel?.orderOut(nil)
        previousKey?.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
                             styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.onResign = { [weak self] in self?.panel?.orderOut(nil) }

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        panel.contentView = effect

        field.placeholderString = "Search commands"
        field.font = .systemFont(ofSize: 17)
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.focusRingType = .none
        field.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("command"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 30
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(runSelected)
        table.action = #selector(runClicked)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        effect.addSubview(field)
        effect.addSubview(scroll)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            field.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -8),
        ])
        return panel
    }

    // MARK: Searching and running

    private func apply() {
        shown = Self.filter(all, field.stringValue)
        table.reloadData()
        if let first = shown.firstIndex(where: \.isEnabled) {
            table.selectRowIndexes([first], byExtendingSelection: false)
            table.scrollRowToVisible(first)
        }
    }

    func controlTextDidChange(_ obj: Notification) { apply() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): runSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): close(); return true
        default: return false
        }
    }

    private func move(_ step: Int) {
        guard !shown.isEmpty else { return }
        let next = max(0, min(shown.count - 1, table.selectedRow + step))
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    @objc private func runClicked() {
        // A single click runs it, as in other palettes; the field keeps the keyboard.
        runSelected()
    }

    @objc func runSelected() {
        let row = table.selectedRow
        guard shown.indices.contains(row), shown[row].isEnabled else { return NSSound.beep() }
        let id = shown[row].id
        close()
        // After the palette is gone, so the command acts on the window that was in front.
        DispatchQueue.main.async { ShortcutRegistry.shared.perform(id) }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = shown[row]
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: entry.title)
        title.font = .systemFont(ofSize: 13)
        title.textColor = entry.isEnabled ? .labelColor : .tertiaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: entry.detail)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let shortcut = NSTextField(labelWithString: entry.shortcut ?? "")
        shortcut.font = .systemFont(ofSize: 12)
        shortcut.textColor = .secondaryLabelColor
        for view in [title, detail, shortcut] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            detail.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 8),
            detail.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            shortcut.leadingAnchor.constraint(greaterThanOrEqualTo: detail.trailingAnchor, constant: 8),
            shortcut.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            shortcut.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { shown[row].isEnabled }
}

/// A panel that takes the keyboard (borderless-looking panels don't by default) and closes when it loses focus.
private final class KeyPanel: NSPanel {
    var onResign: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        onResign?()
    }
}
