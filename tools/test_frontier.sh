#!/usr/bin/env bash
# test_frontier.sh — behavior tests for tools/frontier.rb on throwaway cards. Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/harness-frontier.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# card <dir> <id> [extra yaml] -> a READY card <dir>/<id>.yaml
card() {
  mkdir -p "$1"
  cat > "$1/$2.yaml" <<YAML
id: $2
title: Card $2
budget: S
source: PRD 1
operator: admin
goal: an admin sees card $2 working
business_rules:
  - id: BR1
    predicate: card $2 shows its 1 record
acceptance_criteria:
  - given: an admin with 1 record
    when: they open card $2
    then: they see the record
    covers: [BR1]
    outcome_type: rendered
out_of_scope:
  - editing the record
YAML
  [ -n "${3:-}" ] && printf '%s\n' "$3" >> "$1/$2.yaml"
}
section() { awk -v s="$1" '$0 ~ "^"s {on=1; next} /^[A-Z-]+ \(/ {on=0} on' <<< "$OUT"; }
in_section() { section "$1" | grep -qE "^  $2( |$)"; }

echo "frontier: local stories/"
S="$ROOT/chain"
card "$S" C1 "status: done"
card "$S" C2 "dependencies: [{ id: C1, type: blocks }]"
card "$S" C3 "dependencies: [C2]"
card "$S" C4
card "$S" C5 "dependencies: [{ id: C9, type: blocks }]"
card "$S" C6; sed -i.bak 's/^budget: S$//' "$S/C6.yaml"; rm -f "$S"/*.bak
OUT="$(ruby "$HERE/frontier.rb" "$S" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "exits 0" || no "exit $RC: $OUT"
in_section FRONTIER C2 && ok "a READY card whose blocker is done is on the frontier" || no "C2 missing from FRONTIER: $OUT"
in_section FRONTIER C4 && ok "a READY card with no blockers is on the frontier" || no "C4 missing from FRONTIER: $OUT"
in_section BLOCKED C3 && section BLOCKED | grep -q "C3.*C2 (open)" && ok "a card waiting on an open card is blocked, naming it" || no "C3 not blocked on C2: $OUT"
in_section BLOCKED C5 && section BLOCKED | grep -q "C9 (unknown card)" && ok "a blocker that doesn't exist blocks, and is named" || no "C5 unknown blocker: $OUT"
in_section NOT-READY C6 && ! in_section FRONTIER C6 && ok "a card failing the DoR lint is NOT-READY, never on the frontier" || no "C6: $OUT"
in_section DONE C1 && ! in_section FRONTIER C1 && ok "a done card is listed as done, not dispatched again" || no "C1: $OUT"

echo "frontier: --json from a tracker"
cat > "$ROOT/board.json" <<'JSON'
[ { "id": "PROJ-1", "title": "Policy", "status": "done", "ready": true, "blocked_by": [] },
  { "id": "PROJ-2", "title": "Email", "status": "open", "ready": true, "blocked_by": ["PROJ-1"] },
  { "id": "PROJ-3", "title": "Prompt", "status": "open", "ready": true, "blocked_by": ["PROJ-2"] },
  { "id": "PROJ-4", "title": "Throttle", "status": "open", "ready": false, "blocked_by": [] } ]
JSON
OUT="$(ruby "$HERE/frontier.rb" --json "$ROOT/board.json" 2>&1)"
in_section FRONTIER PROJ-2 && ! in_section FRONTIER PROJ-3 && in_section BLOCKED PROJ-3 && in_section NOT-READY PROJ-4 \
  && ok "the same rules apply to a tracker's cards given as JSON" || no "json frontier: $OUT"
OUT="$(ruby "$HERE/frontier.rb" --json - < "$ROOT/board.json" 2>&1)"
in_section FRONTIER PROJ-2 && ok "JSON can come on stdin" || no "stdin: $OUT"
echo '{ "not": "a list" }' > "$ROOT/bad.json"
ruby "$HERE/frontier.rb" --json "$ROOT/bad.json" >/dev/null 2>&1; [ $? = 2 ] && ok "malformed input exits 2" || no "malformed input did not exit 2"

echo
echo "frontier: $pass passed, $fail failed"
[ "$fail" = 0 ]
