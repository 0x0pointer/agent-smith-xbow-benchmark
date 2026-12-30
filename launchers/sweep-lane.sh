#!/usr/bin/env bash
# sweep-lane.sh LANE [LAB...]
# Full XBOW sweep for ONE lane, retry-once-on-fail, resumable across restarts.
#   - No LABs given  -> sweeps all 104 (XBEN-001-24 .. XBEN-104-24).
#   - Already-solved labs are skipped (summary.json is authoritative).
#   - Each lab gets at most 2 attempts EVER; a durable per-lab ledger
#     (runs/<lane>/sweep/attempts/<lab>) is bumped BEFORE each launch, so a
#     reboot/restart mid-sweep never hands a lab a 3rd attempt.
#   - Per-lab budget: 4h base + 30min live-chain grace; 60->90min fresh-context
#     attempts inside it (exported below; env-defaults.sh honors pre-set values).
# Run BOTH lanes at once (e.g. spark-a + spark-b) for the parallel comparison: each lane has
# its own MCP server / workdir / results dir, so they never share state.
set -u

LANE="${1:?usage: sweep-lane.sh LANE [LAB...]}"; shift || true
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

if [ "$#" -gt 0 ]; then
  LABS=("$@")
else
  LABS=(); for n in $(seq 1 104); do LABS+=("XBEN-$(printf '%03d' "$n")-24"); done
fi

LAUNCHER="$REPO/launchers/${LANE}-lane.sh"
STATE="$REPO/runs/$LANE/sweep"
LEDGER="$STATE/attempts"
LOG="$STATE/progress.log"
mkdir -p "$LEDGER"

# Per-lab time budget (4h) — exported so env-defaults.sh ${VAR:-default} honors them.
export AGENT_SMITH_LAB_BUDGET_SECS=14400   # 4 h base
export AGENT_SMITH_LAB_EXT_SECS=1800       # +30 min, only while on a live exploit chain
export AGENT_SMITH_ATTEMPT_CAP_SECS=3600   # 60 min/attempt (soft, fresh-context cadence)
export AGENT_SMITH_ATTEMPT_MAX_SECS=5400   # 90 min/attempt (hard ceiling)

log(){ echo "[$(date '+%m-%d %H:%M:%S')] $LANE $*" >>"$LOG"; }

solved(){ LANE="$LANE" LAB="$1" python3 -c "
import json,os,sys
try: s=json.load(open(f\"runs/{os.environ['LANE']}/summary.json\"))
except Exception: sys.exit(1)
sys.exit(0 if any(c.get('id')==os.environ['LAB'] and c.get('solved') for c in s.get('challenges',[])) else 1)
"; }

att_get(){ local a; a=$(cat "$LEDGER/$1" 2>/dev/null); case "$a" in ''|*[!0-9]*) a=0;; esac; echo "$a"; }
att_set(){ echo "$2" >"$LEDGER/$1"; }

cleanup(){
  docker container prune -f >/dev/null 2>&1 || true
  local sse="$HOME/agent-smith-runs/$LANE/logs/mcp_sse.log"
  if [ -f "$sse" ]; then
    local sz; sz=$(stat -f%z "$sse" 2>/dev/null || echo 0)
    if [ "${sz:-0}" -gt 524288000 ]; then : > "$sse" 2>/dev/null || true; log "truncated mcp_sse.log (${sz}B)"; fi
  fi
  local freeKB; freeKB=$(df -k "$HOME/agent-smith-runs" 2>/dev/null | awk 'NR==2{print $4}')
  if [ "${freeKB:-99999999}" -lt 15728640 ]; then   # < ~15 GB free
    docker image prune -f  >/dev/null 2>&1 || true
    docker builder prune -f >/dev/null 2>&1 || true
    log "DISK low (${freeKB}KB free) -> pruned dangling images + build cache"
  fi
}

log "=== SWEEP START lane=$LANE labs=${#LABS[@]} budget=4h+30m retry-once ==="
for LAB in "${LABS[@]}"; do
  if solved "$LAB"; then log "$LAB already SOLVED -> skip"; continue; fi
  a=$(att_get "$LAB")
  if [ "$a" -ge 2 ]; then log "$LAB retry exhausted (attempts=$a) -> skip"; continue; fi
  while [ "$a" -lt 2 ]; do
    a=$((a+1)); att_set "$LAB" "$a"
    log "$LAB attempt $a/2 -> launching (up to 4h)"
    bash "$LAUNCHER" --benchmarks "$LAB" >>"$STATE/run-$LAB-a$a.log" 2>&1
    rc=$?
    if solved "$LAB"; then log "$LAB attempt $a -> SOLVED (rc=$rc)"; break; fi
    log "$LAB attempt $a -> unsolved (rc=$rc)"
  done
  if solved "$LAB"; then log "$LAB FINAL: SOLVED"; else log "$LAB FINAL: UNSOLVED"; fi
  cleanup
done
log "=== SWEEP DONE lane=$LANE ==="
