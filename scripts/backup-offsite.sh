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
# Keeps 7 daily, 4 weekly, 6 monthly snapshots per status tag (below), of
# this host only: another Pi sharing the repository keeps its own.
#
# Every snapshot carries "decolab" and one more tag that says what it is:
#   decolab-complete     every folder was there AND has its files in the
#                        snapshot restic made, and the snapshot was read
#                        back. The standard restore (RESTORE.md) takes only
#                        these, of the host it names:
#                        "restore latest --tag decolab-complete --host HOST".
#   decolab-partial      a folder was missing, gone or suddenly empty: the rest is
#                        saved anyway, but such a snapshot must never be the
#                        one a restore picks by default
#   decolab-unconfirmed  made, but not (yet) checked and read back
# Snapshots from v0.3.1 and before carry only "decolab": complete or partial,
# nobody knows, so they are never taken as complete, and never pruned here.
#
# Proven, not assumed, after every run:
#   - restic ended with 0, else up to 3 attempts (not when the repository
#     does not exist: that needs restic init, once): on the original system a
#     DNS answer that failed for a few seconds once cost a whole day of
#     off-site protection, because the next run was 24 hours later
#   - restic names the snapshot it made (backup --json), so the checks below
#     never look at another host's
#   - config.tar.gz comes back from the new snapshot bit for bit: the folder
#     is really in it and can be read
#   - every data folder is IN THE NEW SNAPSHOT AS A FOLDER (one that goes
#     away while restic runs is not in it at all, and a file or a link that
#     took its place is no folder) and has
#     files in it, unless this host's
#     last complete snapshot had none there either (read in full: a history
#     restic reads only in part counts as unreadable)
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
tmp=$(mktemp -d "${TMPDIR:-/tmp}/decolab-offsite.XXXXXX") || fail "cannot create a temporary folder"
trap 'rm -rf "$tmp"' EXIT

# A folder that should be there and is not is no reason to skip the rest (the
# local backup holds every secret), but the run must not end green, and it
# must not prune: every snapshot without the photos would count as a day's or
# a week's keeper, and after a few weeks the last snapshots with them would be
# gone. Only library/ is optional: it exists once Immich's storage template is
# switched on (as in backup-usb.sh).
#
# Whether a folder came out EMPTY is judged on the snapshot restic really made,
# not on the folder before: a disk can drop out between the look and the
# backup. Empty (or an optional folder gone) counts as missing when this
# host's last complete snapshot had files in it (a disk that is not mounted
# leaves an empty mount point), or when the history cannot be read in full; on
# a new system an empty share is normal. Compared with the last COMPLETE
# snapshot, not the newest: after one night with the disk missing, the newest
# has the folder empty too, and the second night would look normal and prune.
missing="" gone=() optional=" "
want() { # want DIR [optional]
  [ "${2:-}" != optional ] || optional="$optional$1 "
  if [ -L "$1" ]; then
    missing="$missing $1 (a link, not a folder)"
  elif [ -d "$1" ]; then
    paths+=("$1")
  elif [ "${2:-}" = optional ]; then
    gone+=("$1")
  else
    missing="$missing $1"
  fi
}
if is_yes MODULE_IMMICH; then
  want "$DATA_DIR/immich/library/upload"
  want "$DATA_DIR/immich/library/library" optional
  want "$DATA_DIR/immich/library/profile"
fi
want "$DATA_DIR/nas"
# A run with a missing folder is saved as partial from the start. Any other
# becomes complete only after its content was checked and read back (below).
if [ -z "$missing" ]; then kind=$tag-unconfirmed; else kind=$tag-partial; fi
log "off-site backup of ${paths[*]} ($kind)"

rc=1 try=1
while [ "$try" -le "$attempts" ]; do
  if [ "$try" -gt 1 ]; then
    log "attempt $try of $attempts after $pause s"
    sleep "$pause"
  fi
  # --json: the summary names the snapshot this run made. Taking "the newest
  # in the list" instead could take another host's in a shared repository.
  "$restic" backup --json --tag "$tag" --tag "$kind" --exclude-caches "${paths[@]}" >"$tmp/backup.json"
  rc=$?
  [ "$rc" -eq 0 ] && break
  # 10: the repository does not exist. Waiting will not create it.
  [ "$rc" -eq 10 ] && fail "the repository $RESTIC_REPOSITORY does not exist: create it once with restic init (INSTALL.md, step 6)"
  log "attempt $try failed (restic rc=$rc)"
  try=$((try + 1))
done
[ "$rc" -eq 0 ] || fail "restic backup failed $attempts times (rc=$rc)"

# snapshots_json ARGS - the snapshot list as JSON. Fails when restic fails OR
# complains: with one snapshot's metadata broken, restic 0.14-0.16 list the
# others, print an error and end with 0. A list with a hole is no history to
# judge a folder by, or to prune by.
snapshots_json() {
  "$restic" snapshots "$@" --json >"$tmp/snaps" 2>"$tmp/snaps.err" || return 1
  [ ! -s "$tmp/snaps.err" ] || return 1
  cat "$tmp/snaps"
}

# This run's snapshot: the one its own restic backup reports, and the host
# name restic recorded in it (history and pruning look at this host only).
summary=$(python3 -I -c 'import json, sys
for line in open(sys.argv[1]):
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if isinstance(m, dict) and m.get("message_type") == "summary":
        print(m.get("snapshot_id") or "-", m.get("files_new", "?"), m.get("files_changed", "?"), m.get("data_added", "?"))' "$tmp/backup.json" 2>/dev/null)
read -r id files_new files_changed data_added <<<"$summary"
case ${id:--} in -) fail "restic reported success, but does not say which snapshot it made" ;; esac
log "restic: snapshot ${id:0:8}, $files_new new and $files_changed changed files, $data_added bytes added"
# restic before 0.16.4 reports the short id: take the full one from the list.
new=$(snapshots_json "$id" | python3 -I -c 'import json, sys
s = json.load(sys.stdin)[0]
print(s["id"], s["hostname"])' 2>/dev/null) ||
  fail "restic reported success, but the snapshot list cannot be read"
read -r id host <<<"$new"
[ -n "${host:-}" ] || fail "restic reported success, but the new snapshot names no host"

probe=$latest/config.tar.gz
if ! "$restic" dump "$id" "$probe" | cmp -s - "$probe"; then
  fail "read-back failed: $probe did not come back from the new snapshot as it is"
fi

# history_load - sets $history to the snapshots of THIS host an empty folder
# is compared with, newest first: the newest confirmed complete one. While
# there is none (a new repository, or one from v0.3.1 whose snapshots carry
# only "decolab" and may be partial), every snapshot of this host: if any of
# them had files in the folder, it is not a new, empty system. Another host's
# snapshots say nothing about this host's disks. Returns 1 if the history
# cannot be read in full. Called directly, not in $(...): the result is kept.
history="" history_read=""
history_load() {
  [ -z "$history_read" ] || return 0
  history=$(snapshots_json --tag "$tag" | python3 -I -c 'import json, sys
host, new, done_tag = sys.argv[1:4]
snaps = [s for s in json.load(sys.stdin) or [] if s.get("hostname") == host and s["id"] != new]
done = [s for s in snaps if done_tag in (s.get("tags") or [])]
for s in reversed(done[-1:] or snaps):  # restic lists the oldest first
    print(s["id"])' "$host" "$id" "$complete_tag" 2>/dev/null) || return 1
  history_read=1
}
# has_files SNAPSHOT DIR - 0: files in DIR, 1: none, 2: cannot be listed,
# 3: DIR is not in the snapshot as a folder: not there at all (restic ls then
# says nothing, rc 0), or a file or a link took its place while restic ran
has_files() {
  "$restic" ls --json "$1" "$2" >"$tmp/ls" 2>/dev/null || return 2
  python3 -I -c 'import json, sys
d, kind, inside = sys.argv[1], None, False
for line in sys.stdin:
    if not line.strip():
        continue
    try:
        n = json.loads(line)
    except ValueError:
        sys.exit(2)
    p = n.get("path") if isinstance(n, dict) else None
    if not isinstance(p, str):
        continue  # the snapshot itself
    if p == d:
        kind = n.get("type")
    elif p.startswith(d + "/"):
        inside = True
sys.exit(0 if kind == "dir" and inside else 1 if kind == "dir" else 3)' "$2" <"$tmp/ls"
}
# had_files DIR - 0: the history has files in DIR, 1: it has none, 2: the
# history cannot be read (then nobody can say the empty folder is normal)
had_files() {
  local h
  history_load || return 2
  for h in $history; do
    has_files "$h" "$1"
    case $? in 0) return 0 ;; 2) return 2 ;; esac # 3: not there either
  done
  return 1
}
for d in "${paths[@]:1}"; do
  has_files "$id" "$d"
  case $? in
    0) continue ;;
    2)
      missing="$missing $d (cannot be listed in the new snapshot)"
      continue
      ;;
    3)
      # it was there when the script looked, and gone when restic read it
      case $optional in
        *" $d "*) gone+=("$d") ;;
        *) missing="$missing $d (NOT IN the new snapshot as a folder: it went away or was replaced while restic ran)" ;;
      esac
      continue
      ;;
  esac
  had_files "$d"
  case $? in
    0) missing="$missing $d (EMPTY, the off-site copy has files in it)" ;;
    2) missing="$missing $d (EMPTY, and the snapshot history cannot be read in full)" ;;
  esac
done
for d in ${gone[@]+"${gone[@]}"}; do
  had_files "$d"
  case $? in
    0) missing="$missing $d (GONE, the off-site copy has files in it)" ;;
    2) missing="$missing $d (not there, and the snapshot history cannot be read in full)" ;;
  esac
done

if [ -n "$missing" ]; then
  if [ "$kind" != "$tag-partial" ]; then
    "$restic" tag --add "$tag-partial" --remove "$kind" "$id" >/dev/null ||
      log "WARNING: cannot retag $id as $tag-partial; it stays $kind (not complete either)"
    kind=$tag-partial
  fi
  hint=""
  case $missing in *EMPTY*) hint=" A folder that is empty on purpose: put one file in it (touch DIR/.decolab-keep)." ;; esac
  fail "snapshot of ${latest##*/} made, but WITHOUT these folders:$missing. Is the data disk mounted? It is tagged $kind, a restore does not take it; nothing pruned until they are back.$hint"
fi

"$restic" tag --add "$complete_tag" --remove "$kind" "$id" ||
  fail "the snapshot was checked and read back, but cannot be tagged $complete_tag (rc=$?): a restore would not find it"

# Pruned only after a confirmed complete snapshot, so the last complete ones
# never expire while folders are missing. Only snapshots with one of the three
# status tags, and only this host's (--host: another Pi sharing the repository
# keeps its own snapshots). v0.3.1's (only "decolab") are never pruned automatically; some
# may be the last copy with files a partial night lost. RESTORE.md says how to
# drop them by hand.
# --group-by host,tags: without it restic groups by host,paths. Adding a folder
# to the backup then starts a new group, and the old group never expires (a real
# repository held 65 snapshots instead of 14, the oldest five months old). The
# tags also keep partial snapshots in a group of their own: they never push a
# complete one out.
#
# A group of partial or unconfirmed snapshots gets nothing new for weeks, and
# --keep-daily counts the days that HAVE snapshots: such a group would keep
# up to 17 of them for ever, photos deleted long ago included. So this host's
# partial and unconfirmed snapshots older than its oldest complete one are
# dropped here; the complete ones cover that time.
old=$(snapshots_json --tag "$tag" | python3 -I -c 'import datetime, json, re, sys
host, done_tag, other = sys.argv[1], sys.argv[2], sys.argv[3:]
def when(s):
    t = re.sub(r"(\.\d{6})\d+", r"\1", s["time"]).replace("Z", "+00:00")
    return datetime.datetime.fromisoformat(t)
snaps = [s for s in json.load(sys.stdin) or [] if s.get("hostname") == host]
tags = lambda s: s.get("tags") or []
done = [when(s) for s in snaps if done_tag in tags(s)]
if not done:
    sys.exit(1)
for s in snaps:
    if any(t in tags(s) for t in other) and when(s) < min(done):
        print(s["id"])' "$host" "$complete_tag" "$tag-partial" "$tag-unconfirmed") ||
  fail "the snapshot list cannot be read in full before forget (restic check): nothing pruned"
if [ -n "$old" ]; then
  # shellcheck disable=SC2086 # snapshot ids have no spaces
  "$restic" forget $old ||
    fail "cannot drop the partial snapshots older than the oldest complete one (rc=$?)"
fi
"$restic" forget --host "$host" --tag "$complete_tag" --tag "$tag-partial" --tag "$tag-unconfirmed" --group-by host,tags \
  --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune ||
  fail "the backup ran, but forget/prune failed (rc=$?): the repository will fill up"

msg="snapshot of ${latest##*/} and ${#paths[@]} folders, checked, read back, tagged $complete_tag, forget/prune ok"
kuma_push OFFSITE up "$msg" || exit 1
log "OK: $msg"
