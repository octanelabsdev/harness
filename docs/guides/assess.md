# Assess a card

`assess` breaks one card down technically before anyone plans or builds it. The card comes from
product: `product-manager` picked it and `story-writer` made it ready. `assess` reads the card and the
code, checks its reading of the request with you, and writes a three-sheet page. You read the page and
decide what to build.

Adapted from Mike's `/assess` skill in Veronica, his harness.

## Where it sits

```text
product-manager ranks → story-writer writes the card → assess breaks it down → you decide → product-manager dispatches
```

Your decision sends the work on:

| You decide… | What happens next |
|---|---|
| Build as asked | `product-manager` dispatches the card |
| Build less, or split it | `story-writer` changes the card or writes several cards |
| Build nothing | `product-manager` moves the card to Not Now |
| Wait for answers | The card stays off the frontier, with its question for a named person |

You can also run it by hand at any time:

```text
/assess ABC-1234
```

## What you get

A PDF of three sheets, and the same page as HTML:

1. **What you need to judge:** the request in plain words, five checks, a picture, and your questions.
2. **The support:** what Claude found, the options (always starting with "build nothing"), the risks,
   the blast radius, an estimate and a recommendation.
3. **The blind spots:** what the person who wrote the ticket could not see from the screen.

Every finding is tagged `read` (Claude saw it), `inferred` (Claude concluded it) or `from_owner` (you
said it). Every count names the date of its data.

## How a run goes

`assess` only reads. It writes no code and posts nothing. It stops twice:

1. **After a first look**, it gives you the request in two sentences and up to four questions. It does no
   deep work until you answer, so a misread request costs minutes, not an afternoon.
2. **When the page is ready**, it waits for your decision.

The scripts in `skills/assess/bin/` hold the steps in order and check the page. `assess_step` refuses the
deep work before your answers are recorded. `assess_page` refuses a data file with a section missing,
and fails unless the PDF has exactly three sheets.

## What it needs

- Ruby 3.1 or newer.
- Google Chrome, to print the PDF. Set `ASSESS_CHROME` if Chrome is not in the usual place on a Mac. Assess checks the PDF that Chrome writes, not Chrome's exit code: Chrome 159 can exit with an error after it has written the whole file.

## Where the record is kept

Each finished assessment is a folder of its own, in the home folder:

```text
<home>/<KEY>/                         the working copies: assessment.json and the PDF
<home>/<KEY>/records/<time>/record.json   one folder each time you record it
```

Assessing a card again adds a folder and keeps the old ones, so you can read how the estimate moved.
`bin/assess_page` prints the page again from any record's data. Several sessions can record at once:
no two recordings write the same file.

Each project has its own home folder, so one project's settings never steer an assessment of another.
`bin/assess_step --home`, run from the project, prints it. The home is, in order:

1. the folder `ASSESS_HOME` names. To keep your own assessments in a notes folder, set it in the
   project's `.claude/settings.local.json`, which git ignores:
   `{ "env": { "ASSESS_HOME": "~/path/to/your/notes/<project>/assessments" } }`;
2. `assess.home` in the project's `.claude/harness.json`, for a home the whole team shares. A relative
   path is read from the repo's root;
3. `~/assessments/<project>/`, where `<project>` is the name of the repo's folder. A worktree uses the
   main checkout's name.

**Upgrading from an older release:** older releases kept one `~/assessments/settings.yml` for every
project. It is no longer read. Move it, and `core-areas.md`, into `~/assessments/<project>/` for the
project they describe. `--home` names the old file and its project until you do.

Ticket keys name folders and files, so a key holds only letters, digits, dots, dashes and underscores.
Write a Fizzy number as `FIZZY-1805`, not "Fizzy #1805".

## The proof next to the card

When you hand over with `card="stories/<id>.yaml"`, `assess` copies the record and the PDF next to the
card:

```text
stories/<id>.assessment/record.json      the record, with your decision quoted
stories/<id>.assessment/assessment.pdf   the three sheets
```

Commit that folder with the card, so the team and reviewers see what was decided. Hand-over refuses a
record with no decision, so a proof always carries one. Assessing the card again replaces the proof; the
home folder keeps every earlier record.

If your project keeps its cards outside the repo, in a notes vault for example, give `card=` that path
(`~/...` works). The proof goes next to the card there. `assess_gate` looks only in the repo's
`stories/` folder today, so leave it off for such a project.

## Today, and what changes

`assess` reads the card through the **Read** operation in your project's `.claude/tracker.md`, so it
works with Fizzy, GitHub, Jira or the local `stories/` files. It never calls a tracker's API with your
token: if the doc or the connector lacks an operation, it names it and stops. A `.claude/tracker.md`
from an earlier release has no Read line; copy the Read and Attach lines from `trackers/<name>.md` in the
plugin.

Its own settings (the apps, their docs, the core areas file and the story point field) are in
`settings.yml` in the home folder; copy it from `skills/assess/settings.example.yml`.

The next releases:

- a per-project switch, `components.assess_gate`, will make the pipeline gate and `product-manager`
  refuse to dispatch a card until its proof is in `stories/<id>.assessment/`;
- after you decide, it can share the page as a private claude.ai page or attach the PDF to the card,
  asking you each time.
