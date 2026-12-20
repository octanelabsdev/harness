# Core areas

Copy this file to `<home>/core-areas.md` (`bin/assess_step --home` prints the home) and replace the rows with your own.

The assess step reads this list. A change that touches a listed area gets a "Core logic: Yes"
flag on the assessment page. The step still measures every other file it touches (size, callers),
so a file that is not listed can also get a flag.

Each entry has the reason. Without the reason, nobody can decide if the entry still applies.

| Area | Where | Measured | Why it is core |
|---|---|---|---|
| Payments | `app/models/payment.rb` | 1,600 lines on 2026-12-13 | It moves money. A wrong amount reaches customers and the bank files. |
| The nightly batch | `app/jobs/nightly_batch.rb` | 340 lines on 2026-12-13 | It runs on every account with nobody watching. One failed step stops the steps after it. |

## Not on the list yet

- Areas you suspect are core and have not measured.
