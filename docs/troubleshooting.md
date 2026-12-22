# Troubleshooting & FAQ

## The banner says `harness: NOT configured`
There's no `.claude/harness.json` and you're not inside a git repo (or you're above the repo root).
Run `~/harness/install.sh .` in the project. Outside a git repo, the enforcing gates stay inert.
Inside a git repo with no config, the banner instead says it's using the detected preset in memory.
See [the implicit profile](configuration.md#no-config-the-implicit-profile).

## The banner doesn't appear at all
- The plugin isn't picked up yet — **restart Claude Code** (or run `/config` once) after installing.
- Confirm it's enabled: `claude plugin list` should show `harness@harness … enabled`.
- Confirm the marketplace is known: `claude plugin marketplace list`.

## `claude plugin install` / `marketplace add` can't find it
The marketplace is the public repo. Use `octanelabsdev/harness` (GitHub shorthand) or the full URL.
Behind a proxy/firewall, ensure github.com is reachable.

## `Marketplace harness is added but ignored` in every repo
`claude plugin list` shows `harness@harness … failed to load` with "Its source doesn't match its
extraKnownMarketplaces entry in user or managed settings". The `harness` entry in your **user** settings
(`~/.claude/settings.json`) has a `ref`/`sha` that the marketplace wasn't added with, so Claude Code
ignores the marketplace everywhere. Remove `ref` and `sha` from that user entry, leaving
`{"source": "github", "repo": "octanelabsdev/harness"}`, then restart. Pin versions in each project's
`.claude/settings.json`, not in user settings. Before v0.2.16, `/harness:update --apply` could write
that user entry when run from a worktree whose project settings file isn't tracked.

## Gates aren't firing
- Check `.claude/harness.json` → `components`: the gate must be `true`. `verification_gate`,
  `pipeline_gate` and `review_gate` default **off** when the key is missing; `commit_gate` follows
  `verification_gate`, except its secrets check, which runs unless `commit_gate` is `false`. (A repo with no `harness.json` at all gets
  [the implicit profile](configuration.md#no-config-the-implicit-profile).)
- Check the path you edited is under `stack.impl_dirs` — only the implementation surface is gated.
- Confirm `jq` is installed (the hooks parse config with it).

## The verification gate never mentions operator tests
That check needs both `stack.ui_dirs` (non-empty) and `stack.operator_test_dir` (non-empty). Stacks
with no UI layer (e.g. `generic`, `go`) intentionally skip it. Also note: git collapses a fully
*untracked* directory to one entry (`app/`), which can hide file-level granularity — commit a
placeholder so new files show individually.

## Hooks seem to fire twice
You probably have hooks in **both** a committed `settings.json` *and* the plugin (or an old
`$HOME`-path hook left behind). Remove the old `"hooks"` block from `settings.json`; the plugin
provides them. `tools/migrate_legacy.sh` finds and removes the old block (see
[Install](install.md#migrating-off-a-legacy-pre-plugin-install)).

## A teammate checked out the repo and nothing happened
Enabling a plugin per-project takes effect when they **trust the folder** and restart. If you used
`--local`, the enablement is in your gitignored `settings.local.json` and teammates won't get it —
use project scope (default) for team-wide, or have each teammate run `install.sh`.

## `${CLAUDE_PLUGIN_ROOT}` shows up literally
It's substituted by Claude Code in plugin **content** (skills/agents) and set as a real env var for
**hook processes** — but it is *not* expanded in ad-hoc Bash you run yourself. If you're testing a
hook by hand, run it as Claude Code would (it sets the variable), or substitute the path manually.

## Work vs. personal configs are mixing
The harness honors `CLAUDE_CONFIG_DIR`. Launch work sessions with your work config
(e.g. `CLAUDE_CONFIG_DIR=~/.claude-work claude`) — the banner will report the *work* global ruleset,
and the plugin cache/config stay under that home. The two never cross-read.

## Agents show as `BROKEN` in the banner
Broken symlinks in `.claude/agents/` — usually a bundle moved or an agent was renamed/removed.
Re-link them (see [agents.md](agents.md)).

## I want the gates to actually block, not warn
- Pipeline gate: `touch .claude/.pipeline-block`.
- Verification and commit gates: they block on a red `test_command` by default. If they only warn,
  a `.claude/.verification-warn` marker is in place (auto-bootstrap writes one); delete it once the
  warn phase is quiet on false positives.

## The verification gate says UNVERIFIED or SETUP ERROR
The suite didn't run to completion, so the gate refuses to pass it.
- **"another test run held the lock"**: another session or worktree of this repo was running the suite
  for longer than `stack.test_lock_wait_sec`. Let it finish, or raise the wait.
- **"exceeded …s and was killed"**: the suite is slower than `stack.test_timeout_sec`. Raise it; it's
  capped to fit the Stop hook's 1800s timeout.
- **SETUP ERROR**: one of those settings isn't whole seconds, or the lock file can't be created in the
  repo's git dir.
- **"no tests ran"**: the command passed, but every test summary in its output said 0 tests
  (`0 runs,`, `0 tests,` or `0 examples,`). The command doesn't match the suite, e.g. `bin/rails test` in an RSpec
  app. Set `stack.test_command` to `"auto"` or the right command; `/harness:doctor` shows what the
  gate will run.

## The verification gate fails with `Bundler::GemNotFound` or the wrong Ruby
Hooks inherit Claude Code's environment, which can carry a different Ruby than the repo's
`.ruby-version`. When mise has that Ruby installed, the gate runs the suite under
`mise exec ruby@<.ruby-version> --`; if you use mise for Ruby, run `mise install` so it does.
Otherwise the gate uses whatever Ruby the environment provides; rbenv's shims read `.ruby-version`
themselves. `/harness:doctor` says which applies.

## The `rails` MCP server won't connect (`-32602 Unsupported protocol version`)
Installers before v0.2.7 wrote a project `.mcp.json` running `bundle exec rails-mcp-server` and
suggested `gem "rails-mcp-server"` in the Gemfile. A project entry overrides your user-scope `rails`
server, and on a **legacy Rails app** (e.g. Rails 7.0 / rack 2.2) bundler can only resolve rails-mcp-server
**1.0.1**, because every protocol-compatible release (1.2.0+ switched to `fast-mcp`; 1.6.1/2.0.0 need
newer `activesupport`) conflicts with the app's locked deps. 1.0.1 → `mcp-rb 0.3.2` speaks **only** MCP
protocol `2024-11-05` and *hard-rejects* the newer version Claude Code offers instead of negotiating
down — so the handshake dies with `-32602`.

**Don't** try the mise shim (`~/.local/share/mise/shims/rails-mcp-server`) as a fix: it's
cwd-sensitive and, launched from the project dir, resolves to the same broken in-bundle 1.0.1 (its
`version` output from `$HOME` is misleading).

**Fix — one standalone server at user scope, by absolute path.** rails-mcp-server is a standalone
tool: it reads `~/.config/rails-mcp/projects.yml` and introspects by shelling into the target app's own
`bin/rails`, so it never needs to be in the app bundle.

1. Install a current version outside any bundle (`gem install rails-mcp-server` under a modern Ruby,
   or via mise global), then add it once per machine:
   `claude mcp add --scope user rails -- /absolute/path/to/rails-mcp-server --mode stdio`
   (re-running the installer prints this line with the path filled in).
2. In the app: delete the `rails` entry from `.mcp.json` (the whole file if it was the only one) and
   `gem "rails-mcp-server"` from the Gemfile, then `bundle install`.
3. Re-run the installer (or add `<name>: "/path/to/app"` to `projects.yml` yourself) and restart
   Claude Code. `/harness:doctor` should report the user-scope server and the registration, with no
   override warning.

2.0.0 (fast-mcp) negotiates the handshake and Claude Code connects.

## The docs header shows an older version
The version next to the repo link is GitHub's latest **release**, not the latest tag. A tag pushed
without a GitHub Release leaves it on the previous one; `tools/release.sh` creates both (see
[Install](install.md)). The browser also caches it per tab, so after a release open the site in a
new tab; a refresh keeps the old value.

## Validate a change to the harness itself
```sh
claude plugin validate . --strict
```
Runs the marketplace/plugin/skill checks. Use `--strict` in CI to fail on warnings.
