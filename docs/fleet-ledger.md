# Fleet activity ledger

The fleet activity ledger is an opt-in, append-only file that outside tools can read to follow what a firstmate home is doing: which tasks were dispatched, what their workers reported, when a PR became ready for review, when their work merged, and when they were cleaned up.
It is the stable, documented hook for firstmate status; this page is its contract.

## Turning it on and off

Create the presence flag `config/fleet-ledger` in a firstmate home to turn the ledger on, and delete it to turn the ledger off.
The flag is local, gitignored, per home, and not inherited by second mate homes, so each home that should publish a ledger needs its own flag.
While the flag is absent, each producer performs one file-existence test and nothing else: no process starts and nothing is written.
Turning it on is an operator step in the live home that no change to this repository performs; every ship or scout closed from then on gets its summary row.

## The file

The ledger is `state/fleet-ledger.jsonl` in that home, in JSON Lines format: one JSON object per line, each ending in a newline.
Records are only ever appended, in the order they are written.

Every record carries these members:

| Member  | Meaning                                                   |
| ------- | --------------------------------------------------------- |
| `v`     | Record format version, currently `1`                      |
| `ts`    | Unix time in seconds when the record was written          |
| `event` | One of the six event names below                         |
| `task`  | The firstmate task id the record is about                 |

Readers must ignore members and events they do not recognize, so later versions can add them without breaking existing readers.

## Events

| Event              | Extra members                                  | Written when |
| ------------------ | ---------------------------------------------- | ------------ |
| `task.dispatched`  | `kind`, `project`, `harness`, `model`          | A new worker or second mate is launched. A relaunch of an existing task is not recorded. |
| `task.status`      | `state`, `key`, `text`                         | A complete, nonblank line in the task's status log is captured. |
| `task.pr_ready`    | `pr`                                           | Firstmate records the task's PR as ready for review. |
| `task.merged`      | `via` (`"pr"` or `"local"`), plus `pr` when `via` is `"pr"` | The task's PR merge is recorded, or its local-only branch landed. |
| `task.summary`     | the summary-row members below                  | Teardown closes a ship or scout, before it ends the task's leftover processes, because that can reset the worktree. At most one is written per task launch (its `launch` member): a retried teardown writes none, and a new launch of the same id, dispatched while the ledger was on or off, writes its own. When the task's recorded worktree was reassigned to another task, the row is still written from the task's own metadata and status, with `tokens`, `cost_usd_est` and `lines` `null`, because the worktree's contents are no longer this task's. |
| `task.cleaned_up`  | none                                           | The task's worker and local copy were removed. |

`task.dispatched` members: `kind` is `ship`, `scout`, or `secondmate`; `project` is the project directory name, or `null` for a remote second mate; `harness` names the agent tool; `model` is the requested model, or `null` for the tool's default.

`task.pr_ready` members: `pr` is the PR's full URL.
It is written each time firstmate records a PR for the task, so registering a replacement PR, or the same PR again, writes another record; recording the PR again as part of merging it writes none.

`task.status` members: `state` is the status line's leading word, such as `working`, `needs-decision`, `blocked`, `paused`, `done`, `failed`, or `resolved`, or `null` when the line has none.
`key` is the line's `[key=...]` decision key, or `null`.
`text` is the status line after its first colon, verbatim, capped at 2000 characters; if the line has no colon, it is the whole line.

Example:

```json
{"v":1,"ts":1790132857,"event":"task.dispatched","task":"fix-login","kind":"ship","project":"webapp","harness":"claude","model":null}
{"v":1,"ts":1790132870,"event":"task.status","task":"fix-login","state":"working","key":null,"text":" bug reproduced"}
{"v":1,"ts":1790133400,"event":"task.status","task":"fix-login","state":"done","key":null,"text":" PR https://github.com/acme/webapp/pull/7 checks green"}
{"v":1,"ts":1790133410,"event":"task.pr_ready","task":"fix-login","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133900,"event":"task.merged","task":"fix-login","via":"pr","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133960,"event":"task.cleaned_up","task":"fix-login"}
```

## The task summary row

Read the rows directly from the ledger, for example with `jq 'select(.event == "task.summary")' state/fleet-ledger.jsonl`.
A source that is missing for a task is recorded as `null`, never guessed.

| Member | Meaning |
| ------ | ------- |
| `ticket` | The task id when it has the shape `ABC-123`, else `null` |
| `launch` | The task's launch generation from its metadata, which tells a retried close of the same launch from a new one |
| `project`, `mode`, `kind` | Project directory name, delivery mode, and `ship` or `scout` |
| `harness`, `model`, `effort` | As recorded in the task's metadata |
| `tokens` | `input` (uncached), `output`, `cache_read`, `cache_write`, and `source`; usage after the task's first launch, from the Claude transcripts of the task's worktree, its subagents' included, under the Claude root its launch used (the task's pinned account, else `CLAUDE_CONFIG_DIR`, else `~/.claude`; one usage per message id, each under its own model), or from every Codex session whose working directory is that worktree (under the task's recorded model); other harnesses are not collected, so their tokens and cost are unknown (`null`). Sessions are matched by working directory and time, not by identity, so a separate session someone opens in the task's worktree while the task is live is counted too |
| `cost_usd_est` | Estimated dollars, only when `config/fleet-metrics-prices.json` prices every model the usage was billed at, with a rate for every usage category that model consumed (an explicit `0` is a rate, an omitted one makes the cost unknown) (`{"<model>": {"input": n, "output": n, "cache_read": n, "cache_write": n}}`, dollars per million tokens), each model's usage at its own rate; there is no built-in price table |
| `nm_rounds` | From the no-mistakes database, the task's own run (its project's repository, its branch, created after its first launch, and the newest that validated exactly the task's head: the head recorded when the ship reported ready or landed, else the recorded PR head, else the worktree's current head); `null` when no run validated that head, for example when work was added after the last run: `review_rounds` (rounds of the review step), `fix_rounds` (rounds of every step not triggered as `initial`), `reasons` (one entry per reported finding with only its `step`, `id`, `severity`, and `description` cut to 160 characters). The database is the one no-mistakes itself reads, `$NM_HOME/state.sqlite` (default `~/.no-mistakes`) |
| `work_s`, `captain_wait_s`, `ci_wait_s` | Seconds from the first launch (this incarnation's `task.dispatched` record, else its current launch) to the last `done` or `failed` status line, minus the captain wait (unknown when there is no such line or it has no time); the captain wait itself, the time at least one `needs-decision` or `blocked` decision was open, closed by its `resolved` line or by the terminal line (unknown when one is still open and there is no timed terminal line); the no-mistakes CI step |
| `lines` | `files`, `added`, `deleted`, `migrations` (changed files with a migration directory or name), and `areas` (top-level directories); a rename is one file whose old and new paths both count. From the `metrics_range=` recorded in the task metadata when the PR was recorded as ready or the local branch landed, else the task's head against its merge base with the base branch; `"not_applicable"` for a scout |
| `complexity` | `estimated` and `type` from firstmate's dispatch estimate, `actual` from changed lines, and `error`, actual minus estimated (negative means overestimated); `actual` and `error` are `"not_applicable"` for a scout, which delivers no changes |
| `outcome` | The task's last terminal status word; the PR URL is in `task.pr_ready` and `task.merged` |

Firstmate writes the dispatch estimate with `bin/fm-spawn.sh --complexity <S|M|L|XL>:<type>`, where `type` is `fix`, `feature`, `UI`, `infrastructure`, `API`, or `migration`; it is recorded as `complexity=` in the task metadata and a relaunch keeps it.
A batch spawn refuses `--complexity`, because the estimate is per task: spawn each task on its own with its own estimate.
The objective class is `S` up to 50 changed lines (added plus deleted), `M` up to 300, `L` up to 1000, and `XL` above that.

## Limits

- A worker using the current status command in its instructions records its line immediately after appending it, while the ledger is enabled.
  The supervision monitor's regular poll is the backstop: it records any line the immediate write missed, and does not record again a line that write already recorded.
  These lines still trail the status log by up to one poll interval, or until the monitor next runs when none is running:
  - lines firstmate itself writes to a task's status log, such as a recorded answer, a failed launch, a relayed pending reply, or a second mate's report line;
  - lines from workers whose instructions predate this, or that append without running the instruction's full command;
  - lines a remote second mate reports, which reach this home through firstmate's relay;
  - lines written while the immediate record fails, for example when the ledger file cannot be written.
  Recording `task.pr_ready`, `task.merged`, `task.summary`, or `task.cleaned_up` first records that task's pending status lines.
- Captured status lines are delivered at least once unless a write fails or a crash loses unflushed records: an interrupted capture can repeat records, so a reader that must not double-count should tolerate duplicates.
- A status record can appear just before its task's `task.dispatched` record when the worker writes a status line in the moment between its launch and that record.
- When a home turns the ledger on, status lines already in a live task's log are recorded on that task's next capture (which may be a worker status command, PR registration, merge, cleanup, or monitor poll); tasks dispatched or cleaned up while the flag was absent have no record of that.
- A summary row's head is the one firstmate last recorded: commits pushed to a PR after its last registration, and merged outside firstmate, are not in `lines`, and their run is not in `nm_rounds`.
  A branch that landed with no recorded range, for example because the ledger was off when its PR was registered, can read as zero changed lines, and a branch landed locally in several steps is measured by its last step.
- Registering the same PR again after the local copy has fetched a base that already contains its head replaces the recorded range with an empty one, so the row reads zero changed lines.
- When several runs have the task's head, the newest is used even if it failed early, so a failed retry replaces the rounds and CI wait of the run that validated that head.
- A Codex session with no usage sample after the launch, for example a worker stopped before its first response, counts as zero tokens, so a task with only such sessions reads zero tokens and can read zero cost instead of unknown.
- A summary row finds its no-mistakes run by the task's recorded project path, so a task whose project is a linked worktree of the clone no-mistakes registered has `null` rounds and CI wait.
- A task id dispatched with the ledger on, then closed and dispatched again with it off, leaves no record of that close: if the ledger is back on when the second task closes, its times, tokens, and run lookup start at the first dispatch.
- A decision opened or closed by a status line with no time tag is left out of `captain_wait_s`, so that wait can read low and `work_s` high.
- A summary row too large for one process argument (about 128 KiB on Linux), which takes hundreds of gate findings, is not written; teardown reports it and continues.
- There is no sequence number and no gap detection.
- Writes are plain appends with no forced flush to disk, so a machine crash can lose the newest records.
- The file is never rotated and grows until truncated.
  To truncate it, stop reading, then empty it with `: > state/fleet-ledger.jsonl`; later records append to the empty file.
- The ledger copies status text verbatim from the home's `state/` directory, and summary rows copy the start of each gate finding's description from the no-mistakes database.
  It adds no scrubbing to either, so give its readers the trust you give `state/` and that database.

## Not included

These are possible follow-ups, deliberately left out of this version:

- session start, away-mode, and quiet-mode events;
- relaunch events;
- whether a worker is currently working or idle, and when a turn ends; subscribe to the Herdr runtime's own `pane.agent_status_changed` events for that ([Push events and polling fallback](herdr-backend.md#push-events-and-polling-fallback));
- sequence numbers and gap detection;
- rotation and continuity across rotated files;
- replay of events from before the ledger was turned on, including summary rows for tasks closed earlier;
- secret scrubbing beyond what status lines already contain, and privacy guarantees stronger than those of `state/`.

`bin/fm-fleet-ledger.sh`'s header owns the writer mechanics and lists every producer.
