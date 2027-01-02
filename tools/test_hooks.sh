#!/usr/bin/env bash
# test_hooks.sh — fixture-driven behavior tests for the harness gate hooks.
#
# Feeds synthetic hook JSON on stdin into the gate scripts inside a throwaway git repo and asserts the
# decision/output. No live Claude needed. This is the regression guard for the gates' actual behavior
# (the load smoke only proves the plugin loads). Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS="$HERE/../hooks"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }

# mkrepo <harness.json body> -> path to a throwaway git repo with impl/ui/test/docs dirs
mkrepo() {
  local d; d="$(mktemp -d "${TMPDIR:-/tmp}/harness-hooktest.XXXXXX")"
  git -C "$d" init -q
  git -C "$d" config user.email test@example.com
  git -C "$d" config user.name test
  mkdir -p "$d/.claude" "$d/lib" "$d/app" "$d/test/system" "$d/docs"
  printf '%s' "$1" > "$d/.claude/harness.json"
  # Return the PHYSICAL path so it matches `git rev-parse --show-toplevel` (macOS /tmp -> /private/tmp
  # symlink); otherwise the gate's file-path prefix strip fails and it looks "not under impl_dirs".
  # Validate it before returning — callers `rm -rf` this, so never hand back a fallback like cwd.
  local phys; phys="$(cd "$d" && pwd -P)" || { echo "mkrepo: cd failed for $d" >&2; exit 1; }
  case "$phys" in
    *harness-hooktest.*) printf '%s' "$phys" ;;
    *) echo "mkrepo: refusing to return unexpected temp path '$phys'" >&2; exit 1 ;;
  esac
}

run_pre() { # run_pre <repo> <abs-file-path> -> hook stdout
  CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/pipeline_gate.sh" <<EOF
{"tool_input":{"file_path":"$2"}}
EOF
}
run_stop() { # run_stop <repo> [stop_hook_active]
  CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/pipeline_gate.sh" <<< "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":${2:-false}}"
}

# ---- pipeline_gate (PreToolUse) ----
echo "pipeline_gate:"
PCFG='{"components":{"pipeline_gate":true},"stack":{"impl_dirs":["lib"],"ui_dirs":["app"],"operator_test_dir":"test/system","test_command":""}}'
R="$(mkrepo "$PCFG")"

# warn (no story, no .pipeline-block): the safety property — must NOT auto-approve, must NOT deny.
out="$(run_pre "$R" "$R/lib/foo.rb")"
if printf '%s' "$out" | grep -q '"permissionDecision"'; then
  no "warn: emitted a permissionDecision (must fall through to normal permission flow)"
else
  ok "warn: no permissionDecision — no auto-approve"
fi
printf '%s' "$out" | grep -q '"additionalContext"' && ok "warn: surfaces advisory via additionalContext" || no "warn: expected an additionalContext advisory"

# block mode (.pipeline-block present) -> deny
touch "$R/.claude/.pipeline-block"
out="$(run_pre "$R" "$R/lib/foo.rb")"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null)" = deny ] && ok "block: denies the edit" || no "block: expected permissionDecision deny"
rm -f "$R/.claude/.pipeline-block"

# DoR-passing story (dor_lint exit 0) -> silent allow (verdict COMPUTED, not a self-written stamp)
cat > "$R/.claude/current-story.yaml" <<'YAML'
id: STORY-1
title: Admin sees their invitations
budget: S
source: PRD 3.2
operator: admin
goal: an admin sees the invitations they sent
business_rules:
  - id: BR1
    predicate: an invitation belongs to the admin who created it
acceptance_criteria:
  - given: an admin with 2 sent invitations
    when: they visit the Reviews page
    then: they see both listed
    covers: [BR1]
    outcome_type: rendered
out_of_scope:
  - editing an invitation after it is sent
YAML
out="$(run_pre "$R" "$R/lib/foo.rb")"
[ -z "$out" ] && ok "DoR-passing story (dor_lint exit 0): silent allow" || no "passing story: expected silence, got: $out"
echo 'x = 1' > "$R/lib/foo.rb"
out="$(run_stop "$R" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "Stop: a passing story backs files written outside Edit/Write" || no "Stop + passing story: expected silence, got rc=$rc: $out"

# NOT-READY story (dor_lint exit 1) -> warn advises, still no decision (no auto-approve)
cat > "$R/.claude/current-story.yaml" <<'YAML'
id: STORY-2
title: vague
source: PRD
operator: admin
goal: do the thing
business_rules:
  - id: BR1
    predicate: something happens
acceptance_criteria:
  - given: a user
    when: they act
    then: it works
    covers: [BR1]
    outcome_type: rendered
out_of_scope: []
YAML
out="$(run_pre "$R" "$R/lib/foo.rb")"
if printf '%s' "$out" | grep -q '"permissionDecision"'; then no "NOT-READY story: emitted a decision (must not auto-approve)"; else ok "NOT-READY story: no permissionDecision (warn)"; fi
printf '%s' "$out" | grep -q '"additionalContext"' && ok "NOT-READY story: surfaces the lint verdict via additionalContext" || no "NOT-READY story: expected additionalContext"
# NOT-READY story + block mode -> deny
touch "$R/.claude/.pipeline-block"
out="$(run_pre "$R" "$R/lib/foo.rb")"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null)" = deny ] && ok "NOT-READY story + block: denies" || no "NOT-READY block: expected deny"
rm -f "$R/.claude/.pipeline-block" "$R/.claude/current-story.yaml"

# Stop: a file written from Bash never reaches the Edit/Write check, so the working tree is checked.
out="$(run_stop "$R" 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r '.systemMessage // ""' | grep -c 'PIPELINE GATE (warn)')" = 1 ] \
  && ok "Stop warn: changed impl file with no story -> message to the user, turn ends" || no "Stop warn: rc=$rc out=$out"
touch "$R/.claude/.pipeline-block"
err="$(run_stop "$R" 2>&1 >/dev/null)"; rc=$?
[ "$rc" = 2 ] && printf '%s' "$err" | grep -q 'lib/foo.rb' && ok "Stop block: exit 2 naming the changed file" || no "Stop block: rc=$rc err=$err"
out="$(run_stop "$R" true 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "Stop: stop_hook_active -> no second block" || no "Stop loop guard: rc=$rc $out"
rm -f "$R/lib/foo.rb"; echo 'x' > "$R/test/system/foo_test.rb"
out="$(run_stop "$R" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "Stop: only tests changed -> silent" || no "Stop tests-only: rc=$rc $out"
rm -f "$R/.claude/.pipeline-block" "$R/test/system/foo_test.rb"
O="$(mkrepo '{"components":{"pipeline_gate":false},"stack":{"impl_dirs":["lib"]}}')"
echo 'x = 1' > "$O/lib/foo.rb"
out="$(run_stop "$O" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "Stop: pipeline_gate off -> silent" || no "Stop gate off: rc=$rc $out"
rm -rf "$O"

# assess_gate: a DoR-passing card also needs stories/<id>.assessment/record.json with a decision.
ACFG='{"components":{"pipeline_gate":true,"assess_gate":true},"stack":{"impl_dirs":["lib"],"ui_dirs":["app"],"operator_test_dir":"test/system","test_command":""}}'
A="$(mkrepo "$ACFG")"
cat > "$A/.claude/current-story.yaml" <<'YAML'
id: STORY-1
title: Admin sees their invitations
budget: S
source: PRD 3.2
operator: admin
goal: an admin sees the invitations they sent
business_rules:
  - id: BR1
    predicate: an invitation belongs to the admin who created it
acceptance_criteria:
  - given: an admin with 2 sent invitations
    when: they visit the Reviews page
    then: they see both listed
    covers: [BR1]
    outcome_type: rendered
out_of_scope:
  - editing an invitation after it is sent
YAML
out="$(run_pre "$A" "$A/lib/foo.rb")"
if printf '%s' "$out" | grep -q '"permissionDecision"'; then no "assess_gate, no proof: emitted a decision in warn mode"; else ok "assess_gate, no proof: no permissionDecision (warn)"; fi
printf '%s' "$out" | grep -q 'stories/STORY-1.assessment/record.json' && ok "assess_gate, no proof: names the proof it needs" || no "assess_gate, no proof: expected the proof path in the advisory, got: $out"
touch "$A/.claude/.pipeline-block"
out="$(run_pre "$A" "$A/lib/foo.rb")"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null)" = deny ] && ok "assess_gate, no proof + block: denies" || no "assess_gate block: expected deny"
mkdir -p "$A/stories/STORY-1.assessment"
printf '{"ticket":"ABC-1","decision":null}\n' > "$A/stories/STORY-1.assessment/record.json"
out="$(run_pre "$A" "$A/lib/foo.rb")"
[ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null)" = deny ] && ok "assess_gate, proof without a decision: denies" || no "assess_gate: a proof with no decision was accepted"
printf '{"ticket":"ABC-1","decision":"\\"Build less.\\""}\n' > "$A/stories/STORY-1.assessment/record.json"
out="$(run_pre "$A" "$A/lib/foo.rb")"
[ -z "$out" ] && ok "assess_gate, proof with a decision: silent allow" || no "assess_gate with proof: expected silence, got: $out"
rm -rf "$A"

# small-fix bypass -> advise, still no decision (no auto-approve)
printf 'quick typo\n' > "$R/.claude/.small-fix"
out="$(run_pre "$R" "$R/lib/foo.rb")"
if printf '%s' "$out" | grep -q '"permissionDecision"'; then no "small-fix: emitted a decision (must not auto-approve)"; else ok "small-fix: no permissionDecision"; fi
printf '%s' "$out" | grep -q '"additionalContext"' && ok "small-fix: surfaces the bypass notice" || no "small-fix: expected an additionalContext notice"
rm -f "$R/.claude/.small-fix"

# non-implementation path -> not gated (silent)
out="$(run_pre "$R" "$R/docs/readme.md")"
[ -z "$out" ] && ok "non-impl path: not gated (silent)" || no "non-impl path: expected silent, got: $out"

rm -rf "$R"

# ---- verification_gate (Stop) ----
echo "verification_gate:"
stop_all() { # stop_all <repo> -> RC, OUT (stderr), MSG (the systemMessage shown to the user)
  local o; o="$(mktemp "${TMPDIR:-/tmp}/harness-gateout.XXXXXX")"
  OUT="$(CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/verification_gate.sh" <<< '{"stop_hook_active":false}' 2>&1 >"$o")"; RC=$?
  MSG="$(jq -r '.systemMessage // empty' "$o" 2>/dev/null)"; rm -f "$o"
}
run_stop() { # run_stop <repo> <stop_hook_active bool> -> sets RC (exit code), OUT (stderr)
  OUT="$(CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/verification_gate.sh" <<EOF 2>&1 1>/dev/null
{"stop_hook_active":$2}
EOF
)"; RC=$?
}
VBASE='{"components":{"verification_gate":true},"stack":{"impl_dirs":["lib"],"ui_dirs":["app"],"operator_test_dir":"test/system","test_command":"%s"}}'

# passing tests + impl change -> stop allowed (exit 0); also proves the removed .last-review gate is gone
R="$(mkrepo "$(printf "$VBASE" "true")")"; : > "$R/lib/foo.rb"
run_stop "$R" false
[ "$RC" = 0 ] && ok "green tests, impl changed -> stop allowed (no .last-review gate)" || no "green: expected exit 0, got $RC"
rm -rf "$R"

# failing tests + impl change -> block (exit 2)
R="$(mkrepo "$(printf "$VBASE" "false")")"; : > "$R/lib/foo.rb"
run_stop "$R" false
[ "$RC" = 2 ] && ok "red tests, impl changed -> blocks (exit 2)" || no "red: expected exit 2, got $RC"
rm -rf "$R"

# failing tests + .verification-warn opt-out -> warn only (exit 0)
R="$(mkrepo "$(printf "$VBASE" "false")")"; : > "$R/lib/foo.rb"; touch "$R/.claude/.verification-warn"
run_stop "$R" false
[ "$RC" = 0 ] && ok "red tests + .verification-warn -> does not block (warn opt-out)" || no "warn opt-out: expected exit 0, got $RC"
rm -rf "$R"

# no impl change (only docs) -> tests not run, stop allowed
R="$(mkrepo "$(printf "$VBASE" "false")")"; : > "$R/docs/note.md"
run_stop "$R" false
[ "$RC" = 0 ] && ok "no impl change -> gate does not run tests / does not block" || no "no impl: expected exit 0, got $RC"
rm -rf "$R"

# loop guard: stop_hook_active=true -> never re-blocks even with red tests + impl change
R="$(mkrepo "$(printf "$VBASE" "false")")"; : > "$R/lib/foo.rb"
run_stop "$R" true
[ "$RC" = 0 ] && ok "loop guard: stop_hook_active=true never re-blocks" || no "loop guard: expected exit 0, got $RC"
rm -rf "$R"

# ---- verification_gate test runs: lock, timeout, budget (tools/run_tests.sh) ----
echo "verification_gate (test runs):"
# vcfg <test_command> [extra stack json] -> harness.json body (jq-built, so commands may contain quotes)
vcfg() {
  local extra="${2:-}"; [ -n "$extra" ] || extra='{}'   # not "${2:-{}}": bash 3.2 expands that to a stray brace
  jq -cn --arg c "$1" --argjson x "$extra" '{components:{verification_gate:true},stack:({impl_dirs:["lib"],test_command:$c} + $x)}'
}
committed_repo() { R="$(mkrepo "$1")"; git -C "$R" commit -q --allow-empty -m base; : > "$R/lib/foo.rb"; }
O="$(mktemp -d "${TMPDIR:-/tmp}/harness-hookout.XXXXXX")"   # side-channel files live OUTSIDE the repo
runs() { wc -l < "$O/runs" | tr -d ' '; }

# Two sessions stopping at once on a shared test DB: the second waits instead of colliding.
shared="echo run >> $O/runs; mkdir $O/db 2>/dev/null || { echo COLLISION; exit 1; }; sleep 2; rmdir $O/db"
committed_repo "$(vcfg "$shared")"; : > "$O/runs"
( run_stop "$R" false; echo "$RC" > "$O/rc.a" ) & ( run_stop "$R" false; echo "$RC" > "$O/rc.b" ) & wait
[ "$(cat "$O/rc.a")" = 0 ] && [ "$(cat "$O/rc.b")" = 0 ] && [ "$(runs)" = 2 ] \
  && ok "concurrent stops on a shared test DB -> serialized, neither collides" \
  || no "concurrent stops: expected 0/0 with the suite run, got $(cat "$O/rc.a")/$(cat "$O/rc.b"), $(runs) runs"
rm -rf "$R"

# A pass is reused only for the exact tree it ran on; a red run never is.
committed_repo "$(vcfg "echo run >> $O/runs")"; : > "$O/runs"
run_stop "$R" false; run_stop "$R" false
[ "$RC" = 0 ] && [ "$(runs)" = 1 ] && ok "unchanged tree, two stops -> the second reuses the pass" || no "reuse: expected 1 run + exit 0, got $(runs), rc $RC"
printf 'edited\n' > "$R/lib/foo.rb"; run_stop "$R" false
[ "$RC" = 0 ] && [ "$(runs)" = 2 ] && ok "an edit after a pass -> the next stop runs the suite again" || no "edit after pass: expected 2 runs + exit 0, got $(runs), rc $RC"
rm -rf "$R"
committed_repo "$(vcfg "echo run >> $O/runs; false")"; : > "$O/runs"
run_stop "$R" false; run_stop "$R" false
[ "$RC" = 2 ] && [ "$(runs)" = 2 ] && ok "a red run isn't remembered as a pass -> the next stop runs and blocks again" || no "red reuse: expected 2 runs + exit 2, got $(runs), rc $RC"
rm -rf "$R"

# A lock left by a dead run is cleared, not waited on. (Started now, so only the dead pid can make it stale.)
committed_repo "$(vcfg "echo run >> $O/runs")"; : > "$O/runs"; mkdir "$R/.git/harness-test.lock"
bash -c 'exit 0' & dead=$!; wait "$dead"
printf '%s %s 600\n' "$dead" "$(date +%s)" > "$R/.git/harness-test.lock/owner"
run_stop "$R" false
[ "$RC" = 0 ] && [ "$(runs)" = 1 ] && ok "stale lock from a dead run -> cleared, suite runs" || no "stale lock: expected 0 + 1 run, got $RC, $(runs)"
rm -rf "$R"

# A live pid that has held the lock past its own limits is a dead run's pid reused by another process.
# Wait cap 5s < the holder's 30s life, so only recognising it as stale (not outwaiting it) can pass.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_lock_wait_sec":5}')"; : > "$O/runs"
sleep 30 & reused=$!
mkdir "$R/.git/harness-test.lock"; printf '%s 0 600\n' "$reused" > "$R/.git/harness-test.lock/owner"
run_stop "$R" false
[ "$RC" = 0 ] && [ "$(runs)" = 1 ] && ok "lock past its owner's limits (reused pid) -> cleared, suite runs" || no "pid reuse: expected 0 + 1 run, got $RC, $(runs)"
kill "$reused" 2>/dev/null; wait "$reused" 2>/dev/null
rm -rf "$R"

# A live holder past the wait cap -> UNVERIFIED block (tests did not run), never a silent pass.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_lock_wait_sec":1}')"; : > "$O/runs"
sleep 30 & holder=$!
mkdir "$R/.git/harness-test.lock"; printf '%s %s 600\n' "$holder" "$(date +%s)" > "$R/.git/harness-test.lock/owner"
run_stop "$R" false
[ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *UNVERIFIED*lock* ]] \
  && ok "lock held past test_lock_wait_sec -> blocks as UNVERIFIED, suite not run" || no "busy: expected exit 2 + UNVERIFIED + 0 runs, got $RC, $(runs) runs: $OUT"
[ -d "$R/.git/harness-test.lock" ] && ok "busy: another session's lock is left in place" || no "busy: removed a lock it did not own"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -rf "$R"

# A suite past test_timeout_sec is killed and blocks as UNVERIFIED, before Claude Code's hook timeout can.
committed_repo "$(vcfg "sleep 20" '{"test_timeout_sec":1}')"
t0="$(date +%s)"; run_stop "$R" false; took_sec=$(( $(date +%s) - t0 ))
[ "$RC" = 2 ] && [[ "$OUT" == *UNVERIFIED*exceeded* ]] && [ "$took_sec" -lt 10 ] \
  && ok "suite past test_timeout_sec -> killed in ${took_sec}s, blocks as UNVERIFIED" || no "timeout: expected exit 2 + UNVERIFIED in <10s, got $RC in ${took_sec}s: $OUT"
[ ! -d "$R/.git/harness-test.lock" ] && ok "timeout: lock released" || no "timeout: lock left behind"
rm -rf "$R"

# Two waiters on the same dead lock still run one at a time. (This does not isolate the reap mutex: the
# owner re-read alone closes all but a microsecond window, so a mutex regression would not turn it red.)
committed_repo "$(vcfg "$shared")"; : > "$O/runs"
bash -c 'exit 0' & dead=$!; wait "$dead"
mkdir "$R/.git/harness-test.lock"; printf '%s 0\n' "$dead" > "$R/.git/harness-test.lock/owner"
( run_stop "$R" false; echo "$RC" > "$O/rc.a" ) & ( run_stop "$R" false; echo "$RC" > "$O/rc.b" ) & wait
[ "$(cat "$O/rc.a")" = 0 ] && [ "$(cat "$O/rc.b")" = 0 ] \
  && ok "two stops on one stale lock -> still serialized, no collision" \
  || no "stale-lock race: expected 0/0, got $(cat "$O/rc.a")/$(cat "$O/rc.b")"
rm -rf "$R"

# Settings that would outlast the hook's own timeout are capped: the lock wait gives way first.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_timeout_sec":1740,"test_lock_wait_sec":600}')"; : > "$O/runs"
sleep 30 & holder=$!
mkdir "$R/.git/harness-test.lock"; printf '%s 0\n' "$holder" > "$R/.git/harness-test.lock/owner"
t0="$(date +%s)"; run_stop "$R" false; took_sec=$(( $(date +%s) - t0 ))
[ "$RC" = 2 ] && [[ "$OUT" == *UNVERIFIED*lock* ]] && [ "$took_sec" -lt 10 ] \
  && ok "timeout + wait over the hook budget -> wait capped (busy in ${took_sec}s, not 600s)" || no "budget cap: expected fast UNVERIFIED busy, got $RC in ${took_sec}s: $OUT"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
rm -rf "$R"

# run_stop with a 10s cap: a gate that never returns sets RC=hung instead of hanging the suite.
run_stop_capped() {
  ( run_stop "$1" false; echo "$RC" > "$O/rc.c"; printf '%s' "$OUT" > "$O/out.c" ) & local g=$!
  for _ in $(seq 100); do kill -0 "$g" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$g" 2>/dev/null; then pkill -P "$g" 2>/dev/null; kill "$g" 2>/dev/null; RC=hung; OUT=""
  else wait "$g"; RC="$(cat "$O/rc.c")"; OUT="$(cat "$O/out.c")"; fi
}

# Permission-based setups mean nothing to root (a CI container), so those cases are skipped there.
if [ "$(id -u)" = 0 ]; then
  echo "  - skipped (running as root): unremovable stale lock, non-writable .git"
else
  # A stale lock this run can't remove (root-owned from a container or sudo run) ends as BUSY at the
  # wait cap — never an endless spin that Claude Code would cancel into a silent pass.
  committed_repo "$(vcfg "echo run >> $O/runs" '{"test_lock_wait_sec":2}')"; : > "$O/runs"
  bash -c 'exit 0' & dead=$!; wait "$dead"
  mkdir "$R/.git/harness-test.lock"; printf '%s 0 600\n' "$dead" > "$R/.git/harness-test.lock/owner"
  chmod a-w "$R/.git/harness-test.lock"
  run_stop_capped "$R"
  [ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *UNVERIFIED* ]] \
    && ok "unremovable stale lock -> UNVERIFIED block at the wait cap, suite not run" \
    || no "unremovable stale lock: expected exit 2 + UNVERIFIED + 0 runs, got $RC, $(runs): $OUT"
  chmod u+w "$R/.git/harness-test.lock"
  rm -rf "$R"

  # A lock that can't even be created (.git not writable) is a setup error at once — not a wait, not a spin.
  committed_repo "$(vcfg "echo run >> $O/runs" '{"test_lock_wait_sec":5}')"; : > "$O/runs"
  chmod a-w "$R/.git"
  t0="$(date +%s)"; run_stop_capped "$R"; took_sec=$(( $(date +%s) - t0 ))
  chmod u+w "$R/.git"
  [ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *"SETUP ERROR"* ]] && [ "$took_sec" -lt 4 ] \
    && ok "non-writable .git -> SETUP ERROR block in ${took_sec}s, suite not run" \
    || no "non-writable .git: expected fast exit 2 + SETUP ERROR + 0 runs, got $RC in ${took_sec}s, $(runs): $OUT"
  rm -rf "$R"
fi

# A lock written on another host or container: its pid means nothing here, so a "dead" pid doesn't make
# it stale — only its own limits do.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_lock_wait_sec":1}')"; : > "$O/runs"
bash -c 'exit 0' & dead=$!; wait "$dead"
mkdir "$R/.git/harness-test.lock"; printf '%s %s 600 some-other-host\n' "$dead" "$(date +%s)" > "$R/.git/harness-test.lock/owner"
run_stop_capped "$R"
[ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *UNVERIFIED*lock* ]] \
  && ok "lock from another host within its limits -> respected (busy), not reaped by pid" \
  || no "foreign-host lock: expected exit 2 + UNVERIFIED + 0 runs, got $RC, $(runs): $OUT"
rm -rf "$R"

# Killing the runner (TERM) stops a suite that ignores TERM before the lock is released.
R="$(mkrepo '{}')"; git -C "$R" commit -q --allow-empty -m base
( cd "$R" && exec bash "$HERE/run_tests.sh" -- "trap '' TERM; sleep 4; touch $O/survived" ) </dev/null >/dev/null 2>&1 & runner=$!
sleep 1; kill -TERM "$runner"
for _ in $(seq 60); do kill -0 "$runner" 2>/dev/null || break; sleep 0.1; done
lock_left=""; [ -d "$R/.git/harness-test.lock" ] && lock_left=1
sleep 5   # past the suite's own 4s: a surviving suite would have created the file by now
[ ! -f "$O/survived" ] && [ -z "$lock_left" ] && ok "runner killed -> TERM-ignoring suite killed too, lock released" \
  || no "runner killed: suite survived=$([ -f "$O/survived" ] && echo yes || echo no), lock left=${lock_left:-no}"
rm -rf "$R" "$O/survived"

# A zero timeout is a config error, not a timeout on every run.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_timeout_sec":0}')"; : > "$O/runs"
run_stop "$R" false
[ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *"SETUP ERROR"* ]] && ok "test_timeout_sec: 0 -> SETUP ERROR, suite not run" || no "zero timeout: expected SETUP ERROR + 0 runs, got $RC, $(runs): $OUT"
rm -rf "$R"

# A non-numeric limit is a config error that blocks — never read as a test result.
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_timeout_sec":"10m"}')"; : > "$O/runs"
run_stop "$R" false
[ "$RC" = 2 ] && [ "$(runs)" = 0 ] && [[ "$OUT" == *"SETUP ERROR"* ]] && ok "non-integer test_timeout_sec -> SETUP ERROR block, suite not run" || no "config error: expected exit 2 + SETUP ERROR + 0 runs, got $RC, $(runs): $OUT"
rm -rf "$R"

# A daemon the suite detaches (own session) must not hold the gate past its timeout via an inherited pipe.
# (Daemon lives 15s; the gate must return well before that, then the test kills the daemon.)
committed_repo "$(vcfg "perl -MPOSIX -e 'fork and exit; POSIX::setsid(); open(F, \">$O/daemon.pid\"); print F \$\$; close F; sleep 15'; sleep 30" '{"test_timeout_sec":2}')"
t0="$(date +%s)"; run_stop "$R" false; took_sec=$(( $(date +%s) - t0 ))
[ "$RC" = 2 ] && [ "$took_sec" -lt 10 ] && ok "detached daemon in the suite -> gate still returns at the timeout (${took_sec}s)" \
  || no "detached daemon: expected exit 2 in <10s, got $RC in ${took_sec}s"
[ -f "$O/daemon.pid" ] && kill "$(cat "$O/daemon.pid")" 2>/dev/null; rm -f "$O/daemon.pid"
rm -rf "$R"

# A flag given without its value is a usage error, not an endless argument loop.
R="$(mkrepo '{}')"
( cd "$R" && bash "$HERE/run_tests.sh" --timeout ) >/dev/null 2>&1 & arg=$!
for _ in $(seq 50); do kill -0 "$arg" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$arg" 2>/dev/null; then kill "$arg"; no "run_tests --timeout with no value hangs"
else wait "$arg"; [ $? = 2 ] && ok "run_tests --timeout with no value -> usage error (exit 2)" || no "missing value: expected exit 2"; fi
rm -rf "$R"

# A zero-padded limit is decimal, not octal (bash reads 0900 as an invalid octal number).
committed_repo "$(vcfg "echo run >> $O/runs" '{"test_timeout_sec":"0900","test_lock_wait_sec":"0090"}')"; : > "$O/runs"
run_stop "$R" false
[ "$RC" = 0 ] && [ "$(runs)" = 1 ] && ok "zero-padded limits (0900) -> read as decimal, suite runs green" || no "leading zero: expected 0 + 1 run, got $RC, $(runs): $OUT"
rm -rf "$R"

# The Stop hook's own timeout must outlast the runner's default wait + run (600 + 600), or Claude Code
# cancels the hook mid-suite and the turn ends with no decision.
stop_timeout_sec="$(jq -r '.hooks.Stop[0].hooks[] | select(.command|test("verification_gate")) | .timeout // 0' "$HOOKS/hooks.json")"
[ "$stop_timeout_sec" -gt 1200 ] && ok "hooks.json Stop timeout (${stop_timeout_sec}s) exceeds lock wait + test timeout" || no "hooks.json Stop timeout ${stop_timeout_sec}s must exceed 1200s"
rm -rf "$O"

# ---- verification_gate test command: auto resolution, zero-test guard, Ruby pin ----
echo "verification_gate (test command):"
O="$(mktemp -d "${TMPDIR:-/tmp}/harness-hookout.XXXXXX")"
STUB="$O/bin"; mkdir -p "$STUB"
# Stub runners record what ran and print a real-looking summary, so no Ruby is needed.
cat > "$STUB/bundle" <<EOF
#!/usr/bin/env bash
echo "bundle \$*" >> "$O/ran"; echo "3 examples, 0 failures"
EOF
# Stub mise: `where` succeeds only for versions listed in $O/mise-installed, like the real one.
cat > "$STUB/mise" <<EOF
#!/usr/bin/env bash
if [ "\$1" = where ]; then grep -qx "\${2#ruby@}" "$O/mise-installed"; exit; fi
echo "mise \$*" >> "$O/mise"
while [ \$# -gt 0 ] && [ "\$1" != -- ]; do shift; done; shift; exec "\$@"
EOF
chmod +x "$STUB/bundle" "$STUB/mise"
echo 3.4.4 > "$O/mise-installed"
# rails_repo <rspec|minitest> <test_command> [bin/rails output] -> R: a Rails repo with an impl change
rails_repo() {
  committed_repo "$(vcfg "$2" '{"name":"rails"}')"
  echo 'gem "rails"' > "$R/Gemfile"
  if [ "$1" = rspec ]; then mkdir -p "$R/spec"; printf 'GEM\n  specs:\n    rspec-rails (7.1.1)\n' > "$R/Gemfile.lock"; fi
  mkdir -p "$R/bin"
  printf '#!/usr/bin/env bash\necho "bin/rails $*" >> "%s/ran"; echo "%s"\n' "$O" "${3:-2 runs, 2 assertions, 0 failures, 0 errors, 0 skips}" > "$R/bin/rails"
  chmod +x "$R/bin/rails"; : > "$O/ran"; : > "$O/mise"
}
ran() { cat "$O/ran"; }

rails_repo rspec auto; PATH="$STUB:$PATH" run_stop "$R" false
[ "$RC" = 0 ] && [ "$(ran)" = "bundle exec rspec" ] && ok "auto in an RSpec repo -> runs bundle exec rspec" || no "auto rspec: expected bundle exec rspec + exit 0, got '$(ran)', $RC: $OUT"
rm -rf "$R"

rails_repo minitest auto; PATH="$STUB:$PATH" run_stop "$R" false
[ "$RC" = 0 ] && [ "$(ran)" = "bin/rails test" ] && ok "auto in a Minitest repo -> runs bin/rails test" || no "auto minitest: expected bin/rails test + exit 0, got '$(ran)', $RC: $OUT"
rm -rf "$R"

# The beanlink case: an explicit command wins over auto, and when it finds no tests the gate blocks.
rails_repo rspec "bin/rails test" "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips"; PATH="$STUB:$PATH" run_stop "$R" false
[ "$(ran)" = "bin/rails test" ] && ok "explicit test_command wins over auto" || no "explicit: expected bin/rails test to run, got '$(ran)'"
[ "$RC" = 2 ] && [[ "$OUT" == *"UNVERIFIED — no tests ran"* ]] && ok "green run with 0 tests -> blocks as UNVERIFIED" || no "zero tests: expected exit 2 + UNVERIFIED, got $RC: $OUT"
touch "$R/.claude/.verification-warn"; PATH="$STUB:$PATH" run_stop "$R" false
[ "$RC" = 0 ] && [[ "$OUT" == *"no tests ran"* ]] && ok "0 tests + .verification-warn -> warns, does not block" || no "zero tests warn: expected exit 0 + message, got $RC: $OUT"
rm -rf "$R"

committed_repo "$(vcfg 'echo "0 examples, 0 failures"')"; run_stop "$R" false
[ "$RC" = 2 ] && ok "RSpec '0 examples' -> blocks" || no "0 examples: expected exit 2, got $RC"
rm -rf "$R"

committed_repo "$(vcfg 'echo "0 tests, 0 assertions, 0 failures, 0 errors, 0 skips"')"; run_stop "$R" false
[ "$RC" = 2 ] && ok "minitest-reporters '0 tests' -> blocks" || no "0 tests: expected exit 2, got $RC"
rm -rf "$R"

committed_repo "$(vcfg 'echo "Ran 0 tests in 0.001s"')"; run_stop "$R" false
[ "$RC" = 0 ] && ok "'Ran 0 tests in' (no comma) is not read as a summary" || no "Ran 0 tests: expected exit 0, got $RC: $OUT"
rm -rf "$R"

# Multi-step runners (bin/ci) can print an empty summary for one step; any real count is a pass.
committed_repo "$(vcfg 'echo "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips"; echo "12 examples, 0 failures"')"; run_stop "$R" false
[ "$RC" = 0 ] && ok "one zero summary beside a real one -> passes" || no "mixed summaries: expected exit 0, got $RC: $OUT"
rm -rf "$R"

committed_repo "$(vcfg 'echo "10 runs, 30 assertions, 0 failures, 0 errors, 0 skips"')"; run_stop "$R" false
[ "$RC" = 0 ] && ok "'10 runs' is not read as '0 runs'" || no "10 runs: expected exit 0, got $RC: $OUT"
rm -rf "$R"

rails_repo minitest auto; echo "ruby-3.4.4" > "$R/.ruby-version"; PATH="$STUB:$PATH" run_stop "$R" false
[ "$RC" = 0 ] && grep -q '^mise exec ruby@3.4.4 -- bash -c' "$O/mise" && [ "$(ran)" = "bin/rails test" ] \
  && ok ".ruby-version + mise -> runs under mise exec ruby@3.4.4" || no "ruby pin: expected mise exec ruby@3.4.4, got '$(cat "$O/mise")', ran '$(ran)', $RC: $OUT"
rm -rf "$R"

# mise for other tools but Ruby from rbenv: mise lacks the version, so it must not run (or install) it.
rails_repo minitest auto; echo "3.3.9" > "$R/.ruby-version"; PATH="$STUB:$PATH" run_stop "$R" false
[ "$RC" = 0 ] && [ ! -s "$O/mise" ] && [ "$(ran)" = "bin/rails test" ] \
  && ok "mise without that Ruby installed -> command runs unwrapped" || no "mise lacks ruby: expected no mise exec, got '$(cat "$O/mise")', ran '$(ran)', $RC: $OUT"
rm -rf "$R"

# auto follows the configured stack.name, not a fresh detection that could disagree with it.
# No Gemfile, bin/rails or config/application.rb, so detection says generic; stack.name still says rails.
committed_repo "$(vcfg auto '{"name":"rails"}')"; run_stop "$R" false
[[ "$OUT" == *"test_command failed: bin/rails test"* ]] && ok "auto uses stack.name even when detection wouldn't say rails" || no "auto by name: expected bin/rails test to be run, got $RC: $OUT"
rm -rf "$R"

committed_repo "$(vcfg auto '{"name":"generic"}')"; run_stop "$R" false
[ "$RC" = 2 ] && [[ "$OUT" == *"SETUP ERROR"*"no resolver"* ]] && ok "auto with no resolver for the stack -> blocks as SETUP ERROR, never skips" || no "auto unresolved: expected exit 2 + SETUP ERROR, got $RC: $OUT"
rm -rf "$R"

# A real summary more than 200 lines above an empty one must still count: the guard reads the whole log.
committed_repo "$(vcfg 'echo "240 runs, 900 assertions, 0 failures, 0 errors, 0 skips"; for i in $(seq 250); do echo step output; done; echo "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips"')"
run_stop "$R" false
[ "$RC" = 0 ] && ok "real summary beyond the 200-line tail -> still passes" || no "long log: expected exit 0, got $RC: $OUT"
rm -rf "$R"

# Without mise the command runs as written (PATH holds no mise; the function needs only tr).
out="$(PATH=/usr/bin:/bin bash -c '. "$1"; harness_wrap_ruby "$2" "bin/rails test"' _ "$HERE/../lib/harness_detect.sh" "$O")"
echo "3.4.4" > "$O/.ruby-version"
out2="$(PATH=/usr/bin:/bin bash -c '. "$1"; harness_wrap_ruby "$2" "bin/rails test"' _ "$HERE/../lib/harness_detect.sh" "$O")"
[ "$out" = "bin/rails test" ] && [ "$out2" = "bin/rails test" ] && ok "no mise on PATH -> command unchanged" || no "no mise: got '$out' / '$out2'"

# Doctor names the resolved command and flags an explicit Rails command that contradicts the repo.
rails_repo rspec "bin/rails test"
dout="$(CLAUDE_PROJECT_DIR="$R" bash "$HERE/harness_doctor.sh" 2>&1)"
[[ "$dout" == *"verification_gate runs: bin/rails test"* ]] && [[ "$dout" == *"suite runs with 'bundle exec rspec'"* ]] \
  && ok "doctor flags explicit bin/rails test in an RSpec repo" || no "doctor mismatch: expected the resolved command + mismatch note: $dout"
rm -rf "$R"
rails_repo rspec auto
dout="$(CLAUDE_PROJECT_DIR="$R" bash "$HERE/harness_doctor.sh" 2>&1)"
[[ "$dout" == *"verification_gate runs: bundle exec rspec (auto)"* ]] && [[ "$dout" != *"suite runs with"* ]] \
  && ok "doctor shows the auto-resolved command, no mismatch" || no "doctor auto: $dout"
rm -rf "$R"
committed_repo "$(vcfg auto '{"name":"generic"}')"
dout="$(CLAUDE_PROJECT_DIR="$R" bash "$HERE/harness_doctor.sh" 2>&1)"; drc=$?
[ "$drc" = 2 ] && [[ "$dout" == *"has no resolver"* ]] && ok "doctor fails on auto with no resolver" || no "doctor unresolved: expected exit 2 + no resolver, got $drc: $dout"
rm -rf "$R" "$O"

# ---- verification_gate review layer (opt-in via components.review_gate) ----
echo "verification_gate (review layer):"
VER="$HERE/review_verify.sh"
RVBASE='{"components":{"verification_gate":true,"review_gate":true},"stack":{"impl_dirs":["lib"],"ui_dirs":["app"],"operator_test_dir":"test/system","test_command":"true"}}'
setup_review_repo() { # sets globals R (committed base + impl change) and SHA (canonical diff sha)
  # NB: call directly, never as $(setup_review_repo) — command substitution would trap R in a subshell.
  R="$(mkrepo "$RVBASE")"; mkdir -p "$R/.claude/.review"
  git -C "$R" add -A >/dev/null 2>&1; git -C "$R" commit -qm base >/dev/null 2>&1
  mkdir -p "$R/lib"; printf 'x = 1\n' > "$R/lib/foo.rb"
  SHA="$(cd "$R" && bash "$VER" --emit-sha)"
}
# A review the harness recorded: the review, plus recorded_by naming a reviewer transcript with the hook's
# stamp beside it. review_record.sh writes this for real; these tests vary the artifact, so they stage both.
TXD="$(mktemp -d "${TMPDIR:-/tmp}/harness-tx.XXXXXX")" && TXD="$TXD/subagents" && mkdir -p "$TXD" \
  || { echo "test_hooks: cannot make a temp folder for reviewer transcripts" >&2; exit 1; }
reviewer_said() { # reviewer_said -> path of a new reviewer transcript
  local f; f="$(mktemp "$TXD/agent-XXXXXX")" && [ -n "$f" ] && mv "$f" "$f.jsonl" \
    || { echo "reviewer_said: mktemp failed in $TXD" >&2; return 1; }
  printf '%s' "$f.jsonl"
}
recorded() { # recorded <artifact-json> -> that artifact as review_record.sh would leave it, stamp included
  local t; t="$(reviewer_said)"
  jq -c --arg r "$(jq -cS '{verdict, findings} + (if has("criteria") then {criteria} else {} end)' <<< "$1")" \
    '{review: $r, diff_sha, base: (.base // "")}' <<< "$1" > "${t%.jsonl}.harness-stamps"
  jq -c --arg t "$t" '. + {recorded_by:{agent_type:"reviewer",transcript:$t}}' <<< "$1"
}
write_art() { recorded "$2" > "$1/.claude/.review/current.json"; }

# opt-in default OFF: review_gate absent + no artifact -> not enforced (allow)
R="$(mkrepo '{"components":{"verification_gate":true},"stack":{"impl_dirs":["lib"],"test_command":"true"}}')"; : > "$R/lib/foo.rb"
run_stop "$R" false
[ "$RC" = 0 ] && ok "review_gate off (default): not enforced -> stop allowed" || no "review off: expected 0, got $RC"
rm -rf "$R"

# review_gate on + valid pass artifact -> allow
setup_review_repo; write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[]}"
run_stop "$R" false
[ "$RC" = 0 ] && ok "review_gate on + valid pass artifact -> stop allowed" || no "review pass: expected 0, got $RC"
rm -rf "$R"

# review_gate on + no artifact -> block
setup_review_repo
run_stop "$R" false
[ "$RC" = 2 ] && ok "review_gate on + missing artifact -> blocks" || no "review missing: expected 2, got $RC"
rm -rf "$R"

# review_gate on + changes-requested -> the turn ends and the engineer sees each finding with its fix
setup_review_repo; write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"changes-requested\",\"findings\":[{\"file\":\"lib/foo.rb\",\"line\":1,\"severity\":\"critical\",\"category\":\"security\",\"summary\":\"bug\",\"failure_scenario\":\"crash\",\"suggested_fix\":\"scope the find to the user\"}]}"
stop_all "$R"
[ "$RC" = 0 ] && [[ "$MSG" == *"REVIEW ASKS FOR CHANGES"* ]] && [[ "$MSG" == *"1. [critical/security] lib/foo.rb:1 bug"* ]] && [[ "$MSG" == *"fix: scope the find to the user"* ]] \
  && ok "a review asking for changes stops the agent and shows the engineer each finding with its suggested fix" || no "review handoff: rc=$RC msg=$MSG"
rm -rf "$R"

# anti-fake: finding cites a line not in the diff -> invalid -> block
setup_review_repo; write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[{\"file\":\"lib/foo.rb\",\"line\":999,\"severity\":\"improvement\",\"summary\":\"x\",\"failure_scenario\":\"y\"}]}"
run_stop "$R" false
[ "$RC" = 2 ] && ok "review_gate on + finding cites non-diff line -> blocks (anti-fake)" || no "review antifake: expected 2, got $RC"
rm -rf "$R"

# review_gate on + missing review + .verification-warn -> downgrade (allow)
setup_review_repo
touch "$R/.claude/.verification-warn"
run_stop "$R" false
[ "$RC" = 0 ] && ok "review_gate + .verification-warn -> warn only (allow)" || no "review warn: expected 0, got $RC"
rm -rf "$R"

# ---- spec review: with a current story, the review gate also wants a per-criterion spec report ----
echo "verification_gate (spec review):"
spec_card() { # a 2-criterion card at $R/.claude/current-story.yaml
  cat > "$R/.claude/current-story.yaml" <<'YAML'
id: S1
title: Foo is set
budget: S
source: PRD 1
operator: admin
goal: an admin sees foo set to 1
business_rules: [{ id: BR1, predicate: foo is 1 }, { id: BR2, predicate: foo is shown }]
acceptance_criteria:
  - { given: a new app, when: it boots, then: foo is 1, covers: [BR1], outcome_type: rendered }
  - { given: a new app, when: an admin opens the page, then: they see foo, covers: [BR2], outcome_type: rendered }
out_of_scope: [changing foo]
YAML
}
spec_ready() { setup_review_repo; spec_card; write_art "$R" "{\"diff_sha\":\"$SHA\",\"base\":\"$(git -C "$R" rev-parse HEAD)\",\"verdict\":\"pass\",\"findings\":[]}"; }
write_spec() { recorded "$2" > "$1/.claude/.review/spec.json"; }
crit() { printf '{"index":%s,"status":"%s","evidence":"%s"}' "$1" "$2" "${3-lib/foo.rb:1}"; }
spec_json() { printf '{"diff_sha":"%s","base":"%s","verdict":"%s","findings":[],"criteria":[%s]}' "$SHA" "$(git -C "$R" rev-parse HEAD)" "$1" "$2"; }

spec_ready
run_stop "$R" false
[ "$RC" = 2 ] && grep -q "spec review" <<< "$OUT" && ok "a current story + no spec report -> blocks, naming the spec review" || no "spec missing: expected 2 naming spec review, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 met)")"
run_stop "$R" false
[ "$RC" = 0 ] && ok "every criterion met, with evidence -> stop allowed" || no "spec pass: expected 0, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json changes-requested "$(crit 0 met),$(crit 1 unmet '')")"
stop_all "$R"
[ "$RC" = 0 ] && [[ "$MSG" == *"criterion 1 unmet"* ]] && ok "an unmet criterion -> the engineer is shown it" || no "spec unmet: rc=$RC msg=$MSG"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met)")"
run_stop "$R" false
[ "$RC" = 2 ] && grep -q "criterion 1" <<< "$OUT" && ok "a criterion the report skipped -> blocks" || no "spec coverage: expected 2, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 unmet '')")"
run_stop "$R" false
[ "$RC" = 2 ] && ok "a 'pass' verdict over an unmet criterion -> blocks" || no "spec inconsistent: expected 2, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 met '')")"
run_stop "$R" false
[ "$RC" = 2 ] && grep -q "evidence" <<< "$OUT" && ok "a 'met' criterion without evidence -> blocks" || no "spec evidence: expected 2, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 met)")"; printf 'x = 2\n' > "$R/lib/foo.rb"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"; write_art "$R" "{\"diff_sha\":\"$SHA\",\"base\":\"$(git -C "$R" rev-parse HEAD)\",\"verdict\":\"pass\",\"findings\":[]}"
run_stop "$R" false
[ "$RC" = 2 ] && grep -q "stale" <<< "$OUT" && ok "a spec report older than the diff -> blocks as stale" || no "spec stale: expected 2, got $RC: $OUT"
LC_ALL=C run_stop "$R" false
[ "$RC" = 2 ] && grep -q "stale" <<< "$OUT" && ok "a stale spec report still blocks with no UTF-8 locale" || no "spec stale, LC_ALL=C: expected 2, got $RC: $OUT"
rm -rf "$R"

spec_ready; write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 met)")"; : > "$R/.claude/current-story.yaml"
stop_all "$R"
[ "$RC" = 2 ] && grep -q "spec check crashed" <<< "$OUT" && [ -z "$MSG" ] && ok "a spec check that crashes -> blocks, not shown as a finished review" || no "spec crash: rc=$RC msg=$MSG out=$OUT"
rm -rf "$R"

# ---- review_verify.sh direct (artifact freshness + citations) ----
echo "review_verify:"
verify() { VOUT="$(cd "$1" && bash "$VER" 2>&1)"; }   # verify <repo> -> exit code; VOUT = its message
finding() { printf '{"file":"%s","line":%s,"severity":"improvement","summary":"s","failure_scenario":"f"}' "$1" "$2"; }

# A large diff: grep -q matching early used to SIGPIPE the producer under pipefail and reject a valid citation.
setup_review_repo; seq 1 20000 | sed 's/^/n = /' > "$R/lib/big.rb"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"
write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[$(finding lib/big.rb 2)]}"
verify "$R"; rc=$?
[ "$rc" = 0 ] && ok "large diff: early changed-line citation validates (no SIGPIPE false reject)" || no "large diff: expected 0, got $rc"
rm -rf "$R"

# Committed-work repo: base has lib/old.rb; the reviewed change edits it, stages one new file, leaves one untracked.
setup_committed_repo() { # sets R, SHA, BASE (review stamped with base, nothing committed yet)
  R="$(mkrepo "$RVBASE")"; mkdir -p "$R/.claude/.review"
  seq 1 10 | sed 's/^/v = /' > "$R/lib/old.rb"
  git -C "$R" add -A; git -C "$R" commit -qm base
  sed -i.bak 's/^v = 9$/v = 90/' "$R/lib/old.rb"; rm -f "$R/lib/old.rb.bak"
  printf 'z = 1\n' > "$R/lib/zeta.rb"; git -C "$R" add lib/zeta.rb
  printf 'x = 1\n' > "$R/lib/alpha.rb"
  SHA="$(cd "$R" && bash "$VER" --emit-sha)"; BASE="$(cd "$R" && bash "$VER" --emit-base)"
  write_art "$R" "{\"base\":\"$BASE\",\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[$(finding lib/old.rb 9),$(finding lib/alpha.rb 1),$(finding lib/zeta.rb 1)]}"
}
commit_reviewed_work() { # two commits, so the reviewed diff spans a range
  git -C "$1" add lib/alpha.rb; git -C "$1" commit -qm one
  git -C "$1" add -A; git -C "$1" commit -qm two
}

setup_committed_repo
verify "$R"; rc=$?
[ "$rc" = 0 ] && ok "base-stamped review, uncommitted -> fresh" || no "base uncommitted: expected 0, got $rc"
commit_reviewed_work "$R"
verify "$R"; rc=$?
[ "$rc" = 0 ] && ok "base-stamped review, work committed in 2 commits -> fresh, findings still cite changed lines" || no "base committed: expected 0, got $rc"
printf 'y = 2\n' >> "$R/lib/alpha.rb"
verify "$R"; rc=$?
[ "$rc" = 3 ] && ok "committed review + uncommitted edit after -> stale (exit 3)" || no "base + uncommitted edit: expected 3, got $rc"
git -C "$R" commit -qam three
verify "$R"; rc=$?
[ "$rc" = 3 ] && ok "committed review + committed edit after -> stale (exit 3)" || no "base + committed edit: expected 3, got $rc"
rm -rf "$R"

# After the commit, a finding must still cite a changed hunk relative to base (line 1 is outside it).
setup_committed_repo
write_art "$R" "{\"base\":\"$BASE\",\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[$(finding lib/old.rb 1)]}"
commit_reviewed_work "$R"
verify "$R"; rc=$?
[ "$rc" = 2 ] && [[ "$VOUT" == *"lib/old.rb:1, which is not a changed line"* ]] \
  && ok "committed review: finding citing an unchanged line still rejected" || no "base antifake: expected 2 + citation error, got $rc: $VOUT"
rm -rf "$R"

# Rails sets git up to decrypt credentials in a diff; run 12's reviewers got the app's keys that way (rot13 stands in).
rot13() { tr 'A-Za-z' 'N-ZA-Mn-za-m'; }
decrypting_diffs() { # decrypting_diffs <repo> <path pattern>
  printf '%s diff=creds\n' "$2" > "$1/.gitattributes"
  git -C "$1" config diff.creds.textconv "tr 'A-Za-z' 'N-ZA-Mn-za-m' <"
}
setup_committed_repo
decrypting_diffs "$R" '*.enc'
echo 'api_key: oldsecret' | rot13 > "$R/lib/app.enc"; git -C "$R" add lib/app.enc .gitattributes; git -C "$R" commit -qm creds -- lib/app.enc .gitattributes
echo 'api_key: hunter' | rot13 > "$R/lib/app.enc"; echo 'api_key: swordfish' | rot13 > "$R/lib/new.enc"
git -C "$R" diff | grep -q hunter || no "the fixture doesn't decrypt in a plain git diff"
OUT="$(cd "$R" && bash "$VER" --emit-diff 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q '^+v = 90$' <<< "$OUT" && grep -q '^+x = 1$' <<< "$OUT" && grep -q '^+z = 1$' <<< "$OUT" \
  && ok "--emit-diff gives the reviewer edited, staged and untracked files" || no "--emit-diff: rc=$rc $OUT"
grep -q 'lib/app.enc' <<< "$OUT" && grep -q 'lib/new.enc' <<< "$OUT" && ! grep -qE 'hunter|oldsecret|swordfish' <<< "$OUT" \
  && ok "--emit-diff shows encrypted files changed, never decrypted" || no "--emit-diff on encrypted files: $OUT"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"
[ "$(cd "$R" && bash "$VER" --emit-diff | { command -v shasum >/dev/null && shasum -a 256 || sha256sum; } | cut -d' ' -f1)" = "$SHA" ] \
  && ok "the reviewer's diff is the one diff_sha pins" || no "--emit-diff doesn't hash to --emit-sha"
git -C "$R" config diff.creds.textconv false
[ "$(cd "$R" && bash "$VER" --emit-sha 2>&1)" = "$SHA" ] \
  && ok "a decrypt command that fails doesn't cut the reviewed diff short" || no "diff_sha depends on the decrypt command"
rm -rf "$R"

# A symbolic base moves with the branch, so it cannot pin a review: treated as legacy, stale once committed.
setup_committed_repo
write_art "$R" "{\"base\":\"HEAD\",\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[]}"
commit_reviewed_work "$R"
verify "$R"; rc=$?
[ "$rc" = 3 ] && [[ "$VOUT" == *stale* ]] && ok "symbolic base (HEAD) -> legacy check, stale after commit" || no "symbolic base: expected stale, got $rc: $VOUT"
rm -rf "$R"

# A base that is not a commit in this repo is invalid, never silently accepted.
setup_committed_repo
write_art "$R" "{\"base\":\"0000000000000000000000000000000000000000\",\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[]}"
verify "$R"; rc=$?
[ "$rc" = 2 ] && ok "unknown base commit -> rejected" || no "unknown base: expected 2, got $rc"
rm -rf "$R"

# Legacy artifact (no base): fresh while uncommitted, stale once committed — unchanged behavior.
setup_review_repo; write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[$(finding lib/foo.rb 1)]}"
verify "$R"; rc=$?
[ "$rc" = 0 ] && ok "legacy artifact (no base), uncommitted -> fresh" || no "legacy uncommitted: expected 0, got $rc"
git -C "$R" add -A; git -C "$R" commit -qm work
verify "$R"; rc=$?
[ "$rc" = 3 ] && ok "legacy artifact (no base), committed -> stale as before" || no "legacy committed: expected 3, got $rc"
rm -rf "$R"

# ---- review_record.sh (SubagentStop): the harness, not the implementer, writes the review ----
echo "review_record:"
rec() { # rec <repo> <reviewer's final message> [agent_type] -> runs the hook as SubagentStop
  local t; t="$(reviewer_said)"
  CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/review_record.sh" <<< "$(jq -nc --arg m "$2" --arg t "$t" --arg a "${3:-dhh-code-reviewer}" \
    '{hook_event_name:"SubagentStop",agent_type:$a,agent_id:"a1",agent_transcript_path:$t,last_assistant_message:$m}')"
}
crit_finding() { printf '{"file":"lib/foo.rb","line":1,"severity":"critical","category":"c","summary":"bug","failure_scenario":"crash"}'; }

setup_review_repo; rec "$R" "{\"verdict\":\"pass\",\"findings\":[$(finding lib/foo.rb 1)]}"
verify "$R"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .recorded_by.agent_type "$R/.claude/.review/current.json")" = dhh-code-reviewer ] \
  && ok "a reviewer finishing with its findings JSON gets its review recorded, and the gate accepts it" || no "recorded review: rc=$rc $VOUT"
rm -rf "$R"

setup_review_repo; rec "$R" "$(printf 'Review done.\n```json\n{"verdict":"pass","findings":[]}\n```\n')"
verify "$R"; rc=$?
[ "$rc" = 0 ] && ok "a review wrapped in a json fence and a sentence is still recorded" || no "fenced review: rc=$rc $VOUT"
rm -rf "$R"

setup_review_repo; rec "$R" "All tests pass and the docs are updated." general-purpose
[ ! -e "$R/.claude/.review/current.json" ] && ok "a subagent that returns no review leaves nothing behind" || no "non-review message was recorded"
rm -rf "$R"

# Run 4, 2026-12-22: the reviewer ended on a progress note and gave its verdict only through SubagentHandback.
handback_rec() { # handback_rec <repo> <handback message>
  local t; t="$(reviewer_said)"
  jq -nc --arg m "$2" '{type:"assistant",message:{content:[{type:"tool_use",name:"SubagentHandback",input:{message:$m}}]}}' > "$t"
  CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/review_record.sh" <<< "$(jq -nc --arg t "$t" \
    '{hook_event_name:"SubagentStop",agent_type:"general-purpose",agent_id:"a1",agent_transcript_path:$t,last_assistant_message:"Guardrails are loaded."}')"
}
setup_review_repo; handback_rec "$R" "{\"verdict\":\"changes-requested\",\"findings\":[$(crit_finding)]}"
verify "$R"; rc=$?
[ "$rc" = 1 ] && [ "$(jq -r .verdict "$R/.claude/.review/current.json")" = changes-requested ] \
  && ok "a review handed back through SubagentHandback after a progress note is recorded, verdict intact" || no "handback review: rc=$rc $VOUT"
rm -rf "$R"
setup_review_repo; handback_rec "$R" "Done, nothing to report."
[ ! -e "$R/.claude/.review/current.json" ] && ok "a handback with no review in it records nothing" || no "non-review handback was recorded"
rm -rf "$R"

# ---- status line ----
echo "statusline:"
SL="$HOOKS/../tools/statusline.sh"
sl() { jq -nc --arg d "$1" '{workspace:{project_dir:$d},cwd:$d}' | bash "$SL"; }
setup_review_repo; touch "$R/.claude/.verification-warn"
OUT="$(sl "$R")"
grep -q "verification warns" <<< "$OUT" && grep -q "review: none yet" <<< "$OUT" && ok "the status line shows warn mode and that no review is recorded" || no "statusline: $OUT"
rec "$R" '{"verdict":"pass","findings":[]}'
OUT="$(sl "$R")"; grep -q "review: passed" <<< "$OUT" && ok "after a recorded passing review it shows passed" || no "statusline pass: $OUT"
printf 'x = 2\n' > "$R/lib/foo.rb"
OUT="$(sl "$R")"; grep -q "review: stale" <<< "$OUT" && ok "an edit after the review shows it stale" || no "statusline stale: $OUT"
rm -rf "$R"
NR="$(mktemp -d "${TMPDIR:-/tmp}/harness-slnone.XXXXXX")"
OUT="$(sl "$NR")"; grep -q "not set up here" <<< "$OUT" && ok "outside a harness repo the status line says it isn't set up" || no "statusline outside: $OUT"
rm -rf "$NR"

SS="$HOOKS/../tools/statusline_setup.sh"
SR="$(mkrepo '{"components":{"verification_gate":true}}')"; SC="$(mktemp -d "${TMPDIR:-/tmp}/harness-slcfg.XXXXXX")"
ss() { CLAUDE_CONFIG_DIR="$SC" CLAUDE_PROJECT_DIR="$SR" bash "$SS" "$1"; }
ss --check > /dev/null; rc=$?
[ "$rc" = 0 ] && ok "setup --check finds no status line in a fresh repo" || no "setup --check: rc=$rc"
ss --apply > /dev/null
jq -e '.statusLine.type == "command"' "$SR/.claude/settings.local.json" > /dev/null && [ -x "$SC/harness/statusline.sh" ] &&
  git -C "$SR" check-ignore -q .claude/settings.local.json && ok "setup --apply writes the status line to settings.local.json and keeps that file out of git" || no "setup --apply: $(cat "$SR/.claude/settings.local.json" 2>&1)"
mkdir -p "$SC/plugins"; jq -n --arg p "$(cd "$HOOKS/.." && pwd)" '{plugins:{"harness@harness":[{scope:"user",installPath:$p}]}}' > "$SC/plugins/installed_plugins.json"
OUT="$(jq -nc --arg d "$SR" '{workspace:{project_dir:$d}}' | CLAUDE_CONFIG_DIR="$SC" bash "$SC/harness/statusline.sh")"
grep -q "^harness .* verification blocks" <<< "$OUT" && ok "the setup wrapper finds the installed harness and prints its status line" || no "wrapper: $OUT"
ss --apply > /dev/null; rc=$?
[ "$rc" = 1 ] && ok "a second --apply leaves the existing status line alone" || no "second apply: rc=$rc"
rm -f "$SR/.claude/settings.local.json"; printf '{"statusLine":{"type":"command","command":"mine"}}' > "$SC/settings.json"
ss --apply > /dev/null; rc=$?
[ "$rc" = 1 ] && [ ! -e "$SR/.claude/settings.local.json" ] && ok "an engineer's own status line in user settings is never replaced" || no "replaced user statusline: rc=$rc"
rm -rf "$SR" "$SC"

R="$(mkrepo '{"components":{"verification_gate":true},"stack":{"impl_dirs":["lib"],"test_command":"true"}}')"; : > "$R/lib/foo.rb"
rec "$R" '{"verdict":"pass","findings":[]}'
[ ! -e "$R/.claude/.review/current.json" ] && ok "with review_gate off the hook records nothing" || no "recorded with review_gate off"
rm -rf "$R"

setup_review_repo; spec_card
rec "$R" '{"verdict":"pass","findings":[]}'
rec "$R" "{\"verdict\":\"pass\",\"findings\":[],\"criteria\":[$(crit 0 met),$(crit 1 met)]}" general-purpose
run_stop "$R" false
[ "$RC" = 0 ] && ! jq -e 'has("criteria")' "$R/.claude/.review/current.json" >/dev/null \
  && ok "the spec reviewer's report goes to spec.json, the code review stays in current.json, and the stop is allowed" || no "spec recording: rc=$RC $OUT"
rm -rf "$R"

setup_review_repo; rec "$R" "{\"verdict\":\"changes-requested\",\"findings\":[$(crit_finding)]}"
verify "$R"; rc1=$?
rec "$R" '{"verdict":"pass","findings":[]}'
verify "$R"; rc2=$?
[ "$rc1" = 1 ] && [ "$rc2" = 0 ] && ok "a second round from the same reviewer (SendMessage) replaces the first" || no "second round: rc1=$rc1 rc2=$rc2"
rm -rf "$R"

setup_review_repo; rec "$R" '{"verdict":"pass","findings":[]}'; printf 'x = 2\n' > "$R/lib/foo.rb"
verify "$R"; rc=$?
[ "$rc" = 3 ] && [[ "$VOUT" == *stale* ]] && ok "an edit after the recorded review still makes it stale" || no "recorded then edited: rc=$rc $VOUT"
rm -rf "$R"

# Run A, 2026-12-18: the implementer wrote the artifact itself with a script, findings in its own words.
setup_review_repo
printf '{"diff_sha":"%s","base":"%s","verdict":"pass","findings":[]}' "$SHA" "$(git -C "$R" rev-parse HEAD)" > "$R/.claude/.review/current.json"
verify "$R"; rc=$?
[ "$rc" = 2 ] && [[ "$VOUT" == *"not a reviewer's own report"* ]] \
  && ok "an artifact the implementer wrote, with a fresh diff_sha, is refused" || no "hand-written artifact: rc=$rc $VOUT"
rm -rf "$R"

setup_review_repo; rec "$R" "{\"verdict\":\"changes-requested\",\"findings\":[$(crit_finding)]}"
jq '.verdict = "pass" | .findings[0].severity = "improvement"' "$R/.claude/.review/current.json" > "$R/x" && mv "$R/x" "$R/.claude/.review/current.json"
verify "$R"; rc=$?
[ "$rc" = 2 ] && [[ "$VOUT" == *"stamped when the reviewer finished"* ]] \
  && ok "a recorded review edited to soften the verdict is refused" || no "softened review: rc=$rc $VOUT"
rm -rf "$R"

setup_review_repo; rec "$R" "{\"verdict\":\"pass\",\"findings\":[$(finding lib/foo.rb 1)]}"; printf 'x = 2\n' > "$R/lib/foo.rb"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"
jq --arg s "$SHA" '.diff_sha = $s' "$R/.claude/.review/current.json" > "$R/x" && mv "$R/x" "$R/.claude/.review/current.json"
verify "$R"; rc=$?
[ "$rc" = 2 ] && [[ "$VOUT" == *"stamped when the reviewer finished"* ]] \
  && ok "the reviewer's exact words re-stamped onto a newer diff are refused" || no "re-stamped review: rc=$rc $VOUT"
rm -rf "$R"

setup_review_repo; rec "$R" '{"verdict":"pass","findings":[]}'
jq '.recorded_by.transcript = "/tmp/review.jsonl"' "$R/.claude/.review/current.json" > "$R/x" && mv "$R/x" "$R/.claude/.review/current.json"
verify "$R"; rc=$?
[ "$rc" = 2 ] && [[ "$VOUT" == *"not a subagent transcript"* ]] && ok "recorded_by pointing outside a subagent transcript is refused" || no "bad transcript path: rc=$rc $VOUT"
rm -rf "$R"

# ---- after a review asks for changes: the engineer is in the loop ----
echo "review handoff:"
CR="{\"verdict\":\"changes-requested\",\"findings\":[$(crit_finding)]}"

setup_review_repo; rec "$R" "$CR"
stop_all "$R"
OUT="$(TMPDIR="${TMPDIR:-/tmp}" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< "$(jq -nc --arg d "$R" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"git commit -am x"},cwd:$d}')")"
[ "$RC" = 0 ] && [ "$(jq -r '.hookSpecificOutput.permissionDecision // ""' <<< "$OUT" 2>/dev/null)" = deny ] \
  && ok "while findings are open the commit is refused, so auto mode can't ship them" || no "commit with open findings: rc=$RC out=$OUT"
printf 'x = 2\n' > "$R/lib/foo.rb"
stop_all "$R"
[ "$RC" = 2 ] && [[ "$OUT" == *stale* ]] && [ -z "$MSG" ] && ok "after the engineer's chosen fix, the old review is stale and the agent must re-review" || no "fix then stale: rc=$RC msg=$MSG"
rec "$R" '{"verdict":"pass","findings":[]}'
stop_all "$R"
[ "$RC" = 0 ] && [ -z "$MSG" ] && ok "a fresh passing review lets the turn end quietly" || no "re-review pass: rc=$RC msg=$MSG"
rm -rf "$R"

# ---- large change: once per base, the agent is sent back to propose a split and ask the engineer ----
echo "verification_gate (large change):"
many_files() { local i; for i in $(seq 1 "$2"); do printf 'x = %s\n' "$i" > "$1/lib/${3:-f}$i.rb"; done; } # many_files <repo> <n> [prefix]
R="$(mkrepo "$(printf "$VBASE" "true")")"; git -C "$R" add -A; git -C "$R" commit -qm base
many_files "$R" 21
stop_all "$R"
[ "$RC" = 2 ] && [[ "$OUT" == *"LARGE CHANGE — 21 files and 21 lines"* ]] && [[ "$OUT" == *"split as proposed, or continue as one change?"* ]] && [[ "$OUT" == *"its own PR or as its own commit in one PR"* ]] \
  && ok "21 changed files -> the agent is sent back to propose a split and ask the engineer" || no "split ask: rc=$RC out=$OUT"
stop_all "$R"
[ "$RC" = 0 ] && [[ "$OUT" != *"LARGE CHANGE"* ]] && ok "it asks once per base; after the engineer answers, the turn ends" || no "split repeat: rc=$RC out=$OUT"
git -C "$R" add -A; git -C "$R" commit -qm part1; many_files "$R" 22 g
stop_all "$R"
[ "$RC" = 2 ] && [[ "$OUT" == *"LARGE CHANGE"* ]] && ok "after a commit, a new large change is asked about again" || no "split after commit: rc=$RC out=$OUT"
rm -rf "$R"

R="$(mkrepo "$(printf "$VBASE" "true")")"; touch "$R/.claude/.verification-warn"; git -C "$R" add -A; git -C "$R" commit -qm base
many_files "$R" 21
stop_all "$R"
[ "$RC" = 2 ] && [[ "$OUT" == *"LARGE CHANGE"* ]] && ok "warn mode still asks: it is a question, not a guard" || no "split ask in warn mode: rc=$RC out=$OUT"
rm -rf "$R"

R="$(mkrepo "$(printf "$VBASE" "false")")"; git -C "$R" add -A; git -C "$R" commit -qm base
many_files "$R" 21
stop_all "$R"
[ "$RC" = 2 ] && [[ "$OUT" == *"test_command failed"* ]] && [[ "$OUT" != *"LARGE CHANGE"* ]] \
  && ok "failing tests come first; the split question waits for a green run" || no "split vs red tests: rc=$RC out=$OUT"
rm -rf "$R"

R="$(mkrepo "$(printf "$VBASE" "true")")"; git -C "$R" add -A; git -C "$R" commit -qm base
many_files "$R" 20
stop_all "$R"
[ "$RC" = 0 ] && [[ "$OUT" != *"LARGE CHANGE"* ]] && ok "20 small files is under the threshold -> no question" || no "under threshold: rc=$RC out=$OUT"
rm -rf "$R"

R="$(mkrepo "$(printf "$VBASE" "true")")"; git -C "$R" add -A; git -C "$R" commit -qm base
seq 1 401 > "$R/lib/big.rb"
stop_all "$R"
[[ "$OUT" == *"1 file and 401 lines"* ]] && ok "one file of 401 lines passes the line threshold -> question" || no "line threshold: out=$OUT"
rm -rf "$R"

# ---- skill_nudge (SessionStart) ----
echo "skill_nudge:"
NUDGE_OUT="$(CLAUDE_PROJECT_DIR="${TMPDIR:-/tmp}" bash "$HOOKS/skill_nudge.sh" </dev/null)"
[ "$(jq -s length <<< "$NUDGE_OUT" 2>/dev/null)" = 1 ] && ok "nudge stdout is exactly one JSON object" || no "nudge stdout is not a single JSON object: $NUDGE_OUT"
jq -e 'has("systemMessage") | not' <<< "$NUDGE_OUT" >/dev/null 2>&1 && ok "nudge stays model-only (no systemMessage)" || no "nudge leaks to the operator: $NUDGE_OUT"
NUDGE="$(jq -r '.hookSpecificOutput.additionalContext' <<< "$NUDGE_OUT" 2>/dev/null)"
# Every guardrails playbook needs its trigger in the nudge; a new playbook fails here until added.
declare -A TRIGGER=([CODE]="first file edit" [DEBUG]="failed command" [VERIFY]="before claiming" [TRAPS]="language trap"
                    [RUNTIME]="code path live" [MECHANISM]="external system" [PRECEDENT]="existing code as the pattern"
                    [SCOPE]="beyond the ask" [SECURITY]="security-sensitive code"
                    [GUIDE]="while the engineer leads")
for f in "$HERE/../skills/guardrails/references/"*.md; do
  p="$(basename "$f" .md)"
  if [ -z "${TRIGGER[$p]:-}" ]; then no "nudge: playbook $p has no trigger mapped — add it to skill_nudge.sh and this test"
  elif grep -qF "${TRIGGER[$p]}" <<< "$NUDGE"; then ok "nudge mentions the $p trigger"
  else no "nudge lacks the $p trigger ('${TRIGGER[$p]}')"; fi
done
for s in operator-tests rca voice; do
  grep -q "• $s " <<< "$NUDGE" && ok "nudge names the $s skill" || no "nudge lacks the $s skill"
done
grep -qF "QA report" <<< "$NUDGE" && grep -qF "## The QA report" "$HOOKS/../skills/operator-tests/SKILL.md" \
  && grep -q '^- V14\. ' "$HOOKS/../skills/guardrails/references/VERIFY.md" \
  && ok "a finished operator-facing feature still triggers the QA report (nudge, operator-tests, VERIFY V14)" \
  || no "the QA report duty was dropped: features can be called done with no QA report"

# ---- session_start_banner (SessionStart) ----
echo "session_start_banner:"
R="$(mkrepo '{"components":{"session_banner":true},"stack":{"name":"rails"}}')"
OUT="$(CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/session_start_banner.sh")"
jq -e . <<< "$OUT" >/dev/null 2>&1 && [ "$(jq -s length <<< "$OUT")" = 1 ] \
  && ok "stdout is exactly one JSON object, so Claude Code parses it" \
  || no "banner stdout is not a single JSON object (Claude Code shows it raw to the model only): $OUT"
jq -e '.systemMessage | test("HARNESS CHECK") and test("stack: rails")' <<< "$OUT" >/dev/null 2>&1 \
  && ok "the operator sees the banner as a systemMessage naming the stack" \
  || no "operator never sees the banner — no systemMessage with HARNESS CHECK + stack: $OUT"
jq -e '.hookSpecificOutput.hookEventName == "SessionStart" and (.hookSpecificOutput.additionalContext | test("HARNESS CHECK"))' <<< "$OUT" >/dev/null 2>&1 \
  && ok "the model still gets the banner as SessionStart additionalContext" \
  || no "model context lost the banner: $OUT"
V="$(jq -r .version "$HOOKS/../.claude-plugin/plugin.json")"
jq -e --arg v "$V" '.systemMessage | contains("version          : " + $v)' <<< "$OUT" >/dev/null 2>&1 \
  && ok "the banner shows the loaded harness version ($V)" \
  || no "banner doesn't show version $V: $OUT"
printf '{"components":{"session_banner":false}}' > "$R/.claude/harness.json"
OUT="$(CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/session_start_banner.sh")"; RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && ok "components.session_banner:false prints nothing" || no "banner shown while disabled (rc=$RC): $OUT"
rm -rf "$R"
banner() { CLAUDE_CONFIG_DIR="$NOCFG" CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/session_start_banner.sh" | jq -r .systemMessage; }
NOCFG="$(mktemp -d "${TMPDIR:-/tmp}/harness-nocfg.XXXXXX")"
R="$(mkrepo '{"components":{"verification_gate":true,"review_gate":true,"pipeline_gate":true},"stack":{"name":"rails"}}')"
B="$(banner "$R")"
[[ "$B" == *"global CLAUDE.md : none (optional"* ]] && [[ "$B" != *MISSING* ]] && ok "no global CLAUDE.md is reported as optional, not MISSING" || no "missing global file still alarms: $B"
[[ "$B" == *"gates            : verification blocks, commit blocks, review blocks, pipeline warns"* ]] && ok "the banner says which gates block and which only warn" || no "gate modes wrong: $B"
touch "$R/.claude/.verification-warn" "$R/.claude/.pipeline-block"
B="$(banner "$R")"
[[ "$B" == *"verification warns, commit warns, review warns, pipeline blocks"* ]] && ok "the warn and block marker files flip the modes the banner shows" || no "gate modes ignore marker files: $B"
printf '{"components":{"verification_gate":false}}' > "$R/.claude/harness.json"
[[ "$(banner "$R")" == *"gates            : none on"* ]] && ok "with no gate on, the banner says so" || no "no-gate banner wrong: $(banner "$R")"
rm -rf "$R" "$NOCFG"

# ---- harness_bootstrap (SessionStart) ----
echo "harness_bootstrap:"
R="$(mkrepo '{}')"; rm -f "$R/.claude/harness.json"
OUT="$(CLAUDE_PROJECT_DIR="$R" env -u HARNESS_NO_AUTOBOOTSTRAP bash "$HOOKS/harness_bootstrap.sh")"
[ "$(jq -s length <<< "$OUT" 2>/dev/null)" = 1 ] && ok "bootstrap stdout is exactly one JSON object" || no "bootstrap stdout is not a single JSON object: $OUT"
jq -e '(.systemMessage | test("AUTO-BOOTSTRAP")) and (.hookSpecificOutput.additionalContext | test("AUTO-BOOTSTRAP"))' <<< "$OUT" >/dev/null 2>&1 \
  && ok "the operator is told a harness.json was written for them" || no "bootstrap notice never reaches the operator: $OUT"
[ -f "$R/.claude/harness.json" ] && ok "bootstrap wrote .claude/harness.json" || no "bootstrap wrote no config"
OUT="$(CLAUDE_PROJECT_DIR="$R" env -u HARNESS_NO_AUTOBOOTSTRAP bash "$HOOKS/harness_bootstrap.sh")"
[ -z "$OUT" ] && ok "bootstrap is silent once a config exists" || no "bootstrap spoke over an existing config: $OUT"
mkdir -p "$R/.claude/.review"
for f in current-story.yaml .small-fix .pipeline-block .verification-warn .review/current.json; do : > "$R/.claude/$f"; done
st="$(git -C "$R" status --porcelain --untracked-files=all)"
grep -qE 'current-story|small-fix|pipeline-block|verification-warn|\.review/' <<< "$st" && no "markers still show in git status: $st" ||
  ok "session markers don't show in git status, so a clean-tree check (gh-signoff) passes"
grep -q '.claude/harness.json' <<< "$st" && ok "harness.json still shows, so it can be committed" || no "harness.json hidden from git status"
ex="$R/.git/info/exclude"
[ "$(grep -cxF '/.claude/current-story.yaml' "$ex")" = 1 ] && [ "$(grep -cxF '# harness session markers' "$ex")" = 1 ] &&
  ok "running again adds nothing twice to .git/info/exclude" || no "exclude lines duplicated: $(cat "$ex")"
git -C "$R" add -f .claude/.pipeline-block && git -C "$R" commit -qm "share block" && printf 'x\n' > "$R/.claude/.pipeline-block"
grep -q 'pipeline-block' <<< "$(git -C "$R" status --porcelain)" && ok "a marker a team committed stays tracked" || no "committed marker's change hidden"
R2="$(mkrepo '{}')"
CLAUDE_PROJECT_DIR="$R2" HARNESS_NO_AUTOBOOTSTRAP=1 bash "$HOOKS/harness_bootstrap.sh" > /dev/null
grep -qxF '/.claude/.small-fix' "$R2/.git/info/exclude" && [ -f "$R2/.claude/harness.json" ] &&
  ok "HARNESS_NO_AUTOBOOTSTRAP=1 still keeps markers out of git status" || no "opt-out skipped the excludes"
git -C "$R2" commit -q --allow-empty -m init; WT2="${R2}-wt"; git -C "$R2" worktree add -q "$WT2" 2>/dev/null
CLAUDE_PROJECT_DIR="$WT2" bash "$HOOKS/harness_bootstrap.sh" > /dev/null; mkdir -p "$WT2/.claude"; : > "$WT2/.claude/.small-fix"
grep -q 'small-fix' <<< "$(git -C "$WT2" status --porcelain --untracked-files=all)" && no "marker shows in a worktree" ||
  ok "in a worktree, the excludes go to the shared git dir and hide the markers"
git -C "$R2" worktree remove --force "$WT2" 2>/dev/null; rm -rf "$WT2" "$R2"
rm -rf "$R"

# ---- context_warning (UserPromptSubmit) ----
echo "context_warning:"
R="$(mkrepo '{"components":{}}')"
CW_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-cwtest.XXXXXX")"
T="$R/transcript.jsonl"
usage() { # usage <main-thread tokens> [sidechain tokens] -> appends assistant entries to $T
  printf '{"type":"user","message":{"content":"hi"}}\n' >> "$T"
  printf '{"type":"assistant","isSidechain":false,"message":{"usage":{"input_tokens":2,"cache_creation_input_tokens":1000,"cache_read_input_tokens":%s}}}\n' "$(($1 - 1002))" >> "$T"
  [ -n "${2:-}" ] && printf '{"type":"assistant","isSidechain":true,"message":{"usage":{"input_tokens":%s}}}\n' "$2" >> "$T"
  return 0
}
run_cw() { # run_cw [session] -> hook stdout, stderr in $CW_TMP/err ($CW_STEPS = HARNESS_CONTEXT_STEPS, empty = unset)
  local w=(env -u HARNESS_CONTEXT_STEPS); [ -n "${CW_STEPS:-}" ] && w=(env HARNESS_CONTEXT_STEPS="$CW_STEPS")
  TMPDIR="$CW_TMP" CLAUDE_PROJECT_DIR="$R" "${w[@]}" bash "$HOOKS/context_warning.sh" 2>"$CW_TMP/err" <<EOF
{"session_id":"${1:-s1}","transcript_path":"$T","prompt":"next"}
EOF
}
fresh() { T="$R/transcript-$1.jsonl"; : > "$T"; } # fresh <name> -> start a new transcript

# No override: steps at 100K/150K/250K tokens.
usage 60000
[ -z "$(run_cw)" ] && ok "default steps: no warning at 60K" || no "warned at 60K on the default steps"
usage 99000
[ -z "$(run_cw)" ] && ok "user sees nothing under 100K" || no "warned under 100K"

usage 104000
OUT="$(run_cw)"
if jq -e '.systemMessage and .hookSpecificOutput.hookEventName == "UserPromptSubmit" and .hookSpecificOutput.additionalContext' <<< "$OUT" >/dev/null 2>&1; then
  ok "at 104K the user gets one JSON object with a systemMessage and model context"
else no "104K warning is not a single valid JSON object: $OUT"; fi
grep -q "crossed 100K" <<< "$OUT" && grep -q "Context is at 104K tokens" <<< "$OUT" && ok "warning names the size in tokens and the step crossed" || no "104K warning wording wrong: $OUT"
grep -q "not an instruction to stop" <<< "$OUT" && ok "model context says it is not an instruction to stop" || no "model context still mandates stopping: $OUT"
! grep -q "/session-" <<< "$OUT" && grep -q "/clear" <<< "$OUT" && ok "the warning names only built-in commands (/clear), none the plugin doesn't ship" || no "warning names a command the plugin doesn't ship: $OUT"
[ -z "$(run_cw)" ] && ok "the 100K step warns only once" || no "100K step warned twice"

usage 110000 999999
[ -z "$(run_cw)" ] && ok "a larger subagent call does not warn" || no "sidechain usage counted"
usage 155000
grep -q "crossed 150K" <<< "$(run_cw)" && ok "warns again at 150K" || no "150K step missing"
usage 260000
grep -q "crossed 250K" <<< "$(run_cw)" && ok "warns again at 250K" || no "250K step missing"
usage 800000
[ -z "$(run_cw)" ] && ok "no step past 250K, so no repeat warning" || no "warned past the last step"

usage 90000
[ -z "$(run_cw)" ] && ok "after /compact drops context, no warning" || no "warned after context dropped"
usage 105000
grep -q "crossed 100K" <<< "$(run_cw)" && ok "the 100K step re-arms after context drops" || no "100K step did not re-arm"

grep -q "crossed 100K" <<< "$(run_cw other)" && ok "a new session (after /clear) gets its own steps" || no "new session did not warn at 100K"

# Overrides: harness.json context_warning.steps, and HARNESS_CONTEXT_STEPS over it.
fresh cfg; usage 85000
printf '{"components":{},"context_warning":{"steps":[200000,80000]}}' > "$R/.claude/harness.json"
grep -q "crossed 80K" <<< "$(run_cw c2)" && ok "context_warning.steps [200000,80000]: warns at 80K, order ignored" || no "config steps not honored"
CW_STEPS=500000
[ -z "$(run_cw c3)" ] && ok "HARNESS_CONTEXT_STEPS overrides context_warning.steps" || no "env steps did not override config"
CW_STEPS="300000, 50000"
grep -q "crossed 50K" <<< "$(run_cw c4)" && ok "HARNESS_CONTEXT_STEPS takes a comma list with spaces" || no "env comma list not parsed"
CW_STEPS=""

fresh bad; usage 104000
printf '{"components":{},"context_warning":{"steps":"lots"}}' > "$R/.claude/harness.json"
OUT="$(run_cw c5)"
grep -q "crossed 100K" <<< "$OUT" && [ ! -s "$CW_TMP/err" ] && ok "non-array config steps fall back to the defaults" || no "bad config steps broke the fallback: err=$(cat "$CW_TMP/err") out=$OUT"
printf '{"components":{},"context_warning":{"steps":["0200000","x"]}}' > "$R/.claude/harness.json"
OUT="$(run_cw c6)"
grep -q "crossed 100K" <<< "$OUT" && [ ! -s "$CW_TMP/err" ] && ok "zero-padded and non-numeric config steps are dropped quietly" || no "config steps 0200000/x not handled: err=$(cat "$CW_TMP/err") out=$OUT"
printf '{"components":{}}' > "$R/.claude/harness.json"
n=0
for CW_STEPS in 08 0200000 12345678901234567890 ,,; do
  n=$((n+1)); OUT="$(run_cw "e$n")"; rc=$?
  [ "$rc" = 0 ] && [ ! -s "$CW_TMP/err" ] && grep -q "crossed 100K" <<< "$OUT" \
    && ok "HARNESS_CONTEXT_STEPS=$CW_STEPS is ignored: exit 0, no stderr, default steps" \
    || no "HARNESS_CONTEXT_STEPS=$CW_STEPS: rc=$rc err=$(cat "$CW_TMP/err") out=$OUT"
done
CW_STEPS=""

printf '{"components":{"context_warning":false}}' > "$R/.claude/harness.json"
[ -z "$(run_cw fresh)" ] && ok "components.context_warning:false silences it" || no "toggle off still warned"
printf '{"components":{}}' > "$R/.claude/harness.json"

# A story budget turns the warning at its step into a stop-and-report.
fresh budget; usage 104000
printf 'id: B1\nbudget: S\n' > "$R/.claude/current-story.yaml"
OUT="$(run_cw b1)"
grep -q "reaches the budget (S)" <<< "$OUT" && grep -q "Stop at the next safe point" <<< "$OUT" \
  && ok "budget S: the first step tells the model to stop and report" || no "budget S did not stop at 100K: $OUT"
printf 'id: B1\nbudget: "M"\n' > "$R/.claude/current-story.yaml"
OUT="$(run_cw b2)"
grep -q "not an instruction to stop" <<< "$OUT" && ok "budget M: the first step is still only information" || no "budget M stopped at 100K: $OUT"
usage 155000
grep -q "reaches the budget (M)" <<< "$(run_cw b2)" && ok "budget M: the second step stops" || no "budget M did not stop at 150K"
printf 'id: B1\nbudget: XL\n' > "$R/.claude/current-story.yaml"
grep -q "not an instruction to stop" <<< "$(run_cw b3)" && ok "an unknown budget value is ignored" || no "unknown budget changed the warning"
rm -f "$R/.claude/current-story.yaml"

OUT="$(TMPDIR="$CW_TMP" CLAUDE_PROJECT_DIR="$R" env -u HARNESS_CONTEXT_STEPS bash "$HOOKS/context_warning.sh" <<< '{"session_id":"x","transcript_path":"/nonexistent"}')"; rc=$?
[ "$rc" = 0 ] && [ -z "$OUT" ] && ok "a missing transcript exits 0 silently" || no "missing transcript: rc=$rc out=$OUT"
rm -rf "$R" "$CW_TMP"

# ---- guardrails_gate (PreToolUse) ----
echo "guardrails_gate:"
R="$(mkrepo '{"components":{}}')"
GG_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-ggtest.XXXXXX")"
T="$R/transcript.jsonl"; : > "$T"
run_gg() { # run_gg <session> <tool> <tool_input json> [agent_id] -> hook stdout
  TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/guardrails_gate.sh" <<< \
    "$(jq -nc --arg s "$1" --arg t "$2" --argjson i "$3" --arg a "${4:-}" --arg p "$T" '{session_id:$s,agent_id:$a,tool_name:$t,tool_input:$i,transcript_path:$p}')"
}
denied() { [ "$(jq -r '.hookSpecificOutput.permissionDecision // "none"' <<< "$1" 2>/dev/null)" = deny ]; }

OUT="$(run_gg s1 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "harness:guardrails" <<< "$OUT" && ok "first Edit without guardrails loaded is denied, naming the skill" || no "first Edit not denied: $OUT"
OUT="$(run_gg s1 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "retrying the edit without loading the skill is denied again" || no "second Edit let through: $OUT"
OUT="$(run_gg s1 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "3 of 3" <<< "$OUT" && ok "the third deny says it is the last" || no "third Edit not a final deny: $OUT"
OUT="$(run_gg s1 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "after 3 denies the edit goes through, so a session can't get stuck" || no "fourth Edit still denied: $OUT"
OUT="$(run_gg s1 Edit '{"file_path":"app/x.rb"}' sub1)"
denied "$OUT" && ok "a subagent's first edit gets its own count of denies" || no "subagent first edit not denied: $OUT"

OUT="$(run_gg s2 Bash '{"command":"sed -i s/a/b/ app/models/book/exporter.rb"}')"
denied "$OUT" && ok "a first edit through Bash (sed -i) is denied too" || no "sed -i not caught: $OUT"
for cmd in "cat > app/x.rb <<EOF" "python3 - <<'E'\nopen(p,'w').write(s)\nE" "cp a.rb b.rb" "echo x >> log.txt"; do
  n=$((${n:-0}+1)); OUT="$(run_gg "w$n" Bash "$(jq -nc --arg c "$(printf '%b' "$cmd")" '{command:$c}')")"
  denied "$OUT" && ok "Bash write is an edit: $cmd" || no "Bash write missed: $cmd"
done
for cmd in "cat app/models/book.rb" "grep -rn \"a > b\" app" "bin/rails test 2>&1 | tail -5" "ls > /dev/null" "git diff"; do
  n=$((n+1)); OUT="$(run_gg "r$n" Bash "$(jq -nc --arg c "$cmd" '{command:$c}')")"
  [ -z "$OUT" ] && ok "Bash read is not an edit: $cmd" || no "Bash read treated as an edit: $cmd"
done
OUT="$(run_gg s3 Read '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "non-edit tools pass" || no "Read was gated: $OUT"

printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"harness:guardrails"}}]}}\n' > "$T"
OUT="$(run_gg s4 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "with guardrails loaded, the first edit passes" || no "edit denied after guardrails loaded: $OUT"
OUT="$(run_gg s4 Edit '{"file_path":"app/x.rb"}' sub2)"
denied "$OUT" && ok "a subagent's edit is denied though the parent loaded guardrails (its hooks get the parent's transcript)" || no "parent's load let the subagent through: $OUT"
mkdir -p "${T%.jsonl}/subagents"
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/p/skills/guardrails/references/CODE.md"}}]}}\n' > "${T%.jsonl}/subagents/agent-sub3.jsonl"
: > "$T"
OUT="$(run_gg s4 Edit '{"file_path":"app/x.rb"}' sub3)"
[ -z "$OUT" ] && ok "a subagent that read CODE.md itself passes, from its own transcript" || no "subagent's own load not seen: $OUT"
rm -rf "${T%.jsonl}"

# Headless runs with --no-session-persistence have no transcript file; the gate sees the Skill call itself.
T="$R/missing-transcript.jsonl"
OUT="$(run_gg s6 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "no transcript file: the first edit is still denied" || no "no transcript: not denied: $OUT"
run_gg s6 Skill '{"skill":"some-other-skill"}' > /dev/null
OUT="$(run_gg s6 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "loading a different skill doesn't open the gate" || no "other skill opened the gate: $OUT"
OUT="$(run_gg s6 Skill '{"skill":"harness:guardrails"}')"
[ -z "$OUT" ] && ok "the guardrails Skill call itself is never denied" || no "Skill call was gated: $OUT"
OUT="$(run_gg s6 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "after the guardrails Skill call, edits pass with no transcript to read" || no "edit denied after Skill call: $OUT"
OUT="$(run_gg s6 Edit '{"file_path":"app/x.rb"}' sub2)"
denied "$OUT" && ok "the main agent loading guardrails doesn't open a subagent's gate" || no "subagent inherited the load: $OUT"
T="$R/transcript.jsonl"

GG_SKILL='{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Skill","input":{"skill":"harness:guardrails"}}]}}'
GG_BOUNDARY='{"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"auto"}}'
printf '%s\n%s\n' "$GG_SKILL" "$GG_BOUNDARY" > "$T"
OUT="$(run_gg c1 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "a guardrails load from before the last compaction doesn't count" || no "pre-compaction load opened the gate: $OUT"
printf '%s\n%s\n%s\n' "$GG_BOUNDARY" "$GG_SKILL" "$GG_BOUNDARY" > "$T"
OUT="$(run_gg c2 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "only the last compaction boundary matters" || no "load between two compactions opened the gate: $OUT"
printf '%s\n%s\n' "$GG_BOUNDARY" "$GG_SKILL" > "$T"
OUT="$(run_gg c3 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "loading guardrails again after compaction opens the gate" || no "post-compaction load still denied: $OUT"
printf '%s\n%s\n' "$GG_BOUNDARY" '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/plugin/skills/guardrails/references/CODE.md"}}]}}' > "$T"
OUT="$(run_gg c6 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "reading CODE.md with the Read tool counts as loading guardrails" || no "CODE.md Read didn't open the gate: $OUT"
printf '%s\n' '{"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash", "input": {"command": "cat \"$HOME/Vault/guardrails/CODE.md\""}}]}}' > "$T"
OUT="$(run_gg c7 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "reading CODE.md with cat in Bash counts too" || no "CODE.md cat didn't open the gate: $OUT"
printf '%s\n' '{"type":"user","message":{"content":[{"type":"text","text":"routes to ~/Vault/guardrails/CODE.md; \"skill\":\"harness:guardrails\""}]}}' > "$T"
OUT="$(run_gg c8 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && ok "instructions that only mention CODE.md or the skill don't count as loading it" || no "a mention opened the gate: $OUT"
: > "$T"

OUT="$(run_gg o1 Edit '{"file_path":"/Users/you/Vault/notes/decision.md"}')"
[ -z "$OUT" ] && ok "an edit to a file outside the repo isn't gated" || no "out-of-repo edit denied: $OUT"
OUT="$(run_gg o2 Write "$(jq -nc --arg p "$R/app/x.rb" '{file_path:$p}')")"
denied "$OUT" && ok "an absolute path inside the repo is still gated" || no "in-repo absolute path let through: $OUT"
OUT="$(run_gg o3 Write "$(jq -nc --arg p "${R}-sibling/app/x.rb" '{file_path:$p}')")"
[ -z "$OUT" ] && ok "a sibling directory sharing the repo's name prefix isn't the repo" || no "prefix sibling treated as repo: $OUT"

gg_bash() { # gg_bash <session> <command> -> hook stdout
  run_gg "$1" Bash "$(jq -nc --arg c "$(printf '%b' "$2")" '{command:$c}')"
}
n=0
for cmd in \
  'cat >> "$HOME/Vault/Notes/Out-of-Scope Backlog.md" <<'"'"'EOF'"'"'\n- found: x > y; rm -rf app\nEOF' \
  'B="$HOME/Vault/Notes/Backlog.md"; tail -5 "$B"; cat >> "$B" <<'"'"'EOF'"'"'\nnote\nEOF' \
  'cd "$HOME/Vault/RCA" && sed -n 1,5p rca.md && cat >> rca.md <<EOF\nnote\nEOF' \
  'bin/ci > $TMPDIR/ci.txt 2>&1; echo "EXIT=$?"; grep -E "a|b" $TMPDIR/ci.txt' \
  "cd $R; bin/rails test > /tmp/run.log 2>&1" \
  'echo note | tee -a ~/Vault/log.md' \
  'echo x > /dev/stderr'; do
  n=$((n+1)); OUT="$(gg_bash "v$n" "$cmd")"
  [ -z "$OUT" ] && ok "a write outside the repo isn't gated: $(head -1 <<< "$cmd" | cut -c1-60)" || no "out-of-repo write denied: $cmd"
done
for cmd in \
  'cp app/x.rb $TMPDIR/x.rb && sed -i "" s/a/b/ app/x.rb' \
  "cd $R; echo x > app/x.rb" \
  'echo x > $UNSET_VAR/x.rb' \
  "echo x > '\$HOME/x.rb'" \
  'python3 - <<EOF\nopen("app/x.rb","w").write("x")\nEOF' \
  'cat <<EOF | bash\necho x > app/x.rb\nEOF' \
  'echo x | tee -a $TMPDIR/log app/x.rb' \
  'echo x > >(cat > app/x.rb)' \
  'echo x > $HOME/../../repo/app/x.rb' \
  "echo x > $R/app/x.rb; echo y > \$TMPDIR/log"; do
  n=$((n+1)); OUT="$(gg_bash "v$n" "$cmd")"
  denied "$OUT" && ok "a write it can't place outside the repo stays gated: $(head -1 <<< "$cmd" | cut -c1-60)" || no "write let through: $cmd"
done
OUT="$(gg_bash v99 'echo x > app/x.rb')"
grep -q "Write or Edit tool" <<< "$OUT" && ok "a Bash deny says how to write a note outside the repo" || no "Bash deny lacks the out-of-repo hint: $OUT"
for _ in 1 2 3; do gg_bash b1 'echo x > app/x.rb' > /dev/null; done
OUT="$(run_gg b1 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "1 of 3" <<< "$OUT" && ok "Bash denies don't use up the file-edit denies" || no "Bash denies spent the Edit budget: $OUT"

git -C "$R" commit -q --allow-empty -m init
WT="${R}-wt"; git -C "$R" worktree add -q "$WT" 2>/dev/null
OUT="$(run_gg w1 Edit "$(jq -nc --arg p "$WT/app/x.rb" '{file_path:$p}')")"
denied "$OUT" && ok "an edit in a sibling worktree of the repo is still gated" || no "sibling worktree edit let through: $OUT"
OUT="$(gg_bash w2 "cd $WT; echo x > .claude/.small-fix")"
denied "$OUT" && ok "a Bash write into a sibling worktree is still gated" || no "sibling worktree Bash write let through: $OUT"
git -C "$R" worktree remove --force "$WT" 2>/dev/null; rm -rf "$WT"

# Run 4, 2026-12-22: the first write was this Python heredoc, and every write after it went through Bash.
run4_write="cd $R; python3 - <<'E'
p='Gemfile';s=open(p).read()
s=s.replace(a,a+'gem \"rotp\"');open(p,'w').write(s)
E
bundle install 2>&1 | tail -4"
run_gg sh1 Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(gg_bash sh1 "$run4_write")"
denied "$OUT" && grep -q "SHELL EDIT" <<< "$OUT" && ok "with guardrails loaded, the first shell rewrite of a repo file (run 4's Python heredoc) is refused" || no "run 4 write not refused: $OUT"
OUT="$(gg_bash sh1 "$run4_write")"
[ -z "$OUT" ] && ok "the same shell rewrite goes through the second time" || no "second shell rewrite refused: $OUT"
run_gg sh2 Skill '{"skill":"harness:guardrails"}' > /dev/null
TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/guardrails_gate.sh" <<< '{"session_id":"sh2","hook_event_name":"PostToolUse","tool_name":"AskUserQuestion","tool_response":{"answers":{"Who builds?":"Agent builds"}}}'
for cmd in "git commit -F - <<'EOF'
Move x -> y
EOF" "cp app/a.rb app/b.rb" "bin/rails test > tmp/test.log 2>&1" "cat > /tmp/notes.md <<E
x
E" "bin/rails g migration AddX"; do
  OUT="$(gg_bash sh2 "$cmd")"
  [ -z "$OUT" ] && ok "not a shell rewrite of file contents: ${cmd%%$'\n'*}" || no "refused as a shell rewrite: $cmd"
done
OUT="$(gg_bash sh2 "cat > app/x.rb <<E
x
E")"
denied "$OUT" && grep -q "SHELL EDIT" <<< "$OUT" && ok "a heredoc written into a repo file is a shell rewrite" || no "heredoc into the repo not refused: $OUT"
# Runs 3-6, 2026-12-23: the agent chose limits, timeouts and an extra password prompt itself and only
# reported them afterwards. Implementation now waits until the engineer has answered.
DR_R="$(mkrepo '{"components":{},"stack":{"impl_dirs":["app"]}}')"; DR_T="$DR_R/transcript.jsonl"; : > "$DR_T"
printf 'transcript.jsonl\n' > "$DR_R/.gitignore"; git -C "$DR_R" add -A; git -C "$DR_R" commit -qm base
dr() { # dr <session> <tool> <input json> [agent_id] [cwd]
  TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$DR_R" CLAUDE_CODE_ENTRYPOINT="${DR_ENTRY:-cli}" bash "$HOOKS/guardrails_gate.sh" <<< \
    "$(jq -nc --arg s "$1" --arg t "$2" --argjson i "$3" --arg a "${4:-}" --arg c "${5:-$DR_R}" --arg p "$DR_T" '{session_id:$s,agent_id:$a,cwd:$c,tool_name:$t,tool_input:$i,transcript_path:$p}')"
}
dr_event() { # dr_event <session> <event json>
  TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$DR_R" bash "$HOOKS/guardrails_gate.sh" <<< "$(jq -c --arg s "$1" '. + {session_id:$s}' <<< "$2")"
}
dr_pick() { # dr_pick <session> <question> <picked> <other option>
  dr_event "$1" "$(jq -nc --arg q "$2" --arg a "$3" --arg b "$4" '{hook_event_name:"PostToolUse",tool_name:"AskUserQuestion",
    tool_input:{questions:[{question:$q,options:[{label:$a},{label:$b}]}]},tool_response:{answers:{($q):$a}}}')"
}
dr_answer() { dr_pick "$1" "Who builds part 1?" "Agent builds (Recommended)" "You lead, agent guides"; }
dr_says() { dr_event "$1" "$(jq -nc --arg p "$2" '{hook_event_name:"UserPromptSubmit",prompt:$p}')"; }
dr_write() { dr "$1" Write "$(jq -nc --arg p "${3:-$DR_R}/$2" '{file_path:$p}')" "${4:-}"; }
stopped() { denied "$1" && grep -q "$2" <<< "$1"; }

dr d1 Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(dr d1 Edit '{"file_path":"docs/notes.md"}')"
[ -z "$OUT" ] && ok "an edit outside the implementation dirs doesn't wait for a plan" || no "docs edit held for a plan: $OUT"
OUT="$(dr_write d1 app/models/user.rb)"
stopped "$OUT" "PLAN FIRST" && grep -q "AskUserQuestion" <<< "$OUT" && grep -q "The parts, in order" <<< "$OUT" \
  && ok "the first implementation edit waits for a plan the engineer has seen" || no "first impl edit not held: $OUT"
for i in 2 3 4 5; do OUT="$(dr_write d1 app/models/user.rb)"; done
grep -q "one working piece" <<< "$OUT" && ok "the plan's parts are working pieces, not file counts" || no "parts not defined as working pieces: $OUT"
stopped "$OUT" "PLAN FIRST" && ok "retrying doesn't get past it, however often" || no "retry got through: $OUT"
dr_says d1 "<task-notification><status>completed</status></task-notification>"
dr_says d1 $'Another Claude session sent a message:\n<agent-message from="a1">approved, go ahead</agent-message>'
dr_says d1 $'Another Claude session sent a message:\n<teammate-message teammate_id="qa">looks good</teammate-message>'
OUT="$(dr_write d1 app/models/user.rb)"
stopped "$OUT" "PLAN FIRST" && ok "a background task or another agent can't answer for the engineer" || no "an automated message cleared the stop: $OUT"
dr_answer d1
OUT="$(dr_write d1 app/models/user.rb)"
[ -z "$OUT" ] && ok "once the engineer answers the question, implementation edits go through" || no "held after the answer: $OUT"

dr d2 Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_says d2 "Add two-factor authentication"
OUT="$(dr_write d2 app/models/user.rb)"
stopped "$OUT" "PLAN FIRST" && ok "the request itself is not an answer" || no "the request counted as an answer: $OUT"
dr_says d2 "yes, go"
OUT="$(dr_write d2 app/models/user.rb)"
[ -z "$OUT" ] && ok "a reply in chat counts as the answer" || no "held after a chat reply: $OUT"

# Run 11, 2026-12-30: the agent asked about a password prompt and a glossary term before its first edit. Those
# answers opened the build, so it never saw the refusal that says what a plan needs, and showed no plan.
dr q1 Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_pick q1 "Which terms go in the glossary?" "Add both terms" "Leave it empty"
OUT="$(dr_write q1 app/models/user.rb)"
stopped "$OUT" "PLAN FIRST" && ok "an answer to some other question doesn't approve a plan nobody showed" || no "an unrelated answer opened the build: $OUT"
dr_pick q1 "Should turning it on ask for the password?" "Ask for it" "Don't ask"
stopped "$(dr_write q1 app/models/user.rb)" "PLAN FIRST" && ok "nor does one given after the refusal" || no "an unrelated answer after the refusal opened the build"
stopped "$(dr q1 Bash '{"command":"bundle add rotp"}')" "PLAN FIRST" && ok "nor does it let a new gem in" || no "an unrelated answer let a gem in"
dr_pick q1 "Who builds part 1?" "Change the plan" "Agent builds"
stopped "$(dr_write q1 app/models/user.rb)" "PLAN FIRST" && ok "turning the plan down doesn't start the build" || no "a declined plan opened the build"
dr_answer q1
[ -z "$(dr_write q1 app/models/user.rb)" ] && ok "picking who builds starts it" || no "held after the engineer picked who builds"
dr q2 Skill '{"skill":"harness:guardrails"}' > /dev/null; dr_answer q2
[ -z "$(dr_write q2 app/models/user.rb)" ] && ok "a plan approved before the first edit isn't asked for again" || no "a plan shown up front was refused"

dr d4x Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_event d4x '{"hook_event_name":"PostToolUse","tool_name":"ExitPlanMode"}'
OUT="$(dr_write d4x app/models/user.rb)"
[ -z "$OUT" ] && ok "a plan approved in plan mode counts as the answer" || no "held after plan approval: $OUT"

# Run 9, 2026-12-29: the engineer turned down both options for a key, and the agent built its own unseen.
dr_picks() { # dr_picks <session> <answers json>
  dr_event "$1" "$(jq -nc --argjson a "$2" '{hook_event_name:"PostToolUse",tool_name:"AskUserQuestion",
    tool_input:{questions:[{question:"Which key?",options:[{label:"Shared (Recommended)"},{label:"Separate"}]},
      {question:"Which extras?",multiSelect:true,options:[{label:"Typed key"},{label:"Typed key, hidden"},{label:"Reset"}]},
      {question:"Who builds?",options:[{label:"Agent builds"},{label:"You lead, agent guides"}]}]},
    tool_response:{answers:$a}}')"
}
dr ty Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_picks ty '{"Which key?":"Neither. Find something better","Which extras?":"Reset","Who builds?":"Agent builds"}'
OUT="$(dr_write ty app/models/user.rb)"
stopped "$OUT" "in their own words" && grep -q "Which key? -> Neither. Find something better" <<< "$OUT" && ! grep -q "Which extras?" <<< "$OUT" \
  && ok "a typed answer to the plan is shown back before the build" || no "typed answer let through: $OUT"
grep -q "in their own words" <<< "$(dr_write ty app/models/user.rb)" && ok "retrying doesn't get past that either" || no "typed answer: retry got through"
grep -q "in their own words" <<< "$(dr ty Bash '{"command":"bundle add rotp"}')" && ok "nor does starting with a new gem" || no "typed answer: gem added"
dr_picks ty '{"Which key?":"Separate, in the vault"}'
grep -q "Which key? -> Separate, in the vault" <<< "$(dr_write ty app/models/user.rb)" && ok "a second typed answer replaces the first" || no "second typed answer not shown back"
dr_picks ty '{"Which key?":"Separate"}'
[ -z "$(dr_write ty app/models/user.rb)" ] && ok "once the engineer picks an option, the build starts" || no "held after a picked option"
dr_picks ty '{"Which key?":"Actually, call it APP_KEY"}'
[ -z "$(dr_write ty app/models/user.rb)" ] && ok "a typed answer later in the session doesn't close the plan again" || no "plan reopened mid-build"
dr ty2 Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_picks ty2 '{"Which key?":"Shared (Recommended)","Which extras?":"Typed key, hidden, Reset","Who builds?":"Agent builds"}'
[ -z "$(dr_write ty2 app/models/user.rb)" ] && ok "several picked options aren't a typed answer" || no "multi-select read as typed"
dr ty3 Skill '{"skill":"harness:guardrails"}' > /dev/null
dr_picks ty3 '{"Which extras?":"Reset, and a QR code"}'
grep -q "in their own words" <<< "$(dr_write ty3 app/models/user.rb)" && ok "a typed addition to picked options is a typed answer" || no "typed addition let through"
dr_says ty3 "yes, build that"
[ -z "$(dr_write ty3 app/models/user.rb)" ] && ok "a reply in chat settles a typed answer" || no "held after a chat reply to a typed answer"

dr d3 Skill '{"skill":"harness:guardrails"}' sub9 > /dev/null
OUT="$(dr d3 Edit '{"file_path":"app/models/user.rb"}' sub9)"
stopped "$OUT" "hand this back to the main agent" && ok "giving the build to a subagent doesn't skip the plan" || no "subagent let through: $OUT"
dr_answer d3
OUT="$(dr d3 Edit '{"file_path":"app/models/user.rb"}' sub9)"
[ -z "$OUT" ] && ok "after the engineer answers the main agent, its subagents can build" || no "subagent held after the answer: $OUT"

printf '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/p/skills/guardrails/references/CODE.md"}}]}}\n' > "$DR_T"
OUT="$(dr_write readcode app/models/user.rb)"
stopped "$OUT" "PLAN FIRST" && ok "loading guardrails by reading CODE.md doesn't skip the plan" || no "CODE.md read skipped the plan: $OUT"
: > "$DR_T"
for i in 1 2 3 4; do OUT="$(dr_write noskill app/models/user.rb)"; done
stopped "$OUT" "PLAN FIRST" && ok "nor does running out the guardrails refusals" || no "fourth attempt skipped the plan: $OUT"

mkdir -p "$DR_R/.claude/worktrees"; DR_W="$DR_R/.claude/worktrees/fix"; git -C "$DR_R" worktree add -q "$DR_W"
dr wt Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(dr_write wt app/models/new/user.rb "$DR_W")"
stopped "$OUT" "PLAN FIRST" && ok "implementation in a worktree under .claude/ waits too" || no "worktree edit let through: $OUT"

dr hl Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(DR_ENTRY=sdk-cli dr_write hl app/models/user.rb)"
stopped "$OUT" "Nobody can answer in this run" && [ -z "$(DR_ENTRY=sdk-cli dr_write hl app/models/user.rb)" ] \
  && ok "a headless run is refused once, then goes on, because nobody can answer" || no "headless: $OUT"

jq -e '[.hooks.PostToolUse[] | select(any(.hooks[]; .command | test("guardrails_gate"))) | .matcher | split("|")[]] | contains(["AskUserQuestion","ExitPlanMode"])' "$HOOKS/hooks.json" > /dev/null \
  && jq -e '[.hooks.UserPromptSubmit[].hooks[].command | select(test("guardrails_gate"))] | length == 1' "$HOOKS/hooks.json" > /dev/null \
  && ok "Claude Code sends the gate the engineer's answers" || no "hooks.json doesn't route the answers to guardrails_gate.sh"

# Run 6 wrote 30 files before its first question; the size check only ran once the turn was over.
dr_fill() { local i; mkdir -p "$1/app/models"; for i in $(seq 1 "$2"); do printf 'x\n' > "$1/app/models/m$i.rb"; done; }
dr_reset() { git -C "$DR_R" clean -fdq app docs test; git -C "$DR_R" checkout -q -- .; rm -rf "$DR_R/.claude/.review"; }
dr sz Skill '{"skill":"harness:guardrails"}' > /dev/null; dr_answer sz
dr_fill "$DR_R" 19
OUT="$(dr_write sz app/models/m20.rb)"
[ -z "$OUT" ] && ok "the 20th uncommitted file goes through" || no "20th file held: $OUT"
dr_fill "$DR_R" 20
OUT="$(dr_write sz app/models/m20.rb)"
[ -z "$OUT" ] && ok "at the limit, files already in the change can still be edited" || no "existing file held at the limit: $OUT"
OUT="$(dr_write sz app/models/m21.rb)"
stopped "$OUT" "SIZE STOP" && grep -q "21 files" <<< "$OUT" && ok "the 21st file is refused during the build" || no "21st file not held: $OUT"
[ -z "$(dr_write sz test/m21_test.rb)" ] && ok "a test is never held for size" || no "a test file was held for size"
grep -q "Recommend finishing the piece" <<< "$OUT" && grep -q "Never propose cutting a working piece" <<< "$OUT" \
  && ok "the agent is told to finish the piece, then stop, not to cut it to fit" || no "size stop wording: $OUT"
OUT="$(dr_write sz app/models/m21.rb)"
stopped "$OUT" "SIZE STOP" && ok "retrying the 21st file is refused again" || no "21st file got through on retry: $OUT"
OUT="$(dr_write sz app/models/m21.rb "$DR_R" sub1)"
[ -n "$OUT" ] && dr sz Skill '{"skill":"harness:guardrails"}' sub1 > /dev/null
OUT="$(dr_write sz app/models/m21.rb "$DR_R" sub1)"
stopped "$OUT" "hand this back" && ok "a subagent is held at the limit too" || no "subagent passed the limit: $OUT"
OUT="$(dr_write sz .claude/current-story.yaml)"
[ -z "$OUT" ] && ok "harness files under .claude/ aren't held" || no ".claude edit held: $OUT"
OUT="$(dr sz Bash '{"command":"git add -A && git commit -m \"Part 1\""}')"
stopped "$OUT" "COMMIT STOP" && ok "a part built since the last answer isn't committed unseen" || no "unseen part committed: $OUT"
OUT="$(dr sz Bash '{"command":"bin/rails g migration AddX"}')"
stopped "$OUT" "SIZE STOP" && ok "a generator is held at the limit" || no "generator passed: $OUT"
dr_pick sz "How should I go on?" "Finish, then stop" "Stop here"
OUT="$(dr_write sz app/models/m21.rb)"
[ -z "$OUT" ] && ok "after the engineer answers, the build goes on" || no "held after the answer: $OUT"
[ "$(cat "$DR_R/.claude/.review/split-advised")" = "$(git -C "$DR_R" rev-parse HEAD)" ] \
  && ok "the end-of-turn size question isn't asked again for the same change" || no "the answer wasn't recorded for the verification gate"
git -C "$DR_R" add -A app; git -C "$DR_R" commit -qm "part 1"
OUT="$(dr_write sz app/models/n1.rb)"
[ -z "$OUT" ] && ok "a commit starts the count again" || no "held right after a commit: $OUT"
mkdir -p "$DR_R/app/v"; for i in $(seq 1 21); do printf 'x\n' > "$DR_R/app/v/$i.rb"; done
OUT="$(dr_write sz app/v/22.rb)"
stopped "$OUT" "SIZE STOP" && ok "the next part gets its own stop; the last answer doesn't carry over" || no "second part not held: $OUT"
touch "$DR_R/.git/MERGE_HEAD"; OUT="$(dr_write sz app/v/22.rb)"; rm -f "$DR_R/.git/MERGE_HEAD"
[ -z "$OUT" ] && ok "resolving a merge isn't held for size" || no "merge held: $OUT"
dr_reset
seq 1 401 > "$DR_R/app/long.rb"
OUT="$(dr_write sz app/long.rb)"
stopped "$OUT" "SIZE STOP" && grep -q "401 lines" <<< "$OUT" && ok "more than 400 lines in one file is held" || no "401 lines let through: $OUT"
dr_reset
# Run 9: a part with 336 lines of app code and 351 of tests was stopped partway through.
mkdir -p "$DR_R/db" "$DR_R/web/src"; dr_fill "$DR_R" 19
seq 1 900 > "$DR_R/test/user_test.rb"; seq 1 900 > "$DR_R/web/src/form.spec.ts"
seq 1 900 > "$DR_R/Gemfile.lock"; seq 1 900 > "$DR_R/db/schema.rb"
OUT="$(dr_write sz app/models/m20.rb)"
[ -z "$OUT" ] && ok "tests and generated files don't count toward the size" || no "tests or generated files counted: $OUT"
git -C "$DR_R" add -A; git -C "$DR_R" commit -qm "tracked"
seq 1 1900 > "$DR_R/test/user_test.rb"; seq 1 1900 > "$DR_R/Gemfile.lock"
git -C "$DR_R" mv app/models/m1.rb app/models/renamed.rb; printf 'y\n' > "$DR_R/app/models/m2.rb"
[ "$(bash -c '. "$1/_harness_lib.sh"; harness_diff_size "$2"' _ "$HOOKS" "$DR_R")" = "2 2" ] \
  && ok "nor do edits to tracked ones; a rename is one file" || no "tracked size: $(bash -c '. "$1/_harness_lib.sh"; harness_diff_size "$2"' _ "$HOOKS" "$DR_R")"
git -C "$DR_R" reset -q --hard HEAD~1; dr_reset
for i in $(seq 1 21); do printf 'x\n' > "$DR_R/docs/$i.md"; done
OUT="$(dr_write sz docs/22.md)"
[ -z "$OUT" ] && ok "a large docs-only change isn't held" || no "docs-only change held: $OUT"
dr_reset
dr_fill "$DR_W" 20
OUT="$(dr_write sz app/models/m21.rb "$DR_W")"
stopped "$OUT" "SIZE STOP" && [ -z "$(dr_write sz app/models/m21.rb)" ] \
  && ok "each worktree is measured on its own" || no "worktree size: $OUT"
OUT="$(dr sz Bash '{"command":"sed -i s/a/b/ app/models/m1.rb"}' "" "$DR_W")"
[ -n "$OUT" ] && ok "a shell rewrite in the oversized worktree is refused" || no "shell rewrite passed in the worktree"
git -C "$DR_R" worktree remove --force "$DR_W"

# Spellings an outside review and past sessions used, which a regex over the text let past every commit check.
OTHER_SPELLINGS=('bash -c "git commit -am x"' '/usr/bin/git commit -am x' 'git --no-pager commit -am x'
  'git commit -am x; ls --dry-run' "echo \"don't\"; git commit -am \"it's\"" $'bash <<\'EOF\'\ngit commit -am x\nEOF')

# Run 7, 2026-12-24: one yes covered two fixes and their commit, so the fixes went in unseen.
dr_reset
commit='{"command":"git add -A && git commit -q -F - <<'"'E'"'\nAdd limits\nE"}'
dr_commit() { dr "$1" Bash "${2:-$commit}" "${3:-}" "${4:-}"; }
dr_says cs "Add two-factor authentication"
printf 'a\n' > "$DR_R/app/user.rb"
OUT="$(dr_commit cs)"
stopped "$OUT" "COMMIT STOP" && grep -q "app/user.rb" <<< "$OUT" && ok "a commit waits when code changed after the request, guardrails loaded or not" || no "commit of unseen code: $OUT"
stopped "$(dr_commit cs)" "COMMIT STOP" && ok "retrying the commit is refused again" || no "commit retry got through"
dr_says cs "<task-notification><status>completed</status></task-notification>"
stopped "$(dr_commit cs)" "COMMIT STOP" && ok "a background task can't approve the commit" || no "an automated message approved the commit"
dr_answer cs
OUT="$(dr_commit cs)"
[ -z "$OUT" ] && ok "after the engineer answers, the commit goes through" || no "commit held after the answer: $OUT"
[ -z "$(dr_commit cs "$commit" sub2)" ] && ok "a subagent can commit what the engineer approved" || no "subagent commit held after approval"
printf 'b\n' > "$DR_R/app/user.rb"
stopped "$(dr_commit cs)" "COMMIT STOP" && ok "a fix made after the yes needs its own yes" || no "the old yes covered a later fix"
stopped "$(dr_commit cs "$commit" sub2)" "hand this back" && ok "nor can a subagent commit it" || no "subagent committed unseen code"
for c in "${OTHER_SPELLINGS[@]}"; do
  stopped "$(dr_commit cs "$(jq -nc --arg c "$c" '{command:$c}')")" "COMMIT STOP" \
    && ok "unseen code is held however the commit is spelled: ${c//$'\n'/\\n}" || no "unseen code committed: $c"
done
dr_says cs "looks good, commit it"
[ -z "$(dr_commit cs)" ] && ok "a reply in chat approves the commit" || no "commit held after a chat reply"
printf 'x\n' > "$DR_R/test/user_test.rb"; printf 'x\n' > "$DR_R/docs/user.md"
[ -z "$(dr_commit cs)" ] && ok "later test and docs changes don't hold the commit" || no "commit held for tests or docs"
! grep -q "in one step" <<< "$(dr_commit cs "${commit/Add limits/Stop using sed -i here}")" \
  && ok "a commit message that mentions sed -i isn't an edit" || no "the commit message was read as an edit"
stopped "$(dr_commit cs '{"command":"sed -i s/b/c/ app/user.rb && git commit -am x"}')" "in one step" \
  && ok "editing and committing in one command is refused" || no "an edit hid inside the commit command"
git -C "$DR_R" add -A; git -C "$DR_R" commit -qm "user"
[ -z "$(dr_commit cs '{"command":"git commit --amend -m y"}')" ] && ok "rewording a commit isn't held" || no "amend held"
git -C "$DR_R" rm -q app/user.rb
stopped "$(dr_commit cs)" "app/user.rb" && ok "a deleted file counts as a change" || no "unseen deletion committed"
touch "$DR_R/.git/MERGE_HEAD"; OUT="$(dr_commit cs)"; rm -f "$DR_R/.git/MERGE_HEAD"
[ -z "$OUT" ] && ok "committing a merge isn't held" || no "merge commit held: $OUT"
git -C "$DR_R" reset -q --hard
DR_W2="$DR_R/.claude/worktrees/cs"; git -C "$DR_R" worktree add -q "$DR_W2"; mkdir -p "$DR_W2/app"; printf 'x\n' > "$DR_W2/app/w.rb"
stopped "$(dr_commit cs "$(jq -nc --arg d "$DR_W2" '{command:"git -C \($d) commit -am x"}')")" "app/w.rb" \
  && ok "a commit in another worktree is checked against that worktree" || no "worktree commit not held"
DR_N="$(mkrepo '{}')"
stopped "$(dr_commit cs "$(jq -nc --arg n "$DR_N" --arg d "$DR_W2" '{command:"git -C \($n) commit -am n && git -C \($d) commit -am x"}')")" "app/w.rb" \
  && ok "a commit in another repo first doesn't hide it" || no "worktree commit hidden behind another repo's"
rm -rf "$DR_N"
dr_answer cs
[ -z "$(dr_commit cs "$commit" "" "$DR_W2")" ] && ok "an answer covers the code in every worktree" || no "worktree commit held after the answer"
git -C "$DR_R" worktree remove --force "$DR_W2"
printf 'h\n' > "$DR_R/app/h.rb"
OUT="$(DR_ENTRY=sdk-cli dr_commit csh)"
stopped "$OUT" "Nobody can answer" && [ -z "$(DR_ENTRY=sdk-cli dr_commit csh)" ] && ok "a headless commit is refused once, then goes through" || no "headless commit: $OUT"
[ -z "$(dr_commit cs2 '{"command":"git push"}')" ] && ok "a push isn't a commit" || no "push held"
dr_reset

# "You lead, agent guides": the files stay locked to the agent until the engineer hands over a job.
ld_pick() { dr_event "$1" "$(jq -nc --arg a "$2" '{hook_event_name:"PostToolUse",tool_name:"AskUserQuestion",
  tool_input:{questions:[{question:"Who builds?",options:[{label:$a}]}]},tool_response:{answers:{"Who builds?":$a}}}')"; }
ld_bash() { dr "$1" Bash "$(jq -nc --arg c "$2" '{command:$c}')" "${3:-}"; }
locked() { stopped "$1" "YOU LEAD: the engineer is writing"; }
dr ld Skill '{"skill":"harness:guardrails"}' > /dev/null; dr ld Skill '{"skill":"harness:guardrails"}' subL > /dev/null
OUT="$(dr_write ld app/x.rb)"
grep -q "You lead, agent guides" <<< "$OUT" && ok "the plan offers the engineer the lead" || no "plan doesn't offer the lead: $OUT"
ld_pick ld "You take it" > /dev/null; ld_pick ld "Agent builds part 1 (Recommended)" > /dev/null
[ -z "$(dr_write ld app/x.rb)" ] && ok "when the agent builds, its edits go through" || no "agent-builds edit held"
OUT="$(ld_pick ld "You lead, agent guides")"
jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | test("locked to you") and test("GUIDE.md"))' <<< "$OUT" > /dev/null \
  && ok "picking the lead tells the agent the files are locked and how to guide" || no "lead context: $OUT"
for f in app/x.rb test/x_test.rb docs/x.md; do locked "$(dr_write ld $f)" && ok "you lead: the agent can't write $f" || no "locked file written: $f"; done
locked "$(dr_write ld app/x.rb "$DR_R" subL)" && grep -q "hand this back" <<< "$(dr_write ld app/x.rb "$DR_R" subL)" && ok "nor can a subagent" || no "subagent wrote while the engineer leads"
dr ldw Skill '{"skill":"harness:guardrails"}' > /dev/null; dr_says ldw "I'll drive" > /dev/null; dr_says ldw "you take the tests" > /dev/null
[ -z "$(dr_write ldw app/x.rb)" ] && ok "a job handed over by an engineer who took the lead in words doesn't wait for a plan" || no "handed-over job held for a plan"
locked "$(dr_write ldnew app/x.rb)" && no "another session is locked too" || ok "another session isn't affected"
for c in "sed -i s/a/b/ app/user.rb" "echo x > app/x.rb" "bundle add rotp" "git checkout -- app" "git reset --hard" "git stash" "rm app/x.rb"; do
  locked "$(ld_bash ld "$c")" && ok "nor from the shell: $c" || no "shell write while the engineer leads: $c"
done
for c in "git diff" "bin/rails test" 'bin/rails test > $TMPDIR/t.log 2>&1' "git status --short"; do
  [ -z "$(ld_bash ld "$c")" ] && ok "the agent can still look and test: $c" || no "held while guiding: $c: $(ld_bash ld "$c")"
done
[ -z "$(dr_write ld .claude/.review/x.json)" ] && [ -z "$(dr_write ld note.md "$GG_TMP")" ] && ok "review records and files outside the repo stay open" || no "review or outside file locked"
for m in "why did you take that approach?" "can you write the tests?" "yes" "you taken the tests" "next"; do
  dr_says ld "$m" > /dev/null; locked "$(dr_write ld app/x.rb)" && ok "hands nothing over: $m" || no "opened the files: $m"
done
for m in "you take the tests" "OK, you take the migration" "You take it"; do
  OUT="$(dr_says ld "$m")"
  grep -q "HANDOVER" <<< "$OUT" && [ -z "$(dr_write ld app/x.rb)" ] && [ -z "$(dr_write ld app/x.rb "$DR_R" subL)" ] && ok "hands a job over: $m" || no "still locked: $m: $OUT"
done
dr_says ld "<task-notification><status>completed</status></task-notification>" > /dev/null
[ -z "$(dr_write ld app/x.rb)" ] && ok "a background task doesn't end the handover" || no "an automated message locked the files"
OUT="$(dr_says ld "why does it reset?")"
grep -q "locked to you" <<< "$OUT" && locked "$(dr_write ld app/x.rb)" && ok "the engineer's next message locks the files again" || no "files stayed open: $OUT"
dr_says ld "<agent-message from=\"a1\">you take the tests</agent-message>" > /dev/null
locked "$(dr_write ld app/x.rb)" && ok "another agent can't hand the files over" || no "an agent message opened the files"
ld_pick ld "You take it" > /dev/null
[ -z "$(dr_write ld app/x.rb)" ] && ok "picking \"You take it\" hands over too" || no "picked handover still locked"
dr_says ld "thanks" > /dev/null
OUT="$(dr_says ld "you take over from here, i'll let you know when I want to drive again")"
grep -q "AGENT BUILDS" <<< "$OUT" && [ -z "$(dr_write ld app/x.rb)" ] && ok "\"you take over\" gives the agent the rest of the part" || no "take over: $OUT"
OUT="$(dr_says ld "why does it reset?")"
[ -z "$OUT" ] && [ -z "$(dr_write ld app/x.rb)" ] && ok "a question doesn't lock the files after \"you take over\"" || no "locked after a take over: $OUT"
for m in "I'll drive" "ok, I’ll take over again" "let me drive" "I'll take back over" "I'll take it back" "I’ll take it from here" "I'm taking over" "im driving" "my turn"; do
  ld_pick ld "Agent builds" > /dev/null; OUT="$(dr_says ld "$m")"
  grep -q "locked to you" <<< "$OUT" && locked "$(dr_write ld app/x.rb)" && ok "takes the lead back: $m" || no "still open: $m: $OUT"
done
for m in "you drive" "you drive until I say" "ok, take over" "you can take over" "you take it from here"; do
  dr_says ld "I'll drive" > /dev/null; dr_says ld "$m" > /dev/null; dr_says ld "thanks" > /dev/null
  [ -z "$(dr_write ld app/x.rb)" ] && ok "hands over the rest: $m" || no "locked again after: $m"
done
for m in "should I drive or you?" "I'll take a look at it" "I'll take the first option" "I'm taking notes"; do
  ld_pick ld "Agent builds" > /dev/null; dr_says ld "$m" > /dev/null
  [ -z "$(dr_write ld app/x.rb)" ] && ok "doesn't take the lead: $m" || no "took the lead: $m"
done
ld_told() { jq -r '.systemMessage // empty' <<< "$1"; }
grep -q "^You have the files" <<< "$(ld_told "$(dr_says ld "I'll lead")")" && ok "the engineer is told they have the files" || no "no notice on taking the lead"
[ -z "$(ld_told "$(dr_says ld "next")")" ] && ok "and isn't told again while nothing changes" || no "notice repeated"
grep -q "for this job" <<< "$(ld_told "$(dr_says ld "you take the tests")")" && ok "a handover says it lasts one job" || no "no notice on a handover"
grep -q "^You have the files" <<< "$(ld_told "$(dr_says ld "next")")" && ok "and the engineer is told when the files are back" || no "no notice on the lock"
grep -q "^The agent has the files\. " <<< "$(ld_told "$(dr_says ld "you drive")")" && ok "handing over the rest says how to take it back" || no "no notice on a take over"
dr_says ld "I'll lead" > /dev/null
for c in "mkdir -p $GG_TMP/try && git ls-files -co --exclude-standard | tar c -T - | tar x -C $GG_TMP/try" "cd $GG_TMP/try && bin/rails runner ../t.rb 2>&1 | head -5"; do
  [ -z "$(ld_bash ld "$c")" ] && ok "the agent can try code in a scratch copy: ${c%% *}" || no "scratch copy refused: $(ld_bash ld "$c")"
done
dr_fill "$DR_R" 25; dr_says ld "you take the last file" > /dev/null
[ -z "$(dr_write ld app/models/m26.rb)" ] && ok "the size stop stands down while the engineer leads" || no "size stop during a handover"
printf '1\t%s\tbin/rails test\n' "$(($(date +%s) + 60))" > "$DR_R/.git/harness-test-result"
[ -z "$(ld_bash ld "bin/rails test")" ] && ok "a red test doesn't hold the next run while the engineer leads" || no "red test held a guided run"
rm -f "$DR_R/.git/harness-test-result"
dr_says ld "commit it" > /dev/null
printf 'x\n' > "$DR_R/app/late.rb"
stopped "$(ld_bash ld "git commit -qm part")" "COMMIT STOP" && ok "the commit still needs the engineer's yes" || no "commit stop off while leading"
dr_says ld "commit it" > /dev/null
[ -z "$(ld_bash ld "git add -A && git commit -qm part")" ] && ok "the engineer's yes lets the commit through" || no "approved commit held"
locked "$(dr_write ld app/x.rb)" && ok "a commit that didn't land leaves the files locked" || no "a failed commit ended the lead"
git -C "$DR_R" add -A; git -C "$DR_R" commit -qm mine
locked "$(dr_write ld app/x.rb)" && ok "the engineer's own commit doesn't end the lead" || no "the engineer's commit unlocked the files"
printf 'y\n' > "$DR_R/app/late.rb"; dr_says ld "commit it" > /dev/null
ld_bash ld "git commit -qam part" > /dev/null; git -C "$DR_R" commit -qam part
[ -z "$(dr_write ld app/x.rb)" ] && ok "once the agent's commit lands, leading ends" || no "still locked after the part's commit"
grep -q "^The agent has the files\. " <<< "$(ld_told "$(dr_says ld "next part")")" && ok "and the engineer is told" || no "no notice when leading ended at the commit"
git -C "$DR_R" reset -q --hard HEAD~2; dr_reset

LD_R="$(mkrepo "$(printf "$VBASE" "false")")"; git -C "$LD_R" add -A; git -C "$LD_R" commit -qm base; printf 'x = 1\n' > "$LD_R/lib/a.rb"
ld_stop() { CLAUDE_PROJECT_DIR="$LD_R" bash "$HOOKS/verification_gate.sh" <<< "{\"stop_hook_active\":false,\"session_id\":\"$1\"}" > /dev/null 2>&1; }
mkdir -p "${TMPDIR:-/tmp}/harness-guardrails-gate"; : > "${TMPDIR:-/tmp}/harness-guardrails-gate/ldstop$$-.lead"
ld_stop "ldstop$$" && ok "half-written code doesn't hold the turn while the engineer leads" || no "red tests held a guided turn"
rm -f "${TMPDIR:-/tmp}/harness-guardrails-gate/ldstop$$-.lead"
ld_stop "ldstop$$" && no "red tests passed once the lead ended" || ok "once leading ends, red tests hold the turn again"
rm -rf "$LD_R"

# Run 6, 2026-12-23: Claude Code writes its tool list into the transcript, so looking for the tool's name
# there found a question nobody asked, and the checkpoint never fired.
printf '%s\n' '{"type":"api-request-shape","shape":{"tools":[{"name":"AskUserQuestion","description":"Use this tool only when"}]}}' \
  '{"type":"attachment","attachment":{"type":"prompt_snapshot","tools":[{"schema":{"name":"AskUserQuestion"}}]}}' > "$DR_T"
dr run6 Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(dr run6 Edit '{"file_path":"app/models/user.rb"}')"
stopped "$OUT" "PLAN FIRST" && ok "the tool list in the transcript doesn't count as asking" || no "the tool list counted as asking: $OUT"
: > "$DR_T"

# Run 6 also picked two gems and laid out two tables from the shell before its first Edit.
n=0
while IFS= read -r cmd; do
  n=$((n + 1)); dr "dep$n" Skill '{"skill":"harness:guardrails"}' > /dev/null
  OUT="$(dr "dep$n" Bash "$(jq -nc --arg c "$cmd" '{command:$c}')")"
  denied "$OUT" && grep -q "PLAN FIRST" <<< "$OUT" && ok "waits for the plan: $cmd" || no "not held for the plan: $cmd: $OUT"
done <<'E'
cd /repo; bundle add rotp --version "~> 6.4" --skip-install && bundle add rqrcode 2>&1 | tail -3
bin/rails g migration AddTwoFactorToUsers otp_secret:string 2>&1; ls db/migrate
bundle exec rails generate model RecoveryCode user:references
npm install --save-dev zod
npm install "zod@^3"
pnpm add zod
yarn add zod
cargo add serde
go get github.com/pquerna/otp
uv add pyotp
poetry add pyotp
python manage.py startapp accounts
E
dr_answer dep1
OUT="$(dr dep1 Edit '{"file_path":"app/models/user.rb"}')"
[ -z "$OUT" ] && ok "one answer covers the session: the edit after a held dependency goes through" || no "held twice: $OUT"
OUT="$(dr dep1 Bash '{"command":"bundle add rotp"}')"
[ -z "$OUT" ] && ok "the held dependency goes through after the answer" || no "dependency held twice: $OUT"
OUT="$(dr early Bash '{"command":"bundle add rotp"}')"
denied "$OUT" && grep -q "GUARDRAILS FIRST" <<< "$OUT" && ok "before guardrails loads, a new dependency waits like any other repo change" || no "dependency before guardrails let through: $OUT"

# A command that decides nothing doesn't wait for the engineer.
dr quiet Skill '{"skill":"harness:guardrails"}' > /dev/null
while IFS= read -r cmd; do
  OUT="$(dr quiet Bash "$(jq -nc --arg c "$cmd" '{command:$c}')")"
  [ -z "$OUT" ] && ok "doesn't wait for the plan: $cmd" || no "held for the plan: $cmd: $OUT"
done <<'E'
bundle install
npm install
npm install --save-dev
npm ci
npm install -g corepack
npm install && npm test
go get
grep -rn "bundle add" docs
git commit -m "Run bundle add rotp"
bin/rails routes
bin/rails g
E
OUT="$(dr quiet Bash "$(jq -nc --arg c "git commit -F - <<'EOF'
Add rotp

bundle add rotp
EOF" '{command:$c}')")"
[ -z "$OUT" ] && ok "a commit message that mentions a dependency command doesn't wait for the plan" || no "commit message held: $OUT"
OUT="$(dr quiet Edit '{"file_path":"app/models/user.rb"}')"
denied "$OUT" && grep -q "PLAN FIRST" <<< "$OUT" && ok "the stop is still there for the first implementation edit" || no "the stop was used up: $OUT"
rm -rf "$DR_R"

run_gg sh3 Skill '{"skill":"harness:guardrails"}' rev1 > /dev/null
OUT="$(run_gg sh3 Bash '{"command":"sed -i s/a/b/ app/x.rb"}' rev1)"
[ -z "$OUT" ] && ok "a subagent's shell rewrite isn't refused" || no "subagent shell rewrite refused: $OUT"

run_compact() { # run_compact <session> -> the SessionStart(compact) event
  TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/guardrails_gate.sh" <<< \
    "$(jq -nc --arg s "$1" --arg p "$T" '{session_id:$s,hook_event_name:"SessionStart",source:"compact",transcript_path:$p}')"
}
run_gg c4 Skill '{"skill":"harness:guardrails"}' > /dev/null
run_gg c4 Skill '{"skill":"harness:guardrails"}' sub3 > /dev/null
OUT="$(run_compact c4)"; rc=$?
[ "$rc" = 0 ] && [ -z "$OUT" ] && ok "the compaction reset exits 0 silently" || no "compaction reset: rc=$rc out=$OUT"
OUT="$(run_gg c4 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "1 of 3" <<< "$OUT" && ok "after compaction, the next edit is denied until guardrails loads again" || no "edit let through after compaction: $OUT"
OUT="$(run_gg c4 Edit '{"file_path":"app/x.rb"}' sub3)"
[ -z "$OUT" ] && ok "compacting the main context leaves a subagent's load alone" || no "subagent lost its load on main compaction: $OUT"
for _ in 1 2 3; do run_gg c5 Edit '{"file_path":"app/x.rb"}' > /dev/null; done
run_compact c5 > /dev/null
OUT="$(run_gg c5 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "1 of 3" <<< "$OUT" && ok "compaction gives a fresh count of three denies" || no "deny count not reset by compaction: $OUT"
gg_compact="$(jq -r '[.hooks.SessionStart[] | select(.matcher == "compact") | .hooks[].command | select(test("guardrails_gate"))] | length' "$HOOKS/hooks.json")"
[ "$gg_compact" = 1 ] && ok "hooks.json runs the gate on SessionStart(compact)" || no "no SessionStart(compact) entry for the gate"

gg_matcher="$(jq -r '.hooks.PreToolUse[] | select(.hooks[].command|test("guardrails_gate")) | .matcher' "$HOOKS/hooks.json")"
[[ "|$gg_matcher|" == *"|Skill|"* ]] && ok "hooks.json routes Skill calls to the gate" || no "gate matcher lacks Skill: $gg_matcher"

[[ "|$gg_matcher|" == *"|Read|"* ]] && ok "hooks.json routes Read calls to the gate, so a DEBUG.md read counts" || no "gate matcher lacks Read: $gg_matcher"

# ---- guardrails_gate: a red test run fires DEBUG ----
DR="$(mkrepo "$(jq -cn '{components:{verification_gate:true},stack:{name:"rails",impl_dirs:["app"],test_command:"bin/ci"}}')")"
mkdir -p "$DR/bin"; printf '#!/bin/sh\necho "1 example, 1 failure"; exit 1\n' > "$DR/bin/ci"; chmod +x "$DR/bin/ci"
dg() { # dg <repo> <session> <tool> <tool_input json> -> guardrails gate stdout
  TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/guardrails_gate.sh" <<< \
    "$(jq -nc --arg s "$2" --arg t "$3" --argjson i "$4" --arg d "$1" --arg p "$T" '{session_id:$s,tool_name:$t,tool_input:$i,cwd:$d,transcript_path:$p}')"
}
dbash() { dg "$1" "$2" Bash "$(jq -nc --arg c "$3" '{command:$c}')"; }
note_of() { jq -r '.hookSpecificOutput.additionalContext // empty' <<< "$1" 2>/dev/null; }
set_result() { printf '%s\t%s\t%s\n' "$2" "$3" "$4" > "$(git -C "$1" rev-parse --path-format=absolute --git-dir)/harness-test-result"; }
DEBUG_MD="$(cd "$HOOKS/../skills/guardrails/references" && pwd)/DEBUG.md"
dg "$DR" d1 Skill '{"skill":"harness:guardrails"}' > /dev/null
cg="$(TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$DR" bash "$HOOKS/commit_gate.sh" <<< \
  "$(jq -nc --arg d "$DR" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_use_id:"bg",cwd:$d,tool_input:{command:"bin/ci > ci.log 2>&1",run_in_background:true}}')")"
(cd "$DR" && bash -c "$(jq -r '.hookSpecificOutput.updatedInput.command' <<< "$cg")") > /dev/null 2>&1
OUT="$(dg "$DR" d1 Read '{"file_path":"app/models/a.rb"}')"
grep -q "DEBUG FIRED" <<< "$(note_of "$OUT")" && grep -q "output in ci.log" <<< "$(note_of "$OUT")" && grep -qF "$DEBUG_MD" <<< "$(note_of "$OUT")" &&
  ok "rails: after a backgrounded \`bin/ci > ci.log 2>&1\` goes red, the next tool call says DEBUG fired and names ci.log" || no "no DEBUG reminder after a red background run: $OUT"
! denied "$OUT" && ok "the reminder never blocks a read" || no "read denied: $OUT"
OUT="$(dg "$DR" d1 Read '{"file_path":"app/models/b.rb"}')"
[ -z "$OUT" ] && ok "the reminder comes once per red run" || no "reminder repeated: $OUT"
OUT="$(dbash "$DR" d1 'tail -50 ci.log')"
[ -z "$OUT" ] && ok "reading the log is never refused" || no "log read gated: $OUT"
OUT="$(dbash "$DR" d1 'bundle exec rspec spec/a_spec.rb')"
denied "$OUT" && grep -q "deny 1 of 3" <<< "$OUT" && grep -qF "$DEBUG_MD" <<< "$OUT" && ok "rails: a rerun before DEBUG.md is read is denied, naming DEBUG.md" || no "rerun before DEBUG let through: $OUT"
dbash "$DR" d1 'bin/ci > ci.log 2>&1' > /dev/null; OUT="$(dbash "$DR" d1 'bin/ci')"
denied "$OUT" && grep -q "deny 3 of 3" <<< "$OUT" && ok "the third rerun deny says it is the last" || no "third rerun deny: $OUT"
OUT="$(dbash "$DR" d1 'bin/ci')"
[ -z "$OUT" ] && ok "after 3 rerun denies the run goes through, so a session can't get stuck" || no "fourth rerun still denied: $OUT"
dg "$DR" d2 Read '{"file_path":"x"}' > /dev/null
set_result "$DR" 1 "$(date +%s)" "bin/ci"
OUT="$(dg "$DR" d2 Read "$(jq -nc --arg p "$DEBUG_MD" '{file_path:$p}')")"
OUT="$(dbash "$DR" d2 'bin/ci')"
[ -z "$OUT" ] && ok "once DEBUG.md is read, a rerun goes through" || no "rerun after reading DEBUG.md denied: $OUT"
set_result "$DR" 1 "$(( $(date +%s) + 60 ))" "bin/ci"
OUT="$(dbash "$DR" d2 'bin/ci')"
denied "$OUT" && grep -q "deny 1 of 3" <<< "$OUT" && ok "a new red run after the read fires DEBUG again, with a fresh count" || no "second red run not gated: $OUT"
set_result "$DR" 0 "$(( $(date +%s) + 61 ))" "bin/ci"
OUT="$(dbash "$DR" d2 'bin/ci')"
[ -z "$OUT" ] && ok "a green last run is quiet" || no "green run gated: $OUT"
set_result "$DR" 1 "$(( $(date +%s) - 100 ))" "bin/ci"
OUT="$(dbash "$DR" d3 'bin/ci')"
[ -z "$OUT" ] && ok "a red run from before this context started isn't this context's to debug" || no "stale red run gated a new session: $OUT"
set_result "$DR" 1 "$(( $(date +%s) + 120 ))" "bin/ci > /tmp/ci.log 2>&1"
OUT="$(dg "$DR" d4 Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "GUARDRAILS FIRST" <<< "$OUT" && grep -q "DEBUG FIRED" <<< "$OUT" && grep -q "/tmp/ci.log" <<< "$OUT" &&
  ok "an edit deny for unloaded guardrails carries the DEBUG reminder too" || no "edit deny lacks the DEBUG note: $OUT"
dg "$DR" d4 Read "$(jq -nc --arg p "$DEBUG_MD" '{file_path:$p}')" > /dev/null
TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$DR" bash "$HOOKS/guardrails_gate.sh" <<< '{"session_id":"d4","hook_event_name":"SessionStart","source":"compact"}' > /dev/null
OUT="$(dbash "$DR" d4 'bin/ci')"
denied "$OUT" && grep -q "DEBUG FIRED" <<< "$OUT" && ok "compaction drops DEBUG.md from context, so a pending red run fires again" || no "red run not re-armed after compaction: $OUT"
PY="$(mkrepo "$(jq -cn '{stack:{name:"python",impl_dirs:["app"],test_command:"pytest"}}')")"
dbash "$PY" p1 'ls' > /dev/null
set_result "$PY" 1 "$(( $(date +%s) + 2 ))" "pytest tests/test_a.py > py.log 2>&1"
OUT="$(dbash "$PY" p1 'python -m pytest tests/test_a.py -x')"
denied "$OUT" && grep -q "py.log" <<< "$OUT" && ok "python: a pytest rerun after a red run is denied, naming py.log" || no "python rerun: $OUT"
NODE="$(mkrepo "$(jq -cn '{stack:{name:"node",impl_dirs:["src"],test_command:"npm test"}}')")"
dbash "$NODE" n1 'ls' > /dev/null
set_result "$NODE" 1 "$(( $(date +%s) + 2 ))" "npm test"
OUT="$(dbash "$NODE" n1 'npx vitest run src/a.test.ts')"
denied "$OUT" && grep -q "harness-test-run.log" <<< "$OUT" && ok "node: a vitest rerun is denied, and with no redirect the harness log is named" || no "node rerun: $OUT"
printf '{"components":{"guardrails_gate":false},"stack":{"name":"node","test_command":"npm test"}}' > "$NODE/.claude/harness.json"
OUT="$(dbash "$NODE" n1 'npm test')"
[ -z "$OUT" ] && ok "components.guardrails_gate:false turns the DEBUG check off too" || no "DEBUG check ignores the toggle: $OUT"
rm -rf "$DR" "$PY" "$NODE"

# ---- guardrails_gate: production commands wait for the skill ----
PR="$(mkrepo '{"components":{}}')"
pgate() { dbash "$PR" "pq-$(printf '%s' "$1" | cksum | cut -d' ' -f1)" "$1"; }
for c in 'kamal app exec "bin/rails runner '"'"'puts 1'"'"'"' 'bin/kamal -d production deploy' 'bundle exec kamal --verbose app exec -i bash' 'kamal console' \
  'fly deploy' 'flyctl ssh console -a web' 'heroku run rails c -a web' 'bundle exec cap production deploy' \
  'terraform -chdir=infra apply -auto-approve' 'kubectl -n prod exec -it web -- sh' 'cd app && kamal deploy'; do
  OUT="$(pgate "$c")"
  denied "$OUT" && grep -q "PROD COMMAND (deny 1 of 3)" <<< "$OUT" && ok "a remote command waits for guardrails: $c" || no "prod command let through: $c -> $OUT"
done
for c in 'kamal app logs -f' 'kamal version' 'fly status' 'heroku logs --tail' 'terraform plan' 'kubectl get pods' 'aws s3 ls' 'ssh dev-box' 'echo "kamal deploy"' 'grep -n kamal config/deploy.yml'; do
  OUT="$(pgate "$c")"
  [ -z "$OUT" ] && ok "a read-only or unrelated command isn't gated: $c" || no "gated: $c -> $OUT"
done
OUT="$(dbash "$PR" pk 'kamal app exec "bin/rails runner '"'"'puts 1'"'"'"')"
grep -q "Load harness:guardrails, then read RUNTIME.md" <<< "$OUT" && ! grep -q "Writing a note" <<< "$OUT" && ok "the prod deny says load guardrails, then read RUNTIME.md" || no "prod deny text: $OUT"
dg "$PR" pk Skill '{"skill":"harness:guardrails"}' > /dev/null
OUT="$(dbash "$PR" pk 'kamal app exec "bin/rails runner '"'"'puts 1'"'"'"')"
[ -z "$OUT" ] && ok "rails: once guardrails loads, the same kamal app exec goes through" || no "prod command still denied after load: $OUT"
for _ in 1 2 3; do dbash "$PR" pb 'fly deploy' > /dev/null; done
OUT="$(dbash "$PR" pb 'fly deploy')"
[ -z "$OUT" ] && ok "after 3 prod denies the command goes through, so a session can't get stuck" || no "fourth prod command denied: $OUT"
OUT="$(dg "$PR" pb Edit '{"file_path":"app/x.rb"}')"
denied "$OUT" && grep -q "1 of 3" <<< "$OUT" && ok "prod denies don't use up the file-edit denies" || no "prod denies spent the edit budget: $OUT"
printf '{"guardrails_gate":{"prod_commands":["ssh prod-db"]}}' > "$PR/.claude/harness.json"
OUT="$(dbash "$PR" pr1 'ssh prod-db "tail -f log/production.log"')"
denied "$OUT" && grep -q "ssh prod-db" <<< "$OUT" && ok "a repo's own prod_commands pattern is gated" || no "repo prod pattern not gated: $OUT"
OUT="$(dbash "$PR" pr2 'kamal deploy')"
denied "$OUT" && ok "a repo's own patterns add to the defaults" || no "defaults dropped by a repo pattern: $OUT"
printf '{"guardrails_gate":{"prod_defaults":false}}' > "$PR/.claude/harness.json"
OUT="$(dbash "$PR" pr3 'kamal deploy')"
[ -z "$OUT" ] && ok "guardrails_gate.prod_defaults:false drops the default list" || no "defaults still on: $OUT"
err="$(TMPDIR="$GG_TMP" CLAUDE_PROJECT_DIR="$PR" bash "$HOOKS/guardrails_gate.sh" 2>&1 >/dev/null <<< \
  "$(jq -nc --arg d "$PR" '{session_id:"quiet",tool_name:"Read",tool_input:{file_path:"x"},cwd:$d}')")"
[ -z "$err" ] && ok "a tool call with no test run recorded leaves stderr empty" || no "gate wrote to stderr: $err"
rm -rf "$PR"

printf '{"components":{"guardrails_gate":false}}' > "$R/.claude/harness.json"
OUT="$(run_gg s5 Edit '{"file_path":"app/x.rb"}')"
[ -z "$OUT" ] && ok "components.guardrails_gate:false turns it off" || no "toggle off still denied: $OUT"
rm -rf "$R" "$GG_TMP"

# ---- commit_gate (PreToolUse/PostToolUse) ----
echo "commit_gate:"
CG_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-cgtest.XXXXXX")"
if ! command -v caffeinate > /dev/null; then   # macOS only; a test below runs the suite under it
  mkdir "$CG_TMP/bin"; printf '#!/bin/sh\nwhile [ "${1#-}" != "$1" ]; do shift; done\nexec "$@"\n' > "$CG_TMP/bin/caffeinate"
  chmod +x "$CG_TMP/bin/caffeinate"; PATH="$PATH:$CG_TMP/bin"
fi
R="$(mkrepo "$(jq -cn '{components:{verification_gate:true},stack:{impl_dirs:["lib"],test_command:"bash t.sh"}}')")"
cat > "$R/t.sh" <<EOF
echo run >> "$CG_TMP/runs"
[ -f "$CG_TMP/red" ] && { echo "3 runs, 1 failures"; exit 1; }
echo "3 runs, 3 assertions, 0 failures"
EOF
printf 'v1\n' > "$R/lib/a.rb"
git -C "$R" add -A && git -C "$R" commit -qm base
# Same size, same stat as the index entry: only the index's own mtime tells git to re-read the file.
touch -t 202001010000 "$R/lib/a.rb"; git -C "$R" add lib/a.rb; touch -t 202001010000 "$R/.git/index"
printf 'v9\n' > "$R/lib/a.rb"; touch -t 202001010000 "$R/lib/a.rb"
git -C "$R" ls-tree "$(. "$HOOKS/_harness_lib.sh"; harness_worktree_tree "$R")" lib/a.rb | grep -q "$(git -C "$R" hash-object lib/a.rb)" &&
  ok "the tree hash sees a same-size rewrite that git's stat cache would miss" || no "tree hash missed a same-size rewrite (stale stat cache)"
printf 'v1\n' > "$R/lib/a.rb"; git -C "$R" add lib/a.rb
run_cg() { # run_cg <event> <command> [background] -> hook stdout
  TMPDIR="$CG_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg e "$1" --arg c "$2" --argjson b "${3:-false}" --arg d "$R" \
      '{hook_event_name:$e,tool_name:"Bash",tool_input:{command:$c,run_in_background:$b},cwd:$d}')"
}
# The agent's test run as Claude Code would do it: through the gate, then the command the gate rewrote.
agent_run() { # agent_run <command> [background] -> what the run printed
  (cd "$R" && bash -c "$(jq -r '.hookSpecificOutput.updatedInput.command // "false"' <<< "$(run_cg PreToolUse "$@")")") < /dev/null 2>&1
}
runs() { [ -f "$CG_TMP/runs" ] && wc -l < "$CG_TMP/runs" | tr -d ' ' || echo 0; }

printf 'notes\n' > "$R/docs/notes.md"
OUT="$(run_cg PreToolUse 'git commit -am "docs"')"
[ -z "$OUT" ] && [ "$(runs)" = 0 ] && ok "a commit with no implementation change isn't gated" || no "docs-only commit gated: $OUT"
printf 'v2\n' > "$R/lib/a.rb"
OUT="$(run_cg PreToolUse 'git commit -am "change a"')"
denied "$OUT" && grep -q "run_in_background" <<< "$OUT" && [ "$(runs)" = 0 ] && ok "with no recorded pass, the commit is refused at once and the gate runs nothing itself" || no "untested commit: runs=$(runs) out=$OUT"
agent_run 'bash t.sh' true > /dev/null
OUT="$(run_cg PreToolUse 'git commit -am "change a"')"
[ -z "$OUT" ] && [ "$(runs)" = 1 ] && ok "a green background run counts, so the commit goes through on one suite run" || no "background run not counted: runs=$(runs) out=$OUT"

printf 'v3\n' > "$R/lib/a.rb"; : > "$CG_TMP/red"; agent_run 'bash t.sh' > /dev/null
OUT="$(run_cg PreToolUse 'cd '"$R"' && git add lib && git commit -m "v3"')"
denied "$OUT" && ok "a red suite doesn't open the commit" || no "red suite not denied: $OUT"
OUT="$(run_cg PreToolUse 'git commit -F - <<EOF
Fix "git push" docs
EOF')"
denied "$OUT" && ok "a commit with its message in a heredoc is still gated" || no "heredoc commit not gated: $OUT"

rm -f "$CG_TMP/red"
agent_run "time bash t.sh > $CG_TMP/ci.log 2>&1" > /dev/null
OUT="$(run_cg PreToolUse 'git commit -am "v3"')"
[ -z "$OUT" ] && grep -q "0 failures" "$CG_TMP/ci.log" && ok "a plain test_command run that exits 0 counts for its tree, redirect and all" || no "plain run not recorded: out=$OUT"

printf 'v4\n' > "$R/lib/a.rb"
(cd "$R" && bash "$HERE/run_tests.sh" -- 'bash t.sh 2>&1 | tail -3'; bash "$HERE/run_tests.sh" -- 'bash t.sh; echo "EXIT=$?"') > /dev/null 2>&1
(cd "$R" && bash "$HERE/run_tests.sh" -- "cd $CG_TMP && bash t.sh") > /dev/null 2>&1
: > "$CG_TMP/red"; agent_run 'bash t.sh' > /dev/null; rm -f "$CG_TMP/red"
cp "$R/t.sh" "$CG_TMP/t.keep"; printf 'sleep 30\n' > "$R/t.sh"
(cd "$R" && exec bash "$HERE/run_tests.sh" -- 'bash t.sh') < /dev/null > /dev/null 2>&1 & runner=$!
sleep 2; kill "$runner"; wait "$runner" 2>/dev/null; cp "$CG_TMP/t.keep" "$R/t.sh"
OUT="$(run_cg PreToolUse 'git commit -am "v4"')"
denied "$OUT" && ok "piped, '; echo', failed, stopped and outside-the-repo runs don't count as passes" || no "an untrustworthy run counted: $OUT"

touch "$R/.claude/.verification-warn"; before=$(runs)
OUT="$(run_cg PreToolUse 'git commit -am "v4"')"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && [ "$(runs)" = "$before" ] && ok ".verification-warn downgrades the gate to a warning that doesn't run the suite" || no "warn mode: runs=$(runs) out=$OUT"
rm -f "$R/.claude/.verification-warn"
jq '.components.commit_gate = false' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
OUT="$(run_cg PreToolUse 'git commit -am "v4"')"
[ -z "$OUT" ] && ok "components.commit_gate:false turns it off" || no "toggle off still gated: $OUT"
jq 'del(.components.commit_gate) | .components.verification_gate = false' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
OUT="$(run_cg PreToolUse 'git commit -am "v4"')"
[ -z "$OUT" ] && ok "off by default when verification_gate is off" || no "gated with verification_gate off: $OUT"
jq '.components.verification_gate = true' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"

agent_run 'bash t.sh' > /dev/null; before=$(runs)
git -C "$R" add -A && git -C "$R" commit -qm v4
OUT="$(run_cg PreToolUse 'git push -u origin feature')"
[ -z "$OUT" ] && [ "$(runs)" = "$before" ] && ok "a pass recorded before the commit covers the push" || no "push after green commit: runs=$(runs) out=$OUT"
printf 'rewritten by a commit hook\n' > "$R/bun.lock"
OUT="$(run_cg PreToolUse 'git push -u origin feature')"
[ -z "$OUT" ] && [ "$(runs)" = "$before" ] && ok "a lockfile changed after the commit doesn't rerun the suite for a push whose HEAD passed" || no "push reran the suite for an uncommitted lockfile: runs=$(runs) out=$OUT"
rm -f "$R/bun.lock"
printf 'v6\n' > "$R/lib/a.rb"
OUT="$(run_cg PreToolUse 'gh pr create --fill')"
[ -z "$OUT" ] && ok "a dirty working tree doesn't block a push when HEAD itself passed" || no "push of a tested HEAD denied: $OUT"
printf 'v5\n' > "$R/lib/a.rb"; git -C "$R" commit -qam v5; printf 'v6\n' > "$R/lib/a.rb"; before=$(runs)
OUT="$(run_cg PreToolUse 'gh pr create --fill')"
denied "$OUT" && grep -q "uncommitted implementation changes" <<< "$OUT" && [ "$(runs)" = "$before" ] && ok "an untested HEAD with uncommitted changes is denied without running the suite" || no "dirty push not denied: runs=$(runs) $OUT"
git -C "$R" checkout -q -- lib/a.rb

jq '.stack.test_timeout_sec = 900' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
OUT="$(TMPDIR="$CG_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< \
  "$(jq -nc --arg d "$R" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_use_id:"s1",cwd:$d,tool_input:{command:"caffeinate -i -s bash t.sh > /dev/null 2>&1",description:"run the suite",timeout:900000}}')")"
new_cmd="$(jq -r '.hookSpecificOutput.updatedInput.command // empty' <<< "$OUT")"
[[ "$new_cmd" == *"tools/run_tests.sh' --timeout 900 --wait 600 -- 'caffeinate -i -s bash t.sh > /dev/null 2>&1'"* ]] &&
  ok "a plain test run is rewritten to go through run_tests.sh with the configured timeout" || no "plain run not rewritten: $OUT"
[ "$(jq -r '.hookSpecificOutput.updatedInput | "\(.description)|\(.timeout)"' <<< "$OUT")" = "run the suite|900000" ] &&
  ok "the rewrite keeps the rest of the tool input" || no "rewrite dropped tool input fields: $OUT"
(cd "$CG_TMP" && bash -c "$new_cmd") && ok "the rewritten command runs the suite and exits 0 on green" || no "rewritten command failed on green"
: > "$CG_TMP/red"
(cd "$CG_TMP" && bash -c "$new_cmd") && no "rewritten command exited 0 on red" || ok "the rewritten command exits non-zero on red, so it can't be recorded as a pass"
rm -f "$CG_TMP/red"
# Auto mode refuses a call a hook rewrote; the agent then sends the rewritten command itself.
printf 'v7\n' > "$R/lib/a.rb"
OUT="$(run_cg PreToolUse "$new_cmd")"; (cd "$CG_TMP" && bash -c "$new_cmd") > /dev/null 2>&1
[ -z "$OUT" ] || no "resent rewrite rewritten again: $OUT"
OUT="$(run_cg PreToolUse 'git commit -am "v7"')"
[ -z "$OUT" ] && ok "a resent rewritten run counts for its tree" || no "resent rewrite not recorded: $OUT"
printf 'v8\n' > "$R/lib/a.rb"; : > "$CG_TMP/red"; extra="${new_cmd%\')}; true')"
rc=0; (cd "$CG_TMP" && bash -c "$extra") > /dev/null 2>&1 || rc=$?
OUT="$(run_cg PreToolUse 'git commit -am "v8"')"
[ "$rc" = 0 ] && denied "$OUT" && ok "a rewritten-looking run with an extra step inside doesn't count as a pass" || no "compound rewrite counted: $OUT"
rm -f "$CG_TMP/red"; git -C "$R" checkout -q -- lib/a.rb
jq '.stack.test_lock_wait_sec = 1' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
held_cmd="$(jq -r '.hookSpecificOutput.updatedInput.command' <<< "$(run_cg PreToolUse 'bash t.sh')")"
lockdir="$(git -C "$R" rev-parse --path-format=absolute --git-common-dir)/harness-test.lock"
mkdir "$lockdir" && printf '%s %s 600 %s\n' "$$" "$(date +%s)" "$(hostname)" > "$lockdir/owner"
before=$(runs); rc=0; (cd "$CG_TMP" && bash -c "$held_cmd") > /dev/null 2>&1 || rc=$?
[ "$rc" = 3 ] && [ "$(runs)" = "$before" ] && ok "while another suite holds the lock, the rewritten run waits and never runs alongside it" || no "rewritten run ignored the lock: rc=$rc runs=$(runs)"
rm -rf "$lockdir"
jq 'del(.stack.test_lock_wait_sec)' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
OUT="$(run_cg PreToolUse "cd \"$R\" && bash t.sh")"
(cd "$CG_TMP" && bash -c "$(jq -r '.hookSpecificOutput.updatedInput.command' <<< "$OUT")") && ok "a quoted cd survives the rewrite" || no "quoted cd broke the rewrite: $OUT"
OUT="$(run_cg PreToolUse 'tools/run_tests.sh --wait 60 -- bash t.sh')"
[ -z "$(jq -r '.hookSpecificOutput.updatedInput // empty' <<< "$OUT" 2>/dev/null)" ] && ok "a run already going through run_tests.sh isn't rewritten" || no "run_tests.sh run rewritten again: $OUT"
for c in 'bash t.sh 2>&1 | tail -3' 'bash t.sh; echo "EXIT=$?"' 'bash t.sh || true' 'cd lib && bash t.sh > ci.log 2>&1; echo "exit=$?" >> ci.log'; do
  OUT="$(run_cg PreToolUse "$c")"
  denied "$OUT" && grep -q "replaces its exit code" <<< "$OUT" && ok "a test run that hides its exit code is denied: $c" || no "masked run not denied: $c -> $OUT"
done
touch "$R/.claude/.verification-warn"
OUT="$(run_cg PreToolUse 'bash t.sh | tail -3')"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && ok ".verification-warn turns the masked-run deny into a warning" || no "masked run in warn mode: $OUT"
rm -f "$R/.claude/.verification-warn"
OUT="$(run_cg PreToolUse 'bash t.sh && git commit -am "x"')"
[ -z "$(jq -r '.hookSpecificOutput.updatedInput // empty' <<< "$OUT" 2>/dev/null)" ] && ok "a test run chained into a commit is gated as a commit, not rewritten as a test run" || no "commit chained after a test run was rewritten: $OUT"
jq '.stack.test_runners = ["bash n.sh"]' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"
printf 'echo "1 runs, 0 failures"\n' > "$R/n.sh"; printf 'v9\n' > "$R/lib/a.rb"
OUT="$(run_cg PreToolUse 'bash n.sh test/x > /dev/null 2>&1')"; agent_run 'bash n.sh test/x > /dev/null 2>&1' > /dev/null
grep -q "run_tests.sh" <<< "$OUT" && denied "$(run_cg PreToolUse 'git commit -am "v9"')" && ok "a narrow run of a stack.test_runners command goes through run_tests.sh but never counts as a pass" || no "narrow runner run: $OUT"
OUT="$(run_cg PreToolUse 'bash n.sh-watch')"
[ -z "$OUT" ] && ok "a runner matches whole words only" || no "runner prefix matched a longer word: $OUT"
rm -f "$R/n.sh"
jq 'del(.stack.test_runners)' "$R/.claude/harness.json" > "$CG_TMP/h.json" && cp "$CG_TMP/h.json" "$R/.claude/harness.json"

# What a run may count for when the tree moves underneath it, as it can in the background.
slow_suite() { printf '%s\necho "3 runs, 0 failures"\n' "$1" > "$R/t.sh"; }
slow_suite "printf 'edited\n' > lib/a.rb"; printf 'v10\n' > "$R/lib/a.rb"
note="$(agent_run 'bash t.sh')"; OUT="$(run_cg PreToolUse 'git commit -am "v10"')"
denied "$OUT" && grep -q "changed while the suite ran" <<< "$note" && ok "a run whose code changed underneath it doesn't count, and says so" || no "edited-under run counted: note=$note out=$OUT"
printf 'v10\n' > "$R/lib/a.rb"; OUT="$(run_cg PreToolUse 'git commit -am "v10"')"
denied "$OUT" && ok "nor does it count for the tree it started on" || no "edited-under run counted for its first tree: $OUT"
slow_suite "printf 'written by the suite\n' > bun.lock"; printf 'v11\n' > "$R/lib/a.rb"
agent_run 'bash t.sh' > /dev/null; OUT="$(run_cg PreToolUse 'git commit -am "v11"')"
[ -z "$OUT" ] && ok "a suite that rewrites a lockfile doesn't need a second run before the commit" || no "suite-written lockfile forced a rerun: $OUT"
rm -f "$R/bun.lock"; slow_suite "printf 'x\n' > config.yml"; printf 'v12\n' > "$R/lib/a.rb"
agent_run 'bash t.sh' > /dev/null; OUT="$(run_cg PreToolUse 'git commit -am "v12"')"
denied "$OUT" && ok "a config file that changed during the run isn't covered by it" || no "changed config counted: $OUT"
rm -f "$R/config.yml"
printf 'echo "0 runs, 0 failures"\n' > "$R/t.sh"
agent_run "bash t.sh > $CG_TMP/zero.log 2>&1" > /dev/null; OUT="$(run_cg PreToolUse 'git commit -am "v12"')"
denied "$OUT" && ok "a run of 0 tests doesn't count, even with its output redirected" || no "0-test run counted: $OUT"
git -C "$R" checkout -q -- t.sh lib/a.rb

# A red run is recorded however it was started, with the command the agent wrote (its redirect included).
red_run() { # red_run <repo> <command> [background bool] -> runs the gate's rewrite; echoes the recorded result
  local o
  o="$(TMPDIR="$CG_TMP" CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg d "$1" --arg c "$2" --argjson b "${3:-false}" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_use_id:"rr",cwd:$d,tool_input:{command:$c,run_in_background:$b}}')")"
  (cd "$1" && PATH="$1/bin:$PATH" bash -c "$(jq -r '.hookSpecificOutput.updatedInput.command // "false"' <<< "$o")") > /dev/null 2>&1
  cat "$(git -C "$1" rev-parse --path-format=absolute --git-dir)/harness-test-result" 2>/dev/null
}
stub() { mkdir -p "$1/bin"; printf '#!/bin/sh\necho "%s"; exit 1\n' "$3" > "$1/bin/$2"; chmod +x "$1/bin/$2"; }
SR="$(mkrepo "$(jq -cn '{components:{verification_gate:true},stack:{name:"rails",impl_dirs:["app"],test_command:"bin/ci"}}')")"
stub "$SR" ci "1 example, 1 failure"; mkdir -p "$SR/bin"; mv "$SR/bin/ci" "$SR/bin/ci.real"; printf '#!/bin/sh\nexec "$(dirname "$0")/ci.real"\n' > "$SR/bin/ci"; chmod +x "$SR/bin/ci"
res="$(red_run "$SR" 'bin/ci > ci.log 2>&1' true)"
[[ "$res" == 1$'\t'*$'\t''bin/ci > ci.log 2>&1' ]] && grep -q "1 failure" "$SR/ci.log" && ok "rails: a backgrounded \`bin/ci > log 2>&1\` red run is recorded with its redirect, and the log keeps the output" || no "rails background red run: result=[$res]"
stub "$SR" rspec "Failed examples: rspec ./spec/a_spec.rb:3"
res="$(red_run "$SR" 'rspec spec/a_spec.rb')"
[[ "$res" == 1$'\t'*$'\t''rspec spec/a_spec.rb' ]] && ok "rails: a narrow rspec rerun from the preset's runners is recorded red" || no "rails narrow rspec: result=[$res]"
PR="$(mkrepo "$(jq -cn '{components:{verification_gate:true},stack:{name:"python",impl_dirs:["app"],test_command:"pytest"}}')")"
stub "$PR" pytest "1 failed, 2 passed"
res="$(red_run "$PR" 'pytest tests/test_a.py > py.log 2>&1' true)"
[[ "$res" == 1$'\t'*$'\t''pytest tests/test_a.py > py.log 2>&1' ]] && ok "python: a backgrounded narrow pytest red run is recorded" || no "python red run: result=[$res]"
OUT="$(TMPDIR="$CG_TMP" CLAUDE_PROJECT_DIR="$PR" bash "$HOOKS/commit_gate.sh" <<< "$(jq -nc --arg d "$PR" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$d,tool_input:{command:"pytest -q | tail -5"}}')")"
denied "$OUT" && ok "python: a piped pytest run is denied" || no "python masked run: $OUT"
NR="$(mkrepo "$(jq -cn '{components:{verification_gate:true},stack:{name:"node",impl_dirs:["src"],test_command:"npm test"}}')")"
stub "$NR" npx "Tests: 1 failed, 4 passed"
res="$(red_run "$NR" 'npx jest src/a.test.js')"
[[ "$res" == 1$'\t'*$'\t''npx jest src/a.test.js' ]] && ok "node: a narrow npx jest red run is recorded" || no "node red run: result=[$res]"
res="$(cd "$NR" && bash "$HERE/run_tests.sh" --timeout 1 -- sleep 5 > /dev/null 2>&1; cat "$(git -C "$NR" rev-parse --path-format=absolute --git-dir)/harness-test-result")"
[[ "$res" == 4$'\t'*$'\t''sleep 5' ]] && ok "a run killed at its timeout is recorded as exit 4" || no "timeout not recorded: [$res]"
rm -rf "$SR" "$PR" "$NR"

printf 'v13\n' > "$R/lib/a.rb"
for c in 'echo "git commit -am x"' 'git commit --dry-run -a' 'git log --oneline -3'; do
  OUT="$(run_cg PreToolUse "$c")"
  [ -z "$OUT" ] && ok "not a commit or push: $c" || no "gated a non-ship command: $c"
done
for c in "${OTHER_SPELLINGS[@]}"; do
  denied "$(run_cg PreToolUse "$c")" && ok "an untested commit is refused however it is spelled: ${c//$'\n'/\\n}" || no "untested commit let through: $c"
done
git -C "$R" checkout -q -- lib/a.rb

ships() { # ships <"kind dir, kind dir" or ""> <command>: what it ships and from where, run in /w; "?" can't be read
  local got; got="$(. "$HOOKS/_harness_lib.sh"
    git() { printf '%s\n' "${2%/.}"; }   # every directory is the top of its own repo
    harness_ship_targets "$2" /w | awk -F'\t' '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $1, ($2 == "ok" ? $3 : "?") }')"
  [ "$got" = "$1" ] && ok "ships [${1:-nothing}]: ${2//$'\n'/\\n}" || no "ships: want [$1], got [$got]: ${2//$'\n'/\\n}"
}
ships 'commit /w' "sh -lc 'git commit -am x'"
ships 'commit /w' 'git commit -am x -- --dry-run'
ships 'commit /w' 'git commit -m "--dry-run"'
ships 'commit /a b' 'git -C "/a b" commit -am x'
ships 'commit /a' 'git --no-pager -C /a commit -am x'
ships 'commit /a' 'bash -c "cd /a && git commit -am x"'
ships 'commit /w/sub' 'make && cd sub && git commit -am x'
ships 'commit /w' '(cd /a && make); git commit -am x'
ships "commit $HOME/p" 'cd "$HOME/p" && git commit -am x'
ships "commit $HOME/p" 'git -C ${HOME}/p commit -am x'
ships 'commit ?' 'cd "$HOME_WT" && git commit -am x'
ships 'commit ?' 'git -C "$D" commit -am x'
ships 'commit ?' 'cd "$(cat where)" && git commit -am x'
ships 'commit /w' 'cd "$(git rev-parse --show-toplevel)" && git commit -am x'
ships 'commit /w' 'pushd /a >/dev/null && make; popd >/dev/null; git commit -am x'
ships 'commit /w' 'cd /a && make && cd - && git commit -am x'
ships 'commit /a, commit /w' 'git -C /a commit -am n && git commit -am x'
ships 'commit /a, push /w' 'git -C /a commit -am n; git push'
ships 'commit /a, both /b' 'cd /a && git commit -am n && cd /b && git commit -am x && git push'
ships 'both /w' 'git push && git commit -am x && git push'
ships 'commit ?' 'cd "$PWD" && git commit -am x'
ships 'commit ?' 'bash -c "cd /b && git -C $PWD commit -am x"'
ships 'commit ?' 'cd "$(git rev-parse --show-toplevel)-wt" && git commit -am x'
ships 'commit ?' 'cd "$(git rev-parse --show-toplevel) copy" && git commit -am x'
ships 'commit ?' 'cd "$(git rev-parse --show-toplevel)"-wt && git commit -am x'
ships 'commit ?' 'git -C $(git rev-parse --show-toplevel)/../b commit -am x'
ships 'commit ?' 'git init -q /tmp/z; git -C "$W" commit -am x'
ships 'commit ?' 'cd "$(mktemp -d)" && git init -q && cd "$(cat where)" && git commit -am x'
ships 'commit ?' 'git clone -q url "$T" && cd "$T/../b" && git commit -am x'
ships '' 'cd "$(mktemp -d)" && git init -q -b main . && git commit -qm x'
ships '' 'git clone -q --depth 1 url "$T/c" && cd "$T/c/" && git commit -qm x'
ships '' 'git init -q "$T" && git -C "$T" commit -qm x'
ships 'commit /w' $'cat <<\'END-OF-MSG\' > /dev/null\nhi\nEND-OF-MSG\ngit commit -am x'
ships 'commit /w' $'cat <<END.1 > /dev/null\ndon\'t\nEND.1\ngit commit -am x'
ships 'commit /w' $'cat <<"END OF MSG" > /dev/null\ndon\'t\nEND OF MSG\ngit commit -am x'
ships 'commit /w' $'git \\\n  commit -am x'
ships 'commit /w' '"git" "commit" -am x'
ships 'commit /w' 'env X=1 git -c user.name="A B" commit -am x'
ships 'commit /w' 'git 2>/dev/null commit -am x'
ships 'commit /w' 'eval "git commit -am x"'
ships 'commit /w' 'echo "$(git commit -am x)"'
ships 'commit /w' 'x=`git commit -am x`'
ships 'commit /w' 'GIT=git; $GIT commit -am x'
ships 'commit /w' 'S=commit; git $S -am x'
ships 'commit /w' 'bash <<< "git commit -am x"'
ships 'commit /w' $'# don\'t stop here\ngit commit -am x'
ships 'commit /w' $'echo $((1<<n))\ngit commit -am x'
ships 'commit /w' $'git commit -m "$(cat <<\'EOF\'\nDon\'t (yet): "git push"\nbody )\nEOF\n)"'
ships 'commit /w' 'git push && git commit -am x'
ships 'push /w' 'git --no-pager push'
ships 'push /w' 'gh -R o/r pr create --fill'
ships 'push /a' 'cd /a && gh pr new --fill'
ships 'push /w' $'gh pr create --body "$(cat <<\'EOF\'\nRun git commit\nEOF\n)"'
ships '' 'git push --dry-run 2>&1 | tail'
ships '' 'git log --grep "git commit"'
ships '' 'git stash push'
ships '' 'rg "git commit" docs # git commit'
ships '' $'cat > n.md <<EOF\ngit commit\nEOF'

NOTES="$(mkrepo '{}')"; printf 'n\n' > "$NOTES/docs/n.md"
mkdir "$CG_TMP/plain"
printf 'v14\n' > "$R/lib/a.rb"
for c in 'cd DIR | cat; git commit -am x' 'cd DIR & git commit -am x' 'cd DIR/missing || true; git commit -am x' \
         'if false; then cd DIR; fi; git commit -am x' '[ -d /nope ] && cd DIR; git commit -am x'; do
  denied "$(run_cg PreToolUse "${c//DIR/$CG_TMP/plain}")" && ok "naming a folder that isn't a repo doesn't skip the gate: $c" || no "gate skipped: $c"
done
OUT="$(run_cg PreToolUse "git -C $NOTES commit -am n && git commit -am x")"
denied "$OUT" && grep -qF "the repo at $R" <<< "$OUT" && ok "with commits in two repos, the second is checked too, and the refusal names it" || no "second repo not checked: $OUT"
git -C "$R" commit -qam untested
OUT="$(run_cg PreToolUse "git -C $NOTES commit -am n && git push")"
denied "$OUT" && ok "so is a push after a commit in another repo" || no "push after another repo's commit: $OUT"
git -C "$R" reset -q --soft HEAD~1; git -C "$R" reset -q
[ -z "$(run_cg PreToolUse "git -C $NOTES commit -am n")" ] && ok "a commit in another repo alone isn't held to this one's tests" || no "notes commit held"
for c in "mkdir DIR/new && cd DIR/new && git init -q && git commit -qm x" "git clone -q url DIR/copy && cd DIR/copy && git commit -qm x" \
         "cd DIR/gone && git clone -q https://x.test/o/r.git && cd r && git commit -qm x" \
         'T=$(mktemp -d); cd "$T" && git init -q && git commit -qm x'; do
  [ -z "$(run_cg PreToolUse "${c//DIR/$CG_TMP}")" ] && ok "nor is one in a repo the command creates: $c" || no "commit in a new repo held: $c"
done
for c in "git init -q DIR/z; cd DIR/missing; git commit -am x" "git clone -q url DIR/z || true; cd DIR/plain | true; git commit -am x"; do
  denied "$(run_cg PreToolUse "${c//DIR/$CG_TMP}")" && ok "creating some other repo doesn't skip the gate: $c" || no "gate skipped: $c"
done
OUT="$(run_cg PreToolUse "git -C $NOTES commit -am n && git -C \"\$D\" commit -am x")"
denied "$OUT" && grep -q "can't tell which repo" <<< "$OUT" && ! grep -q "about the repo at" <<< "$OUT" \
  && ok "a folder it can't read after another repo's commit is refused without naming a repo" || no "unreadable second repo: $OUT"
mkdir "$CG_TMP/crash"
printf '#!/bin/bash\n[[ "$*" == *ship_command.awk* ]] && exit 139\nexec %q "$@"\n' "$(command -v awk)" > "$CG_TMP/crash/awk"; chmod +x "$CG_TMP/crash/awk"
git -C "$R" checkout -q -- lib/a.rb
OUT="$(PATH="$CG_TMP/crash:$PATH" run_cg PreToolUse 'git commit -am x')"
denied "$OUT" && grep -q "can't tell which repo" <<< "$OUT" && ok "a command that crashes the reader is refused" || no "reader crash let the commit through: $OUT"
[ -z "$(PATH="$CG_TMP/crash:$PATH" run_cg PreToolUse 'ls -la')" ] && ok "a command without git in it never reaches the reader" || no "ls refused after a reader crash"
OUT="$(run_cg PreToolUse 'cd "$WT" && git commit -am x')"
denied "$OUT" && grep -q "written out" <<< "$OUT" && ok "a commit from a folder in a variable is refused, asking for the folder" || no "unreadable folder: $OUT"
norepo_cg() { # norepo_cg <command>: the session's folder isn't in a repo
  TMPDIR="$CG_TMP" CLAUDE_PROJECT_DIR="$CG_TMP/plain" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$1" --arg d "$CG_TMP/plain" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}
OUT="$(norepo_cg 'cd "$WT" && git commit -am x')"
denied "$OUT" && grep -q "written out" <<< "$OUT" && ok "nor does it pass when the session's folder isn't a repo" || no "unreadable folder outside a repo: $OUT"
[ -z "$(norepo_cg "git -C $NOTES commit -am n")" ] && [ -z "$(norepo_cg 'git commit -am x')" ] \
  && ok "there, a folder that can be read is checked by its own settings" || no "readable folder held outside a repo"
git -C "$R" update-ref refs/remotes/origin/main HEAD
printf 'v16\n' > "$R/lib/a.rb"; git -C "$R" commit -qam untested; printf 'n\n' >> "$R/docs/notes.md"
[ -z "$(run_cg PreToolUse 'git commit -am docs')" ] && ok "a docs commit on top of an untested commit goes through" || no "docs commit held"
denied "$(run_cg PreToolUse 'git commit -am docs && git push')" && ok "but not with a push, which ships the untested one too" || no "an untested commit was pushed behind a docs commit"
denied "$(run_cg PreToolUse 'git push && git -C lib commit -am docs && git push')" && ok "even when the commit is made from a subfolder, between two pushes" || no "the push after a subfolder commit wasn't checked"
printf 'v17\n' > "$R/lib/a.rb"; agent_run 'bash t.sh' > /dev/null
[ -z "$(run_cg PreToolUse 'git add -A && git commit -m x && git push')" ] && ok "tested code can be committed and pushed in one command" || no "tested commit and push held"
git -C "$R" update-ref -d refs/remotes/origin/main; git -C "$R" reset -q --hard HEAD~1
touch "$R/.claude/.verification-warn"; OUT="$(run_cg PreToolUse 'cd "$WT" && git commit -am x')"; rm "$R/.claude/.verification-warn"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && ok ".verification-warn makes that a warning" || no "unreadable folder in warn mode: $OUT"
for f in 'café.rb' 'two words.rb'; do
  printf 'v1\n' > "$R/lib/$f"
  denied "$(run_cg PreToolUse 'git add -A && git commit -m x')" && ok "an untested change to lib/$f is refused" || no "untested lib/$f committed"
  rm "$R/lib/$f"
done
printf 'v15\n' > "$R/lib/a.rb"; mkdir "$R/zz"; long="$(printf 'n%.0s' {1..150})"
(cd "$R/zz" && for i in {1..1500}; do : > "$i-$long"; done)
denied "$(run_cg PreToolUse 'git commit -am x')" && ok "nor does a list of 1500 untracked files hide one" || no "a long file list hid the untested change"
rm -rf "$R/zz" "$NOTES"; git -C "$R" checkout -q -- lib/a.rb

cg_pre="$(jq -r '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | test("commit_gate")) | .timeout][0] // empty' "$HOOKS/hooks.json")"
[ "$cg_pre" = 600 ] && ok "hooks.json routes Bash PreToolUse to the gate, with room for the security scanners" || no "commit_gate routing: pre timeout=$cg_pre"
rm -rf "$R" "$CG_TMP"

# ---- commit_gate: a commit that adds a secret is refused, with or without gitleaks ----
echo "commit_gate secrets:"
SK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-sktest.XXXXXX")"
mkdir -p "$SK_TMP/bin"; ln -s "$(command -v jq)" "$SK_TMP/bin/jq"
SR="$(mkrepo '{"components":{"verification_gate":true}}')"
printf 'readme\n' > "$SR/docs/a.md"; git -C "$SR" add -A && git -C "$SR" commit -qm base
token="ghp_$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36)"
run_sk() { # run_sk <PATH> <command>
  PATH="$1" TMPDIR="$SK_TMP" CLAUDE_PROJECT_DIR="$SR" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$2" --arg d "$SR" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}
scanners=("$SK_TMP/bin:/usr/bin:/bin")
command -v gitleaks >/dev/null && scanners=("$PATH" "${scanners[@]}")
for p in "${scanners[@]}"; do
  [ "$p" = "$PATH" ] && via=gitleaks || via="built-in patterns"
  printf 'token = "%s"\n' "$token" >> "$SR/docs/a.md"
  OUT="$(run_sk "$p" 'git commit -am "docs"')"
  denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ! grep -qF "$token" <<< "$OUT" &&
    ok "($via) a docs-only commit that adds a token is refused, naming the file but not the token" || no "($via) token commit: $OUT"
  git -C "$SR" checkout -q -- docs/a.md
  body="$(LC_ALL=C tr -dc 'A-Za-z0-9+/' < /dev/urandom | head -c 64)"
  printf '%s\n%s\n%s\n' "-----BEGIN RSA PRIVATE KEY""-----" "$body" "-----END RSA PRIVATE KEY""-----" > "$SR/deploy.pem"
  OUT="$(run_sk "$p" 'git add -A && git commit -m "add key"')"
  denied "$OUT" && grep -q "deploy.pem" <<< "$OUT" && ok "($via) a new untracked file holding a private key is refused" || no "($via) untracked key: $OUT"
  rm -f "$SR/deploy.pem"
  for f in 'café.md' 'a|b & c.md' '[ab].md' 'a*.md' '?.md'; do  # docs/a.md is tracked
    printf 'token = "%s"\n' "$token" > "$SR/docs/$f"
    OUT="$(run_sk "$p" 'git add -A && git commit -m "docs"')"
    denied "$OUT" && jq -r '.hookSpecificOutput.permissionDecisionReason' <<< "$OUT" | grep -qF "docs/$f:" &&
      ok "($via) a token in \"$f\" is refused" || no "($via) token in \"$f\": $OUT"
    rm -f "$SR/docs/$f"
  done
  printf 'token = "%s"\n' "$token" > "$SR/:docs"
  OUT="$(run_sk "$p" 'git add -A && git commit -m "docs"')"
  denied "$OUT" && grep -q '  :docs: ' <<< "$OUT" && ok "($via) a token in a root file named :docs is refused" || no "($via) token in :docs: $OUT"
  rm -f "$SR/:docs"
  printf '++ token = "%s"\n' "$token" >> "$SR/docs/a.md"
  OUT="$(run_sk "$p" 'git commit -am "docs"')"
  denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "($via) a token on a line starting with ++ is refused" || no "($via) token after ++: $OUT"
  git -C "$SR" checkout -q -- docs/a.md
  printf '\200\ntoken = "%s"\n' "$token" >> "$SR/docs/a.md"
  OUT="$(LC_ALL=en_US.UTF-8 run_sk "$p" 'git commit -am "docs"')"
  denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "($via) a token after a line that isn't valid UTF-8 is refused" || no "($via) token missed after invalid UTF-8: $OUT"
  git -C "$SR" checkout -q -- docs/a.md
  printf 'token = "%s"\n' "$token" >> "$SR/docs/a.md"; git -C "$SR" config diff.external true
  OUT="$(run_sk "$p" 'git commit -am "docs"')"
  denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "($via) a token is refused when git uses an external diff tool" || no "($via) token missed with diff.external: $OUT"
  git -C "$SR" config --unset diff.external
  for attr in -diff binary; do
    echo "docs/a.md $attr" > "$SR/.gitattributes"
    OUT="$(run_sk "$p" 'git commit -am "docs"')"
    denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "($via) a token is refused in a file marked $attr" || no "($via) token missed in a file marked $attr: $OUT"
  done
  rm -f "$SR/.gitattributes"; git -C "$SR" checkout -q -- docs/a.md
  printf 'one\ntwo\n' > "$SR/docs/y.md"; git -C "$SR" add docs/y.md; git -C "$SR" commit -qm y
  printf 'token = "%s"\n' "$token" >> "$SR/docs/a.md"
  for last in clean empty shortened; do
    case "$last" in clean) echo hi > "$SR/docs/z.md" ;; empty) : > "$SR/docs/z.md" ;; shortened) echo one > "$SR/docs/y.md" ;; esac
    OUT="$(run_sk "$p" 'git add -A && git commit -m "docs"')"
    denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "($via) a token is refused when a later file is $last" || no "($via) token missed, later file $last: $OUT"
    rm -f "$SR/docs/z.md"; git -C "$SR" checkout -q -- docs/y.md
  done
  git -C "$SR" checkout -q -- docs/a.md
  printf 'token = "%s" # gitleaks:allow\n' "$token" >> "$SR/docs/a.md"
  OUT="$(run_sk "$p" 'git commit -am "fixture"')"
  [ -z "$OUT" ] && ok "($via) a line marked gitleaks:allow passes" || no "($via) gitleaks:allow refused: $OUT"
  git -C "$SR" checkout -q -- docs/a.md
done
printf 'token = "%s"\n' "$token" >> "$SR/docs/a.md"
for c in "${OTHER_SPELLINGS[@]}"; do
  OUT="$(run_sk "${scanners[0]}" "$c")"
  denied "$OUT" && grep -q "docs/a.md" <<< "$OUT" && ok "a secret is refused however the commit is spelled: ${c//$'\n'/\\n}" || no "secret let through: $c -> $OUT"
done
git -C "$SR" checkout -q -- docs/a.md
printf 'token = "%s" # gitleaks:allow\n' "$token" >> "$SR/docs/a.md"; git -C "$SR" commit -qam fixture
sed -i.bak '/gitleaks:allow/d' "$SR/docs/a.md"; rm -f "$SR/docs/a.md.bak"
OUT="$(run_sk "${scanners[0]}" 'git commit -am "remove the token"')"
[ -z "$OUT" ] && ok "a commit that removes a secret isn't refused" || no "removal refused: $OUT"
git -C "$SR" checkout -q -- docs/a.md; decrypting_diffs "$SR" '*.enc'
echo 'none' | rot13 > "$SR/docs/creds.enc"; git -C "$SR" add -A; git -C "$SR" commit -qm creds
echo "token = \"$token\"" | rot13 > "$SR/docs/creds.enc"
OUT="$(run_sk "${scanners[0]}" 'git commit -am "add a credential"')"
[ -z "$OUT" ] && ok "a secret inside an encrypted file isn't refused" || no "encrypted secret refused: $OUT"
git -C "$SR" checkout -q -- docs/creds.enc
touch "$SR/.claude/.verification-warn"; printf 'token = "%s"\n' "$token" >> "$SR/docs/a.md"
OUT="$(run_sk "${scanners[0]}" 'git commit -am "x"')"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && ok ".verification-warn downgrades the secrets check to a warning" || no "secrets warn mode: $OUT"
rm "$SR/.claude/.verification-warn"; printf '{"components":{"verification_gate":false}}' > "$SR/.claude/harness.json"
OUT="$(run_sk "${scanners[0]}" 'git commit -am "x"')"
denied "$OUT" && ok "the secrets check runs with verification_gate off" || no "secret allowed with verification_gate off: $OUT"
printf '{"components":{"commit_gate":false}}' > "$SR/.claude/harness.json"
OUT="$(run_sk "${scanners[0]}" 'git commit -am "x"')"
[ -z "$OUT" ] && ok "components.commit_gate:false turns the secrets check off" || no "commit_gate false still scanned: $OUT"
command -v gitleaks >/dev/null || echo "  (gitleaks is not installed: only the built-in patterns were tested)"
rm -rf "$SK_TMP" "$SR"

# ---- commit_gate: the stack's security scanners run on the commit that touches what they check ----
echo "commit_gate security scans:"
SC_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-sctest.XXXXXX")"; mkdir -p "$SC_TMP/bin"
stub() { # stub <path> <name>: logs its call, fails while $SC_TMP/fail-<name> exists
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\n[ -f "%s/fail-%s" ] && { echo "%s found: SQL injection in app/x.rb"; exit 3; }\nexit 0\n' \
    "$2" "$SC_TMP" "$SC_TMP" "$2" "$2" > "$1"; chmod +x "$1"
}
for t in npm bandit pip-audit govulncheck; do stub "$SC_TMP/bin/$t" "$t"; done
called() { grep -q "^$1" "$SC_TMP/calls" 2>/dev/null; }
run_sc() { # run_sc <repo> <command>
  : > "$SC_TMP/calls"
  PATH="$SC_TMP/bin:$PATH" TMPDIR="$SC_TMP" CLAUDE_PROJECT_DIR="$1" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$2" --arg d "$1" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}
RR="$(mkrepo '{"components":{"verification_gate":true},"stack":{"name":"rails","impl_dirs":["app"],"test_command":"true"}}')"
mkdir -p "$RR/bin" "$RR/config"; stub "$RR/bin/brakeman" brakeman; stub "$RR/bin/bundler-audit" bundler-audit
printf 'gems\n' > "$RR/Gemfile.lock"; git -C "$RR" add -A && git -C "$RR" commit -qm base
printf 'class X; end\n' > "$RR/app/x.rb"; : > "$SC_TMP/fail-brakeman"
OUT="$(run_sc "$RR" 'git add -A && git commit -m x')"
denied "$OUT" && grep -q "bin/brakeman" <<< "$OUT" && grep -q "SQL injection" <<< "$OUT" && ! called bundler-audit &&
  ok "rails: a brakeman warning on an app change refuses the commit and shows the finding" || no "brakeman deny: $OUT"
rm -f "$SC_TMP/fail-brakeman"
(cd "$RR" && bash "$HERE/run_tests.sh" -- true) > /dev/null 2>&1
OUT="$(run_sc "$RR" 'git add -A && git commit -m x')"
! denied "$OUT" && called brakeman && ok "rails: a clean brakeman run lets the commit through" || no "clean brakeman: $(cat "$SC_TMP/calls") $OUT"
rm "$RR/app/x.rb"; printf 'gems v2\n' > "$RR/Gemfile.lock"; : > "$SC_TMP/fail-bundler-audit"
OUT="$(run_sc "$RR" 'git commit -am deps')"
denied "$OUT" && grep -q "bin/bundler-audit" <<< "$OUT" && ! called brakeman &&
  ok "rails: a Gemfile.lock change runs bundler-audit, not brakeman" || no "bundler-audit: $(cat "$SC_TMP/calls") $OUT"
git -C "$RR" checkout -q -- Gemfile.lock; printf 'notes\n' > "$RR/docs/n.md"
OUT="$(run_sc "$RR" 'git add -A && git commit -m docs')"
[ -z "$OUT" ] && [ ! -s "$SC_TMP/calls" ] && ok "rails: a docs-only commit runs no scanner, so an old advisory can't block it" || no "docs commit scanned: $(cat "$SC_TMP/calls") $OUT"
rm "$RR/docs/n.md"; printf 'class X; end\n' > "$RR/app/x.rb"; : > "$SC_TMP/fail-brakeman"
jq '.stack.test_command = "bin/ci"' "$RR/.claude/harness.json" > "$SC_TMP/h.json" && cp "$SC_TMP/h.json" "$RR/.claude/harness.json"
run_sc "$RR" 'git add -A && git commit -m x' > /dev/null
! called brakeman && ok "rails: with bin/ci as test_command the gate leaves the scans to bin/ci" || no "scanned twice under bin/ci: $(cat "$SC_TMP/calls")"
rm -rf "$RR"

NR="$(mkrepo '{"components":{"verification_gate":true},"stack":{"name":"node","impl_dirs":["src"],"test_command":"true"}}')"
printf '{}\n' > "$NR/package-lock.json"; git -C "$NR" add -A && git -C "$NR" commit -qm base
printf '{"v":2}\n' > "$NR/package-lock.json"; : > "$SC_TMP/fail-npm"
OUT="$(run_sc "$NR" 'git commit -am deps')"
denied "$OUT" && grep -q "^npm audit --audit-level=high" "$SC_TMP/calls" && ok "node: a lockfile change runs npm audit and refuses on a finding" || no "npm audit: $(cat "$SC_TMP/calls") $OUT"
rm -rf "$NR"

PR2="$(mkrepo '{"components":{"verification_gate":true},"stack":{"name":"python","impl_dirs":["src","app"],"test_command":"true"}}')"
mkdir -p "$PR2/src"; printf 'x = 1\n' > "$PR2/src/a.py"; printf 'flask\n' > "$PR2/requirements.txt"
git -C "$PR2" add -A && git -C "$PR2" commit -qm base
printf 'x = 2\n' > "$PR2/src/a.py"; printf 'flask==3\n' > "$PR2/requirements.txt"; : > "$SC_TMP/fail-pip-audit"
OUT="$(run_sc "$PR2" 'git commit -am x')"
grep -q "^bandit -r -lll src app" "$SC_TMP/calls" && denied "$OUT" && grep -q "pip-audit -r requirements.txt" <<< "$OUT" &&
  ok "python: bandit scans the impl dirs and pip-audit checks a changed requirements.txt" || no "python scans: $(cat "$SC_TMP/calls") $OUT"
rm -rf "$PR2"

GR="$(mkrepo '{"components":{"verification_gate":true},"stack":{"name":"go","impl_dirs":["internal"],"test_command":"true"}}')"
printf 'module x\n' > "$GR/go.mod"; git -C "$GR" add -A && git -C "$GR" commit -qm base
printf 'h1:abc\n' > "$GR/go.sum"; : > "$SC_TMP/fail-govulncheck"
OUT="$(run_sc "$GR" 'git add -A && git commit -m deps')"
denied "$OUT" && grep -q "govulncheck ./..." <<< "$OUT" && ok "go: a new go.sum runs govulncheck and refuses on a finding" || no "govulncheck: $(cat "$SC_TMP/calls") $OUT"
touch "$GR/.claude/.verification-warn"
OUT="$(run_sc "$GR" 'git add -A && git commit -m deps')"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && ok ".verification-warn downgrades a scanner finding to a warning" || no "scan warn mode: $OUT"
rm -rf "$GR"

WR="$(mkrepo '{"components":{"verification_gate":true,"review_gate":true},"stack":{"name":"rails","impl_dirs":["app"],"test_command":"true"}}')"
mkdir -p "$WR/bin" "$WR/app"; stub "$WR/bin/brakeman" brakeman; stub "$WR/bin/bundler-audit" bundler-audit
printf 'gems\n' > "$WR/Gemfile.lock"; git -C "$WR" add -A && git -C "$WR" commit -qm base
touch "$WR/.claude/.verification-warn"; printf 'gems v2\n' > "$WR/Gemfile.lock"; printf 'class X; end\n' > "$WR/app/x.rb"
: > "$SC_TMP/fail-bundler-audit"
OUT="$(run_sc "$WR" 'git add -A && git commit -m x')"
ctx="$(jq -r '.hookSpecificOutput.additionalContext // ""' <<< "$OUT")"
! denied "$OUT" && grep -q "bin/bundler-audit" <<< "$ctx" && grep -q "blind review" <<< "$ctx" && grep -q "no green" <<< "$ctx" \
  && ok "warn mode: an old scanner finding doesn't hide the missing review or test run" || no "warn mode hid a check: $OUT"
grep -q "tell the engineer and ask" <<< "$ctx" && ok "the scan message says to ask before fixing a finding that was already there" || no "scan wording: $ctx"
rm -rf "$WR" "$SC_TMP"

# ---- commit_gate + verification_gate: a Stop pass carries to the commit; the review must cover the tree ----
echo "commit_gate handoff and review:"
HO_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-hotest.XXXXXX")"
R="$(mkrepo "$(jq -cn --arg c "echo run >> $HO_TMP/runs; echo '2 runs, 0 failures'" '{components:{verification_gate:true},stack:{impl_dirs:["lib"],test_command:$c}}')")"
git -C "$R" add -A && git -C "$R" commit -qm base
ho_cg() { # ho_cg <command> -> commit gate stdout
  TMPDIR="$HO_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$1" --arg d "$R" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}
ho_runs() { [ -f "$HO_TMP/runs" ] && wc -l < "$HO_TMP/runs" | tr -d ' ' || echo 0; }

printf 'x = 1\n' > "$R/lib/foo.rb"
run_stop "$R" false
OUT="$(ho_cg 'git commit -am "foo"')"
[ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(ho_runs)" = 1 ] && ok "a green Stop run is recorded, so the commit right after doesn't rerun the suite" || no "Stop pass not carried to the commit: rc=$RC runs=$(ho_runs) out=$OUT"
run_stop "$R" false
[ "$(ho_runs)" = 1 ] && ok "nor does the next Stop on the same tree" || no "Stop gate reran a passed tree: runs=$(ho_runs)"

jq '.components.review_gate = true' "$R/.claude/harness.json" > "$HO_TMP/h.json" && cp "$HO_TMP/h.json" "$R/.claude/harness.json"
mkdir -p "$R/.claude/.review"; before=$(ho_runs)
OUT="$(ho_cg 'git commit -am "foo"')"
denied "$OUT" && grep -q "blind review" <<< "$OUT" && [ "$(ho_runs)" = "$before" ] && ok "with review_gate on and no review, the commit is denied before any suite run" || no "missing review not denied: $OUT"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"
write_art "$R" "{\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[]}"
OUT="$(ho_cg 'git commit -am "foo"')"
[ -z "$OUT" ] && ok "a fresh passing review plus a recorded green run lets the commit through" || no "reviewed and tested commit denied: $OUT"
printf 'x = 2\n' > "$R/lib/foo.rb"
OUT="$(ho_cg 'git commit -am "foo"')"
denied "$OUT" && grep -q "blind review" <<< "$OUT" && ok "an edit after the review makes it stale and the commit is denied" || no "stale review not denied: $OUT"
touch "$R/.claude/.verification-warn"
OUT="$(ho_cg 'git commit -am "foo"')"
! denied "$OUT" && grep -q "warn only" <<< "$OUT" && ok ".verification-warn makes a missing review advisory too" || no "warn mode review: $OUT"
rm -f "$R/.claude/.verification-warn"

# A push ships HEAD: a review of HEAD holds whatever is uncommitted, and no longer.
printf 'lock v1\n' > "$R/bun.lock"; printf 'x = 3\n' > "$R/lib/foo.rb"; printf 'y = 1\n' > "$R/lib/new.rb"
SHA="$(cd "$R" && bash "$VER" --emit-sha)"; BASE="$(git -C "$R" rev-parse HEAD)"
write_art "$R" "{\"base\":\"$BASE\",\"diff_sha\":\"$SHA\",\"verdict\":\"pass\",\"findings\":[]}"
run_stop "$R" false; git -C "$R" add -A; git -C "$R" commit -qm "reviewed work"; git -C "$R" update-ref refs/remotes/origin/main "$BASE"
printf 'lock v2\n' > "$R/bun.lock"
OUT="$(ho_cg 'git push')"
[ -z "$OUT" ] && ok "a lockfile changed after the commit doesn't make a passing review stale for the push" || no "push needed a new review: $OUT"
printf 'x = 4\n' > "$R/lib/foo.rb"; OUT="$(ho_cg 'git commit -am "more"')"
denied "$OUT" && grep -q "blind review" <<< "$OUT" && ok "a commit still needs a review of the working tree" || no "commit accepted a review of HEAD: $OUT"
git -C "$R" commit -qam "unreviewed"
OUT="$(ho_cg 'git push')"
denied "$OUT" && grep -q "blind review" <<< "$OUT" && ok "a push whose HEAD has unreviewed work is denied" || no "unreviewed push allowed: $OUT"
rm -rf "$R" "$HO_TMP"

echo "commit_gate (spec review):"
SC_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-sctest.XXXXXX")"
sc_cg() { # sc_cg <command> -> commit gate stdout
  TMPDIR="$SC_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$1" --arg d "$R" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}
sc_commit() { OUT="$(sc_cg 'git commit -am "foo"')"; }
spec_ready; run_stop "$R" false   # the Stop gate's green run is recorded, so only the spec review is missing
sc_commit
denied "$OUT" && grep -q "no spec report" <<< "$OUT" && ok "a commit with a current story and no spec review is denied" || no "commit without a spec review allowed: $OUT"
touch "$R/.claude/.verification-warn"; sc_commit; rm -f "$R/.claude/.verification-warn"
[ -n "$OUT" ] && ! denied "$OUT" && grep -q "no spec report.*warn only" <<< "$OUT" && ok ".verification-warn makes it a warning" || no "warn mode spec review: $OUT"
write_spec "$R" "$(spec_json changes-requested "$(crit 0 met),$(crit 1 unmet '')")"; sc_commit
denied "$OUT" && grep -q "criterion 1 unmet" <<< "$OUT" && grep -q "splitting the card" <<< "$OUT" && ok "an unmet criterion denies the commit, names it, and says to ask about splitting the card" || no "commit with an unmet criterion allowed: $OUT"
write_spec "$R" "$(spec_json changes-requested "$(crit 0 met),$(crit 1 met)" | jq -c '.findings=[{file:"lib/foo.rb",line:1,severity:"critical",summary:"s",failure_scenario:"f"}]')"; sc_commit
denied "$OUT" && grep -q "1 critical finding" <<< "$OUT" && ok "a critical spec finding denies the commit" || no "commit with a critical spec finding allowed: $OUT"
write_spec "$R" "$(spec_json pass "$(crit 0 met),$(crit 1 met)")"; sc_commit
[ -z "$OUT" ] && ok "every criterion met -> the commit goes through" || no "commit with a passing spec review denied: $OUT"

cp "$R/.claude/current-story.yaml" "$SC_TMP/card.yaml"; : > "$R/.claude/current-story.yaml"; sc_commit
denied "$OUT" && grep -q "spec check crashed" <<< "$OUT" && ok "a spec check that crashes denies the commit and says it crashed" || no "commit after a spec check crash: $OUT"
cp "$SC_TMP/card.yaml" "$R/.claude/current-story.yaml"

mkdir "$SC_TMP/bin"; ln -s "$(command -v jq)" "$(command -v git)" "$SC_TMP/bin/"; ln -s /usr/bin/* /bin/* "$SC_TMP/bin/" 2>/dev/null; rm -f "$SC_TMP/bin/ruby"
rm -f "$R/.claude/.review/spec.json"; OUT="$(PATH="$SC_TMP/bin" sc_cg 'git commit -am "foo"')"
[ -n "$OUT" ] && ! denied "$OUT" && grep -q "ruby is not on PATH" <<< "$OUT" && ok "without ruby the commit goes through with a note" || no "no ruby: $OUT"

BASE="$(git -C "$R" rev-parse HEAD)"; git -C "$R" add lib; git -C "$R" commit -qm "story S1"; git -C "$R" update-ref refs/remotes/origin/main "$BASE"
OUT="$(sc_cg 'git push')"
[ -z "$OUT" ] && ok "a push isn't checked against the current story, which may be the next one" || no "push held for a spec review: $OUT"
git -C "$R" reset -q --soft "$BASE"; rm -f "$R/.claude/current-story.yaml"; sc_commit
[ -z "$OUT" ] && ok "with no current story, the commit needs no spec review" || no "commit without a story denied: $OUT"
spec_card; jq '.components.review_gate = false' "$R/.claude/harness.json" > "$SC_TMP/h.json" && cp "$SC_TMP/h.json" "$R/.claude/harness.json"; sc_commit
[ -z "$OUT" ] && ok "with review_gate off, a current story doesn't hold the commit" || no "review_gate off still wants a spec review: $OUT"
rm -rf "$R"

# No test_command: nothing to run, but the reviews still count.
spec_ready; rm -f "$R/.claude/current-story.yaml"
jq '.stack.test_command = ""' "$R/.claude/harness.json" > "$SC_TMP/h.json" && cp "$SC_TMP/h.json" "$R/.claude/harness.json"
sc_commit
[ -z "$OUT" ] && ok "with no test_command, a reviewed commit goes through" || no "reviewed commit without a test_command denied: $OUT"
spec_card; sc_commit
denied "$OUT" && grep -q "no spec report" <<< "$OUT" && ok "with no test_command, a commit still needs its spec review" || no "no test_command skipped the spec review: $OUT"
rm -f "$R/.claude/.review/current.json"; sc_commit
denied "$OUT" && grep -q "blind review" <<< "$OUT" && ok "with no test_command, a commit still needs its code review" || no "no test_command skipped the code review: $OUT"
BASE="$(git -C "$R" rev-parse HEAD)"; git -C "$R" add lib; git -C "$R" commit -qm "unreviewed"; git -C "$R" update-ref refs/remotes/origin/main "$BASE"
OUT="$(sc_cg 'git push')"
denied "$OUT" && grep -q "blind review" <<< "$OUT" && ok "with no test_command, an unreviewed push is denied" || no "no test_command skipped the review of a push: $OUT"
[ -z "$(sc_cg 'ls')" ] && ok "with no test_command, other commands are left alone" || no "ls was gated without a test_command"
rm -rf "$R" "$SC_TMP"

# ---- implicit profile: a git repo with no harness.json ----
echo "implicit profile:"
IP_TMP="$(mktemp -d "${TMPDIR:-/tmp}/harness-iptest.XXXXXX")"
R="$(mkrepo '{}')"; rm -f "$R/.claude/harness.json"
mkdir -p "$R/src" "$IP_TMP/bin"
printf '{"name":"x","scripts":{"test":"true"}}\n' > "$R/package.json"
printf 'v1\n' > "$R/src/a.js"
git -C "$R" add -A && git -C "$R" commit -qm base
cat > "$IP_TMP/bin/npm" <<EOF
#!/usr/bin/env bash
[ -f "$IP_TMP/red" ] && { echo "4 tests, 1 failures"; exit 1; }
echo "4 tests, 0 failures"
EOF
chmod +x "$IP_TMP/bin/npm"
ip_cg() { # ip_cg <command> -> commit gate stdout
  PATH="$IP_TMP/bin:$PATH" TMPDIR="$IP_TMP" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/commit_gate.sh" <<< \
    "$(jq -nc --arg c "$1" --arg d "$R" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}')"
}

printf 'v2\n' > "$R/src/a.js"; : > "$IP_TMP/red"
OUT="$(ip_cg 'git commit -am "v2"')"
denied "$OUT" && grep -q "npm test" <<< "$OUT" && ok "with no harness.json, the commit gate enforces with the detected stack's test command" || no "implicit commit gate didn't deny a red suite: $OUT"
rm -f "$IP_TMP/red"
(cd "$R" && PATH="$IP_TMP/bin:$PATH" bash -c "$(jq -r '.hookSpecificOutput.updatedInput.command' <<< "$(ip_cg 'npm test')")") > /dev/null 2>&1
OUT="$(ip_cg 'git commit -am "v2"')"
[ -z "$OUT" ] && ok "and allows the commit once the suite is green" || no "implicit commit gate on green: $OUT"
[ ! -e "$R/.claude/harness.json" ] && [ -z "$(git -C "$R" status --porcelain -- .claude)" ] && ok "the implicit profile writes nothing into the repo" || no "implicit profile wrote into the repo"

: > "$IP_TMP/red"; printf 'v3\n' > "$R/src/a.js"
OUT="$(PATH="$IP_TMP/bin:$PATH" CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/verification_gate.sh" <<< '{"stop_hook_active":false}' 2>&1 1>/dev/null)"; RC=$?
[ "$RC" = 0 ] && grep -q "test_command failed" <<< "$OUT" && grep -q "warn-only" <<< "$OUT" && ok "with no harness.json, a red suite at Stop warns instead of blocking" || no "implicit Stop gate: rc=$RC out=$OUT"
rm -f "$IP_TMP/red"
OUT="$(run_pre "$R" "$R/src/a.js")"
[ -z "$OUT" ] && ok "the pipeline gate stays off with no harness.json" || no "pipeline gate ran implicitly: $OUT"
OUT="$(CLAUDE_PROJECT_DIR="$R" bash "$HOOKS/session_start_banner.sh")"
jq -r .systemMessage <<< "$OUT" | grep -q "detected 'node' preset" && ok "the banner says the detected preset is in use" || no "banner doesn't name the implicit profile: $OUT"

ND="$(mktemp -d "${TMPDIR:-/tmp}/harness-nogit.XXXXXX")"; printf '{}' > "$ND/package.json"; mkdir -p "$ND/src"; : > "$ND/src/a.js"
OUT="$(PATH="$IP_TMP/bin:$PATH" CLAUDE_PROJECT_DIR="$ND" bash "$HOOKS/verification_gate.sh" <<< '{"stop_hook_active":false}' 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "outside a git repo, the gates stay inert" || no "non-git dir: rc=$RC out=$OUT"
rm -rf "$R" "$IP_TMP" "$ND" "$(dirname "$TXD")"

echo
if [ "$fail" = 0 ]; then echo "OK: hook tests passed ($pass)."; exit 0; else echo "FAIL: $fail hook test(s), $pass passed." >&2; exit 1; fi
