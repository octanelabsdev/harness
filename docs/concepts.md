# Concepts & architecture

The harness is four layers of scaffolding plus a delivery pipeline. Each works on its own and gets
stronger in combination.

## The layers

1. **The stack profile** (`.claude/harness.json`) — a tiny per-project config that names your
   implementation directories, test directory, operator/e2e test directory, and test command, and
   toggles which components are active. Everything stack-specific lives here, which is what lets one
   set of hooks serve any framework.

2. **Hooks** (a Claude Code plugin) — shell the *environment* runs, not the model, so they report
   reality:
   - **SessionStart banner** — prints environment-verified state (config home's global ruleset,
     harness config + stack, and your BYO agent count).
   - **Stop verification gate** — when a turn ends with implementation code changed, warns if a
     UI/impl change lacks an operator-journey test or if no review was recorded.
   - **Pipeline gate** — before an edit to the implementation surface, and at the end of a turn that changed it, requires a
     Definition-of-Ready story (or an explicit small-fix escape hatch).
   - **Commit gate** — a commit, push or PR that touches the implementation surface needs a green
     `test_command` run on the exact tree being shipped.
   - **Guardrails gate** — the first edit in a session or subagent waits until the guardrails skill
     is loaded; a red test run waits until DEBUG is read.
   - **Skill nudge, context warning, auto-bootstrap** — tell the model which skill fits which moment,
     warn as the context grows, and write a config on the first session in an unconfigured repo.

3. **Guardrails** (a skill) — ten short, event-triggered playbooks the model reads the moment a
   known failure pattern is about to happen: `CODE` (before the first edit — trace a user-visible change from its entrypoint, not from where a ticket says it lives), `DEBUG` (a failed
   command), `VERIFY` (before claiming done), `TRAPS` (language footguns), `RUNTIME` (asserting a
   path is live/costly), `MECHANISM` (concluding code is wrong or planning on external behavior),
   `PRECEDENT` (following or extending existing code — classify its history, check it against current practice), `SCOPE`
   (planning or adding beyond the ask — build the smallest change, propose the extras), `SECURITY`
   (input, authorization, queries, secrets, sign-in and sessions — the questions an attacker asks first), `GUIDE` (the engineer writes the code and
   the agent guides — see [You lead, agent guides](you-lead.md)).

4. **The PM pipeline** (two skills + a lint) — `story-writer` turns a requirement into a
   Definition-of-Ready card (never inventing boundaries; running a deterministic DoR lint), and
   `product-manager` prioritizes from real signals and stamps the token that authorizes the build.

Alongside them, more skills cover the rest of the job: `operator-tests`, `blind-review`, `rca`,
`bookshelf` and `voice` (see [Components](components.md#skills)).

Riding on top: **your agents** (BYO), which the harness is deliberately agnostic about.

## Plugin + config: why the split

Claude Code plugins install wholesale and are portable (they reference `${CLAUDE_PLUGIN_ROOT}`, not
absolute paths). That's perfect for the *mechanism*. But a plugin can't know your stack, can't ask
you which components you want, and can't ship a global ruleset. So:

- **The plugin** carries the hooks and skills — the same for everyone.
- **`.claude/harness.json`** carries the per-project choices — the hooks read it at runtime, so the
  plugin behaves differently per project without any per-project code.
- **The installer** does the interactive selection, writes the config, enables the plugin, and
  (optionally) drops a generic global ruleset.

A git repo with no `harness.json` gets a minimal profile held in memory, from the detected stack's
preset. The commit gate enforces, the verification gate only warns, and everything else stays off.
Nothing is written to the repo. Outside a git repo, the hooks are inert.

## Config-driven, not framework-coded

The gates never hardcode `app/` or `test/system/`. They read `impl_dirs`, `ui_dirs`,
`operator_test_dir`, and `test_command` from the stack profile. The **same** `pipeline_gate.sh`
gates `app/` on Rails and `src/` on Node; the **same** `verification_gate.sh` tells a Rails dev to
add a `test/system/` test and run `bin/rails test`, and a Node dev to add an `e2e/` test and run
`npm test`. New stack? Add a preset or answer the installer's custom prompts.

## The security model (why enablement is committed but safe)

The old anti-pattern was committing a `settings.json` whose hooks ran
`bash "$HOME/…/some-script.sh"` — every teammate who checked out the repo auto-ran unversioned,
out-of-repo code. The plugin model fixes this:

- What you commit is `extraKnownMarketplaces` + `enabledPlugins` — a reference to a **versioned,
  marketplace-distributed plugin** (installed to the plugin cache, reviewable), not a path to a
  script on someone's disk.
- Hooks inside the plugin reference `${CLAUDE_PLUGIN_ROOT}` — resolved by Claude Code, never a
  personal `$HOME` path.
- So committing the harness to a shared repo is safe and team-wide. Prefer `--local` (writes
  `settings.local.json`) if you want the harness only on your machine.

## Config homes (personal vs. work)

Everything respects `CLAUDE_CONFIG_DIR`. The banner reports the *active* config home's global
ruleset; the plugin cache lives under the active home; project config (`harness.json`,
`settings.json`) is the same regardless of which home opened the repo. Personal (`~/.claude`) and
work (`~/.claude-work`, selected via `CLAUDE_CONFIG_DIR`) never cross-read.

## Warn first, block when proven

Deterministic checks block; judgment advises. The verification gate **runs your `test_command` and
blocks on a red result** — a failing test is a fact — while its operator-test reminder only advises.
The pipeline gate ships in **warn** mode (it advises without ever auto-approving the edit); promote it
with `touch .claude/.pipeline-block` where drift proves costly, and downgrade the verification gate to
warn-only with `.claude/.verification-warn` while rolling out. The real lever isn't the gate — it's
making the right path (the PM pipeline) the path of least resistance, so the gate rarely fires.

The **review gate** (`components.review_gate`, on for new installs) is the judgment layer done honestly: a Stop hook
can't run a reviewer, so instead of trusting "I reviewed it," it requires a **blind-review artifact** for
the exact current diff. A SubagentStop hook records it from the reviewer's own final message, and
`tools/review_verify.sh` checks it against the recorder's stamp and the diff. A finding must cite a
real changed line, and an artifact the implementer wrote or edited fails. Enforce what a
machine can check (a red test, a stale/absent artifact); let the reviewer's *judgment* be loud and
human-visible rather than a self-written green stamp.
