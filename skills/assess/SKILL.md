---
description: Assess one ticket before any plan. Read the ticket and the code, check the request with the owner, then write a three-sheet page with the options, the risks, an estimate and the blind spots in the ticket. This step only reads. It posts nothing.
user_invocable: true
argument: ticket (required) - a ticket key such as ABC-1234.
---

# /assess

Adapted from Mike's `/assess` skill in Veronica, his harness.

One ticket goes in. One PDF of three sheets comes out. The owner reads sheet 1 and decides what to build.

**The owner** is the person who runs this skill. The owner answers the questions and makes the decision. On the page, "you" means the owner.

## Where things are

- **The skill folder** is the folder this file is in. It holds the scripts (`bin/`), the page template (`template/`) and a made-up example of the data file (`example/assessment.json`). Write nothing there.
- **The home folder** belongs to the owner, one for each project. Run `<skill>/bin/assess_step --home` from the project to print it. It is, in order: the folder that the variable `ASSESS_HOME` names; `assess.home` in the project's `.claude/harness.json`; or `~/assessments/<project>/`, where `<project>` is the name of the repo's folder. It holds:
  - `settings.yml`: the apps, the docs folder of each app, the core areas file and the story point field.
  - one folder for each ticket, `<home>/<KEY>/`. Below, `<dir>` is that folder.
  - the record of each finished assessment, `<home>/<KEY>/records/<time>/record.json`. Recording a ticket again adds a folder and keeps the old ones.

Read `<home>/settings.yml` before step 1. If it does not exist, stop. Tell the owner to copy `settings.example.yml` from the skill folder to `<home>/settings.yml` and fill it in. If `--home` prints a note about `~/assessments/settings.yml`, that file is from an older release and belongs to the project it names: show the note to the owner. Never read it for another project.

**The tracker** is the project's `.claude/tracker.md`. It says how to read a card on this project's tracker. If the file is missing, stop and tell the owner to run `/harness:init --tracker <name>`. If it has no **Read** line, it comes from an earlier release: tell the owner to copy the Read and Attach lines from `trackers/<name>.md` in the harness plugin, and stop.

## The rules

1. **Read only.** Write no code. Change no data. Write no file into a code repository, except the proof that step 6 writes next to the card.
2. **Post nothing.** No ticket comment, no pull request comment, no message. The owner talks to the PM.
3. **Ask the owner only what you cannot find yourself.** Search the code, the tickets and the data first.
4. **Every count names the date of the data.** The script refuses a count with no date.
5. **Every finding has a tag.** `read` means you saw it. `inferred` means you concluded it. `from_owner` means the owner said it in chat.
6. **Give no options and no estimate while you lack a fact that changes the answer.** End the step with one question for one named person.
7. **Estimates assume AI-assisted work.** The number is the time people need for decisions, approvals and checking the screen.
8. **Write only the data file. The template makes the page.** The page comes from `assessment.json` and the fixed template.
9. **Reach the tracker only as `.claude/tracker.md` says.** If an operation is missing there or in the connector, name it and stop. Never call the tracker's API with the owner's token.

## The scripts

`<skill>` is the skill folder.

```bash
<skill>/bin/assess_step --dir <dir>                  # where you are
<skill>/bin/assess_step --dir <dir> --next           # the next step and the fields it needs
<skill>/bin/assess_step --dir <dir> <step> field="text" field="text"
<skill>/bin/assess_page <dir>/assessment.json        # the PDF. It fails unless the PDF has three sheets.
<skill>/bin/assess_record <dir>/assessment.json --decision "<the owner's words>"
```

Mark each step when you finish it. The script refuses a step while an earlier step is open. The marks are your own report, so a person can read them later and judge them. Write evidence that you can only write after you did the step.

---

## Step 1. First look

Read. Do no deep work yet.

1. Read the ticket, its comments and its list of attachments, with the **Read** operation in `.claude/tracker.md`.
2. Read every linked ticket. Search the tracker for other tickets on the same subject, and read them.
3. Search for pull requests that name those tickets, in each app. Write "none" if none exist.
4. Download the attachments into a new, empty folder: `<dir>/attachments/`. Look at each one.
5. Open the architecture docs of each app that the ticket can touch.

`ticket` is the key alone, the same as `ticket.key` in `assessment.json`: no title. A key holds only letters, digits, dots, dashes and underscores. Write a number from a tracker such as Fizzy as `PREFIX-<number>`: "Fizzy #1805" is `FIZZY-1805`.

```bash
<skill>/bin/assess_step --dir <dir> first_look ticket="ABC-1234" linked_tickets="..." \
  pull_requests="..." attachments="..." architecture_docs="..."
```

## Step 2. Check with the owner. STOP HERE.

Show the owner these two things in chat, and nothing else:

1. **The request in two sentences**, in plain words. Start with the kind of request: it adds, changes, removes or fixes something. For a removal, say how old the thing is and who still uses it.
2. **Zero to four questions.** Ask only what you could not find. Write each question in three parts, so that the owner can answer with one word:
   - **The situation**, in one or two plain sentences. Say what each thing is. Never name a ticket by its number alone, and never use a label you made up.
   - **The choice**, as a yes or no, with an example when the question is about a rule.
   - **What you recommend**, and what you do when the answer is yes.

   Before the questions, say in two or three sentences what the feature is and what goes wrong today. The owner knows the business. The owner may not know the feature's name.

**Then stop. Wait for the answers.** Do not read code in depth. Do not query data. Do not start the page. Deep work on a request you misread wastes time. The script makes you stop here.

When the owner answers:

- If the owner confirms and answers, mark the step and go to step 3. The answers go on the page as `from_owner` findings.
- If you lack a fact that changes the answer and the owner does not have it, the step ends here. Write one question for one named person. Give it to the owner. Write no page.

```bash
<skill>/bin/assess_step --dir <dir> check_with_owner sentences="..." questions="..." answers="<the owner's reply, quoted>"
```

Write the questions one on each line, or `none`. The script refuses more than four, and it refuses the step with no quoted answer.

## Step 3. Deep work

Read only.

- **Read the code** in every app the request touches. For each "nothing else uses it", run the search and keep the command.
- **Read the data.** `settings.yml` says where counts come from. For each count, keep the query. Find the date of the newest record, and name that date with the count.
- **Read errors and logs from production**, where they help.
- **The core areas file.** `settings.yml` names it. A change that touches a listed area gets the "Core logic" flag. So does anything that fits the `always_core` rule in `settings.yml`, in any file. Measure the other files that the change touches too: their size and their callers.
- **Find comparison tickets** for the estimate. Take two or three finished tickets and their story points from the field that `settings.yml` names. If it names none, ask the owner which finished tickets to compare with.

```bash
<skill>/bin/assess_step --dir <dir> deep_work counts="<each query and its data date, or none>" \
  searches="<each search for 'nothing else uses it', or none>"
```

## Step 4. Write the page

Write `<dir>/assessment.json`. Then run:

```bash
<skill>/bin/assess_page <dir>/assessment.json
<skill>/bin/assess_step --dir <dir> write_page
```

`assess_page` names each section that is missing or wrong. Correct the data and run it again. If it reports four sheets, shorten the text in the data. The layout and the type sizes do not change.

`write_page` takes no evidence. The script validates the data file and counts the sheets itself.

### The data file

Every section is required. Write a list with nothing in it as an empty list. `example/assessment.json` in the skill folder is a complete, made-up file.

| Key | What it holds |
|---|---|
| `ticket` | `key`, `title`, `assessed_on`, `read` (what you read, as one sentence). Optional: `filed_by`, `filed_on`, `status`. |
| `data_as_of` | The date of the data you counted. |
| `top_line` | `ready`, `not_ready` or `cannot_assess`. |
| `summary` | `headline` (one short sentence after "Ready to plan.") and `detail` (one or two sentences). |
| `kind` | `adds`, `changes`, `removes` or `fixes`. The page highlights one of four labels. |
| `plain_words` | `text`, and `confirmed_on` (the day the owner confirmed it in chat). |
| `checks` | Five rows in this order: `understand`, `fit`, `solution`, `architecture`, `pieces`. Each has `check`, `color` (`green`, `yellow`, `red`) and `answer`. |
| `picture` | `note`, and `panels` or `flows`. A panel has `title`, `items` (each `text` and an optional `mark`: `removed`, `kept`, `new`) and an optional `caption`. A flow has `label`, `steps` (each `text` and an optional `mark`: `new`, `bad`) and an optional `time`. |
| `questions_for_owner` | Each has `slot` (`blocks`, `decide`, `can_wait`), `question`, `why`, and optional `answers` (each `label` and `text`). |
| `findings` | Each has `tag`, `text` and `where`. A `from_owner` finding needs no `where`. A count has `"count": true` and `data_as_of`. |
| `options` | Two to four. Each has `letter`, `name`, `what`, `cost`, `give_up`. "Build nothing" is always the first. Always add an option that is smaller than the ticket asks for, if one exists. |
| `supporting_work` | Eight rows in this order: `outside_service`, `endpoint`, `database_change`, `old_records`, `another_app`, `batch_or_job`, `permissions`, `settings_or_keys`. Each has `row`, `answer` (`yes`, `no`) and `text`. |
| `flags` | Five rows in this order: `money`, `login`, `database_structure`, `deletes_data`, `core_logic`. The same three fields. |
| `blast_radius` | `grade` (`narrow`, `medium`, `wide`), `changed`, `code`, `people`, `other_apps`, `saved_data`, `undo`. |
| `edge_cases` | Each has `grade` (`high`, `medium`, `low`), `case`, `happens`, `suggest`. |
| `effort` | `option` (the letter that the effort and the estimate are for) and six `rows` in this order: `decide_first`, `code`, `tests`, `approvals`, `screen_check`, `unknowns`. Each has `row`, `size`, `text`. |
| `estimate` | `points` (1, 2, 3, 5, 8, 13 or 21) and `argument`. Optional: `comparisons` (each `points`, `ticket`, `text`) and `changes_if` (`points`, `when`). |
| `recommendation` | `option`, `why`, and `against` (the strongest case against it). |
| `not_checked` | A list of sentences. |
| `blind_spots` | Each has `title`, `grade`, `pm_sees`, `truth`, `if_ignored`, `tell_or_ask`. |
| `does_not_change` | Optional. A list of sentences for sheet 3. |
| `questions_for_others` | Each has `to` and `text`. They are drafts. The owner asks them. |

Rules for the content:

- **A "Decide" question is only for a choice whose options differ in cost or risk.** Give `differs_by` (`cost` or `risk`) and two answers. A choice with the same cost and the same risk is a detail for the plan. Leave it off the page.
- **Every row of supporting work and flags has an answer.** "No" with a reason is an answer. The script refuses an empty row.
- **The money flag is "yes"** for anything that moves money or records it.
- **Sort nothing yourself.** The page sorts questions, edge cases and blind spots.
- **A blind spot is one thing the PM could not see from the screen.** It is not a fault in the PM's work. Write what the PM sees, what is true, what happens if we ignore it, and what the owner can tell the PM or ask.
- **With `cannot_assess`, the file has no `options`, no `estimate` and no `recommendation`.** It needs `ticket`, `data_as_of`, `summary`, `plain_words` and one question in `questions_for_others`. It gets no page.

### How to write the page

The owner knows the business and has not read the code.

1. Use short, literal sentences. Give one idea in each sentence, in 25 words or fewer.
2. Use the active voice. Name who does the action.
3. Name a thing with the word on the screen. Use a code name only in `where`.
4. Use the same word for the same thing every time.
5. Say each thing once.
6. Put the most important fact first.

## Step 5. The owner decides. Stop again.

Give the owner the path of the PDF. The owner reads sheet 1 and asks questions. When the owner says something looks wrong, look again, correct the data file and print the page again. Then run `write_page` again.

Wait for the decision: build nothing, build less, build as asked, split it, or wait for answers.

```bash
<skill>/bin/assess_step --dir <dir> owner_decides decision="<the owner's words, quoted>"
```

## Step 6. Hand over

1. Record the assessment. The command prints the record id, which is the record's folder below the home.

   ```bash
   <skill>/bin/assess_record <dir>/assessment.json --decision "<the owner's words, quoted>"
   ```

2. Draft additions to the architecture docs of each app you read, from what you learned. Show them to the owner. Write them only after the owner approves. Write "none" if you have none.
3. Draft additions to the core areas file, with the reason for each. Show them to the owner. Write "none" if you have none.
4. Tell the owner that the plan's first line must name this page and the decision.

```bash
<skill>/bin/assess_step --dir <dir> hand_over record="<record id>" card="stories/<id>.yaml" architecture_docs="..." core_areas="..."
```

The script looks up the record. It refuses an id that is not for this ticket, and a record with no decision. When `card` names the card's YAML, it copies the record and the PDF to `stories/<id>.assessment/`. That folder is the proof that the dispatch gate checks, so commit it with the card. Write `card="none"` when the ticket has no card yet.

## The last message

End with six parts, each one to three sentences.

1. Where the ticket is now.
2. What the page says.
3. What you decided while you worked.
4. What the owner must decide now.
5. The commands you ran and the lines they printed.
6. What you did not check.
