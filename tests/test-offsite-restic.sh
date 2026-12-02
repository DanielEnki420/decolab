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
printf 'pw\n' >"$RESTIC_PASSWORD_FILE" && chmod 600 "$RESTIC_PASSWORD_FILE"
sed "s#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=$repo#" "$DECOLAB_CONF" >"$t_tmp/restic.conf"

# Every restic call the script makes is logged, then handed to the real one.
mkdir -p "$t_tmp/bin"
log=$t_tmp/restic-calls.log
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\nexec "%s" "$@"\n' "$log" "$real_restic" >"$t_tmp/bin/restic"
chmod 755 "$t_tmp/bin/restic"
off_run() { env DECOLAB_CONF="$t_tmp/restic.conf" RESTIC_BIN="$t_tmp/bin/restic" "$t_root/scripts/backup-offsite.sh" </dev/null; }
rr() { RESTIC_REPOSITORY=$repo "$real_restic" "$@"; }

# The data: a complete local backup, photos and the share with a known file.
stamp=2026-12-01_03-00
mkdir -p "$backups/$stamp" "$data/immich/library/upload" "$data/immich/library/profile" "$data/nas"
echo cfg >"$t_tmp/cfg.txt" && tar -czf "$backups/$stamp/config.tar.gz" -C "$t_tmp" cfg.txt
echo photo >"$data/immich/library/upload/1.jpg"
echo face >"$data/immich/library/profile/1.jpg"
known="the known file, $(date +%s)"
printf '%s\n' "$known" >"$data/nas/doc.txt"

# The standard restore from RESTORE.md, word for word, with the repository
# and the target filled in.
doc_cmd=$(grep -E '^ *restic -r REPOSITORY restore ' "$t_root/RESTORE.md" | head -1 | sed 's/^ *//')
same "RESTORE.md has a standard restore command" "$([ -n "$doc_cmd" ] && echo yes)" yes
restore() { # restore TARGET - runs the documented command
  local cmd=${doc_cmd//REPOSITORY/$repo}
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
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\ncase "$*" in "snapshots --tag decolab --json"|ls*) echo "Fatal: unable to open repository" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' "$log" "$real_restic" >"$t_tmp/bin/restic"
check "an empty share and no readable history: red" 1 "history" -- off_run
check "  nothing pruned" 1 "" -- grep -q "^forget" "$log"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\nexec "%s" "$@"\n' "$log" "$real_restic" >"$t_tmp/bin/restic"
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
drop=$(grep -oE 'restic -r REPOSITORY forget --tag decolab --keep-tag[^`]*' "$t_root/RESTORE.md" | head -1)
same "RESTORE.md says how to drop v0.3.1's snapshots" "$([ -n "$drop" ] && echo yes)" yes
read -r -a drop_args <<<"${drop#restic -r REPOSITORY }" # split as a shell would
check "  that command runs" 0 "" -- env RESTIC_REPOSITORY="$repo" "$real_restic" "${drop_args[@]}"
same "  only the old snapshots are gone" "$(tags)" "decolab,decolab-complete"
check "  the documented restore still works" 0 "" -- restore "$t_tmp/restore"
same "  ... and brings the known file" "$(restored)" "$known"

t_finish
