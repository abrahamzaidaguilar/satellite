import AppKit
import CEFKit

/// What websites may use (microphone, camera, notifications...), asked once per site and remembered, as a browser
/// does. Under WebKit, macOS asked on Satellite's behalf every time; Chromium leaves the question to the app.
///
/// Saved in UserDefaults as origin -> kind -> allowed. Settings > General > Site permissions lists and resets them.
final class SitePermissions: ObservableObject {
    static let shared = SitePermissions()
    private static let defaultsKey = "sitePermissions"

    enum Kind: String, CaseIterable, Identifiable {
        case microphone, camera, screen, notifications, clipboard, geolocation, midi, other
        var id: String { rawValue }

        var title: String {
            switch self {
            case .microphone: return "microphone"
            case .camera: return "camera"
            case .screen: return "screen sharing"
            case .notifications: return "notifications"
            case .clipboard: return "clipboard"
            case .geolocation: return "location"
            case .midi: return "MIDI devices"
            case .other: return "other features"
            }
        }

        /// The kinds in a Chromium permission prompt (`cef_permission_request_types_t`).
        static func kinds(in mask: UInt32) -> [Kind] {
            var kinds: [Kind] = []
            if mask & (1 << 12) != 0 { kinds.append(.microphone) }        // MIC_STREAM
            if mask & ((1 << 2) | (1 << 1)) != 0 { kinds.append(.camera) } // CAMERA_STREAM, PAN_TILT_ZOOM
            if mask & (1 << 15) != 0 { kinds.append(.notifications) }
            if mask & (1 << 4) != 0 { kinds.append(.clipboard) }
            if mask & (1 << 8) != 0 { kinds.append(.geolocation) }
            if mask & (1 << 13) != 0 { kinds.append(.midi) }
            let known: UInt32 = (1 << 12) | (1 << 2) | (1 << 1) | (1 << 15) | (1 << 4) | (1 << 8) | (1 << 13)
            if mask & ~known != 0 { kinds.append(.other) }
            return kinds
        }
    }

    @Published private(set) var decisions: [String: [String: Bool]]

    private init() {
        decisions = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) as? [String: [String: Bool]] ?? [:]
    }

    /// Sites that ask for these kinds without a prompt: Salesforce's softphones (Service Cloud Voice runs Amazon
    /// Connect's contact control panel in a frame) need the microphone the moment a call comes in.
    /// Not amazonaws.com: anyone can host a page there (S3, API Gateway).
    private static let trustedForMedia = ["salesforce.com", "force.com", "awsapps.com", "my.connect.aws"]

    private static func isTrustedForMedia(_ host: String) -> Bool {
        trustedForMedia.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func key(_ origin: String) -> String {
        guard let url = URL(string: origin), let scheme = url.scheme, let host = url.host else { return origin }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
    }

    func decision(_ kind: Kind, origin: String) -> Bool? { decisions[Self.key(origin)]?[kind.rawValue] }

    /// Asks (at most once per site and kind) and calls `completion` with whether all of `kinds` are allowed.
    /// `preset` answers instead of the user, for the checks in Tests/ (no dialog is shown).
    func request(_ kinds: [Kind], origin: String, window: NSWindow?, preset: Bool? = nil, completion: @escaping (Bool) -> Void) {
        let site = Self.key(origin)
        let host = URL(string: site)?.host ?? site
        guard !kinds.isEmpty else { return completion(true) }
        if kinds.contains(where: { decision($0, origin: site) == false }) { return completion(false) }
        let open = kinds.filter { decision($0, origin: site) == nil }
        if open.isEmpty { return completion(true) }
        if site.hasPrefix("https://"), Self.isTrustedForMedia(host), open.allSatisfy({ [.microphone, .camera].contains($0) }) {
            save(open, allowed: true, site: site)
            return completion(true)
        }
        if let preset {
            save(open, allowed: preset, site: site)
            return completion(preset)
        }

        let alert = NSAlert()
        alert.messageText = "\(host) wants to use your \(Self.list(open.map(\.title)))"
        alert.informativeText = "Satellite remembers your choice for this site. You can change it in Settings > General > Site permissions."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don\u{2019}t Allow")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            let allowed = response == .alertFirstButtonReturn
            self?.save(open, allowed: allowed, site: site)
            completion(allowed)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    func forget(site: String) {
        decisions[site] = nil
        persist()
    }

    func forgetAll() {
        decisions.removeAll()
        persist()
    }

    private func save(_ kinds: [Kind], allowed: Bool, site: String) {
        var entry = decisions[site] ?? [:]
        for kind in kinds { entry[kind.rawValue] = allowed }
        decisions[site] = entry
        persist()
    }

    private func persist() { UserDefaults.standard.set(decisions, forKey: Self.defaultsKey) }

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return "features"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}
