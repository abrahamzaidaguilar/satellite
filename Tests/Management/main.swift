import CryptoKit
import Foundation

// Checks the Swift side of the admin protocol (Sources/Satellite/ManagementProtocol.swift): that it agrees with
// the JavaScript tool on the deterministic pieces (enrollment proof, token encoding), that seal/open round-trips,
// and that forged or stale envelopes are refused. With --emit-vector it prints a JSON vector for a cross-language
// check driven by the test script.

var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "  ok  \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

// MARK: Live relay self-test (SatellaConnection against the real relay)

// Exercises the native Swift client the relay API and management use: connect, dynamic subscribe, send, and
// receive. The relay echoes a sender's own message, so one connection can check the whole round trip. Prints
// RELAY-OK or RELAY-TIMEOUT; the test script treats a timeout (no network) as a skip, not a failure.
if CommandLine.arguments.contains("--relay-selftest") {
    final class Holder { var receiver: SatellaConnection?; var sender: SatellaConnection?; var ok = false }
    let holder = Holder()
    let sem = DispatchSemaphore(value: 0)
    let channel = "satadm.selftest.\(UInt32.random(in: 0..<1_000_000))"
    let marker = "ping-\(UInt32.random(in: 0..<1_000_000))"
    Task {
        let receiver = SatellaConnection(host: SatellaConnection.defaultHost, identity: .create(), channels: [channel],
                                         onRelay: { if $0.text == marker { holder.ok = true; sem.signal() } })
        let sender = SatellaConnection(host: SatellaConnection.defaultHost, identity: .create(), channels: [],
                                       onRelay: { _ in })
        holder.receiver = receiver; holder.sender = sender
        do {
            try await receiver.start()                 // subscribed to the channel via its initial list
            try await sender.start()
            try await Task.sleep(nanoseconds: 500_000_000)
            await sender.send(marker, on: channel)     // a second connection broadcasts; the receiver should hear it
        } catch {
            print("RELAY-ERROR \(error.localizedDescription)")
            sem.signal()
        }
    }
    let result = sem.wait(timeout: .now() + 15)
    Task { await holder.receiver?.stop(); await holder.sender?.stop() }
    print(holder.ok ? "RELAY-OK" : (result == .timedOut ? "RELAY-TIMEOUT" : "RELAY-FAIL"))
    exit(holder.ok ? 0 : (result == .timedOut ? 0 : 1))
}

// Reconnection: a built-in connection that drops must come back and resume receiving on its channels — this is
// what makes "it never stays disconnected" true. Wires onClose to reconnect (as RelayManager does), forces a
// drop mid-session over the real relay, then checks a message sent AFTER the drop still arrives (proving the
// socket reconnected AND re-subscribed). Prints RECONNECT-OK / RECONNECT-TIMEOUT.
if CommandLine.arguments.contains("--relay-reconnect") {
    final class Box { var receiver: SatellaConnection?; var sender: SatellaConnection?; var got = Set<String>() }
    let box = Box()
    let channel = "satadm.reconx.\(UInt32.random(in: 0..<1_000_000))"
    let before = "before-\(UInt32.random(in: 0..<1_000_000))"
    let after = "after-\(UInt32.random(in: 0..<1_000_000))"
    let firstSem = DispatchSemaphore(value: 0)   // signalled when `before` arrives
    let secondSem = DispatchSemaphore(value: 0)   // signalled when `after` arrives (post-reconnect)

    func reconnect() {
        Task {
            // Back off briefly then restart; start() re-subscribes the channel list, same as RelayManager.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            for attempt in 0..<10 where await box.receiver?.isRunning != true {
                do { try await box.receiver?.start(); break } catch { try? await Task.sleep(nanoseconds: 2_000_000_000); _ = attempt }
            }
        }
    }

    Task {
        let receiver = SatellaConnection(host: SatellaConnection.defaultHost, identity: .create(), channels: [channel],
            onRelay: { relay in
                if relay.text == before { box.got.insert(before); firstSem.signal() }
                if relay.text == after { box.got.insert(after); secondSem.signal() }
            }, onClose: { reconnect() })
        let sender = SatellaConnection(host: SatellaConnection.defaultHost, identity: .create(), channels: [], onRelay: { _ in })
        box.receiver = receiver; box.sender = sender
        do {
            try await receiver.start()
            try await sender.start()
            try await Task.sleep(nanoseconds: 500_000_000)
            await sender.send(before, on: channel)
        } catch { print("RECONNECT-ERROR \(error.localizedDescription)"); firstSem.signal(); secondSem.signal() }
    }

    // 1) baseline delivery works, 2) force a drop, 3) delivery still works after the automatic reconnect.
    let base = firstSem.wait(timeout: .now() + 15)
    if base == .timedOut { print("RECONNECT-TIMEOUT (no baseline)"); exit(1) }
    Task { await box.receiver?.simulateDropForTesting() }
    Task {
        try? await Task.sleep(nanoseconds: 6_000_000_000)   // let it notice the drop and reconnect+resubscribe
        await box.sender?.send(after, on: channel)
    }
    let second = secondSem.wait(timeout: .now() + 20)
    Task { await box.receiver?.stop(); await box.sender?.stop() }
    print(second == .timedOut ? "RECONNECT-TIMEOUT (no delivery after drop)" : "RECONNECT-OK")
    exit(second == .timedOut ? 1 : 0)
}

// MARK: Cross-language vector mode

if CommandLine.arguments.contains("--emit-vector") {
    // Fixed-ish keys so the Node side can load them: print both parties' private keys (base64url raw) and a sealed
    // message from admin to device. The script loads these in JS and opens the envelope.
    let admin = Management.Keys.create()
    let device = Management.Keys.create()
    struct Payload: Codable { var type = "policy"; var id = Management.newID(); var ts = Management.now(); var policy: ManagementPolicy }
    let payload = Payload(policy: ManagementPolicy(version: 5, issuedAt: 0, blockedIds: ["evil.ext"], pinned: ["quick-link": "1.2.0"], lockedSettings: ["mcp": "read"]))
    let sealed = try! Management.seal(admin, toSign: device.signHex, toKx: device.kxB64, payload)
    func jwk(_ priv: Data, _ pub: Data) -> [String: String] {
        ["d": priv.base64URLString, "x": pub.base64URLString]
    }
    let vector: [String: Any] = [
        "adminSignHex": admin.signHex, "adminKxB64": admin.kxB64,
        "device": [
            "sign": jwk(device.signing.rawRepresentation, device.signing.publicKey.rawRepresentation),
            "kx": jwk(device.agreement.rawRepresentation, device.agreement.publicKey.rawRepresentation),
        ],
        "sealed": sealed,
    ]
    let data = try! JSONSerialization.data(withJSONObject: vector)
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}

extension Data { var base64URLString: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
} }

// MARK: Agreement with the JS reference values (tools/satellite-admin generated these)

let secret = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc="
let adminSign = String(repeating: "a", count: 64)
let refKx = "CQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQk="
let proof = try! Management.enrollProof(secret: secret, deviceSign: adminSign, deviceKx: refKx)
check(proof == "PtitgfDVqMomZccVY89oD9vj5qy+SptGy8V8zK4B6QA=", "enroll proof matches the JavaScript tool")

let token = try! Management.parseToken("satadm1.eyJhIjoiYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYWFhYSIsImsiOiJDUWtKQ1FrSkNRa0pDUWtKQ1FrSkNRa0pDUWtKQ1FrSkNRa0pDUWtKQ1FrPSIsIm4iOiJUZWFtIiwicyI6IkJ3Y0hCd2NIQndjSEJ3Y0hCd2NIQndjSEJ3Y0hCd2NIQndjSEJ3Y0hCd2M9IiwiZSI6MjAwMDAwMDAwMCwiaCI6IndzczovL2gifQ")
check(token.a == adminSign && token.n == "Team" && token.h == "wss://h" && token.s == secret, "token from the JavaScript tool parses")
check(Management.tokenValid(token), "a dated token from the tool is in date")

// A profile (expiry 0) parses and never expires — this is the mandatory, baked-in path.
let profile = try! Management.parseToken("satadm1.eyJhIjoiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYmJiYiIsImsiOiJBd01EQXdNREF3TURBd01EQXdNREF3TURBd01EQXdNREF3TURBd01EQXdNPSIsIm4iOiJUZWFtIiwicyI6IkJRVUZCUVVGQlFVRkJRVUZCUVVGQlFVRkJRVUZCUVVGQlFVRkJRVUZCUVU9IiwiZSI6MH0")
check(profile.e == 0 && Management.tokenValid(profile), "a profile (expiry 0) parses and never expires")

// MARK: Round trips within Swift

let admin = Management.Keys.create()
let device = Management.Keys.create()
struct Msg: Codable { var type = "policy"; var id = Management.newID(); var ts = Management.now(); var policy: ManagementPolicy }
let policy = ManagementPolicy(version: 3, issuedAt: Management.now(), blockedIds: ["x.y"], pinned: [:], lockedSettings: ["agent-text": "none"])
let sealed = try! Management.seal(admin, toSign: device.signHex, toKx: device.kxB64, Msg(policy: policy))

if let env = Management.peek(sealed, keys: device) {
    check(env.f == admin.signHex, "device sees an envelope addressed to it")
    struct Carrier: Decodable { var policy: ManagementPolicy }
    let opened = try? Management.open(Carrier.self, device, env, senderKx: admin.kxB64)
    check(opened?.1.policy == policy, "open round-trips the policy")
} else {
    check(false, "peek found the envelope")
}

let other = Management.Keys.create()
check(Management.peek(sealed, keys: other) == nil, "peek rejects an envelope for someone else")

// Forged signature: re-sign nothing; flip a ciphertext byte and keep the old signature.
if var env = Management.peek(sealed, keys: device) {
    env.c = String(env.c.dropLast()) + (env.c.hasSuffix("A") ? "B" : "A")
    struct Carrier: Decodable { var policy: ManagementPolicy }
    check((try? Management.open(Carrier.self, device, env, senderKx: admin.kxB64)) == nil, "open rejects a tampered envelope")
}

// Stale message.
struct Stale: Codable { var type = "policy"; var id = Management.newID(); var ts: Double }
let staleSealed = try! Management.seal(admin, toSign: device.signHex, toKx: device.kxB64, Stale(ts: Management.now() - (Management.maxSkew + 60) * 1000))
if let env = Management.peek(staleSealed, keys: device) {
    check((try? Management.open(Management.Message.self, device, env, senderKx: admin.kxB64)) == nil, "open rejects a stale message")
}

// MARK: MCP mode enforcement

// An administrator setting mcp=off must take the local MCP server down (not just refuse): applyMode() removes the
// socket; full/read bring it back. The socket lives under SATELLITE_HOME, so its presence is the signal.
MainActor.assumeIsolated {
    let socket = MCPSocket.path
    UserDefaults.standard.set(MCPMode.full.rawValue, forKey: MCPDefaults.mode)
    MCPBridge.shared.applyMode()
    check(FileManager.default.fileExists(atPath: socket), "MCP server runs when mode is full")

    UserDefaults.standard.set(MCPMode.off.rawValue, forKey: MCPDefaults.mode)
    MCPBridge.shared.applyMode()
    check(!FileManager.default.fileExists(atPath: socket), "MCP server is taken down when an admin sets mcp=off")

    UserDefaults.standard.set(MCPMode.read.rawValue, forKey: MCPDefaults.mode)
    MCPBridge.shared.applyMode()
    check(FileManager.default.fileExists(atPath: socket), "MCP server comes back for read-only")
    MCPBridge.shared.stop()
    UserDefaults.standard.removeObject(forKey: MCPDefaults.mode)
}

// MARK: Queued tasks (what the admin's Send command delivers)

// The task as the admin tool puts it on the wire (tasks.mjs `wire`), decoded and run by this device: an extension's
// command with its arguments, refusals with reasons, and the log that makes a repeated delivery run once.
MainActor.assumeIsolated {
    func decode(_ json: String) -> ManagementTask? { try? JSONDecoder().decode(ManagementTask.self, from: Data(json.utf8)) }
    func run(_ task: ManagementTask) -> ManagementTaskResult {
        var result = ManagementTaskResult.failure("no answer")
        var done = false
        Task { @MainActor in result = await ManagementTasks.run(task); done = true }
        let end = Date().addingTimeInterval(10)
        while !done, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return result
    }

    let command = decode(#"{"taskId":"t1","kind":"command","target":"demo/echo","action":null,"args":{"word":"hi","n":3,"loud":true,"none":null}}"#)
    check(command?.args?["word"] == .string("hi") && command?.args?["n"] == .number(3) && command?.args?["loud"] == .bool(true) && command?.args?["none"] == .null,
          "a task's arguments decode: text, numbers, true/false, null")
    check(decode(#"{"taskId":"t","kind":"command","target":"x/y","args":{"bad":{"nested":1}}}"#) == nil, "nested argument values are refused")
    if let command {
        let missing = run(command)
        check(!missing.ok && missing.error?.hasPrefix("No command \u{201C}demo/echo\u{201D}") == true, "an extension command that isn't there fails with a reason")
    }
    let unknownApp = run(decode(#"{"taskId":"t2","kind":"app","target":"format-disk"}"#)!)
    check(!unknownApp.ok && unknownApp.error?.contains("Unknown app action") == true, "an unknown app action is refused")
    let badURL = run(decode(#"{"taskId":"t3","kind":"app","target":"open-url","args":{"url":"file:///etc/passwd"}}"#)!)
    check(!badURL.ok && badURL.error?.contains("http(s)") == true, "open-url takes only http(s)")
    let noText = run(decode(#"{"taskId":"t4","kind":"app","target":"show-message","args":{}}"#)!)
    check(!noText.ok && noText.error == "show-message needs a text.", "show-message needs a text")
    let badExt = run(decode(#"{"taskId":"t5","kind":"extension","target":"../evil","action":"uninstall"}"#)!)
    check(!badExt.ok && badExt.error?.contains("isn\u{2019}t an extension id") == true, "an extension task checks the id")
    let notInstalled = run(decode(#"{"taskId":"t6","kind":"extension","target":"not-here","action":"disable"}"#)!)
    check(!notInstalled.ok && notInstalled.error == "not-here isn\u{2019}t installed on this Mac.", "disabling an extension that isn't installed says so")
    let futureKind = run(decode(#"{"taskId":"t7","kind":"teleport","target":"x"}"#)!)
    check(!futureKind.ok && futureKind.error?.contains("may be too old") == true, "a kind this Satellite doesn't know says it may be too old")
    check(ManagementTasks.appActions == ["reload-pages", "check-updates", "show-message", "open-url"], "the app actions match the admin tool's")

    // Run once: a task already done is answered from the log; one interrupted mid-run isn't run again.
    let log = ManagementTaskLog.shared
    log.record("done-1", .success("first"))
    check(log.result(for: "done-1") == .success("first"), "a task already run is answered with its first result")
    log.markRunning("half-1")
    check(log.result(for: "half-1")?.ok == false && log.result(for: "half-1")?.error?.contains("wasn\u{2019}t run again") == true,
          "a task interrupted mid-run isn't run a second time")
    check(log.result(for: "never") == nil, "a new task id has no result yet")
}

print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
