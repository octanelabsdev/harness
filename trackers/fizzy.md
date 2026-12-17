<!-- harness tracker: fizzy -->
# Tracker: Fizzy

story-writer, product-manager and assess read this file for how to run the pipeline on this project's tracker.
Edit it to fit the project; `/harness:init` won't overwrite it.

- **Board:** _set the board name for this project_

The card's YAML stays in `stories/` as the source of truth. The Fizzy card mirrors it for the team.
Fizzy has no links between cards, so an edge is written as a line in the card description and mirrored
by a tag.

## Roles (tags)
- **ready:** tag `ready`. Set it only after `dor_lint` exits 0.
- **blocked:** tag `blocked`, plus a description line `Blocked by: #<number>, #<number>`.
- **needs-human:** tag `needs-human`. The card's open questions go in a comment.

## Operations
- **Read:** `fizzy_get_card` for the title, description, tags and steps, and `fizzy_list_comments` for
  the comments. Files are attachments in the description and the comments.
- **Create:** `fizzy_create_card` on the board, with the card's `.md` as the description.
- **Block:** `fizzy_update_card` to add the `Blocked by:` line, then `fizzy_toggle_tag` to add `blocked`.
- **Frontier:** read with `fizzy_list_cards` (and `fizzy_get_card` for descriptions). Build a JSON list
  `[{ id, title, status, ready, blocked_by }]`:
  - `status` is `done` for a closed card;
  - `ready` means the card has the `ready` tag;
  - `blocked_by` holds the numbers from its `Blocked by:` line.

  Pipe the list to `ruby ${CLAUDE_PLUGIN_ROOT}/tools/frontier.rb --json -`.
- **Label:** `fizzy_toggle_tag`.
- **Close:** `fizzy_close_card` once the card's work has merged. Then remove `blocked` from cards whose
  blockers are all closed.
- **Attach:** `fizzy_upload_attachment` with the file's absolute path returns a snippet. Post it in a
  comment with `fizzy_create_comment`. Attach posts outside this machine: ask the owner each time, and
  name the card.
- **Never:** the delete operations. Retire work with `fizzy_move_to_not_now`.
