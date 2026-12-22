#!/usr/bin/env bash
# test_install.sh — behavior tests for the installer's rails MCP wiring: the app is registered in
# projects.yml, the user-scope server is used (never a project .mcp.json entry), and a missing
# server gets a `claude mcp add --scope user` line with an absolute path, never a version-manager shim.
#
# Each case runs install.sh against a throwaway HOME and a PATH holding only fakes plus jq/python3,
# so nothing on this machine is read or written. Wired into tools/ci.sh.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="$HERE/../install.sh"
pass=0; fail=0
ok() { printf '  ✔ %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  ✘ %s\n' "$1" >&2; fail=$((fail+1)); }
has()   { grep -qF -- "$2" <<< "$1" && ok "$3" || no "$3 — output lacked: $2"; }
lacks() { grep -qF -- "$2" <<< "$1" && no "$3 — output had: $2" || ok "$3"; }

# macOS sets TMPDIR with a trailing slash; the installer normalizes paths, so ours must match.
tmp="${TMPDIR:-/tmp}"; tmp="${tmp%"${tmp##*[!/]}"}"; ROOT="$(mktemp -d "${tmp:-/tmp}/harness-installtest.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# fresh <case> -> sets H (fake HOME), APP (target project), BIN (fake PATH dir)
fresh() {
  H="$ROOT/$1/home"; APP="$ROOT/$1/app"; BIN="$ROOT/$1/bin"
  mkdir -p "$H" "$APP" "$BIN"
  for t in jq python3; do ln -s "$(command -v "$t")" "$BIN/$t"; done
  printf '#!/bin/sh\nexit 1\n' > "$BIN/mise"; chmod +x "$BIN/mise"
}
user_rails() { printf '{"mcpServers":{"rails":{"command":"/opt/rails-mcp-server","args":["--mode","stdio"]}}}\n' > "$H/.claude.json"; }
install() { env -u CLAUDE_CONFIG_DIR HOME="$H" PATH="$BIN:/usr/bin:/bin" "$BASH" "$INSTALL" --stack rails --no-plugin --yes "$@" "$APP" 2>&1; }
PFILE() { printf '%s' "$H/.config/rails-mcp/projects.yml"; }

echo "rails MCP wiring:"

fresh user-scope; user_rails
out="$(install)"
has "$out" "using your user-scope 'rails' server" "user-scope server present -> used"
[ ! -e "$APP/.mcp.json" ] && ok "no project .mcp.json written" || no "project .mcp.json was written"
lacks "$out" 'gem "rails-mcp-server"' "no add-the-gem suggestion"
grep -qxF "\"app\": \"$APP\"" "$(PFILE)" && ok "app registered in projects.yml" || no "app missing from projects.yml: $(cat "$(PFILE)" 2>/dev/null)"
has "$out" "mcp         : user-scope 'rails' server" "summary reports the user-scope server"
out="$(install)"
has "$out" "already registered" "re-run -> reports existing registration"
[ "$(grep -c "$APP" "$(PFILE)")" = 1 ] && ok "re-run -> no duplicate projects.yml entry" || no "duplicate projects.yml entries"

fresh standalone
printf '#!/bin/sh\n' > "$BIN/rails-mcp-server"; chmod +x "$BIN/rails-mcp-server"
out="$(install)"
has "$out" "claude mcp add --scope user rails -- $BIN/rails-mcp-server --mode stdio" "no user-scope server -> prints add line with the absolute path"
has "$out" "NOT configured" "summary flags the missing server"

fresh shim
mkdir -p "$ROOT/shim/shims" "$ROOT/shim/real"
printf '#!/bin/sh\n' > "$ROOT/shim/shims/rails-mcp-server"; printf '#!/bin/sh\n' > "$ROOT/shim/real/rails-mcp-server"
chmod +x "$ROOT/shim/shims/rails-mcp-server" "$ROOT/shim/real/rails-mcp-server"
out="$(env -u CLAUDE_CONFIG_DIR HOME="$H" PATH="$BIN:$ROOT/shim/shims:/usr/bin:/bin" "$BASH" "$INSTALL" --stack rails --no-plugin --yes "$APP" 2>&1)"
lacks "$out" "/shims/rails-mcp-server --mode" "a shim on PATH is never offered"
has "$out" "no standalone 'rails-mcp-server' found" "shim only, no mise -> install hint"
printf '#!/bin/sh\necho %s\n' "$ROOT/shim/real/rails-mcp-server" > "$BIN/mise"
out="$(env -u CLAUDE_CONFIG_DIR HOME="$H" PATH="$BIN:$ROOT/shim/shims:/usr/bin:/bin" "$BASH" "$INSTALL" --stack rails --no-plugin --yes "$APP" 2>&1)"
has "$out" "-- $ROOT/shim/real/rails-mcp-server --mode stdio" "shim on PATH -> resolved through mise to the real install"

fresh shadow; user_rails
printf '{"mcpServers":{"rails":{"command":"bundle","args":["exec","rails-mcp-server"]}}}\n' > "$APP/.mcp.json"
out="$(install)"
has "$out" "WARN: .mcp.json has a 'rails' entry" "existing project entry -> override warning"

fresh collision; user_rails
mkdir -p "$H/.config/rails-mcp"; printf 'app: "/somewhere/else"' > "$(PFILE)"
out="$(install)"
has "$out" "WARN: 'app' in" "name taken by another path -> warning"
[ "$(wc -l < "$(PFILE)" | tr -d ' ')" = 0 ] && ok "name taken -> projects.yml untouched" || no "projects.yml changed on a name collision"

fresh newline; user_rails
mkdir -p "$H/.config/rails-mcp"; printf 'other: "/x"' > "$(PFILE)"
install >/dev/null
[ "$(sed -n 2p "$(PFILE)")" = "\"app\": \"$APP\"" ] && ok "file without a trailing newline -> entry on its own line" || no "bad append: $(cat "$(PFILE)")"

fresh nomcp; user_rails
out="$(install --no-mcp)"
[ ! -e "$(PFILE)" ] && ok "--no-mcp -> projects.yml not touched" || no "--no-mcp wrote projects.yml"
has "$out" "mcp         : skipped (--no-mcp)" "--no-mcp -> summary says skipped"

echo "doctor and status:"
tool() { env -u CLAUDE_CONFIG_DIR HOME="$H" PATH="$BIN:/usr/bin:/bin" CLAUDE_PROJECT_DIR="$APP" "$BASH" "$HERE/$1" 2>&1; }

fresh healthy; user_rails; install >/dev/null
out="$(tool harness_doctor.sh)"
has "$out" "user-scope 'rails' MCP server configured" "doctor: user-scope server found"
has "$out" "project registered in" "doctor: projects.yml registration found"
has "$out" "red test runs fire DEBUG: bin/rails test, bin/ci" "doctor: a rails install says red test runs fire DEBUG, listing the preset runners"
has "$(tool harness_status.sh)" "MCP (user scope):  rails  (configured)" "status: user-scope server shown"

fresh unwired; install >/dev/null; rm -f "$(PFILE)"
out="$(tool harness_doctor.sh)"
has "$out" "no user-scope 'rails' MCP server" "doctor: missing user-scope server flagged"
has "$out" "project not in" "doctor: missing registration flagged"
has "$(tool harness_status.sh)" "rails  NOT configured" "status: missing user-scope server shown"

fresh legacy; user_rails; mkdir -p "$APP/.claude"
printf '{"components":{},"stack":{"name":"rails","mcp":{"rails":{"command":"bundle","args":["exec","rails-mcp-server"]}}}}\n' > "$APP/.claude/harness.json"
printf '{"mcpServers":{"rails":{"command":"bundle","args":["exec","rails-mcp-server","--mode","stdio"]}}}\n' > "$APP/.mcp.json"
out="$(tool harness_doctor.sh)"
has "$out" ".mcp.json runs rails-mcp-server through bundle exec" "doctor: pre-mcp_user install -> bundled override flagged"
has "$out" "commit_gate is off, so test runs aren't recorded" "doctor: commit_gate off -> red runs not recorded is flagged"
has "$out" "project not in" "doctor: pre-mcp_user install -> registration checked via the stack preset"
has "$(tool harness_status.sh)" "MCP (user scope):  rails" "status: pre-mcp_user install -> user-scope server shown via the stack preset"

echo "projects.yml edge cases:"
fresh unicode; user_rails; APP="$ROOT/unicode/Café \"x\""; mkdir -p "$APP"
install >/dev/null; install >/dev/null; out="$(install)"
has "$out" "already registered" "non-ASCII/quoted path -> recognised on re-run"
[ "$(wc -l < "$(PFILE)" | tr -d ' ')" = 1 ] && ok "non-ASCII/quoted path -> one entry after three runs" || no "duplicated: $(cat "$(PFILE)")"
grep -qF 'Café' "$(PFILE)" && ok "non-ASCII written as-is, not \\u-escaped" || no "escaped: $(cat "$(PFILE)")"

fresh comment; user_rails; mkdir -p "$H/.config/rails-mcp"
printf '# my apps\napp: "%s" # main checkout\n' "$APP" > "$(PFILE)"
out="$(install)"
has "$out" "already registered" "entry with a trailing comment -> recognised"
[ "$(wc -l < "$(PFILE)" | tr -d ' ')" = 2 ] && ok "entry with a trailing comment -> not duplicated" || no "duplicated: $(cat "$(PFILE)")"

fresh badbytes; user_rails; mkdir -p "$H/.config/rails-mcp"; printf 'old: "/\xff"\n' > "$(PFILE)"
out="$(install)"
has "$out" "mcp         : user-scope 'rails' server" "non-UTF-8 projects.yml -> install still completes"

fresh symlink; user_rails
mkdir -p "$ROOT/symlink/real/app"; ln -s "$ROOT/symlink/real" "$ROOT/symlink/link"
APP="$ROOT/symlink/link/app"; git -C "$APP" init -q
install >/dev/null
has "$(tool harness_doctor.sh)" "project registered in" "installed via a symlinked path -> doctor finds the registration"

echo "tracker and glossary:"

fresh tracker-default; git -C "$APP" init -q; printf '# App\n' > "$APP/CLAUDE.md"
out="$(install)"
[ "$(jq -r .tracker "$APP/.claude/harness.json")" = fizzy ] && ok "no --tracker -> fizzy recorded in harness.json" || no "tracker not fizzy: $(cat "$APP/.claude/harness.json")"
head -1 "$APP/.claude/tracker.md" | grep -qF "harness tracker: fizzy" && ok "the fizzy tracker doc is copied to .claude/tracker.md" || no "tracker.md missing or wrong"
grep -qF "_Avoid_:" "$APP/GLOSSARY.md" && ok "an empty GLOSSARY.md with the entry format is created" || no "GLOSSARY.md missing"
[ "$(grep -c "GLOSSARY.md" "$APP/CLAUDE.md")" = 1 ] && ok "CLAUDE.md gains one glossary line" || no "CLAUDE.md glossary line: $(cat "$APP/CLAUDE.md")"
echo "## Rider" >> "$APP/GLOSSARY.md"; echo "board: Rides" >> "$APP/.claude/tracker.md"
out="$(install)"
grep -qF "## Rider" "$APP/GLOSSARY.md" && grep -qF "board: Rides" "$APP/.claude/tracker.md" && ok "re-run keeps an edited glossary and tracker doc" || no "re-run overwrote an edited file"
[ "$(grep -c "GLOSSARY.md" "$APP/CLAUDE.md")" = 1 ] && ok "re-run doesn't add the CLAUDE.md line twice" || no "CLAUDE.md line duplicated"
[ "$(jq -r .tracker "$APP/.claude/harness.json")" = fizzy ] && ok "re-run keeps the recorded tracker" || no "tracker lost on re-run"

fresh tracker-jira; git -C "$APP" init -q
out="$(install --tracker jira)"
[ "$(jq -r .tracker "$APP/.claude/harness.json")" = jira ] && head -1 "$APP/.claude/tracker.md" | grep -qF "harness tracker: jira" \
  && ok "--tracker jira -> recorded and its doc copied" || no "jira tracker: $out"
[ ! -e "$APP/CLAUDE.md" ] && ok "no CLAUDE.md -> none created" || no "CLAUDE.md was created"
out="$(install --tracker github)"
[ "$(jq -r .tracker "$APP/.claude/harness.json")" = github ] && has "$out" "describes jira" "switching tracker keeps the old doc and says so"

fresh tracker-bad; git -C "$APP" init -q
out="$(install --tracker trello)"; rc=$?
[ "$rc" = 2 ] && has "$out" "fizzy, github, jira, local" "an unknown tracker exits 2 naming the choices"

fresh tracker-local-scope; git -C "$APP" init -q; printf '# App\n' > "$APP/CLAUDE.md"
out="$(install --local)"
[ ! -e "$APP/GLOSSARY.md" ] && [ "$(grep -c GLOSSARY "$APP/CLAUDE.md")" = 0 ] && ok "--local touches no committed project file" || no "--local wrote GLOSSARY.md or CLAUDE.md"

echo "components:"
fresh components
install > /dev/null
[ "$(jq -r '.components.review_gate' "$APP/.claude/harness.json")" = true ] && ok "a default install turns the review gate on" || no "review_gate not on by default: $(jq -c .components "$APP/.claude/harness.json")"
install --components verification_gate > /dev/null
[ "$(jq -r '.components.review_gate' "$APP/.claude/harness.json")" = false ] && ok "an explicit --components list is taken as written" || no "--components list overridden: $(jq -c .components "$APP/.claude/harness.json")"

echo
if [ "$fail" = 0 ]; then echo "OK: install tests passed ($pass)."; else echo "FAIL: $fail install test(s) failed ($pass passed)." >&2; exit 1; fi
