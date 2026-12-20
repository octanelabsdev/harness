# Configuration: `.claude/harness.json`

The harness is config-driven. One file per project — `.claude/harness.json` — declares which
components are active and describes your stack. The hooks read it at runtime. With no file, a git
repo gets the implicit profile described below.

## No config: the implicit profile

A git repo with no `.claude/harness.json` (for example with `HARNESS_NO_AUTOBOOTSTRAP=1`, which
stops the harness writing one) isn't left unguarded. The hooks detect the stack, the same way
auto-bootstrap does, and use that preset in memory:

- **`commit_gate` enforces.** A commit, push or PR that touches the preset's `impl_dirs` needs a
  green run of the preset's `test_command` on that tree.
- **`verification_gate` warns.** At Stop it runs the suite and reports a failure, but doesn't block,
  as if `.claude/.verification-warn` were present.
- **Everything else stays off** (`pipeline_gate`, `review_gate`). The on-by-default hooks behave as
  usual.

Nothing is written to the repo. Pass records live in the git directory, not the working tree. The
`generic` preset has no `test_command`, so a repo with no detected stack gets no gates. The
SessionStart banner says when the implicit profile is in use. Outside a git repo, the hooks stay
inert.

## Schema

```jsonc
{
  "components": {
    "session_banner":    true,   // SessionStart status banner (informational; default shown)
    "skill_nudge":       true,   // SessionStart nudge to invoke skills (default on)
    "context_warning":   true,   // UserPromptSubmit warning at 100K/150K/250K tokens (default on)
    "verification_gate": true,   // Stop gate — runs test_command; blocks on failure
    "commit_gate":       true,   // PreToolUse — commit/push/PR needs a green test_command run on that tree (default: follows verification_gate)
    "pipeline_gate":     true,   // PreToolUse gate — DoR story required for feature edits
    "guardrails_gate":   true,   // PreToolUse — first edit waits for the guardrails skill, denied up to 3 times (default on)
    "review_gate":       false,  // Stop gate — require a verified blind-review artifact (opt-in, default off)
    "assess_gate":       false   // with pipeline_gate: the card also needs an /assess decision (opt-in, default off)
  },
  "tracker": "fizzy",                          // fizzy (default), github, jira or local: see .claude/tracker.md
  "context_warning": { "steps": [100000, 150000, 250000] }, // optional: context sizes, in tokens, that warn
  "guardrails_gate": {                          // optional: remote commands that wait for the guardrails skill
    "prod_commands": ["ssh prod-db"],           //   added to the default list
    "prod_defaults": true                       //   false drops the default list
  },
  "stack": {
    "name": "rails",                            // label, shown in the banner
    "impl_dirs":  ["app", "lib", "db/migrate"], // the "implementation surface" the gates care about
    "ui_dirs":    ["app/views", "app/controllers"], // subset whose change should ship an operator test
    "test_dir":   "test",                       // where unit/integration tests live
    "operator_test_dir": "test/system",         // where operator/e2e/journey tests live ("" = none)
    "test_command": "auto",                     // how to run the suite ("auto" = detect, "" = unknown)
    "test_runners": ["make check"],             // optional: more commands that count as a test run
    "test_timeout_sec": 600,                    // optional: kill a gate test run after this long
    "test_lock_wait_sec": 600,                  // optional: how long to wait for another session's run
    "split_threshold": {"files": 10, "lines": 400}, // optional: past either, the gate suggests a split
    "agents_bundle": {                          // optional: default agent bundle for /harness:agents
      "repo": "octanelabsdev/rails-agents",     //   owner/name slug or git URL
      "glob": ["rails-*.md", "dhh-code-reviewer.md"] // which files in the bundle are agents
    }
  }
}
```

### Field semantics
- **`tracker`** — where story cards live: `fizzy` (the default), `github`, `jira` or `local` (the
  `stories/` files). Set it with `/harness:init --tracker <name>`; a re-run without the flag keeps it.
  Init also copies that tracker's operations doc to `.claude/tracker.md` if there isn't one. The doc says
  how story-writer and product-manager create a card, record a "blocked by" edge, compute the frontier
  (cards ready to start, via `tools/frontier.rb`), label, and close a card. Fill in its project details,
  such as the board, repo or Jira project key; init never overwrites it. To switch trackers, delete it
  and re-run. Jira is reached through a Jira connector the user sets up; the harness doesn't install one.
  Init also creates an empty `GLOSSARY.md` (the DoR lint's _Avoid_ words) and adds one pointer line to
  `CLAUDE.md` if it exists, but not with `--local`.
- **`impl_dirs`** — a repo-relative path is "implementation" if it's under any of these. Drives
  *both* gates. Everything else (tests, config, docs, `.claude/`) is never gated.
- **`ui_dirs`** — a subset of the implementation surface whose change is expected to come with an
  operator-journey test. Leave `[]` for stacks with no UI layer.
- **`operator_test_dir`** — where journey/e2e tests live. If empty, the verification gate skips the
  operator-test check.
- **`test_command`** — the canonical check the verification gate **runs** on a Stop with impl changes;
  a non-zero exit blocks (see [components.md](components.md)). If empty, the gate only runs its
  advisory operator-test check. **`"auto"`** (the `rails` preset's default) picks the command for the
  configured `stack.name` on every run. For `rails`: `bundle exec rspec` when `spec/` exists and
  `rspec-rails` is in the bundle, otherwise `bin/rails test`. Any other value is run exactly as written,
  so an explicit `bin/ci` stays `bin/ci`. `"auto"` on a stack with no resolver blocks every Stop as a
  SETUP ERROR rather than skip the tests. `/harness:doctor` prints the command the gate will run and
  flags an explicit Rails command that doesn't match the repo's suite.
- **`test_runners`** (optional) — commands that count as a test run besides `test_command`, matched as
  whole words at the start of a Bash command (`pytest` matches `pytest tests/x`, not `pytest-watch`).
  The stack preset's list is always included, read by `stack.name`, so a `harness.json` written before
  the key existed still gets it; the repo's own list adds to it.
- **`test_timeout_sec`** / **`test_lock_wait_sec`** (optional, whole seconds, default 600 each) — the
  verification gate runs `test_command` under a repo-wide lock so concurrent sessions don't share the
  test database mid-run. The first kills a run that takes longer; the second is how long to wait for
  another session's run before blocking as UNVERIFIED. Both are trimmed to fit the Stop hook's 1800s
  timeout (see [components.md](components.md)).
- **`split_threshold`** (optional, default `{"files": 10, "lines": 400}`) — when the uncommitted work
  has more files or more changed lines than this, the verification gate tells the user once per base
  commit that a split into smaller PRs would review better. Advice only; it never blocks.
- **`components`** — the toggleable hooks honor these. `session_banner`, `skill_nudge`, `context_warning` and
  `guardrails_gate` default to **on** unless set to `false` (the guardrails gate denies at most three times per
  context, so it can't wedge a session); the gates (`verification_gate`, `pipeline_gate`, `review_gate`, `assess_gate`) default
  **off** when unconfigured. `assess_gate` works through the pipeline gate: with both on, a card that
  passes the DoR lint also needs `stories/<id>.assessment/record.json` with your quoted decision, which
  the `assess` skill writes at hand-over ([guide](guides/assess.md)). It follows the pipeline gate's warn
  and block modes. When on, the pipeline gate runs in **warn** mode, and the verification gate
  **blocks** on a `test_command` failure (opt down with `.claude/.verification-warn`). `review_gate`
  (also part of the verification-gate Stop hook, opt-in) additionally requires a **verified blind-review
  artifact** for the current diff — produced by the `blind-review` skill, checked by
  `tools/review_verify.sh`; same `.claude/.verification-warn` downgrade. `commit_gate` follows
  `verification_gate` unless set explicitly. It gates `git commit`, `git push` and `gh pr create` on a
  green `test_command` run for the tree being shipped, and runs the suite itself when there isn't one.
  It uses the same `.claude/.verification-warn` downgrade. (The `harness_bootstrap` hook
  has no toggle — it only acts when there's no config yet; see [components.md](components.md).)
- **`guardrails_gate.prod_commands`** / **`guardrails_gate.prod_defaults`** (optional) — a Bash
  command that reaches a remote environment waits for the guardrails skill, like a first edit (see
  [components.md](components.md)). The default list covers kamal, fly, heroku, cap, terraform/tofu and
  kubectl subcommands that run code remotely or change state; read-only ones (`kamal app logs`,
  `kubectl get`, `terraform plan`) aren't in it. `prod_commands` adds extended regular expressions,
  matched at the start of each command segment after `sudo`, `VAR=value`, `bundle exec`, `npx` and a
  path such as `bin/`; a space matches any run of spaces. Use it for what only the repo knows, such as
  `ssh prod-db` or `psql .*prod`. `aws`, `gcloud` and `az` aren't in the defaults, because telling
  their reads from their writes would need a list per service. `prod_defaults: false` drops the
  default list.
- **`context_warning.steps`** (optional) — the context sizes, in tokens, at which the context warning
  fires once each. `HARNESS_CONTEXT_STEPS` (a comma list) in the environment overrides it, which suits
  a per-user preference better than a committed file. Unset, it is 100000, 150000, 250000. Each value
  must be a plain positive integer (no leading zeros, at most nine digits); invalid entries are
  dropped, and a non-empty `HARNESS_CONTEXT_STEPS` with none valid still disables this lookup (see
  [components.md](components.md)).
- **`agents_bundle`** (optional) — the default agent bundle `/harness:agents` pulls when given no
  repo. `repo` is an `owner/name` slug or git URL; `glob` lists which files in the bundle are agents.
- **`mcp`** (optional) — MCP servers the installer writes to the project's committed `.mcp.json`, in
  `.mcp.json`'s own `{"name": {"command": …, "args": […]}}` shape. A server you already have at user
  scope is skipped, since a project entry would override it.
- **`mcp_user`** (optional) — one MCP server shared by every project at **user scope**, instead of a
  project entry. `name` is the server name, `bin` the executable, `args` its arguments, and
  `projects_file` the server's project list (relative to `$HOME`). The installer registers the app in
  `projects_file` and, if the server isn't configured yet, prints the `claude mcp add --scope user`
  line with an absolute path; `/harness:doctor` checks both. The `rails` preset uses this for
  rails-mcp-server.
- **`mcp_guides`** (optional) — framework guides the MCP server reads: `resources_dir` (relative to
  `$HOME`), the `download_cmd` that fetches them, and the `libs` to check. The installer nudges you
  to download any missing ones (`--mcp-download` fetches them).

Paths are directory prefixes, repo-relative — not globs. `app` matches `app/models/x.rb`.

## Stack presets

Presets live in [`stacks/`](https://github.com/octanelabsdev/harness/tree/main/stacks) and are the `stack` object above:

| Preset | impl_dirs | operator_test_dir | test_command |
|---|---|---|---|
| `rails` | app, lib, db/migrate | test/system | auto (`bundle exec rspec` or `bin/rails test`) |
| `node` | src, lib, app | e2e | npm test |
| `python` | src, app | tests/e2e | pytest |
| `go` | cmd, internal, pkg | e2e | go test ./... |
| `generic` | src, lib | (none) | (none) |

The installer merges your chosen preset (or custom answers) with your component choices into
`.claude/harness.json`.

## Custom stacks

Pick `custom` in the installer (or `--stack custom`) and answer the prompts, or hand-write the
`stack` object. To make your own reusable preset, drop a JSON file matching the schema's `stack`
object into `stacks/yourstack.json` and pass `--stack stacks/yourstack.json` (or a path anywhere).

Example — a Phoenix/Elixir profile:
```json
{
  "name": "phoenix",
  "impl_dirs": ["lib"],
  "ui_dirs": ["lib/my_app_web/live", "lib/my_app_web/controllers"],
  "test_dir": "test",
  "operator_test_dir": "test/my_app_web/live",
  "test_command": "mix test"
}
```

## Commit it

`.claude/harness.json` is meant to be **committed** so your whole team shares the same stack profile
and component choices. It contains no secrets and no machine paths — only your project's conventions.

## Session-local markers (written as you work)

The gates read and write small marker files under `.claude/`. The SessionStart hook keeps them out
of `git status` by adding them to the clone's local `.git/info/exclude`, so they never block a
clean-tree check. To share one with the team (for example `.pipeline-block`), commit it with
`git add -f`; a committed marker stays tracked.
- `.claude/current-story.yaml` — the DoR-passing story YAML the pipeline gate lints (dor_lint exit 0 = pass; the verdict is computed, not a stamp).
- `.claude/.small-fix` — declares independent small work that bypasses the pipeline gate.
- `.claude/.pipeline-block` — promotes the pipeline gate from warn to **block** for this repo.
- `.claude/.verification-warn` — downgrades the verification gate from **block** to warn-only for this repo.
- `.claude/.review/current.json` — the blind-review findings artifact (written by the `review_record` SubagentStop hook from the reviewer's report, never by hand; verified by `tools/review_verify.sh`; required when `review_gate` is on). `spec.json` beside it is the spec pass, and `rounds.jsonl` logs each review round for the two-round cap.
