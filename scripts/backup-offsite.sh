#!/usr/bin/env bash
# backup-offsite.sh - encrypted copy in another place (restic)
#
# Runs as root at 04:10 (cron.d-decolab-root), after the local backup and the USB
# copy, under the same job lock. Backs up:
#   - the newest complete local backup (BACKUP_DIR/<date>): consistent
#     copies of every database. restic never reads a live database: a
#     live SQLite file and its -wal are read at different moments, and a
#     live Postgres directory is no backup at all.
#   - Immich's originals (upload/, library/, profile/)
#   - the Samba share DATA_DIR/nas
# Keeps 7 daily, 4 weekly, 6 monthly snapshots (tag "decolab").
#
# Every snapshot carries "decolab" and one more tag that says what it is:
#   decolab-complete     every folder was there, and the snapshot was read
#                        back. The standard restore (RESTORE.md) takes only
#                        these: "restore latest --tag decolab-complete".
#   decolab-partial      a folder was missing or suddenly empty: the rest is
#                        saved anyway, but such a snapshot must never be the
#                        one a restore picks by default
#   decolab-unconfirmed  complete, but not (yet) read back
# Snapshots from v0.3.1 and before carry only "decolab": complete or partial,
# nobody knows, so they are never taken as complete.
#
# Proven, not assumed, after every run:
#   - restic ended with 0, else up to 3 attempts (not when the repository
#     does not exist: that needs restic init, once): on the original system a
#     DNS answer that failed for a few seconds once cost a whole day of
#     off-site protection, because the next run was 24 hours later
#   - a fresh snapshot exists
#   - config.tar.gz comes back from the new snapshot bit for bit: the folder
#     is really in it and can be read
#   - only then: tagged complete, and forget/prune worked (or the repository
#     fills up)
#
# The repository is RESTIC_REPOSITORY (decolab.conf), its password
# SECRETS_DIR/restic-password. Keep that password somewhere else as well:
# without it the copy cannot be read, and the local copy of the password is
# lost together with the disk.
#
# Off (exits quietly) while RESTIC_REPOSITORY is empty.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR/..
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "$0")/.." && pwd)/lib/common.sh"
decolab_init

if [ -z "${RESTIC_REPOSITORY:-}" ]; then
  log "off-site backup is off (RESTIC_REPOSITORY empty)"
  exit 0
fi
export RESTIC_REPOSITORY
export RESTIC_PASSWORD_FILE=${RESTIC_PASSWORD_FILE:-$SECRETS_DIR/restic-password}
restic=${RESTIC_BIN:-restic}
tag=${RESTIC_TAG:-decolab}
complete_tag=$tag-complete
attempts=${OFFSITE_ATTEMPTS:-3}
pause=${OFFSITE_PAUSE_S:-120}

fail() {
  notify "🔴 Off-site copy" "$1"
  kuma_push OFFSITE down "$1"
  log "FAILED: $1"
  exit 1
}

[ -r "$RESTIC_PASSWORD_FILE" ] || fail "the restic password $RESTIC_PASSWORD_FILE is missing"
job_lock "${BACKUP_LOCK_WAIT_S:-1800}" || fail "another heavy job held the lock for too long"

latest=$(backup_latest)
[ -n "$latest" ] || fail "no complete local backup in $BACKUP_DIR: nothing consistent to copy"
paths=("$latest")
# A folder that should be there and is not is no reason to skip the rest (the
# local backup holds every secret), but the run must not end green, and it
# must not prune: every snapshot without the photos would count as a day's or
# a week's keeper, and after a few weeks the last snapshots with them would be
# gone. Only library/ is optional: it exists once Immich's storage template is
# switched on (as in backup-usb.sh). An EMPTY folder counts as missing when the
# last complete snapshot had files in it (a disk that is not mounted leaves an
# empty mount point), or when the history cannot be read; on a new system an
# empty share is normal. Compared with the last COMPLETE snapshot, not the
# newest: after one night with the disk missing, the newest has the folder
# empty too, and the second night would look normal and prune.
missing=""
# history_load - sets $history to the snapshots an empty folder is compared
# with, newest first: the newest confirmed complete one. While there is none
# (a new repository, or one from v0.3.1 whose snapshots carry only "decolab"
# and may be partial), every snapshot tagged $tag: if any of them had files in
# the folder, it is not a new, empty system. Returns 1 if the history cannot be
# read. Called directly, not in $(...): the result is kept for the next folder.
history="" history_read=""
history_load() {
  [ -z "$history_read" ] || return 0
  local json
  json=$("$restic" snapshots --tag "$tag" --json 2>/dev/null) || return 1
  history=$(printf '%s' "$json" | python3 -I -c 'import json, sys
snaps = json.load(sys.stdin) or []  # oldest first, as restic lists them
done = [s for s in snaps if sys.argv[1] in (s.get("tags") or [])]
for s in reversed(done[-1:] or snaps):
    print(s["id"])' "$complete_tag" 2>/dev/null) || return 1
  history_read=1
}
# had_files DIR - 0: the history has files in DIR, 1: it has none, 2: the
# history cannot be read (then nobody can say the empty folder is normal)
had_files() {
  local id out
  history_load || return 2
  for id in $history; do
    out=$("$restic" ls "$id" "$1" 2>/dev/null) || return 2
    case $out in *"$1/"*) return 0 ;; esac
  done
  return 1
}
want() { # want DIR [optional]
  if [ -L "$1" ]; then
    missing="$missing $1 (a link, not a folder)"
  elif [ ! -d "$1" ]; then
    [ "${2:-}" = optional ] || missing="$missing $1"
  elif [ -n "$(ls -A "$1" 2>/dev/null)" ]; then
    paths+=("$1")
  else
    had_files "$1"
    case $? in
      0) missing="$missing $1 (EMPTY, the off-site copy has files in it)" ;;
      2) missing="$missing $1 (EMPTY, and the snapshot history cannot be read)" ;;
      *) paths+=("$1") ;;
    esac
  fi
}
if is_yes MODULE_IMMICH; then
  want "$DATA_DIR/immich/library/upload"
  want "$DATA_DIR/immich/library/library" optional
  want "$DATA_DIR/immich/library/profile"
fi
want "$DATA_DIR/nas"
# A run with a missing folder is saved as partial from the start; a complete
# one becomes complete only after it was read back (below).
if [ -z "$missing" ]; then kind=$tag-unconfirmed; else kind=$tag-partial; fi
log "off-site backup of ${paths[*]} ($kind)"

rc=1 try=1
while [ "$try" -le "$attempts" ]; do
  if [ "$try" -gt 1 ]; then
    log "attempt $try of $attempts after $pause s"
    sleep "$pause"
  fi
  "$restic" backup --tag "$tag" --tag "$kind" --exclude-caches "${paths[@]}"
  rc=$?
  [ "$rc" -eq 0 ] && break
  # 10: the repository does not exist. Waiting will not create it.
  [ "$rc" -eq 10 ] && fail "the repository $RESTIC_REPOSITORY does not exist: create it once with restic init (INSTALL.md, step 6)"
  log "attempt $try failed (restic rc=$rc)"
  try=$((try + 1))
done
[ "$rc" -eq 0 ] || fail "restic backup failed $attempts times (rc=$rc)"

# This run's snapshot: the newest with its tag (the job lock keeps others out).
snap=$("$restic" snapshots --tag "$kind" --json 2>/dev/null) ||
  fail "restic reported success, but the snapshot list cannot be read"
id=$(printf '%s' "$snap" | python3 -I -c 'import json, sys
s = json.load(sys.stdin)
print(s[-1]["id"] if s else "")' 2>/dev/null)
[ -n "$id" ] || fail "restic reported success, but no snapshot can be found"

probe=$latest/config.tar.gz
if ! "$restic" dump "$id" "$probe" | cmp -s - "$probe"; then
  fail "read-back failed: $probe did not come back from the new snapshot as it is"
fi

if [ -n "$missing" ]; then
  hint=""
  case $missing in *EMPTY*) hint=" A folder that is empty on purpose: put one file in it (touch DIR/.decolab-keep)." ;; esac
  fail "snapshot of ${latest##*/} made, but WITHOUT these folders:$missing. Is the data disk mounted? It is tagged $kind, a restore does not take it; nothing pruned until they are back.$hint"
fi

"$restic" tag --add "$complete_tag" --remove "$kind" "$id" ||
  fail "the snapshot was read back, but cannot be tagged $complete_tag (rc=$?): a restore would not find it"

# Pruned only after a confirmed complete snapshot, so the last complete ones
# never expire while folders are missing.
# --group-by host,tags: without it restic groups by host,paths. Adding a folder
# to the backup then starts a new group, and the old group never expires (a real
# repository held 65 snapshots instead of 14, the oldest five months old). The
# tags also keep partial snapshots in a group of their own: they never push a
# complete one out.
#
# A group of partial or unconfirmed snapshots gets nothing new for weeks, and
# --keep-daily counts the days that HAVE snapshots: such a group would keep
# up to 17 of them for ever, photos deleted long ago included. So those older
# than the oldest complete snapshot are dropped here; the complete ones cover
# that time. The snapshots of v0.3.1 (only "decolab") are left alone: they are
# the only history from before; RESTORE.md says how to drop them by hand.
old=$("$restic" snapshots --tag "$tag" --json 2>/dev/null | python3 -I -c 'import datetime, json, re, sys
def when(s):
    s = re.sub(r"(\.\d{6})\d+", r"\1", s["time"]).replace("Z", "+00:00")
    return datetime.datetime.fromisoformat(s)
snaps = json.load(sys.stdin) or []
tags = lambda s: s.get("tags") or []
done = [when(s) for s in snaps if sys.argv[1] in tags(s)]
if not done:
    sys.exit(1)
for s in snaps:
    if (sys.argv[2] in tags(s) or sys.argv[3] in tags(s)) and when(s) < min(done):
        print(s["id"])' "$complete_tag" "$tag-partial" "$tag-unconfirmed") ||
  fail "the snapshot list cannot be read before forget: nothing pruned"
if [ -n "$old" ]; then
  # shellcheck disable=SC2086 # snapshot ids have no spaces
  "$restic" forget $old ||
    fail "cannot drop the partial snapshots older than the oldest complete one (rc=$?)"
fi
"$restic" forget --tag "$tag" --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune ||
  fail "the backup ran, but forget/prune failed (rc=$?): the repository will fill up"

msg="snapshot of ${latest##*/} and ${#paths[@]} folders, read back, tagged $complete_tag, forget/prune ok"
kuma_push OFFSITE up "$msg" || exit 1
log "OK: $msg"
