#!/usr/bin/env bash
# Stop hook — verification gate, stack-agnostic.
#
# When a turn ends with implementation code changed (per the stack profile's impl_dirs), it RUNS the
# project's canonical test_command and BLOCKS if it fails — a red test is a fact, not a judgment, so
# it is safe to block on. A tree with a recorded pass isn't run again. It also reminds (advisory) when a UI/impl change shipped without an
# operator-journey test, and tells the user once per base when the change is big enough to split.
# Inert unless components.verification_gate is true in .claude/harness.json; a git repo with no harness.json runs it warn-only from the detected stack preset.
#
# Enforcement posture: a test_command failure BLOCKS by default (locked decision — Layer-0 checks are
# deterministic). Adopters rolling out gradually can downgrade to warn-only by creating
# .claude/.verification-warn (a failure is then surfaced but does not block); a repo with no harness.json
# runs this way too. The operator-test check is always advisory — it is a heuristic, not a pass/fail.
#
# Stop-hook mechanics (verified against the hooks guide): exit 2 prevents the stop and continues the
# conversation so Claude addresses the gap; exit 0 lets the turn end. The stop_hook_active guard keeps
# a block from looping. (Whether exit-2 stderr is shown to the model is not spelled out in the docs;
# the block/continue itself is — the enforcement does not depend on the message being surfaced.)
#
# NOTE: the old .claude/.last-review "was it reviewed?" check was removed — it compared a model-written
# marker to HEAD and could not tell a real review from a claimed one. A real review gate returns backed
# by a reviewer artifact (harness roadmap phase 3).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"
. "$HERE/../lib/harness_detect.sh"
INPUT="$(cat)"

# Loop guard — never re-block once continuation was already requested.
[ "$(printf '%s' "$INPUT" | jq -r '.stop_hook_active // false' 2>/dev/null)" = "true" ] && exit 0

component_on verification_gate || exit 0   # inert unless enabled for this project

# While the engineer leads, a turn often ends on their half-written code. The commit gate still checks it.
[ -e "$(harness_session_mark "$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)").lead" ] && exit 0

repo="$(harness_repo)"; cd "$repo" 2>/dev/null || exit 0
changed="$(git status --porcelain 2>/dev/null || true)"
[ -z "$changed" ] && exit 0

op_test="$(hcfg '.stack.operator_test_dir' '')"
raw_cmd="$(hcfg '.stack.test_command' '')"
test_cmd="$(harness_resolve_test_command "$repo" "$raw_cmd" "$(hcfg '.stack.name' '')")"
review_gate="$(hcfg '.components."review_gate"' 'false')"
impl=""; ui=""; op_changed=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  p="${line:3}"                       # strip the 2-char status + space
  p="${p%% -> *}"                     # handle renames
  path_under "$p" impl_dirs && impl=1
  path_under "$p" ui_dirs && ui=1
  if [ -n "$op_test" ]; then case "$p" in "$op_test"/*) op_changed=1 ;; esac; fi
done <<< "$changed"

[ -z "$impl" ] && exit 0   # no implementation change in flight → nothing to gate

# Advisory heuristic (never blocks): UI changed but no operator-journey test alongside it.
op_note=""
if [ -n "$ui" ] && [ -n "$op_test" ] && [ -z "$op_changed" ]; then
  op_note="Operator-task test: implementation UI changed but no $op_test/ change. Add a test that walks the operator's journey (act -> assert the observable outcome), not just an internal-state check."
fi

# Past the split threshold a change is hard to review well. Once per base commit, the turn goes back to
# the agent to put a split plan to the engineer and ask, in warn mode too: it is a question, not a guard.
split_note=""
read -r size_files size_lines < <(harness_diff_size "$repo")
split_base="$(git rev-parse --verify -q HEAD || echo none)"
split_marker=.claude/.review/split-advised
if harness_over_review_limit "$size_files" "$size_lines" \
   && [ "$(cat "$split_marker" 2>/dev/null || true)" != "$split_base" ]; then
  split_files_word=files; [ "$size_files" = 1 ] && split_files_word=file
  split_note="LARGE CHANGE — $size_files $split_files_word and $size_lines lines changed since the last commit (more than $HARNESS_REVIEW_MAX_FILES files or $HARNESS_REVIEW_MAX_LINES lines, not counting tests and generated files). A change this size is hard to review well.
Before the review, stop and ask the engineer. Propose a concrete division of the work into parts: which files go in each part, in what order, each part able to stand on its own. For each part, say whether it belongs in its own PR or as its own commit in one PR, and why. Separate commits are often enough; propose separate PRs only when a part could ship or be reviewed on its own. Then ask: split as proposed, or continue as one change? Start the review only after they answer."
fi

# Layer 0 — run the canonical test_command and BLOCK on failure (deterministic, unfakeable).
# run_tests.sh serializes runs across sessions/worktrees (a shared test DB makes concurrent suites fail
# each other). Its limits must stay under the Stop hook's timeout in hooks.json: a hook killed by Claude
# Code renders no decision, i.e. a silent pass.
if [ -n "$test_cmd" ] || [ "$raw_cmd" = auto ]; then
  test_timeout_sec="$(hcfg '.stack.test_timeout_sec' '600')"
  lock_wait_sec="$(hcfg '.stack.test_lock_wait_sec' '600')"
  # Fit wait + run inside the hook's own timeout (60s margin for the kill grace and the review layer):
  # the lock wait gives way first, then the run itself. Non-integers fall through to
  # run_tests.sh, which rejects them as a config error.
  hook_timeout_sec="$(jq -r '[.hooks.Stop[].hooks[] | select(.command | test("verification_gate")) | .timeout][0] // 600' "$HERE/hooks.json" 2>/dev/null || echo 600)"
  budget_sec=$(( hook_timeout_sec - 60 ))
  case "$test_timeout_sec$lock_wait_sec" in
    *[!0-9]*) ;;
    *)
      test_timeout_sec=$((10#$test_timeout_sec)); lock_wait_sec=$((10#$lock_wait_sec))   # "0900" -> 900, not octal
      [ "$test_timeout_sec" -gt "$budget_sec" ] && test_timeout_sec="$budget_sec"
      [ $(( test_timeout_sec + lock_wait_sec )) -gt "$budget_sec" ] && lock_wait_sec=$(( budget_sec - test_timeout_sec ))
      ;;
  esac
  trc=0; test_out=""
  # Hashed before the run, so files the suite writes don't change the key the commit gate looks up.
  tree="$(harness_worktree_tree "$repo" || true)"
  if [ -z "$test_cmd" ]; then
    trc=6   # "auto" with no resolver for this stack must not skip the tests silently
  elif [ -n "$tree" ] && harness_has_pass "$repo" "$tree" "$test_cmd"; then
    :   # this exact tree already passed; a rerun would only hold the turn open
  else
    log_copy="$(mktemp "${TMPDIR:-/tmp}/harness-gate-log.XXXXXX" 2>/dev/null || true)"
    test_out="$(bash "$HERE/../tools/run_tests.sh" --timeout "$test_timeout_sec" --wait "$lock_wait_sec" --log-copy "${log_copy:-/dev/null}" -- "$(harness_wrap_ruby "$repo" "$test_cmd")" 2>&1)" || trc=$?
    full_out="$( [ -n "$log_copy" ] && cat "$log_copy" 2>/dev/null || true)"
    [ -n "$log_copy" ] && rm -f "$log_copy"
    # A green run that executed no tests is a misconfigured command, not a pass. Judge the whole log:
    # test_out is only its last 200 lines, which can drop a real summary and keep an empty one.
    [ "$trc" = 0 ] && harness_ran_zero_tests "${full_out:-$test_out}" && trc=5
    if [ "$trc" = 0 ]; then harness_record_run "$repo" "$tree" "$test_cmd" || true; fi
  fi
  if [ "$trc" != 0 ]; then
    case "$trc" in
      2) verdict="SETUP ERROR — tests did NOT run (bad stack.test_timeout_sec / stack.test_lock_wait_sec, or the test lock can't be created; details below)" ;;
      3) verdict="UNVERIFIED — another test run held the lock past ${lock_wait_sec}s; tests did NOT run" ;;
      4) verdict="UNVERIFIED — test_command exceeded ${test_timeout_sec}s (stack.test_timeout_sec, capped to fit the ${hook_timeout_sec}s hook timeout) and was killed" ;;
      5) verdict="UNVERIFIED — no tests ran (the command passed but every summary reported 0 tests; check stack.test_command)" ;;
      6) verdict="SETUP ERROR — test_command is \"auto\" but stack.name '$(hcfg '.stack.name' '')' has no resolver; set an explicit command" ;;
      *) verdict="test_command failed" ;;
    esac
    {
      echo "VERIFICATION GATE — $verdict: ${test_cmd:-$raw_cmd}"
      printf '%s\n' "$test_out" | tail -n 40
      [ -n "$op_note" ] && echo "$op_note"
    } >&2
    if harness_verification_warn; then
      echo "(warn-only — .claude/.verification-warn is present or the repo has no harness.json; not blocking.)" >&2
      exit 0
    fi
    exit 2
  fi
fi

# Stderr on exit 2 reaches the model; a systemMessage reaches only the user, who then had nothing to answer.
if [ -n "$split_note" ]; then
  mkdir -p .claude/.review && printf '%s\n' "$split_base" > "$split_marker" || true
  printf '%s\n' "$split_note" >&2
  exit 2
fi

# Layer 2 (opt-in via components.review_gate) — a blind review must exist for THIS exact diff, recorded
# from the reviewer and verified against it. review_verify.sh exits 0=pass, 1=changes-requested,
# 2=missing/invalid, 3=stale; spec_verify.rb does the same for the spec pass, with 4=changes-requested.
#
# A review that asks for changes ends the turn and goes to the engineer, who picks what gets fixed. The
# agent never fixes on its own from here, so there is no review loop to cap. The commit gate refuses the
# commit until a review passes, in auto mode too. A missing or stale review still sends the agent back.
review_asks=""
gate_review() { # gate_review <what> <exit code> <output>
  [ "$2" = 0 ] && return 0
  if [ "$2" = 1 ]; then
    review_asks+="$1 review:"$'\n'"$3"$'\n'
    return 0
  fi
  { echo "VERIFICATION GATE — $1 review not satisfied for the current diff:"; printf '%s\n' "$3"; } >&2
  if harness_verification_warn; then
    echo "(warn-only — .claude/.verification-warn is present or the repo has no harness.json; not blocking.)" >&2
    return 0
  fi
  exit 2
}
if [ "$review_gate" = "true" ]; then
  rv="$HERE/../tools/review_verify.sh"
  if [ -f "$rv" ]; then
    rc=0; rv_out="$(bash "$rv" 2>&1)" || rc=$?
    gate_review code "$rc" "$rv_out"
  fi
  # With a current story, a second blind pass checks the diff against the card's acceptance criteria. It
  # is its own report (.claude/.review/spec.json), verified apart from the code review, never merged into it.
  sv="$HERE/../tools/spec_verify.rb"
  if [ -f .claude/current-story.yaml ] && [ -f "$sv" ]; then
    if ! command -v ruby >/dev/null 2>&1; then
      echo "VERIFICATION GATE (advisory): spec review not checked — ruby is not on PATH." >&2
    else
      rc=0; sv_out="$(ruby "$sv" .claude/current-story.yaml 2>&1)" || rc=$?
      case "$rc" in
        4) rc=1 ;;
        1) rc=2; sv_out="The spec check crashed, so the review wasn't checked:"$'\n'"$sv_out" ;;
      esac
      gate_review spec "$rc" "$sv_out"
    fi
  fi
fi

user_msg=""
if [ -n "$review_asks" ]; then
  user_msg="REVIEW ASKS FOR CHANGES — the agent stopped so you can choose what to fix.
$review_asks
Reply with the findings to fix (for example \"fix 1 and 3\"). Commits stay blocked until a review passes, or until you accept the risk for this repo (touch .claude/.verification-warn)."
fi
[ -n "$user_msg" ] && jq -nc --arg m "$user_msg" '{systemMessage: $m}'

# test_command passed (or none configured) — surface the advisory heuristic, non-blocking.
if [ -n "$op_note" ]; then
  { echo "VERIFICATION GATE (advisory):"; echo "  - $op_note"; } >&2
fi
exit 0
