<!-- harness tracker: local -->
# Tracker: local story files

story-writer, product-manager and assess read this file for how to run the pipeline on this project's tracker.
Edit it to fit the project; `/harness:init` won't overwrite it.

Cards are the story-writer YAML files in `stories/` (one card per `<id>.yaml`, with its `<id>.md`). The
files are the tracker; there is no board to sync.

## Roles
- **ready:** computed. A card is READY when `dor_lint` exits 0. There is no label to set.
- **blocked:** computed from the card's `dependencies` edges.
- **needs-human:** the card has `open_questions`.

## Operations
- **Read:** `stories/<id>.yaml` and `stories/<id>.md`.
- **Create:** story-writer writes `stories/<id>.yaml` and `stories/<id>.md`.
- **Block:** add an edge to the waiting card: `dependencies: [{ id: <blocking id>, type: blocks }]`.
- **Frontier** (cards ready to start): `ruby ${CLAUDE_PLUGIN_ROOT}/tools/frontier.rb stories/`
- **Label:** none. READY, blocked and needs-human are computed, not set.
- **Close:** add `status: done` to the card's YAML once its work has merged.
- **Attach:** copy the file into `stories/<id>.assessment/`. Nothing leaves this machine.
