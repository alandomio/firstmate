#!/usr/bin/env bash
# fm-jira-backlog.sh - keep this home's backlog aligned with Jira, one way:
# Jira -> backlog, so the dashboard plan, roadmap, and Board carry Jira keys,
# epics, parents, and dates while Jira stays the everyday tracker.
#
# Off by default: a home opts in with a local, gitignored config/jira-backlog.json.
# This header owns the commands, that file, the item body layout, and the write
# guarantees; docs/configuration.md ("Dashboard plan") owns the plan key lines.
#
# Usage:
#   fm-jira-backlog.sh export-spec   print the JQL, fields, and destination of a
#                                    new export, and the steps to write it
#   fm-jira-backlog.sh plan [--export DIR] [--backlog FILE] [--archive FILE]
#                                    dry run: counts and every planned write,
#                                    nothing written
#   fm-jira-backlog.sh apply [--export DIR] [--backlog FILE] [--archive FILE]
#                                    write the plan; with --backlog it writes that
#                                    file (a copy) instead of this home's backlog
#   fm-jira-backlog.sh check         watcher check (below)
#
# DIR defaults to the newest export under data/jira-backlog/exports/.
#
# Exports: scripts have no Jira access, so firstmate exports through its tracker
# connector into data/jira-backlog/exports/<stamp>/: the search response pages
# unchanged (page-<n>.json, issues as {issues: {nodes: [...]}} or {issues: [...]})
# and, written last, manifest.json {"total": <the JQL's issue count>}. An export
# whose distinct issues differ from that total, or holding an issue outside the
# configured projects, is refused whole. The JQL takes every open issue, every
# epic, and issues resolved since 3 days before the day of the last apply (at most
# 30 days back, and 30 before the first apply), so a ticket closed on Jira reaches
# the backlog as closed even after missed nights.
#
# What apply writes, keyed on the Jira key, through tasks-axi:
#   - an open issue with no backlog item gets one whose id is the key, title the
#     summary, kind epic, story, or task from the Jira type, repo from repo_of,
#     placed in Queued; a closed parent of an open issue is added and closed;
#   - an issue cited in the title of exactly one open item, which cites no other
#     key, is linked: that item keeps its id, title, and kind and gains the
#     block below instead of a duplicate being created; when several open items
#     cite the key, or an open item cites several keys, the key is not imported:
#     the citing items are left as they are and listed as ambiguous, to resolve
#     by hand; an open issue cited only by Done items is not imported either and
#     is listed as done locally, open on Jira;
#   - an existing block whose Jira fields changed is rewritten; a key-id item
#     also follows the summary, and the type while its kind is epic, story, or
#     task (a ship or scout keeps its kind); a field edited here is kept (below);
#   - an issue closed on Jira closes its Queued, not held item; an In flight or
#     held one is only reported; a Done key-id item whose block recorded the issue
#     closed is reopened when Jira reopens it; any other Done item whose issue is
#     open on Jira is only reported.
# Nothing else in a body is touched, except that a parent, target, commitment,
# or labels line outside the block holding what the sync last wrote or what Jira
# holds (a dashboard save moves those lines out of the block unchanged) is
# dropped. The Jira fields live in one block at the end of the body, rewritten
# whole, so its key lines are the last and win; a field edited here (below) keeps
# its own line instead, and a field Jira leaves empty while an older line of its
# key stays above gets an empty key line so that older line does not win:
#   jira-sync: <KEY> · <type> · <status> · <aperto|chiuso> · <url>
#   parent: <parent item id>          (when Jira has a parent and an item stands
#                                      for it: its own, a linked one, or the single
#                                      item citing it; otherwise left out and the
#                                      child listed as ambiguous under the parent)
#   target: <Jira due date>           (when set)
#   commitment: data di scadenza su Jira   (when a target is set)
#   labels: <labels>
#   > <description, then acceptance criteria, quoted, each cut at 1500 characters>
#   jira-sync: fine <KEY>
# Notes, holds, decisions, and state firstmate keeps stay above the block.
#
# Edits made here win over Jira (the dashboard is where items are edited; Jira
# stays readable as an archive). data/jira-backlog/synced.json records, by key,
# what the sync last wrote: parent, target, commitment, labels, the quoted Jira
# text, and a key-id item's title. A field whose current value (the last line of
# its key in the body; the block's lines that are not key lines; the title)
# differs from that record and from Jira was edited here: apply leaves it as it
# is, keeps its line in the block if it stood there, leaves the record's value for
# it, and reports it as kept. Every other field follows Jira. A kept field equal
# to Jira again follows Jira from then on. Priority, repo, and holds are never written. Only a live apply writes the
# record. With no record for an item that already has a block (a missing
# synced.json: the first apply after the upgrade, or a deleted record) every field that differs from Jira is
# kept and reported as kept, so no edit is lost; a line a dashboard save moved out
# unchanged whose Jira value changed is kept too and shows in that list, to review
# once. Its record takes Jira's value, so from the next run it follows Jira again
# once Jira matches it. An unreadable record is refused.
#
# Write guarantees: every tasks-axi write runs on a private copy, which is then
# checked (no item lost or added beyond the plan, every planned body exact,
# every other body unchanged, no archive pruning) and swapped in with one rename,
# only if the live backlog did not change meanwhile (one retry, then refusal).
# A failure writes nothing. A live apply keeps the previous backlog in
# data/jira-backlog/backups/ (last 7).
#
# check is what a home registers as state/<name>.check.sh through
# bin/fm-check-register.sh:
#   FM_HOME=<home> exec <root>/bin/fm-jira-backlog.sh check
# Once a day from the configured hour it prints one line asking firstmate for an
# export; when a new complete export is present it applies it in the background
# and the next check prints one summary line, or nothing when nothing changed. A
# failed apply, a missing export 26 hours after the request, or an unreadable
# config prints one line, repeated at most once a day.
#
# config/jira-backlog.json:
#   projects   Jira project keys, e.g. ["GOP", "SW", "IN"] (required)
#   site       https:// address of the Jira site (required)
#   repo_of    {project key: backlog repo name}, optional
#   hour       local hour, 0 to 23, from which the daily export is asked (default 2)
#
# Environment: FM_HOME and the FM_*_OVERRIDE variables resolve the home as in the
# other bin/ scripts; FM_JIRA_BACKLOG_TASKS_AXI replaces the tasks-axi command.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "${1:-}" in
  -h|--help)
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
    exit 0
    ;;
esac
exec python3 -B "$SCRIPT_DIR/fm_jira_backlog.py" "$@"
