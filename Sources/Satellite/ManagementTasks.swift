import AppKit

/// A task an administrator queued for this device: run an extension's command, manage an extension, or one of a few
/// app actions. The admin keeps it until this device acknowledges it, and seals it when it delivers it (so a task can
/// wait for days while each delivery is fresh); `taskId` makes it run once however often it arrives.
struct ManagementTask: Decodable {
    var taskId: String
    /// "command" (an extension command), "extension" (uninstall/disable/enable), or "app".
    var kind: String
    /// For "command": "<extension>/<command>". For "extension": the extension id. For "app": the action.
    var target: String
    /// For "extension": uninstall, disable or enable.
    var action: String?
    /// For "command": its arguments. For "app": the action's (message, url...).
    var args: [String: ManagementValue]?
}

/// A JSON value in a task's arguments.
enum ManagementValue: Decodable, Equatable {
    case string(String), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Task arguments are text, numbers or true/false") }
    }

    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n.rounded() == n && abs(n) < 1e15 ? NSNumber(value: Int64(n)) : NSNumber(value: n)
        case .bool(let b): return NSNumber(value: b)
        case .null: return NSNull()
        }
    }

    var text: String? { if case .string(let s) = self { return s } else { return nil } }
}

struct ManagementTaskResult: Codable, Equatable {
    var ok: Bool
    var text: String?
    var error: String?
    static func success(_ text: String) -> ManagementTaskResult { .init(ok: true, text: text, error: nil) }
    static func failure(_ error: String) -> ManagementTaskResult { .init(ok: false, text: nil, error: error) }
}

/// The tasks this device has run, by id, with their result: so a task delivered again (its acknowledgement was
/// lost, or the admin's `serve` restarted) is acknowledged again rather than run twice. Kept for 30 days.
@MainActor
final class ManagementTaskLog {
    static let shared = ManagementTaskLog()
    private static let keep: TimeInterval = 30 * 24 * 3600
    private struct Entry: Codable { var at: Date; var result: ManagementTaskResult? }
    private var entries: [String: Entry]
    private var fileURL: URL { AppPaths.support.appendingPathComponent("management-tasks.json") }

    private init() {
        entries = [:]
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder.management.decode([String: Entry].self, from: data) {
            entries = saved
        }
    }

    func result(for id: String) -> ManagementTaskResult? {
        guard let entry = entries[id] else { return nil }
        // One that was running when Satellite quit: say so, rather than run it a second time.
        return entry.result ?? .failure("Satellite quit while this was running, so it may or may not have finished; it wasn\u{2019}t run again.")
    }

    func markRunning(_ id: String) {
        entries[id] = Entry(at: Date(), result: nil)
        save()
    }

    func record(_ id: String, _ result: ManagementTaskResult) {
        entries[id] = Entry(at: Date(), result: result)
        save()
    }

    private func save() {
        let cutoff = Date().addingTimeInterval(-Self.keep)
        entries = entries.filter { $0.value.at > cutoff }
        guard let data = try? JSONEncoder.management.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// Runs tasks. Each returns what it did, or why it couldn't.
@MainActor
enum ManagementTasks {
    /// The app actions an admin can queue.
    static let appActions = ["reload-pages", "check-updates", "show-message", "open-url"]

    static func run(_ task: ManagementTask) async -> ManagementTaskResult {
        do {
            switch task.kind {
            case "command":
                let arguments = (task.args ?? [:]).mapValues(\.any).filter { !($0.value is NSNull) }
                await waitForCommand(task.target)
                let result = try await ExtensionCommands.shared.run(task.target, arguments: arguments, caller: .admin)
                return .success(ExtensionCommands.text(of: result))
            case "extension":
                guard let action = task.action, ["uninstall", "disable", "enable"].contains(action) else {
                    return .failure("An extension task is uninstall, disable or enable.")
                }
                guard ExtensionManifest.isValidID(task.target) else { return .failure("\u{201C}\(task.target)\u{201D} isn\u{2019}t an extension id.") }
                let present = ExtensionManager.shared.info(task.target) != nil
                if !present, action != "uninstall" { return .failure("\(task.target) isn\u{2019}t installed on this Mac.") }
                PolicyEnforcer.run(action, on: task.target)
                switch action {
                case "uninstall": return .success(present ? "Uninstalled \(task.target)." : "\(task.target) wasn\u{2019}t installed.")
                case "disable": return .success("Disabled \(task.target).")
                default: return .success("Enabled \(task.target).")
                }
            case "app":
                return try await runApp(task.target, task.args ?? [:])
            default:
                return .failure("Unknown task kind \u{201C}\(task.kind)\u{201D}; this Satellite (\(AppInfo.version)) may be too old for it.")
            }
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// How long a task waits for its command to appear. A task usually arrives at Satellite's first check-in, before
    /// its pages have loaded, and an extension that runs on a page exposes its commands only once the page is up.
    static var commandWait: TimeInterval = 90

    /// Waits until `qualifiedID` is exposed, if its extension is installed and enabled (else there's nothing to wait
    /// for, and running it says why).
    private static func waitForCommand(_ qualifiedID: String) async {
        let owner = String(qualifiedID.split(separator: "/", maxSplits: 1).first ?? "")
        guard ExtensionCommands.shared.command(qualifiedID) == nil, ExtensionManager.shared.info(owner)?.isActive == true else { return }
        let end = Date().addingTimeInterval(commandWait)
        // Once the extension shows it's running (it exposed something), a missing command won't come.
        while Date() < end, ExtensionCommands.shared.command(qualifiedID) == nil,
              !ExtensionCommands.shared.commands.contains(where: { $0.owner == owner }) {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // Its commands come in one by one as the page's script runs.
        if ExtensionCommands.shared.command(qualifiedID) == nil { try? await Task.sleep(nanoseconds: 2_000_000_000) }
    }

    private static func runApp(_ action: String, _ args: [String: ManagementValue]) async throws -> ManagementTaskResult {
        // NSApplication.shared rather than NSApp, which is nil until the application object exists.
        let app = NSApplication.shared.delegate as? AppDelegate
        switch action {
        case "reload-pages":
            guard let app else { return .failure("Satellite\u{2019}s window isn\u{2019}t ready yet.") }
            app.reloadAllPagesForAdmin()
            return .success("Reloaded every open page.")
        case "check-updates":
            UpdateChecker.shared.check(silent: true)
            return .success("Checking for updates; Satellite installs one if there is.")
        case "show-message":
            guard let text = args["text"]?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return .failure("show-message needs a text.")
            }
            let title = args["title"]?.text ?? "Message from \(ManagementClient.shared.adminName ?? "your administrator")"
            showMessage(title: String(title.prefix(120)), text: String(text.prefix(2_000)))
            return .success("Shown.")
        case "open-url":
            guard let text = args["url"]?.text, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return .failure("open-url needs an http(s) url.")
            }
            guard let app else { return .failure("Satellite\u{2019}s window isn\u{2019}t ready yet.") }
            app.openForAdmin(url)
            return .success("Opened \(url.absoluteString).")
        default:
            return .failure("Unknown app action \u{201C}\(action)\u{201D} (known: \(appActions.joined(separator: ", "))).")
        }
    }

    /// An alert that doesn't block the task (it returns at once), in front of whatever the user is doing.
    private static func showMessage(title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        let application = NSApplication.shared
        application.requestUserAttention(.informationalRequest)
        if let window = application.keyWindow ?? application.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            DispatchQueue.main.async { alert.runModal() }
        }
    }
}
