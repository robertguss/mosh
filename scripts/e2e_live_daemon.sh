#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOSH_BIN="${MOSH_BIN:-$HOME/.local/bin/mosh}"
MO_BIN="${MO_BIN:-mo}"

if [[ ! -x "$MOSH_BIN" ]]; then
  echo "missing mosh binary at $MOSH_BIN" >&2
  exit 1
fi

TMPDIR="$(mktemp -d /tmp/mosh-live-e2e-XXXXXX)"
SERVE_PID=""

cleanup() {
  if [[ -n "${SERVE_PID:-}" ]] && kill -0 "$SERVE_PID" 2>/dev/null; then
    kill "$SERVE_PID" 2>/dev/null || true
    wait "$SERVE_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

mkdir -p \
  "$TMPDIR/src" \
  "$TMPDIR/tests" \
  "$TMPDIR/.git" \
  "$TMPDIR/node_modules/pkg" \
  "$TMPDIR/target/debug" \
  "$TMPDIR/web/frontend/dist"

cat > "$TMPDIR/mo.toml" <<'EOF'
[package]
name = "e2e"
arvo = "0.1"
EOF
cat > "$TMPDIR/Cargo.toml" <<'EOF'
[package]
name = "e2e-rust"
EOF
cat > "$TMPDIR/package.json" <<'EOF'
{"name":"e2e-ts"}
EOF
cat > "$TMPDIR/pyproject.toml" <<'EOF'
[project]
name = "e2e-py"
EOF

cat > "$TMPDIR/src/widget.rs" <<'EOF'
pub fn render_widget() -> i32 {
    1
}
EOF
cat > "$TMPDIR/src/helper.ts" <<'EOF'
export function formatLabel(name: string): string {
    return name.trim();
}
EOF
cat > "$TMPDIR/src/tool.py" <<'EOF'
def compute_score(x: int) -> int:
    return x + 1
EOF
cat > "$TMPDIR/src/sample.mo" <<'EOF'
module Sample
fn greet(name: Text) : Text
  "hi #{name}"
end
EOF
cat > "$TMPDIR/tests/widget_test.rs" <<'EOF'
fn test_render_widget() {
    assert_eq!(1, 1);
}
EOF

echo "ignored" > "$TMPDIR/.git/config"
echo "export function junk() {}" > "$TMPDIR/node_modules/pkg/junk.ts"
echo "fn generated() {}" > "$TMPDIR/target/debug/gen.rs"

if [[ -d "$REPO_ROOT/web/frontend/dist" ]]; then
  cp -R "$REPO_ROOT/web/frontend/dist/." "$TMPDIR/web/frontend/dist/"
fi

cd "$REPO_ROOT"
MOSH_INTERNAL_TOKEN="e2e-internal-tok" "$MO_BIN" serve src/main.mo \
  --port 0 \
  --bind 127.0.0.1 \
  --data "$TMPDIR" \
  --ready-file "$TMPDIR/ready.json" \
  >"$TMPDIR/serve.log" 2>&1 &
SERVE_PID="$!"

for _ in $(seq 1 100); do
  if [[ -s "$TMPDIR/ready.json" ]]; then
    break
  fi
  if ! kill -0 "$SERVE_PID" 2>/dev/null; then
    echo "mo serve died early:" >&2
    cat "$TMPDIR/serve.log" >&2
    exit 1
  fi
  sleep 0.1
done

if [[ ! -s "$TMPDIR/ready.json" ]]; then
  echo "timed out waiting for ready.json" >&2
  cat "$TMPDIR/serve.log" >&2
  exit 1
fi

URL="$(python3 - "$TMPDIR/ready.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
if "url" in d and d["url"]:
    print(d["url"].rstrip("/"))
elif "port" in d:
    host = d.get("bind") or d.get("host") or "127.0.0.1"
    print(f"http://{host}:{d['port']}")
else:
    raise SystemExit(f"unexpected ready.json: {d}")
PY
)"
echo "Live daemon URL: $URL"

HEALTH_OUT="$(curl -fsS "$URL/health")"
echo "HEALTH: $HEALTH_OUT"
echo "$HEALTH_OUT" | grep -q '"ok":true'

IDX1_OUT="$("$MOSH_BIN" --server "$URL" index)"
echo "INDEX #1:"
echo "$IDX1_OUT"
echo "$IDX1_OUT" | grep -Eq 'updated=[1-9]'
if echo "$IDX1_OUT" | grep -q 'node_modules'; then
  echo "crawler leaked node_modules!" >&2
  exit 1
fi

IDX2_OUT="$("$MOSH_BIN" --server "$URL" index)"
echo "INDEX #2: $(echo "$IDX2_OUT" | head -n 1)"
echo "$IDX2_OUT" | grep -q 'updated=0'

ORIENT_OUT="$("$MOSH_BIN" --server "$URL" orient)"
echo "ORIENT:"
echo "$ORIENT_OUT"
echo "$ORIENT_OUT" | grep -q 'PEEK ORIENTATION MAP'
echo "$ORIENT_OUT" | grep -q 'mo+arvo'
echo "$ORIENT_OUT" | grep -q 'rust'
echo "$ORIENT_OUT" | grep -q 'typescript'
echo "$ORIENT_OUT" | grep -q 'python'

RUN_OUT="$("$MOSH_BIN" --server "$URL" run --session-id e2e --steer "verify live")"
echo "RUN: $RUN_OUT"
echo "$RUN_OUT" | grep -q 'Enqueued \[steer\]'

BAD_SSE_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$URL/internal/sse" \
  -H 'Content-Type: application/json' \
  -H 'X-Mosh-Internal-Token: wrong-tok' \
  -d '{"topic":"session:e2e","event":"mosh.token.delta","payload":{"delta":"nope"}}')"
test "$BAD_SSE_CODE" = "401"

GOOD_SSE_OUT="$(curl -fsS -X POST "$URL/internal/sse" \
  -H 'Content-Type: application/json' \
  -H 'X-Mosh-Internal-Token: e2e-internal-tok' \
  -d '{"topic":"session:e2e","event":"mosh.token.delta","payload":{"delta":"hi"}}')"
echo "$GOOD_SSE_OUT" | grep -q '"ok":true'

CFG_OUT="$(curl -fsS -X POST "$URL/api/sessions/e2e/config" \
  -H 'Content-Type: application/json' \
  -d '{"provider":"gemini","model_id":"gemini-2.5-flash"}')"
echo "$CFG_OUT" | grep -q 'gemini-2.5-flash'

CPS_OUT="$(curl -fsS "$URL/api/sessions/e2e/checkpoints")"
echo "$CPS_OUT" | grep -q '"checkpoints"'

GIT_ST_OUT="$(curl -fsS "$URL/api/git/status")"
echo "GIT STATUS: $GIT_ST_OUT"
echo "$GIT_ST_OUT" | grep -q '"ok"'

COMP_OUT="$(curl -fsS "$URL/api/complete?q=main")"
echo "$COMP_OUT" | grep -q '"files"'
echo "$COMP_OUT" | grep -q '"symbols"'

COST_OUT="$(curl -fsS "$URL/api/sessions/e2e/cost")"
echo "$COST_OUT" | grep -q '"total_usd"'
echo "$COST_OUT" | grep -q '"estimated_cache_savings_usd"'

APPR_OUT="$(curl -fsS "$URL/api/sessions/e2e/approvals")"
echo "$APPR_OUT" | grep -q '"pending_count":0'

CANCEL_OUT="$(curl -fsS -X POST "$URL/api/sessions/e2e/cancel" -H 'Content-Type: application/json' -d '{}')"
echo "$CANCEL_OUT" | grep -q '"cancelling":true'

FOLD_OUT="$(curl -fsS -X POST "$URL/api/sessions/e2e/fold" -H 'Content-Type: application/json' -d '{}')"
echo "$FOLD_OUT" | grep -q '"folded"'

MCPS_OUT="$(curl -fsS "$URL/api/mcp/servers")"
echo "$MCPS_OUT" | grep -q '"servers"'

SPEC_OUT="$(curl -fsS -X POST "$URL/api/sessions/e2e/speculate" \
  -H 'Content-Type: application/json' \
  -d '{"prompt":"smoke test speculation","labels":["b1","b2"]}')"
echo "$SPEC_OUT" | grep -q '"branches"'

SPECS_LIST="$(curl -fsS "$URL/api/sessions/e2e/speculations")"
echo "$SPECS_LIST" | grep -q 'spec_e2e_1'

WDIFF_OUT="$(curl -fsS "$URL/api/worlds/spec_e2e_1_1_b1/diff")"
echo "$WDIFF_OUT" | grep -q '"summary"'

WORLDS_LIST="$(curl -fsS "$URL/api/worlds")"
echo "$WORLDS_LIST" | grep -q 'spec_e2e_1_1_b1'

set +e
curl -sS --max-time 1 -D "$TMPDIR/sse.hdr" -o "$TMPDIR/sse.body" "$URL/api/sessions/e2e/stream"
set -e
grep -q '200 OK' "$TMPDIR/sse.hdr"
grep -qi 'content-type: text/event-stream' "$TMPDIR/sse.hdr"

MCP_OUT="$(curl -fsS -X POST "$URL/mcp" \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')"
echo "MCP: $(echo "$MCP_OUT" | head -c 160)"
echo "$MCP_OUT" | grep -q '"tools"'

APP_OUT="$(curl -fsS "$URL/app")"
echo "$APP_OUT" | grep -q 'data-page'

curl -fsS -D "$TMPDIR/backup.hdr" -o "$TMPDIR/state.modb" "$URL/app/backup"
grep -qi 'x-mosh-audit-verified: true' "$TMPDIR/backup.hdr"
test -s "$TMPDIR/state.modb"

echo "LIVE E2E DAEMON SMOKE TEST PASSED!"
