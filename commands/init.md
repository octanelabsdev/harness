---
description: Set up or reconfigure the harness for this project — detects the stack, writes .claude/harness.json, and (unless --local/--no-plugin) enables the plugin for the team.
---

Set up the harness in the current project by running the bundled installer non-interactively.

Run this, passing through any arguments the user supplied (`$ARGUMENTS`):

```
bash "${CLAUDE_PLUGIN_ROOT}/install.sh" --yes $ARGUMENTS .
```

With no arguments the installer auto-detects the stack (Rails/Node/Python/Go/generic), activates all
components with the gates in **warn mode**, and enables the plugin in the project's committed
`.claude/settings.json`. Common overrides the user may pass through `$ARGUMENTS`:

- `--stack <name>` — force a stack instead of auto-detect
- `--components a,b` — only these components (`session_banner,skill_nudge,context_warning,verification_gate,pipeline_gate,review_gate`; `assess_gate` is opt-in)
- `--tracker fizzy|github|jira|local` — where story cards live (default fizzy, or the one already recorded); writes `.claude/tracker.md` if missing
- `--local` — enablement in `.claude/settings.local.json` (just this developer) instead of committed
- `--no-plugin` — only write `.claude/harness.json`, don't touch settings

Then offer the status line. Run `bash "${CLAUDE_PLUGIN_ROOT}/tools/statusline_setup.sh" --check`. If it
exits 0 (no status line is set anywhere), ask the user whether to add the harness status line: one line
under the prompt with the harness version, whether each gate blocks or only warns, and the blind-review
state of the current change. It goes in `.claude/settings.local.json`, personal to them and not
committed. On yes, run it again with `--apply`. If `--check` exits 1, the user already has a status
line: don't offer, and don't replace it.

After it runs, tell the user which stack and tracker were recorded and what was written, and remind them
they can pull in their stack's agents with `/harness:agents`. If `.claude/tracker.md` was just written, point
them to the project details it asks for (board, repo or Jira project key).
