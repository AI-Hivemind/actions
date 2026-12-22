#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SH="${SCRIPT_DIR}/../coolify-deploy/deploy.sh"

TMP_DIR="$(mktemp -d)"
MOCK_PID=""
cleanup() {
  if [ -n "$MOCK_PID" ]; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

python3 - "$TMP_DIR" <<'PY' &
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

state_dir = Path(sys.argv[1])
counts = {"retry": 0, "poll": 0}
log_file = state_dir / "requests.jsonl"

def record(entry):
    with log_file.open("a") as f:
        f.write(json.dumps(entry) + "\n")

class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        record({"method": "GET", "path": parsed.path, "query": qs, "auth": self.headers.get("Authorization")})
        if parsed.path == "/oidc":
            if self.headers.get("Authorization") != "Bearer gh-req-token":
                return self._send(401, {"error": "bad oidc req token"})
            return self._send(200, {"value": "mock-oidc-jwt"})
        if parsed.path == "/api/v1/deployments/dep-poll-ok":
            counts["poll"] += 1
            status = "in_progress" if counts["poll"] < 2 else "finished"
            return self._send(200, {"deployment_uuid": "dep-poll-ok", "status": status})
        if parsed.path == "/api/v1/deployments/dep-403":
            return self._send(403, {"message": "forbidden"})
        if parsed.path == "/api/v1/deployments/dep-fail":
            return self._send(200, {"deployment_uuid": "dep-fail", "status": "failed"})
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode() if length else ""
        body = json.loads(raw) if raw else None
        qs = parse_qs(parsed.query)
        record({"method": "POST", "path": parsed.path, "query": qs, "auth": self.headers.get("Authorization"), "body": body})

        if parsed.path == "/api/v1/deploy":
            if self.headers.get("Authorization") != "Bearer test-token":
                return self._send(401, {"error": "unauthorized"})
            if qs.get("uuid") == ["webhook-ok"]:
                return self._send(200, {"deployments": [{"deployment_uuid": "dep-webhook-1"}]})
            if qs.get("uuid") == ["retry-once"]:
                counts["retry"] += 1
                if counts["retry"] == 1:
                    return self._send(502, {"error": "bad gateway"})
                return self._send(200, {"deployment_uuid": "dep-retry-1"})
            if body and body.get("uuid") == "app-poll-ok":
                return self._send(200, {"deployment_uuid": "dep-poll-ok"})
            if body and body.get("uuid") == "app-403":
                return self._send(200, {"deployment_uuid": "dep-403"})
            if body and body.get("uuid") == "app-fail":
                return self._send(200, {"deployment_uuid": "dep-fail"})
            return self._send(400, {"error": "unknown uuid"})

        if parsed.path == "/v1/coolify/deploy":
            auth = self.headers.get("Authorization")
            if auth not in ("Bearer mock-oidc-jwt", "Bearer static-relay-token"):
                return self._send(401, {"error": "unauthorized relay"})
            if body and body.get("app_uuid") == "relay-app-ok":
                return self._send(200, {"deployment_uuid": "dep-relay-1", "status": "finished"})
            if body and body.get("app_uuid") == "relay-app-unverified":
                return self._send(200, {"deployment_uuid": "dep-relay-2", "status": "unverified"})
            if body and body.get("app_uuid") == "relay-app-fail":
                return self._send(200, {"deployment_uuid": "dep-relay-3", "status": "failed"})
            return self._send(400, {"error": "bad relay payload"})

        return self._send(404, {"error": "not found"})

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(state_dir / "port").write_text(str(server.server_port))
server.serve_forever()
PY
MOCK_PID=$!

for _ in $(seq 1 50); do
  if [ -s "${TMP_DIR}/port" ]; then
    break
  fi
  sleep 0.1
done
PORT="$(cat "${TMP_DIR}/port")"
BASE="http://127.0.0.1:${PORT}"

assert_out() {
  local file="$1" key="$2" expected="$3"
  local actual
  actual="$(grep "^${key}=" "$file" | tail -n1 | cut -d= -f2-)"
  if [ "$actual" != "$expected" ]; then
    echo "FAIL: expected ${key}=${expected}, got ${actual}" >&2
    exit 1
  fi
}

echo "Test 1: direct webhook-url sends POST and queues"
OUT="${TMP_DIR}/out1"
: > "$OUT"
GITHUB_OUTPUT="$OUT" \
  WEBHOOK_URL="${BASE}/api/v1/deploy?uuid=webhook-ok" \
  COOLIFY_TOKEN="test-token" \
  bash "$DEPLOY_SH"
assert_out "$OUT" "deployment-uuid" "dep-webhook-1"
assert_out "$OUT" "status" "queued"

echo "Test 2: direct coolify-url + app-uuid with wait=true polls to finished"
OUT="${TMP_DIR}/out2"
: > "$OUT"
GITHUB_OUTPUT="$OUT" \
  COOLIFY_URL="$BASE" \
  APP_UUID="app-poll-ok" \
  COOLIFY_TOKEN="test-token" \
  WAIT_FOR_DEPLOY="true" \
  POLL_INTERVAL_SECONDS="1" \
  TIMEOUT_SECONDS="10" \
  bash "$DEPLOY_SH"
assert_out "$OUT" "deployment-uuid" "dep-poll-ok"
assert_out "$OUT" "status" "finished"

echo "Test 3: HTTP 403 on status poll warns and passes when allow-unverified-status=true"
OUT="${TMP_DIR}/out3"
: > "$OUT"
MSG="$(GITHUB_OUTPUT="$OUT" \
  COOLIFY_URL="$BASE" \
  APP_UUID="app-403" \
  COOLIFY_TOKEN="test-token" \
  WAIT_FOR_DEPLOY="true" \
  POLL_INTERVAL_SECONDS="1" \
  ALLOW_UNVERIFIED_STATUS="true" \
  bash "$DEPLOY_SH")"
grep -q "::warning::" <<< "$MSG"
assert_out "$OUT" "deployment-uuid" "dep-403"
assert_out "$OUT" "status" "unverified"

echo "Test 4: HTTP 403 on status poll fails when allow-unverified-status=false"
if COOLIFY_URL="$BASE" \
  APP_UUID="app-403" \
  COOLIFY_TOKEN="test-token" \
  WAIT_FOR_DEPLOY="true" \
  POLL_INTERVAL_SECONDS="1" \
  ALLOW_UNVERIFIED_STATUS="false" \
  bash "$DEPLOY_SH" >/dev/null 2>&1; then
  echo "FAIL: expected exit 1 on 403 with allow-unverified-status=false" >&2
  exit 1
fi

echo "Test 5: transient HTTP 502 retries and succeeds"
OUT="${TMP_DIR}/out5"
: > "$OUT"
GITHUB_OUTPUT="$OUT" \
  WEBHOOK_URL="${BASE}/api/v1/deploy?uuid=retry-once" \
  COOLIFY_TOKEN="test-token" \
  BACKOFF_BASE_SECONDS="0" \
  MAX_RETRIES="2" \
  bash "$DEPLOY_SH"
assert_out "$OUT" "deployment-uuid" "dep-retry-1"
assert_out "$OUT" "status" "queued"

echo "Test 6: relay mode with GitHub OIDC"
OUT="${TMP_DIR}/out6"
: > "$OUT"
GITHUB_OUTPUT="$OUT" \
  RELAY_URL="$BASE" \
  APP_UUID="relay-app-ok" \
  WAIT_FOR_DEPLOY="true" \
  ACTIONS_ID_TOKEN_REQUEST_URL="${BASE}/oidc?foo=bar" \
  ACTIONS_ID_TOKEN_REQUEST_TOKEN="gh-req-token" \
  GITHUB_SHA="0123456789abcdef0123456789abcdef01234567" \
  GITHUB_REPOSITORY="example-org/example-repo" \
  GITHUB_REF="refs/heads/main" \
  bash "$DEPLOY_SH"
assert_out "$OUT" "deployment-uuid" "dep-relay-1"
assert_out "$OUT" "status" "finished"

echo "Test 7: relay mode unverified warns (true) and fails (false)"
OUT="${TMP_DIR}/out7"
: > "$OUT"
MSG="$(GITHUB_OUTPUT="$OUT" \
  RELAY_URL="$BASE" \
  APP_UUID="relay-app-unverified" \
  COOLIFY_TOKEN="static-relay-token" \
  ALLOW_UNVERIFIED_STATUS="true" \
  bash "$DEPLOY_SH")"
grep -q "::warning::" <<< "$MSG"
assert_out "$OUT" "status" "unverified"

if RELAY_URL="$BASE" \
  APP_UUID="relay-app-unverified" \
  COOLIFY_TOKEN="static-relay-token" \
  ALLOW_UNVERIFIED_STATUS="false" \
  bash "$DEPLOY_SH" >/dev/null 2>&1; then
  echo "FAIL: expected exit 1 on unverified relay status" >&2
  exit 1
fi

echo "Test 8: direct failed deployment exits non-zero"
if COOLIFY_URL="$BASE" \
  APP_UUID="app-fail" \
  COOLIFY_TOKEN="test-token" \
  WAIT_FOR_DEPLOY="true" \
  POLL_INTERVAL_SECONDS="1" \
  bash "$DEPLOY_SH" >/dev/null 2>&1; then
  echo "FAIL: expected exit 1 on failed deployment" >&2
  exit 1
fi

echo "Test 9: relay failed deployment exits non-zero"
if RELAY_URL="$BASE" \
  APP_UUID="relay-app-fail" \
  COOLIFY_TOKEN="static-relay-token" \
  bash "$DEPLOY_SH" >/dev/null 2>&1; then
  echo "FAIL: expected exit 1 on relay failed deployment" >&2
  exit 1
fi

echo "All coolify-deploy tests passed."
