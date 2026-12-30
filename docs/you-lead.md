# You lead, agent guides

You write the code in your editor. The agent suggests the next step, answers your questions and checks your
work. Your files are locked to it until you hand something over.

## The handover

**Start a message with "you take" and the agent can do that job. Your next message locks the files again.**

> **You:** you take the tests for the password limit
>
> **Agent:** *writes them and runs them* Added 3 tests in `passwords_controller_test.rb`. One fails: your
> limit resets on every request. The files are yours again. **Next:** look at line 14.
>
> **You:** why does it reset?
>
> *The files are locked again, and the agent answers.*

| To do this | Do this |
|---|---|
| **Hand over a job** | Start a message with **"you take"**: "you take the tests", "ok, you take the migration" |
| **Accept the agent's offer** | Pick **"You take it"** in the question box |
| **Take the files back** | Send any message. You don't need a special phrase |
| **Hand over the rest of the part** | Start a message with **"you take over"** or **"you drive"**. The files stay open to the agent until you say otherwise |
| **Lead again** | Start a message with **"I'll drive"**, **"I'll take over"** or **"my turn"**. The files lock |

A short notice tells you who has the files each time that changes. No notice means nothing changed.

After a job, the agent gives the files back and lists every file it touched. If your message
arrives partway through, it stops editing and tells you what is done and what isn't.

!!! note "What doesn't hand anything over"

    - "Why did you take that approach?" The phrase has to come first.
    - "Can you write the tests?" The agent stays locked and offers you the question box instead.
    - "Yes" in chat. The gate can't tell what the yes is for, so offers come in the question box.

!!! warning "Before you hand over"

    - **Save your files.** The agent can't see unsaved work in your editor.
    - **Leave those files alone** until it finishes, so you don't both change the same lines.
    - **Check the diff.** The lock is open or closed; it can't limit the agent to "the tests". The agent is
      told to stay inside the job you named.
    - **A handover isn't approval to commit.** The agent asks about the commit separately.

## Start leading

Before it builds anything, the agent shows you a plan and asks who builds the first part:

- **Agent builds:** the agent writes the code and shows you the result.
- **You lead, agent guides:** you write it. The files lock as soon as you pick this.

Answering the agent's other questions doesn't start the build. Picking one of these does, and so does
[approving the plan another way](components.md#guardrails-gate-guardrails_gate-pretooluse-hook).

You choose again for each part, so you can lead the one you care about and leave the rest to the agent. If
the agent didn't ask, start a message with "I'll drive".

## While you lead

**You drive.** The agent opens with one next step: the file and line, what to change and why, and existing
code to follow. It's a suggestion. Go another way and it works from what you wrote.

**You explore.** Try something, throw it away, read other files. The agent speaks up at once only for a
security problem.

**You ask.** It answers your question and stops there. It shows code when you ask for it.

**You say "next".** It reads your changes, runs the tests, tells you what it sees and suggests the next step.

## Finish the part

When the part works, the agent offers a review and gives you the findings as next steps. Then it asks whether
to commit. Leading ends when the agent's commit lands, and the next part starts with the same choice. To stop
sooner, say "you take over": the agent finishes the part, and still asks you before it commits.

## What the harness enforces

| While you lead | |
|---|---|
| The agent's edits to repo files, from its edit tools, the shell or a subagent | **Refused**, except during a handover |
| Files under `.claude/` and outside the repo | Allowed, for review records and scratch files |
| Tests at the end of each turn | **Skipped**, because half-written code is normal |
| The size limit | **Skipped**, because you wrote it |
| Tests, review and your yes before a commit | **Unchanged** |

A command that writes files as a side effect, such as a script or a database migration, isn't always
recognized as an edit. Leading needs the [guardrails gate](components.md#guardrails-gate-guardrails_gate-pretooluse-hook),
which is on by default, and a session with someone there to answer.
