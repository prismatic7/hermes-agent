#!/usr/bin/env bash
# sync-hermes-fork.sh
# Keep prismatic7/hermes-agent fork and the local live Hermes checkout in sync
# with upstream NousResearch/hermes-agent, WITHOUT ever mutating the live
# checkout from a background/cron process.
#
# ── ROLES ────────────────────────────────────────────────────────────────────
# Exactly ONE host is the merge authority. Every other host follows it.
#
#   leader   (sma)         merge upstream main into fork/customizations,
#                          push main + customizations, then fast-forward the
#                          live checkout to the result.
#   follower (horza, work) NO merge, NO push. Fetch the fork and fast-forward
#                          the live checkout to whatever the leader pushed.
#
# Why the split: all three hosts used to run the merge-and-push path, so the
# customizations branch was rewritten three times a night and each host raced
# the others on the push (the `push_fork` race tolerance below is a scar from
# that). A merge/rebase resolution is a single global decision — it belongs to
# one host. Followers only ever read.
#
# ── MERGE, NOT REBASE (2026-09-21) ───────────────────────────────────────────
# This script used to rebase fork/customizations onto upstream main. That
# strategy cannot win against a fast-moving upstream: a rebase replays every
# carried commit, so each upstream commit touching the same region produces a
# FRESH conflict, and the job that was green last night reddens tonight —
# forever. Observed upstream advance through five tips in ~40 minutes
# (297ebd506e -> 453b1dec2b -> 6ae1fab336 -> 1536e75bfe -> a23984887a) while
# the fork sat ~39-379 commits behind.
#
# A merge resolves the divergence ONCE. Later upstream commits that don't
# re-touch those regions merge cleanly, and history is never rewritten — so no
# force-push, and the live checkout advances by fast-forward instead of
# `reset --hard`. Merge commits in fork history are the intended cost.
#
# The role is NOT baked into this file. It is passed by the host-local wrapper
# in ~/.hermes/scripts/ ($FORK_SYNC_ROLE), because this file is version-
# controlled on `customizations` and so is replaced on every sync — anything
# hardcoded here propagates to every host. The wrapper is not in the repo and
# survives every sync.
#
#   leader   wrapper: exec .../sync-hermes-fork.sh                  # default
#   follower wrapper: exec .../sync-hermes-fork.sh --follower
#
# ── SCHEDULING ───────────────────────────────────────────────────────────────
# Daily, 30 minutes apart, leader first (upstream moves several hundred
# commits/day — a weekly cadence is orders of magnitude too slow):
#   sma    0 1 * * *   leader
#   horza 30 1 * * *   follower
#   work   0 2 * * *   follower
#
# ── OUTPUT CONTRACT ──────────────────────────────────────────────────────────
# The script logs verbosely to $LOG and emits ONE summary line to stdout, which
# is what a `no_agent` cron job delivers. Previously it redirected ALL of its
# own output into the log, so stdout was always empty, so the job was always
# recorded as "silent" — a successful run was indistinguishable from a run that
# never happened. fd 3 is captured before the redirect to fix that.
#
#   silent              = the script did not run at all
#   "fork-sync[..] ok"     = it ran and changed something
#   "fork-sync[..] no-op"  = it ran, nothing to do
#   "fork-sync[..] SKIPPED"= it ran but declined to touch a dirty checkout
#   non-zero exit       = it ran and failed (cron reports "script failed")
#
# Git layout (same on every host):
#   origin = NousResearch/hermes-agent (upstream, read-only)
#   fork   = prismatic7/hermes-agent    (our fork, writable)
#   customizations = our custom commits merged with upstream main
#
# Safety: never touches the live checkout's working tree when dirty; aborts on
# scratch-clone merge conflicts (leaving the fork untouched); never force-pushes
# and never force-resets a dirty live checkout.
# Dry-run: pass --dry-run to preview without making changes.

set -eo pipefail

HERMES_HOME="${HERMES_HOME:-$HOME/.hermes}"
HERMES_DIR="$HERMES_HOME/hermes-agent"
LOG="$HERMES_HOME/logs/fork-sync.log"
TIMESTAMP="$(date '+%Y-%m-%d %H:%M:%S')"
HOST_LABEL="${FORK_SYNC_LABEL:-$(hostname -s)}"

# Disk-backed scratch (NOT /tmp — that's tmpfs and dependency installs can
# ENOSPC it). Same location the agent's self-repo-guard suggests.
SCRATCH_ROOT="${HERMES_HOME}/scratch"
SCRATCH_CLONE="${SCRATCH_ROOT}/hermes-fork-sync"

DRY_RUN=false
# Role may come from the host-local wrapper's environment or from an explicit
# flag; the flag wins if both are present.
ROLE="${FORK_SYNC_ROLE:-leader}"
for arg in "$@"; do
  case "$arg" in
    --dry-run)  DRY_RUN=true ;;
    --follower) ROLE=follower ;;
    --leader)   ROLE=leader ;;
    *) echo "sync-hermes-fork.sh: unknown argument '$arg'" >&2; exit 2 ;;
  esac
done
case "$ROLE" in
  leader|follower) ;;
  *) echo "sync-hermes-fork.sh: invalid role '$ROLE' (want leader|follower)" >&2; exit 2 ;;
esac

mkdir -p "$(dirname "$LOG")" "$SCRATCH_ROOT"
# Capture the cron-visible stdout on fd 3 BEFORE redirecting everything into the
# log. emit() writes the same line to both: the log keeps full detail, fd 3 is
# the single line the scheduler delivers.
exec 3>&1
exec >> "$LOG" 2>&1

# emit <text> — one-line summary to the cron-visible stream AND the log.
emit() { printf '%s\n' "$*" >>"$LOG"; printf '%s\n' "$*" >&3; }

echo "=== $TIMESTAMP (role=$ROLE dry_run=$DRY_RUN host=$HOST_LABEL) ==="

fail() { echo "ERROR: $*"; emit "fork-sync[$HOST_LABEL/$ROLE] FAILED: $*"; exit 1; }

# ── Partial-clone pack markers (#124272) ─────────────────────────────────────
# A `--filter=tree:0` checkout legitimately lacks trees and blobs no checkout has
# needed yet, and git only knows they may be fetched on demand when the pack
# holding their neighbours carries a `.promisor` marker. An UNMARKED pack makes
# git believe its store is complete, so the local repack a fetch performs treats
# those absent objects as corruption and the fetch dies:
#
#   fatal: bad tree object <sha>
#   error: <url> did not send all necessary objects
#
# That is upstream #124272, and it is intermittent: it only fires when the
# negotiation/repack walks a region whose objects this checkout never fetched,
# which changes every sync. `scripts/install.sh` heals the same state for the
# installer and `hermes_cli/gitlock.py::mark_unmarked_packs_promisor` for
# `hermes update`; this live-checkout fetch was the site that never got it. On
# 2026-10-01 sma's checkout carried 6 unmarked packs and the daily sync failed
# with exactly those two lines — and the tree it named was PRESENT locally, which
# is what makes the unmarked pack the cause rather than a missing-object gap.
#
# Marking is idempotent, rewrites and deletes nothing, and is gated on the repo
# really being a partial clone so a full checkout (horza, work) is untouched.
# Do NOT instead pass `--filter=` to this fetch: `--filter` writes
# `remote.<name>.promisor`/`partialclonefilter`, so it silently CONVERTS a full
# clone into a partial one (measured, not assumed).
mark_unmarked_packs_promisor() {  # <repo>
  local repo="$1" pack marked=0
  if [ "$(git -C "$repo" config --bool --get remote.origin.promisor 2>/dev/null)" != "true" ] \
     && [ -z "$(git -C "$repo" config --get remote.origin.partialclonefilter 2>/dev/null)" ]; then
    return 0
  fi
  for pack in "$repo"/.git/objects/pack/pack-*.pack; do
    [ -f "$pack" ] || continue
    if [ ! -e "${pack%.pack}.promisor" ]; then
      if : > "${pack%.pack}.promisor" 2>/dev/null; then
        marked=$((marked + 1))
      else
        echo "  WARNING: could not mark $pack as a partial-clone pack"
      fi
    fi
  done
  [ "$marked" -gt 0 ] && echo "  marked $marked unmarked pack(s) as partial-clone packs (#124272)"
  return 0
}

# fetch_live <repo> <fetch args...> — heal the unmarked-pack state, then fetch;
# on failure NAME the #124272 shape rather than reporting a bare "did not send
# all necessary objects", which reads like a broken remote and was mis-diagnosed
# as a fetch-negotiation bug.
fetch_live() {  # <repo> <fetch args...>
  local repo="$1"; shift
  mark_unmarked_packs_promisor "$repo"
  local err
  if err="$(git -C "$repo" fetch "$@" 2>&1)"; then
    [ -n "$err" ] && printf '%s\n' "$err"
    return 0
  fi
  printf '%s\n' "$err"
  case "$err" in
    *"did not send all necessary objects"*|*"bad tree object"*)
      fail "fetch failed — partial checkout still has unmarked packs (#124272); re-run, and if it repeats mark them by hand: for p in $repo/.git/objects/pack/pack-*.pack; do [ -e \"\${p%.pack}.promisor\" ] || : > \"\${p%.pack}.promisor\"; done" ;;
  esac
  return 1
}

# ── clear_stale_live_lock ─────────────────────────────────────────────────────
# `git merge --ff-only` must write the index, so an orphaned .git/index.lock
# makes it fail with "File exists" — and until 2026-10-01 this script reported
# that failure as "fast-forward not possible (local commits on this host?)", a
# guess that sends the reader after a divergence that was never there. Observed
# twice (2026-09-26 and 2026-10-01), each time stalling the live checkout on
# stale code until someone read the log by hand.
#
# hermes_cli/gitlock.py::clear_stale_git_locks already does this correctly, but
# it is wired only into the `hermes update` paths — so fork-sync, the one writer
# that moves this checkout nightly, could not clear its own blocker. Rather than
# re-implement the sweep in bash (drift risk), invoke that Python directly: one
# definition of "stale", already tested.
#
# Contract (mirrors _sweep_stale): remove ONLY when the lock is older than the
# age floor AND no git process is running. Anything else — a fresh lock, a live
# git, a failure to reach Python — leaves the lock alone and returns 0. This is
# a courtesy cleanup; it must never turn a slow-but-healthy sync into a failure.
clear_stale_live_lock() {  # <repo>
  local repo="$1"
  [ -f "$repo/.git/index.lock" ] || return 0

  local py; py="$(command -v python3 || true)"
  [ -n "$py" ] || py="/usr/bin/python3"

  local out
  if ! out="$("$py" - "$repo" "$HERMES_DIR" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[2])          # keep the vendored module importable
from pathlib import Path
try:
    from hermes_cli.gitlock import clear_stale_git_locks
except Exception as exc:                  # never break a sync over cleanup
    print(f"lock-helper unavailable: {exc.__class__.__name__}: {exc}")
    raise SystemExit(0)
removed = clear_stale_git_locks(Path(sys.argv[1]))
print(("removed:" + ",".join(removed)) if removed else "kept")
PY
)"; then
    echo "  NOTE: stale-lock check could not run; leaving the lock untouched."
    return 0
  fi

  case "$out" in
    removed:*) echo "  cleared stale git lock(s): ${out#removed:} — an orphaned lock previously failed this step with a misleading reason." ;;
  esac
  return 0
}

# ── Post-sync install reconcile ──────────────────────────────────────────────
# This script moves the live checkout; it does NOT make the venv match it. Two
# incidents in two days came from exactly that gap (see
# scripts/reconcile-hermes-fork-install.sh for the full account): a new
# top-level package landed with no editable-finder entry -> gateway
# crash-looped on the next restart, and dependencies added between revisions
# were silently skipped by the `--no-deps` repair.
#
# It runs in the SAME run that moved the checkout, deliberately: the dangerous
# window is between "files changed on disk" and "the venv agrees", and a
# gateway restart inside that window is what turns a latent gap into an outage.
# A separate follow-up job 30 minutes later would re-open it.
#
# LIVE_CHANGED tells the reconciler the checkout actually moved. When it did
# not, the reconciler still audits (cheap, read-only) — that is how a
# half-completed earlier run converges instead of wedging. It mutates only when
# the audit is dirty.
LIVE_CHANGED=false
RECONCILE_NOTE=""
reconcile_install() {
  local script="$HERMES_DIR/scripts/reconcile-hermes-fork-install.sh"
  if [ ! -x "$script" ]; then
    echo "WARNING: $script is missing or not executable — install reconcile skipped."
    RECONCILE_NOTE="; install reconcile SKIPPED (helper missing)"
    return 0
  fi
  local args=(--quiet)
  if $LIVE_CHANGED; then args+=(--sync-changed); fi
  if $DRY_RUN; then args+=(--dry-run); fi
  local out rc=0
  out="$("$script" "${args[@]}" 2>&1)" || rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out"; fi
  if [ "$rc" -eq 0 ]; then
    RECONCILE_NOTE="; install reconcile OK"
  else
    RECONCILE_NOTE="; install reconcile FAILED (rc=$rc)"
  fi
  return "$rc"
}

# finish <summary-text> — the single terminal act of every branch: reconcile the
# install, emit the ONE delivered line (with the reconcile outcome appended),
# and exit. A non-zero reconcile fails the run, because a venv that does not
# match its checkout is exactly the state this guards against.
finish() {
  # finish <summary line> [exit code]
  #
  # The optional exit code is how a SKIP becomes a FAILED run. A follower that
  # declines to touch the checkout used to exit 0, so cron recorded "ok" every
  # night while the host sat thousands of commits behind — work drifted 9641
  # commits over 18 days that way, with a green job the whole time. A skip means
  # the sync did not do its job, so it must not report success.
  local rc=0
  reconcile_install || rc=$?
  emit "$1$RECONCILE_NOTE"
  if [ "${2:-0}" -ne 0 ]; then
    rc="$2"
  fi
  exit "$rc"
}

push_fork() {  # push_fork <refspec> <label> [mirror]
               # Two kinds of destination, two different rules:
               #
               #   fork/main  — a MIRROR of upstream. Its entire purpose is to
               #     equal origin/main, so it is BY DESIGN rewritten every run.
               #     A plain push cannot move it backwards, so the moment
               #     anything lands on fork/main that upstream lacks (a hand-made
               #     commit, a merge from the GitHub UI) the nightly sync dies and
               #     stays dead until a human looks. Measured 2026-10-04: exactly
               #     that — one direct commit to fork/main wedged the job for days.
               #     => --force-with-lease, which is safe here: it refuses if the
               #     remote moved for a reason we did not see, and otherwise makes
               #     the mirror exact. The mirror is the one ref where a force is
               #     the CORRECT operation, not a risk.
               #
               #   fork/customizations — the merge result. This one is never
               #     rewritten, so a plain push is right. A rejection means either
               #     a benign same-content race (tolerated below) or something
               #     genuinely needing a human — never a routine rewrite.
  local refspec="$1" label="$2" mode="${3:-}"
  if [ "$mode" = "mirror" ]; then
    local branch expect
    branch="${refspec##*:}"
    expect="$(git -C "$SCRATCH_CLONE" rev-parse --verify --quiet "refs/remotes/fork/$branch" 2>/dev/null || true)"
    if [ -n "$expect" ]; then
      if git -C "$SCRATCH_CLONE" push --quiet --force-with-lease="$branch:$expect" fork "$refspec" 2>&1; then
        echo "  $label <- mirrored onto origin/main's tip (force-with-lease from $expect)"
        return 0
      fi
    elif git -C "$SCRATCH_CLONE" push --quiet fork "$refspec" 2>&1; then
      echo "  $label <- pushed (no prior remote ref)"
      return 0
    fi
  elif git -C "$SCRATCH_CLONE" push --quiet fork "$refspec" 2>&1; then
    echo "  $label <- pushed"
    return 0
  fi
  echo "  push to $label rejected — re-fetching to check for a race ..."
  git -C "$SCRATCH_CLONE" fetch --quiet fork customizations main 2>&1 || fail "re-fetch fork failed"
  local remote_ref local_ref
  case "$refspec" in
    "origin/main:main")    remote_ref="fork/main";           local_ref="origin/main" ;;
    "HEAD:customizations") remote_ref="fork/customizations"; local_ref="HEAD" ;;
    *) fail "push_fork: unknown refspec $refspec" ;;
  esac
  if [ "$(git -C "$SCRATCH_CLONE" rev-parse "$remote_ref^{tree}")" = "$(git -C "$SCRATCH_CLONE" rev-parse "$local_ref^{tree}")" ]; then
    echo "  remote $label already carries the identical tree (another host won the race) — continuing"
    return 0
  fi
  fail "push to $label rejected and remote differs — resolve manually"
}

# merge_upstream — merge origin/main into the scratch clone, classifying the
# failure honestly. Sets MERGE_ERR and CONFLICTED on failure; returns 1.
#
# Why this is a function and not an inline `if`: the old inline version had
# three bugs that together produced a FALSE "merge conflict" report — the same
# family as the ff-only and plugin-update failures (an invented reason over a
# path nobody checked):
#
#   1. `CONFLICTED` was read AFTER `merge --abort`. Abort clears the unmerged
#      index entries, so the list was ALWAYS empty — the message could never
#      name a file, even for a genuine conflict.
#   2. Only `unable to read sha1 file` was treated as an infrastructure fault.
#      A partial clone also fails as `did not send all necessary objects` or
#      `bad tree object`, and both fell through to "merge conflict".
#   3. A stale `index.lock` makes the merge die with `fatal: Unable to write
#      index` (measured: rc=128). That is recoverable, not a human problem, and
#      it was also reported as a conflict. Now: clear it and retry once.
#
# Rule: never discard a failure's evidence, and never name a cause the code did
# not verify.
merge_upstream() {
  MERGE_ERR=""
  CONFLICTED=""
  local err
  if err="$(git -C "$SCRATCH_CLONE" merge --no-edit --quiet origin/main 2>&1)"; then
    return 0
  fi
  # Stale lock in the scratch clone — recoverable, retry once.
  case "$err" in
    *"Unable to create"*"index.lock"*|*"Unable to write index"*)
      echo "  merge hit a stale index.lock in the scratch clone — clearing and retrying once"
      rm -f "$SCRATCH_CLONE/.git/index.lock"
      git -C "$SCRATCH_CLONE" merge --abort 2>/dev/null || true
      if err="$(git -C "$SCRATCH_CLONE" merge --no-edit --quiet origin/main 2>&1)"; then
        echo "  retry succeeded"
        return 0
      fi
      ;;
    # Partial clone could not lazily fetch an object it needs. The first attempt still
    # populates part of the store, so a second attempt frequently finds everything it
    # needs without fetching again (measured 2026-10-07: attempt 1 rc=128, attempt 2 rc=0
    # with no config change). Retry once, and fetch the named object directly if we can.
    *"from promisor remote"*|*"upload-pack: not our ref"*)
      echo "  merge could not lazily fetch an object (partial clone) — retrying once"
      # Pull the object the failure named straight from a remote that has it.
      for _sha in $(printf '%s\n' "$err" | grep -oE '\b[0-9a-f]{40}\b' | sort -u); do
        git -C "$SCRATCH_CLONE" fetch --quiet origin "$_sha" 2>/dev/null \
          || git -C "$SCRATCH_CLONE" fetch --quiet fork "$_sha" 2>/dev/null || true
      done
      git -C "$SCRATCH_CLONE" merge --abort 2>/dev/null || true
      if err="$(git -C "$SCRATCH_CLONE" merge --no-edit --quiet origin/main 2>&1)"; then
        echo "  retry succeeded"
        return 0
      fi
      echo "  retry failed too — treating as a real failure"
      ;;
  esac
  MERGE_ERR="$err"
  # Read the conflict list BEFORE aborting — abort clears it (bug 1).
  CONFLICTED="$(git -C "$SCRATCH_CLONE" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ')"
  # Leave the scratch clone clean; never push a half-merged tree.
  git -C "$SCRATCH_CLONE" merge --abort 2>/dev/null || true
  return 1
}

# ── 1. Pre-flight: live checkout exists, is clean, and is on customizations ──
[ -d "$HERMES_DIR/.git" ] || fail "$HERMES_DIR is not a git repository"
LIVE_BRANCH="$(git -C "$HERMES_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)"
[ "$LIVE_BRANCH" != "HEAD" ] || fail "live checkout is on detached HEAD"
echo "Live checkout: branch='$LIVE_BRANCH'"

# Heal unmarked partial-clone packs BEFORE anything is cloned from or fetched into
# this checkout. The scratch clone below is a LOCAL clone of this path, so it
# hardlinks these same packs and inherits the unmarked state; marking here is
# what keeps the merge safe too. No-op on a full checkout (see the helper).
mark_unmarked_packs_promisor "$HERMES_DIR"

# The live tree must be clean before we consider moving it. Note we do NOT
# reset it here if it's dirty — we just won't touch it.
LIVE_DIRTY=false
if [ -n "$(git -C "$HERMES_DIR" status --porcelain)" ]; then
  LIVE_DIRTY=true
  echo "WARNING: live checkout has uncommitted changes — will not update it (leaving as-is)."
  git -C "$HERMES_DIR" status --porcelain | head -20
fi

# ════════════════════════════════════════════════════════════════════════════
# FOLLOWER PATH — read-only. Fetch the fork, fast-forward the live checkout.
# No scratch clone, no merge, no push.
# ════════════════════════════════════════════════════════════════════════════
if [ "$ROLE" = "follower" ]; then
  echo ""
  echo "Follower mode: pulling fork/customizations (no merge, no push)."

  if $DRY_RUN; then
    echo "  [DRY RUN] would fetch fork customizations and fast-forward the live checkout"
    echo "=== done (dry run) ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] DRY RUN: would pull fork/customizations"
  fi

  fetch_live "$HERMES_DIR" --quiet fork customizations || fail "fetch fork failed"
  TARGET_SHA="$(git -C "$HERMES_DIR" rev-parse fork/customizations)"
  LIVE_SHA="$(git -C "$HERMES_DIR" rev-parse HEAD)"
  echo "  fork/customizations: $(git -C "$HERMES_DIR" rev-parse --short "$TARGET_SHA")"
  echo "  live checkout:       $(git -C "$HERMES_DIR" rev-parse --short "$LIVE_SHA")"

  if [ "$LIVE_SHA" = "$TARGET_SHA" ]; then
    echo "  already current — nothing to do."
    echo "=== done (no update needed) ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] no-op: already at $(git -C "$HERMES_DIR" rev-parse --short "$TARGET_SHA")"
  fi

  if [ "$LIVE_DIRTY" = "true" ]; then
    echo "  SKIP: live checkout is dirty — not touching it."
    echo "  Manual: cd $HERMES_DIR && git stash && git fetch fork customizations && git merge --ff-only fork/customizations && git stash pop"
    echo "=== done (skipped) ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] SKIPPED: live checkout dirty (fork tip $(git -C "$HERMES_DIR" rev-parse --short "$TARGET_SHA"))" 3
  fi

  if [ "$LIVE_BRANCH" != "customizations" ]; then
    echo "  SKIP: live checkout is on '$LIVE_BRANCH', not 'customizations' — not switching branches from cron."
    echo "  Manual: cd $HERMES_DIR && git fetch fork customizations && git checkout customizations && git merge --ff-only fork/customizations"
    echo "=== done (skipped) ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] SKIPPED: on branch '$LIVE_BRANCH' (fork tip $(git -C "$HERMES_DIR" rev-parse --short "$TARGET_SHA"))" 3
  fi

  # The leader normally MERGES upstream into customizations, so fork history is
  # appended to and the live checkout moves forward by fast-forward.
  #
  # A `reset --hard` fallback used to sit here and was REMOVED (2026-09-30): it
  # discarded local commits, and it reported the discarded count only AFTER
  # discarding them. That is how a live checkout's committed work disappears —
  # on sma, `56dc2b79bb`'s members_stamp fix was lost to a reset and the whole
  # fleet silently served without it. This checkout may be a deployment mirror,
  # but a commit in it is still work: refuse, print exactly what is at stake, and
  # let a human push it to the fork (the canonical branch) first.
  LIVE_AHEAD="$(git -C "$HERMES_DIR" rev-list --count fork/customizations..HEAD 2>/dev/null || echo '?')"
  clear_stale_live_lock "$HERMES_DIR"
  if FF_ERR_F="$(git -C "$HERMES_DIR" merge --ff-only --quiet fork/customizations 2>&1)"; then
    LIVE_CHANGED=true
    echo "  live checkout fast-forwarded -> $(git -C "$HERMES_DIR" rev-parse --short HEAD)"
    echo "  NOTE: restart Hermes for the updated code to load."
    echo ""
    echo "=== Sync complete (follower) ==="
    echo "=== done ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] ok: customizations $(git -C "$HERMES_DIR" rev-parse --short "$LIVE_SHA") -> $(git -C "$HERMES_DIR" rev-parse --short HEAD)"
  else
    # Never reset. Report and leave the tree exactly as it is.
    [ -n "$FF_ERR_F" ] && printf '%s\n' "$FF_ERR_F" | sed 's/^/    git: /'
    echo "  SKIP: live checkout does not descend from fork/customizations."
    echo "        local commits ahead of the fork: $LIVE_AHEAD"
    git -C "$HERMES_DIR" log --oneline fork/customizations..HEAD 2>/dev/null | sed 's/^/          /'
    echo "  Manual: cd $HERMES_DIR && git push fork HEAD:customizations"
    echo "          (then let the next sync fast-forward, or: git reset --hard fork/customizations)"
    echo "=== done (skipped: would have discarded $LIVE_AHEAD local commit(s)) ==="
    finish "fork-sync[$HOST_LABEL/$ROLE] SKIPPED: live checkout has $LIVE_AHEAD local commit(s) not on the fork — push them, not reset" 3
  fi
fi

# ════════════════════════════════════════════════════════════════════════════
# LEADER PATH — the merge authority. Everything below may mutate the fork.
# ════════════════════════════════════════════════════════════════════════════

# ── 2. (Re)build the scratch clone ──
# Recreate it each run so a partial/aborted prior run can't poison the next.
# The clone itself is a harmless shared clone (no push, never the live tree),
# so it runs even in dry-run — it's what lets us report the real fork state.
#
# The reset must be UNCONDITIONAL and VERIFIED. A bare `rm -rf` can fail partway
# (observed 2026-09-26: "Directory not empty" on hermes_cli/__pycache__ while
# another process had the tree open), leaving a directory with no .git. The old
# guard only cleaned up when .git existed, so the survivor skipped the rm and
# then every subsequent `git clone` died with "destination path already exists
# and is not an empty directory" — one interrupted run wedged the job until a
# human cleared it by hand.
echo ""
echo "Preparing scratch clone at $SCRATCH_CLONE ..."
if [ -e "$SCRATCH_CLONE" ]; then
  rm -rf "$SCRATCH_CLONE" 2>/dev/null || true
  # Retry once: a concurrent writer can recreate paths mid-walk.
  if [ -e "$SCRATCH_CLONE" ]; then
    echo "  (scratch clone survived the first rm — retrying)"
    sleep 2
    rm -rf "$SCRATCH_CLONE" 2>/dev/null || true
  fi
  if [ -e "$SCRATCH_CLONE" ]; then
    fail "cannot clear the scratch clone at $SCRATCH_CLONE — remove it manually and re-run"
  fi
fi
# Clone from the live checkout for speed (shared clone — no re-download), but
# the live checkout's origin points at its own stale refs. Point this clone's
# origin at the REAL upstream GitHub URL so the merge targets true latest.
git clone --quiet --no-checkout --origin origin "$HERMES_DIR" "$SCRATCH_CLONE" 2>&1 \
  || fail "scratch clone failed"
git -C "$SCRATCH_CLONE" remote set-url origin "git@github.com:NousResearch/hermes-agent.git"
git -C "$SCRATCH_CLONE" remote add fork git@github.com:prismatic7/hermes-agent.git

# ── Partial-clone inheritance ───────────────────────────────────────────────
# `git clone <local path>` does NOT carry the source's partial-clone settings:
# the clone lands with repositoryformatversion=0 and no `remote.origin.promisor`,
# so git believes it has a COMPLETE object store when it does not. The live
# checkout on a host installed by scripts/install.sh is a TREELESS partial clone
# (`--filter=tree:0`, promisor=true) — trees and blobs are fetched on demand, so
# its store legitimately lacks objects no checkout has needed yet.
#
# A plain clone of that store inherits exactly those holes, with no way to fill
# them. The merge then dies as:
#   error: unable to read sha1 file of <path> (...)      [~40 of them]
#   Merge with strategy ort failed.
# which the failure handler below MISREADS as a content conflict, sending a human
# to resolve a conflict that does not exist (2026-09-26 sma, twice).
#
# Fix: when the source is a partial clone, mark the scratch clone a promisor
# clone of origin so it can lazily fetch what it lacks. Gated on the source, so
# a full clone (horza, work) is untouched and gains no network dependency.
LIVE_FILTER="$(git -C "$HERMES_DIR" config --get remote.origin.partialclonefilter || true)"
if [ "$(git -C "$HERMES_DIR" config --get remote.origin.promisor || true)" = "true" ] \
   || [ -n "$LIVE_FILTER" ]; then
  echo "  (live checkout is a partial clone — scratch clone inherits lazy fetching)"
  # extensions.partialclone must be set with (or before) repositoryformatversion=1.
  git -C "$SCRATCH_CLONE" config extensions.partialclone origin
  git -C "$SCRATCH_CLONE" config core.repositoryformatversion 1
  git -C "$SCRATCH_CLONE" config remote.origin.promisor true
  git -C "$SCRATCH_CLONE" config remote.origin.partialclonefilter "${LIVE_FILTER:-tree:0}"

  # The FORK is a promisor remote too, and the merge cannot succeed without it.
  #
  # This merge combines origin/main (upstream) with the fork branch. Blobs that exist
  # ONLY on the fork side — anything a carried commit touched that upstream has since
  # rewritten or deleted — are absent from the scratch store, because the clone was
  # taken from the live checkout and the live checkout has never checked them out.
  # `git merge` then needs them to compute the result and asks the promisor:
  #
  #   fatal: remote error: upload-pack: not our ref <sha>
  #   fatal: could not fetch <sha> from promisor remote
  #
  # and dies with rc=128 and an EMPTY conflict list. The failure handler reads an empty
  # conflict list as "not a content conflict" and reports exactly that — which is true
  # but useless, because it is a missing-object failure, not a conflict at all.
  #
  # Upstream alone cannot serve those blobs (they are fork-only), so declaring only
  # origin a promisor leaves them unfetchable. A retry sometimes wins — the first
  # attempt populates enough of the store that the second finds what it needs — which
  # is why this surfaced as an intermittent failure rather than a hard one.
  #
  # sma's live checkout already carries remote.fork.promisor=true (blob:none); copy
  # that intent here so the scratch clone can fetch fork-side blobs on demand.
  if [ "$(git -C "$HERMES_DIR" config --get remote.fork.promisor || true)" = "true" ]; then
    git -C "$SCRATCH_CLONE" config remote.fork.promisor true
    git -C "$SCRATCH_CLONE" config remote.fork.partialclonefilter \
      "$(git -C "$HERMES_DIR" config --get remote.fork.partialclonefilter || echo blob:none)"
    echo "  (fork is a promisor remote — scratch clone can fetch fork-side blobs on demand)"
  fi
fi

# Upstream violates its own .gitattributes: it declares `*.yaml text eol=lf`,
# but the committed blob for plugin-catalog/intelligent-tool-break.yaml still
# carries CRLF. Checking it out therefore dirties the worktree on every run and
# aborts the sync with "local changes would be overwritten by merge" — no
# CONFLICT line, nothing in --diff-filter=U, which makes it look like a phantom.
# A local (uncommitted) attributes override disables EOL conversion for that
# path only, so the worktree matches the blob byte-for-byte and stays clean.
printf '%s\n' "plugin-catalog/intelligent-tool-break.yaml -text" \
  >> "$SCRATCH_CLONE/.git/info/attributes"

# ── 3. Fetch upstream + fork refs (read-only — always runs) ──
echo ""
echo "Fetching upstream (origin) and fork ..."
git -C "$SCRATCH_CLONE" fetch --quiet origin main 2>&1 || fail "fetch origin failed"
git -C "$SCRATCH_CLONE" fetch --quiet fork main customizations 2>&1 || fail "fetch fork failed"
UPSTREAM_SHA="$(git -C "$SCRATCH_CLONE" rev-parse origin/main)"
FORK_CUSTOM_SHA="$(git -C "$SCRATCH_CLONE" rev-parse fork/customizations)"

# ── 4. Merge upstream into the fork's customizations (scratch clone) ──
# The fork's customizations branch is the source of truth (the leader may hold
# local tweaks; the fork is authoritative). We merge the fresh origin/main into
# fork/customizations here — never in the live tree.
#
# Why merge, not rebase: upstream moves several times an hour. A rebase replays
# every carried commit and hits a fresh conflict each time upstream touches the
# same region, so a nightly rebase job that is green today reddens tonight —
# repeatedly, forever. A merge resolves the divergence ONCE; later upstream
# commits that don't re-touch those regions merge cleanly. Merge also does not
# rewrite fork history, so no force-push is needed.
echo ""
echo "Merging origin/main into fork/customizations ..."
echo "  upstream tip:        $(git -C "$SCRATCH_CLONE" rev-parse --short origin/main)"
echo "  fork customizations: $(git -C "$SCRATCH_CLONE" rev-parse --short fork/customizations)"
echo "  fork carried:        $(git -C "$SCRATCH_CLONE" rev-list --count origin/main..fork/customizations) commit(s)"

# The scratch clone starts at the live checkout's own local state (which may be
# diverged on this host), so first reset the scratch branch to exactly
# fork/customizations. This makes the merge correct no matter what local
# tweaks this particular machine holds.
git -C "$SCRATCH_CLONE" checkout --quiet -B customizations fork/customizations
# The scratch clone is disposable, so force a pristine tree — shared-clone
# artifacts (e.g. machine-specific tracked symlinks like contributors/emails/)
# can otherwise leave the tree "dirty" and block the merge.
git -C "$SCRATCH_CLONE" reset --hard --quiet HEAD
git -C "$SCRATCH_CLONE" clean -fd --quiet

# ── Carry the LIVE checkout's local-only commits before anything else runs ──
# This is the narrowest window in the whole job: the checkout is checked for
# cleanliness at the top of the run, but an agent session working in it can
# commit at any moment after. Its commit then lives ONLY there, and the fork —
# the canonical branch every host deploys from — has never seen it. Merging it
# in NOW, on the branch about to be pushed, means the work reaches the fork
# whether or not the live-update step can move the checkout this run.
#
# Fails the run on a conflict: a half-carried branch must never be pushed.
LIVE_CARRIED=0
PRESERVE="$SCRATCH_CLONE/scripts/fork-sync-preserve-live-commits.sh"
if [ -f "$PRESERVE" ]; then
  if PRESERVE_OUT="$("$PRESERVE" "$SCRATCH_CLONE" "$HERMES_DIR" 2>&1)"; then
    printf '%s\n' "$PRESERVE_OUT"
    case "$PRESERVE_OUT" in *"nothing to carry"*) ;; *) LIVE_CARRIED=1 ;; esac
  else
    printf '%s\n' "$PRESERVE_OUT"
    fail "could not carry the live checkout's local commits — resolve by hand, then re-run"
  fi
else
  echo "  (preserve-live-commits script absent — live-only commits will NOT reach the fork)"
fi

# macOS case-insensitive-filesystem workaround: upstream used to track two
# contributors/emails/ files that differ only by case
# (agent@Agents-Mac-mini.local / agent@agents-Mac-mini.local). They collide on
# macOS, so the tree can never be clean while both are in the index.
#   - If upstream STILL tracks them: mark both skip-worktree so git ignores
#     the phantom diff.
#   - If upstream REMOVED them (2026-08+): skip-worktree would block the
#     merge ("local changes would be overwritten" — the target deletes the
#     files). Instead drop them from the fork's customizations entirely
#     (index + disk + removal commit) so the merge of origin/main can
#     proceed. The removal commit reconciles cleanly (carried commits don't
#     touch these files) and permanently fixes the fork.
if [[ "$(uname -s)" == "Darwin" ]]; then
  if git -C "$SCRATCH_CLONE" cat-file -e "origin/main:contributors/emails/agent@Agents-Mac-mini.local" 2>/dev/null \
     && git -C "$SCRATCH_CLONE" cat-file -e "origin/main:contributors/emails/agent@agents-Mac-mini.local" 2>/dev/null; then
    git -C "$SCRATCH_CLONE" update-index --skip-worktree \
      "contributors/emails/agent@Agents-Mac-mini.local" \
      "contributors/emails/agent@agents-Mac-mini.local" 2>/dev/null || true
  else
    echo "  (upstream no longer tracks the case-colliding email files — removing them from fork customizations)"
    git -C "$SCRATCH_CLONE" rm --cached --ignore-unmatch --quiet \
      "contributors/emails/agent@Agents-Mac-mini.local" \
      "contributors/emails/agent@agents-Mac-mini.local" 2>/dev/null || true
    rm -f "$SCRATCH_CLONE/contributors/emails/agent@Agents-Mac-mini.local" \
          "$SCRATCH_CLONE/contributors/emails/agent@agents-Mac-mini.local"
    git -C "$SCRATCH_CLONE" commit --quiet -m "chore: drop stale case-colliding email files (removed upstream)" 2>/dev/null || true
  fi
fi
if $DRY_RUN; then
  echo "  [DRY RUN] would merge origin/main into customizations"
else
  if ! merge_upstream; then
    # Classify from MERGE_ERR, which merge_upstream captured. The previous
    # version deleted its error file before building this message, so git's real
    # reason was destroyed exactly when it was needed: on 2026-10-05 the job
    # reported "merge conflict" and re-reading the log could not show why,
    # because the evidence had already been unlinked.
    case "$MERGE_ERR" in
      *"unable to read sha1 file"*|*"did not send all necessary objects"*|*"bad tree object"*)
        fail "scratch clone could not READ upstream objects (partial-clone source) — the merge is UNVERIFIED, not conflicting, so do not go looking for a conflict. Re-run; if it repeats, re-clone the live checkout. git said: $(printf '%s' "$MERGE_ERR" | tr '\n' ' ' | cut -c1-240)"
        ;;
    esac
    if [ -z "$CONFLICTED" ]; then
      # No unmerged entries => NOT a content conflict. Say what actually
      # happened instead of naming a cause the code never verified.
      fail "merge of upstream $(git -C "$SCRATCH_CLONE" rev-parse --short origin/main) failed, but NO files are in conflict — this is not a content conflict. git said: $(printf '%s' "$MERGE_ERR" | tr '\n' ' ' | cut -c1-240)"
    fi
    fail "merge conflict with upstream $(git -C "$SCRATCH_CLONE" rev-parse --short origin/main) on: ${CONFLICTED} — resolve manually, then re-run"
  fi
  echo "  merged -> $(git -C "$SCRATCH_CLONE" rev-parse --short HEAD)"
  # A merge resolves each conflict once, but a clean-looking result can still
  # DISCARD our side of a file. That is how `56dc2b79bb`'s members_stamp guard
  # vanished on 2026-09-30 while its test kept passing: the fork and upstream
  # both lacked the fix, so nothing failed and the bug came back. Report, never
  # fail — upstream implementing the same behaviour its own way is the CORRECT
  # resolution, and only a human can tell that from a real loss.
  LOSS_CHECK="$SCRATCH_CLONE/scripts/fork-sync-custom-loss-check.py"
  if [ -f "$LOSS_CHECK" ]; then
    # Resolve an interpreter by absolute path: cron's PATH carries neither
    # Homebrew nor ~/.local/bin.
    LOSS_PY="$(command -v python3 || true)"
    [ -n "$LOSS_PY" ] || LOSS_PY="/usr/bin/python3"
    if git -C "$SCRATCH_CLONE" show HEAD:scripts/fork-sync-custom-loss-check.py > "$SCRATCH_CLONE/.loss-check.py" 2>/dev/null; then
      ( cd "$SCRATCH_CLONE" && "$LOSS_PY" .loss-check.py 2>&1 | sed 's/^/  /' ) \
        || echo "  (custom-loss check could not run)"
    else
      echo "  (custom-loss check unavailable)"
    fi
    rm -f "$SCRATCH_CLONE/.loss-check.py"
  fi
fi

NEW_CUSTOM_SHA="$(git -C "$SCRATCH_CLONE" rev-parse HEAD)"

# Nothing to push when upstream is already merged into the carried set and the
# branch is unchanged. (With a merge workflow, "up to date" means upstream is
# already an ancestor — not that the two SHAs are equal.)
#
# NOTE: this only SKIPS the push. It deliberately does NOT finish/exit here.
# It used to, and that stranded the live checkout: on 2026-10-05 the checkout sat
# 297 commits behind a fork that was already current, and the job reported a
# cheerful "no-op" every night while the running code stayed stale — because the
# exit preceded the live-checkout update in section 6. An early exit must never
# skip a step that has nothing to do with what was skipped.
NO_PUSH=false
if git -C "$SCRATCH_CLONE" merge-base --is-ancestor origin/main customizations 2>/dev/null \
   && [ "$FORK_CUSTOM_SHA" = "$NEW_CUSTOM_SHA" ]; then
  NO_PUSH=true
  echo ""
  echo "Already up to date (no upstream changes, carried set unchanged) — customizations push skipped."
fi

# ── 5. Update fork main + push customizations ──
echo ""
echo "Syncing fork ..."
if $NO_PUSH; then
  # The customizations push is skipped, but the fork/main MIRROR is a separate
  # question: it wants to equal origin/main, which this run may well have moved
  # even when the merge produced nothing new to push. Gating the mirror on
  # NO_PUSH left fork/main parked on a previous upstream tip for ever after a
  # hand-pushed resolution (the documented conflict flow pushes customizations by
  # hand, so the next run always has "nothing new to push"): measured
  # 2026-12-15 — fork/main sat on 0b5cb5d963 while upstream was f0561fc030.
  FORK_MAIN_SHA="$(git -C "$SCRATCH_CLONE" rev-parse --verify --quiet refs/remotes/fork/main 2>/dev/null || true)"
  if [ "$FORK_MAIN_SHA" = "$UPSTREAM_SHA" ]; then
    echo "  skipped — nothing new to push."
  elif $DRY_RUN; then
    echo "  [DRY RUN] would mirror main -> fork/main (${UPSTREAM_SHA:0:10})"
  else
    push_fork "origin/main:main" "fork/main" mirror
    echo "  fork/main <- origin/main ($(git -C "$SCRATCH_CLONE" rev-parse --short origin/main))"
  fi
elif $DRY_RUN; then
  echo "  [DRY RUN] would push:"
  echo "    - main            -> fork/main            (force-with-lease mirror of upstream)"
  echo "    - customizations  -> fork/customizations  (merge result)"
else
  push_fork "origin/main:main" "fork/main" mirror
  echo "  fork/main <- origin/main ($(git -C "$SCRATCH_CLONE" rev-parse --short origin/main))"
  push_fork "HEAD:customizations" "fork/customizations"
  echo "  fork/customizations <- merged ($(git -C "$SCRATCH_CLONE" rev-parse --short HEAD))"
fi

# ── 6. Update the live checkout (only if safe) ──
# The merge workflow appends to fork history rather than rewriting it, so the
# live checkout moves forward with a fast-forward — nothing can be discarded.
# `--ff-only` refuses if a real merge would be needed, which is exactly right
# from cron: bail out and print manual steps rather than invent a merge commit
# on the live tree. We only touch it when the tree is clean and we're already on
# `customizations`. (A running Hermes process keeps using its already-loaded
# modules until restart, so this takes effect on next restart.)
echo ""
echo "Updating live checkout ..."
LIVE_SKIP_REASON=""
if $DRY_RUN; then
  echo "  [DRY RUN] would fast-forward live checkout to fork/customizations"
elif [ "$LIVE_DIRTY" = "true" ]; then
  LIVE_SKIP_REASON="live checkout dirty"
  echo "  SKIP: live checkout is dirty — not touching it."
  echo "  Manual: cd $HERMES_DIR && git stash && git fetch fork customizations && git merge --ff-only fork/customizations && git stash pop"
elif [ "$LIVE_BRANCH" != "customizations" ]; then
  LIVE_SKIP_REASON="on branch '$LIVE_BRANCH'"
  echo "  SKIP: live checkout is on '$LIVE_BRANCH', not 'customizations' — not switching branches from cron."
  echo "  Manual: cd $HERMES_DIR && git fetch fork customizations && git checkout customizations && git merge --ff-only fork/customizations"
elif [ "$(git -C "$HERMES_DIR" rev-parse HEAD)" = "$NEW_CUSTOM_SHA" ]; then
  echo "  live checkout already at fork/customizations ($(git -C "$HERMES_DIR" rev-parse --short HEAD))"
else
  # Fetch the freshly-merged fork ref into the live checkout, then fast-forward.
  fetch_live "$HERMES_DIR" --quiet fork customizations || fail "live fetch failed"
  clear_stale_live_lock "$HERMES_DIR"
  if FF_ERR="$(git -C "$HERMES_DIR" merge --ff-only --quiet fork/customizations 2>&1)"; then
    LIVE_CHANGED=true
    echo "  live checkout fast-forwarded -> $(git -C "$HERMES_DIR" rev-parse --short HEAD)"
    echo "  NOTE: restart Hermes for the updated code to load."
  else
    [ -n "$FF_ERR" ] && printf '%s\n' "$FF_ERR" | sed 's/^/    git: /'
    LIVE_SKIP_REASON="fast-forward failed (see git output above)"
    echo "  Manual: cd $HERMES_DIR && git fetch fork customizations && git merge --ff-only fork/customizations"
  fi
fi

# ── 7. Report ──
echo ""
echo "=== Sync complete ==="
echo "  Upstream:        origin/main @ $(git -C "$SCRATCH_CLONE" rev-parse --short origin/main)"
echo "  Fork customizations: $(git -C "$SCRATCH_CLONE" rev-parse --short HEAD) (carried: $(git -C "$SCRATCH_CLONE" rev-list --count origin/main..HEAD) commit(s))"
echo "  Carried commits:"
git -C "$SCRATCH_CLONE" log --oneline origin/main..HEAD 2>/dev/null
echo ""
echo "=== done ==="

CARRIED="$(git -C "$SCRATCH_CLONE" rev-list --count origin/main..HEAD)"
UP_SHORT="$(git -C "$SCRATCH_CLONE" rev-parse --short origin/main)"
NEW_SHORT="$(git -C "$SCRATCH_CLONE" rev-parse --short HEAD)"

# Clean up the scratch clone before the terminal reconcile: it is no longer
# needed, and a reconcile failure must not leave it behind for the next run to
# trip over. (Dry-run keeps it for inspection.)
#
# Cleanup must NEVER be fatal. This script runs `set -eo pipefail`, and an
# unguarded `rm -rf` here means a transient filesystem failure on a ~27 GB tree
# aborts the run AFTER everything has been merged and pushed — producing empty
# stdout, rc=1, and no summary at all, because the abort skips finish(). That
# is exactly what happened on 2026-10-06: every step succeeded and was pushed,
# then `rm: ... : Directory not empty` killed the job and the alert said only
# "sync failed (rc=1)". A failed cleanup is harmless — the next run clears the
# directory at startup (with its own retry) — so report it and carry on.
if ! $DRY_RUN; then
  if ! rm -rf "$SCRATCH_CLONE" 2>/dev/null; then
    echo "  (scratch clone cleanup failed — harmless; the next run clears it)"
  fi
fi

# The summary must not call a run a "no-op" when it moved the live checkout —
# that wording is what made a stranded checkout look healthy (2026-10-05).
if $DRY_RUN; then
  finish "fork-sync[$HOST_LABEL/$ROLE] DRY RUN: would push customizations $NEW_SHORT onto upstream $UP_SHORT (carried: $CARRIED)"
elif [ -n "$LIVE_SKIP_REASON" ]; then
  finish "fork-sync[$HOST_LABEL/$ROLE] ok (fork pushed): upstream $UP_SHORT -> customizations $NEW_SHORT (carried: $CARRIED); live checkout NOT updated ($LIVE_SKIP_REASON)"
elif $LIVE_CHANGED; then
  finish "fork-sync[$HOST_LABEL/$ROLE] ok: upstream $UP_SHORT -> customizations $NEW_SHORT (carried: $CARRIED); live checkout advanced"
elif $NO_PUSH; then
  finish "fork-sync[$HOST_LABEL/$ROLE] no-op: upstream and customizations unchanged at $NEW_SHORT; live checkout already current"
else
  finish "fork-sync[$HOST_LABEL/$ROLE] ok: upstream $UP_SHORT -> customizations $NEW_SHORT (carried: $CARRIED)"
fi
