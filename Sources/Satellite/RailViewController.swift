import AppKit

/// A sidebar button: SF Symbol above a small label, both centered in a fixed-size tile,
/// with a rounded highlight when selected and an optional badge.
final class RailButton: NSControl {
    /// The right-click menu, made when it opens so it describes the page the app shows now.
    var makeMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        makeMenu?() ?? super.menu(for: event)
    }

    static let size = NSSize(width: 64, height: 52)

    var isSelected = false {
        didSet { refreshAppearance() }
    }

    /// Compact tiles sit in the top bar: icon and label side by side, as wide as they need to be.
    private let compact: Bool
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    /// The name under the icon.
    var title: String { label.stringValue }
    private let badgePill = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")

    init(title: String, symbol: String, tooltip: String, badge: String?, compact: Bool = false, iconOnly: Bool = false) {
        self.compact = compact
        super.init(frame: NSRect(origin: .zero, size: Self.size))

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: compact ? 12 : 10, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = compact ? .horizontal : .vertical
        stack.alignment = compact ? .centerY : .centerX
        stack.spacing = compact ? 6 : 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        badgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgePill.wantsLayer = true
        badgePill.layer?.backgroundColor = NSColor.systemRed.cgColor
        badgePill.layer?.cornerRadius = 7
        badgePill.translatesAutoresizingMaskIntoConstraints = false
        badgePill.addSubview(badgeLabel)
        addSubview(badgePill)

        // Every icon gets the same slot, so differently shaped symbols line up.
        var layout: [NSLayoutConstraint]
        if compact {
            layout = [
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 22),
                iconView.heightAnchor.constraint(equalToConstant: 20),
                heightAnchor.constraint(equalToConstant: 30),
            ]
        } else {
            layout = [
                stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -2),
                iconView.widthAnchor.constraint(equalToConstant: 30),
                iconView.heightAnchor.constraint(equalToConstant: 24),
                widthAnchor.constraint(equalToConstant: Self.size.width),
                heightAnchor.constraint(equalToConstant: Self.size.height),
            ]
        }
        NSLayoutConstraint.activate(layout + [
            badgeLabel.leadingAnchor.constraint(equalTo: badgePill.leadingAnchor, constant: 4),
            badgeLabel.trailingAnchor.constraint(equalTo: badgePill.trailingAnchor, constant: -4),
            badgeLabel.topAnchor.constraint(equalTo: badgePill.topAnchor, constant: 1),
            badgeLabel.bottomAnchor.constraint(equalTo: badgePill.bottomAnchor, constant: -1),
            badgePill.widthAnchor.constraint(greaterThanOrEqualTo: badgePill.heightAnchor),
            badgePill.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: -8),
            badgePill.topAnchor.constraint(equalTo: iconView.topAnchor, constant: -5),
        ])

        wantsLayer = true
        layer?.cornerRadius = compact ? 8 : 9
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        configure(title: title, symbol: symbol, tooltip: tooltip, badge: badge, iconOnly: iconOnly)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    /// `iconOnly` hides the label (the name stays in the tooltip and the accessibility label) and enlarges the icon a little.
    func configure(title: String, symbol: String, tooltip: String, badge: String?, iconOnly: Bool = false) {
        let config = NSImage.SymbolConfiguration(pointSize: compact ? (iconOnly ? 17 : 15) : (iconOnly ? 23 : 19), weight: .regular)
        iconView.image = (NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                          ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil))?
            .withSymbolConfiguration(config)
        label.stringValue = title
        label.isHidden = iconOnly
        toolTip = tooltip
        badgeLabel.stringValue = badge ?? ""
        badgePill.isHidden = badge == nil
        setAccessibilityLabel(badge.map { "\(title), \($0)" } ?? title)
        refreshAppearance()
    }

    // The icon and label are decoration; the whole tile is the click target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        alphaValue = 0.6
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            alphaValue = inside ? 0.6 : 1
            if next.type == .leftMouseUp {
                alphaValue = 1
                if inside { sendAction(action, to: target) }
                return
            }
        }
        alphaValue = 1
    }

    override func accessibilityPerformPress() -> Bool {
        sendAction(action, to: target)
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        let tint: NSColor = isSelected ? .controlAccentColor : .secondaryLabelColor
        iconView.contentTintColor = tint
        label.textColor = tint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
                : NSColor.clear.cgColor
        }
    }
}

final class RailViewController: NSViewController {
    /// Vertical is the rail down the left side; horizontal is the same buttons along the top of the window.
    enum Orientation { case vertical, horizontal }

    let orientation: Orientation

    init(orientation: Orientation = .vertical) {
        self.orientation = orientation
        groupsButton = RailButton(title: "Groups", symbol: "square.grid.2x2", tooltip: "Tab Groups", badge: nil,
                                  compact: orientation == .horizontal)
        shellButton = RailButton(title: "Shell", symbol: "chevron.left.forwardslash.chevron.right",
                                 tooltip: "Satellite Shell  \u{2303}`", badge: nil, compact: orientation == .horizontal)
        super.init(nibName: nil, bundle: nil)
        shellButton.isHidden = !ShellButtonSetting.isShown
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let hidden = !ShellButtonSetting.isShown
                if self.shellButton.isHidden != hidden { self.shellButton.isHidden = hidden }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    var onSelect: ((String) -> Void)?
    var onOpenSettings: (() -> Void)?
    /// A fixed entry, like Settings: not an app, nothing to configure, always there.
    var onOpenGroups: (() -> Void)?
    /// Shows or hides the Satellite shell. Its button can be turned off in Settings > General.
    var onToggleShell: (() -> Void)?
    /// The right-click menu of an app, by id.
    var menuForApp: ((String) -> NSMenu?)?

    private var items: [SidebarItem] = []
    private var buttons: [RailButton] = []
    private var selectedID: String?
    private let stack = NSStackView()
    private let groupsButton: RailButton
    private let shellButton: RailButton

    /// Highlights Groups, while the list of groups or one group is shown (then no app is selected).
    func setGroupsSelected(_ selected: Bool) {
        groupsButton.isSelected = selected
    }

    /// Highlights Shell while the shell is open.
    func setShellShown(_ shown: Bool) {
        shellButton.isSelected = shown
    }

    override func loadView() {
        if orientation == .horizontal { return loadHorizontalView() }
        let root = NSView()

        stack.orientation = .vertical
        stack.spacing = 6
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        let groups = groupsButton
        groups.target = self
        groups.action = #selector(groupsClicked)
        let shell = shellButton
        shell.target = self
        shell.action = #selector(shellClicked)

        let settings = makeSettingsButton()
        // Shell, Groups, Settings from the top; a hidden Shell takes no room, so Groups stays right above Settings.
        let fixed = NSStackView(views: [shell, groups, settings])
        fixed.orientation = .vertical
        fixed.spacing = 4
        fixed.alignment = .centerX
        fixed.detachesHiddenViews = true
        fixed.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        root.addSubview(fixed)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 8),
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            fixed.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            fixed.centerXAnchor.constraint(equalTo: root.centerXAnchor),
        ])
        view = root
    }

    private func makeSettingsButton() -> RailButton {
        let settings = RailButton(title: "Settings", symbol: "gearshape", tooltip: "Settings  \u{2318},", badge: nil,
                                  compact: orientation == .horizontal)
        settings.target = self
        settings.action = #selector(settingsClicked)
        return settings
    }

    /// The top bar: apps from the leading edge, Groups and Settings at the trailing one.
    private func loadHorizontalView() {
        let barHeight: CGFloat = 40
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: barHeight))
        root.autoresizingMask = [.width]

        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false

        let groups = groupsButton
        groups.target = self
        groups.action = #selector(groupsClicked)
        let shell = shellButton
        shell.target = self
        shell.action = #selector(shellClicked)
        let trailing = NSStackView(views: [shell, groups, makeSettingsButton()])
        trailing.orientation = .horizontal
        trailing.spacing = 4
        trailing.alignment = .centerY
        trailing.detachesHiddenViews = true
        trailing.translatesAutoresizingMaskIntoConstraints = false
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        root.addSubview(trailing)
        root.addSubview(separator)
        // Many apps in a narrow window overflow rather than fight the trailing buttons, so this one gives way.
        let gap = stack.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -12)
        gap.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -0.5),
            gap,
            trailing.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            trailing.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -0.5),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }

    /// Shows `newItems`. When only names, icons or badges changed the existing buttons are updated in place.
    func setItems(_ newItems: [SidebarItem]) {
        if newItems.map(\.id) == items.map(\.id), buttons.count == newItems.count {
            for (index, item) in newItems.enumerated() { configure(buttons[index], item: item, index: index) }
        } else {
            for button in buttons {
                stack.removeArrangedSubview(button)
                button.removeFromSuperview()
            }
            buttons = newItems.enumerated().map { index, item in
                let button = RailButton(title: item.name, symbol: item.symbol, tooltip: "", badge: item.badge,
                                        compact: orientation == .horizontal)
                button.target = self
                button.action = #selector(appClicked(_:))
                configure(button, item: item, index: index)
                return button
            }
            buttons.forEach(stack.addArrangedSubview)
        }
        items = newItems
        applySelection()
    }

    func setSelected(_ id: String?) {
        selectedID = id
        applySelection()
    }

    private func configure(_ button: RailButton, item: SidebarItem, index: Int) {
        button.tag = index
        var tooltip = item.name
        if index < 9 { tooltip += "  \u{2318}\(index + 1)" }
        if let owner = item.owner { tooltip += "\nAdded by the \(owner) extension" }
        button.configure(title: item.name, symbol: item.symbol, tooltip: tooltip, badge: item.badge, iconOnly: item.iconOnly)
        let id = item.id
        button.makeMenu = { [weak self] in self?.menuForApp?(id) }
    }

    private func applySelection() {
        for (index, button) in buttons.enumerated() { button.isSelected = items.indices.contains(index) && items[index].id == selectedID }
    }

    @objc private func appClicked(_ sender: NSControl) {
        guard items.indices.contains(sender.tag) else { return }
        onSelect?(items[sender.tag].id)
    }

    @objc private func settingsClicked() {
        onOpenSettings?()
    }

    @objc private func groupsClicked() {
        onOpenGroups?()
    }

    @objc private func shellClicked() {
        onToggleShell?()
    }
}

/// Settings > General > "Show the Satellite Shell button": the shell itself stays in the View menu, the command
/// palette and on its shortcut either way.
enum ShellButtonSetting {
    static let key = "showShellButton"
    static var isShown: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}
