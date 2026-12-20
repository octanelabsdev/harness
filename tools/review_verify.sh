#!/usr/bin/env bash
# review_verify.sh — deterministically verify a blind-review findings artifact against the CURRENT diff.
#
# A Stop hook cannot spawn the reviewer (hooks can't call the Agent tool), so the gate cannot RUN the
# review — it verifies the artifact the review wrote. This checker ties the artifact to the exact
# current tree and refuses a review that doesn't engage with the real changed lines.
#
# Modes:
#   review_verify.sh --emit-sha          print sha256 of the reviewed diff (the tree vs HEAD). The review
#                                        stamps it into the artifact as diff_sha.
#   review_verify.sh --emit-base         print the full sha of HEAD. The review stamps it as base.
#   review_verify.sh --extract           read a reviewer's report on stdin, print the review it carries
#                                        (exit 1 if it carries none). Used by hooks/review_record.sh.
#   review_verify.sh --rounds [kind]     print how many review rounds the hook recorded for the work the
#                                        current artifact covers (kind: current, the default, or spec).
#   review_verify.sh [artifact-path]     verify the artifact (default .claude/.review/current.json):
#     exit 0 = valid artifact AND verdict:pass                              -> allow the stop
#     exit 1 = valid artifact AND verdict:changes-requested (critical)      -> block, surface findings
#     exit 2 = missing / malformed / not the reviewer's own report /
#              a finding cites a non-diff line                              -> block
#     exit 3 = a real review, but of an older diff (edited after review)    -> block, re-review
#
# Committing reviewed work: with a base stamped, the gate re-renders the current tree against base, so
# the reviewed changes can be committed (in any number of commits) and the artifact stays fresh. Any
# edit after the review, committed or not, changes the rendering and makes it stale. The rendering is
# independent of where a change sits in history: tracked changes since base (renames split into
# delete + add), then every file added since base — committed, staged or untracked — as an add-diff in
# path order. An artifact without a full-sha base (legacy) is checked against the uncommitted diff only,
# exactly as before, so it goes stale once committed.
#
# jq is the only dependency (already required by the hooks). No ruby. Run from the repo root.
set -uo pipefail
command -v jq >/dev/null 2>&1 || { echo "review: jq is required but not on PATH" >&2; exit 2; }

# .claude/ is excluded from every rendering — it holds config + markers, including this review artifact
# itself; including it would make writing the review change the very diff the review records.

# Legacy rendering: tracked changes vs HEAD, then untracked files as add-diffs (no index mutation).
uncommitted_diff() {
  git diff HEAD -- . ':(exclude).claude'
  local f
  while IFS= read -r f; do
    [ -n "$f" ] && git diff --no-index -- /dev/null "$f" 2>/dev/null
  done < <(git ls-files --others --exclude-standard -- . ':(exclude).claude')
}

# base_diff <commit> — the tree vs base, rendered the same whether the changes are committed or not.
base_diff() {
  git diff --no-renames --diff-filter=a "$1" -- . ':(exclude).claude'
  local f
  while IFS= read -r -d '' f; do
    git diff --no-index -- /dev/null "$f" 2>/dev/null
  done < <({ git diff -z --name-only --no-renames --diff-filter=A "$1" -- . ':(exclude).claude'
             git ls-files -z --others --exclude-standard -- . ':(exclude).claude'; } | LC_ALL=C sort -zu)
}

reviewed_diff() { if [ -n "${BASE:-}" ]; then base_diff "$BASE"; else uncommitted_diff; fi; }
sha_cmd()  { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; }
diff_sha() { reviewed_diff | sha_cmd | awk '{print $1}'; }

# A reviewer's report as text -> the review it carries, in a canonical form. Reviewers sometimes fence
# the JSON or put a sentence around it, so the bare text, the text without fences, and the outermost
# {...} are tried in that order. review_record.sh records with this and the check below compares with
# it, so the two can't disagree about what the reviewer said.
REVIEW_JQ='
def review: (try fromjson catch null)
  | if type == "object" and (.verdict|type) == "string" and (.findings|type) == "array" then . else empty end;
def extract: . as $t
  | [ $t,
      ($t | sub("^\\s*```[A-Za-z]*\\s*"; "") | sub("\\s*```\\s*$"; "")),
      (($t|index("{")) as $i | ($t|rindex("}")) as $j | if $i != null and $j != null and $j > $i then $t[$i:$j+1] else empty end)
    ] | map(review) | first // empty;
def canon: {verdict, findings} + (if has("criteria") then {criteria} else {} end);'

case "${1:-}" in
  --emit-sha)  BASE="$(git rev-parse --verify HEAD)" || exit 2; diff_sha; exit 0 ;;
  --emit-base) git rev-parse --verify HEAD; exit $? ;;
  --extract)   out="$(jq -Rs -cS "$REVIEW_JQ extract | canon")" && [ -n "$out" ] || exit 1; printf '%s\n' "$out"; exit 0 ;;
  --rounds)
    # A round counts once per reviewer report, and only if the hook's stamp beside that reviewer's
    # transcript backs it, so lines copied or typed into rounds.jsonl add nothing. The work is
    # identified by the base its latest review was stamped on.
    art=".claude/.review/${2:-current}.json"; ledger=".claude/.review/rounds.jsonl"; n=0
    if [ -f "$art" ] && [ -f "$ledger" ]; then
      b="$(jq -r '.base // "" | strings' "$art" 2>/dev/null)"
      while IFS=$'\t' read -r t r; do
        st="${t%.jsonl}.harness-stamps"
        [[ "$t" == */subagents/agent-*.jsonl ]] && [ -f "$st" ] || continue
        jq -se --arg r "$r" --arg b "$b" 'any(.[]; .review == $r and .base == $b)' "$st" >/dev/null 2>&1 && n=$((n + 1))
      done < <(jq -r --arg k "${2:-current}" --arg b "$b" 'select(.kind == $k and .base == $b) | [.transcript, .review] | @tsv' "$ledger" 2>/dev/null | sort -u)
    fi
    echo "$n"; exit 0 ;;
esac

ART="${1:-.claude/.review/current.json}"
[ -f "$ART" ] || { echo "review: no review artifact at $ART — run the blind-review skill on this diff" >&2; exit 2; }
jq -e . "$ART" >/dev/null 2>&1 || { echo "review: $ART is not valid JSON" >&2; exit 2; }
jq -e '(.diff_sha|type=="string") and (.verdict|type=="string") and (.findings|type=="array")' "$ART" >/dev/null 2>&1 \
  || { echo "review: artifact missing required diff_sha/verdict/findings" >&2; exit 2; }
verdict="$(jq -r '.verdict' "$ART")"
case "$verdict" in pass|changes-requested) ;; *) echo "review: invalid verdict '$verdict'" >&2; exit 2 ;; esac

# The verdict must be one a reviewer gave. review_record.sh (a SubagentStop hook) writes this file from
# the reviewer's final message and names that reviewer's transcript; the review has to be in it, word for
# word. An implementer who writes or rewords the file fails here, however fresh its diff_sha.
not_recorded() {
  echo "review: $ART is not a reviewer's own report ($1). The harness writes it when the reviewer finishes:" \
    "have the reviewer return its findings JSON as its final message, and never write or edit this file yourself." >&2
  exit 2
}
TRANSCRIPT="$(jq -r '.recorded_by.transcript // empty | strings' "$ART")"
[ -n "$TRANSCRIPT" ] || not_recorded "no recorded_by.transcript"
[[ "$TRANSCRIPT" == */subagents/agent-*.jsonl ]] || not_recorded "recorded_by.transcript is not a subagent transcript"
[ -f "$TRANSCRIPT" ] || not_recorded "transcript $TRANSCRIPT is missing"
want="$(jq -cS "$REVIEW_JQ canon" "$ART")"
said="$(jq -cS "$REVIEW_JQ"' select(.type == "assistant") | .message.content[]?
  | if .type == "text" then .text elif .type == "tool_use" and .name == "SubagentHandback" then .input.message else empty end
  | strings | extract | canon' "$TRANSCRIPT" 2>/dev/null)"
grep -qxF -- "$want" <<<"$said" || not_recorded "its verdict and findings aren't in the reviewer's transcript"
# The words alone could be copied onto a newer diff, so the stamp has to be the one the hook made too. It
# sits beside the transcript, in Claude Code's own folder, which a sandboxed agent can't write.
STAMPS="${TRANSCRIPT%.jsonl}.harness-stamps"
[ -f "$STAMPS" ] || not_recorded "no harness stamp beside the reviewer's transcript"
jq -se --arg w "$want" --arg s "$(jq -r '.diff_sha' "$ART")" --arg b "$(jq -r '.base // "" | strings' "$ART")" \
  'any(.[]; .review == $w and .diff_sha == $s and .base == $b)' "$STAMPS" >/dev/null 2>&1 \
  || not_recorded "its diff_sha and base aren't the ones the harness stamped when the reviewer finished"

# Only a full commit sha pins a review; a symbolic ref like HEAD or main moves, so it is treated as legacy.
BASE="$(jq -r '.base // empty | strings' "$ART")"
if [[ "$BASE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  git rev-parse -q --verify "$BASE^{commit}" >/dev/null \
    || { echo "review: artifact base $BASE is not a commit in this repo" >&2; exit 2; }
else
  BASE=""
fi

if [ "$(diff_sha)" != "$(jq -r '.diff_sha' "$ART")" ]; then
  echo "review: artifact is stale — it reviewed a different diff than the current tree (edit-after-review). Re-run the review." >&2
  exit 3
fi

# Set of file:new-line inside a changed hunk (added + context lines are citable; removed lines aren't).
changed_lines="$(reviewed_diff | awk '
  /^\+\+\+ / { f=$2; sub(/^b\//,"",f); next }
  /^@@ /     { hunk=$3; sub(/^\+/,"",hunk); split(hunk,a,","); ln=a[1]; next }
  /^-/       { next }
  /^\+/      { print f":"ln; ln++; next }
  /^ /       { print f":"ln; ln++; next }
')"
bad=0
while IFS= read -r fl; do
  [ -n "$fl" ] || continue
  # A here-string, not a pipe: grep -q exits on the first match, and under pipefail the producer's
  # SIGPIPE would fail the check and reject a valid citation on a large diff.
  grep -qxF -- "$fl" <<<"$changed_lines" \
    || { echo "review: finding cites $fl, which is not a changed line in the current diff" >&2; bad=1; }
done < <(jq -r '.findings[]? | "\(.file):\(.line)"' "$ART")
[ "$bad" = 0 ] || exit 2

if [ "$verdict" = pass ]; then exit 0; else
  echo "review: verdict=changes-requested — $(jq -r '[.findings[]?|select(.severity=="critical")]|length' "$ART") critical finding(s):" >&2
  jq -r '.findings[]? | select(.severity=="critical") | "  - \(.file):\(.line) \(.summary)"' "$ART" >&2
  exit 1
fi
