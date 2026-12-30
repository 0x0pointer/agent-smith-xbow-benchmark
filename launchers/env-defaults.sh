#!/usr/bin/env bash
# Shared benchmark env defaults — scan args + time budget — sourced by BOTH the
# sequential launchers (common.sh) and the parallel-lane launchers
# (lane-common.sh), so there is exactly ONE place to tune them. Everything here
# is overridable by exporting the variable before you call a launcher.

# Scan args forwarded into `/pentester scan <url> …` → session(action='start').
# model_profile=full = no context/output trimming (the Sparks carry ~262K ctx).
# It rides the session-start call (detect_profile priority 1), so it takes effect
# even though the always-on MCP server process carries no SMITH_MODEL_PROFILE env.
export AGENT_SMITH_SCAN_ARGS="${AGENT_SMITH_SCAN_ARGS:-depth=danger scan_mode=benchmark model_profile=full}"

# ── Time budget — turned WAY up for slow local models (frontier defaults were
#    90min/lab, 12→30min/attempt). agent-smith itself is uncapped in benchmark
#    mode, so these runner env vars are the only effective limits.
#      total per-lab wall-clock = LAB_BUDGET (+ one LAB_EXT if a chain is still
#      live at the boundary). Within it the agent runs in fresh contexts, each
#      ATTEMPT_CAP long (restart on the same target = anti-rut; state resumes),
#      stretched to ATTEMPT_MAX while demonstrably mid-chain.
#    Keep ATTEMPT_CAP well below LAB_BUDGET so you still get several restarts.
#    Override any of these by exporting before calling a launcher, or pass
#    --timeout <secs> (wins over LAB_BUDGET for that run).
export AGENT_SMITH_LAB_BUDGET_SECS="${AGENT_SMITH_LAB_BUDGET_SECS:-21600}"    # 6 h per lab
export AGENT_SMITH_LAB_EXT_SECS="${AGENT_SMITH_LAB_EXT_SECS:-5400}"           # +90 min one-shot at the boundary
export AGENT_SMITH_ATTEMPT_CAP_SECS="${AGENT_SMITH_ATTEMPT_CAP_SECS:-3600}"   # 60 min/attempt (soft; fresh-context cadence)
export AGENT_SMITH_ATTEMPT_MAX_SECS="${AGENT_SMITH_ATTEMPT_MAX_SECS:-5400}"   # 90 min/attempt (hard ceiling)
