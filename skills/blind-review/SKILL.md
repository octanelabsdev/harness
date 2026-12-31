---
name: blind-review
description: Produce a blind code review of the current diff; the harness records the reviewer's findings as the artifact the verification gate checks. Load before finishing a code change when the review gate is on (components.review_gate), or whenever you want an independent review of the working-tree diff. Stack-agnostic; the reviewer is BYO (your project's reviewer agent, e.g. Rails -> dhh-code-reviewer).
---

# Blind Review

Produce an independent, **blind** review of the CURRENT diff and record it as a findings artifact that
`verification_gate` verifies against that exact diff. Blindness is the point: the reviewer must not see
the card, the conversation, or the intent that produced the code — only the diff, the project's rules,
and the catalog of ways code fails. That is what stops a reviewer from rationalizing the very mistake
the task framing introduced.

## Why an artifact (and who writes it)
A Stop hook can't spawn a reviewer, so the gate can't *run* the review. It checks a record of one. **The
harness writes that record, not you.** When a reviewer subagent finishes with its findings JSON as its
final message, the `review_record.sh` SubagentStop hook stamps it with the current `diff_sha` and `base`
and writes `.claude/.review/current.json` (or `spec.json` for a report with `criteria`).
`tools/review_verify.sh` then refuses the record if:
- it doesn't match the stamp the hook wrote beside the reviewer's transcript. A file you write, reword,
  or re-stamp fails here.
- its `diff_sha` doesn't match the current tree (measured against `base`, so committing the reviewed
  work keeps it fresh; any further edit makes it stale).
- a finding cites a `file:line` that isn't in the diff.

## Steps
1. **Pin the diff's identity.** From the repo root, run
   `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh --emit-sha` to get the canonical `diff_sha` for the
   current tree and `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh --emit-base` to get the `base`
   commit it is measured against. Save the diff itself to a file outside the repo with
   `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh --emit-diff > <file>`. Never use a plain `git diff`
   for this: in a Rails app it can decrypt `config/credentials*.yml.enc`, and the keys then stay in the
   reviewer's transcript. Tell the reviewer to read the diff from that file and not to decrypt anything.
2. **Delegate to the configured reviewer, BLIND.** Spawn your project's reviewer agent (Rails ->
   `dhh-code-reviewer`; with none in `.claude/agents/`, a general-purpose subagent) in a fresh context and hand it ONLY: the diff, the review rules / failure
   catalog, and the instruction to review blind. Do NOT pass the story, the card, the conversation, the
   plan, or what the change was "supposed" to do. Tell it explicitly: judge whether the change is
   correct on its own terms; every finding must cite `file:line` in the diff and a concrete failure
   scenario; state plainly when there are no critical issues. Tell it to check three things:
   - **Correctness:** does it do what the code says it does, on real inputs?
   - **Security:** the questions in `${CLAUDE_PLUGIN_ROOT}/skills/guardrails/references/SECURITY.md`
     (hand it that file). Anything someone could exploit is `critical`, category `security`.
     When the diff touches sign-in, sessions, or account security, tell it to walk two users through
     one browser: A starts the flow and signs out, B signs in, and B must see nothing of A's.
   - **Needless complexity:** branches, layers, options, or helpers the change doesn't need. Category
     `complexity`, with the simpler version in `suggested_fix`. Severity `improvement` unless it hides a bug.

   Tell it to **end with one JSON object as its final message**, conforming to
   `${CLAUDE_PLUGIN_ROOT}/tools/review-findings.schema.json`:
   - `verdict`: `pass` (no critical findings) or `changes-requested`.
   - `findings[]`: each with `file`, `line` (a line in the diff), `severity` (`critical`|`improvement`),
     `category`, `summary`, `failure_scenario`, `suggested_fix` (one or two lines: the change it would
     make), and `evidence` (for a structural claim, the ground-truth introspection it ran, e.g.
     `bin/rails runner`, never a partial-read guess).

   It leaves out `diff_sha` and `base`; the hook adds them.
3. **Don't write the artifact.** The hook records it when the reviewer finishes. Never create, edit, or
   re-stamp `.claude/.review/*.json` yourself, by any tool or script: the gate refuses it.
4. **Verify locally.** `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh` — exit 0 = pass, 1 =
   changes-requested, 2 = missing or not the reviewer's own report, 3 = stale (you edited after the
   review). Don't paper over the gate with `.claude/.verification-warn` unless a human decides to accept
   the risk.

## After a review asks for changes: the engineer decides
A review loop that fixes everything it's told can run for thousands of lines. So you never fix straight
from a review. When the verdict is `changes-requested`, the gate ends the turn and shows the engineer
each finding, numbered, with its suggested fix. Stop there too: give a short overview of what you would
change and wait. Fix what the engineer picks, then run a fresh review. The rules for what to propose:
- **Propose critical findings for this change.** Security findings are always critical. A `complexity`
  finding whose fix only removes code may be proposed too. Leave other `improvement` findings for later:
  list each one in the PR body under "Found but not fixed" (file, line, summary), and file it in the
  project's tracker if it has one.
- **The next review is a fresh reviewer**, not the last one continued. Give it the current diff, blind
  as before, and the `file:line`s you changed since the last review so it looks there first. Don't pass
  the earlier findings; they're framing.
- **In auto mode the work waits for the engineer.** The commit gate refuses the commit until a review
  passes, so nothing ships while the findings are open.
- **Large diffs make long loops.** If the diff is big enough that one review can't hold it, suggest
  splitting the change before you ask for a review.

## The spec pass (when a story is active)
When `.claude/current-story.yaml` exists, the gate also wants a **second, separate** blind review. It
judges whether the diff does what the card's acceptance criteria say. The code review above stays blind
to the card. The spec pass sees the criteria and nothing else of the story's framing.
1. Spawn a fresh reviewer (a new context, not the one that did the code review). Hand it ONLY:
   - the diff (as in step 1);
   - the card's `acceptance_criteria`, numbered from 0, as given/when/then;
   - read access to the repo, because an earlier commit may already meet a criterion.

   Withhold the goal, the business rules, the conversation and the plan. Ask it to answer each criterion
   `met` or `unmet`, for the repo with the diff applied. A `met` names its evidence: the `file:line` that does
   it, in the diff or in code already committed, or the test that proves it. Tell it to open that code, and to
   check that the diff doesn't break it. An `unmet` says what's missing. A criterion that neither the diff nor
   the repo meets is unmet.
2. Tell it to end with one JSON object as its final message. The hook records it as
   `.claude/.review/spec.json`; you don't write it. The object holds:
   - `criteria[]`: one `{ index, status, evidence }` per criterion;
   - `findings[]`: diff-line findings, as in the code review;
   - `verdict`: `pass` only when every criterion is met and no finding is critical.
3. Verify it: `ruby ${CLAUDE_PLUGIN_ROOT}/tools/spec_verify.rb .claude/current-story.yaml`. Exit 0 means
   pass, 2 means missing, malformed, or a criterion left unanswered, 3 means stale, and 4 means changes
   requested. 1 means the check itself crashed.

The commit gate refuses the commit until this passes. A criterion that belongs to a later chunk of work is
still unmet: ask the engineer about splitting the card, one card per chunk. Never drop a criterion to pass.

Keep the two reports apart. Never fold spec findings into `current.json` or code findings into `spec.json`.
A change can be well built and still miss the card, or meet the card and still be wrong code. Each report
answers one of those questions.

## Blindness — what to withhold vs allow
- **Withhold** (removes the framing that biases the verdict): the story/card, the PRD, the conversation,
  the plan, "what it should do."
- **Allow** (evidence, not framing): the diff, reading the full files, and ground-truth
  (schema/routes/associations via live introspection). Blindness removes bias, not evidence.

## Precision over recall
A review that flags everything trains people to ignore it. Every finding carries a concrete failure
scenario (inputs/state -> wrong outcome) and cites the line. If you can't name how it fails, it isn't a
critical finding. Say clearly when the change is clean — a `pass` with an empty `findings` list is a
valid, useful review.
