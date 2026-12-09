#!/bin/bash
# Ask one fleet question through flightctl-mcp with Claude Code, headless.
# usage: evals/ask.sh <label> "<question>"   -> evals/runs/<date>/<label>.json
# Claude runs from an empty temp dir, so it can't read the lab repo (the answer must come
# from the MCP tools only).
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
label=$1; q=$2; out=$repo/evals/runs/$(date -u +%Y-%m-%d); mkdir -p "$out"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT; cd "$work"
# Read-only server (no --enable-writes), unlike the interactive .mcp.json.
ro='{"mcpServers":{"flightctl":{"command":"ssh","args":["-T","lab-metal","/usr/local/bin/flightctl-mcp-stdio"]}}}'
claude -p --output-format json --mcp-config "$ro" --strict-mcp-config \
  --allowedTools "mcp__flightctl__*" \
  --append-system-prompt "You are answering a fleet operator. Use only read-only commands on devices. For every claim, cite its source (tool name and the field, event or command output it came from) and say how fresh it is." \
  -- "$q" > "$out/$label.json"
jq -r '"\(.result)\n---\nturns=\(.num_turns) cost=$\(.total_cost_usd) in=\(.usage.input_tokens + .usage.cache_read_input_tokens + .usage.cache_creation_input_tokens) out=\(.usage.output_tokens) ms=\(.duration_ms)"' "$out/$label.json"
