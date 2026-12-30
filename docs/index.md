# harness

**A stack-agnostic engineering harness for Claude Code.** It turns Claude Code into a disciplined
teammate — enforcement hooks, guardrail playbooks, and a product-management delivery pipeline — and it
works for *any* stack because it's driven by a small per-project config. You **bring your own agents**;
the harness supplies the mechanism.

## You lead, or the agent builds

For each part of the work, you choose who writes the code. When you lead, you write it in your editor and the
agent guides. **Your files are locked to the agent until you hand something over:**

> **You:** you take the tests for the password limit
>
> **Agent:** *writes them and runs them* Added 3 tests. One fails: your limit resets on every request. The
> files are yours again. **Next:** look at line 14.

- **Hand over a job:** start a message with **"you take"**, or pick **"You take it"** when the agent offers.
- **Take the files back:** send any message.
- **Switch who drives:** start a message with **"you take over"** or **"I'll drive"**.

[How the handover works →](you-lead.md){ .md-button .md-button--primary }

## Install

```sh
git clone https://github.com/octanelabsdev/harness ~/harness
~/harness/install.sh /path/to/your/project      # interactive: pick your stack + components
```

That's it. Restart Claude Code in your project and the harness is live. Full detail in
[Install](install.md).

## Why this exists

Left alone, an AI coding agent forgets the rules it was told, claims "done" without running anything,
edits the wrong file, and drifts from your conventions. A **harness** is the scaffolding that holds it to
a standard:

- a **SessionStart banner** that reports *environment-verified* state (not the model's memory),
- a **verification gate** that won't let a turn end claiming success without evidence,
- a **commit gate** that won't let a commit, push or PR through without a green test run on that tree,
- a **pipeline gate** that keeps feature work flowing through a Definition-of-Ready story,
- a **guardrails gate** that holds the first edit until the guardrails checklists are loaded and you have
  answered the plan, and keeps the agent out of your files while you lead,
- **guardrails** — short checklists the model reads at the exact moment a known mistake is about to happen,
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
[octanelabsdev/rails-agents](https://github.com/octanelabsdev/rails-agents) for Rails. See
[Bring-your-own agents](agents.md).

## Where to go next

<div class="grid cards" markdown>

-   **Install**

    Interactive or flag-driven; scopes, updating, uninstalling.

    [Read →](install.md)

-   **Concepts & architecture**

    The plugin + config split and the security model.

    [Read →](concepts.md)

-   **Components**

    The hooks and skills in detail; warn → block.

    [Read →](components.md)

-   **Configuration**

    `.claude/harness.json`, components, stack profiles.

    [Read →](configuration.md)

-   **Bring-your-own agents**

    Adding, overriding, authoring; the rails-agents example.

    [Read →](agents.md)

-   **Troubleshooting & FAQ**

    Common fixes and answers.

    [Read →](troubleshooting.md)

</div>

## Requirements

Claude Code, plus `bash`, `git`, `jq`, and `python3`. (`ruby` if you use the story-writer's DoR lint.)
Licensed MIT.
