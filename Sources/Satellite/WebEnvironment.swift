import Foundation

enum WebEnvironment {
    // Chromium identifies as Chrome on its own (Google sign-in, Service Cloud Voice and other Chrome-only sites
    // accept it), and keeps cookies across sign-in bounces between okta.com, salesforce.com, force.com and sfdc.cl
    // without the tracking-prevention workaround WebKit needed. See WebEngine.swift for how pages are set up.

    private static let salesforceFamily = [
        "salesforce.com", "force.com", "visualforce.com", "salesforce-setup.com", "my.site.com",
    ]

    static func baseDomain(_ host: String) -> String {
        host.lowercased().split(separator: ".").suffix(2).joined(separator: ".")
    }

    // Whether a link that wants a new window should stay inside Satellite
    // (same site, or part of the Salesforce family) instead of the default browser.
    static func isInternal(_ url: URL, from current: URL?) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if salesforceFamily.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        if let currentHost = current?.host {
            return baseDomain(host) == baseDomain(currentHost)
        }
        return false
    }
}
