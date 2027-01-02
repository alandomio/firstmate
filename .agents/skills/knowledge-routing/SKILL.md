---
name: knowledge-routing
description: Agent-only map of where each kind of durable knowledge belongs and how to search and write the org store. Load before searching the org store, before routing a worker's `note: CANDIDATE` line, before writing a fact into any knowledge store or captain-preference file, before asking the captain about a behaviour of the code or reporting it as a defect, and when firstmate works around an error or trap.
user-invocable: false
metadata:
  internal: true
---

# Knowledge routing

This skill is the single owner of knowledge destinations, of how to search the org store, and of the form of a card written to it.
`AGENTS.md` section 6 keeps the always-loaded boundaries: firstmate never writes a project's `AGENTS.md`, crewmates only correct it, and crewmates never write a shared knowledge store themselves.

## Destinations

Route durable knowledge to its most specific owner:

- A home may declare authoritative external memory tiers in a `Memory layering` section of its captain-preference files ([`docs/configuration.md`](../../../docs/configuration.md) owns the schema); each declared tier owns the knowledge classes it names, this home's `data/` is then only a per-machine cache for those classes, capture to the tier is never skipped because a local file also received the fact, and a correction follows the tier's declared rule rather than an in-place edit.
- When a worker's harness cannot reach a declared tier, firstmate captures on the worker's behalf from its report.
- Home-domain captain preferences and working style belong in `data/captain.md` after inspect-then-update.
- Captain preferences shared across secondmate domains belong in the primary home's `data/captain-shared.md` under the `secondmate-provisioning` contract.
- Fleet-local operational facts no declared tier owns belong in curated, home-local `data/learnings.md`.
- Task-scoped notes belong with the backlog item, and investigation findings belong in the scout report.
- Knowledge useful to almost every contributor to one project belongs in that project's committed `AGENTS.md`, which only deliberate human edits extend.
- Knowledge general to every firstmate user belongs in this repo's shared tracked surface, which a user/operator home can only reach through an authorized contribution - otherwise it stays in `data/learnings.md` or a local draft for the captain.

## The org store

The org store is the shared store `bin/fm-knowledge-store.sh read` names; the verbs for its `backend` are in the [`retrospective` reference](../retrospective/reference.md) "Org knowledge store".

### Recall order

Before asking the captain about a behaviour of the code, or reporting it as a defect, look for the decision behind it in this order and stop at the first that answers:

1. The org store.
2. `git log --all -S'<string from that code>'` in the project, then the message of the commit it finds.
3. The ticket that commit or card names.

Silence in the store is not proof that nobody decided: recent and open tickets are often not in it yet, so go on to steps 2 and 3.

### Searching

- Ask one short question in the words of the domain, and add the tenant or product name and the ticket key when you know them.
- Before concluding "nothing", search a second time with two to five bare keywords plus the same names.
- A ticket key alone is not a query; open the ticket's card by its slug, or search its subject.
- Leave out the story of the case: a long description finds less than a short question.
- Ask for 10 results, because right cards also land in places 6 to 10.
- Results show only the start of a card, so open the full card by slug before relying on it or citing it.
- When two cards disagree, follow the newer decision, by the date of the fact and not by rank.

Measured on 2027-01-02 on a `rag` store, in Italian, with 18 questions whose card was known to exist; the count is how often that card was in the first five results:

| Wording | First five |
|---|---|
| keywords plus names | 16 of 18 |
| question plus names | 14 of 18 |
| question alone, keywords alone, or the question in English | 12 of 18 each |
| long description of the case | 10 of 18 |
| ticket key alone | 2 of 7 |
| question plus names, then keywords plus names | 17 of 18 |

### Writing a card

Search for an existing card first, with both wordings above.
When one already says it, cite it; when one covers the subject but is incomplete or wrong, update it by slug instead of adding a second.
A card generated from a source (a ticket, wiki page, guide or meeting) is never edited by slug, because the next generation may overwrite the edit: correct the source, or write a separate card that names it.
When the fact reverses an older decision, follow the declared tier's correction rule so that one current version remains.

An unattended run writes to a store that other people read only when the home's `Memory layering` section explicitly allows unattended writes; otherwise its cards are pending.
When that section does not say who reads the store, assume other people do.

One card holds one fact:

- The title is the question a later reader would ask, in their words, with the tenant or product name.
- The first sentence is the answer.
- Then the date of the fact, the ticket, and the source (commit, report, or the captain's words), and what was measured as against inferred.

A session that taught five facts writes five cards, never one digest of the session.

Keep out secrets, personal data, descriptions of security weaknesses, and ephemeral state.
A fact that cannot be told without one of these stays out of the org store.
A write counts only with the identifier it returned; without one, report it as pending.

## Worker candidates

A ship or scout brief has the worker raise each durable finding as a `note: CANDIDATE - {finding}` status line; routing that candidate to its owner above is firstmate's work, on the single drain that presents it.
A worker also raises each worked-around error as a `note: CANDIDATE - prevenzione: ...` when it cannot prevent the repeat itself; route that to the change it names or to a follow-up work item.
When firstmate itself works around an error or trap, it likewise fixes the cause, adds a clear error or check, or opens that follow-up, never only the workaround.

## Project memory corrections

A crewmate's correction to a project's `AGENTS.md` or `CLAUDE.md` edits only the wrong text and never runs `bin/fm-ensure-agents-md.sh`, a manual project-initialization utility whose inserted sections and created pointer are themselves additions.
Keep fleet delivery posture and captain-private strategy out of project memory.
