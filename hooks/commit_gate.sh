#!/usr/bin/env bash
# PreToolUse gate — git commit, git push and gh pr create need a green test_command run on the exact tree
# being shipped.
#
# An agent saying the tests passed isn't evidence, and neither is a Bash exit code once the run is
# piped or followed by `; echo EXIT=$?`. So a pass counts only for the working-tree hash it ran on, and
# run_tests.sh records it. The gate never runs the suite itself: a hook shows nothing while it works, so
# it refuses, and the agent runs the suite where the engineer can watch it or stop it.
#
# Every test run (test_command or a stack.test_runners command) goes through run_tests.sh, which records
# its exit code; a run whose exit code a later `;`, `|` or `||` step replaces is denied.
#
# With components.review_gate on, the blind review must also cover the tree (tools/review_verify.sh), and a
# commit with a current story needs a passing spec review (tools/spec_verify.rb).
# On whenever verification_gate is; components.commit_gate false turns it off. The secrets check runs
# even with verification_gate off; only commit_gate false stops it. .claude/.verification-warn
# downgrades it to a warning.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"
. "$HERE/../lib/harness_detect.sh"

input=$(cat)
field() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }
[ "$(field .tool_name)" = Bash ] || exit 0
[ "$(field .hook_event_name)" = PreToolUse ] || exit 0
cmd=$(field .tool_input.command)
cwd=$(field .cwd); cwd=${cwd:-${CLAUDE_PROJECT_DIR:-$PWD}}

# A command that ships from several repos is checked once for each: this script runs again with one target.
kind=""; state=ok
if [ $# -eq 3 ]; then kind="$1"; state="$2"; repo="$3"
elif [ -n "$(harness_ship_kind "$cmd")" ]; then
  targets=$(harness_ship_targets "$cmd" "$cwd")
  [ -n "$targets" ] || exit 0
  if [[ "$targets" == *$'\n'* ]]; then
    notes=""
    while IFS=$'\t' read -r kind state repo; do
      out=$(bash "$HERE/commit_gate.sh" "$kind" "$state" "$repo" <<< "$input")
      [ -n "$out" ] || continue
      if jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<< "$out" >/dev/null 2>&1; then
        [ "$state" != ok ] || out=$(jq --arg r "$repo" '.hookSpecificOutput.permissionDecisionReason += "\nThis is about the repo at \($r)."' <<< "$out")
        printf '%s\n' "$out"; exit 0
      fi
      notes+="${notes:+$'\n\n'}$repo: $(jq -r '.hookSpecificOutput.additionalContext // empty' <<< "$out")"
    done <<< "$targets"
    [ -z "$notes" ] || jq -n --arg c "$notes" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'
    exit 0
  fi
  IFS=$'\t' read -r kind state repo <<< "$targets"
else
  repo=$(git -C "$(harness_command_dir "$cmd" "$cwd")" rev-parse --show-toplevel 2>/dev/null) || exit 0
fi
then_pushes=""; [ "$kind" = both ] && { kind=commit; then_pushes=1; }
export CLAUDE_PROJECT_DIR="$repo"   # read that repo's harness.json, not the session's
harness_load_cfg

commit_gate="$(hcfg '.components."commit_gate"' '')"
[ "$commit_gate" = false ] && exit 0
raw_cmd="$(hcfg '.stack.test_command' '')"
test_cmd="$(harness_resolve_test_command "$repo" "$raw_cmd" "$(hcfg '.stack.name' '')")"

has_pass() { harness_has_pass "$repo" "$1" "$test_cmd"; }

deny() { jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'; exit 0; }
# In warn mode each failed check is kept and the next checks still run, so one old scanner finding
# can't hide a missing review or test run. Every advise carries the warnings kept so far.
warnings=""
keep_warning() { warnings+="${warnings:+$'\n\n'}$1 [warn only — remove .claude/.verification-warn to enforce]"; }
advise() {
  local c="$1"; [ -n "$warnings" ] && c="$warnings${c:+$'\n\n'$c}"
  jq -n --arg c "$c" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'; exit 0
}
finish() { [ -n "$warnings" ] && advise ""; exit 0; }
refuse() { if [ -f "$repo/.claude/.verification-warn" ]; then keep_warning "$1"; else deny "$1"; fi; }
refuse_unreadable() { refuse "COMMIT GATE: can't tell which repo this command ships from, so nothing can be checked. The folder is in a variable or a substitution, or the command is too deeply nested to read. Retry it as a short command with the folder written out: \`cd /full/path && git commit ...\`."; }

# No repo here, so no settings say whether the gate is on: ask for the folder, and that repo's own settings decide.
[ "$state" != norepo ] || { refuse_unreadable; finish; }

# A commit that adds a secret is refused, test_command or not, with the other gates off too: once
# pushed, a secret has to be rotated, not just deleted. gitleaks scans when it is installed; otherwise a
# short list of key shapes. Both skip a line marked `gitleaks:allow`.
scan_secrets() {
  if command -v gitleaks >/dev/null 2>&1; then
    (cd "$repo" && gitleaks stdin --no-banner --redact -l error -f json -r - --exit-code 0 2>/dev/null) |
      jq -r '.[]? | .RuleID' | sort -u
  else
    grep -IoE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{60,}|[sr]k_live_[0-9A-Za-z]{20,}|xox[abprs]-[0-9A-Za-z-]{10,}' |
      sed -E 's/^-----BEGIN.*/private-key/; s/^AKIA.*/aws-access-key/; s/^(gh[pousr]_|github_pat_).*/github-token/; s/^[sr]k_live_.*/stripe-live-key/; s/^xox.*/slack-token/' | sort -u
  fi
}
# It reads to the end after a match: stopping early kills the git command still writing to the pipe, and under
# pipefail that turns "yes" into "no" on a long list.
impl_in() {
  DIRS="$(stack_dirs impl_dirs)" LC_ALL=C awk '
    BEGIN { n = split(ENVIRON["DIRS"], dirs, "\n") }
    { for (i = 1; i <= n; i++) if (dirs[i] != "" && ($0 == dirs[i] || index($0, dirs[i] "/") == 1)) found = 1 }
    END { exit !found }'
}
# Names are read with -z: git quotes and escapes one with an accent, a space or a quote in it otherwise, and the
# quoted name matches no file and no impl_dirs folder.
dirty_impl() { git -C "$repo" status --porcelain -z -uall --no-renames 2>/dev/null | tr '\0' '\n' | LC_ALL=C cut -b4- | impl_in; }
base=$(git -C "$repo" rev-parse -q --verify HEAD) || base=4b825dc642cb6eb9a060e54bf8d69288fbee4904
changed_files() {
  { git -C "$repo" diff --name-only --no-renames -z "$base"; git -C "$repo" ls-files -o --exclude-standard -z; } 2>/dev/null |
    tr '\0' '\n' | LC_ALL=C sort -u
}
secret_hits() {
  local f rule
  # Literal, or a new `[id].md` matches a tracked `i.md`, counts as tracked, and is never read.
  changed_files | while IFS= read -r f; do
    [ -f "$repo/$f" ] || continue
    if git --literal-pathspecs -C "$repo" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
      git --literal-pathspecs -C "$repo" diff --text --no-ext-diff --no-textconv --no-color -U0 "$base" -- "$f" | LC_ALL=C sed -n '/^@@/,$s/^+//p'
    else cat "$repo/$f"; fi | grep -v 'gitleaks:allow' | scan_secrets |
      while IFS= read -r rule; do printf '  %s: %s\n' "$f" "$rule"; done
  done
}
# Only what it prints counts: its exit code is that of the last file, which may have nothing to report.
hits=""; [ "$kind" = commit ] && hits="$(secret_hits)"
if [ -n "$hits" ]; then
  msg="COMMIT GATE — the change adds what looks like a secret:
$hits
Move it to an environment variable or the app's credential store and keep it out of the commit. If it was ever committed or pushed, rotate it. For a false positive such as a test fixture, add a \`gitleaks:allow\` comment on its line."
  refuse "$msg"
fi
[ "${commit_gate:-$(hcfg '.components."verification_gate"' 'false')}" = true ] || finish

[ "$state" = ok ] || refuse_unreadable

# The stack's own security scanners, on the commit that touches what they check: the code scanner when
# implementation changes, the dependency audit when the dependency list does. A new advisory against an
# untouched lockfile is a separate update, not this commit's job. A scanner that isn't installed is
# skipped, and a Rails bin/ci test_command already runs them.
security_scans() {
  local files; files=$(changed_files)
  has() { grep -qxE "$1" <<< "$files"; }
  case "$(hcfg '.stack.name' '')" in
    rails)
      [ "$test_cmd" = bin/ci ] && return 0
      if impl_in <<< "$files" && [ -x "$repo/bin/brakeman" ]; then echo "bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error"; fi
      if has 'Gemfile(\.lock)?' && [ -x "$repo/bin/bundler-audit" ]; then echo "bin/bundler-audit"; fi
      if has 'config/importmap\.rb' && [ -x "$repo/bin/importmap" ]; then echo "bin/importmap audit"; fi ;;
    node)
      if has 'package(-lock)?\.json' && command -v npm >/dev/null; then echo "npm audit --audit-level=high"; fi ;;
    python)
      if impl_in <<< "$files" && command -v bandit >/dev/null; then
        echo "bandit -r -lll $(stack_dirs impl_dirs | while IFS= read -r d; do [ -d "$repo/$d" ] && printf '%q ' "$d"; done)"
      fi
      if has 'requirements\.txt' && command -v pip-audit >/dev/null; then echo "pip-audit -r requirements.txt"
      elif has 'pyproject\.toml|pylock\..*\.toml' && command -v pip-audit >/dev/null; then echo "pip-audit ."; fi ;;
    go)
      if has 'go\.(mod|sum)' && command -v govulncheck >/dev/null; then echo "govulncheck ./..."; fi ;;
  esac
}
if [ "$kind" = commit ]; then
  while IFS= read -r scan; do
    [ -n "$scan" ] || continue
    src=0; scan_out="$(cd "$repo" && bash -c "$(harness_wrap_ruby "$repo" "$scan")" 2>&1)" || src=$?
    [ "$src" = 0 ] && continue
    msg="COMMIT GATE — the security scan \`$scan\` failed (exit $src):
$(printf '%s\n' "$scan_out" | tail -n 40)
Fix what this change added. A finding that was there before this change (check it against HEAD): tell the engineer and ask before fixing it. A false positive goes in the scanner's own ignore file, with the reason, for the engineer to review."
    refuse "$msg"
  done < <(security_scans)
fi
# Without a test_command there is no run to route or require, but a commit or push still needs its reviews.
[ -n "$test_cmd" ] || [ -n "$kind" ] || finish

# The agent's run goes through run_tests.sh, so it takes the same lock as the Stop gate's runs and can't
# overlap another suite on a shared test database. updatedInput replaces the whole tool input, and
# permission rules are checked against the rewritten command.
serialize_run() {
  local runner q t w
  [[ "$cmd" == *run_tests.sh* ]] && return 0
  runner="$(cd "$HERE/.." && pwd)/tools/run_tests.sh"
  q=$(printf '%s' "$cmd" | sed "s/'/'\\\\''/g")
  t=$(hcfg '.stack.test_timeout_sec' '600'); [[ "$t" =~ ^[0-9]+$ ]] || t=600
  w=$(hcfg '.stack.test_lock_wait_sec' '600'); [[ "$w" =~ ^[0-9]+$ ]] || w=600
  jq -n --argjson input "$(field '.tool_input')" \
    --arg c "(cd '$repo' && bash '$runner' --timeout $t --wait $w -- '$q')" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",updatedInput:($input + {command:$c}),
      additionalContext:"COMMIT GATE: this test run goes through tools/run_tests.sh, so it waits for any other suite instead of overlapping it."}}'
}

# Every test run, narrow ones included, goes through run_tests.sh, which records its exit code for the
# guardrails gate. A step after the runner that replaces the exit code would make a red run look green.
if [ -z "$kind" ] && runner="$(harness_test_runner_of "$repo" "$cmd")"; then
  if harness_test_masked "$cmd" "$runner"; then
    msg="TEST RUN: a step after \`$runner\` (\`;\`, \`|\` or \`||\`) replaces its exit code, so a red run looks green. Run it on its own: \`$runner ... > <log> 2>&1\`, with run_in_background for a long suite, then read <log>. The real exit code then reaches you and the harness."
    if [ -f "$repo/.claude/.verification-warn" ]; then
      jq -n --arg c "$msg [warn only — remove .claude/.verification-warn to enforce]" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$c}}'
    else
      jq -n --arg r "$msg" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    fi
    exit 0
  fi
  serialize_run
  exit 0
fi

[ -n "$kind" ] || exit 0

# With no uncommitted implementation change the commit needs no test run, but a push after it also ships the
# commits before it.
[ -n "$then_pushes" ] && ! dirty_impl && kind=push
key=""; untested_head=""
if [ "$kind" = commit ]; then
  dirty_impl || finish
else
  base=""
  for ref in '@{u}' origin/HEAD origin/main origin/master; do
    base=$(git -C "$repo" merge-base HEAD "$ref" 2>/dev/null) && break
  done
  if [ -n "$base" ] && ! git -C "$repo" diff --name-only --no-renames -z "$base" HEAD 2>/dev/null | tr '\0' '\n' | impl_in && ! dirty_impl; then
    finish
  fi
  # A push ships HEAD, so a pass for HEAD's own tree counts whatever is uncommitted (a hook that rewrites
  # a lockfile, say). With uncommitted implementation changes it's the only pass that counts.
  head_tree=$(harness_head_tree "$repo")
  if dirty_impl; then key="$head_tree"; untested_head=1
  elif has_pass "$head_tree"; then key="$head_tree"; fi
fi
[ -n "$key" ] || key=$(harness_worktree_tree "$repo") || finish

warn=""; [ -f "$repo/.claude/.verification-warn" ] && warn=1

# Checked before the test run: a tested tree with a stale review still can't ship. A push ships HEAD, so a
# review that covers HEAD counts whatever is uncommitted.
if [ "$(hcfg '.components."review_gate"' 'false')" = true ] &&
   ! rv_out="$(cd "$repo" && bash "$HERE/../tools/review_verify.sh" 2>&1)" &&
   ! { [ "$kind" = push ] && (cd "$repo" && bash "$HERE/../tools/review_verify.sh" --head) >/dev/null 2>&1; }; then
  msg="COMMIT GATE — the blind review doesn't cover this tree (components.review_gate):
$rv_out
Run the blind-review skill on the current diff, then retry."
  if [ -n "$warn" ]; then keep_warning "$msg"; else deny "$msg"; fi
fi

# Commits only. The Stop gate skips a clean tree, so nothing looks at the spec review again once the code is
# committed; by the push, the current story may be the next one.
if [ "$kind" = commit ] && [ -f "$repo/.claude/current-story.yaml" ] &&
   [ "$(hcfg '.components."review_gate"' 'false')" = true ]; then
  if ! command -v ruby >/dev/null 2>&1; then
    warnings+="${warnings:+$'\n\n'}COMMIT GATE (advisory): spec review not checked — ruby is not on PATH."
  else
    src=0; sv_out="$(cd "$repo" && ruby "$HERE/../tools/spec_verify.rb" .claude/current-story.yaml 2>&1)" || src=$?
    case "$src" in
      0) ;;
      2|3|4) refuse "COMMIT GATE — the spec review doesn't pass for this commit (.claude/current-story.yaml):
$sv_out
Missing or stale: run the blind-review skill's spec pass on the current diff, then retry. A criterion is unmet or a finding is critical: show the engineer and ask what to fix. If this commit is only one chunk of the story, ask the engineer about splitting the card, so that each chunk has a card with its own criteria. Never change the card to get past this gate without their answer." ;;
      *) refuse "COMMIT GATE — the spec check crashed, so the review wasn't checked:
$sv_out
Tell the engineer, and check three things: .claude/current-story.yaml is a complete card, the reviewer's report (.claude/.review/spec.json) has the right shape (if not, run the spec pass again), and \`ruby\` runs here." ;;
    esac
  fi
fi
[ -n "$test_cmd" ] || finish

has_pass "$key" && finish
[ -n "$warn" ] && advise "COMMIT GATE (warn): no green \`$test_cmd\` run is recorded for this tree. [warn only — remove .claude/.verification-warn to enforce]"
[ -z "$untested_head" ] || deny "COMMIT GATE: HEAD has no green \`$test_cmd\` run recorded, and the working tree has uncommitted implementation changes, so a run now wouldn't test what you are pushing. Commit or stash them, run \`$test_cmd\` on the clean tree, then retry."

deny "COMMIT GATE: no green \`$test_cmd\` run is recorded for this tree. Run it as a command of its own, where the engineer can watch it or stop it: \`$test_cmd > <log> 2>&1\` with run_in_background and a log outside the repo. Tell them it is running and where the log is. When it exits 0, retry this command. If it is already running, wait for it instead of starting another. Don't edit code or tests until it ends: a run they change under doesn't count."
