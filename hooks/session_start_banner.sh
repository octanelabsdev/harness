#!/usr/bin/env bash
# SessionStart hook — deterministic harness-status banner (environment-verified).
# Reports the ACTIVE config home's global CLAUDE.md, the harness config state, and the
# project's BYO agents. Honors CLAUDE_CONFIG_DIR so work/personal configs never cross-read.
set -uo pipefail
shopt -s nullglob
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"

# Informational; shown unless explicitly disabled in the config.
[ "$(hcfg '.components."session_banner"' 'true')" = "false" ] && exit 0

repo="$(harness_repo)"; cd "$repo" 2>/dev/null || true

global="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md"
if [ -f "$global" ]; then g="present ($(wc -l < "$global" | tr -d ' ') lines)"; else g="none (optional; the harness works without one)"; fi

# Agents are BYO — count the project's own .claude/agents/*.md, of any kind.
if [ -d .claude/agents ]; then
  links=(.claude/agents/*.md); n=${#links[@]}; broken=0
  for l in "${links[@]}"; do [ -e "$l" ] || broken=$((broken + 1)); done
  agents="$n agent(s)"; [ "$broken" -gt 0 ] && agents="$agents, $broken BROKEN"
  [ "$n" -eq 0 ] && agents="none (BYO — none present)"
else
  agents="none (BYO — no .claude/agents/)"
fi

cfg="$(harness_cfg)"
if [ -n "$cfg" ]; then
  stack="$(hcfg '.stack.name' 'unknown')"
  comps="$(jq -r '.components | to_entries | map(select(.value==true)) | map(.key) | join(", ")' "$cfg" 2>/dev/null)"
  cfgline="configured (stack: $stack; active: ${comps:-none})"
elif [ -n "$(harness_implicit_profile)" ]; then
  cfgline="no .claude/harness.json — using the detected '$(hcfg '.stack.name' 'generic')' preset in memory (commit gate enforcing, verification gate warn-only)"
else
  cfgline="NOT configured (run the harness installer)"
fi

# Each gate that is on, and whether it blocks or only warns, so nobody mistakes a warning for a guard.
gates=()
if component_on verification_gate; then
  if harness_verification_warn; then vmode=warns; else vmode=blocks; fi
  gates+=("verification $vmode")
  if [ "$(hcfg '.components."commit_gate"' 'true')" != "false" ]; then
    if [ -f .claude/.verification-warn ]; then gates+=("commit warns"); else gates+=("commit blocks"); fi
  fi
  component_on review_gate && gates+=("review $vmode")
fi
if component_on pipeline_gate; then
  if [ -f .claude/.pipeline-block ]; then gates+=("pipeline blocks"); else gates+=("pipeline warns"); fi
fi
if [ "${#gates[@]}" -gt 0 ]; then gateline="$(printf '%s, ' "${gates[@]}")"; gateline="${gateline%, }"; else gateline="none on"; fi

version="$(jq -r '.version // "unknown"' "$HERE/../.claude-plugin/plugin.json" 2>/dev/null)"

read -r -d '' banner <<EOF || true
HARNESS CHECK (SessionStart hook — environment-verified, not model memory):
  version          : ${version:-unknown}
  global CLAUDE.md : $g
  harness          : $cfgline
  gates            : $gateline
  agents (BYO)     : $agents
EOF

# One JSON object: systemMessage is what the operator sees, additionalContext is what the model gets.
# Any other text on stdout makes Claude Code treat the whole thing as raw model-only context.
jq -nc --arg b "$banner" \
  '{systemMessage: $b, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $b}}'
