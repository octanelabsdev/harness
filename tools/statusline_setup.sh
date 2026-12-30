#!/usr/bin/env bash
# Sets up the harness status line for one engineer in one repo.
#
#   statusline_setup.sh --check   print where a status line is already set; exit 0 if none is set
#   statusline_setup.sh --apply   if none is set anywhere, write one to .claude/settings.local.json
#
# A status line set at a higher level replaces a lower one whole, so --apply never writes when the
# engineer already has one (user, project, local or managed settings). It writes the personal,
# uncommitted settings.local.json, so teammates aren't affected. Claude Code doesn't expand
# ${CLAUDE_PLUGIN_ROOT} in a status line command, so the command is a small wrapper in the config
# folder that finds this repo's installed harness and runs its tools/statusline.sh, which keeps it
# working across plugin updates.
set -uo pipefail
cfgdir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
repo="$(git -C "${CLAUDE_PROJECT_DIR:-$PWD}" rev-parse --show-toplevel 2>/dev/null)" ||
  { echo "statusline_setup: not inside a git repo" >&2; exit 2; }
local_settings="$repo/.claude/settings.local.json"

existing() {
  local f
  for f in "/Library/Application Support/ClaudeCode/managed-settings.json" /etc/claude-code/managed-settings.json \
           "$cfgdir/settings.json" "$repo/.claude/settings.json" "$local_settings"; do
    [ -f "$f" ] && jq -e 'has("statusLine")' "$f" >/dev/null 2>&1 && printf '%s\n' "$f"
  done
}

case "${1:-}" in
  --check)
    found="$(existing)"
    if [ -n "$found" ]; then printf 'A status line is already set in:\n%s\n' "$found"; exit 1; fi
    echo "No status line is set for this repo."; exit 0 ;;
  --apply) ;;
  *) echo "usage: statusline_setup.sh --check | --apply" >&2; exit 2 ;;
esac

found="$(existing)"
[ -z "$found" ] || { printf 'Left alone: a status line is already set in:\n%s\n' "$found"; exit 1; }

wrapper="$cfgdir/harness/statusline.sh"
mkdir -p "$cfgdir/harness" || exit 2
cat > "$wrapper" <<'EOF'
#!/usr/bin/env bash
# Written by the harness: runs the status line of the harness installed for this session's repo.
in="$(cat)"
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
dir="$(printf '%s' "$in" | jq -r '.workspace.project_dir // .cwd // empty' 2>/dev/null)"
root="$(jq -r --arg d "$dir" '[.plugins["harness@harness"][]? | select(.projectPath == $d or .scope == "user")]
  | sort_by(.scope != "project") | .[0].installPath // empty' "$cfg/plugins/installed_plugins.json" 2>/dev/null)"
[ -n "$root" ] && [ -f "$root/tools/statusline.sh" ] && printf '%s' "$in" | bash "$root/tools/statusline.sh"
EOF
chmod +x "$wrapper"

mkdir -p "$repo/.claude" || exit 2
current="{}"; [ -f "$local_settings" ] && current="$(cat "$local_settings")"
jq --arg c "bash \"$wrapper\"" '. + {statusLine: {type: "command", command: $c}}' <<< "$current" > "$local_settings.tmp" &&
  mv "$local_settings.tmp" "$local_settings" || { rm -f "$local_settings.tmp"; echo "statusline_setup: could not write $local_settings" >&2; exit 2; }
# It holds a path in this engineer's home folder, so keep it out of commits.
if ! git -C "$repo" check-ignore -q .claude/settings.local.json; then
  exclude="$(git -C "$repo" rev-parse --path-format=absolute --git-path info/exclude)" &&
    mkdir -p "$(dirname "$exclude")" && printf '.claude/settings.local.json\n' >> "$exclude"
fi
echo "Status line set in $local_settings (personal, not committed). It shows after the next reply."
