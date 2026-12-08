#!/usr/bin/env bash
# test_dor_lint.sh — behavior tests for tools/dor_lint.rb on throwaway story cards. Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/harness-dortest.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# card <dir> [extra yaml] -> a READY card at <dir>/.claude/current-story.yaml, plus any extra top-level keys
card() {
  mkdir -p "$1/.claude"
  S="$1/.claude/current-story.yaml"
  cat > "$S" <<'YAML'
id: STORY-1
title: Rider sees their bookings
source: PRD 3.2
operator: buyer
goal: a rider sees the trail rides they booked
business_rules:
  - id: BR1
    predicate: a booking belongs to the rider who made it
acceptance_criteria:
  - given: a rider with 2 bookings
    when: they open My Rides
    then: they see both bookings listed
    covers: [BR1]
    outcome_type: rendered
out_of_scope:
  - cancelling a booking
YAML
  [ -n "${2:-}" ] && printf '%s\n' "$2" >> "$S"
}
lint() { OUT="$(ruby "$HERE/dor_lint.rb" "$S" 2>&1)"; RC=$?; }
expect() { # expect <rc> <grep pattern or -> <label>
  lint
  if [ "$RC" = "$1" ] && { [ "$2" = - ] || grep -qF -- "$2" <<< "$OUT"; }; then ok "$3"; else no "$3 — rc=$RC: $OUT"; fi
}

echo "dor_lint: size cap"
card "$ROOT/sized" "budget: M";            expect 0 "DoR: PASSED" "a card sized S, M or L passes"
card "$ROOT/unsized";                       expect 1 "split this card" "a card with no budget is NOT-READY"
card "$ROOT/oversized" "budget: XL";        expect 1 "split this card" "a budget larger than L is NOT-READY"

echo "dor_lint: dependency edges"
card "$ROOT/edges" "budget: S
dependencies:
  - { id: STORY-0, type: blocks }";         expect 0 "DoR: PASSED" "a blocks edge with an id passes"
card "$ROOT/legacy" "budget: S
dependencies: [STORY-0]";                    expect 0 "DoR: PASSED" "a plain id still reads as a blocking edge"
card "$ROOT/noid" "budget: S
dependencies:
  - { type: blocks }";                       expect 1 "dependencies[0]" "an edge without an id is NOT-READY"
card "$ROOT/badtype" "budget: S
dependencies:
  - { id: STORY-0, type: relates }";        expect 1 "relates" "an unknown edge type is NOT-READY"

echo "dor_lint: open questions carry a recommendation"
card "$ROOT/rec" "budget: S
open_questions:
  - question: How many bookings per page?
    why: unblocks BR2
    blocks: [BR2]
    options: ['10', '25']
    recommended: '25'
    grounding: app/views/bookings/index uses 25 per page";
lint; grep -qF "open_questions unresolved (1)" <<< "$OUT" && ! grep -qF "recommended" <<< "$OUT" \
  && ok "a question with a grounded recommendation is still open, with nothing else flagged" || no "recommended question — $OUT"
card "$ROOT/norec" "budget: S
open_questions:
  - question: How many bookings per page?
    why: unblocks BR2
    blocks: [BR2]
    options: ['10', '25']";                 expect 1 "open_questions[0] has no recommended option" "a question without a recommendation is flagged"
card "$ROOT/offlist" "budget: S
open_questions:
  - question: How many bookings per page?
    why: unblocks BR2
    blocks: [BR2]
    options: ['10', '25']
    recommended: '50'
    grounding: a guess";                    expect 1 "is not one of its options" "a recommendation outside the options is flagged"

echo "dor_lint: glossary _Avoid_ words"
glossary() { cat > "$1/GLOSSARY.md" <<'MD'
# Glossary

## Rider
A person who books a trail ride. _Avoid_: customer, guest. Code: `Rider` model, `riders` table.

## Trail ride
One scheduled ride on one trail. _Avoid_: tour, outing.
MD
}
card "$ROOT/gclean" "budget: S"; glossary "$ROOT/gclean"; expect 0 "DoR: PASSED" "a card in glossary terms passes"
card "$ROOT/gavoid" "budget: S"; glossary "$ROOT/gavoid"
sed -i.bak 's/a rider with 2 bookings/a customer with 2 bookings/; s/the trail rides they booked/the tours they booked/' "$S"
expect 1 "'customer'" "an _Avoid_ word is NOT-READY"
grep -qF "use 'Rider'" <<< "$OUT" && grep -qF "use 'Trail ride'" <<< "$OUT" \
  && ok "the message names the glossary term for each _Avoid_ word" || no "preferred terms missing — $OUT"
card "$ROOT/gnone" "budget: S"; sed -i.bak 's/a rider with/a customer with/' "$S"
expect 0 "DoR: PASSED" "with no GLOSSARY.md the synonym check is skipped"
mkdir -p "$ROOT/nested/repo/.git"; card "$ROOT/nested/repo" "budget: S"; glossary "$ROOT/nested"
sed -i.bak 's/a rider with/a customer with/' "$S"
expect 0 "DoR: PASSED" "a glossary outside the card's repo is not used"

echo
echo "dor_lint: $pass passed, $fail failed"
[ "$fail" = 0 ]
