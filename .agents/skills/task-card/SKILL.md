---
name: task-card
description: Agent-only format of the knowledge card a ship or scout worker leaves for the task feed. Load before the first done or failed status line when the brief has a "Knowledge card" section.
user-invocable: false
metadata:
  internal: true
---

# Task card

This skill is the single owner of the card format.
`bin/fm-task-feed.sh` ingests the file as written, with nothing rewriting it, so what you write is what a later session reads.
You only write the file; you never write to a knowledge store yourself.

## Where and when

A worker dispatched to write cards for older tasks follows the same format, reading and writing the files `bin/fm-task-feed.sh missing` lists.

Write the file to the path the brief's `Knowledge card` section names, before your first `done:` or `failed:` line.
Rewrite it before a later `done:` line when the facts changed, for example when a pull request was opened or CI turned green.

## Format

Write the prose and headings in the language the brief names.
Keep the four `## ` sections in this order and the three field lines with their English keys:

```markdown
## What was asked
## What was found or changed
## Fix or workaround
## Links

Project: <project name>
Date: <YYYY-MM-DD>
Refs: <ticket keys and full PR or MR URLs, or none>
```

A card with fewer than four `## ` sections is treated as missing.

## Content

- Write for someone who meets the same problem months from now and has not seen this task.
- Keep it under 2500 characters; longer than 4000 is cut.
- Name the symptom, the cause, the files, versions, commands, and numbers that matter.
- Say what was measured and what is only inferred.
- Say so plainly when the task failed, was abandoned, or left something unsolved.
- Leave out secrets, passwords, tokens, keys, and personal data such as customer names, emails, phone numbers, tax codes, and addresses.
- Leave out ephemeral state such as session ids, working-copy paths, quota figures, and anything still in progress.
