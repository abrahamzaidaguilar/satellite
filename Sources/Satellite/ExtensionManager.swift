import AppKit
import Combine
import UserNotifications

struct ExtensionInfo: Identifiable {
    let id: String
    let directory: URL
    var manifest: ExtensionManifest?
    var error: String?
    var isEnabled: Bool
    var origin: ExtensionOrigin?
    /// For libraries: enabled extensions that currently load this library.
    var usedBy: [String] = []
    /// Found in one of the user's development folders rather than Satellite's own extensions folder.
    var inDevelopmentFolder = false

    var displayName: String { manifest?.name ?? id }
    var version: SemVer? { manifest.map(\.semver) }
    var isLibrary: Bool { manifest?.isLibrary ?? false }
    var hasBackground: Bool { manifest?.background != nil }
    /// Content-script extensions that are enabled and healthy are injected into pages.
    var isActive: Bool { isEnabled && error == nil && manifest?.isLibrary == false }
}

// MARK: - Match patterns

enum MatchPattern {
    struct Invalid: LocalizedError {
        let pattern: String
        var errorDescription: String? { "Invalid match pattern \u{201C}\(pattern)\u{201D}" }
    }

    /// Converts a Chrome match pattern into a JavaScript RegExp source that is
    /// tested against `protocol//hostname + pathname + search` (no port, no fragment).
    static func regexSource(_ pattern: String) throws -> String {
        if pattern == "<all_urls>" { return "^(https?|file)://.*$" }

        guard let separator = pattern.range(of: "://") else { throw Invalid(pattern: pattern) }
        let scheme = String(pattern[..<separator.lowerBound])
        let rest = pattern[separator.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { throw Invalid(pattern: pattern) }
        let host = String(rest[..<slash])
        let path = String(rest[slash...])

        var source = "^"
        switch scheme {
        case "*": source += "https?"
        case "http", "https", "file": source += scheme
        default: throw Invalid(pattern: pattern)
        }
        source += "://"

        if host == "*" {
            source += "[^/]*"
        } else if host.hasPrefix("*.") {
            let suffix = String(host.dropFirst(2))
            guard !suffix.isEmpty, !suffix.contains("*") else { throw Invalid(pattern: pattern) }
            source += "([^/]+\\.)?" + escape(suffix)
        } else if host.isEmpty {
            guard scheme == "file" else { throw Invalid(pattern: pattern) }
        } else {
            guard !host.contains("*") else { throw Invalid(pattern: pattern) }
            source += escape(host)
        }

        source += path.map { $0 == "*" ? ".*" : escape(String($0)) }.joined()
        return source + "$"
    }

    private static func escape(_ text: String) -> String {
        let special = Set("\\^$.|?*+()[]{}/")
        return text.map { special.contains($0) ? "\\\($0)" : String($0) }.joined()
    }

    /// Whether `url` is covered by `patterns` and not by `excludes`, the same way the injected script decides.
    static func matches(_ url: URL, patterns: [String], excludes: [String] = []) -> Bool {
        guard let scheme = url.scheme, let host = url.host else { return false }
        let subject = scheme + "://" + host + url.path + (url.query.map { "?" + $0 } ?? "")
        func hit(_ list: [String]) -> Bool {
            list.contains { pattern in
                guard let source = try? regexSource(pattern), let regex = try? NSRegularExpression(pattern: source) else { return false }
                return regex.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
            }
        }
        return hit(patterns) && !hit(excludes)
    }
}

// MARK: - Manager

final class ExtensionManager: ObservableObject {
    static let shared = ExtensionManager()

    /// Shared by every web view so extension scripts apply app-wide.
    let userContentController = UserContentController()

    @Published private(set) var extensions: [ExtensionInfo] = []
    /// Notices about extensions that were skipped, such as the same id in two folders.
    @Published private(set) var conflicts: [String] = []

    private var installedWorlds: [ContentWorld] = []
    private var backgrounds: [String: BackgroundHost] = [:]
    /// extension id -> ids of the libraries it loads, dependencies first.
    private var libraryOrder: [String: [String]] = [:]

    private init() {
        NotificationCenter.default.addObserver(forName: ExtensionSettings.changed, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String, let key = note.userInfo?["key"] as? String,
                  let value = note.userInfo?["value"] else { return }
            self?.emit(id, type: "settings", arguments: [key, value])
        }
    }

    static func worldName(_ id: String) -> String { "satellite.ext.\(id)" }

    /// Settings declared in the extension's manifest.
    func declaredSettings(_ id: String) -> [SettingDefinition] { info(id)?.manifest?.settings ?? [] }

    /// Declared settings followed by any the extension registered from JavaScript.
    func settingsSchema(_ id: String) -> [SettingDefinition] { declaredSettings(id) + ExtensionSettings.shared.dynamicSchema(id) }

    enum EmitTarget {
        /// Every page the extension is running in.
        case everywhere
        /// Only this page (the one in front). Nothing is sent to pages when it is nil.
        case frontmost(WebView?)
        /// Only this web view (a page or the background page), and not the background page as well. For calls
        /// that must run exactly once, such as exposed commands.
        case only(WebView)
    }

    /// Calls `window.__satelliteEmit(type, ...arguments)` inside the extension's world in the pages it is
    /// running in (main frames) and in its background page.
    func emit(_ id: String, type: String, arguments: [Any], to target: EmitTarget = .everywhere) {
        guard let info = info(id), info.isActive, info.manifest?.world != "main" else { return }
        let script = "window.__satelliteEmit && window.__satelliteEmit(\(Self.json(type)), \(Self.json(arguments)))"
        let world = ContentWorld.world(name: Self.worldName(id))
        var views: [WebView]
        switch target {
        case .everywhere: views = WebPane.liveWebViews.allObjects
        case .frontmost(let page): views = page.map { [$0] } ?? []
        case .only(let view):
            if view.isReady { view.evaluateJavaScript(script, in: nil, in: world) }
            return
        }
        if let background = backgrounds[id] { views.append(background.webView) }
        for view in views where view.isReady { view.evaluateJavaScript(script, in: nil, in: world) }
    }

    /// The web view of `id`'s background script, if it has one running.
    func backgroundWebView(_ id: String) -> WebView? { backgrounds[id]?.webView }

    /// Satellite's own folder (where the store installs to).
    var directory: URL { AppPaths.extensions }

    /// Every folder extensions are loaded from: Satellite's own, then the user's development folders.
    var directories: [URL] { [AppPaths.extensions] + DevelopmentFolders.urls }

    func info(_ id: String) -> ExtensionInfo? { extensions.first { $0.id == id } }

    func reload() {
        let fm = FileManager.default
        var scanned: [ExtensionInfo] = []
        var seen: [String: URL] = [:]
        var notices: [String] = []
        for root in directories {
            let entries = (try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            let found = entries
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) || root == directory }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let blocked = Set(MCPDefaults.blockedExtensionIDs)
            for folder in found {
                var info = Self.scan(folder, enabled: Self.storedEnabled(folder.lastPathComponent))
                info.inDevelopmentFolder = root != directory
                if blocked.contains(info.id) {
                    // Blocked by management policy: don't load it, and remove Satellite's own copy if it has one.
                    if root == directory { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
                    else { notices.append("\u{201C}\(info.id)\u{201D} is blocked by your administrator and was not loaded.") }
                    continue
                }
                if let first = seen[info.id] {
                    notices.append("\u{201C}\(info.id)\u{201D} exists in two folders. Using \(first.deletingLastPathComponent().path); ignoring \(folder.deletingLastPathComponent().path).")
                    continue
                }
                seen[info.id] = folder
                scanned.append(info)
            }
        }

        libraryOrder = Self.resolveDependencies(&scanned)
        conflicts = notices
        extensions = scanned
        install()
    }

    /// Whether an administrator's `disable` command is holding this extension off. The user can't turn it back on.
    func isDisabledByAdmin(_ id: String) -> Bool { MCPDefaults.adminDisabledIDs.contains(id) }

    /// `byAdmin` is for management commands only; any other caller is refused while an admin has it disabled.
    func setEnabled(_ id: String, _ enabled: Bool, byAdmin: Bool = false) {
        if !byAdmin, enabled, isDisabledByAdmin(id) { return }
        UserDefaults.standard.set(enabled, forKey: Self.defaultsKey(id))
        reload()
    }

    /// Reloads every open page (and any page with a matching frame) the extension runs on. Injected scripts live
    /// until their page is reloaded, so this is what makes turning an extension off or on take effect right away.
    func reloadPages(matching manifest: ExtensionManifest) {
        for view in WebPane.liveWebViews.allObjects {
            var urls = [view.url].compactMap { $0 }
            urls += MainActor.assumeIsolated { FrameRegistry.shared.frames(of: view) }.compactMap { URL(string: $0.url) }
            if urls.contains(where: { MatchPattern.matches($0, patterns: manifest.matches, excludes: manifest.excludeMatches) }) {
                view.reload()
            }
        }
    }

    /// Extensions (any state) whose manifest lists `id` as a dependency.
    func dependents(of id: String) -> [ExtensionInfo] {
        extensions.filter { $0.manifest?.dependencies.keys.contains(id) == true }
    }

    /// Moves the extension folder to the Trash (recoverable) and forgets its saved data and settings.
    func uninstall(_ id: String, deleteData: Bool = true) throws {
        guard let info = info(id) else { return }
        let blockers = dependents(of: id).map(\.displayName)
        if !blockers.isEmpty {
            throw ManifestError("\u{201C}\(info.displayName)\u{201D} is required by \(blockers.joined(separator: ", ")). Remove those first.")
        }
        try FileManager.default.trashItem(at: info.directory, resultingItemURL: nil)
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey(id))
        if deleteData {
            ExtensionStorage.shared.deleteAll(id)
            ExtensionSettings.shared.deleteAll(id)
            ShortcutRegistry.shared.forgetChoices(owner: id)
            MainActor.assumeIsolated { RelayConsent.shared.forget(id) }
        }
        reload()
    }

    // MARK: Scanning

    private static func defaultsKey(_ id: String) -> String { "extension.enabled.\(id)" }

    private static func storedEnabled(_ id: String) -> Bool {
        if MCPDefaults.adminDisabledIDs.contains(id) { return false }
        return UserDefaults.standard.object(forKey: defaultsKey(id)) as? Bool ?? true
    }

    private static func scan(_ dir: URL, enabled: Bool) -> ExtensionInfo {
        var info = ExtensionInfo(
            id: dir.lastPathComponent, directory: dir, manifest: nil, error: nil,
            isEnabled: enabled, origin: ExtensionOrigin.read(from: dir))
        do {
            let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
            let manifest = try ExtensionManifest.parse(data, folderName: info.id)
            if let problem = manifest.compatibilityProblem { throw ManifestError(problem) }
            _ = try readFiles(manifest.codeFiles, in: dir)
            info.manifest = manifest
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            info.error = "manifest.json not found"
        } catch {
            info.error = error.localizedDescription
        }
        return info
    }

    /// Fills in `usedBy`, flags extensions whose dependencies are missing/incompatible/circular,
    /// and returns each healthy extension's library load order.
    private static func resolveDependencies(_ list: inout [ExtensionInfo]) -> [String: [String]] {
        let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        func collect(_ id: String, path: [String]) throws -> [String] {
            guard let manifest = byID[id]?.manifest else { return [] }
            var ordered: [String] = []
            for (depID, range) in manifest.dependencyRanges {
                guard let dep = byID[depID] else {
                    throw ManifestError("requires \u{201C}\(depID)\u{201D} \(range), which is not installed")
                }
                guard let depManifest = dep.manifest else {
                    throw ManifestError("requires \u{201C}\(depID)\u{201D}, which is broken: \(dep.error ?? "unreadable")")
                }
                guard depManifest.isLibrary else {
                    throw ManifestError("\u{201C}\(depID)\u{201D} is not a library and cannot be a dependency")
                }
                guard range.contains(depManifest.semver) else {
                    throw ManifestError("requires \u{201C}\(depID)\u{201D} \(range), but \(depManifest.version) is installed")
                }
                guard !path.contains(depID), depID != id else {
                    throw ManifestError("circular dependency: " + (path + [id, depID]).joined(separator: " \u{2192} "))
                }
                for item in try collect(depID, path: path + [id]) + [depID] where !ordered.contains(item) {
                    ordered.append(item)
                }
            }
            return ordered
        }

        var order: [String: [String]] = [:]
        for index in list.indices where list[index].error == nil {
            do {
                order[list[index].id] = try collect(list[index].id, path: [])
            } catch {
                list[index].error = error.localizedDescription
            }
        }
        for extensionInfo in list where extensionInfo.isActive {
            for libraryID in order[extensionInfo.id] ?? [] {
                if let i = list.firstIndex(where: { $0.id == libraryID }) { list[i].usedBy.append(extensionInfo.displayName) }
            }
        }
        return order
    }

    // MARK: Installation into web views

    private func install() {
        userContentController.removeAllUserScripts()
        for world in installedWorlds { userContentController.removeAllScriptMessageHandlers(from: world) }
        installedWorlds.removeAll()
        // The WebAuthn page script lives in this shared controller too, and was just cleared with the rest.
        WebAuthnBridge.shared.install(into: userContentController)
        MainActor.assumeIsolated { FrameRegistry.shared.install(into: userContentController) }
        FindEngine.install(into: userContentController)

        var runningBackgrounds = Set<String>()
        for info in extensions where info.isActive {
            guard let manifest = info.manifest else { continue }
            let libraries = (libraryOrder[info.id] ?? []).compactMap { id in extensions.first { $0.id == id } }
            let granted = Set(manifest.permissions + libraries.flatMap { $0.manifest?.permissions ?? [] })
            let world: ContentWorld = manifest.world == "main" ? .page : .world(name: Self.worldName(info.id))

            if manifest.runsOnPages, let source = try? Self.buildSource(info: info, manifest: manifest, libraries: libraries, mode: .page) {
                if manifest.world != "main" {
                    userContentController.addScriptMessageHandler(
                        ExtensionBridge(extensionID: info.id, permissions: granted), contentWorld: world, name: "satellite")
                    installedWorlds.append(world)
                }
                let time: UserScript.InjectionTime = manifest.runAt == "document_start" ? .atDocumentStart : .atDocumentEnd
                userContentController.addUserScript(UserScript(
                    source: source, injectionTime: time, forMainFrameOnly: !manifest.allFrames, in: world))
            }

            if manifest.background != nil,
               let source = try? Self.buildSource(info: info, manifest: manifest, libraries: libraries, mode: .background) {
                runningBackgrounds.insert(info.id)
                let fingerprint = source + "|" + granted.map(\.rawValue).sorted().joined(separator: ",")
                if backgrounds[info.id]?.fingerprint != fingerprint {
                    backgrounds[info.id]?.stop()
                    // The new code registers its shortcuts again, so ones it no longer has don't linger.
                    ShortcutRegistry.shared.removeAll(owner: info.id)
                    MainActor.assumeIsolated { ExtensionCommands.shared.removeAll(owner: info.id) }
                    backgrounds[info.id] = BackgroundHost(
                        extensionID: info.id, source: source, fingerprint: fingerprint, world: world,
                        bridge: ExtensionBridge(extensionID: info.id, permissions: granted))
                }
            }
        }

        for (id, host) in backgrounds where !runningBackgrounds.contains(id) {
            host.stop()
            backgrounds[id] = nil
        }
        let active = Set(extensions.filter(\.isActive).map(\.id))
        UIRegistry.shared.prune(keeping: active)
        ShortcutRegistry.shared.prune(keeping: active)
        MainActor.assumeIsolated { ExtensionCommands.shared.prune(keeping: active) }
        MainActor.assumeIsolated { RelayManager.shared.prune(keeping: active) }
    }

    // MARK: Script generation

    private static func readFiles(_ names: [String], in dir: URL) throws -> String {
        let root = dir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return try names.map { name in
            let url = dir.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL
            guard url.path.hasPrefix(root) else { throw ManifestError("\u{201C}\(name)\u{201D} is outside the extension folder") }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ManifestError("can\u{2019}t read \u{201C}\(name)\u{201D}") }
            return text
        }.joined(separator: "\n;\n")
    }

    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    enum ScriptMode {
        case page
        case background
    }

    private static func buildSource(info: ExtensionInfo, manifest: ExtensionManifest, libraries: [ExtensionInfo], mode: ScriptMode) throws -> String {
        let id = info.id
        let isolated = manifest.world != "main"

        let code: String
        var gate = ""
        var cssBlock = ""
        var launch = "__run();"
        if mode == .page {
            code = try readFiles(manifest.js, in: info.directory)
            var styleParts: [String] = []
            for library in libraries {
                if let m = library.manifest, !m.css.isEmpty { styleParts.append(try readFiles(m.css, in: library.directory)) }
            }
            if !manifest.css.isEmpty { styleParts.append(try readFiles(manifest.css, in: info.directory)) }
            let styles = styleParts.joined(separator: "\n")

            let includes = try manifest.matches.map { try MatchPattern.regexSource($0) }
            let excludes = try manifest.excludeMatches.map { try MatchPattern.regexSource($0) }
            gate = """
            const __includes = \(json(includes)).map(s => new RegExp(s));
              const __excludes = \(json(excludes)).map(s => new RegExp(s));
              const __url = location.protocol + '//' + location.hostname + location.pathname + location.search;
              if (!__includes.some(r => r.test(__url)) || __excludes.some(r => r.test(__url))) return;
            """
            cssBlock = """
            const __css = \(json(styles));
              if (__css) {
                const style = document.createElement('style');
                style.textContent = __css;
                const parent = document.head || document.documentElement;
                if (parent) parent.appendChild(style);
                else document.addEventListener('DOMContentLoaded', () => document.head.appendChild(style), { once: true });
              }
            """
            if manifest.runAt == "document_idle" {
                launch = """
                const __idle = () => ('requestIdleCallback' in window) ? requestIdleCallback(__run) : setTimeout(__run, 0);
                  if (document.readyState === 'complete') { __idle(); } else { window.addEventListener('load', __idle, { once: true }); }
                """
            }
        } else {
            code = try readFiles([manifest.background ?? ""], in: info.directory)
        }

        let bridge = isolated ? """
        const __send = (level, text) => {
            try { window.webkit.messageHandlers.satellite.postMessage({ method: 'log', params: { level, message: text, source: location.hostname || 'background' } }).catch(() => {}); } catch (e) {}
          };
          let __sent = 0;
          const __format = (value) => {
            if (typeof value === 'string') return value;
            if (value instanceof Error) return value.name + ': ' + value.message + (value.stack ? '\\n' + value.stack : '');
            try { return JSON.stringify(value); } catch (e) { return String(value); }
          };
          for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
            const original = console[level] ? console[level].bind(console) : () => {};
            console[level] = (...args) => { original(...args); if (++__sent <= 1000) __send(level, args.map(__format).join(' ')); };
          }
          window.addEventListener('error', (event) => {
            if (String(event.filename).indexOf('\(id).js') >= 0) __send('error', (event.error && event.error.stack) || event.message);
          });
          const __listeners = { settings: [], shortcut: [], relay: [], roomMessage: [], roomJoin: [], roomLeave: [], relayNotification: [], command: [] };
          const __shortcutHandlers = Object.create(null);
          __listeners.shortcut.push(id => { const handler = __shortcutHandlers[id]; if (handler) handler(); });
          // Exposed commands: Satellite calls the handler where the command should run (once), and the value it
          // returns (or the error it throws) goes back to whoever ran it.
          const __commandHandlers = Object.create(null);
          __listeners.command.push((name, args, call) => {
            const answer = (result, error) => window.webkit.messageHandlers.satellite.postMessage({ method: 'commands.complete',
              params: { callId: String(call.callId), result: result === undefined ? null : result, error: error == null ? null : String(error) } }).catch(() => {});
            const handler = __commandHandlers[name];
            if (!handler) return answer(null, 'This command isn\u{2019}t handled in this page.');
            Promise.resolve().then(() => handler(Object.assign({}, args), Object.freeze({ caller: call.caller })))
              .then(result => {
                let clean;
                try { clean = result === undefined ? null : JSON.parse(JSON.stringify(result)); }
                catch (error) { return answer(null, 'The command\u{2019}s result isn\u{2019}t JSON: ' + error.message); }
                answer(clean, null);
              }, error => answer(null, (error && error.message) || String(error)));
          });
          window.__satelliteEmit = (type, args) => {
            for (const callback of (__listeners[type] || [])) {
              try { callback(...args); } catch (error) { console.error('[satellite:' + \(json(id)) + ']', error); }
            }
          };
          const __appearance = \(ExtensionAppearance.script(tag: json(id)));
          const satellite = (() => {
            const clean = value => value === undefined ? null : JSON.parse(JSON.stringify(value));
            const post = (method, params) => window.webkit.messageHandlers.satellite.postMessage({ method, params: params || {} });
            const list = section => Object.freeze({
              list: () => post('ui.list', { section }),
              add: item => post('ui.add', { section, item: clean(item) }),
              update: (id, patch) => post('ui.update', { section, id: String(id), patch: clean(patch) }),
              remove: id => post('ui.remove', { section, id: String(id) }),
              select: id => post('ui.select', { section, id: String(id) }),
            });
            return Object.freeze({
              extensionId: \(json(id)),
              appearance: __appearance,
              caseAssistant: Object.freeze({
                status: () => post('caseAssistant.status'),
                signIn: () => post('caseAssistant.signIn'),
                connectSlack: () => post('caseAssistant.connectSlack'),
                start: input => post('caseAssistant.start', clean(input)),
                poll: jobId => post('caseAssistant.poll', { jobId: String(jobId) }),
                cancel: jobId => post('caseAssistant.cancel', { jobId: String(jobId) }),
              }),
              storage: Object.freeze({
                get: key => post('storage.get', { key: String(key) }),
                set: (key, value) => post('storage.set', { key: String(key), value: value === undefined ? null : value }),
                remove: key => post('storage.remove', { key: String(key) }),
              }),
              notify: (title, body) => post('notify', { title: String(title), body: String(body || '') }),
              openExternal: url => post('openExternal', { url: String(url) }),
              salesforce: Object.freeze({
                query: soql => post('salesforce.query', { soql: String(soql) }).then(text => JSON.parse(text)),
              }),
              relay: Object.freeze({
                identity: () => post('relay.identity'),
                subscribe: channel => post('relay.subscribe', { channel: String(channel) }),
                unsubscribe: channel => post('relay.unsubscribe', { channel: String(channel) }),
                send: (channel, text) => post('relay.send', { channel: String(channel), text: String(text) }),
                onMessage: callback => { if (typeof callback === 'function') __listeners.relay.push(callback); },
                rooms: Object.freeze({
                  join: (group, room) => post('relay.rooms.join', { group: String(group), room: String(room) }),
                  leave: (group, room) => post('relay.rooms.leave', { group: String(group), room: String(room) }),
                  send: (group, room, text, to) => post('relay.rooms.send', { group: String(group), room: String(room), text: String(text), to: to == null ? null : String(to) }),
                  members: (group, room) => post('relay.rooms.members', { group: String(group), room: String(room) }),
                  onMessage: callback => { if (typeof callback === 'function') __listeners.roomMessage.push(callback); },
                  onJoin: callback => { if (typeof callback === 'function') __listeners.roomJoin.push(callback); },
                  onLeave: callback => { if (typeof callback === 'function') __listeners.roomLeave.push(callback); },
                }),
                stores: Object.freeze({
                  channel: Object.freeze({
                    get: (channel, key) => post('relay.stores.channel.get', { channel: String(channel), key: String(key) }),
                    set: (channel, key, value) => post('relay.stores.channel.set', { channel: String(channel), key: String(key), value: String(value) }),
                    remove: (channel, key) => post('relay.stores.channel.remove', { channel: String(channel), key: String(key) }),
                  }),
                  player: Object.freeze({
                    get: (channel, key, options) => post('relay.stores.player.get', { channel: String(channel), key: String(key), scope: String((options && options.scope) || 'private'), player: options && options.player != null ? String(options.player) : null }),
                    set: (channel, key, value, options) => post('relay.stores.player.set', { channel: String(channel), key: String(key), value: String(value), scope: String((options && options.scope) || 'private') }),
                    remove: (channel, key, options) => post('relay.stores.player.remove', { channel: String(channel), key: String(key), scope: String((options && options.scope) || 'private') }),
                  }),
                }),
                notifications: Object.freeze({
                  subscribe: () => post('relay.notifications.subscribe'),
                  unsubscribe: () => post('relay.notifications.unsubscribe'),
                  onNotification: callback => { if (typeof callback === 'function') __listeners.relayNotification.push(callback); },
                }),
              }),
              ui: Object.freeze({ apps: list('apps'), assistants: list('assistants') }),
              shortcuts: Object.freeze({
                register: async (definition, handler) => {
                  const info = await post('shortcuts.register', { shortcut: clean(definition) });
                  if (typeof handler === 'function') __shortcutHandlers[String(definition.id)] = handler;
                  return info;
                },
                unregister: id => { delete __shortcutHandlers[String(id)]; return post('shortcuts.unregister', { id: String(id) }); },
                list: () => post('shortcuts.list'),
                onTrigger: callback => { if (typeof callback === 'function') __listeners.shortcut.push(callback); },
              }),
              commands: Object.freeze({
                expose: async (definition, handler) => {
                  if (typeof handler !== 'function') throw new TypeError('satellite.commands.expose needs a handler function');
                  const info = await post('commands.expose', { command: clean(definition) });
                  __commandHandlers[String(definition.id)] = handler;
                  return info;
                },
                unexpose: id => { delete __commandHandlers[String(id)]; return post('commands.unexpose', { id: String(id) }); },
                list: () => post('commands.list'),
                run: (id, args) => post('commands.run', { id: String(id), args: clean(args || {}) }),
              }),
              settings: Object.freeze({
                get: key => post('settings.get', { key: String(key) }),
                getAll: () => post('settings.getAll'),
                set: (key, value) => post('settings.set', { key: String(key), value: clean(value) }),
                register: definitions => post('settings.register', { definitions: clean(Array.isArray(definitions) ? definitions : [definitions]) }),
                onChange: callback => { if (typeof callback === 'function') __listeners.settings.push(callback); },
              }),
            });
          })();
        """ : ""

        var modules = ""
        if !libraries.isEmpty {
            let definitions = try libraries.map { library -> String in
                let libraryCode = try readFiles(library.manifest?.js ?? [], in: library.directory)
                return "__define(\(json(library.id)), function (module, exports, require) {\n\(libraryCode)\n});"
            }.joined(separator: "\n")
            modules = """
            const __factories = Object.create(null), __loaded = Object.create(null);
              const __define = (name, factory) => { __factories[name] = factory; };
              const require = name => {
                if (name in __loaded) return __loaded[name].exports;
                const factory = __factories[name];
                if (!factory) throw new Error('Unknown library: ' + name);
                const module = { exports: {} };
                __loaded[name] = module;
                factory.call(module.exports, module, module.exports, require);
                return module.exports;
              };
              \(definitions)
            """
        }

        return """
        (function () {
          \(gate)
          \(bridge)
          \(cssBlock)
          \(modules)
          const __run = async function () {
            try {
        \(code)
            } catch (error) { console.error('[satellite:' + \(json(id)) + ']', error); }
          };
          \(launch)
        })();
        //# sourceURL=satellite-\(mode == .page ? "extension" : "background")-\(id).js
        """
    }
}

// MARK: - Bridge and storage

/// Native side of the `satellite` API. One instance per extension, registered only
/// in that extension's isolated content world so page scripts can't reach it.
/// Every call is checked against the permissions the manifest declared.
final class ExtensionBridge: NSObject, ScriptMessageHandlerWithReply {
    let extensionID: String
    let permissions: Set<ExtensionPermission>

    init(extensionID: String, permissions: Set<ExtensionPermission>) {
        self.extensionID = extensionID
        self.permissions = permissions
    }

    func userContentController(_ userContentController: UserContentController, didReceive message: ScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let method = body["method"] as? String else {
            return replyHandler(nil, "Malformed message")
        }
        let params = body["params"] as? [String: Any] ?? [:]

        func allowed(_ permission: ExtensionPermission) -> Bool {
            if permissions.contains(permission) { return true }
            replyHandler(nil, "Permission denied: add \u{201C}\(permission.rawValue)\u{201D} to \u{201C}permissions\u{201D} in manifest.json")
            return false
        }

        switch method {
        case "caseAssistant.status", "caseAssistant.signIn", "caseAssistant.connectSlack", "caseAssistant.start", "caseAssistant.poll", "caseAssistant.cancel":
            guard allowed(.caseAssistant) else { return }
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.securityOrigin.protocol == "https",
                  message.frameInfo.securityOrigin.host == "orgcs.lightning.force.com" else {
                return replyHandler(nil, "Case Assistant is available only on the OrgCS case page with its permission enabled.")
            }
            Task { @MainActor in
                do {
                    let result = try await CaseAssistant.shared.handle(method, params: params, owner: extensionID)
                    if result["status"] as? String == "failed", let progress = result["progress"] as? String {
                        let code = result["errorCode"] as? String ?? "preparation_failed"
                        ExtensionLog.shared.record(extensionID, level: "error", message: "[\(code)] \(progress)", source: "Case Assistant")
                    }
                    replyHandler(result, nil)
                } catch { replyHandler(nil, error.localizedDescription) }
            }

        case "salesforce.query":
            guard allowed(.salesforce) else { return }
            guard let soql = params["soql"] as? String, !soql.isEmpty else { return replyHandler(nil, "Missing SOQL query") }
            let origin = message.frameInfo.securityOrigin
            guard origin.protocol == "https" else {
                return replyHandler(nil, "Salesforce queries work only on Salesforce Lightning or My Domain pages.")
            }
            let host = origin.host
            Task { @MainActor in
                do { replyHandler(try await SalesforceAPI.query(soql, pageHost: host), nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }

        case "relay.identity":
            // The public sender key only, never the private key. Any relay feature uses it (room members and store
            // owners are identified by it), so any of their permissions is enough.
            let relayPermissions: [ExtensionPermission] = [.relay, .relayRooms, .relayStores, .relayNotifications]
            guard relayPermissions.contains(where: permissions.contains) else {
                return replyHandler(nil, "Permission denied: add \u{201C}relay\u{201D} (or relay-rooms, relay-stores or relay-notifications) to \u{201C}permissions\u{201D} in manifest.json")
            }
            Task { @MainActor in replyHandler(RelayManager.shared.identityHex(for: extensionID), nil) }

        case "relay.rooms.join", "relay.rooms.leave", "relay.rooms.send", "relay.rooms.members":
            guard allowed(.relayRooms) else { return }
            guard let group = params["group"] as? String, let room = params["room"] as? String else {
                return replyHandler(nil, "Missing room group or room")
            }
            let id = extensionID
            Task { @MainActor in
                let relay = RelayManager.shared
                do {
                    switch method {
                    case "relay.rooms.join":
                        let joined = try await relay.join(id, group: group, room: room)
                        replyHandler(joined, nil)
                    case "relay.rooms.leave":
                        try await relay.leave(id, group: group, room: room)
                        replyHandler(nil, nil)
                    case "relay.rooms.send":
                        guard let text = params["text"] as? String else { return replyHandler(nil, "Missing text") }
                        try await relay.sendToRoom(id, group: group, room: room, text: text, to: params["to"] as? String)
                        replyHandler(nil, nil)
                    default:
                        replyHandler(try relay.roomMembers(id, group: group, room: room), nil)
                    }
                } catch { replyHandler(nil, error.localizedDescription) }
            }

        case "relay.stores.channel.get", "relay.stores.channel.set", "relay.stores.channel.remove",
             "relay.stores.player.get", "relay.stores.player.set", "relay.stores.player.remove":
            guard allowed(.relayStores) else { return }
            guard let channel = params["channel"] as? String, let key = params["key"] as? String else {
                return replyHandler(nil, "Missing store channel or key")
            }
            let player = method.hasPrefix("relay.stores.player.")
            let scopeName = params["scope"] as? String ?? "private"
            guard let scope = RelayManager.StoreScope(rawValue: scopeName) else {
                return replyHandler(nil, "A store scope is \u{201C}private\u{201D} or \u{201C}public\u{201D}")
            }
            let value = params["value"] as? String
            if method.hasSuffix(".set"), value == nil { return replyHandler(nil, "Missing value") }
            let id = extensionID
            Task { @MainActor in
                let relay = RelayManager.shared
                do {
                    switch (player, method.split(separator: ".").last ?? "") {
                    case (false, "get"):
                        let result = try await relay.channelStoreGet(id, channel: channel, key: key)
                        replyHandler(result ?? NSNull(), nil)
                    case (false, "set"):
                        try await relay.channelStoreSet(id, channel: channel, key: key, value: value ?? "")
                        replyHandler(nil, nil)
                    case (false, _):
                        try await relay.channelStoreRemove(id, channel: channel, key: key)
                        replyHandler(nil, nil)
                    case (true, "get"):
                        let result = try await relay.playerStoreGet(id, channel: channel, scope: scope, key: key, player: params["player"] as? String)
                        replyHandler(result ?? NSNull(), nil)
                    case (true, "set"):
                        try await relay.playerStoreSet(id, channel: channel, scope: scope, key: key, value: value ?? "")
                        replyHandler(nil, nil)
                    default:
                        try await relay.playerStoreRemove(id, channel: channel, scope: scope, key: key)
                        replyHandler(nil, nil)
                    }
                } catch { replyHandler(nil, error.localizedDescription) }
            }

        case "relay.notifications.subscribe":
            guard allowed(.relayNotifications) else { return }
            let id = extensionID
            Task { @MainActor in
                do { try await RelayManager.shared.subscribeNotifications(id); replyHandler(nil, nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }

        case "relay.notifications.unsubscribe":
            guard allowed(.relayNotifications) else { return }
            let id = extensionID
            Task { @MainActor in await RelayManager.shared.unsubscribeNotifications(id); replyHandler(nil, nil) }

        case "relay.subscribe":
            guard allowed(.relay) else { return }
            guard let channel = params["channel"] as? String else { return replyHandler(nil, "Missing channel") }
            Task { @MainActor in
                do { try await RelayManager.shared.subscribe(extensionID, channel: channel); replyHandler(nil, nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }

        case "relay.unsubscribe":
            guard allowed(.relay) else { return }
            guard let channel = params["channel"] as? String else { return replyHandler(nil, "Missing channel") }
            Task { @MainActor in await RelayManager.shared.unsubscribe(extensionID, channel: channel); replyHandler(nil, nil) }

        case "relay.send":
            guard allowed(.relay) else { return }
            guard let channel = params["channel"] as? String, let text = params["text"] as? String else {
                return replyHandler(nil, "Missing channel or text")
            }
            Task { @MainActor in
                do { try await RelayManager.shared.send(extensionID, channel: channel, text: text); replyHandler(nil, nil) }
                catch { replyHandler(nil, error.localizedDescription) }
            }

        case "storage.get":
            guard allowed(.storage) else { return }
            guard let key = params["key"] as? String else { return replyHandler(nil, "Missing key") }
            replyHandler(ExtensionStorage.shared.value(extensionID, key), nil)

        case "storage.set":
            guard allowed(.storage) else { return }
            guard let key = params["key"] as? String else { return replyHandler(nil, "Missing key") }
            do {
                try ExtensionStorage.shared.setValue(params["value"] ?? NSNull(), extensionID, key)
                replyHandler(nil, nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }

        case "storage.remove":
            guard allowed(.storage) else { return }
            guard let key = params["key"] as? String else { return replyHandler(nil, "Missing key") }
            do {
                try ExtensionStorage.shared.removeValue(extensionID, key)
                replyHandler(nil, nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }

        case "openExternal":
            guard allowed(.openExternal) else { return }
            guard let text = params["url"] as? String, let url = URL(string: text),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return replyHandler(nil, "Only http(s) URLs can be opened")
            }
            NSWorkspace.shared.open(url)
            replyHandler(nil, nil)

        case "notify":
            guard allowed(.notifications) else { return }
            Self.notify(title: params["title"] as? String ?? "", body: params["body"] as? String ?? "")
            replyHandler(nil, nil)

        case "log":
            ExtensionLog.shared.record(
                extensionID, level: params["level"] as? String ?? "log",
                message: params["message"] as? String ?? "", source: params["source"] as? String ?? "")
            replyHandler(nil, nil)

        case "ui.list", "ui.add", "ui.update", "ui.remove", "ui.select":
            guard allowed(.ui) else { return }
            guard let name = params["section"] as? String, let section = SidebarSection(rawValue: name) else {
                return replyHandler(nil, "Unknown list. Use apps or assistants.")
            }
            let registry = UIRegistry.shared
            let id = params["id"] as? String ?? ""
            do {
                switch method {
                case "ui.list": return replyHandler(registry.describe(section, for: extensionID), nil)
                case "ui.add": try registry.add(section, owner: extensionID, input: params["item"] as? [String: Any] ?? [:])
                case "ui.update": try registry.update(section, owner: extensionID, id: id, input: params["patch"] as? [String: Any] ?? [:])
                case "ui.remove": try registry.remove(section, owner: extensionID, id: id)
                default: try registry.requestSelect(section, owner: extensionID, id: id)
                }
                replyHandler(nil, nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }

        case "commands.expose", "commands.unexpose", "commands.list", "commands.run", "commands.complete":
            // Answering a call needs no permission: it only ever finishes a call Satellite made to this extension.
            if method == "commands.complete" {
                let id = extensionID
                let callID = params["callId"] as? String ?? ""
                let result = params["result"]
                let error = params["error"] as? String
                Task { @MainActor in
                    ExtensionCommands.shared.complete(owner: id, callID: callID, result: result is NSNull ? nil : result, error: error)
                    replyHandler(nil, nil)
                }
                return
            }
            // Running another extension's command is open to any extension with the permission; exposing one too.
            guard allowed(.commands) else { return }
            let id = extensionID
            Task { @MainActor in
                let registry = ExtensionCommands.shared
                do {
                    switch method {
                    case "commands.expose":
                        replyHandler(try registry.expose(owner: id, input: params["command"] as? [String: Any] ?? [:]), nil)
                    case "commands.unexpose":
                        registry.remove(owner: id, id: params["id"] as? String ?? "")
                        replyHandler(nil, nil)
                    case "commands.list":
                        replyHandler(registry.commands.map(registry.describe), nil)
                    default:
                        let result = try await registry.run(params["id"] as? String ?? "", arguments: params["args"] as? [String: Any] ?? [:],
                                                            caller: .extension(id))
                        replyHandler(result ?? NSNull(), nil)
                    }
                } catch {
                    replyHandler(nil, error.localizedDescription)
                }
            }

        case "shortcuts.register", "shortcuts.unregister", "shortcuts.list":
            guard allowed(.shortcuts) else { return }
            let registry = ShortcutRegistry.shared
            do {
                switch method {
                case "shortcuts.register":
                    let result = try registry.register(owner: extensionID, input: params["shortcut"] as? [String: Any] ?? [:])
                    // A shortcut with a command's id replaces that command.
                    if let local = params["shortcut"].flatMap({ ($0 as? [String: Any])?["id"] as? String }) {
                        let id = extensionID
                        MainActor.assumeIsolated { ExtensionCommands.shared.forget(owner: id, id: local) }
                    }
                    replyHandler(result, nil)
                case "shortcuts.unregister":
                    registry.unregister(owner: extensionID, id: params["id"] as? String ?? "")
                    replyHandler(nil, nil)
                default: replyHandler(registry.describe(for: extensionID), nil)
                }
            } catch {
                replyHandler(nil, error.localizedDescription)
            }

        case "settings.get", "settings.getAll", "settings.set", "settings.register":
            let manager = ExtensionManager.shared
            let store = ExtensionSettings.shared
            let schema = manager.settingsSchema(extensionID)
            do {
                switch method {
                case "settings.getAll":
                    replyHandler(store.allValues(extensionID, schema: schema), nil)
                case "settings.get":
                    guard let key = params["key"] as? String, let definition = schema.first(where: { $0.key == key }) else {
                        throw ManifestError("Unknown setting \u{201C}\(params["key"] as? String ?? "")\u{201D}")
                    }
                    replyHandler(store.value(extensionID, definition).jsonObject, nil)
                case "settings.set":
                    guard let key = params["key"] as? String, let raw = params["value"], let value = SettingValue(any: raw) else {
                        throw ManifestError("A setting holds text, a number or true/false")
                    }
                    try store.set(extensionID, key: key, value: value, schema: schema)
                    replyHandler(nil, nil)
                default:
                    let data = try JSONSerialization.data(withJSONObject: params["definitions"] ?? [])
                    let definitions: [SettingDefinition]
                    do { definitions = try JSONDecoder().decode([SettingDefinition].self, from: data) }
                    catch { throw ManifestError("Invalid setting definition: each needs a key, a type (string, number, boolean or choice) and a title") }
                    try store.register(extensionID, definitions: definitions, declared: manager.declaredSettings(extensionID))
                    replyHandler(nil, nil)
                }
            } catch {
                replyHandler(nil, error.localizedDescription)
            }

        default:
            replyHandler(nil, "Unknown method \(method)")
        }
    }

    private static func notify(title: String, body: String) {
        // UNUserNotificationCenter traps when the process isn't a bundled app.
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            NSLog("Satellite: notification skipped (not running as an app bundle): \(title)")
            return
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

final class ExtensionStorage {
    static let shared = ExtensionStorage()

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private var cache: [String: [String: Any]] = [:]

    func value(_ id: String, _ key: String) -> Any? { load(id)[key] }

    func setValue(_ value: Any, _ id: String, _ key: String) throws {
        var dict = load(id)
        dict[key] = value
        try persist(dict, id)
    }

    func removeValue(_ id: String, _ key: String) throws {
        var dict = load(id)
        dict.removeValue(forKey: key)
        try persist(dict, id)
    }

    func deleteAll(_ id: String) {
        cache[id] = nil
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    private func fileURL(_ id: String) -> URL {
        AppPaths.extensionData.appendingPathComponent("\(id).json")
    }

    private func load(_ id: String) -> [String: Any] {
        if let cached = cache[id] { return cached }
        var dict: [String: Any] = [:]
        if let data = try? Data(contentsOf: fileURL(id)),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict = object
        }
        cache[id] = dict
        return dict
    }

    private func persist(_ dict: [String: Any], _ id: String) throws {
        guard JSONSerialization.isValidJSONObject(dict) else {
            throw Failure(errorDescription: "Value is not JSON-serializable")
        }
        try JSONSerialization.data(withJSONObject: dict).write(to: fileURL(id), options: .atomic)
        cache[id] = dict
    }
}
