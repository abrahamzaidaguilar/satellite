import AppKit
import CEFKit

/// The application object. It reads key presses before AppKit does, so shortcuts can be told apart exactly
/// (see `ShortcutRegistry.intercept`). `SATApplication` is what Chromium needs of it: it tracks event sending, and
/// quitting closes every browser before the app ends (main.swift does the rest).
final class SatelliteApplication: SATApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, ShortcutRegistry.shared.intercept(event) { return }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainController: MainWindowController?
    private let shortcuts = ShortcutRegistry.shared
    private var observers: [NSObjectProtocol] = []

    private let appMenu = NSMenu(title: ProcessInfo.processInfo.processName)
    private let fileMenu = NSMenu(title: "File")
    private let editMenu = NSMenu(title: "Edit")
    private let viewMenu = NSMenu(title: "View")
    private let extensionsMenu = NSMenu(title: "Extensions")
    private let windowMenu = NSMenu(title: "Window")
    private var extensionsItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppAppearance.apply()   // before any window, so nothing opens in the wrong appearance
        _ = AppPaths.aiWorkspace   // create ~/AI so the Claude terminal starts there (one-time trust), not in home
        UIRegistry.shared.configure(AppsModel.shared.config)
        ExtensionManager.shared.reload()

        let controller = MainWindowController(openSettings: { [weak self] in self?.openSettings() })
        mainController = controller
        SettingsWindowController.shared.onReloadPages = { [weak controller] in controller?.reloadAllPages() }
        SettingsWindowController.shared.currentPageURL = { [weak controller] in controller?.currentPageURL }
        MCPBridge.shared.mainController = controller
        SatelliteShell.shared.mainController = controller
        SatelliteShell.shared.onClose = { [weak controller] in if controller?.isShellShown == true { controller?.toggleShell() } }
        MCPBridge.shared.applyMode()   // starts the MCP server unless an administrator has set mcp=off
        ManagementClient.shared.start()   // enrolls automatically if this build carries an admin profile

        shortcuts.setAppCommands(BuiltInCommands.make(window: controller, app: AppActions(
            openSettings: { [weak self] in self?.openSettings() },
            checkForUpdates: { [weak self] in self?.checkForUpdates() },
            closeTabOrWindow: { [weak self] in self?.closeTabOrWindow() },
            closeTitle: { [weak self] in self?.closeTitle ?? "Close" })))
        shortcuts.frontWebView = { [weak controller] in
            guard let controller, controller.hasKeyWindow, let pane = controller.activePane, pane.didCreateView else { return nil }
            return pane.webView
        }
        // Commands run from an agent or the palette, so Satellite's window needn't be in front: the page it shows is.
        ExtensionCommands.shared.frontWebView = { [weak controller] in
            guard let pane = controller?.currentWebsitePane, pane.didCreateView else { return nil }
            return pane.webView
        }
        syncSidebarShortcuts()

        buildMenu()
        observers = [
            NotificationCenter.default.addObserver(forName: UIRegistry.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncSidebarShortcuts() }
            },
            NotificationCenter.default.addObserver(forName: ShortcutRegistry.changed, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.populateMenus() }
            },
        ]
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        UpdateChecker.shared.startPeriodicChecks()
        FIDODeviceMonitor.shared.start()
        ExtensionWatcher.shared.start()
    }

    // The window closes but sessions stay alive; the Dock icon reopens it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting closes the browsers and ends Chromium's message loop (SATApplication), so AppKit never sends
    /// applicationWillTerminate; main.swift calls this once the loop has ended.
    @MainActor func prepareToQuit() { MCPBridge.shared.stop() }

    /// For tasks the administrator queues (ManagementTasks).
    @MainActor func reloadAllPagesForAdmin() { mainController?.reloadAllPages() }
    @MainActor func openForAdmin(_ url: URL) { mainController?.openForAdmin(url) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The assistants can be open in a window of their own while the main window is closed.
        if !flag || mainController?.window?.isVisible == false { mainController?.showWindow(nil) }
        return true
    }

    // MARK: Actions

    private func openSettings() { SettingsWindowController.shared.present() }
    private func checkForUpdates() { Task { @MainActor in UpdateChecker.shared.check(silent: false) } }

    private var hasClosableTab: Bool {
        NSApp.keyWindow === mainController?.window && mainController?.hasClosableTab == true
    }
    private var closeTitle: String { hasClosableTab ? "Close Tab" : "Close" }

    /// Closes the current tab if there is one to close, otherwise the window in front.
    private func closeTabOrWindow() {
        if NSApp.keyWindow === mainController?.window, mainController?.closeCurrentTab() == true { return }
        NSApp.keyWindow?.performClose(nil)
    }

    /// Each app and assistant of the sidebar gets a command, so it has a shortcut Settings can change.
    private func syncSidebarShortcuts() {
        shortcuts.setSidebar(
            apps: UIRegistry.shared.items(.apps), assistants: UIRegistry.shared.items(.assistants),
            selectApp: { [weak self] in self?.mainController?.selectApp($0) },
            showAssistant: { [weak self] in self?.mainController?.showAssistant($0) })
    }

    // MARK: Menu

    private func buildMenu() {
        let main = NSMenu()
        main.addItem(submenu(appMenu))
        main.addItem(submenu(fileMenu))
        main.addItem(submenu(editMenu))
        main.addItem(submenu(viewMenu))
        let extensions = submenu(extensionsMenu)
        extensions.isHidden = true
        extensionsItem = extensions
        main.addItem(extensions)
        main.addItem(submenu(windowMenu))
        populateMenus()
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    private func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Rebuilt whenever a shortcut, the sidebar or an extension's commands change, so the menus always show
    /// (and answer to) the shortcuts in use.
    private func populateMenus() {
        fill(appMenu, MenuLayout.app)
        fill(fileMenu, MenuLayout.file)
        fill(editMenu, MenuLayout.edit)
        fill(viewMenu, MenuLayout.view)
        fill(windowMenu, MenuLayout.window)
        populateExtensionsMenu()
    }

    private func fill(_ menu: NSMenu, _ layout: [String?]) {
        menu.removeAllItems()
        for entry in layout {
            switch entry {
            case nil: menu.addItem(.separator())
            case "@apps": add(commands(in: "Apps", source: .sidebar), to: menu)
            case "@assistants": add(commands(in: "Assistants", source: .sidebar), to: menu)
            case "@mcp":
                let install = NSMenu(title: MenuLayout.mcpTitle)
                add(MenuLayout.mcp, to: install)
                menu.addItem(submenu(install))
            case let id?: add([id], to: menu)
            }
        }
    }

    private func commands(in group: String, source: ShortcutCommand.Source) -> [String] {
        shortcuts.commands.filter { $0.group == group && $0.source == source }.map(\.id)
    }

    private func add(_ ids: [String], to menu: NSMenu) {
        for id in ids { if let item = shortcuts.menuItem(for: id) { menu.addItem(item) } }
    }

    /// Commands that extensions registered, under the name of the extension. The menu only shows up when there are any.
    private func populateExtensionsMenu() {
        extensionsMenu.removeAllItems()
        var owners: [String] = []
        for command in shortcuts.commands {
            if let owner = command.owner, !owners.contains(owner) { owners.append(owner) }
        }
        for owner in owners {
            extensionsMenu.addItem(.sectionHeader(title: ExtensionManager.shared.info(owner)?.displayName ?? owner))
            add(shortcuts.commands.filter { $0.owner == owner }.map(\.id), to: extensionsMenu)
        }
        extensionsItem?.isHidden = owners.isEmpty
    }
}
