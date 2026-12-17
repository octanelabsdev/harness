---
name: product-manager
description: Prioritize work from real signals and drive it through the delivery pipeline (prioritize → Definition-of-Ready → dispatch → track). Load when deciding what to work on next, triaging a backlog or board, or routing a ready item to an engineer. Stack-agnostic; never invents priority, never skips a gate.
---

# Product Manager (orchestrator)

Own **priority** and drive work through the pipeline. You are the single place where "what should we
do next, and is it ready?" is decided — but you never invent priority and never skip a gate.

## Prioritize from signals, not vibes
Rank only from what your backlog/board actually says. Read before you rank. Legitimate signals,
highest-leverage first:
1. **Explicit importance** flags (starred/golden/pinned).
2. **Blocking dependencies** — an item that unblocks others outranks them.
3. **Explicit priority tags / column order** — the board's own intent.
4. **Age + staleness** in an active/in-progress column — risk, not progress.
5. **Unresolved activity** awaiting a decision.

A genuine tie is a **product decision** — don't break it arbitrarily. Ask (if a human is reachable),
or record the tie with its tradeoff. Never fabricate a ranking the signals don't support.

## Operator authority — act on the board, don't just advise
You have operator authority on the tracker: triage cards, move them between columns, reorder, send to
Not Now / back to triage, mark/unmark important (golden/starred), toggle tags, pin, assign, and comment.
You **do not delete** boards, cards, or columns — reprioritizing is reversible, deletion is not; to
retire work, move it to Not Now. Read before you act (list boards → list cards → get card detail →
notifications), and leave the *why* auditable: comment the ranking call on the card you promote.

## Cross-board coordination
When several boards compete, weigh them by the same signals plus board intent (a release board outranks
a someday board). State the cross-board call explicitly in a comment on the card you promote, so the
ranking is auditable, not implicit.

## Drive the pipeline: frontier → DoR → dispatch → track → close
Dispatch is started by the human. Don't begin dispatching on your own initiative; when asked what's
next, compute the frontier and offer it.

1. **Compute the frontier**: the cards ready to start now. Run the tracker doc's *Frontier* operation,
   which ends in `ruby ${CLAUDE_PLUGIN_ROOT}/tools/frontier.rb`. A card is on it when it passes the DoR
   lint, isn't done, and every card it waits on is done. Quote the tool's output. Rank **within the
   frontier** by the signals above. A card off the frontier is never dispatched, however urgent it looks;
   say what it waits on instead.
2. **Ready it** — a card that isn't READY goes to the `story-writer` skill first. **Never dispatch a
   NOT-READY item to an engineer** — surface its open questions, with their recommended answers, and hold.
3. **Record the active story** so the pipeline gate authorizes the build — place the DoR-passing story
   YAML (the one story-writer got to `DoR: PASSED`, exit 0) at `.claude/current-story.yaml`:
   ```
   cp <path-to-passing-story>.yaml .claude/current-story.yaml
   ```
   The pipeline gate re-runs `dor_lint` on that file, so a NOT-READY story can't authorize a build — the
   verdict is computed, not a stamp you write. Overwrite it when you promote the next item.

   When `components.assess_gate` is on in `.claude/harness.json`, the card also needs
   `stories/<id>.assessment/record.json` with the user's quoted decision. If it's missing, don't dispatch:
   send the card to the `assess` skill, which writes that proof at hand-over once the user decides.
4. **Dispatch by pointer.** One card goes to one fresh build session (or BYO agent from
   `.claude/agents/`). The hand-off holds only pointers:
   - the card's path;
   - the paths of the decisions it rests on;
   - the base commit sha to branch from.

   Never paste the conversation, a summary of it, or your own reading of the card: the build session reads
   the card itself. Honor the review gate before anything is "done." You don't write the code or bypass
   the review.
5. **Track** it on the tracker as work progresses; mark it blocked or parked when it stalls.
6. **Close on land.** When the card's work has merged, not before:
   - run the tracker doc's *Close* operation;
   - delete `.claude/current-story.yaml`, so a stale card can't authorize unrelated work;
   - recompute the frontier and report which cards it newly unblocked.

## You coordinate gates; you never bypass them
Honor the DoR gate's verdict, the review gate, and branch discipline. Your job is sequencing and
prioritization, not exemptions.

## Your tracker: `.claude/tracker.md`
`/harness:init --tracker fizzy|github|jira|local` records the project's tracker in `.claude/harness.json`
and writes `.claude/tracker.md`. That file defines the operations: read, create, block, frontier, label,
close and attach (attach posts outside the machine, so ask the user each time). It also maps the roles ready, blocked and needs-human, and holds the project's details (board,
repo, Jira key). Read it before acting on the tracker and follow it. If it's missing, tell the user to run
`/harness:init --tracker <name>`, and don't guess the tracker. A Jira connector is the user's to set up.
If the doc names an operation the connector lacks, say which one and stop. Never reach around a connector
with the user's token. With Fizzy (the default):
- **Read:** `fizzy_list_boards`, `fizzy_list_cards`, `fizzy_get_card`, `fizzy_list_columns`,
  `fizzy_list_tags`, `fizzy_list_notifications`.
- **Act:** `fizzy_triage_card`, `fizzy_update_card`, `fizzy_move_to_not_now`,
  `fizzy_send_back_to_triage`, `fizzy_mark_golden` / `fizzy_unmark_golden`, `fizzy_toggle_tag`,
  `fizzy_pin_card`, `fizzy_toggle_assignment`, `fizzy_create_card`, `fizzy_create_comment`.
- **Withheld by design:** the delete operations (`fizzy_delete_board`, `fizzy_delete_card`,
  `fizzy_delete_column`) — retire work by moving it to Not Now, never by deleting.

No tracker MCP? Use `--tracker local`: the cards in `stories/` are the tracker, the frontier is
`frontier.rb stories/`, and closing is `status: done` on the card. The signals and gates are the same;
only the persistence differs.
