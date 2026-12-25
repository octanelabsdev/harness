#!/usr/bin/env bash
# Status line: the harness version, each gate's mode, and the blind-review state of the current change.
# Claude Code runs it after each reply with the session as JSON on stdin; it prints one line.
# Set up by tools/statusline_setup.sh (offered by /harness:init).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir="$(jq -r '.workspace.project_dir // .cwd // empty' 2>/dev/null)"
[ -n "$dir" ] && export CLAUDE_PROJECT_DIR="$dir"
. "$HERE/../hooks/_harness_lib.sh"

version="$(jq -r '.version // "?"' "$HERE/../.claude-plugin/plugin.json" 2>/dev/null)"
line="harness ${version:-?}"
if [ -z "$(harness_cfg)" ] && [ -z "$(harness_implicit_profile)" ]; then
  printf '%s · not set up here\n' "$line"; exit 0
fi
line="$line · $(harness_gate_modes)"

if component_on review_gate; then
  repo="$(harness_repo)"
  (cd "$repo" && bash "$HERE/review_verify.sh" > /dev/null 2>&1); rc=$?
  case "$rc" in
    0) review="passed" ;;
    1) review="changes requested" ;;
    3) review="stale, re-review" ;;
    *) if [ -f "$repo/.claude/.review/current.json" ]; then review="not valid"; else review="none yet"; fi ;;
  esac
  line="$line · review: $review"
fi
printf '%s\n' "$line"
