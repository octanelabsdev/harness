# harness

**A stack-agnostic engineering harness for Claude Code.** It turns Claude Code into a disciplined
teammate — enforcement hooks, guardrail playbooks, and a product-management delivery pipeline —
and it works for *any* stack because it's driven by a small per-project config. You **bring your
own agents**; the harness supplies the mechanism.

```sh
git clone https://github.com/octanelabsdev/harness ~/harness
~/harness/install.sh /path/to/your/project      # interactive: pick your stack + components
```

That's it. Restart Claude Code in your project and the harness is live.

## You lead, or the agent builds

For each part of the work, you choose who writes the code. When you lead, you write it in your editor and
the agent guides. Your files are locked to the agent until you hand something over:

- **Hand over a job:** start a message with **"you take"** ("you take the tests"), or pick **"You take it"**
  when the agent offers.
- **Take the files back:** send any message.
- **Switch who drives:** start a message with **"you take over"** or **"I'll drive"**.

Full guide: [You lead, agent guides](https://harness.octanelabs.dev/you-lead/).

---

## Why this exists

Left alone, an AI coding agent forgets the rules it was told, claims "done" without running
anything, edits the wrong file, and drifts from your conventions. A **harness** is the scaffolding
that holds it to a standard:

- a **SessionStart banner** that reports *environment-verified* state (not the model's memory),
- a **verification gate** that won't let a turn end claiming success without evidence,
- a **commit gate** that won't let a commit, push or PR through without a green test run on that tree,
- a **pipeline gate** that keeps feature work flowing through a Definition-of-Ready story,
- a **guardrails gate** that holds the first edit until the guardrails checklists are loaded,
- **guardrails** — short checklists the model reads at the exact moment a known mistake is about
  to happen,
- a **PM pipeline** (story-writer → DoR gate → product-manager) so work is ready before it's built,
- skills for the rest of the job: operator tests, a blind review, a post-feature RCA, a reference
  bookshelf, and messages drafted in your voice.

Most harnesses are welded to one framework. This one isn't: every stack-specific detail lives in a
**stack profile** you pick at install time, so the same hooks work for Rails, Node, Python, Go, or
anything you describe.

## The mental model: mechanism vs. payload

| | Where it lives | You get it by |
|---|---|---|
| **Mechanism** — hooks, guardrails, PM pipeline | this repo (a Claude Code **plugin**) | `install.sh` / `/plugin` |
| **Stack profile** — impl dirs, test dir, test command | `.claude/harness.json` in your project | `install.sh` writes it |
| **Agents** — your specialists | your project's `.claude/agents/` (**BYO**) | you drop them in |

The harness ships **zero agents**. Bring your own — or use an example bundle like
[octanelabsdev/rails-agents](https://github.com/octanelabsdev/rails-agents) for Rails.

## What's inside

- **Hooks** (`hooks/`) — `harness_bootstrap` (auto-writes `.claude/harness.json` on first session),
  `session_start_banner`, `skill_nudge`, `context_warning`, `verification_gate`, `commit_gate`,
  `pipeline_gate`, `guardrails_gate`. Portable
  (`${CLAUDE_PLUGIN_ROOT}`), config-driven (the three informational hooks default on, and
  `context_warning` warns once each at 100K, 150K and 250K tokens of context; the enforcing
  gates default off — when on, the pipeline gate warns, the verification gate blocks on a failing
  `test_command`, the commit gate follows it, and `review_gate` (on for new installs) blocks unless a verified
  blind-review artifact exists; the commit gate's secrets check runs even with the other gates off; the guardrails gate is on by default).
- **Commands** (`commands/`) — `/harness:init` ((re)configure a project via the installer),
  `/harness:agents` (bring your stack's agent bundle into `.claude/agents/`), `/harness:status`
  (inventory of what's loaded/configured), `/harness:doctor` (health check — exits non-zero on a gap),
  and `/harness:update` (check for / move to a newer release tag).
- **Skills** (`skills/`) — `guardrails` (10 playbooks: CODE, DEBUG, VERIFY, TRAPS, RUNTIME,
  MECHANISM, PRECEDENT, SCOPE, SECURITY, GUIDE), `story-writer`, `product-manager`, `bookshelf`, `blind-review`,
  `operator-tests`, `rca`, `voice`. Model-invoked, stack-agnostic — skills
  are **listed, not auto-applied** (availability ≠ activation), so the `skill_nudge` hook prompts the
  model to invoke the matching one on its own trigger instead of waiting for a `/command`.
- **Stacks** (`stacks/`) — presets: `rails`, `node`, `python`, `go`, `generic` (+ custom).
- **Installer** (`install.sh`) — interactive or flag-driven; auto-detects your stack.
- **Template** (`templates/global-CLAUDE.md`) — a generic starter ruleset for your config home.

## Installing

Two ways to get the harness. Both give you the same plugin.

### A. From the marketplace (native Claude Code)

Add this repo as a plugin marketplace, then install the plugin:

```sh
/plugin marketplace add octanelabsdev/harness
/plugin install harness@harness
```

Or wire it into a project's `.claude/settings.json` (committed, and **pinned** to a release tag so
the plugin code can't shift under you):

```jsonc
{
  "extraKnownMarketplaces": {
    "harness": { "source": { "source": "github", "repo": "octanelabsdev/harness", "ref": "v0.2.40" } }
  },
  "enabledPlugins": { "harness@harness": true }
}
```

> **Installing the plugin is enough to start.** On the first session in a project with no
> `.claude/harness.json`, the harness **auto-bootstraps** one: it detects your stack (Rails/Node/
> Python/Go/generic) and writes a config with all components on and the gates in **warn** mode, then
> says so in the banner. Run `/harness:init` any time to (re)configure it properly (force a stack,
> pick components, enable it for the team), and `/harness:agents` to pull in your stack's agent bundle.
> Opt out of auto-bootstrap with `HARNESS_NO_AUTOBOOTSTRAP=1`. (You can still hand-write
> `.claude/harness.json` — see [docs/configuration.md](docs/configuration.md).)

### B. With the installer (does everything)

The installer sets up the parts the plugin can't — `.claude/harness.json`, pinned plugin enablement,
MCP wiring, `TOMES_DIR` — interactively:

```sh
git clone https://github.com/octanelabsdev/harness ~/harness
~/harness/install.sh /path/to/your/project        # interactive: stack + components
~/harness/install.sh --stack rails --yes .        # non-interactive
```

Moving a repo off a pre-plugin install? Add `--migrate` (dry-run) / `--migrate --apply` to clean the
old committed hooks/settings/symlinks first. Full detail: [docs/install.md](docs/install.md).

## 60-second tour of a configured project

After `install.sh`, your project has:

```jsonc
// .claude/harness.json   (committed — your team shares it)
{
  "components": { "session_banner": true, "skill_nudge": true, "context_warning": true, "verification_gate": true, "pipeline_gate": true },
  "stack": {
    "name": "rails",
    "impl_dirs": ["app", "lib", "db/migrate"],
    "ui_dirs": ["app/views", "app/controllers"],
    "test_dir": "test", "operator_test_dir": "test/system",
    "test_command": "auto"
  }
}
```
```jsonc
// .claude/settings.json   (committed — safe: references the versioned plugin, not a $HOME script)
{ "extraKnownMarketplaces": { "harness": { "source": { "source": "github", "repo": "octanelabsdev/harness" } } },
  "enabledPlugins": { "harness@harness": true } }
```

Open a session and the banner reports it:

```
HARNESS CHECK (SessionStart hook — environment-verified, not model memory):
  version          : 0.2.40
  global CLAUDE.md : present (72 lines)
  harness          : configured (stack: rails; active: session_banner, skill_nudge, context_warning, verification_gate, pipeline_gate)
  gates            : verification blocks, commit blocks, pipeline warns
  agents (BYO)     : 21 agent(s)
```

## Documentation

📖 **Full manual: [harness.octanelabs.dev](https://harness.octanelabs.dev/)** — the docs below, rendered and searchable.

- **[docs/concepts.md](docs/concepts.md)** — the architecture, the plugin+config split, the security model.
- **[docs/install.md](docs/install.md)** — install in depth: interactive, flags, scopes, CI, updating, uninstalling.
- **[docs/configuration.md](docs/configuration.md)** — `.claude/harness.json`, components, stack profiles (presets + custom).
- **[docs/components.md](docs/components.md)** — every hook and skill, in detail; warn → block.
- **[docs/agents.md](docs/agents.md)** — bring-your-own agents: adding, overriding, authoring, the rails-agents example.
- **[docs/troubleshooting.md](docs/troubleshooting.md)** — FAQ and fixes.

## Maintaining / releasing

Two gates run before tagging a release. `claude plugin validate` passing is **not** sufficient — it
checks the manifest schema, not that shipped content is portable or that the plugin actually loads.

**1. Shipped-path guard.** The harness installs onto other people's machines, so shipped content must
never carry an author-local path (a personal vault, a real `/Users/<name>` home, a `~/Development`
bundle):

```sh
bash tools/check_shipped_paths.sh   # exits non-zero on any author-local path in tracked files
```

It scans every tracked file (a documented `/Users/you`-style placeholder is allowed, as is any line
carrying a `shipped-path-ok` sentinel).

**2. Load smoke test.** Proves the plugin actually loads — the duplicate-hooks bug that shipped in
0.1.0–0.1.2 passed both `validate` and `plugin details`; only a load exercise catches that class:

```sh
bash tools/smoke_load.sh   # static manifest hygiene + a live install into a throwaway config
```

It fails if the manifest re-declares the auto-loaded `hooks/hooks.json` (the duplicate-hooks bug), if
the hooks file is malformed, or if a throwaway install doesn't load the expected skills/hooks cleanly.
`--static-only` skips the live install (for machines without `claude`).

Wire both as a pre-push guard if you want them enforced automatically:

```sh
printf '#!/bin/sh\nbash tools/check_shipped_paths.sh && bash tools/smoke_load.sh --static-only\n' > .git/hooks/pre-push
chmod +x .git/hooks/pre-push
```

**CI runs on every pull request.** GitHub Actions runs `tools/ci.sh` on Linux for each pull request and
each push to `main` (`.github/workflows/ci.yml`). Run the same script before you push:

```sh
bash tools/ci.sh
```

**Docs ship with every change.** A change to harness behavior (`install.sh`, `hooks/`, `lib/`,
`tools/`, `skills/`, `stacks/`, `commands/`) updates the docs that describe it in the same branch.
`tools/check_docs.sh` (run by `tools/ci.sh`) fails a branch that changes behavior but no file under
`docs/` or `README.md`; when there's truly nothing to document, say why in a commit message line
`Docs-Not-Needed: <reason>`.

**Publish the docs after every release.** Merged markdown isn't published until the site is
redeployed. `tools/release.sh` deploys them as part of the release. To redeploy by hand (a docs-only
change between releases), from a worktree of an up-to-date `origin/main`:

```sh
uvx --with-requirements requirements-docs.txt mkdocs gh-deploy --strict -m "Deploy docs {sha}"
```

A release isn't done until [harness.octanelabs.dev](https://harness.octanelabs.dev) matches the tag.

## Requirements

Claude Code, plus `bash`, `git`, `jq`, and `python3`. (`ruby` if you use the story-writer's DoR lint.)

## License

[MIT](LICENSE).
