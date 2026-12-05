#!/usr/bin/env bash
# fm-task-feed.sh - turn every finished task into one card in a RAG knowledge
# base, without anyone remembering to do it.
#
# Off by default: a home opts in with a local, gitignored config/task-feed.json.
# This header owns the commands, that file, and the delivery guarantees.
#
# Usage:
#   fm-task-feed.sh capture <task-id>   snapshot a task's inputs into the queue
#                                       (bin/fm-teardown.sh runs it before the
#                                       task's records are removed)
#   fm-task-feed.sh sweep               queue finished tasks capture missed
#   fm-task-feed.sh check               watcher check: sweep, print new failures
#                                       and held cardless tasks, start a
#                                       background drain when work is due
#   fm-task-feed.sh drain [--limit N]   ingest queued tasks that have a card
#   fm-task-feed.sh missing             list queued tasks without a card, with
#                                       the file to read and the card to write
#   fm-task-feed.sh backfill [--days N] [--apply]
#                                       list past tasks with sizes and how many
#                                       cards are missing; --apply queues them
#   fm-task-feed.sh graph [--days N] [--apply]
#                                       ticket, pull/merge request, and project
#                                       hub cards from forge and tracker fields
#                                       (default 60 days); without --apply it
#                                       only lists what would be written
#
# check is what a home registers as state/<name>.check.sh through
# bin/fm-check-register.sh:
#   FM_HOME=<home> exec <root>/bin/fm-task-feed.sh check
#
# No model API is ever called from here. The card is text an agent wrote in the
# format owned by .agents/skills/task-card/SKILL.md: by the worker itself in
# data/<id>/portolano.md, or, for a task that ended without one (an older task,
# a worker that died), by a normally dispatched worker in the file missing
# names under data/task-feed/cards/. A task without a card is held in the queue,
# never dropped, and check says so at most once a day. The card is redacted
# before it is ingested. While config/task-feed.json exists, bin/fm-brief.sh
# tells every new ship and scout worker to write it.
#
# Delivery: a task stays in data/task-feed/queue/ until its card is ingested; a
# failure is retried after 30 minutes and printed by check at most once a day per
# task. data/task-feed/fed.jsonl records fed tasks, so none is fed twice, and
# the card slug task-report-<home>-<id> makes a rerun update instead of
# duplicate.
# sweep covers this home and every local secondmate home listed in
# data/secondmates.md: their captured queue entries, and finished tasks (no
# live state/<id>.meta, with a card, report, or backlog Done entry) dated on or after
# the configured "since". It only reads those other homes.
#
# graph cards: jira-<key>, mr-<repo>-<number> (GitHub pull requests too), and
# project-<name>, linked through relates_to: request -> its tickets (key in the
# title or branch), the finished task card that reported its URL, and the
# project; ticket -> project; task -> the tickets its card names. Only new or
# changed cards are written (digests in data/task-feed/graph.json). A ticket
# card keeps every "Implemented by" request ever seen, also after the request
# leaves the --days window (data/task-feed/implemented.json).
# Scripts have no tracker access, so ticket fields come from exports firstmate
# writes in data/task-feed/tickets/*.json: a JSON list of {key, summary, type,
# status, resolved, release, released, url, project, updated, description},
# every field but key optional, a later file overriding an earlier one. When
# graph.tickets_every_hours is set and the newest export is older than that,
# check prints, at most once per interval, a line asking firstmate to export
# the tickets of the configured prefixes changed since that export through its
# tracker connector into the named file.
#
# config/task-feed.json:
#   language                language of the cards workers write (default English)
#   mcp_config, mcp_server  JSON file with an mcpServers entry and its name
#                           (default ~/.claude.json, rag_qdrant_server)
#   roles                   card roles, default ["admin","infra"]; never public
#   since                   YYYY-MM-DD from which sweep picks up missed tasks
#   exclude                 task-id globs never fed
#   graph                   {gitlab: [group/repo], github: [owner/repo],
#                           project_of: {repo: project}, ticket_prefixes: [],
#                           every_hours: N, tickets_every_hours: N};
#                           every_hours makes check run graph --apply in the
#                           background, 0 or absent never; ticket_prefixes
#                           also links task cards to the tickets they name;
#                           tickets_every_hours makes check ask firstmate for
#                           a ticket export (below), 0 or absent never
#
# Environment: FM_HOME and the FM_*_OVERRIDE variables resolve the home as in the
# other bin/ scripts. FM_TASK_FEED_PYTHON replaces the interpreter drain and graph use
# (default: uv run with the mcp package).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "${1:-}" = drain ] || [ "${1:-}" = graph ]; then
  if [ -n "${FM_TASK_FEED_PYTHON:-}" ]; then
    exec "$FM_TASK_FEED_PYTHON" -B "$SCRIPT_DIR/fm_task_feed.py" "$@"
  fi
  command -v uv >/dev/null 2>&1 || { echo "task-feed: uv is required for drain and graph" >&2; exit 1; }
  exec uv run --quiet --no-project --with mcp==1.29.0 \
    python -B "$SCRIPT_DIR/fm_task_feed.py" "$@"
fi
exec python3 -B "$SCRIPT_DIR/fm_task_feed.py" "$@"
