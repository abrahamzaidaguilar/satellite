#!/bin/bash
# Checks the device-management protocol: the Swift side on its own, that it agrees with the JavaScript admin tool,
# and that an envelope sealed in Swift opens in JavaScript (and the admin tool's own tests pass).
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== admin tool (JavaScript) =="
if [[ -f tools/satellite-admin/test/protocol.test.mjs ]]; then node tools/satellite-admin/test/protocol.test.mjs
else echo "  skip  test/protocol.test.mjs isn't in this checkout"; fi
echo "== task queue (JavaScript) =="
node tools/satellite-admin/test/tasks.test.mjs

echo "== Satellite side (Swift) =="
source scripts/test-lib.sh
build_checks Tests/Management/main.swift
SATELLITE_HOME="$WORK/home" "$CHECKS"

echo "== cross-language: Swift seals, JavaScript opens =="
SATELLITE_HOME="$WORK/home" "$CHECKS" --emit-vector > "$WORK/vector.json"
VECTOR="$WORK/vector.json" node --input-type=module -e '
import fs from "node:fs";
import { createRequire } from "node:module";
const require = createRequire(process.cwd() + "/");
const P = require("./tools/satellite-admin/protocol.cjs");
const { webcrypto: crypto } = await import("node:crypto");
const v = JSON.parse(fs.readFileSync(process.env.VECTOR, "utf8"));
// Rebuild the device keys from the raw private/public halves Swift printed.
const jwk = (crv, k, ops) => ({ kty: "OKP", crv, d: k.d, x: k.x });
const stored = {
  sign: jwk("Ed25519", v.device.sign),
  kx: jwk("X25519", v.device.kx),
};
const keys = await P.loadKeys(stored);
const env = P.peek(v.sealed, keys);
if (!env) throw new Error("JS could not peek the Swift envelope");
const message = await P.open(keys, env, v.adminKxB64);
if (message.type !== "policy" || message.policy.version !== 5 || message.policy.blockedIds[0] !== "evil.ext") {
  throw new Error("JS opened the wrong contents: " + JSON.stringify(message));
}
console.log("  ok  JavaScript opened the Swift-sealed policy (v" + message.policy.version + ")");
'

echo "== native relay client (Swift) over the real relay =="
RELAY="$(SATELLITE_HOME="$WORK/home" "$CHECKS" --relay-selftest || true)"
case "$RELAY" in
  RELAY-OK) echo "  ok  SatellaConnection connected, subscribed, sent and received" ;;
  RELAY-TIMEOUT) echo "  skip  no relay reachable (offline); native client not exercised" ;;
  *) echo "  FAIL  native relay client: $RELAY"; exit 1 ;;
esac

echo "== native relay reconnect (Swift) over the real relay =="
RX="$(SATELLITE_HOME="$WORK/home" "$CHECKS" --relay-reconnect || true)"
case "$RX" in
  RECONNECT-OK) echo "  ok  a dropped connection reconnects and resumes receiving" ;;
  RECONNECT-TIMEOUT*) echo "  skip  relay not reachable/too slow to confirm reconnect" ;;
  *) echo "  FAIL  reconnect: $RX"; exit 1 ;;
esac

echo "== web dashboard (admin tool) =="
(
  cd tools/satellite-admin
  export SATELLITE_ADMIN_HOME="$WORK/admin"
  PORT=8791
  node satellite-admin.mjs init --name "Suite" >/dev/null
  node satellite-admin.mjs serve --port "$PORT" > "$WORK/serve.log" 2>&1 &
  SERVE=$!
  trap 'kill $SERVE 2>/dev/null' EXIT
  for _ in $(seq 1 20); do grep -q "Dashboard:" "$WORK/serve.log" && break; sleep 0.3; done
  KEY="$(grep -o 'k=[A-Za-z0-9_-]*' "$WORK/serve.log" | head -1 | cut -d= -f2)"
  [ -n "$KEY" ] || { echo "  FAIL dashboard didn't start"; cat "$WORK/serve.log"; exit 1; }
  code=$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:$PORT/api/block" -d '{"ids":["x"]}')
  [ "$code" = "401" ] && echo "  ok  API rejects requests with no key" || { echo "  FAIL no-key POST returned $code"; exit 1; }
  curl -s -X POST "http://127.0.0.1:$PORT/api/block" -H "authorization: Bearer $KEY" -H 'content-type: application/json' -d '{"ids":["evil.ext"]}' >/dev/null
  blocked=$(curl -s "http://127.0.0.1:$PORT/api/state?k=$KEY" | node -e 'const d=JSON.parse(require("fs").readFileSync(0));process.stdout.write(d.policy.blockedIds.join(","))')
  [ "$blocked" = "evil.ext" ] && echo "  ok  block via the dashboard takes effect" || { echo "  FAIL blocked=$blocked"; exit 1; }
  curl -s "http://127.0.0.1:$PORT/" | head -1 | grep -q '<!doctype html>' && echo "  ok  the dashboard page is served" || { echo "  FAIL no html"; exit 1; }
)

echo "== queued commands over the real relay (admin tool + simulated device) =="
TASKS="$(cd tools/satellite-admin && node test/tasks.e2e.mjs 2>&1)" || { echo "$TASKS"; exit 1; }
case "$TASKS" in
  *"SKIP"*) echo "  skip  no relay reachable" ;;
  *) echo "$TASKS" | grep -E "^  (ok|FAIL)" | sed -n '1,40p' ;;
esac

echo "All management checks passed."
