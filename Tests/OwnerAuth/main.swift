// OwnerAuthentication: it asks every time, passes the reason on, and says no when it isn't proven. Run by
// scripts/test-owner-auth.sh. No person is needed: the answer is stubbed, and the real prompt is only exercised with
// prompting switched off.
import AppKit

_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); if !ok { failures += 1 } }

let done = DispatchSemaphore(value: 0)
Task { @MainActor in
    var asked: [String] = []
    var answer = true
    OwnerAuthentication.evaluator = { reason in asked.append(reason); return answer }

    check(await OwnerAuthentication.confirm("Open the console"), "a yes from the Mac is a yes")
    check(asked == ["Open the console"], "the reason is what the prompt says")

    // Every call asks again: a proof is not kept for the next one.
    _ = await OwnerAuthentication.confirm("Open the console")
    _ = await OwnerAuthentication.confirm("Open the console")
    check(asked.count == 3, "three opens ask three times (\(asked.count))")

    answer = false
    check(!(await OwnerAuthentication.confirm("Open the console")), "a refusal is a no")
    check(asked.count == 4, "a refusal is asked for too")

    // The real path with prompting off: never a yes, never a prompt, and it returns.
    check(!(await OwnerAuthentication.system("Open the console", allowPrompt: false)),
          "the system check says no when it may not prompt")

    done.signal()
}
while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
