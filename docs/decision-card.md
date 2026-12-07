# Decision card v1

A decision card is the one shape every captain decision takes: one question, two to four options with their consequences, and a recommendation.
This document owns the format.
[`bin/fm-decision-card.sh`](../bin/fm-decision-card.sh) is its validator; `bin/fm-decision-card.sh template` prints an empty card.
The policy for when a call belongs to the captain is owned by `.agents/skills/captain-hold-lifecycle/SKILL.md` and is not restated here.

## Why it is strict

Decisions used to be free text.
Each worker wrote its options its own way, so the dashboard could only guess where one option ended and the next began, and the captain typed many answers by hand.
A card has named fields instead, so every reader shows the same question, the same options, and the same recommendation without parsing prose.

## Fields

A card is one JSON object with exactly these fields; any other field is refused.

| Field | Type | Rule |
| --- | --- | --- |
| `format` | string | Always `fm-decision-card/v1`. |
| `code` | string | Optional. Firstmate assigns it (`Q12`) from the question-code register, [`bin/fm-question-code.sh`](../bin/fm-question-code.sh); a worker leaves it out. |
| `project` | string | The project the decision is about. One line, at most 80 characters. |
| `question` | string | What the captain decides, in one sentence. One line, at most 300 characters. |
| `context` | string | Why it needs deciding now and what happens if nobody decides. Plain text, line breaks and URLs allowed, at most 1200 characters. |
| `options` | list | Two to four options, with ids `A`, `B`, `C`, `D` in that order. |
| `options[].id` | string | `A`, `B`, `C` or `D`, matching the option's position. |
| `options[].label` | string | A short name for the option. One line, at most 80 characters. |
| `options[].text` | string | What choosing it does. One line, at most 400 characters. |
| `options[].consequence` | string | What follows if it is chosen. One line, at most 300 characters. |
| `recommended` | string | The id of the recommended option. |
| `reason` | string | Why that option, in one line of at most 300 characters. |
| `links` | list | Full `http` or `https` URLs of the PR or MR, ticket, or report; may be empty. |
| `urgent` | boolean | `true` when waiting costs something today. |

Every string is plain text and must say what any internal id or shorthand stands for.
When the home sets a card language (`config/decision-card-language`, [configuration](configuration.md#decision-card-language-configdecision-card-language)), the question, options and reason must be written in it; the validator refuses a card in clearly English text for any other language.
There are no free-form options: a second question gets a second card.

## Who writes a card

- A worker that needs the captain writes the card to `data/<task>/decisions/<key>.json` in the home that briefed it, checks it with `bin/fm-decision-card.sh validate <file>`, and appends `needs-decision [at=<epoch>] [key=<key>]: card=<absolute file path> <question>` to its status file.
  The brief scaffold (`bin/fm-brief.sh`, `decision_card_rule`) carries this rule; a secondmate writes its cards under its own home's `data/decisions/`.
  The no-mistakes ask-user gate keeps its own findings line and is not a card.
- Firstmate holds a captain call with `bin/fm-captain-hold.sh hold <task> --card <file>`.
  The hold refuses a call without a valid card and prints the problems and the template.
  It stores the card as one `Decision card: <json>` line in the held task's body and keeps the card's plain-text rendering (`bin/fm-decision-card.sh text`) as the hold reason, so surfaces that show only the reason still carry every field.
  The rendering's section labels follow the home's card language (`config/decision-card-language`): Italian labels for Italian, English labels otherwise.
  A re-hold of a task that is still held may omit `--card` and keeps the stored card.

## Who reads a card

- The dashboard's Serve te page shows the question's code from the register (`data/question-codes.tsv`, owned by `bin/fm-question-code.sh`) above the question and in the row of codes, and shows no code where none was assigned.
- The dashboard's Serve te page renders a card from its fields: the question and context as text, one row per option with its label, text and consequence, the recommended option marked with its reason, and the links.
  A tap on an option sends the option id and label (`opzione B · Collect only`) through the same guarded answer path as any other answer.
- Decisions recorded before the card existed have no card; re-holding or deferring one still works without a card and keeps its reason.
  The dashboard still reads their free text and turns the option lists it can recognise into buttons; that parser (`dashboard/choices.go`) is a compatibility reader, never a format to write.

## Example

```json
{
  "format": "fm-decision-card/v1",
  "project": "demo",
  "question": "Should the nightly learning job run in production?",
  "context": "The code is merged but switched off; until someone decides, every fix is written by hand.",
  "options": [
    {"id": "A", "label": "Every night", "text": "run it every night and publish what it learns", "consequence": "learns alone, but may learn wrong answers"},
    {"id": "B", "label": "Collect only", "text": "run it and keep what it learns for approval", "consequence": "no risk, costs review time"},
    {"id": "C", "label": "Leave it off", "text": "keep the job switched off", "consequence": "fixes stay manual"}
  ],
  "recommended": "B",
  "reason": "the volume is small and its answers are still unproven",
  "links": ["https://example.com/demo/merge_requests/707"],
  "urgent": false
}
```
