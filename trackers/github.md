<!-- harness tracker: github -->
# Tracker: GitHub Issues

story-writer, product-manager and assess read this file for how to run the pipeline on this project's tracker.
Edit it to fit the project; `/harness:init` won't overwrite it.

- **Repository:** _set owner/repo for this project_

The card's YAML stays in `stories/` as the source of truth. The issue mirrors it for the team. Edges use
GitHub's own issue dependencies ("blocked by").

## Roles (labels)
- **ready:** label `ready`. Set it only after `dor_lint` exits 0.
- **blocked:** GitHub's "blocked by" dependency. No label is needed.
- **needs-human:** label `needs-human`. The card's open questions go in a comment.

## Operations
- **Read:** `gh issue view <number> --repo <owner/repo> --json number,title,body,labels,comments,blockedBy,url`.
  Files are links in the body and the comments.
- **Create:** `gh issue create --repo <owner/repo> --title "<title>" --body-file stories/<id>.md`
- **Block:** the dependency takes the blocking issue's numeric **id**, not its `#number`.
  ```
  id=$(gh api repos/<owner/repo>/issues/<blocking number> -q .id)
  gh api -X POST repos/<owner/repo>/issues/<waiting number>/dependencies/blocked_by -F issue_id="$id"
  ```
- **Frontier:**
  1. Run `gh issue list --repo <owner/repo> --state all --json number,title,state,labels`.
  2. For each open issue, read `gh api repos/<owner/repo>/issues/<number>/dependencies/blocked_by -q '.[].number'`.
  3. Build `[{ id, title, status, ready, blocked_by }]`:
     - `status` is `done` when `state` is closed;
     - `ready` means the issue has the `ready` label;
     - `blocked_by` holds the numbers from step 2.
  4. Pipe the list to `ruby ${CLAUDE_PLUGIN_ROOT}/tools/frontier.rb --json -`.
- **Label:** `gh issue edit <number> --repo <owner/repo> --add-label <label>` (or `--remove-label`).
- **Close:** `gh issue close <number> --repo <owner/repo>` once its work has merged. A PR body with
  `Closes #<number>` closes it on merge.
- **Attach:** `gh issue comment --attach` takes images and video only, so a PDF cannot go on the issue.
  Post a comment that links the shared page: `gh issue comment <number> --repo <owner/repo> --body "..."`.
  Attach posts outside this machine: ask the owner each time, and name the card.
