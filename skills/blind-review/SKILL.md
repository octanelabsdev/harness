---
name: blind-review
description: Produce a blind code review of the current diff and write the findings artifact the verification gate checks. Load before finishing a code change when the review gate is on (components.review_gate), or whenever you want an independent review of the working-tree diff. Stack-agnostic; the reviewer is BYO (your project's reviewer agent, e.g. Rails -> dhh-code-reviewer).
---

# Blind Review

Produce an independent, **blind** review of the CURRENT diff and record it as a findings artifact that
`verification_gate` verifies against that exact diff. Blindness is the point: the reviewer must not see
the card, the conversation, or the intent that produced the code — only the diff, the project's rules,
and the catalog of ways code fails. That is what stops a reviewer from rationalizing the very mistake
the task framing introduced.

## Why an artifact (and why you can't fake it)
A Stop hook can't spawn a reviewer, so the gate can't *run* the review — it verifies what you wrote.
`tools/review_verify.sh` refuses an artifact whose `diff_sha` doesn't match the current tree (measured
against the recorded `base` commit, so committing the reviewed work doesn't invalidate it), or whose
findings cite `file:line`s that aren't in the diff. So you cannot satisfy the gate by hand-writing a
green result: the review has to engage with the real changed lines, on the real current diff.

## Steps
1. **Pin the diff's identity.** From the repo root, run
   `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh --emit-sha` to get the canonical `diff_sha` for the
   current tree and `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh --emit-base` to get the `base`
   commit it is measured against, and capture the diff itself (`git diff HEAD` plus untracked files,
   excluding `.claude/`).
2. **Delegate to the configured reviewer, BLIND.** Spawn your project's reviewer agent (Rails ->
   `dhh-code-reviewer`) in a fresh context and hand it ONLY: the diff, the review rules / failure
   catalog, and the instruction to review blind. Do NOT pass the story, the card, the conversation, the
   plan, or what the change was "supposed" to do. Tell it explicitly: judge whether the change is
   correct on its own terms; every finding must cite `file:line` in the diff and a concrete failure
   scenario; state plainly when there are no critical issues.
3. **Write the artifact** to `.claude/.review/current.json`, conforming to
   `${CLAUDE_PLUGIN_ROOT}/tools/review-findings.schema.json`:
   - `diff_sha` and `base`: the values from step 1 (re-run both if you edited anything after
     reviewing). With `base` recorded, committing the reviewed changes keeps the artifact fresh; any
     further edit, committed or not, makes it stale.
   - `verdict`: `pass` (no critical findings) or `changes-requested`.
   - `findings[]`: each with `file`, `line` (a line in the diff), `severity` (`critical`|`improvement`),
     `category`, `summary`, `failure_scenario`, and `evidence` — for a structural claim, the ground-truth
     introspection you ran (e.g. `bin/rails runner`), never a partial-read guess.
4. **Verify locally.** `bash ${CLAUDE_PLUGIN_ROOT}/tools/review_verify.sh` — exit 0 = pass, 1 =
   changes-requested, 2 = stale/invalid. Exit 2 means your artifact doesn't match the current diff
   (you edited after reviewing) — re-review. Exit 1 means address the critical findings and re-review;
   don't paper over the gate with `.claude/.verification-warn` unless a human decides to accept the risk.

## The spec pass (when a story is active)
When `.claude/current-story.yaml` exists, the gate also wants a **second, separate** blind review. It
judges whether the diff does what the card's acceptance criteria say. The code review above stays blind
to the card. The spec pass sees the criteria and nothing else of the story's framing.
1. Spawn a fresh reviewer (a new context, not the one that did the code review). Hand it ONLY:
   - the diff (as in step 1);
   - the card's `acceptance_criteria`, numbered from 0, as given/when/then.

   Withhold the goal, the business rules, the conversation and the plan. Ask it to answer each criterion
   `met` or `unmet`. A `met` names its evidence: the `file:line` in the diff that does it, or the test that
   proves it. An `unmet` says what's missing; a criterion nothing in the diff addresses is unmet.
2. Write `.claude/.review/spec.json`, with the same `diff_sha` and `base` as the code review. It holds:
   - `criteria[]`: one `{ index, status, evidence }` per criterion;
   - `findings[]`: diff-line findings, as in the code review;
   - `verdict`: `pass` only when every criterion is met and no finding is critical.
3. Verify it: `ruby ${CLAUDE_PLUGIN_ROOT}/tools/spec_verify.rb .claude/current-story.yaml`. Exit 0 means
   pass, 1 means changes requested, and 2 means stale, malformed, or a criterion left unanswered.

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
