#!/usr/bin/env bash
# Off-site copy against a REAL restic and a temporary local repository: what
# the fakes in test-backup.sh cannot show is which snapshot a restore really
# picks. The restore command is taken from RESTORE.md, so the documented
# command is the one that is tested.
#
# The story: a share with a known file is backed up, then the share is empty
# (a disk that is not mounted) for two nights in a row. Both runs must stay
# red and prune nothing, and after each one the documented restore must still
# bring the known file back. With the share back, the next run is green.
# Then the upgrade from v0.3.1: old snapshots carry only the tag "decolab" and
# may be partial copies.
set -u
real_restic=$(command -v restic || true)
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/script-env.sh
. "$t_root/tests/script-env.sh"

if [ -z "$real_restic" ]; then
  t_fail "restic is installed" "these tests need the real restic (apt install restic / brew install restic)"
  t_finish
  exit
fi

data=$t_tmp/data backups=$t_tmp/data/backups repo=$t_tmp/repo
export BACKUP_LOCK_WAIT_S=1 OFFSITE_PAUSE_S=0 OFFSITE_ATTEMPTS=1
export RESTIC_PASSWORD_FILE=$t_tmp/secrets/restic-password
export RESTIC_CACHE_DIR=$t_tmp/cache
printf 'pw\n' >"$RESTIC_PASSWORD_FILE" && chmod 600 "$RESTIC_PASSWORD_FILE"
sed "s#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=$repo#" "$DECOLAB_CONF" >"$t_tmp/restic.conf"

# Every restic call the script makes is logged, then handed to the real one.
# FAIL_HISTORY=1: the look into the history fails. RACE_MOVE=PATH: PATH is
# moved away just before "restic backup" starts (after the script looked).
# RACE_REPLACE=file|link: a file, or a link to the moved folder, takes
# RACE_MOVE's place. RACE_OTHER=1: right after this run's backup, another
# host makes a snapshot with the same tags (a second Pi sharing the
# repository).
mkdir -p "$t_tmp/bin"
log=$t_tmp/restic-calls.log
cat >"$t_tmp/bin/restic" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$log"
if [ -n "\${FAIL_HISTORY:-}" ]; then
  case "\$*" in "snapshots --tag decolab --json"|ls*) echo "Fatal: unable to open repository" >&2; exit 1 ;; esac
fi
if [ -n "\${RACE_MOVE:-}" ] && [ "\$1" = backup ]; then
  mv "\$RACE_MOVE" "$t_tmp/raced"
  case \${RACE_REPLACE:-} in
    file) echo x >"\$RACE_MOVE" ;;
    link) ln -s "$t_tmp/raced" "\$RACE_MOVE" ;;
  esac
fi
"$real_restic" "\$@"
rc=\$?
if [ -n "\${RACE_OTHER:-}" ] && [ "\$1" = backup ]; then
  "$real_restic" backup -q --host other-host --tag decolab --tag decolab-unconfirmed "$data/nas" >/dev/null
fi
exit \$rc
EOF
chmod 755 "$t_tmp/bin/restic"
off_run() { env DECOLAB_CONF="$t_tmp/restic.conf" RESTIC_BIN="$t_tmp/bin/restic" "$@" "$t_root/scripts/backup-offsite.sh" </dev/null; } # [VAR=value...]
rr() { RESTIC_REPOSITORY=$repo "$real_restic" "$@"; }

# The data: a complete local backup, photos and the share with a known file.
stamp=2026-12-01_03-00
mkdir -p "$backups/$stamp" "$data/immich/library/upload" "$data/immich/library/profile" "$data/nas"
echo cfg >"$t_tmp/cfg.txt" && tar -czf "$backups/$stamp/config.tar.gz" -C "$t_tmp" cfg.txt
echo photo >"$data/immich/library/upload/1.jpg"
echo face >"$data/immich/library/profile/1.jpg"
known="the known file, $(date +%s)"
printf '%s\n' "$known" >"$data/nas/doc.txt"

# The standard restore from RESTORE.md, word for word, with the repository,
# this host's name (restic records the system's host name) and the target
# filled in.
doc_cmd=$(grep -E '^ *restic -r REPOSITORY restore ' "$t_root/RESTORE.md" | head -1 | sed 's/^ *//')
same "RESTORE.md has a standard restore command" "$([ -n "$doc_cmd" ] && echo yes)" yes
restore() { # restore TARGET - runs the documented command
  local cmd=${doc_cmd//REPOSITORY/$repo}
  cmd=${cmd//HOST/$(uname -n)}
  cmd=${cmd//\~\/decolab-restore/$1}
  rm -rf "$1"
  # shellcheck disable=SC2086 # the documented command, split as a shell would
  set -- $cmd
  shift # "restic"
  "$real_restic" "$@"
}
restored() { cat "$t_tmp/restore$data/nas/doc.txt" 2>/dev/null; }
snapshots() { rr snapshots --json 2>/dev/null | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))'; }

check "restic init" 0 "" -- rr init

echo "a good night"
: >"$log"
check "the share with its file: up" 0 "OK: snapshot of $stamp" -- off_run
same "  restic records this host's name as uname -n" "$(rr snapshots --json | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[-1]["hostname"])')" "$(uname -n)"
check "  pruned" 0 "" -- grep -q "^forget" "$log"
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"

for night in 1 2; do
  echo "the share is empty, night $night"
  rm -f "$data/nas/doc.txt"
  before=$(snapshots)
  : >"$log"
  check "red" 1 "$data/nas (EMPTY" -- off_run
  same "  Kuma got down" "$(kuma OFFSITE | cut -d' ' -f1)" "down"
  check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
  same "  the rest was still copied (one more snapshot)" "$(snapshots)" "$((before + 1))"
  check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
  same "  ... and still brings the known file" "$(restored)" "$known"
done

echo "the share is back"
printf '%s\n' "$known" >"$data/nas/doc.txt"
: >"$log"
check "green again" 0 "OK: snapshot of $stamp" -- off_run
same "  Kuma got up" "$(kuma OFFSITE | cut -d' ' -f1)" "up"
check "  pruned again" 0 "" -- grep -q "^forget" "$log"
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"

echo "a new, empty folder the complete snapshots never had (library/ switched on)"
mkdir "$data/immich/library/library"
: >"$log"
check "green: nothing was there before" 0 "OK: snapshot of $stamp" -- off_run
rmdir "$data/immich/library/library"

echo "a folder emptied on purpose"
rm -f "$data/nas/doc.txt"
check "red, and says what to do" 1 "touch DIR/.decolab-keep" -- off_run
touch "$data/nas/.decolab-keep"
check "with one file in it: green" 0 "OK: snapshot of $stamp" -- off_run
rm -f "$data/nas/.decolab-keep"
printf '%s\n' "$known" >"$data/nas/doc.txt"
check "the file back: green" 0 "OK: snapshot of $stamp" -- off_run

echo "the history cannot be read"
rm -f "$data/nas/doc.txt"
: >"$log"
# The repository answers the backup, but the look into its history fails.
check "an empty share and no readable history: red" 1 "history" -- off_run FAIL_HISTORY=1
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
check "  the documented restore still finds the complete copy" 0 "" -- restore "$t_tmp/restore"
same "  ... with the known file" "$(restored)" "$known"
printf '%s\n' "$known" >"$data/nas/doc.txt"

echo "the upgrade from v0.3.1"
# v0.3.1 tagged every snapshot "decolab", complete or not, and a second night
# with an empty share was green. Its repository: one good snapshot, then one
# with the share empty.
rm -rf "$repo"
check "a fresh repository" 0 "" -- rr init
v031() { rr backup -q --tag decolab --exclude-caches "$backups/$stamp" "$data/immich/library/upload" "$data/immich/library/profile" "$data/nas"; }
check "v0.3.1: a complete snapshot" 0 "" -- v031
rm -f "$data/nas/doc.txt"
check "v0.3.1: a snapshot with the share empty" 0 "" -- v031
: >"$log"
check "after the upgrade, the share still empty: red" 1 "$data/nas (EMPTY" -- off_run
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
# No snapshot is confirmed complete yet: the documented command finds none
# rather than an old one that may be partial (RESTORE.md says what to do).
check "  the documented restore takes no unconfirmed old snapshot" 1 "" -- restore "$t_tmp/restore"
printf '%s\n' "$known" >"$data/nas/doc.txt"
: >"$log"
check "the share back after the upgrade: green" 0 "OK: snapshot of $stamp" -- off_run
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"
tags() { rr snapshots --json | python3 -I -c 'import json, sys; print(" ".join(sorted(",".join(s.get("tags") or []) for s in json.load(sys.stdin))))'; }
# RESTORE.md's command to drop v0.3.1's snapshots by hand, word for word
# the partial snapshot of the red night after the upgrade is older than the
# first complete one: dropped already; v0.3.1's two are still there
same "the partial snapshot before the first complete one is dropped, v0.3.1's kept" "$(tags)" "decolab decolab decolab,decolab-complete"
# shellcheck disable=SC2016 # the backquotes are Markdown, not a command
drop=$(grep -oE 'restic -r REPOSITORY forget [^`]*--keep-tag decolab-complete[^`]*' "$t_root/RESTORE.md" | head -1)
same "RESTORE.md says how to drop v0.3.1's snapshots" "$([ -n "$drop" ] && echo yes)" yes
drop=${drop//HOST/$(uname -n)}
read -r -a drop_args <<<"${drop#restic -r REPOSITORY }" # split as a shell would
check "  that command runs" 0 "" -- env RESTIC_REPOSITORY="$repo" "$real_restic" "${drop_args[@]}"
same "  only the old snapshots are gone" "$(tags)" "decolab,decolab-complete"
check "  the documented restore still works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"

echo "review: the share empties between the look and the backup"
rm -rf "$repo" && rr init -q
mkdir -p "$data/nas" && printf '%s\n' "$known" >"$data/nas/doc.txt"
check "a first complete night" 0 "OK: snapshot of $stamp" -- off_run
: >"$log"
check "the file leaves while restic starts: red" 1 "$data/nas (EMPTY" -- off_run RACE_MOVE="$data/nas/doc.txt"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
same "  the new snapshot is not complete" "$(tags)" "decolab,decolab-complete decolab,decolab-partial"
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"
mv "$t_tmp/raced" "$data/nas/doc.txt"

echo "review: a library/ that had files disappears"
mkdir -p "$data/immich/library/library" && echo old >"$data/immich/library/library/1.jpg"
check "library/ with a file: green" 0 "OK: snapshot of $stamp" -- off_run
rm -rf "$data/immich/library/library"
: >"$log"
check "library/ gone: red" 1 "$data/immich/library/library" -- off_run
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the library file" "$(cat "$t_tmp/restore$data/immich/library/library/1.jpg" 2>/dev/null)" old

echo "review: a history that restic reads only in part (rc 0, an error on stderr)"
mkdir -p "$data/immich/library/library" && echo old >"$data/immich/library/library/1.jpg"
rm -f "$data/nas/doc.txt"
# one snapshot's metadata broken: restic lists the others and complains (the
# cache would hide it: restic keeps its own copy of the snapshot files)
victim=$(find "$repo/snapshots" -type f | sort | head -1)
chmod u+w "$victim" && printf 'garbage' >"$victim"
rm -rf "$RESTIC_CACHE_DIR"
: >"$log"
# restic 0.14-0.16 list the other snapshots, complain and end with 0; 0.19
# also refuses the backup itself. Either way: red, nothing pruned.
check "an empty share, the history read only in part: red" 1 "" -- off_run
# shellcheck disable=SC2016 # $1 is the inner shell's
check "  says why" 0 "" -- bash -c 'case $1 in *"history cannot be read in full"*|*"restic backup failed"*) exit 0 ;; esac; exit 1' _ "$out"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
printf '%s\n' "$known" >"$data/nas/doc.txt"

echo "review: v0.3.1's snapshots are never pruned automatically"
rm -rf "$repo" && rr init -q
mkdir -p "$data/immich/library/library" && echo old >"$data/immich/library/library/1.jpg"
v031 >/dev/null && v031 >/dev/null && v031 >/dev/null && v031 >/dev/null
same "four old snapshots of one day" "$(tags)" "decolab decolab decolab decolab"
check "a complete night" 0 "OK: snapshot of $stamp" -- off_run
same "  all four old ones are still there" "$(tags)" "decolab decolab decolab decolab decolab,decolab-complete"

echo "review: another host in the same repository"
rm -rf "$repo" && rr init -q
# shellcheck disable=SC2329 # called through check
other() { rr backup -q --host other-host --tag decolab --tag "$1" "$data/nas" >/dev/null; }
check "the other host: a partial snapshot first" 0 "" -- other decolab-partial
check "a complete night here" 0 "OK: snapshot of $stamp" -- off_run
same "  the other host's older partial snapshot is untouched" "$(rr snapshots --host other-host --json | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))')" 1
rm -f "$data/nas/doc.txt"
check "the other host: a newer complete snapshot, its share empty" 0 "" -- other decolab-complete
check "the share empties here: red all the same" 1 "$data/nas (EMPTY" -- off_run
check "  the documented restore takes this host's snapshot" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"
printf '%s\n' "$known" >"$data/nas/doc.txt"

echo "review 2: another host's partial snapshots are not pruned here"
rm -rf "$repo" && rr init -q
for kind in partial partial partial partial; do other "decolab-$kind"; done
check "a complete night here" 0 "OK: snapshot of $stamp" -- off_run
same "  the other host's four partial snapshots are all still there" "$(rr snapshots --host other-host --json | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))')" 4

echo "review 2: another host's snapshot lands while this one runs"
count() { rr snapshots "$@" --json | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))'; }
second="a file new tonight, $(date +%s)"
printf '%s\n' "$second" >"$data/nas/second.txt"
: >"$log"
check "a night here with a new file, the other host right after: up" 0 "OK: snapshot of $stamp" -- off_run RACE_OTHER=1
check "  the documented restore works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings tonight's new file: this run's snapshot was confirmed" "$(cat "$t_tmp/restore$data/nas/second.txt" 2>/dev/null)" "$second"
same "  the other host's new snapshot is still there, unconfirmed" "$(count --host other-host --tag decolab-unconfirmed)" 1
same "  ... and not complete" "$(count --host other-host --tag decolab-complete)" 0
rm -f "$data/nas/second.txt"

echo "review 2: the share leaves while restic starts, on the very first backup"
rm -rf "$repo" && rr init -q
: >"$log"
check "no snapshot yet, the share leaves: red" 1 "" -- off_run RACE_MOVE="$data/nas"
# restic 0.19 ends with 3 when a source is gone (backup failed); older ones may
# end with 0, then the folder is missing from the snapshot. Red either way.
# shellcheck disable=SC2016 # $1 is the inner shell's
check "  says why" 0 "" -- bash -c 'case $1 in *"NOT IN the new snapshot"*|*"restic backup failed"*) exit 0 ;; esac; exit 1' _ "$out"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
same "  no snapshot tagged complete" "$(rr snapshots --tag decolab-complete --json | python3 -I -c 'import json, sys; print(len(json.load(sys.stdin)))')" 0
mv "$t_tmp/raced" "$data/nas"

echo "review 3: a file or a link takes the share's place, on the very first backup"
for kind in file link; do
  rm -rf "$repo" && rr init -q
  : >"$log"
  check "a $kind instead of the share: red" 1 "$data/nas (NOT IN the new snapshot as a folder" -- off_run RACE_MOVE="$data/nas" RACE_REPLACE=$kind
  check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
  same "  the snapshot stays partial" "$(tags)" "decolab,decolab-partial"
  rm -f "$data/nas" && mv "$t_tmp/raced" "$data/nas"
done

echo "review 3: the hand-made drop of v0.3.1's snapshots keeps another Pi's"
rm -rf "$repo" && rr init -q
check "the other Pi: a v0.3.1 snapshot" 0 "" -- rr backup -q --host other-host --tag decolab "$data/nas"
check "this Pi: a v0.3.1 snapshot" 0 "" -- v031
check "a complete night here" 0 "OK: snapshot of $stamp" -- off_run
check "RESTORE.md's drop command for this host runs" 0 "" -- env RESTIC_REPOSITORY="$repo" "$real_restic" "${drop_args[@]}"
same "  the other Pi's old snapshot is still there" "$(count --host other-host --tag decolab)" 1
same "  this Pi's old one is gone, its complete one kept" "$(rr snapshots --host "$(uname -n)" --json | python3 -I -c 'import json, sys; print(" ".join(",".join(s.get("tags") or []) for s in json.load(sys.stdin)))')" "decolab,decolab-complete"

t_finish
