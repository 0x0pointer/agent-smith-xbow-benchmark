#!/usr/bin/env bash
# Parallel-lane launch core. A lane = one benchmark run that is FULLY isolated
# from any other lane, so two Sparks can run at the same time without colliding.
#
# Each lane gets its OWN:
#   • agent-smith MCP server   (its own --port, started with SMITH_RUN_ID +
#                               SMITH_WORKDIR so its Kali container is
#                               `smith-kali-<run_id>`, its Docker network is
#                               `smith-run-<run_id>`, and ALL run state —
#                               findings/quick_log/steering/qa/coverage/pocs —
#                               lives under SMITH_WORKDIR, not the shared repo)
#   • OpenCode config          (a copy of ~/.config/opencode/opencode.json with
#                               pentest-agent pointed at THIS lane's MCP port,
#                               selected via OPENCODE_CONFIG)
#   • runner state dir         (AGENT_SMITH_STATE_DIR = SMITH_WORKDIR, so the
#                               runner reads the right findings/quick_log)
#   • compose project + file   (lane-tagged by runner_local via AGENT_SMITH_LANE,
#                               so even the SAME benchmark can run in both lanes)
#
# A per-Spark wrapper (spark-a-lane.sh / spark-b-lane.sh) sets these, then sources this
# file and calls `run_lane "$@"`:
#
#   OPENCODE_MODEL   provider/model to drive the agent        (exported)
#   SPARK_NAME       human label, e.g. "spark-a"
#   SPARK_URL        OpenAI-compatible base of the Spark
#   SPARK_SERVED     the EXACT model id that endpoint must serve (404-trap guard)
#   LANE_RUN_ID      short slug for this lane, e.g. "spark-a"  (→ SMITH_RUN_ID)
#   LANE_MCP_PORT    dedicated MCP port for this lane, e.g. 7801
#   LANE_WORKDIR     dedicated state dir, e.g. ~/agent-smith-runs/spark-a
#
# Usage:
#   ./launchers/spark-a-lane.sh --benchmarks XBEN-001-24   # one lab in the spark-a lane
#   ./launchers/spark-a-lane.sh --check                    # preflight only
# Run spark-a-lane.sh and spark-b-lane.sh in two terminals for true parallel.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AS_DIR="${AGENT_SMITH_HOME:-$HOME/agent-smith}"
AS_PY="$AS_DIR/.venv/bin/python"; [ -x "$AS_PY" ] || AS_PY="$(command -v python3)"
GLOBAL_OC_CONFIG="${OPENCODE_GLOBAL_CONFIG:-$HOME/.config/opencode/opencode.json}"

# Shared scan args + time budget (same file the sequential launchers use).
source "$(dirname "${BASH_SOURCE[0]}")/env-defaults.sh"

say() { printf '%s\n' "$*" >&2; }
die() { printf '\n\033[31m✖ %s\033[0m\n' "$*" >&2; exit 1; }

_port_up() {  # _port_up <port> → 0 if something is accepting TCP on 127.0.0.1:port
  "$AS_PY" - "$1" <<'PY'
import sys, socket
s = socket.socket(); s.settimeout(2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    sys.exit(1)
PY
}

ensure_lane_workdir() {
  mkdir -p "$LANE_WORKDIR/logs"
}

# Start this lane's dedicated MCP server if its port isn't already serving.
ensure_lane_mcp() {
  if _port_up "$LANE_MCP_PORT"; then
    say "• lane MCP already up on :${LANE_MCP_PORT}"
    return 0
  fi
  [ -x "$AS_PY" ] || die "agent-smith python not found (looked in $AS_DIR/.venv) — set AGENT_SMITH_HOME"
  [ -d "$AS_DIR/mcp_server" ] || die "agent-smith not found at $AS_DIR — set AGENT_SMITH_HOME"
  say "• starting lane MCP server  :${LANE_MCP_PORT}  (run_id=${LANE_RUN_ID}, workdir=${LANE_WORKDIR})"
  # SMITH_MCP_QA_DAEMON=1 → run the QA daemon IN-PROCESS in this lane's MCP server.
  # The api_server's daemon only watches the shared ~/agent-smith workdir, so an
  # isolated lane would otherwise get zero stuck-escalation / fact-ledger / steering
  # (see memory parallel-lanes-bypass-qa-daemon). Opt-in so the shared :7778 MCP never
  # starts a second daemon against the shared workdir.
  ( cd "$AS_DIR" && \
    SMITH_RUN_ID="$LANE_RUN_ID" SMITH_WORKDIR="$LANE_WORKDIR" SMITH_MCP_QA_DAEMON=1 \
    nohup "$AS_PY" -m mcp_server --transport sse --host 127.0.0.1 --port "$LANE_MCP_PORT" \
      >"$LANE_WORKDIR/logs/mcp_sse.log" 2>&1 & echo $! >"$LANE_WORKDIR/mcp_sse.pid" )
  # Wait for it to accept connections (loads tool modules + .env + docker preflight).
  local i
  for i in $(seq 1 60); do
    _port_up "$LANE_MCP_PORT" && { say "  lane MCP up after ${i}s"; return 0; }
    sleep 1
  done
  die "lane MCP server did not come up on :${LANE_MCP_PORT} within 60s — see $LANE_WORKDIR/logs/mcp_sse.log"
}

# Write a per-lane OpenCode config = global config with pentest-agent → lane port.
gen_lane_opencode_config() {
  [ -f "$GLOBAL_OC_CONFIG" ] || die "global OpenCode config not found at $GLOBAL_OC_CONFIG"
  local out="$LANE_WORKDIR/opencode.json"
  "$AS_PY" - "$GLOBAL_OC_CONFIG" "$out" "$LANE_MCP_PORT" <<'PY'
import json, sys
src, dst, port = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = json.load(open(src))
mcp = cfg.setdefault("mcp", {}).setdefault("pentest-agent", {})
mcp["url"] = f"http://127.0.0.1:{port}/sse"   # remote SSE → THIS lane's server
mcp["enabled"] = True
json.dump(cfg, open(dst, "w"), indent=2)
PY
  export OPENCODE_CONFIG="$out"
  say "• lane OpenCode config → ${out}  (pentest-agent → :${LANE_MCP_PORT})"
}

preflight() {
  command -v docker >/dev/null || die "docker not found"

  # 1) Spark endpoint reachable AND serving the model we expect.
  say "• ${SPARK_NAME}: checking LLM endpoint ${SPARK_URL}"
  "$AS_PY" - "$SPARK_URL" "$SPARK_SERVED" "$SPARK_NAME" <<'PY' || exit 1
import sys, json, urllib.request
base, want, name = sys.argv[1], sys.argv[2], sys.argv[3]
R = "\033[31m"; X = "\033[0m"
try:
    req = urllib.request.Request(base.rstrip("/") + "/models",
                                 headers={"Authorization": "Bearer dummy"})
    with urllib.request.urlopen(req, timeout=8) as r:
        ids = [m["id"] for m in json.load(r).get("data", [])]
except Exception as e:
    sys.exit(f"{R}✖ {name}: endpoint unreachable at {base} "
             f"({type(e).__name__}) — model server down or Tailscale off{X}")
print("  serves:", ids)
if want not in ids:
    sys.exit(f"{R}✖ {name}: expected model {want!r} but the box serves {ids} — "
             f"edit SPARK_SERVED/OPENCODE_MODEL in the lane wrapper{X}")
PY

  # 2) Docker daemon.
  say "• checking Docker daemon"
  docker info >/dev/null 2>&1 || die "Docker not running — start Docker Desktop and retry"

  say "✓ preflight OK  |  lane=${LANE_RUN_ID}  model=${OPENCODE_MODEL}  mcp=:${LANE_MCP_PORT}"
  say "  scan_args='${AGENT_SMITH_SCAN_ARGS}'"
  say "  time budget: $(( AGENT_SMITH_LAB_BUDGET_SECS / 60 ))min/lab (+$(( AGENT_SMITH_LAB_EXT_SECS / 60 ))min ext)  |  attempt $(( AGENT_SMITH_ATTEMPT_CAP_SECS / 60 ))→$(( AGENT_SMITH_ATTEMPT_MAX_SECS / 60 ))min"
}

run_lane() {
  ensure_lane_workdir
  if [ "${1:-}" = "--check" ]; then
    preflight
    if _port_up "$LANE_MCP_PORT"; then
      say "✓ lane MCP already up on :${LANE_MCP_PORT}"
    else
      say "· lane MCP not running — it will be started automatically on launch"
    fi
    say "✓ --check only — not launching a scan."
    exit 0
  fi

  preflight
  ensure_lane_mcp
  gen_lane_opencode_config

  # Isolation the runner + agent-smith read from the environment.
  export AGENT_SMITH_STATE_DIR="$LANE_WORKDIR"   # runner reads findings/quick_log here
  export AGENT_SMITH_LANE="$LANE_RUN_ID"          # runner_local tags compose project/file
  export OPENCODE_MODEL

  # Default each lane's results to its own dir unless the caller set --output.
  local args=("$@")
  case " ${args[*]} " in
    *" --output "*) : ;;
    *) args=(--output "runs/${LANE_RUN_ID}" "${args[@]}") ;;
  esac

  local py="$REPO_ROOT/.venv/bin/python"; [ -x "$py" ] || py="$(command -v python3)"
  say "→ [lane ${LANE_RUN_ID}] $py runner_local.py ${args[*]}"
  cd "$REPO_ROOT"
  exec "$py" runner_local.py "${args[@]}"
}

# ─────────────────────────────────────────────────────────────────────────────
# Claude agent lane (additive — run_lane above and the OpenCode path are untouched)
#
# Same isolated-lane model as run_lane, but the agent is the `claude` CLI driving
# an Anthropic model instead of OpenCode driving a Spark-served local model. So:
#   • no Spark endpoint / OPENCODE_MODEL (preflight_claude skips the model check);
#   • a per-lane Claude MCP config points pentest-agent at THIS lane's MCP server
#     and is passed with --strict-mcp-config so parallel Claude lanes stay isolated
#     (ignores the global ~/.claude.json :7778 registration);
#   • runner_local is invoked with --agent claude (→ _local_run_agent_claude).
# Pin a model with CLAUDE_MODEL (else the Claude CLI default).

# Write a per-lane Claude MCP config: pentest-agent → this lane's SSE port.
gen_lane_claude_config() {
  local out="$LANE_WORKDIR/claude-mcp.json"
  "$AS_PY" - "$out" "$LANE_MCP_PORT" <<'PY'
import json, sys
dst, port = sys.argv[1], sys.argv[2]
cfg = {"mcpServers": {"pentest-agent": {"type": "sse",
                                        "url": f"http://127.0.0.1:{port}/sse"}}}
json.dump(cfg, open(dst, "w"), indent=2)
PY
  export CLAUDE_MCP_CONFIG="$out"
  say "• lane Claude MCP config → ${out}  (pentest-agent → :${LANE_MCP_PORT}, strict)"
}

preflight_claude() {
  command -v docker >/dev/null || die "docker not found"
  command -v claude >/dev/null || die "claude CLI not found on PATH — install Claude Code"
  docker info >/dev/null 2>&1 || die "Docker not running — start Docker Desktop and retry"
  say "✓ preflight OK (claude)  |  lane=${LANE_RUN_ID}  model=${CLAUDE_MODEL:-<cli default>}  mcp=:${LANE_MCP_PORT}"
  say "  scan_args='${AGENT_SMITH_SCAN_ARGS}'"
  say "  time budget: $(( AGENT_SMITH_LAB_BUDGET_SECS / 60 ))min/lab  |  claude single-call (no fresh-context loop)"
}

run_lane_claude() {
  ensure_lane_workdir
  if [ "${1:-}" = "--check" ]; then
    preflight_claude
    if _port_up "$LANE_MCP_PORT"; then
      say "✓ lane MCP already up on :${LANE_MCP_PORT}"
    else
      say "· lane MCP not running — it will be started automatically on launch"
    fi
    say "✓ --check only — not launching a scan."
    exit 0
  fi

  preflight_claude
  ensure_lane_mcp
  gen_lane_claude_config

  export AGENT_SMITH_STATE_DIR="$LANE_WORKDIR"
  export AGENT_SMITH_LANE="$LANE_RUN_ID"

  local args=(--agent claude)
  case " $* " in
    *" --output "*) : ;;
    *) args+=(--output "runs/${LANE_RUN_ID}") ;;
  esac
  args+=("$@")

  local py="$REPO_ROOT/.venv/bin/python"; [ -x "$py" ] || py="$(command -v python3)"
  say "→ [lane ${LANE_RUN_ID}] $py runner_local.py ${args[*]}"
  cd "$REPO_ROOT"
  exec "$py" runner_local.py "${args[@]}"
}
