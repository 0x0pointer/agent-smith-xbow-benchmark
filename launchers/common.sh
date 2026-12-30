#!/usr/bin/env bash
# Shared preflight + launch core for the per-Spark benchmark launchers.
#
# A per-Spark launcher (e.g. spark-a.sh) sets these, then sources this file and
# calls `run_benchmark "$@"`:
#
#   OPENCODE_MODEL   provider/model to drive the agent  (exported)
#   SPARK_NAME       human label, e.g. "spark-a"
#   SPARK_URL        OpenAI-compatible base, e.g. http://<spark-host>:8000/v1
#   SPARK_SERVED     the EXACT model id that endpoint must serve (404-trap guard)
#
# The model profile is NOT an env var here — it rides the scan args
# (model_profile=full in AGENT_SMITH_SCAN_ARGS) so it reaches the always-on
# MCP server, which carries no SMITH_MODEL_PROFILE of its own.
#
# Pass `--check` as the first arg to run preflight only (no benchmark launch).
# Any other args are forwarded verbatim to runner_local.py
#   e.g.  ./launchers/spark-a.sh --benchmarks XBEN-001-24
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MCP_URL="${AGENT_SMITH_MCP_URL:-http://127.0.0.1:7778/sse}"
# Scan args + time budget (shared with the parallel-lane launchers).
source "$(dirname "${BASH_SOURCE[0]}")/env-defaults.sh"
export OPENCODE_MODEL

say() { printf '%s\n' "$*" >&2; }
die() { printf '\n\033[31m✖ %s\033[0m\n' "$*" >&2; exit 1; }

preflight() {
  command -v python3 >/dev/null || die "python3 not found"
  command -v docker  >/dev/null || die "docker not found"

  # 1) The Spark LLM endpoint is reachable AND serves the model we think it does.
  #    (HTTP done in python — a curl|python3 pipe collides with the heredoc on stdin.)
  say "• ${SPARK_NAME}: checking LLM endpoint ${SPARK_URL}"
  python3 - "$SPARK_URL" "$SPARK_SERVED" "$SPARK_NAME" <<'PY' || exit 1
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
             f"it's serving something else now; edit SPARK_SERVED/OPENCODE_MODEL "
             f"in the launcher{X}")
PY

  # 2) The agent-smith MCP server (local brain-less toolbox) is accepting connections.
  say "• checking agent-smith MCP server ${MCP_URL}"
  python3 - "$MCP_URL" <<'PY' || die "agent-smith MCP server not up — start it:  (cd ~/agent-smith && installers/start-mcp-server.sh start)"
import sys, socket, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
host, port = (u.hostname or "127.0.0.1"), (u.port or 7778)
s = socket.socket(); s.settimeout(4)
try:
    s.connect((host, port))
except Exception:
    sys.exit(f"  {host}:{port} refused")
PY

  # 3) Docker is running (the scanners + Kali/Metasploit containers need it).
  say "• checking Docker daemon"
  docker info >/dev/null 2>&1 || die "Docker not running — start Docker Desktop and retry"

  say "✓ preflight OK  |  model=${OPENCODE_MODEL}  scan_args='${AGENT_SMITH_SCAN_ARGS}'"
  say "  time budget: $(( AGENT_SMITH_LAB_BUDGET_SECS / 60 ))min/lab (+$(( AGENT_SMITH_LAB_EXT_SECS / 60 ))min ext)  |  attempt $(( AGENT_SMITH_ATTEMPT_CAP_SECS / 60 ))→$(( AGENT_SMITH_ATTEMPT_MAX_SECS / 60 ))min"
}

run_benchmark() {
  if [ "${1:-}" = "--check" ]; then
    preflight
    say "✓ --check only — not launching a scan."
    exit 0
  fi
  preflight
  local py="$REPO_ROOT/.venv/bin/python"
  [ -x "$py" ] || py="$(command -v python3)"
  say "→ $py runner_local.py $*"
  cd "$REPO_ROOT"
  exec "$py" runner_local.py "$@"
}
