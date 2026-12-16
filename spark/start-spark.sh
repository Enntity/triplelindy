#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Install, verify, launch, and smoke-test Glitter (`sparkscore` + `qwen4`/q435b)
# plus the co-located binary WebSocket Hub (`triplelindy-hub` on :8792) on a single
# NVIDIA DGX Spark (GB10 / SM121, 128 GB unified memory).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

GLITTER_BIN="${GLITTER_BIN:-glitter}"
PACKS_DIR="${TRIPLELINDY_PACKS_DIR:-$HOME/.triplelindy/packs}"
HOST="${TRIPLELINDY_BIND:-0.0.0.0}"
PORT="${TRIPLELINDY_PORT:-8791}"
HUB_PORT="${TRIPLELINDY_HUB_PORT:-8792}"
MAX_CLIENTS="${TRIPLELINDY_MAX_CLIENTS:-3}"
HEADROOM_GIB="${TRIPLELINDY_HEADROOM_GIB:-4}"
DISPLAY_CARVEOUT="${TRIPLELINDY_DISPLAY_CARVEOUT:-0}"
BUNDLE_PATH="$PACKS_DIR/triplelindy-bundle.json"

usage() {
  cat <<'EOF'
Usage: ./spark/start-spark.sh [install|serve|hub|all|smoke]

Commands:
  install   Fetch and SHA-256 verify `sparkscore` and `qwen4` (q435b) packs via `glitter install`
  serve     Boot `glitter serve-presence` with those two Sparkles (default: 0.0.0.0:8791)
  hub       Boot `hub/triplelindy_hub.py` binary WebSocket Hub on :8792 -> 127.0.0.1:8791
  all       Boot Glitter (:8791) AND co-located `triplelindy-hub` (:8792) together
  smoke     Verify Glitter (/health, /v1/systemone, /v1/chat/completions) and Hub (:8792/health)

Environment:
  GLITTER_BIN                 Path to `glitter` binary (default: glitter in PATH)
  TRIPLELINDY_PACKS_DIR       Where Sparkle packs live (default: ~/.triplelindy/packs)
  TRIPLELINDY_BIND            Bind interface (default: 0.0.0.0)
  TRIPLELINDY_PORT            Glitter HTTP/SSE port (default: 8791)
  TRIPLELINDY_HUB_PORT        Binary WebSocket Hub port (default: 8792)
  TRIPLELINDY_MAX_CLIENTS     Max concurrent KV-bank-pinned Mac clients (1..3, default: 3)
  TRIPLELINDY_HEADROOM_GIB    Reserved UMA headroom in GiB (default: 4)
  TRIPLELINDY_DISPLAY_CARVEOUT Set to 1 to pass `--display-carveout` on GB10 (2 GiB L2 carveout)
EOF
}

find_pack_dir() {
  local want_arch="$1"
  python3 - "$PACKS_DIR" "$want_arch" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
want = set(sys.argv[2].split(","))
for manifest in sorted(root.glob("*/sparkle.json")):
    try:
        data = json.loads(manifest.read_text())
    except Exception:
        continue
    arch = str(data.get("arch", "")).lower()
    if arch in want:
        print(manifest.parent.name)
        sys.exit(0)
sys.exit(1)
PY
}

write_bundle() {
  local sc_dir q4_dir
  sc_dir="$(find_pack_dir "sparkscore,sparkscore_d3,d3_ultra,d3-ultra")" || {
    echo "Error: sparkscore pack not found in $PACKS_DIR. Run: $0 install" >&2
    exit 1
  }
  q4_dir="$(find_pack_dir "sparkqwen,qwen4,qwen4_moe,qwen4-35b-a3b")" || {
    echo "Error: qwen4 (q435b) pack not found in $PACKS_DIR. Run: $0 install" >&2
    exit 1
  }
  cat > "$BUNDLE_PATH" <<EOF
{
  "schema": "glitter.bundle.v1",
  "name": "triplelindy",
  "profile": "triplelindy",
  "sparkles": [
    "$sc_dir",
    "$q4_dir"
  ]
}
EOF
  echo "Wrote bundle: $BUNDLE_PATH (sparkles: $sc_dir, $q4_dir)"
}

cmd_install() {
  mkdir -p "$PACKS_DIR"
  echo "Installing Glitter Sparkles (sparkscore + qwen4/q435b) into $PACKS_DIR..."
  "$GLITTER_BIN" install sparkscore qwen4 --dir "$PACKS_DIR"
  write_bundle
  echo "Verifying memory admission plan..."
  local sc_dir q4_dir
  sc_dir="$(find_pack_dir "sparkscore,sparkscore_d3,d3_ultra,d3-ultra")"
  q4_dir="$(find_pack_dir "sparkqwen,qwen4,qwen4_moe,qwen4-35b-a3b")"
  "$GLITTER_BIN" plan "$PACKS_DIR/$sc_dir" "$PACKS_DIR/$q4_dir"
}

cmd_serve() {
  if [ ! -f "$BUNDLE_PATH" ]; then
    write_bundle
  fi
  local extra_flags=()
  if [ "$DISPLAY_CARVEOUT" = "1" ]; then
    extra_flags+=(--display-carveout)
  fi
  echo "Starting Glitter for TripleLindy on http://$HOST:$PORT ..."
  exec "$GLITTER_BIN" serve-presence \
    --bundle "$BUNDLE_PATH" \
    --host "$HOST" \
    --port "$PORT" \
    --headroom-gib "$HEADROOM_GIB" \
    "${extra_flags[@]}"
}

cmd_hub() {
  echo "Starting triplelindy-hub binary WebSocket on ws://$HOST:$HUB_PORT/ws/dive -> 127.0.0.1:$PORT (max_clients=$MAX_CLIENTS) ..."
  exec python3 "$REPO_ROOT/hub/triplelindy_hub.py" \
    --host "$HOST" \
    --port "$HUB_PORT" \
    --glitter-host "127.0.0.1" \
    --glitter-port "$PORT" \
    --max-clients "$MAX_CLIENTS"
}

cmd_all() {
  if [ ! -f "$BUNDLE_PATH" ]; then
    write_bundle
  fi
  local extra_flags=()
  if [ "$DISPLAY_CARVEOUT" = "1" ]; then
    extra_flags+=(--display-carveout)
  fi
  echo "Starting Glitter (:$PORT) + triplelindy-hub (:$HUB_PORT, max_clients=$MAX_CLIENTS)..."
  "$GLITTER_BIN" serve-presence \
    --bundle "$BUNDLE_PATH" \
    --host "$HOST" \
    --port "$PORT" \
    --headroom-gib "$HEADROOM_GIB" \
    "${extra_flags[@]}" &
  local glitter_pid=$!

  python3 "$REPO_ROOT/hub/triplelindy_hub.py" \
    --host "$HOST" \
    --port "$HUB_PORT" \
    --glitter-host "127.0.0.1" \
    --glitter-port "$PORT" \
    --max-clients "$MAX_CLIENTS" &
  local hub_pid=$!

  trap 'kill "$hub_pid" "$glitter_pid" 2>/dev/null || true' INT TERM EXIT
  wait -n "$glitter_pid" "$hub_pid"
}

cmd_smoke() {
  local base="http://127.0.0.1:${PORT}"
  echo "1) GET $base/health"
  curl -sf "$base/health" | python3 -m json.tool | head -n 40

  echo "2) POST $base/v1/systemone (sparkscore)"
  curl -sf "$base/v1/systemone" -H "Content-Type: application/json" -d '{
    "model": "sparkscore-d3",
    "state": "Frontmost app: Safari. Proposed action: Click search bar.",
    "questions": {
      "needs_confirm": {"type": "noul", "instructions": "Should the agent pause and ask before clicking?"}
    }
  }' | python3 -m json.tool

  echo "3) POST $base/v1/chat/completions (q435b Bank 0, reasoning_effort=off)"
  curl -sf "$base/v1/chat/completions" -H "Content-Type: application/json" -d '{
    "model": "qwen4-35b-a3b",
    "reasoning_effort": "off",
    "skip_thinking": true,
    "kv_bank": 0,
    "max_tokens": 24,
    "messages": [{"role": "user", "content": "Reply with two words: TripleLindy ready."}]
  }' | python3 -m json.tool

  if curl -sf "http://127.0.0.1:${HUB_PORT}/health" >/dev/null 2>&1; then
    echo "4) GET http://127.0.0.1:${HUB_PORT}/health (triplelindy-hub)"
    curl -sf "http://127.0.0.1:${HUB_PORT}/health" | python3 -m json.tool | head -n 30
  fi
}

case "${1:-serve}" in
  install) cmd_install ;;
  serve)   cmd_serve ;;
  hub)     cmd_hub ;;
  all)     cmd_all ;;
  smoke)   cmd_smoke ;;
  -h|--help) usage ;;
  *) usage; exit 1 ;;
esac
