#!/usr/bin/env bash
# SessionStart hook — auto-bootstrap .claude/harness.json when a project has none.
#
# The harness is a plugin, and a plugin has no install-time hook (verified against Claude Code docs):
# SessionStart is the earliest point plugin code runs inside a project. Without .claude/harness.json
# every gate is inert and the banner says NOT configured — the exact "installed but does nothing"
# trap. This closes it: on first session we detect the stack and write a sensible config so the
# harness works the moment the plugin is installed. It NEVER clobbers an existing config, only runs
# inside a git repo, writes harness.json alone (never committed settings), and can be opted out with
# HARNESS_NO_AUTOBOOTSTRAP=1.
#
# In every git repo it also keeps the gates' session-local markers out of `git status`, through the
# repo's local .git/info/exclude: an untracked marker makes tools that need a clean tree (gh-signoff)
# fail. Nothing committed changes, and a marker a team has committed stays tracked.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"
. "$HERE/../lib/harness_detect.sh"

repo="$(harness_repo)"
git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1 || exit 0   # non-repo -> leave inert

exclude="$(git -C "$repo" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null)"
if [ -n "$exclude" ] && mkdir -p "$(dirname "$exclude")" 2>/dev/null; then
  for m in /.claude/current-story.yaml /.claude/.small-fix /.claude/.pipeline-block /.claude/.verification-warn /.claude/.review/; do
    grep -qxF "$m" "$exclude" 2>/dev/null && continue
    grep -qxF '# harness session markers' "$exclude" 2>/dev/null || printf '\n# harness session markers\n' >> "$exclude" 2>/dev/null
    printf '%s\n' "$m" >> "$exclude" 2>/dev/null
  done
fi

[ "${HARNESS_NO_AUTOBOOTSTRAP:-}" = "1" ] && exit 0
[ -f "$repo/.claude/harness.json" ] && exit 0                        # already configured -> never clobber

stack="$(harness_detect_stack "$repo")"
preset="$HERE/../stacks/$stack.json"
[ -f "$preset" ] || { stack="generic"; preset="$HERE/../stacks/generic.json"; }
[ -f "$preset" ] || exit 0                                           # presets missing -> do nothing

# All components on, warn-first: the pipeline gate warns until .claude/.pipeline-block, and a
# .claude/.verification-warn marker (written below) keeps the verification gate in warn mode until the
# adopter opts into blocking by removing it.
comps='{"session_banner":true,"skill_nudge":true,"context_warning":true,"verification_gate":true,"pipeline_gate":true}'

mkdir -p "$repo/.claude"
if ! jq -n --argjson c "$comps" --slurpfile s "$preset" \
      '{components:$c, stack:$s[0]}' > "$repo/.claude/harness.json" 2>/dev/null; then
  rm -f "$repo/.claude/harness.json"   # don't leave a truncated/partial config behind
  exit 0
fi

# Warn-first for auto-configured repos: the verification gate blocks on a failing test_command by
# default, but a repo that never explicitly opted in shouldn't start blocking. Drop the warn marker.
: > "$repo/.claude/.verification-warn" 2>/dev/null || true

msg="HARNESS AUTO-BOOTSTRAP: no .claude/harness.json found — detected stack '$stack' and wrote one (all components on; gates in WARN mode). Customize it with /harness:init, add your agents with /harness:agents, or set HARNESS_NO_AUTOBOOTSTRAP=1 to opt out."
# The operator needs to know a config was written for them, so it goes in systemMessage too.
jq -nc --arg m "$msg" \
  '{systemMessage: $m, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $m}}'
exit 0
