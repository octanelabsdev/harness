#!/usr/bin/env bash
# test_bug_triage.sh — behavior tests for tools/bug_triage.rb. Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }
F="$(mktemp "${TMPDIR:-/tmp}/harness-triage.XXXXXX")"
trap 'rm -f "$F"' EXIT

triage() { OUT="$(ruby "$HERE/bug_triage.rb" "$F" 2>&1)"; RC=$?; }
# finding <id> <fact=answer>... -> one finding, each fact with evidence
finding() {
  local id="$1" f; shift
  printf '  - id: %s\n    summary: bug %s\n    facts:\n' "$id" "$id"
  for f in "$@"; do printf '      %s: { answer: %s, evidence: "seen" }\n' "${f%%=*}" "${f#*=}"; done
}
card() { { echo "findings:"; finding "$@"; } > "$F"; }

# expect <what> <severity> <action> <rc> <fact=answer>...
expect() {
  local what="$1" sev="$2" action="$3" rc="$4"; shift 4
  card B1 "$@"; triage
  [ "$RC" = "$rc" ] && [[ "$OUT" == "$sev — B1"* ]] && [[ "$OUT" == *"$action"* ]] && ok "$what" || no "$what: rc=$RC out=$OUT"
}
expect "a live hole between accounts is critical, fix now" CRITICAL "FIX NOW" 1 live=yes security=yes
expect "live data saved to the wrong record is critical, fix now" CRITICAL "FIX NOW" 1 live=yes security=no data=yes
expect "a live task nobody can finish is critical, fix now" CRITICAL "FIX NOW" 1 live=yes security=no data=no blocked=yes
expect "a live button that does the wrong thing is major, fix next" MAJOR "FIX NEXT" 1 live=yes security=no data=no blocked=no broken=yes
expect "a live cosmetic issue gets a card" MINOR "FILE A CARD" 0 live=yes security=no data=no blocked=no broken=no
expect "the same hole before release must be fixed before it ships" CRITICAL "FIX BEFORE IT SHIPS" 1 live=no security=yes
expect "a major bug before release must be fixed before it ships" MAJOR "FIX BEFORE IT SHIPS" 1 live=no security=no data=no blocked=no broken=yes

# beanlink, 2026-12-24: QA passed a release with four live major bugs "because this PR didn't cause them".
{ echo "findings:"; finding D3 live=yes security=no data=no blocked=no broken=no
  finding D4 live=yes security=no data=no blocked=no broken=yes
  finding D2 live=yes security=yes; } > "$F"; triage
[ "$RC" = 1 ] && [[ "$OUT" == CRITICAL*D2*MAJOR*D4*MINOR*D3*"TRIAGE: FAIL — 2 critical or major of 3"* ]] \
  && ok "the worst bug is listed first and serious ones fail the triage" || no "order or verdict: rc=$RC out=$OUT"

for key in pre_existing caused_by_this_pr severity; do
  { card B1 live=yes security=yes; printf '    %s: true\n' "$key" >> "$F"; }; triage
  [ "$RC" = 3 ] && [[ "$OUT" == *"'$key' is not an input"* ]] && ok "'$key' can't change the grade" || no "$key accepted: rc=$RC out=$OUT"
done
card B1 live=yes security=unknown; triage
[ "$RC" = 3 ] && [[ "$OUT" == *"NOT GRADED"* ]] && [[ "$OUT" == *"security: find out"* ]] && ok "an unknown fact is sent back to be found out, not guessed" || no "unknown: rc=$RC out=$OUT"
card B1 live=yes security=no; triage
[ "$RC" = 3 ] && [[ "$OUT" == *"data: find out"* ]] && ok "a missing fact is named" || no "missing fact: rc=$RC out=$OUT"
printf 'findings:\n  - id: B1\n    summary: x\n    facts:\n      live: { answer: no }\n' > "$F"; triage
[ "$RC" = 3 ] && [[ "$OUT" == *"live: no evidence for 'no'"* ]] && ok "an answer without evidence doesn't count" || no "no evidence: rc=$RC out=$OUT"
printf 'findings: []\n' > "$F"; triage
[ "$RC" = 0 ] && [[ "$OUT" == *"TRIAGE: PASS"* ]] && ok "no findings passes" || no "empty: rc=$RC out=$OUT"
printf -- '- a\n' > "$F"; triage
[ "$RC" = 2 ] && ok "a file without a findings list is malformed" || no "malformed: rc=$RC out=$OUT"

echo
if [ "$fail" -gt 0 ]; then echo "FAIL: $fail bug triage test(s), $pass passed."; exit 1; fi
echo "OK: bug triage tests passed ($pass)."
