#!/usr/bin/env bash
# PreToolUse gate — the first edit of a session waits until the guardrails skill is loaded.
#
# The SessionStart nudge alone wasn't enough: in harness-bench runs a third of agents edited without
# ever loading guardrails, often through Bash (`sed -i`, a heredoc) where no file-tool hook fires. So
# this gate watches Bash writes too, and denies edit-like calls while the transcript has no guardrails
# Skill call since the last compaction. It keeps denying until the skill loads (Haiku retried
# straight through a single deny in 4 of 29 bench runs), but at most three times per context, so an
# agent that can't load it isn't stuck.
#
# Commands that reach a remote environment (kamal deploy, kubectl exec...) wait for the skill too, and a
# red test run fires DEBUG (see below).
#
# Three stops wait for the engineer, not for a skill: PLAN FIRST before any implementation, SIZE STOP
# when uncommitted work grows past the review limit (see engineer_stops), and COMMIT STOP when code
# changed after the engineer last spoke (see commit_stop). Only an answer clears them.
#
# Defaults ON; set components.guardrails_gate to false in .claude/harness.json to turn it off.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; . "$HERE/_harness_lib.sh"

[ "$(hcfg '.components."guardrails_gate"' 'true')" = "false" ] && exit 0

input=$(cat)
field() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }
tool=$(field .tool_name)
repo=$(harness_repo)

blank_quotes() { printf '%s' "$1" | sed -E "s/'[^']*'//g; s/\"[^\"]*\"//g"; }

# Every Bash write form except redirects and tee, whose targets can be resolved.
bash_edits_files() {
  local cmd; cmd=$(blank_quotes "$1")
  printf '%s' "$cmd" | grep -qE '(^|[;&|(]|\n)[[:space:]]*(sudo[[:space:]]+)?(cp|mv|rm|touch|patch|install|ln|truncate)[[:space:]]' && return 0
  printf '%s' "$cmd" | grep -qE '(sed|perl|ruby)[[:space:]]+(-[a-zA-Z]*[[:space:]]+)*-[a-zA-Z]*i' && return 0
  printf '%s' "$cmd" | grep -qE '(rubocop[[:space:]].*-[aA]\b|rails[[:space:]]+(g|generate|destroy)\b|git[[:space:]]+(apply|restore|checkout)[[:space:]])' && return 0
  printf '%s' "$1" | grep -qE 'File\.write|write_text\(|open\([^)]*,[[:space:]]*.w' && return 0
  return 1
}

# Bash counts only when it writes files. Quoted strings are blanked first so `grep ">" x` isn't a write.
bash_writes() {
  bash_edits_files "$1" && return 0
  local cmd; cmd=$(blank_quotes "$1")
  printf '%s' "$cmd" | grep -qE '(^|[;&|(]|\n)[[:space:]]*(sudo[[:space:]]+)?tee[[:space:]]' && return 0
  printf '%s' "$cmd" | sed -E 's#[0-9]*>+[[:space:]]*(/dev/null|&[0-9])##g' | grep -qE '>' && return 0
  return 1
}

# Commands that run code on, or change, a remote environment, by name: each pattern follows the tool and
# its options. Read-only subcommands (`kamal app logs`, `kubectl get`, `terraform plan`) don't match.
# A repo adds its own patterns in guardrails_gate.prod_commands and drops these with prod_defaults: false.
PROD_DEFAULTS=(
  'kamal OPTS (app (exec|boot|start|stop|remove|maintenance|live)|console|shell|dbc|rails|deploy|redeploy|rollback|remove|setup|env push|secrets|lock release|prune|accessory (exec|boot|reboot|restart|remove|start|stop))'
  '(fly|flyctl) OPTS (ssh|console|deploy|(postgres|pg) connect|secrets (set|unset|import)|machine (exec|destroy|stop|restart)|scale|(apps|volumes) destroy)'
  'heroku OPTS (run|pg:psql|pg:reset|pg:push|releases:rollback|config:(set|unset|add)|ps:(restart|scale)|apps:destroy|maintenance:on)'
  'cap [^[:space:]]+ (deploy|deploy:[^[:space:]]+|rollback)'
  '(terraform|tofu) OPTS (apply|destroy|import|taint|untaint|state (rm|mv|push))'
  'kubectl OPTS (exec|apply|delete|rollout|patch|edit|scale|replace|drain)'
)
# matching_segment <command, quotes already blanked> <pattern>... -> echoes the first matching command segment
matching_segment() {
  local opts='([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*'
  local lead='^[[:space:]]*(sudo[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*((bundle|bundler)[[:space:]]+exec[[:space:]]+|npx[[:space:]]+|bunx[[:space:]]+)?([^[:space:]]*/)?'
  local cmd="$1" p seg; shift
  while IFS= read -r seg; do
    for p in "$@"; do
      p="${p// OPTS /@}"; p="${p// /[[:space:]]+}"; p="${p//@/$opts[[:space:]]+}"
      printf '%s' "$seg" | grep -qE "$lead($p)([[:space:]]|\$)" && { printf '%s' "$seg" | sed -E 's/^[[:space:]]+//'; return 0; }
    done
  done < <(printf '%s' "$cmd" | tr ';&|()`' '\n\n\n\n\n\n'; echo)
  return 1
}

prod_command() {
  local p pats=()
  [ "$(hcfg '.guardrails_gate.prod_defaults' 'true')" = false ] || pats=("${PROD_DEFAULTS[@]}")
  while IFS= read -r p; do [ -n "$p" ] && pats+=("$p"); done < <(harness_cfg_json | jq -r '.guardrails_gate.prod_commands[]? // empty' 2>/dev/null)
  [ "${#pats[@]}" -gt 0 ] && matching_segment "$(blank_quotes "$1")" "${pats[@]}"
}

# Commands that settle part of the design from the shell: a new dependency, a generated model or migration.
# Installing what the project already lists (`npm install`, `bundle install`) decides nothing.
DESIGN_COMMANDS=(
  '(bundle|cargo|uv|poetry) add'
  'composer require'
  '(npm|pnpm|yarn|bun) OPTS (install|i|add) OPTS [^-[:space:]][^[:space:]]*'
  'go get OPTS [^-[:space:]][^[:space:]]*'
  'rails (g|generate) [^-[:space:]][^[:space:]]*'
  '(manage\.py|django-admin|python3? [^[:space:]]*manage\.py) startapp'
  '(php )?artisan make:[a-z-]+'
)
design_command() {
  local cmd seg
  # A quoted argument still counts as one (`npm install "zod@^3"`), so quotes become a placeholder.
  cmd=$(strip_heredocs "$1" | sed -E "s/'[^']*'/Q/g; s/\"[^\"]*\"/Q/g")
  seg=$(matching_segment "$cmd" "${DESIGN_COMMANDS[@]}") || return 1
  ! printf '%s' "$seg" | grep -qE '[[:space:]](-g|--global)([[:space:]]|$)'
}

# Every worktree of the repo counts as the repo: a sibling worktree holds the same code.
repo_roots() {
  [ -n "${roots:-}" ] || roots=$(printf '%s\n' "$repo"; git -C "$repo" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  printf '%s\n' "$roots"
}

outside_repo() { # outside_repo <absolute path>
  local p="$1" dir root
  case "$p" in /dev/*) return 0 ;; esac
  [[ "$p" == */../* || "$p" == */.. ]] && return 1
  dir=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) && dir="$dir/$(basename "$p")"
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    [[ "$p/" == "$root/"* || ( -n "$dir" && "$dir/" == "$root/"* ) ]] && return 1
  done < <(repo_roots)
  return 0
}

# Anything it can't expand ($assigned holds earlier "name=value" assignments) fails, so the write stays gated.
expand_path() {
  local s="$1" name val i=0 re='\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)'
  case "$s" in "~"|"~/"*) s="$HOME${s:1}" ;; esac
  while [[ "$s" =~ $re ]] && [ $((i += 1)) -le 20 ]; do
    name="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    case "$name" in
      HOME) val="$HOME" ;;
      TMPDIR) val="${TMPDIR:-/tmp}" ;;
      *) val=$(printf '%s\n' "$assigned" | grep -E "^$name=" | tail -n 1); [ -n "$val" ] || return 1; val="${val#*=}" ;;
    esac
    s="${s/"${BASH_REMATCH[0]}"/$val}"
  done
  [[ "$s" == *'$'* || "$s" == *'`'* ]] && return 1
  printf '%s' "$s"
}

resolve_target() { # resolve_target <token as written> <cd base or ""> -> absolute path
  local t="$1"
  case "$t" in
    \'*\') t="${t:1:${#t}-2}"; [[ "$t" == *'$'* ]] && return 1 ;;
    \"*\") t="${t:1:${#t}-2}"; t=$(expand_path "$t") || return 1 ;;
    *) t=$(expand_path "$t") || return 1 ;;
  esac
  case "$t" in /*) ;; *) [ -n "$2" ] || return 1; t="$2/$t" ;; esac
  printf '%s' "$t"
}

# A heredoc body is inert data only when it feeds cat or tee; an interpreter or a pipe could run it.
strip_heredocs() {
  printf '%s\n' "$1" | awk -v q="'" '
    d != "" { line = $0; if (dash) sub(/^\t+/, "", line); if (line == d) d = ""; next }
    {
      print
      if (index($0, "<<<")) bad = 1
      s = $0; n = 0
      while (match(s, "<<-?[ \t]*[\"" q "]?[A-Za-z_][A-Za-z0-9_.-]*[\"" q "]?")) {
        pre = substr(s, 1, RSTART - 1); tok = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
        k = split(pre, parts, /[;&|]/); seg = parts[k]; sub(/^[ \t]+/, "", seg)
        if (seg !~ /^(cat|tee)([ \t]|$)/ || index(s, "|") || ++n > 1) bad = 1
        dash = (tok ~ /^<<-/); gsub("^<<-?[ \t]*[\"" q "]?|[\"" q "]$", "", tok); d = tok
      }
    }
    END { exit bad }'
}

# Shell commands that rewrite file contents, which Edit and Write would show as a diff. A heredoc
# body is stripped first, so a commit message fed through one doesn't count.
shell_edits_content() {
  printf '%s' "$(blank_quotes "$1")" | grep -qE '(sed|perl|ruby)[[:space:]]+(-[a-zA-Z]*[[:space:]]+)*-[a-zA-Z]*i' && return 0
  printf '%s' "$1" | grep -qE 'File\.write|write_text\(|open\([^)]*,[[:space:]]*.w' && return 0
  printf '%s' "$1" | grep -qE '<<-?[[:space:]]*["'"'"']?[A-Za-z_]' && bash_writes "$(strip_heredocs "$1")" && return 0
  return 1
}

# Vault notes and $TMPDIR logs pass; any write form it can't resolve keeps the command gated.
bash_writes_outside_repo_only() {
  local s blank assigned="" base="" a t n_ops n_tee targets found=0
  local tok='("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:];&|<>()"'"'"']+)'
  s=$(strip_heredocs "$1") || return 1
  bash_edits_files "$s" && return 1
  blank=$(blank_quotes "$s")
  [[ "$blank" == *'>('* ]] && return 1

  while IFS= read -r a; do
    a="${a#"${a%%[A-Za-z_]*}"}"
    t=$(resolve_target "${a#*=}" "") || continue
    assigned="$assigned${a%%=*}=$t"$'\n'
  done < <(printf '%s' "$s" | grep -oE "(^|[;&|[:space:]])[A-Za-z_][A-Za-z0-9_]*=$tok")

  local cd_re="^[[:space:]]*cd[[:space:]]+$tok[[:space:]]*(&&|;)"
  if [[ "$s" =~ $cd_re ]] && [ "$(printf '%s' "$blank" | grep -oE '(^|[;&|[:space:]])cd[[:space:]]' | wc -l)" -eq 1 ]; then
    base=$(resolve_target "${BASH_REMATCH[1]}" "") || base=""
  fi

  local no_dups='s/[0-9]*>>?[[:space:]]*&[0-9]*-?//g'
  n_ops=$(printf '%s' "$blank" | sed -E "$no_dups" | grep -oE '>>?' | wc -l)
  n_tee=$(printf '%s' "$blank" | grep -oE '(^|[;&|(]|[[:space:]])tee[[:space:]]' | wc -l)
  targets=$(printf '%s' "$s" | sed -E "$no_dups" | grep -oE "&?>>?[[:space:]]*$tok" | sed -E 's/^&?>>?[[:space:]]*//')
  [ "$(printf '%s' "$targets" | grep -c '')" -eq "$n_ops" ] || return 1
  t=$(printf '%s' "$s" | grep -oE "(^|[;&|(]|[[:space:]])tee[[:space:]]+(-a[[:space:]]+)?$tok[[:space:]]*($|[;&|)])" |
      sed -E 's/^.*tee[[:space:]]+(-a[[:space:]]+)?//; s/[[:space:]]*[;&|)]?$//')
  [ "$(printf '%s' "$t" | grep -c '')" -eq "$n_tee" ] || return 1
  targets=$(printf '%s\n%s' "$targets" "$t")

  while IFS= read -r a; do
    [ -n "$a" ] || continue
    t=$(resolve_target "$a" "$base") || return 1
    outside_repo "$t" || return 1
    found=$((found + 1))
  done <<< "$targets"
  [ "$found" -ge 1 ]
}

# Per session and agent: `<id>` and `<id>.bash` count edit and Bash denies, `<id>.loaded` the skill load.
smark=$(harness_session_mark "$(field .session_id)")
mkdir -p "${smark%/*}" 2>/dev/null || exit 0
mark="$smark$(field .agent_id | tr -cd 'A-Za-z0-9_-')"

# Compaction drops the loaded skill from context, so the main context has to load it again.
if [ "$(field .hook_event_name)" = SessionStart ]; then
  rm -f "$mark" "$mark.bash" "$mark.loaded" "$mark.debug" "$mark.reminded" "$mark.rerun" "$mark.shell" 2>/dev/null
  exit 0
fi

# Uncommitted implementation files of one worktree, one per line: worktree, content hash, path.
impl_state() { # impl_state <worktree>
  local d f specs=()
  while IFS= read -r d; do [ -n "$d" ] && specs+=(":(top,literal)$d"); done < <(stack_dirs impl_dirs)
  [ "${#specs[@]}" -gt 0 ] || return 0
  git --no-optional-locks -C "$1" status --porcelain -z -uall --no-renames -- "${specs[@]}" 2>/dev/null |
    while IFS= read -r -d '' f; do
      f="${f:3}"
      printf '%s\t%s\t%s\n' "$1" "$(git -C "$1" hash-object -- "$f" 2>/dev/null || echo gone)" "$f"
    done
}

# What the code looked like when the engineer last spoke, in every worktree.
record_seen() {
  local r t tmp="$smark.seen.$$"
  while IFS= read -r t; do impl_state "$t"; done > "$tmp" 2>/dev/null < <(
    repo_roots | while IFS= read -r r; do git -C "$r" rev-parse --show-toplevel 2>/dev/null; done | sort -u)
  mv -f "$tmp" "$smark.seen" 2>/dev/null
}

# The engineer approved the plan, which lasts the session.
plan_settled() { : > "$smark.decide" 2>/dev/null; rm -f "$smark.decide-wait" "$smark.decide-typed" 2>/dev/null; }

# The engineer answered. A size answer lasts until the next commit, in the marker the verification gate
# also reads, so the same change isn't asked about twice.
engineer_answered() {
  local sha tree
  record_seen
  if [ -f "$smark.size-wait" ]; then
    while IFS=$'\t' read -r sha tree; do
      mkdir -p "$tree/.claude/.review" 2>/dev/null && printf '%s\n' "$sha" > "$tree/.claude/.review/split-advised"
    done < "$smark.size-wait"
  fi
  rm -f "$smark.size-wait" 2>/dev/null
}

# Only the plan's last question offers these, so an answer to anything else doesn't approve a plan.
who_builds='^[[:space:]]*(agent builds|you lead)'
who_builds_offered() { field '.tool_input.questions[]?.options[]?.label' | grep -qiE "$who_builds"; }
who_builds_picked() { field '(.tool_response.answers? // .tool_input.answers? // {})[] | tostring' | grep -qiE "$who_builds"; }

# Answers the engineer typed instead of picking an offered option, one "question -> answer" per line.
typed_answers() {
  printf '%s' "$input" | jq -r '
    (.tool_input.questions // []) as $qs
    | (.tool_response.answers? // .tool_input.answers? // {}) | to_entries[]
    | .key as $q | (.value | if type == "array" then join(", ") else tostring end) as $a
    | [$qs[] | select(.question == $q) | .options[]?.label] as $labels
    | select(($labels | length) > 0 and ($labels | index($a)) == null)
    | select(reduce ($labels | sort_by(-length))[] as $l ($a; split($l) | join("")) | test("[^, ]"))
    | "\($q) -> \($a)" | gsub("\\s+"; " ")' 2>/dev/null
}

# "You lead, agent guides": the engineer writes the part and the agent's edits are refused. `.lead` lasts
# until the agent's commit of the part lands or the engineer hands the rest over ("you take over", "Agent
# builds"). `.lead-open` is a handover of one job, and the engineer's next message ends it.
guide_md="$(cd "$HERE/../skills/guardrails/references" 2>/dev/null && pwd)/GUIDE.md"
if [ -s "$smark.lead-commit" ]; then
  IFS=$'\t' read -r lead_head lead_tree < "$smark.lead-commit"
  [ "$(git -C "$lead_tree" rev-parse -q --verify HEAD)" = "$lead_head" ] || rm -f "$smark.lead" "$smark.lead-open"
  rm -f "$smark.lead-commit"
fi
lead_context() { # lead_context <hook event>
  local has=agent told=agent state="" notice="The agent has the files. Say \"I'll drive\" to take them back."
  if [ -n "$took_over" ]; then
    state="AGENT BUILDS: the engineer handed you the rest of this part, and the files stay open to you until they say \"I'll drive\". Start from the code as they left it. Show the result and ask before you commit."
  elif [ -e "$smark.lead" ] && [ -e "$smark.lead-open" ]; then
    has=job; notice="The agent has the files for this job. Your next message takes them back."
    state="YOU LEAD, HANDOVER: the engineer handed you a job, so you can edit until their next message. Do only that job, then list every file you touched and give the files back. Follow $guide_md."
  elif [ -e "$smark.lead" ]; then
    has=engineer; notice="You have the files. To hand them over, start a message with \"you take\" (one job) or \"you take over\" (the rest of this part)."
    state="YOU LEAD: the engineer is writing this part and you are guiding. The repo's files are locked to you. Follow $guide_md."
  fi
  # The engineer sees who has the files only when that changed since they were last told.
  [ -s "$smark.lead-told" ] && told=$(< "$smark.lead-told")
  if [ "$has" = "$told" ]; then notice=""; else printf '%s' "$has" > "$smark.lead-told" 2>/dev/null; fi
  [ -n "$state$notice" ] || return 0
  jq -nc --arg e "$1" --arg c "$state" --arg n "$notice" '
    (if $n == "" then {} else {systemMessage:$n} end)
    + (if $c == "" then {} else {hookSpecificOutput:{hookEventName:$e,additionalContext:$c}} end)'
}
# Only at the start of a message or answer: "why did you take that approach?" hands nothing over.
took_over=""
lead_words() { # lead_words <what the engineer said or picked>
  local start='^[[:space:]]*((ok|okay|yes|yep|sure|great|thanks|now|and|please)[,.!]?[[:space:]]+)*' end='([^[:alnum:]]|$)'
  local will="(i'll|i’ll|ill|i will|let me|i want to|i'm going to|i’m going to)" am="(i'm|i’m|im|i am)"
  local take='(back|over|back over|(it|this|them|the files) (back|over|back over|from here)|the (lead|wheel))'
  if grep -qiE "$start(you lead|my turn|i (drive|lead)|$will (drive|lead|take $take)|$am (driving|leading|taking $take))$end" <<< "$1"; then
    : > "$smark.lead"; rm -f "$smark.lead-open"
  elif [ -e "$smark.lead" ] && grep -qiE "$start(agent builds|take over|you (can )?(drive|take $take)|(you're|you’re|you are) driving)$end" <<< "$1"; then
    rm -f "$smark.lead" "$smark.lead-open"; took_over=1
  elif [ -e "$smark.lead" ] && grep -qiE "${start}you take$end" <<< "$1"; then
    : > "$smark.lead-open"
  fi 2>/dev/null
}

case "$(field .hook_event_name)" in
  PostToolUse)
    [ "$tool" = AskUserQuestion ] && lead_words "$(field '(.tool_response.answers? // .tool_input.answers? // {})[] | tostring')"
    case "$tool" in
      ExitPlanMode) plan_settled; engineer_answered ;;
      AskUserQuestion)
        # In clean-room run 9 the engineer turned down both options for a key and typed what they wanted
        # instead. The agent designed a third and built it unseen, so a typed answer to the plan needs
        # one more look before the build. In run 11 two early questions counted as approval, and the whole
        # feature was built with no plan shown.
        typed=$(typed_answers)
        engineer_answered
        if [ -e "$smark.decide" ]; then :
        elif [ -n "$typed" ] && { [ -s "$smark.decide-typed" ] || who_builds_offered; }; then
          printf '%s\n' "$typed" > "$smark.decide-typed" 2>/dev/null && : > "$smark.decide-wait" 2>/dev/null
        elif [ -z "$typed" ] && { [ -s "$smark.decide-typed" ] || who_builds_picked; }; then
          plan_settled
        fi ;;
    esac
    lead_context PostToolUse
    exit 0 ;;
  UserPromptSubmit)
    # Reports from other agents and background tasks arrive as prompts too, and nobody typed those.
    field .prompt | grep -qE '<(task-notification|agent-message|teammate-message)[ >]' && exit 0
    # A reply in chat clears the plan and size stops only while one is waiting; the request itself came
    # before them. For the commit stop every message counts, because only later changes are held.
    [ -e "$smark.decide-wait" ] && plan_settled
    engineer_answered
    rm -f "$smark.lead-open"
    lead_words "$(field .prompt | head -n 1)"
    [ -e "$smark.lead" ] && plan_settled   # "I'll drive" picks who builds too
    lead_context UserPromptSubmit
    exit 0 ;;
esac

# A red test run fires DEBUG. run_tests.sh records every run's exit code (commit_gate routes test runs
# through it), so a run the agent backgrounded or redirected is seen too. Until DEBUG.md is read, the
# next tool call carries a reminder and test reruns are denied, at most three times per red run. A red
# run from before this context's first tool call is someone else's and doesn't count.
note=""; red_at=""
trap '[ -n "$note" ] && printf "%s" "$red_at" > "$mark.reminded" 2>/dev/null &&
  jq -n --arg c "$note" "{hookSpecificOutput:{hookEventName:\"PreToolUse\",additionalContext:\$c}}"' EXIT
now=$(date +%s)
[ -s "$mark.since" ] || printf '%s' "$now" > "$mark.since" 2>/dev/null
case "$tool" in
  Read) [[ "$(field .tool_input.file_path)" =~ guardrails/(references/)?DEBUG\.md$ ]] && printf '%s' "$now" > "$mark.debug" ;;
  Bash) [[ "$(field .tool_input.command)" =~ guardrails/(references/)?DEBUG\.md ]] && printf '%s' "$now" > "$mark.debug" ;;
esac
num() { local v; v=$(cat "$1" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v" || printf 0; }
cwd=$(field .cwd)
gitdir=$(git -C "${cwd:-$repo}" rev-parse --path-format=absolute --git-dir 2>/dev/null)
if [ -n "$gitdir" ] && [ ! -e "$smark.lead" ] && IFS=$'\t' read -r red_rc red_at red_cmd 2>/dev/null < "$gitdir/harness-test-result" &&
   [[ "$red_rc" =~ ^[0-9]+$ && "$red_at" =~ ^[0-9]+$ ]] && [ "$red_rc" != 0 ] &&
   [ "$red_at" -ge "$(num "$mark.since")" ] && [ "$red_at" -gt "$(num "$mark.debug")" ]; then
  log=$(harness_test_core "$red_cmd" | grep -oE '(&>>?|[0-9]*>>?)[[:space:]]*[^&[:space:];|<>][^[:space:];&|<>]*' | head -n 1 |
        sed -E 's/^(&>>?|[0-9]*>>?)[[:space:]]*//')
  log=${log:-$gitdir/harness-test-run.log}
  debug_md="$(cd "$HERE/../skills/guardrails/references" 2>/dev/null && pwd)/DEBUG.md"
  msg="DEBUG FIRED: the last test run exited $red_rc (\`$red_cmd\`). Before naming a cause or rerunning, read $debug_md and follow it: D3 wants a CAUSE line from evidence, so start with the run's output in $log; D5 forbids an unchanged rerun. Test runs are refused until DEBUG.md is read."
  if [ "$tool" = Bash ] && harness_test_runner_of "$repo" "$(field .tool_input.command)" > /dev/null; then
    read -r b_at b_n 2>/dev/null < "$mark.rerun"
    [ "${b_at:-}" = "$red_at" ] && [[ "${b_n:-}" =~ ^[0-9]+$ ]] || b_n=0
    if [ "$b_n" -lt 3 ]; then
      printf '%s %s\n' "$red_at" "$((b_n + 1))" > "$mark.rerun" 2>/dev/null
      printf '%s' "$red_at" > "$mark.reminded" 2>/dev/null
      jq -n --arg r "$msg (deny $((b_n + 1)) of 3)" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
      exit 0
    fi
  fi
  [ "$(cat "$mark.reminded" 2>/dev/null)" = "$red_at" ] || note="$msg"
fi

# The gate sees the Skill call itself, because headless runs (--no-session-persistence) have no transcript.
case "$tool" in
  Skill) [[ "$(field .tool_input.skill)" =~ ^(harness:)?guardrails$ ]] && : > "$mark.loaded" 2>/dev/null; exit 0 ;;
esac

deny() {
  note=""
  jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
  exit 0
}

# locate <path> -> sets tree (the git worktree that holds it) and rel (the path inside it)
locate() {
  local p="$1" dir rest=""
  case "$p" in /*) ;; *) p="$repo/$p" ;; esac
  dir=$(dirname "$p"); rest=$(basename "$p")
  while [ ! -d "$dir" ] && [ "$dir" != / ]; do rest="$(basename "$dir")/$rest"; dir=$(dirname "$dir"); done
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  tree=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || tree=$(cd "$repo" && pwd -P)
  rel="$dir/$rest"; rel="${rel#"$tree"/}"
}

# Conflict resolution touches files someone else already reviewed, so the size and commit stops skip it.
merging() { # merging <worktree>
  local f gd
  gd=$(git -C "$1" rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
  for f in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do [ -e "$gd/$f" ] && return 0; done
  return 1
}

# Uncommitted work past the review limit, counting the file about to be added.
past_review_limit() { # past_review_limit <rel or ""> ; uses tree, sets size_sha size_files size_lines
  local f
  size_sha=$(git -C "$tree" rev-parse --verify -q HEAD || echo none)
  [ "$(cat "$tree/.claude/.review/split-advised" 2>/dev/null)" = "$size_sha" ] && return 1
  merging "$tree" && return 1
  [ -n "$1" ] && harness_size_exempt "$1" && return 1
  [ -e "$smark.lead" ] && return 1   # the engineer wrote it and knows its size
  read -r size_files size_lines < <(harness_diff_size "$tree")
  if [ -z "$1" ]; then
    design_command "$cmd" && size_files=$((size_files + 1))
  elif [ -z "$(git -C "$tree" status --porcelain -uall -- "$1" 2>/dev/null)" ]; then
    size_files=$((size_files + 1))
  fi
  harness_over_review_limit "$size_files" "$size_lines" || return 1
  [ -n "$1" ] && path_under "$1" impl_dirs && return 0
  while IFS= read -r f; do
    f="${f:3}"; path_under "${f##* -> }" impl_dirs && return 0
  done < <(git -C "$tree" status --porcelain -uall 2>/dev/null)
  return 1
}

# The engineer decides what gets built and in what pieces. In clean-room run 6 the agent picked the gems,
# tables and limits, then wrote 30 files in 90 seconds, and its first question came after all of it.
# A subagent is held too, or delegating the build would skip the question; it can't ask, so it hands back.
engineer_stops() {
  local tree="" rel="" path decides=false writes=false headless=false agent_note=""
  case "$tool" in
    Edit|Write|MultiEdit|NotebookEdit)
      path=$(field .tool_input.file_path); path=${path:-$(field .tool_input.notebook_path)}
      case "$path" in "") return 0 ;; /*) outside_repo "$path" && return 0 ;; esac
      locate "$path" || return 0
      case "$rel" in .claude/*) return 0 ;; esac
      writes=true; path_under "$rel" impl_dirs && decides=true ;;
    Bash)
      design_command "$cmd" && decides=true && writes=true
      shell_edits_content "$cmd" && ! bash_writes_outside_repo_only "$cmd" && writes=true
      [ "$writes" = true ] || return 0
      path=$(field .cwd); path=${path:-$repo}; outside_repo "$path/x" && path=$repo
      locate "$path/x" || return 0; rel="" ;;
    *) return 0 ;;
  esac
  # `claude -p` and SDK runs have nobody to answer, so there each stop refuses once.
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in sdk-*) headless=true ;; esac
  [ -n "$(field .agent_id)" ] && agent_note=" You are a subagent and can't ask: stop here and hand this back to the main agent, with what you have done so far."
  [ "$headless" = true ] && agent_note=" Nobody can answer in this run: write each choice and your reason in the report, build the smallest version, then retry."

  if [ "$decides" = true ] && [ ! -e "$smark.decide" ]; then
    : > "$smark.decide-wait" 2>/dev/null || return 0
    [ "$headless" != true ] && [ -s "$smark.decide-typed" ] &&
      deny "PLAN FIRST: the engineer answered part of the plan in their own words, and hasn't seen what you made of it:
$(cat "$smark.decide-typed")
Work out what that means for the plan, then show them the result and ask with AskUserQuestion whether to build it. For a new design, say how it works, what it costs, and what it needs at setup or deploy. Don't ask again about what they already settled. Retrying is refused again.$agent_note"
    [ "$headless" = true ] && plan_settled
    deny "PLAN FIRST: no implementation edit, new dependency or generated file until the engineer has approved a plan. Retrying is refused again. Answers to earlier questions don't approve one: keep what they settled, and don't ask it again. Write a short plan in your message, then ask about it with AskUserQuestion:
1. Choices the request leaves open: values, wording, behavior, dependencies, how data is stored, the time zone of any date shown, and every limit by its number (lengths, expiry times, grace periods, tries). Give your recommendation for each.
2. Anything you would add that was not asked for, including what a harness checklist recommends.
3. The parts, in order. A part is one working piece, with its tests, that a person can review and try. List the files in each by name and count them from that list, tests included. Aim for at most $HARNESS_REVIEW_MAX_FILES files and $HARNESS_REVIEW_MAX_LINES lines a part, not counting tests and generated files, but never cut a working piece in two to fit. A small change is one part.
4. Who builds the part you would start with, as the go-ahead question. Start one option's label with \"Agent builds\" and another's with \"You lead, agent guides\" (the engineer writes the code in their editor and you guide). Only an answer to this question starts the build. Ask again at the start of each part.
Build only what the engineer confirms, one part at a time: build it, test it, have it reviewed, show it with any choice the plan didn't list, and commit once the engineer approves. Then start the next part.$agent_note"
  fi
  if [ "$writes" = true ] && past_review_limit "$rel"; then
    grep -qxF "$size_sha"$'\t'"$tree" "$smark.size-wait" 2>/dev/null ||
      printf '%s\t%s\n' "$size_sha" "$tree" >> "$smark.size-wait" 2>/dev/null || return 0
    [ "$headless" = true ] && engineer_answered
    deny "SIZE STOP: this write brings the uncommitted work to $size_files files and $size_lines lines (limit: $HARNESS_REVIEW_MAX_FILES files or $HARNESS_REVIEW_MAX_LINES lines, not counting tests and generated files). Writes are refused until the engineer has answered. Tell the engineer what works now, what the piece you are on still needs, and what comes after it, then ask with AskUserQuestion: finish this piece and stop there for review and commit, or continue as one change? Recommend finishing the piece and stopping before the next one. If it already works, recommend reviewing and committing it now. Never propose cutting a working piece in two to fit the limit. The count starts again at each commit.$agent_note"
  fi
}

# This repo's worktrees that the command commits in.
commit_trees() {
  local kind state tree
  harness_ship_targets "$cmd" "${cwd:-$repo}" | while IFS=$'\t' read -r kind state tree; do
    [ "$kind" != push ] && ! outside_repo "$tree/x" && printf '%s\n' "$tree"
  done
}

# A yes covers the code as it was when the engineer gave it. In clean-room run 7 the engineer approved two
# fixes and their commit in one answer, so the fixes were committed before anyone had seen them.
commit_stop() {
  local tree trees=() changed list how
  [ "$tool" = Bash ] && [ "$(harness_ship_kind "$cmd")" = commit ] || return 0
  while IFS= read -r tree; do merging "$tree" || trees+=("$tree"); done < <(commit_trees)
  [ "${#trees[@]}" -gt 0 ] || return 0
  if blank_quotes "$(strip_heredocs "$cmd")" | grep -qE '(sed|perl|ruby)[[:space:]]+(-[a-zA-Z]*[[:space:]]+)*-[a-zA-Z]*i|rubocop[[:space:]].*-[aA]([[:space:]]|$)|git[[:space:]]+apply[[:space:]]'; then
    deny "COMMIT STOP: this command changes files and commits them in one step, so nobody can see the change first. Make the change on its own, show it to the engineer, then commit."
  fi
  changed=$(for tree in "${trees[@]}"; do impl_state "$tree"; done | awk -v seen="$smark.seen" 'BEGIN { while ((getline l < seen) > 0) s[l] = 1 } !($0 in s)' | cut -f3-)
  [ -n "$changed" ] || return 0
  list=$(printf '%s\n' "$changed" | head -n 10 | sed 's/^/  /')
  [ "$(printf '%s\n' "$changed" | wc -l)" -gt 10 ] && list="$list"$'\n'"  and more"
  how="Show the engineer what changed since then, with the test and review results, and ask with AskUserQuestion whether to commit it. Ask about this commit only: the next part is a separate question."
  [ -n "$(field .agent_id)" ] && how="You are a subagent and can't ask: stop here and hand this back to the main agent."
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in
    sdk-*) record_seen; how="Nobody can answer in this run: list these changes in the report, then retry." ;;
  esac
  deny "COMMIT STOP: this code changed after the engineer last answered, so they haven't agreed to commit it:
$list
An approval given before the change doesn't cover it, and retrying is refused again. $how"
}

# Holds subagents too, and doesn't wait for the skill: the files are the engineer's until they hand over.
lead_stop() {
  local path writes who="Suggest it as their next step instead: the file and line, what to change and why. If they may want you to do it, offer with AskUserQuestion and an option labeled \"You take it\"."
  [ -e "$smark.lead" ] && [ ! -e "$smark.lead-open" ] || return 0
  case "$tool" in
    Edit|Write|MultiEdit|NotebookEdit)
      path=$(field .tool_input.file_path); path=${path:-$(field .tool_input.notebook_path)}
      case "$path" in "") return 0 ;; /*) outside_repo "$path" && return 0 ;; esac
      locate "$path" || return 0
      case "$rel" in .claude/*) return 0 ;; esac ;;
    Bash)
      writes=$cmd; [ "$(harness_ship_kind "$cmd")" = commit ] && writes=$(strip_heredocs "$cmd")
      design_command "$cmd" || bash_writes "$writes" ||
        blank_quotes "$writes" | grep -qE 'git[[:space:]]+(-C[[:space:]]+[^[:space:]]+[[:space:]]+)?(reset|stash|clean)([[:space:]]|$)' || return 0
      bash_writes_outside_repo_only "$cmd" && return 0 ;;
    *) return 0 ;;
  esac
  [ -n "$(field .agent_id)" ] && who="You are a subagent: stop here and hand this back to the main agent."
  deny "YOU LEAD: the engineer is writing this part, so the repo's files are locked to you. $who A message of theirs that starts with \"you take\" hands you a job too. Only trying something out in a scratch copy? Make the copy as G5 of the guide shows; cp is refused wherever it writes. How to guide: $guide_md"
}
cmd=$(field .tool_input.command)
commit_stop
lead_stop
# Past this point the commit goes ahead; once it lands, the part is done and so is leading it.
if [ -e "$smark.lead" ] && [ "$tool" = Bash ] && [ "$(harness_ship_kind "$cmd")" = commit ]; then
  tree=$(commit_trees | sed -n 1p)
  [ -n "$tree" ] &&
    printf '%s\t%s\n' "$(git -C "$tree" rev-parse -q --verify HEAD)" "$tree" > "$smark.lead-commit" 2>/dev/null
fi

# With the skill loaded, the first shell rewrite of a repo file is refused once. In clean-room runs the
# agent's first write set its habit for the whole run: Edit first meant Edit throughout, a heredoc first
# meant shell writes throughout, out of reach of the engineer's diff view and the pipeline gate.
if [ -e "$mark.loaded" ]; then
  engineer_stops
  if [ "$tool" = Bash ] && [ -z "$(field .agent_id)" ] && [ ! -e "$mark.shell" ] &&
     shell_edits_content "$cmd" && ! bash_writes_outside_repo_only "$cmd" && : > "$mark.shell" 2>/dev/null; then
    note=""
    jq -n '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:
      "SHELL EDIT (once per session): this command rewrites a repo file from the shell. Make repo changes with Edit and Write instead: the engineer reviews each diff, and the pipeline gate sees only those tools (CODE.md). Redo this change with Edit or Write. If the shell is truly the right tool here, such as a bulk mechanical change, say why and run it again; it will not be refused a second time."}}'
  fi
  exit 0
fi

case "$tool" in
  Edit|Write|MultiEdit|NotebookEdit)
    # Vault notes and scratch files aren't repo code, and CODE.md is about repo files.
    path=$(field .tool_input.file_path); path=${path:-$(field .tool_input.notebook_path)}
    case "$path" in /*) outside_repo "$path" && exit 0 ;; esac
    budget="$mark" ;;
  Bash)
    if prod=$(prod_command "$cmd"); then budget="$mark.prod"; else
    if ! design_command "$cmd"; then
      bash_writes "$cmd" || exit 0
      bash_writes_outside_repo_only "$cmd" && exit 0
    fi
    # Its own budget, so false denies on writes it can't resolve never use up the file-edit denies.
    budget="$mark.bash"; fi ;;
  *) exit 0 ;;
esac

# Since the last compaction: a guardrails Skill call, or CODE.md read by the Read tool or a shell command.
loaded_since_compaction() {
  local from
  from=$(grep -nE '"subtype"[[:space:]]*:[[:space:]]*"compact_boundary"' "$1" | tail -n 1 | cut -d: -f1)
  tail -n +"$(( ${from:-0} + 1 ))" "$1" | grep -E 'guardrails' | jq -R 'fromjson? // empty' 2>/dev/null |
    jq -e -s 'any(.[]; .message.content? | arrays | any(.[];
      .type == "tool_use" and (
        (.name == "Skill" and ((.input.skill // "") | test("^(harness:)?guardrails$"))) or
        (.name == "Read" and ((.input.file_path // "") | test("guardrails/(references/)?CODE\\.md$"))) or
        (.name == "Bash" and ((.input.command // "") | test("guardrails/(references/)?CODE\\.md"))))))' >/dev/null 2>&1
}
transcript=$(field .transcript_path)
# A subagent's hooks get the parent's transcript; the parent loading the skill says nothing about the
# subagent's context, so read the subagent's own transcript instead.
agent=$(field .agent_id | tr -cd 'A-Za-z0-9_-')
[ -n "$agent" ] && [ -n "$transcript" ] && transcript="${transcript%.jsonl}/subagents/agent-$agent.jsonl"
[ -n "$transcript" ] && [ -f "$transcript" ] && loaded_since_compaction "$transcript" && { engineer_stops; exit 0; }

# The fourth attempt goes through, so an agent that can't load the skill isn't stuck.
denies=0; [ -f "$budget" ] && denies=$(wc -c < "$budget" | tr -d ' ')
[ "$denies" -ge 3 ] && { engineer_stops; exit 0; }
printf x >> "$budget" 2>/dev/null || exit 0
n=$((denies + 1))
hint=""
[ "$budget" = "$mark.bash" ] && hint=" Writing a note outside the repo? Use the Write or Edit tool with an absolute path; edits outside the repo are not gated."

[ -n "$note" ] && { hint="$hint $note"; printf '%s' "$red_at" > "$mark.reminded" 2>/dev/null; note=""; }
if [ "$budget" = "$mark.prod" ]; then
  jq -n --arg n "$n" --arg c "$prod" --arg hint "$hint" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",
    permissionDecisionReason:("PROD COMMAND (deny \($n) of 3): `\($c)` reaches a remote environment and the guardrails skill is not loaded. Load harness:guardrails, then read RUNTIME.md." + $hint)}}'
  exit 0
fi
jq -n --arg n "$n" --arg hint "$hint" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",
  permissionDecisionReason:("GUARDRAILS FIRST (deny \($n) of 3): the guardrails skill is not loaded, so this edit is refused. Retrying the edit will be refused again. Invoke the harness:guardrails skill, read references/CODE.md, and run its before-the-first-edit items (C0: trace a user-visible change from its entrypoint), then retry this edit." + $hint)}}'
exit 0
