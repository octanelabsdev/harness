<!-- harness tracker: jira -->
# Tracker: Jira

story-writer, product-manager and assess read this file for how to run the pipeline on this project's tracker.
Edit it to fit the project; `/harness:init` won't overwrite it.

- **Project key:** _set it, e.g. ABC_
- **Issue type for a card:** _e.g. Story_
- **Status that means ready:** _e.g. Ready for Dev_
- **Transition that closes a card:** _e.g. Done_
- **Link type for edges:** _Blocks_ (Jira's default; outward "blocks", inward "is blocked by"). Check
  your site's link types and change it here if yours is renamed.

Jira is reached through whatever Jira connector the user has set up; the harness doesn't install one.
The first time you use it in a session, match each operation below to that connector's tools and say
which ones exist. If one is missing, stop and tell the user which operation it is. Never fall back to
calling Jira's API with the user's token.

The card's YAML stays in `stories/` as the source of truth. The issue mirrors it for the team. Statuses
move only through workflow transitions, so you never set a status directly.

## Roles
- **ready:** the issue is in the ready status above. Move it there only after `dor_lint` exits 0.
- **blocked:** an issue link of the edge type: the blocker "blocks" the waiting issue.
- **needs-human:** label `needs-human`. The card's open questions go in a comment.

## Operations
- **Read:** get the issue with its description, comments, attachments and issue links.
- **Create:** create an issue in the project, of the card issue type, with the card's `.md` as its
  description.
- **Block:** create an issue link of the edge type from the blocking issue to the waiting one.
- **Frontier:**
  1. Search with JQL `project = <KEY> AND statusCategory != Done`, plus the issues those link to.
  2. Build `[{ id, title, status, ready, blocked_by }]`:
     - `status` is `done` when the status category is Done;
     - `ready` means the issue is in the ready status;
     - `blocked_by` holds the keys of the issues linked to it as "is blocked by".
  3. Pipe the list to `ruby ${CLAUDE_PLUGIN_ROOT}/tools/frontier.rb --json -`.
- **Label:** add or remove a label on the issue.
- **Close:** run the closing transition once the card's work has merged.
- **Attach:** add the file to the issue as an attachment. If the connector has no tool for that, say so
  and stop. Attach posts outside this machine: ask the owner each time, and name the card.
