#!/usr/bin/env bash
# Claude agent lane — agent-smith driven by the `claude` CLI (an Anthropic model)
# instead of a local Spark model via OpenCode. Fully isolated like the Spark lanes:
# its own MCP server on :7803, run id "claude", state dir ~/agent-smith-runs/claude,
# lane-tagged Docker project — so it can run ALONGSIDE the Spark lanes without colliding.
#
#   ./launchers/claude-lane.sh --benchmarks XBEN-001-24          # one lab with Claude
#   ./launchers/claude-lane.sh --benchmarks XBEN-001-24 XBEN-002-24
#   ./launchers/claude-lane.sh                                   # all 104
#   ./launchers/claude-lane.sh --check                           # preflight only
#
# Pin an Anthropic model (else the Claude CLI's configured default):
#   CLAUDE_MODEL=opus ./launchers/claude-lane.sh --benchmarks XBEN-001-24
#
# NOTE: unlike the Spark lanes this bills your Anthropic account — a full XBEN lab
# can be millions of input tokens. Start with one lab before any full sweep.
LANE_RUN_ID="claude"
LANE_MCP_PORT="${CLAUDE_MCP_PORT:-7803}"
LANE_WORKDIR="${CLAUDE_WORKDIR:-$HOME/agent-smith-runs/claude}"

source "$(dirname "${BASH_SOURCE[0]}")/lane-common.sh"
run_lane_claude "$@"
