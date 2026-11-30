import AppKit

/// Commands extensions expose with `satellite.commands.expose`: named actions, with arguments and a result, that
/// more than a key can run. One command is one entry here and one in `ShortcutRegistry` (so it is in the Extensions
/// menu, Settings > Shortcuts and the command palette, with an optional default shortcut), and it can also be run:
///
/// - by agents, through Satellite's MCP server (`list_commands`, `run_command`), after the user allows that agent;
/// - by other extensions, with `satellite.commands.run('<extension>/<command>', args)`;
/// - from the command palette (Cmd+Shift+P), the menu or its shortcut, with no arguments.
///
/// Where it runs: in the extension's background page when it has one, otherwise in the page in front (if the
/// extension runs on it), otherwise in any open page it runs on. The handler's return value (JSON) is the result.
@MainActor
final class ExtensionCommands {
    static let shared = ExtensionCommands()
    static let changed = Notification.Name("SatelliteExtensionCommandsChanged")
    static let maxPerExtension = 24
    /// How long a handler may take before the caller is told it didn't answer.
    static let timeout: TimeInterval = 30

    struct Argument: Equatable {
        enum Kind: String { case string, number, boolean }
        let name: String
        let kind: Kind
        let description: String
        let required: Bool
        /// For strings: the only values accepted.
        let choices: [String]
    }

    struct Command {
        let owner: String
        let id: String
        var title: String
        var description: String
        var arguments: [Argument]
        /// Agents may run it. Off for commands that only make sense with a person at the keyboard.
        var agents: Bool
        var qualifiedID: String { "\(owner)/\(id)" }
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private(set) var commands: [Command] = []
    /// A call waiting for its handler's answer, by call id, with the extension that must answer it.
    private var pending: [String: CheckedContinuation<Any?, Error>] = [:]
    private var pendingOwner: [String: String] = [:]
    /// Where each command is delivered: the background page, else the front page, else any page it runs on.
    var frontWebView: (() -> WebView?)?

    // MARK: Exposing

    /// Adds (or replaces) a command of `owner`. Returns how it was registered, as `satellite.commands.expose` gives it.
    func expose(owner: String, input: [String: Any]) throws -> [String: Any] {
        guard let id = input["id"] as? String, UIRegistry.isValidLocalID(id) else {
            throw ManifestError("Command \u{201C}id\u{201D} must be 1\u{2013}40 letters, digits, \u{201C}.\u{201D}, \u{201C}-\u{201D} or \u{201C}_\u{201D}")
        }
        guard let title = (input["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), (1...60).contains(title.count) else {
            throw ManifestError("Command \u{201C}title\u{201D} must be 1\u{2013}60 characters")
        }
        let description = ((input["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard description.count <= 500 else { throw ManifestError("Command \u{201C}description\u{201D} must be at most 500 characters") }
        let arguments = try Self.parseArguments(input["arguments"])
        let agents = input["agents"] as? Bool ?? true

        let existing = commands.firstIndex { $0.owner == owner && $0.id == id }
        if existing == nil, commands.filter({ $0.owner == owner }).count >= Self.maxPerExtension {
            throw ManifestError("An extension can expose at most \(Self.maxPerExtension) commands")
        }
        let command = Command(owner: owner, id: id, title: title, description: description, arguments: arguments, agents: agents)

        // The menu, Settings > Shortcuts and the palette: a shortcut command that runs it with no arguments.
        var shortcut: [String: Any] = ["id": id, "title": title]
        if let combo = input["shortcut"] { shortcut["shortcut"] = combo }
        let registered = try ShortcutRegistry.shared.register(owner: owner, input: shortcut, kind: .command) { [weak self] in
            Task { @MainActor in
                do { _ = try await self?.run(command.qualifiedID, arguments: [:], caller: .person) }
                catch { Toast.show("\(title): \(error.localizedDescription)", in: NSApp.keyWindow, duration: 4) }
            }
        }

        if let existing { commands[existing] = command } else { commands.append(command) }
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return describe(command).merging(["shortcut": registered["shortcut"] ?? NSNull(), "conflict": registered["conflict"] ?? NSNull()]) { $1 }
    }

    func remove(owner: String, id: String) {
        guard commands.contains(where: { $0.owner == owner && $0.id == id }) else { return }
        commands.removeAll { $0.owner == owner && $0.id == id }
        ShortcutRegistry.shared.unregister(owner: owner, id: id)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    /// Drops the command without touching its menu entry (a shortcut took its id over).
    func forget(owner: String, id: String) {
        let before = commands.count
        commands.removeAll { $0.owner == owner && $0.id == id }
        if commands.count != before { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    /// Drops the commands of extensions that are no longer running (their shortcut entries go with
    /// `ShortcutRegistry.prune`).
    func prune(keeping active: Set<String>) {
        let before = commands.count
        commands.removeAll { !active.contains($0.owner) }
        if commands.count != before { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    func removeAll(owner: String) {
        commands.removeAll { $0.owner == owner }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func command(_ qualifiedID: String) -> Command? { commands.first { $0.qualifiedID == qualifiedID } }

    // MARK: Running

    enum Caller: Equatable {
        /// The palette, a menu or a shortcut.
        case person
        /// An agent through the MCP server, already allowed by the user.
        case agent
        /// Another extension (or the same one), by id.
        case `extension`(String)
        /// The device's administrator, through Satellite's management (a queued task).
        case admin
    }

    /// Runs `qualifiedID` (`<extension>/<command>`) with `arguments`, checked against what it declared, and returns
    /// its handler's result.
    func run(_ qualifiedID: String, arguments: [String: Any], caller: Caller) async throws -> Any? {
        guard let command = command(qualifiedID) else {
            throw Failure("No command \u{201C}\(qualifiedID)\u{201D}. Commands are listed with their extension\u{2019}s id, like \u{201C}orgcs-remote/omni-available\u{201D}; the extension may be off or not loaded yet.")
        }
        if caller == .agent, !command.agents {
            throw Failure("\u{201C}\(command.title)\u{201D} can only be run by a person (from the command palette, its menu or its shortcut).")
        }
        let checked = try Self.check(arguments, against: command.arguments)
        guard let target = target(for: command.owner) else {
            throw Failure("\(ExtensionManager.shared.info(command.owner)?.displayName ?? command.owner) isn\u{2019}t running on any open page, so \u{201C}\(command.title)\u{201D} can\u{2019}t run now. Open a page it runs on (it has no background script).")
        }

        let callID = UUID().uuidString
        let callerText: String
        switch caller {
        case .person: callerText = "user"
        case .agent: callerText = "agent"
        case .extension(let id): callerText = "extension:\(id)"
        case .admin: callerText = "admin"
        }
        return try await withThrowingTaskGroup(of: Any?.self) { group in
            group.addTask { @MainActor in
                try await withCheckedThrowingContinuation { continuation in
                    self.pending[callID] = continuation
                    self.pendingOwner[callID] = command.owner
                    ExtensionManager.shared.emit(command.owner, type: "command",
                                                 arguments: [command.id, checked, ["callId": callID, "caller": callerText]],
                                                 to: .only(target))
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(Self.timeout * 1_000_000_000))
                throw Failure("\u{201C}\(command.title)\u{201D} didn\u{2019}t answer within \(Int(Self.timeout)) seconds.")
            }
            defer {
                group.cancelAll()
                self.pendingOwner[callID] = nil
                if let waiting = self.pending.removeValue(forKey: callID) {
                    waiting.resume(throwing: CancellationError())
                }
            }
            return try await group.next() ?? nil
        }
    }

    /// A handler's answer to call `callID`, from `owner` (only the extension that owns the call may answer it).
    func complete(owner: String, callID: String, result: Any?, error: String?) {
        guard pendingOwner[callID] == owner, let continuation = pending.removeValue(forKey: callID) else { return }
        pendingOwner[callID] = nil
        if let error { continuation.resume(throwing: Failure(error)) } else { continuation.resume(returning: result) }
    }

    /// Where `owner`'s handlers live: its background page, else the front page if it runs there, else any page.
    private func target(for owner: String) -> WebView? {
        if let background = ExtensionManager.shared.backgroundWebView(owner) { return background }
        let runsOn = { (view: WebView) -> Bool in
            guard let url = view.url, let manifest = ExtensionManager.shared.info(owner)?.manifest else { return false }
            return MatchPattern.matches(url, patterns: manifest.matches, excludes: manifest.excludeMatches)
        }
        if let front = frontWebView?(), runsOn(front) { return front }
        return WebPane.liveWebViews.allObjects.first(where: runsOn)
    }

    // MARK: Describing

    /// One command as the API and agents see it.
    func describe(_ command: Command) -> [String: Any] {
        [
            "id": command.qualifiedID,
            "extension": command.owner,
            "name": command.id,
            "title": command.title,
            "description": command.description,
            "agents": command.agents,
            "arguments": command.arguments.map { argument -> [String: Any] in
                var entry: [String: Any] = ["name": argument.name, "type": argument.kind.rawValue,
                                            "description": argument.description, "required": argument.required]
                if !argument.choices.isEmpty { entry["choices"] = argument.choices }
                return entry
            },
        ]
    }

    /// Every command of running extensions, for agents: one line each, then its arguments.
    func listing(forAgents: Bool) -> String {
        let shown = commands.filter { !forAgents || $0.agents }
        guard !shown.isEmpty else {
            return "No extension exposes commands right now. Extensions expose them with satellite.commands.expose (the \u{201C}commands\u{201D} permission); an extension that only runs on some pages exposes them once one of those pages is open."
        }
        var lines = ["Commands extensions expose in Satellite. Run one with run_command, passing its id and its arguments as an object."]
        for owner in Self.ordered(shown.map(\.owner)) {
            lines.append("\n\(ExtensionManager.shared.info(owner)?.displayName ?? owner) (\(owner))")
            for command in shown where command.owner == owner {
                var line = "- `\(command.qualifiedID)` \u{2014} \(command.title)"
                if !command.description.isEmpty { line += ": \(command.description)" }
                lines.append(line)
                for argument in command.arguments {
                    var detail = "    - `\(argument.name)` (\(argument.kind.rawValue)\(argument.required ? ", required" : ""))"
                    if !argument.choices.isEmpty { detail += " one of " + argument.choices.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ") }
                    if !argument.description.isEmpty { detail += ": \(argument.description)" }
                    lines.append(detail)
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func ordered(_ owners: [String]) -> [String] {
        var seen: [String] = []
        for owner in owners where !seen.contains(owner) { seen.append(owner) }
        return seen
    }

    // MARK: Arguments

    /// `arguments: [{ name, type, description, required, choices }]` as an extension declares it.
    static func parseArguments(_ raw: Any?) throws -> [Argument] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let list = raw as? [[String: Any]] else {
            throw ManifestError("Command \u{201C}arguments\u{201D} must be a list of { name, type, description, required }")
        }
        guard list.count <= 10 else { throw ManifestError("A command can take at most 10 arguments") }
        var seen = Set<String>()
        return try list.map { entry in
            guard let name = entry["name"] as? String, UIRegistry.isValidLocalID(name) else {
                throw ManifestError("Argument \u{201C}name\u{201D} must be 1\u{2013}40 letters, digits, \u{201C}.\u{201D}, \u{201C}-\u{201D} or \u{201C}_\u{201D}")
            }
            guard seen.insert(name).inserted else { throw ManifestError("Argument \u{201C}\(name)\u{201D} is listed twice") }
            let typeText = entry["type"] as? String ?? "string"
            guard let kind = Argument.Kind(rawValue: typeText) else {
                throw ManifestError("Argument \u{201C}\(name)\u{201D}: \u{201C}type\u{201D} must be string, number or boolean")
            }
            let choices = (entry["choices"] as? [Any])?.compactMap { $0 as? String } ?? []
            if !choices.isEmpty, kind != .string { throw ManifestError("Argument \u{201C}\(name)\u{201D}: only strings can have choices") }
            return Argument(name: name, kind: kind, description: (entry["description"] as? String) ?? "",
                            required: entry["required"] as? Bool ?? false, choices: choices)
        }
    }

    /// The arguments a caller passed, checked against the declaration: unknown names, missing required ones,
    /// wrong types and values outside `choices` are refused, with a message that says how to fix it.
    static func check(_ given: [String: Any], against declared: [Argument]) throws -> [String: Any] {
        let known = Set(declared.map(\.name))
        if let stray = given.keys.sorted().first(where: { !known.contains($0) }) {
            let list = declared.isEmpty ? "none" : declared.map(\.name).joined(separator: ", ")
            throw Failure("Unknown argument \u{201C}\(stray)\u{201D} (this command takes: \(list)).")
        }
        var checked: [String: Any] = [:]
        for argument in declared {
            guard let value = given[argument.name], !(value is NSNull) else {
                if argument.required { throw Failure("Missing argument \u{201C}\(argument.name)\u{201D}.") }
                continue
            }
            switch argument.kind {
            case .string:
                guard let text = value as? String else { throw Failure("Argument \u{201C}\(argument.name)\u{201D} must be text.") }
                if !argument.choices.isEmpty, !argument.choices.contains(text) {
                    throw Failure("Argument \u{201C}\(argument.name)\u{201D} must be one of " + argument.choices.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ") + ".")
                }
                checked[argument.name] = text
            case .number:
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                    throw Failure("Argument \u{201C}\(argument.name)\u{201D} must be a number.")
                }
                checked[argument.name] = number
            case .boolean:
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw Failure("Argument \u{201C}\(argument.name)\u{201D} must be true or false.")
                }
                checked[argument.name] = number.boolValue
            }
        }
        return checked
    }

    /// A result as text for an agent: strings as they are, anything else as JSON.
    static func text(of result: Any?) -> String {
        guard let result, !(result is NSNull) else { return "Done." }
        if let text = result as? String { return text }
        if JSONSerialization.isValidJSONObject(result),
           let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            return String(decoding: data, as: UTF8.self)
        }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed]) {
            return String(decoding: data, as: UTF8.self)
        }
        return String(describing: result)
    }
}
