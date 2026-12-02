import Foundation
import LocalAuthentication

/// Makes the person at the Mac prove it before something sensitive opens: Touch ID, or the Mac's password when there is
/// no Touch ID or it isn't enrolled.
///
/// Every call asks again. Nothing is remembered between calls (no grace period, no "unlocked until"), so a window left
/// open, or a Mac left unlocked, doesn't carry an earlier proof along. A Mac with no password at all can't prove
/// anything, so the answer there is no.
///
/// This keeps someone at an unlocked Mac out. It is not a replacement for protecting the secret itself (the Keychain
/// does that), and it is only as strong as the caller that asks before showing anything.
@MainActor
enum OwnerAuthentication {
    /// How the question is answered. Replaced by the checks so they can run without a person at the keyboard.
    static var evaluator: (_ reason: String) async -> Bool = { reason in await system(reason) }

    /// Asks now. `reason` is the sentence macOS shows in the prompt, e.g. "Open the administrator console".
    static func confirm(_ reason: String) async -> Bool {
        await evaluator(reason)
    }

    /// The real prompt. With `allowPrompt: false` it never shows one and answers no unless macOS could answer silently
    /// (it never can for this policy), which is what the checks use to exercise this path.
    nonisolated static func system(_ reason: String, allowPrompt: Bool = true) async -> Bool {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.interactionNotAllowed = !allowPrompt
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
                continuation.resume(returning: ok)
            }
        }
    }
}
