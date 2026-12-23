#!/usr/bin/env bash
# SubagentStop hook — records a blind review the moment the reviewer finishes.
#
# The review gate trusts .claude/.review/current.json (code review) and spec.json (spec review). Before
# this hook the implementer wrote both, so it could stamp a fresh diff_sha on findings the reviewer never
# gave (clean-room run A, 2026-12-18). Now the harness writes them: when a subagent's final message
# (or its last SubagentHandback) carries a review (a JSON object with verdict and findings), this stamps
# it with the current diff_sha and base and names the reviewer's transcript, which review_verify.sh checks the review against. The stamp
# is also written beside that transcript, so it can't be moved onto a later diff from inside the repo.
# A review with criteria is the spec pass; one without is the code review. A continued reviewer
# (SendMessage) fires this again, so each round replaces the last.
#
# Never blocks: anything unexpected exits 0 and the gate reports the missing review instead.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"
VERIFY="$HERE/../tools/review_verify.sh"
INPUT="$(cat)"

component_on review_gate || exit 0
repo="$(harness_repo)"; cd "$repo" 2>/dev/null || exit 0

transcript="$(printf '%s' "$INPUT" | jq -r '.agent_transcript_path // empty')"
[ -n "$transcript" ] || exit 0
# A reviewer can end with a progress note and hand its report back through SubagentHandback instead
# (clean-room run 4), so the last handback in its own transcript counts too.
review="$(printf '%s' "$INPUT" | jq -r '.last_assistant_message // empty' | bash "$VERIFY" --extract)" ||
  review="$(jq -rs '[.[] | select(.type == "assistant") | .message.content[]?
      | select(.type == "tool_use" and .name == "SubagentHandback") | .input.message // empty] | last // empty' \
      "$transcript" 2>/dev/null | bash "$VERIFY" --extract)" || exit 0
sha="$(bash "$VERIFY" --emit-sha)" || exit 0
base="$(bash "$VERIFY" --emit-base)" || exit 0

kind=current; jq -e 'has("criteria")' <<<"$review" >/dev/null && kind=spec
jq -nc --arg r "$review" --arg sha "$sha" --arg base "$base" '{review: $r, diff_sha: $sha, base: $base}' \
  >> "${transcript%.jsonl}.harness-stamps" || exit 0
mkdir -p .claude/.review
jq -n --argjson r "$review" --arg sha "$sha" --arg base "$base" --arg t "$transcript" \
  --arg type "$(printf '%s' "$INPUT" | jq -r '.agent_type // ""')" \
  --arg id "$(printf '%s' "$INPUT" | jq -r '.agent_id // ""')" \
  --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '$r + {diff_sha: $sha, base: $base,
         recorded_by: {agent_type: $type, agent_id: $id, transcript: $t, recorded_at: $at}}' \
  > ".claude/.review/$kind.json.tmp" && mv ".claude/.review/$kind.json.tmp" ".claude/.review/$kind.json"
exit 0
