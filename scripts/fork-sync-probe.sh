#!/usr/bin/env bash
# fork-sync-probe — early conflict warning for the fork sync job.
#
# The sync can only FAIL on an upstream merge conflict; it never resolves one, so
# the whole cost of a conflict is the delay until a human sees it plus the delay
# until the next run confirms the fix. It used to be discovered at most once a day
# (measured 2026-12-15: the job was red for 6h20m before anyone looked).
#
# This asks the same question the sync asks — "would origin/main merge into
# fork/customizations conflict, and on which files?" — WITHOUT a merge, a
# worktree, a branch or a scratch clone: `git merge-tree` computes the tree in the
# object store. That makes it cheap enough to run hourly (~20s, nearly all of it
# the upstream fetch).
#
# Read-only with respect to the checkout: `git fetch` moves remote-tracking refs
# and FETCH_HEAD only. HEAD, the branch and the working tree are untouched, so this
# may run from cron on a host whose live checkout is a running interpreter.
#
# Alerting is state-change only (notify-state.sh): one notice when a conflict
# appears, one when it clears, one daily reminder while it stands. A probe that
# cannot run has its OWN key, so "could not check" is never reported as "clean".
#
# Exit: 0 clean, 3 conflict (the sync would fail), 2 could not probe.
#
# Roles: run on the LEADER host only — followers do not merge.

set -uo pipefail

HERMES_HOME_DIR="${HERMES_HOME:-$HOME/.hermes}"
LIVE="${HERMES_HOME_DIR}/hermes-agent"
NOTIFY="${FORK_SYNC_PROBE_NOTIFY:-${HERMES_HOME_DIR}/scripts/notify-state.sh}"
CONFLICT_KEY="fork-sync-conflict"
ERROR_KEY="fork-sync-probe"
TITLE="hermes fork-sync conflict watch"

notify() {  # notify <key> <ok|bad> <message...>
  local key="$1" state="$2"
  shift 2
  echo "fork-sync-probe[$key]: $*"
  [ -x "$NOTIFY" ] || return 0
  "$NOTIFY" --key "$key" --state "$state" --title "$TITLE" \
    --message "$*" --ok-message "$*" --sink ntfy --remind-every 24h
}

cant_probe() {  # cant_probe <reason...>
  notify "$ERROR_KEY" bad "$@"
  exit 2
}

cd "$LIVE" 2>/dev/null || cant_probe "no live checkout at $LIVE — not probing"

# A partial clone may fail a lazy fetch once and succeed on the retry — the sync
# script carries the same retry for the same measured reason.
fetch_refs() { git fetch --quiet --no-tags "$@" 2>/dev/null || git fetch --quiet --no-tags "$@"; }

# FORK_SYNC_PROBE_REFS="<ours> <theirs>" skips the fetch and evaluates those two
# refs instead, so both the clean and the conflicting path can be exercised on
# demand without waiting for upstream to break.
FORK=""
UPSTREAM=""
if [ -n "${FORK_SYNC_PROBE_REFS:-}" ]; then
  set -- $FORK_SYNC_PROBE_REFS
  FORK="$(git rev-parse --verify --quiet "$1" 2>/dev/null || true)"
  UPSTREAM="$(git rev-parse --verify --quiet "${2:-}" 2>/dev/null || true)"
else
  fetch_refs origin main || cant_probe "could not fetch upstream — not probing"
  fetch_refs fork customizations main || cant_probe "could not fetch the fork — not probing"
  FORK="$(git rev-parse --verify --quiet fork/customizations 2>/dev/null || true)"
  UPSTREAM="$(git rev-parse --verify --quiet origin/main 2>/dev/null || true)"
fi

{ [ -n "$FORK" ] && [ -n "$UPSTREAM" ]; } \
  || cant_probe "a ref to compare did not resolve (ours='${FORK:-none}' theirs='${UPSTREAM:-none}') — not probing"

BEHIND="$(git rev-list --count "$FORK..$UPSTREAM" 2>/dev/null || echo '?')"
CARRIED="$(git rev-list --count "$UPSTREAM..$FORK" 2>/dev/null || echo '?')"

ERR="$(mktemp "${TMPDIR:-/tmp}/fork-sync-probe.XXXXXX")" || ERR=/dev/null
# `merge-tree --name-only` writes: line 1 = the merged tree id, then the conflicted
# paths (only when it conflicts), then a blank line, then informational
# "Auto-merging …" chatter on STDOUT. The paths are everything between line 1 and
# the first blank line — parsing further picks the chatter up as filenames.
OUT="$(git merge-tree --write-tree --name-only "$FORK" "$UPSTREAM" 2>"$ERR")"
RC_PROBE=$?

if [ "$RC_PROBE" -eq 0 ]; then
  rm -f "$ERR"
  notify "$CONFLICT_KEY" ok "clean — upstream ${UPSTREAM:0:10} merges into ${FORK:0:10} (${BEHIND} commit(s) coming in, ${CARRIED} carried)"
  exit 0
fi

if [ "$RC_PROBE" -eq 1 ]; then
  FILES="$(printf '%s\n' "$OUT" | awk 'NR == 1 { next } /^$/ { exit } { print }' | tr '\n' ' ' | sed 's/ $//')"
  COUNT="$(printf '%s\n' "$FILES" | wc -w | tr -d ' ')"
  if [ "$COUNT" -eq 0 ]; then
    # "It conflicted" with nothing to show means the output shape changed or the
    # tree could not be written. Report inconclusive, never a nameless conflict.
    [ -s "$ERR" ] && sed 's/^/  /' "$ERR"
    rm -f "$ERR"
    cant_probe "merge-tree reported a conflict but named no files — probe inconclusive"
  fi
  rm -f "$ERR"
  SHOWN="$(printf '%s\n' "$FILES" | tr ' ' '\n' | head -4 | tr '\n' ' ' | sed 's/ $//')"
  [ "$COUNT" -gt 4 ] && SHOWN="$SHOWN (+$((COUNT - 4)) more)"
  notify "$CONFLICT_KEY" bad "CONFLICT on $COUNT file(s): $SHOWN — upstream ${UPSTREAM:0:10}, ${BEHIND} commit(s) unmerged. Reproduce with bash $HERMES_HOME_DIR/scripts/sync-hermes-fork.sh; resolve per skill hermes-fork-sync"
  exit 3
fi

# Anything but 0/1 is a fault: missing objects, a broken ref, a changed CLI.
[ -s "$ERR" ] && sed 's/^/  /' "$ERR"
rm -f "$ERR"
cant_probe "merge-tree failed (rc=$RC_PROBE) — probe inconclusive"
