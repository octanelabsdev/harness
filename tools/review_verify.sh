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
#   review_verify.sh --emit-diff         print that diff, for the reviewer. Encrypted files stay encrypted.
#   review_verify.sh --emit-base         print the full sha of HEAD. The review stamps it as base.
#   review_verify.sh --extract           read a reviewer's report on stdin, print the review it carries
#                                        (exit 1 if it carries none). Used by hooks/review_record.sh.
#   review_verify.sh [artifact-path]     verify the artifact (default .claude/.review/current.json):
#     exit 0 = valid artifact AND verdict:pass                              -> allow the stop
#     exit 1 = valid artifact AND verdict:changes-requested (critical)      -> block, surface findings
#     exit 2 = missing / malformed / not the reviewer's own report /
#              a finding cites a non-diff line                              -> block
#     exit 3 = a real review, but of an older diff (edited after review)    -> block, re-review
#   review_verify.sh --head [artifact-path]   the same, against HEAD instead of the working tree: what a
#                                        push ships. Needs an artifact with a base.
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

at_head=""; [ "${1:-}" = --head ] && { at_head=1; shift; }

# .claude/ is excluded from every rendering — it holds config + markers, including this review artifact
# itself; including it would make writing the review change the very diff the review records.

# Rails sets git up to decrypt config/credentials*.yml.enc in a diff, which would hand a reviewer the keys.
raw_diff() { git diff --no-textconv "$@"; }

# Legacy rendering: tracked changes vs HEAD, then untracked files as add-diffs (no index mutation).
uncommitted_diff() {
  raw_diff HEAD -- . ':(exclude).claude'
  local f
  while IFS= read -r f; do
    [ -n "$f" ] && raw_diff --no-index -- /dev/null "$f" 2>/dev/null
  done < <(git ls-files --others --exclude-standard -- . ':(exclude).claude')
}

# base_diff <commit> — the tree vs base, rendered the same whether the changes are committed or not.
base_diff() {
  if [ -n "$at_head" ]; then
    raw_diff --no-renames --diff-filter=a "$1" HEAD -- . ':(exclude).claude'
    raw_diff --no-renames --diff-filter=A "$1" HEAD -- . ':(exclude).claude'
    return
  fi
  raw_diff --no-renames --diff-filter=a "$1" -- . ':(exclude).claude'
  local f
  while IFS= read -r -d '' f; do
    raw_diff --no-index -- /dev/null "$f" 2>/dev/null
  done < <({ git diff -z --name-only --no-renames --diff-filter=A "$1" -- . ':(exclude).claude'
             git ls-files -z --others --exclude-standard -- . ':(exclude).claude'; } | LC_ALL=C sort -zu)
}

reviewed_diff() { if [ -n "${BASE:-}" ]; then base_diff "$BASE"; else uncommitted_diff; fi; }
sha_cmd()  { if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi; }
diff_sha() { reviewed_diff | sha_cmd | awk '{print $1}'; }

# A reviewer's report as text -> the review it carries, in a canonical form. The outermost {...} is the
# review, so a fence or a sentence around the JSON doesn't matter.
REVIEW_JQ='
def extract: (try (.[index("{"):rindex("}") + 1] | fromjson) catch null)
  | if type == "object" and (.verdict|type) == "string" and (.findings|type) == "array" then . else empty end;
def canon: {verdict, findings} + (if has("criteria") then {criteria} else {} end);'

case "${1:-}" in
  --emit-sha)  BASE="$(git rev-parse --verify HEAD)" || exit 2; diff_sha; exit 0 ;;
  --emit-diff) BASE="$(git rev-parse --verify HEAD)" || exit 2; reviewed_diff; exit 0 ;;
  --emit-base) git rev-parse --verify HEAD; exit $? ;;
  --extract)   out="$(jq -Rs -cS "$REVIEW_JQ extract | canon")" && [ -n "$out" ] || exit 1; printf '%s\n' "$out"; exit 0 ;;
esac

ART="${1:-.claude/.review/current.json}"
[ -f "$ART" ] || { echo "review: no review artifact at $ART — run the blind-review skill on this diff" >&2; exit 2; }
jq -e . "$ART" >/dev/null 2>&1 || { echo "review: $ART is not valid JSON" >&2; exit 2; }
jq -e '(.diff_sha|type=="string") and (.verdict|type=="string") and (.findings|type=="array")' "$ART" >/dev/null 2>&1 \
  || { echo "review: artifact missing required diff_sha/verdict/findings" >&2; exit 2; }
verdict="$(jq -r '.verdict' "$ART")"
case "$verdict" in pass|changes-requested) ;; *) echo "review: invalid verdict '$verdict'" >&2; exit 2 ;; esac

# The review must be one the harness recorded. review_record.sh (a SubagentStop hook) writes this file
# from the reviewer's final message and logs the same review, diff_sha and base in a stamp beside the
# reviewer's transcript. A file the implementer writes, rewords, or moves onto a newer diff has no stamp.
not_recorded() {
  echo "review: $ART is not a reviewer's own report ($1). The harness writes it when the reviewer finishes:" \
    "have the reviewer return its findings JSON as its final message, and never write or edit this file yourself." >&2
  exit 2
}
TRANSCRIPT="$(jq -r '.recorded_by.transcript // empty | strings' "$ART")"
[[ "$TRANSCRIPT" == */subagents/agent-*.jsonl ]] || not_recorded "recorded_by.transcript is not a subagent transcript"
jq -se --arg w "$(jq -cS "$REVIEW_JQ canon" "$ART")" --arg s "$(jq -r '.diff_sha' "$ART")" --arg b "$(jq -r '.base // "" | strings' "$ART")" \
  'any(.[]; .review == $w and .diff_sha == $s and .base == $b)' "${TRANSCRIPT%.jsonl}.harness-stamps" >/dev/null 2>&1 \
  || not_recorded "it doesn't match what the harness stamped when the reviewer finished"

# Only a full commit sha pins a review; a symbolic ref like HEAD or main moves, so it is treated as legacy.
BASE="$(jq -r '.base // empty | strings' "$ART")"
if [[ "$BASE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
  git rev-parse -q --verify "$BASE^{commit}" >/dev/null \
    || { echo "review: artifact base $BASE is not a commit in this repo" >&2; exit 2; }
else
  BASE=""
  [ -z "$at_head" ] || { echo "review: $ART has no base, so it can't be checked against HEAD" >&2; exit 2; }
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
  jq -r '.findings // [] | to_entries[] | .value as $f
    | "  \(.key + 1). [\($f.severity)\(if $f.category then "/" + $f.category else "" end)] \($f.file):\($f.line) \($f.summary)"
      + (if $f.suggested_fix then "\n     fix: \($f.suggested_fix)" else "" end)' "$ART" >&2
  exit 1
fi
