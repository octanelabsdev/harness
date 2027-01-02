#!/usr/bin/env bash
# Shared helpers for the harness hooks.
#
# The harness is CONFIG-DRIVEN and STACK-AGNOSTIC. Each project carries
# .claude/harness.json (written by the interactive installer) that declares which
# components are active and the stack's conventions:
#
#   { "components": { "session_banner": true, "verification_gate": true, "pipeline_gate": true },
#     "stack": { "name": "rails",
#                "impl_dirs": ["app","lib","db/migrate"],
#                "ui_dirs": ["app/views","app/controllers"],
#                "test_dir": "test", "operator_test_dir": "test/system",
#                "test_command": "bin/rails test" } }
#
# With no config in a git repo, the detected stack's preset is used in memory (see
# harness_implicit_profile); outside a git repo the enforcing gates stay inert. Nothing is
# hardcoded to any one stack — the gates read impl_dirs / ui_dirs / operator_test_dir
# / test_command from the profile.

# Repo root of the project the hook is acting on.
harness_repo() {
  git -C "${CLAUDE_PROJECT_DIR:-$PWD}" rev-parse --show-toplevel 2>/dev/null \
    || printf '%s' "${CLAUDE_PROJECT_DIR:-$PWD}"
}

# Path to the project's harness config, or empty if none.
harness_cfg() {
  local repo; repo="$(harness_repo)"
  [ -f "$repo/.claude/harness.json" ] && printf '%s' "$repo/.claude/harness.json"
}

# With no harness.json in a git repo, the detected stack's preset stands in, held in memory so nothing
# is written to the repo. The commit gate enforces and the verification gate only warns, so a repo
# nobody configured still can't ship an untested tree.
harness_implicit_profile() {
  local repo stack preset root
  repo="$(harness_repo)"
  git -C "$repo" rev-parse --show-toplevel >/dev/null 2>&1 || return 0
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  declare -F harness_detect_stack >/dev/null || . "$root/lib/harness_detect.sh"
  stack="$(harness_detect_stack "$repo")"
  preset="$root/stacks/$stack.json"; [ -f "$preset" ] || preset="$root/stacks/generic.json"
  [ -f "$preset" ] || return 0
  jq -c '{implicit: true, components: {verification_gate: true, commit_gate: true}, stack: .}' "$preset" 2>/dev/null
}

# The config the hooks act on: harness.json if present, else the implicit profile, else nothing.
harness_cfg_json() {
  if [ -n "${_harness_cfg_dir:-}" ] && [ "$_harness_cfg_dir" = "${CLAUDE_PROJECT_DIR:-$PWD}" ]; then
    printf '%s' "$_harness_cfg_json"; return
  fi
  local cfg; cfg="$(harness_cfg)"
  if [ -n "$cfg" ]; then cat "$cfg" 2>/dev/null; else harness_implicit_profile; fi
}

# A hook on a hot path (every Bash call) reads the config once instead of once per hcfg.
harness_load_cfg() {
  _harness_cfg_json="$(harness_cfg_json)"; _harness_cfg_dir="${CLAUDE_PROJECT_DIR:-$PWD}"
}

# The verification gate warns instead of blocking: opted down with the marker, or running implicitly.
harness_verification_warn() {
  [ -f "$(harness_repo)/.claude/.verification-warn" ] && return 0
  [ -z "$(harness_cfg)" ] && [ -n "$(harness_implicit_profile)" ]
}

# Each gate that is on and whether it blocks or only warns, comma-separated ("none on" if none), so
# nobody mistakes a warning for a guard. The session banner and the status line both print it.
harness_gate_modes() {
  local repo vmode gates=() line
  repo="$(harness_repo)"
  if component_on verification_gate; then
    if harness_verification_warn; then vmode=warns; else vmode=blocks; fi
    gates+=("verification $vmode")
    if [ "$(hcfg '.components."commit_gate"' 'true')" != "false" ]; then
      if [ -f "$repo/.claude/.verification-warn" ]; then gates+=("commit warns"); else gates+=("commit blocks"); fi
    fi
    component_on review_gate && gates+=("review $vmode")
  fi
  if component_on pipeline_gate; then
    if [ -f "$repo/.claude/.pipeline-block" ]; then gates+=("pipeline blocks"); else gates+=("pipeline warns"); fi
  fi
  [ "${#gates[@]}" -gt 0 ] || { printf 'none on'; return; }
  line="$(printf '%s, ' "${gates[@]}")"; printf '%s' "${line%, }"
}

# jq read with a default. Usage: hcfg '.stack.test_command' 'bin/rails test'
# Note: we do NOT use jq's `//` operator — it treats a literal `false` as empty, which would make a
# `components.<x>: false` toggle silently fall back to its default. Read the value raw and treat only
# jq's `null` (missing key) and the empty string as "absent → use default"; `false` is preserved.
hcfg() {
  local json; json="$(harness_cfg_json)"
  if [ -z "$json" ]; then printf '%s' "${2:-}"; return; fi
  local v; v="$(printf '%s' "$json" | jq -r "${1}" 2>/dev/null)"
  if [ -n "$v" ] && [ "$v" != "null" ]; then printf '%s' "$v"; else printf '%s' "${2:-}"; fi
}

# Component toggle. Enforcing gates default OFF when unconfigured (safe/inert).
# Usage: component_on verification_gate   (pass a default as $2 to override)
component_on() {
  [ "$(hcfg ".components.\"$1\"" "${2:-false}")" = "true" ]
}

# Newline list of dirs for a stack key (impl_dirs, ui_dirs).
stack_dirs() {
  local json; json="$(harness_cfg_json)"; [ -n "$json" ] || return 0
  printf '%s' "$json" | jq -r ".stack.$1[]? // empty" 2>/dev/null
}

# Is a repo-relative path under any dir listed for <key>?
path_under() {  # path_under <rel-path> <key>
  local rel="$1" key="$2" d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    case "$rel" in "$d"/*|"$d") return 0 ;; esac
  done < <(stack_dirs "$key")
  return 1
}

# Tests and generated files don't count toward the size of a change: in clean-room run 9 half of a
# sensible part was tests. Goes by name, because a repo's test_dir can hold product code too.
harness_size_exempt() { # harness_size_exempt <rel-path>
  case "$1" in
    test/*|tests/*|spec/*|__tests__/*|e2e/*|*/test/*|*/tests/*|*/spec/*|*/__tests__/*|*/e2e/*) return 0 ;;
    db/schema.rb|*/db/schema.rb|db/structure.sql|*/db/structure.sql) return 0 ;;
  esac
  case "${1##*/}" in
    test_*.*|*_test.*|*_spec.*|*.test.*|*.spec.*) return 0 ;;
    *.lock|bun.lockb|package-lock.json|pnpm-lock.yaml|go.sum) return 0 ;;
  esac
  return 1
}

# Size of the work in flight: the tree against HEAD, new files included, .claude, tests and generated
# files left out. Binary files count as files but add no lines.
harness_diff_size() { # harness_diff_size <repo> -> "<files> <lines>"
  local files=0 lines=0 added removed f n
  while IFS=$'\t' read -r -d '' added removed f; do
    [ -n "$f" ] || { IFS= read -r -d '' f; IFS= read -r -d '' f; }   # a rename: old path, then new
    harness_size_exempt "$f" && continue
    files=$((files + 1))
    [ "$added" = - ] || lines=$((lines + added + removed))
  done < <(git -C "$1" diff --numstat -z HEAD -- . ':(exclude).claude' 2>/dev/null)
  while IFS= read -r -d '' f; do
    harness_size_exempt "$f" && continue
    files=$((files + 1))
    n="$(wc -l < "$1/$f" 2>/dev/null || echo 0)"; lines=$((lines + n))
  done < <(git -C "$1" ls-files -z --others --exclude-standard -- . ':(exclude).claude' 2>/dev/null)
  printf '%s %s\n' "$files" "$lines"
}

# Past this size a change is hard to review well.
HARNESS_REVIEW_MAX_FILES=20
HARNESS_REVIEW_MAX_LINES=400
harness_over_review_limit() { # harness_over_review_limit <files> <lines>
  [ "$1" -gt "$HARNESS_REVIEW_MAX_FILES" ] || [ "$2" -gt "$HARNESS_REVIEW_MAX_LINES" ]
}

# The session's marker files: `.lead` while the engineer leads, `.lead-open` during a handover.
harness_session_mark() { # harness_session_mark <session id> -> path prefix
  printf '%s/harness-guardrails-gate/%s-' "${TMPDIR:-/tmp}" "$(printf '%s' "$1" | tr -cd 'A-Za-z0-9_-')"
}

# Green test runs, recorded per working-tree hash so a gate can tell a tested tree from an untested
# one. The record lives in the git common dir, shared by every worktree and never committed.
harness_pass_file() { # harness_pass_file <repo>
  local common; common="$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  printf '%s' "$common/harness-test-passes"
}

# The working tree as it stands, untracked files in and ignored files out; a throwaway index keeps the
# real one untouched. .claude/ is left out, as review_verify.sh does: it holds config, markers and the
# review artifact, and writing a review must not make a tested tree look untested.
harness_worktree_tree() { # harness_worktree_tree <repo>
  local idx rc=0 tree
  idx="$(mktemp "${TMPDIR:-/tmp}/harness-index.XXXXXX")" || return 1
  # No real index yet (nothing ever staged): an empty file isn't a valid index, so let git start one.
  # -p keeps the index mtime: a fresh one makes git trust stale stat data for a same-size rewrite.
  cp -p "$(git -C "$1" rev-parse --path-format=absolute --git-path index)" "$idx" 2>/dev/null || rm -f "$idx"
  tree="$(GIT_INDEX_FILE="$idx" git -C "$1" add -A 2>/dev/null &&
          GIT_INDEX_FILE="$idx" git -C "$1" rm -r -q --cached --ignore-unmatch -- .claude >/dev/null 2>&1 &&
          GIT_INDEX_FILE="$idx" git -C "$1" write-tree 2>/dev/null)" || rc=1
  rm -f "$idx"
  [ "$rc" = 0 ] && [ -n "$tree" ] && printf '%s' "$tree"
}

# HEAD's committed tree, keyed the same way (.claude/ left out) so it matches a recorded pass.
harness_head_tree() { # harness_head_tree <repo>
  local idx rc=0 tree
  idx="$(mktemp "${TMPDIR:-/tmp}/harness-index.XXXXXX")" || return 1
  rm -f "$idx"
  tree="$(GIT_INDEX_FILE="$idx" git -C "$1" read-tree HEAD 2>/dev/null &&
          GIT_INDEX_FILE="$idx" git -C "$1" rm -r -q --cached --ignore-unmatch -- .claude >/dev/null 2>&1 &&
          GIT_INDEX_FILE="$idx" git -C "$1" write-tree 2>/dev/null)" || rc=1
  rm -f "$idx"
  [ "$rc" = 0 ] && [ -n "$tree" ] && printf '%s' "$tree"
}

harness_has_pass() { # harness_has_pass <repo> <tree> <test_command>
  local f; f="$(harness_pass_file "$1")" || return 1
  [ -f "$f" ] && grep -qxF "$2"$'\t'"$3" "$f"
}

harness_record_pass() { # harness_record_pass <repo> <tree> <test_command>
  local f; f="$(harness_pass_file "$1")" || return 0
  [ -n "$2" ] && ! harness_has_pass "$1" "$2" "$3" && printf '%s\t%s\n' "$2" "$3" >> "$f" 2>/dev/null
  return 0
}

# test_command and nothing else: a leading cd, `mise exec --`, caffeinate/time and trailing redirects are
# fine. Anything more could change what ran or hide its exit code.
harness_plain_test_run() { # harness_plain_test_run <command> <test_command>
  local c
  c=$(printf '%s' "$1" | sed -E \
    -e 's/^[[:space:]]*cd[[:space:]]+("[^"]*"|[^[:space:];&|]+)[[:space:]]*(&&|;)[[:space:]]*//' \
    -e 's/^(caffeinate([[:space:]]+-[a-zA-Z]+)*|time)[[:space:]]+//' \
    -e 's/^mise[[:space:]]+(exec|x)([[:space:]]+[^[:space:];&|<>-][^[:space:];&|<>]*)*[[:space:]]+--[[:space:]]+//' \
    -e 's/([[:space:]]+[0-9&]?>>?[[:space:]]*&?[^[:space:];&|<>]+)+[[:space:]]*$//' \
    -e 's/[[:space:]]+$//')
  [ -n "$2" ] && [ "$c" = "$2" ]
}

# Record a green run for the tree it started on. The agent can edit while a background run is going, so a
# run whose code or tests changed underneath it proves nothing (exit 1). A suite that only rewrote a
# lockfile or a schema dump also covers the tree it left behind, or the next commit would need a second run.
harness_record_run() { # harness_record_run <repo> <tree before> <test_command>
  local after f d only_generated=1
  after="$(harness_worktree_tree "$1")" || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    path_under "$f" impl_dirs && return 1
    for d in "$(hcfg '.stack.test_dir' '')" "$(hcfg '.stack.operator_test_dir' '')"; do
      [ -n "$d" ] && [[ "$f" == "$d"/* ]] && return 1
    done
    case "$f" in
      *.lock|*.lockb|*package-lock.json|*pnpm-lock.yaml|*go.sum|db/schema.rb|db/structure.sql) ;;
      *) only_generated=0 ;;
    esac
  done < <(git -C "$1" diff --name-only --no-renames "$2" "$after" 2>/dev/null)
  harness_record_pass "$1" "$2" "$3"
  [ "$only_generated" = 1 ] && harness_record_pass "$1" "$after" "$3"
  return 0
}

# Commands that run tests: the resolved test_command, the stack preset's test_runners, and any the repo
# lists in its own stack.test_runners. The preset is read by name, so a harness.json written before
# test_runners existed still gets them.
harness_test_runners() { # harness_test_runners <repo>
  local root name preset
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  declare -F harness_resolve_test_command >/dev/null || . "$root/lib/harness_detect.sh"
  name="$(hcfg '.stack.name' '')"
  preset="$root/stacks/$name.json"
  {
    harness_resolve_test_command "$1" "$(hcfg '.stack.test_command' '')" "$name"; echo
    [ -n "$name" ] && [ -f "$preset" ] && jq -r '.test_runners[]? // empty' "$preset" 2>/dev/null
    harness_cfg_json | jq -r '.stack.test_runners[]? // empty' 2>/dev/null
  } | awk 'NF && !seen[$0]++'
}

# The command a test run boils down to: the commit gate's run_tests.sh rewrite unwrapped, then a leading
# cd, VAR=value assignments, caffeinate/time and a hand-typed run_tests.sh dropped.
harness_test_core() { # harness_test_core <command>
  local c="$1" q="'" re="^\(cd '[^']*' && bash '[^']*/tools/run_tests\.sh' --timeout [0-9]+ --wait [0-9]+ -- '(.*)'\)$"
  if [[ "$c" =~ $re ]]; then c="${BASH_REMATCH[1]}"; c="${c//"'\\''"/"'"}"; fi
  printf '%s' "$c" | sed -E \
    -e 's/^[[:space:]]*cd[[:space:]]+("[^"]*"|[^[:space:];&|]+)[[:space:]]*(&&|;)[[:space:]]*//' \
    -e "s/^([A-Za-z_][A-Za-z0-9_]*=(\"[^\"]*\"|$q[^$q]*$q|[^[:space:]]*)[[:space:]]+)*//" \
    -e 's/^(caffeinate([[:space:]]+-[a-zA-Z]+)*|time)[[:space:]]+//' \
    -e 's/^(bash[[:space:]]+)?[^[:space:]]*tools\/run_tests\.sh([[:space:]]+--[a-z-]+([[:space:]]+[^[:space:]-][^[:space:]]*)?)*[[:space:]]+--[[:space:]]+//'
}

# Echoes the runner a command starts with, if any. A runner matches as whole words: `pytest` is not
# `pytest-watch`, and `bin/rails test` is not `bin/rails test:system`.
harness_test_runner_of() { # harness_test_runner_of <repo> <command>
  local core r
  core="$(harness_test_core "$2")"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$core" in "$r"|"$r "*|"$r;"*|"$r|"*|"$r&"*|"$r>"*|"$r<"*) printf '%s' "$r"; return 0 ;; esac
  done < <(harness_test_runners "$1")
  return 1
}

# A test run whose exit code something after it replaces: `; echo $?`, `|| true`, `| tail`.
harness_test_masked() { # harness_test_masked <command> <runner>
  local rest
  rest="$(harness_test_core "$1")"; rest="${rest#"$2"}"
  rest="$(printf '%s' "$rest" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g")"
  [[ "$rest" == *'|'* || "$rest" == *';'* ]]
}

harness_unquote() { local s="$1"; case "$s" in \"*\"|\'*\') s="${s:1:${#s}-2}" ;; esac; printf '%s' "$s"; }
harness_expand_home() {
  local s; s=$(harness_unquote "$1")
  case "$s" in
    "~"|"~/"*) s="$HOME${s:1}" ;;
    '$HOME'|'$HOME/'*) s="$HOME${s:5}" ;;
    '${HOME}'*) s="$HOME${s:7}" ;;
  esac
  printf '%s' "$s"
}

# What a command ships, as ship_command.awk prints it. A command that crashes the reader (awk runs out of
# stack on thousands of nested parentheses) counts as a commit from a directory nobody can read.
harness_ship() { # harness_ship <command>
  [[ "$1" == *git* || "$1" == *gh* ]] || return 0
  printf '%s\n' "$1" | LC_ALL=C awk -f "$(dirname "${BASH_SOURCE[0]}")/ship_command.awk" 2>/dev/null ||
    printf 'commit\t-\t$\n'
}

# commit, push (git push or gh pr create), or nothing. A commit wins over a push.
harness_ship_kind() { # harness_ship_kind <command>
  local s; s=$(harness_ship "$1")
  case $'\n'"$s" in *$'\ncommit\t'*) printf commit ;; *$'\npush\t'*) printf push ;; esac
}

# The repos a command commits to or pushes from, one line each: "<commit|push|both><TAB><state><TAB><top>".
# A directory that isn't a repo, or can't be read (`git -C "$D" commit`), counts as the shell's cwd: a `cd`
# that fails, or runs in a subshell, leaves the commit there. A repo the command itself creates is left out.
# both is a commit and then a push; a push before the commit isn't reported.
# state is ok, unreadable, or norepo: unreadable, and the cwd (given as top) isn't in a repo either.
harness_ship_targets() { # harness_ship_targets <command> <cwd>
  local cwd="$2" kind created d state top
  harness_ship "$1" | while IFS=$'\t' read -r kind created d; do
    d=$(harness_expand_home "$d"); state=ok
    case "$d" in
      *'$'*) [ "$created" = new ] && continue; d="$cwd"; state=unreadable ;;
      /*) ;;
      *) d="$cwd/$d" ;;
    esac
    if ! top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null); then
      [ "$created" = new ] && continue
      if ! top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null); then
        [ "$state" = unreadable ] || continue
        state=norepo; top="$cwd"
      fi
    fi
    printf '%s\t%s\t%s\n' "$kind" "$state" "$top"
  done | awk -F'\t' '
    !($3 in kind) { order[++n] = $3; kind[$3] = $1; state[$3] = $2; next }
    $1 == "push" && kind[$3] == "commit" { kind[$3] = "both" }
    $1 == "commit" && kind[$3] == "push" { kind[$3] = $1 }
    $2 != "ok" { state[$3] = $2 }
    END { for (i = 1; i <= n; i++) print kind[order[i]] "\t" state[order[i]] "\t" order[i] }'
}

# The directory a command that ships nothing acts on: a leading `cd <dir>`, else `git -C <dir>`, else the cwd.
harness_command_dir() { # harness_command_dir <command> <cwd>
  local cwd="$2" d="" cd_re='^[[:space:]]*cd[[:space:]]+("[^"]*"|[^[:space:];&|]+)[[:space:]]*(&&|;)'
  local gc_re='git[[:space:]]+-C[[:space:]]+("[^"]*"|[^[:space:];&|]+)'
  if [[ "$1" =~ $cd_re ]] || [[ "$1" =~ $gc_re ]]; then d=$(harness_expand_home "${BASH_REMATCH[1]}"); fi
  case "$d" in "") printf '%s' "$cwd" ;; /*) printf '%s' "$d" ;; *) printf '%s' "$cwd/$d" ;; esac
}
