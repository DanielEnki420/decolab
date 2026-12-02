#!/usr/bin/env bash
# Contract tests for the backup chain: backup.sh, verify-backup.sh,
# backup-usb.sh, backup-offsite.sh, check-restic-integrity.sh. The services'
# data are small real directories with real SQLite databases; docker, restic
# and curl are fakes (tests/script-env.sh).
# Single quotes around $… are intended: the fakes evaluate them.
# shellcheck disable=SC2016
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/script-env.sh
. "$t_root/tests/script-env.sh"

data=$t_tmp/data backups=$t_tmp/data/backups
export BACKUP_LOCK_WAIT_S=1

sql() { python3 -I -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.executescript(sys.argv[2]); c.commit(); c.close()' "$@"; }

make_data() {
  rm -rf "$data/pihole" "$data/vaultwarden" "$data/uptime-kuma" "$data/portainer"
  mkdir -p "$data/pihole/listsCache" "$data/pihole/gravity_backups" "$data/vaultwarden/attachments" \
    "$data/vaultwarden/icon_cache" "$data/uptime-kuma/upload" "$data/portainer"
  sql "$data/pihole/gravity.db" "CREATE TABLE adlist(address TEXT); INSERT INTO adlist VALUES('https://lists.example/hosts');"
  sql "$data/pihole/pihole-FTL.db" "CREATE TABLE queries(domain TEXT); INSERT INTO queries VALUES('private.example');"
  echo '[dns]' >"$data/pihole/pihole.toml"
  echo cache >"$data/pihole/listsCache/list.1"
  echo old >"$data/pihole/gravity_old.db"
  sql "$data/vaultwarden/db.sqlite3" "PRAGMA journal_mode=WAL; CREATE TABLE users(email TEXT); INSERT INTO users VALUES('a@example.org');"
  echo key >"$data/vaultwarden/rsa_key.pem"
  echo file >"$data/vaultwarden/attachments/1"
  echo icon >"$data/vaultwarden/icon_cache/x.png"
  sql "$data/uptime-kuma/kuma.db" "PRAGMA journal_mode=WAL; CREATE TABLE monitor(name TEXT); INSERT INTO monitor VALUES('BACKUP');"
  echo bolt >"$data/portainer/portainer.db"
}
make_data
printf 'DB_USERNAME=postgres\nDB_DATABASE_NAME=immich\nDB_PASSWORD=x\n' >"$t_tmp/secrets/immich.env"
chmod 600 "$t_tmp/secrets/immich.env"
dump='-- PostgreSQL database dump
COPY public.asset (id) FROM stdin;
1
\.
--
-- PostgreSQL database dump complete
--
'
export DUMP=$dump FAKE_DOCKER='case "$*" in *pg_dump*) printf "%s" "$DUMP" ;; esac'

latest() { find "$backups" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | tail -1; }
members() { tar -tzf "$(latest)/$1"; }

echo "sqlite snapshot"
snapshot() { python3 -I "$t_root/lib/sqlite_snapshot.py" "$@"; }
hold() { # DB SECONDS - another process keeps a write lock
  python3 -I -c 'import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], isolation_level=None)
c.execute("BEGIN EXCLUSIVE")
open(sys.argv[1] + ".held", "w").close()
time.sleep(float(sys.argv[2]))
c.execute("COMMIT")' "$1" "$2" &
  while [ ! -e "$1.held" ]; do sleep 0.05; done
}
# WAL databases (Vaultwarden, Kuma) never block a reader; gravity.db uses a
# rollback journal, and Pi-hole's weekly list update locks it.
g=$data/pihole/gravity.db
hold "$data/uptime-kuma/kuma.db" 2
check "a WAL database is copied while it is written" 0 "" -- snapshot "$data/uptime-kuma/kuma.db" "$t_tmp/snap0.db"
wait
hold "$g" 1
check "waits for a short write lock" 0 "" -- snapshot "$g" "$t_tmp/snap1.db"
wait
rm -f "$g.held"
hold "$g" 4
check "gives up on a lock that stays, loudly" 1 "still locked after 1 s" -- env SQLITE_SNAPSHOT_TIMEOUT_S=1 SQLITE_SNAPSHOT_PAUSE_S=0.1 python3 -I "$t_root/lib/sqlite_snapshot.py" "$g" "$t_tmp/snap2.db"
check "  ... and leaves no half copy" 1 "" -- test -e "$t_tmp/snap2.db"
wait
rm -f "$g.held" "$data/uptime-kuma/kuma.db.held"
python3 -I - "$t_tmp/bad.db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE t(a TEXT)")
c.execute("CREATE INDEX i ON t(a)")
c.executemany("INSERT INTO t VALUES(?)", [("row%05d" % i,) for i in range(3000)])
c.commit()
c.close()
f = open(sys.argv[1], "r+b")
pages = f.seek(0, 2) // 4096
f.seek(4096 * (pages - 2) + 200)
f.write(b"\xff" * 300)  # garbage in a real page: the copy is faithful, and damaged
f.close()
PY
check "a damaged database fails, with a short reason" 1 "integrity_check of the copy" -- snapshot "$t_tmp/bad.db" "$t_tmp/snap4.db"
same "  ... the reason fits a message" "$(snapshot "$t_tmp/bad.db" "$t_tmp/snap4.db" 2>&1 | wc -l | tr -d ' ')" "1"
check "  ... and no copy is left" 1 "" -- test -e "$t_tmp/snap4.db"
check "never creates a missing database" 1 "does not exist" -- snapshot "$t_tmp/none.db" "$t_tmp/snap3.db"
check "  ... at the source either" 1 "" -- test -e "$t_tmp/none.db"

echo "backup.sh"
export BACKUP_STAMP=2026-11-01_03-00
check "a healthy system: up" 0 "OK: 6 archives" -- script backup.sh
same "  Kuma got up" "$(kuma BACKUP | cut -d' ' -f1)" "up"
b=$(latest)
case ${b##*/} in *-incomplete | .partial*) t_fail "  folder is complete" "${b##*/}" ;; *) t_ok "  folder is complete" ;; esac
check "  pihole: gravity.db is in" 0 "pihole/gravity.db" -- members pihole.tar.gz
check "  pihole: no query history, no caches" 1 "" -- bash -c 'tar -tzf "$1" | grep -E "pihole-FTL|listsCache|gravity_old|gravity_backups"' _ "$b/pihole.tar.gz"
check "  vaultwarden: database, key, attachments" 0 "vaultwarden/attachments/1" -- members vaultwarden.tar.gz
check "  vaultwarden: no icon cache, no -wal" 1 "" -- bash -c 'tar -tzf "$1" | grep -E "icon_cache|db.sqlite3-"' _ "$b/vaultwarden.tar.gz"
check "  kuma database" 0 "uptime-kuma/kuma.db" -- members uptime-kuma.tar.gz
check "  config holds decolab.conf and the secrets" 0 "config/secrets/kuma-push.env" -- members config.tar.gz
mkdir -p "$t_tmp/out" && tar -xzf "$b/vaultwarden.tar.gz" -C "$t_tmp/out"
check "  the copied database has the data" 0 "a@example.org" -- python3 -I -c 'import sqlite3, sys; print(sqlite3.connect(sys.argv[1]).execute("select email from users").fetchone()[0])' "$t_tmp/out/vaultwarden/db.sqlite3"
same "  everything private to the user" "$(find "$backups" -perm -004 | wc -l | tr -d ' ')" "0"
check "  immich dump" 0 "" -- test -s "$b/immich-db.sql.gz"
same "  no partial folder left" "$(find "$backups" -name '.partial*' | wc -l | tr -d ' ')" "0"

export BACKUP_STAMP=2026-11-02_03-00
export DUMP='-- PostgreSQL database dump
COPY public.asset (id) FROM stdin;
1
'
check "a cut-off dump: down, folder incomplete" 1 "immich: the dump has no end mark" -- script backup.sh
same "  Kuma got down" "$(kuma BACKUP | cut -d' ' -f1)" "down"
check "  ... and a message" 0 "dump has no end mark" -- telegrams
check "  the folder is marked incomplete" 0 "" -- bash -c 'ls -d "$1"/*-incomplete' _ "$backups"
export DUMP=$dump

export BACKUP_STAMP=2026-11-03_03-00
mv "$data/vaultwarden" "$data/vaultwarden.away"
check "a missing source is an error, not a smaller backup" 1 "vaultwarden: $data/vaultwarden is missing" -- script backup.sh
mv "$data/vaultwarden.away" "$data/vaultwarden"

export BACKUP_STAMP=2026-11-03_03-01
printf 'not a database' >"$data/uptime-kuma/kuma.db"
check "a broken database is an error" 1 "uptime-kuma: consistent copy of kuma.db failed" -- script backup.sh
make_data

export BACKUP_STAMP=2026-11-03_03-02
rm "$data/portainer/portainer.db"
check "an archive without its core file is an error" 1 "portainer: archive is readable but has no portainer/portainer.db" -- script backup.sh
make_data

echo "  locking and rotation"
export FAKE_FLOCK_BUSY=1
check "another heavy job holds the lock: down, no folder" 1 "held the lock for too long" -- script backup.sh
unset FAKE_FLOCK_BUSY
mkdir -p "$backups/.partial-2026-01-01_03-00"
for d in 2026-01-0{1,2,3,4,5,6,7,8,9}_03-00; do mkdir -p "$backups/$d"; done
export BACKUP_STAMP=2026-11-04_03-00
sed 's/^BACKUP_KEEP_DAYS=.*/BACKUP_KEEP_DAYS=3/' "$DECOLAB_CONF" >"$t_tmp/keep3.conf"
check "rotation keeps the newest by count" 0 "OK:" -- env DECOLAB_CONF="$t_tmp/keep3.conf" "$t_root/scripts/backup.sh"
same "  three complete backups left" "$(find "$backups" -mindepth 1 -maxdepth 1 -type d -name '20*_[0-9][0-9]-[0-9][0-9]' | wc -l | tr -d ' ')" "3"
check "  the new one is among them" 0 "" -- test -d "$(latest)"
same "  the killed run was removed" "$(find "$backups" -name '.partial*' | wc -l | tr -d ' ')" "0"
check "  incomplete ones stay for inspection" 0 "" -- bash -c 'ls -d "$1"/*-incomplete' _ "$backups"
check "as root it refuses" 1 "not as root" -- env FAKE_ID_U=0 bash -c 'id() { [ "$1" = -u ] && echo "$FAKE_ID_U" || command id "$@"; }; export -f id; "$1"' _ "$t_root/scripts/backup.sh"

echo "verify-backup.sh"
rm -rf "$backups"
now_stamp=$(date +%Y-%m-%d_%H-%M)
BACKUP_STAMP=$now_stamp script backup.sh >/dev/null
check "a fresh complete backup: up" 0 "OK: 6 archives complete and readable" -- script verify-backup.sh
same "  Kuma got up" "$(kuma VERIFY | cut -d' ' -f1)" "up"
b=$backups/$now_stamp
cp "$b/vaultwarden.tar.gz" "$t_tmp/vw.keep"
mkdir -p "$t_tmp/vwx/vaultwarden" && echo x >"$t_tmp/vwx/vaultwarden/rsa_key.pem"
tar -C "$t_tmp/vwx" -czf "$b/vaultwarden.tar.gz" vaultwarden && chmod 600 "$b/vaultwarden.tar.gz"
check "a valid archive without its database: down" 1 "vaultwarden.tar.gz has no vaultwarden/db.sqlite3" -- script verify-backup.sh
same "  Kuma got down" "$(kuma VERIFY | cut -d' ' -f1)" "down"
check "  ... and a message" 0 "has no vaultwarden/db.sqlite3" -- telegrams
printf 'garbage' >"$b/vaultwarden.tar.gz"
check "a damaged archive: down" 1 "UNREADABLE: vaultwarden.tar.gz" -- script verify-backup.sh
cp "$t_tmp/vw.keep" "$b/vaultwarden.tar.gz"
rm "$b/uptime-kuma.tar.gz"
check "a missing archive: down" 1 "MISSING: uptime-kuma.tar.gz" -- script verify-backup.sh
sed 's/^MODULE_UPTIME_KUMA=.*/MODULE_UPTIME_KUMA=no/' "$DECOLAB_CONF" >"$t_tmp/nokuma.conf"
check "  ... not expected when the module is off" 0 "OK:" -- env DECOLAB_CONF="$t_tmp/nokuma.conf" "$t_root/scripts/verify-backup.sh"
check "a second run in the same minute refuses" 1 "exists" -- env BACKUP_STAMP="$now_stamp" "$t_root/scripts/backup.sh"
rm -rf "$b" && BACKUP_STAMP=$now_stamp script backup.sh >/dev/null
printf 'NEW=1\n' >"$t_tmp/secrets/new.env" && chmod 600 "$t_tmp/secrets/new.env"
check "a secret that is not in the backup: down" 1 "config.tar.gz has no config/secrets/new.env" -- script verify-backup.sh
rm "$t_tmp/secrets/new.env"
chmod 644 "$b/config.tar.gz"
check "readable by everyone: down" 1 "readable by every user" -- script verify-backup.sh
chmod 600 "$b/config.tar.gz"
mkdir "$backups/duckdns-cleanup"
check "a foreign folder is reported" 1 "does not belong in $backups: duckdns-cleanup" -- script verify-backup.sh
rmdir "$backups/duckdns-cleanup"
mkdir "$backups/2099-01-01_03-00-incomplete"
check "a newer incomplete run: down" 1 "2099-01-01_03-00-incomplete ended with errors" -- script verify-backup.sh
rmdir "$backups/2099-01-01_03-00-incomplete"
old=$(python3 -I -c 'import datetime; print((datetime.datetime.now() - datetime.timedelta(hours=27)).strftime("%Y-%m-%d_%H-%M"))')
mv "$b" "$backups/$old"
check "older than 26 hours: down" 1 "is 27 hours old" -- script verify-backup.sh
rm -rf "$backups"
check "no backup at all: down" 1 "no complete backup" -- script verify-backup.sh

echo "backup-usb.sh"
usb=$t_tmp/usb
sed "s#^USB_BACKUP_DIR=.*#USB_BACKUP_DIR=$usb#" "$DECOLAB_CONF" >"$t_tmp/usb.conf"
usb_run() { env DECOLAB_CONF="$t_tmp/usb.conf" DECOLAB_TEST_SAME_DEVICE=1 "$@" "$t_root/scripts/backup-usb.sh" </dev/null; } # [VAR=value...]
: >"$FAKE_CURL_LOG"
check "switched off: quiet" 0 "USB copy is off" -- script backup-usb.sh
same "  ... no push" "$(kuma USB)" ""
mkdir -p "$usb"
check "no marker (disk not mounted): down, nothing written" 1 "disk not plugged in or not mounted" -- usb_run
check "  ... nothing written" 1 "" -- test -e "$usb/daily"
touch "$usb/.decolab-usb-backup"
check "same file system as the backup: down" 1 "same file system" -- usb_run DECOLAB_TEST_SAME_DEVICE=0
BACKUP_STAMP=$now_stamp script backup.sh >/dev/null
mkdir -p "$data/nas" "$data/immich/library/upload/u1" "$data/immich/library/profile" "$data/immich/library/thumbs"
echo photo >"$data/immich/library/upload/u1/a.jpg"
echo doc >"$data/nas/doc.txt"
echo thumb >"$data/immich/library/thumbs/t.webp"
if rsync --version 2>/dev/null | grep -q 'version 3'; then
  check "a real copy: up" 0 "OK: copy up to date" -- usb_run
  same "  Kuma got up" "$(kuma USB | cut -d' ' -f1)" "up"
  check "  the nightly backup is there" 0 "" -- test -s "$usb/daily/$now_stamp/config.tar.gz"
  check "  photos and the share are there" 0 "" -- test -s "$usb/immich/upload/u1/a.jpg" -a -s "$usb/nas/doc.txt"
  check "  no thumbnails" 1 "" -- test -e "$usb/immich/thumbs"
  rm "$data/nas/doc.txt"
  echo doc2 >"$data/nas/other.txt"
  check "a deleted file is mirrored" 0 "OK:" -- usb_run
  check "  ... gone from the mirror" 1 "" -- test -e "$usb/nas/doc.txt"
  check "  ... but kept in deleted/" 0 "doc" -- bash -c 'cat "$1"/deleted/*/nas/doc.txt' _ "$usb"
else
  echo "  note: no rsync 3 here (macOS has openrsync), real copies are tested on Linux"
  rs=$t_tmp/rsync-fake
  mkdir -p "$rs" && printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/rsync.log"\n' "$t_tmp" >"$rs/rsync" && chmod +x "$rs/rsync"
  check "copies (arguments only): up" 0 "OK: copy up to date" -- usb_run PATH="$rs:$PATH"
  check "  nightly backups without --delete, without killed runs" 0 "" -- grep -x -- "-a --exclude=.partial-\* $backups/ $usb/daily/" "$t_tmp/rsync.log"
  check "  the share with --delete and a backup dir" 0 "" -- grep -E -- "^-a --delete --backup --backup-dir=$usb/deleted/[0-9_-]+/nas $data/nas/ $usb/nas/$" "$t_tmp/rsync.log"
  check "  photos, not thumbnails" 1 "" -- grep -E "thumbs|encoded-video" "$t_tmp/rsync.log"
fi
mkdir -p "$usb/nas" && echo keep >"$usb/nas/keep.txt"
rm -rf "$data/nas" && mkdir -p "$data/nas"
check "an empty source never empties the mirror" 1 "nas: $data/nas is EMPTY but the copy is not" -- usb_run PATH="${rs:-/nonexistent}:$PATH"
check "  ... the copy is still there" 0 "keep" -- cat "$usb/nas/keep.txt"
mkdir -p "$t_tmp/hostdir" && echo x >"$t_tmp/hostdir/file"
rm -rf "$data/nas" && ln -s "$t_tmp/hostdir" "$data/nas"
: >"$t_tmp/rsync.log"
check "a source swapped for a link is not followed" 1 "nas: $data/nas is a link, not a folder: not copied" -- usb_run PATH="${rs:-/nonexistent}:$PATH"
check "  ... rsync never got it" 1 "" -- grep -qF -- " $data/nas/ " "$t_tmp/rsync.log"
rm -f "$data/nas" && mkdir -p "$data/nas"

echo "backup-offsite.sh"
sed 's#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=sftp:backup@storage.example.com:/decolab#' "$DECOLAB_CONF" >"$t_tmp/restic.conf"
export FAKE_RESTIC_LOG=$t_tmp/restic.log OFFSITE_PAUSE_S=0
off_run() { env DECOLAB_CONF="$t_tmp/restic.conf" "$@" "$t_root/scripts/backup-offsite.sh" </dev/null; } # [VAR=value...]
# restic: backup fails BACKUP_FAILS times, the rest as told
# restic, as the fake sees it: the history (SNAPSHOTS, "snapshots --tag
# decolab") holds one complete snapshot 5a1b of host pi; this run's snapshot
# is 9new: "backup --json" reports it (NEW_ID), "snapshots 9new" shows it on
# host NEW_HOST (pi), "snapshots --tag decolab-unconfirmed/-partial" lists NEW.
# "ls [--json] 9new DIR" lists the real DIR, as restic would have read it; "ls OTHER
# DIR" says LS_OUT. SNAPSHOTS_ERR: the history comes with a complaint on stderr
# and rc 0. BACKUP_MOVE=PATH: PATH leaves while restic starts (to PATH.raced);
# BACKUP_REPLACE=file|link: a file or a link to it takes its place. "ls
# --json" says each entry's type (on 9new as found on disk; in LS_OUT the
# listed DIR itself is a dir, everything else a file).
restic_says() {
  export FAKE_RESTIC='case $1 in
    backup) [ -z "${BACKUP_RC:-}" ] || exit "$BACKUP_RC"
      n=$(grep -c "^backup" "$FAKE_RESTIC_LOG"); [ "$n" -gt "${BACKUP_FAILS:-0}" ] || exit 1
      [ -z "${BACKUP_MOVE:-}" ] || mv "$BACKUP_MOVE" "$BACKUP_MOVE.raced"
      case ${BACKUP_REPLACE:-} in
        file) echo x >"$BACKUP_MOVE" ;;
        link) ln -s "$BACKUP_MOVE.raced" "$BACKUP_MOVE" ;;
      esac
      echo "{\"message_type\":\"status\",\"percent_done\":1}"
      echo "{\"message_type\":\"summary\",\"files_new\":2,\"snapshot_id\":\"${NEW_ID-9new}\"}" ;;
    forget) exit "${FORGET_RC:-0}" ;;
    tag) exit "${TAG_RC:-0}" ;;
    snapshots) [ -z "${SNAPSHOTS_RC:-}" ] || exit "$SNAPSHOTS_RC"
      case "$2" in --*) ;; *)
        printf "[{\"id\":\"%s\",\"hostname\":\"%s\",\"time\":\"2026-11-05T04:10:00Z\",\"tags\":[\"decolab\"]}]" "$2" "${NEW_HOST:-pi}"
        exit ;;
      esac
      case "$3" in
        decolab-unconfirmed|decolab-partial)
          new="[{\"id\":\"9new\",\"hostname\":\"pi\",\"time\":\"2026-11-05T04:10:00Z\",\"tags\":[\"decolab\",\"$3\"]}]"
          printf "%s" "${NEW-$new}" ;;
        *) one="[{\"id\":\"5a1b\",\"hostname\":\"pi\",\"time\":\"2026-11-04T04:10:00Z\",\"tags\":[\"decolab\",\"decolab-complete\"]}]"
          [ -z "${SNAPSHOTS_ERR:-}" ] || echo "Ignoring \"0f0f\": failed to load snapshot" >&2
          printf "%s" "${SNAPSHOTS-$one}" ;;
      esac ;;
    dump) if [ -n "${DUMP_WRONG:-}" ]; then echo other; else cat "${@: -1}"; fi ;;
    ls) [ -z "${LS_RC:-}" ] || exit "$LS_RC"
      json=; if [ "$2" = --json ]; then json=1; shift; fi
      if [ "$2" = 9new ]; then list=$(find "$3" 2>/dev/null || :); else list=${LS_OUT-}; fi
      [ -n "$json" ] || { printf "%s\n" "$list"; exit 0; }
      echo "{\"id\":\"$2\",\"paths\":[],\"struct_type\":\"snapshot\"}"
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        if [ "$2" = 9new ]; then
          if [ -L "$p" ]; then t=symlink; elif [ -d "$p" ]; then t=dir; else t=file; fi
        elif [ "$p" = "$3" ]; then t=dir; else t=file; fi
        echo "{\"name\":\"n\",\"type\":\"$t\",\"path\":\"$p\",\"struct_type\":\"node\"}"
      done <<<"$list" ;;
    check) printf "%s\n" "${CHECK_OUT-no errors were found}"; exit "${CHECK_RC:-0}" ;;
  esac'
}
restic_says
: >"$FAKE_CURL_LOG"
check "switched off: quiet" 0 "off-site backup is off" -- script backup-offsite.sh
same "  ... no push" "$(kuma OFFSITE)" ""
check "no restic password: down" 1 "restic password" -- off_run
printf 'pw\n' >"$t_tmp/secrets/restic-password" && chmod 600 "$t_tmp/secrets/restic-password"
rm -rf "$data/nas" && mkdir -p "$data/nas" && echo doc >"$data/nas/doc.txt"
: >"$FAKE_RESTIC_LOG"
check "a good run: up" 0 "OK: snapshot of $now_stamp" -- off_run
same "  Kuma got up" "$(kuma OFFSITE | cut -d' ' -f1)" "up"
check "  the consistent local backup, photos and share" 0 "" -- grep -x -- "backup --json --tag decolab --tag decolab-unconfirmed --exclude-caches $backups/$now_stamp $data/immich/library/upload $data/immich/library/profile $data/nas" "$FAKE_RESTIC_LOG"
check "  read back from this run's snapshot" 0 "" -- grep -x -- "dump 9new $backups/$now_stamp/config.tar.gz" "$FAKE_RESTIC_LOG"
check "  its content checked in the snapshot, not on the disk" 0 "" -- grep -x -- "ls --json 9new $data/nas" "$FAKE_RESTIC_LOG"
check "  then tagged complete" 0 "" -- grep -x -- "tag --add decolab-complete --remove decolab-unconfirmed 9new" "$FAKE_RESTIC_LOG"
same "  in this order: back up, read back, tag, prune" "$(grep -v '^ls \|^snapshots --tag decolab --json$' "$FAKE_RESTIC_LOG" | cut -d' ' -f1 | tr '\n' ' ')" "backup snapshots dump tag forget "
check "  never a live database directory" 1 "" -- grep -E "^backup .*($data/pihole|$data/vaultwarden|$data/uptime-kuma|immich/postgres|thumbs)" "$FAKE_RESTIC_LOG"
# --group-by host,tags: restic groups by host,paths by default, so a changed
# folder list starts a new group and the old one never expires. Only the three
# status tags: v0.3.1's snapshots (only "decolab") are never pruned here.
check "  retention: this host only, status tags only, grouped by host and tag" 0 "" -- grep -x -- "forget --host pi --tag decolab-complete --tag decolab-partial --tag decolab-unconfirmed --group-by host,tags --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune" "$FAKE_RESTIC_LOG"
# a missing source is no green run, and no prune: every snapshot without it
# would count as a keeper, and the last ones with it would expire
mv "$data/nas" "$data/nas.away"
: >"$FAKE_RESTIC_LOG"
check "the share is missing: down, named" 1 "WITHOUT these folders: $data/nas." -- off_run
same "  Kuma got down" "$(kuma OFFSITE | cut -d' ' -f1)" "down"
check "  ... and a message" 0 "WITHOUT these folders" -- telegrams
check "  the rest is still copied, tagged partial" 0 "" -- grep -x -- "backup --json --tag decolab --tag decolab-partial --exclude-caches $backups/$now_stamp $data/immich/library/upload $data/immich/library/profile" "$FAKE_RESTIC_LOG"
check "  ... and read back" 0 "" -- grep -q "^dump " "$FAKE_RESTIC_LOG"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "  never tagged complete" 1 "" -- grep -q "^tag --add decolab-complete" "$FAKE_RESTIC_LOG"
mv "$data/nas.away" "$data/nas"
mv "$data/immich/library/upload" "$data/upload.away"
check "the photo originals are missing: down" 1 "WITHOUT these folders: $data/immich/library/upload." -- off_run
mv "$data/upload.away" "$data/immich/library/upload"
mv "$data/nas" "$data/nas.away" && ln -s "$data/immich/library/profile" "$data/nas"
check "the share swapped for a link: down" 1 "$data/nas (a link, not a folder)" -- off_run
rm -f "$data/nas" && mv "$data/nas.away" "$data/nas"
# an empty folder: missing if the last complete snapshot had files in it (a
# disk not mounted), normal on a new system
mv "$data/nas" "$data/nas.away" && mkdir "$data/nas"
: >"$FAKE_RESTIC_LOG"
check "the share is empty, the last complete snapshot had files: down" 1 "$data/nas (EMPTY, the off-site copy has files in it)" -- off_run LS_OUT="$data/nas
$data/nas/doc.txt
"
check "  says what to do if it is empty on purpose" 0 "touch DIR/.decolab-keep" -- printf '%s' "$out"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "  compared with the last complete snapshot" 0 "" -- grep -x -- "ls --json 5a1b $data/nas" "$FAKE_RESTIC_LOG"
check "  the snapshot retagged partial" 0 "" -- grep -x -- "tag --add decolab-partial --remove decolab-unconfirmed 9new" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "the share is empty, the history cannot be read: down" 1 "$data/nas (EMPTY, and the snapshot history cannot be read in full)" -- off_run SNAPSHOTS_RC= FAKE_RESTIC="case \"\$*\" in \"snapshots --tag decolab --json\") exit 1 ;; esac
$FAKE_RESTIC"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "the share is empty, the history comes with an error and rc 0: down" 1 "$data/nas (EMPTY, and the snapshot history cannot be read in full)" -- off_run SNAPSHOTS_ERR=1 LS_OUT="$data/nas
"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "the new snapshot cannot be listed: down" 1 "$data/nas (cannot be listed in the new snapshot)" -- off_run LS_RC=1
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "the share is empty, as it was before: up" 0 "OK: snapshot" -- off_run LS_OUT="$data/nas
"
# another host's snapshots say nothing about this host's disks
other='[{"id":"5a1b","hostname":"pi","time":"2026-11-03T04:10:00Z","tags":["decolab","decolab-complete"]},
{"id":"o1","hostname":"other","time":"2026-11-04T04:10:00Z","tags":["decolab","decolab-complete"]}]'
: >"$FAKE_RESTIC_LOG"
check "the share is empty; compared with this host's complete snapshot, not another's" 1 "$data/nas (EMPTY" -- off_run SNAPSHOTS="$other" LS_OUT="$data/nas
$data/nas/doc.txt
"
check "  never with the other host's" 1 "" -- grep -q "^ls --json o1 " "$FAKE_RESTIC_LOG"
rmdir "$data/nas" && mv "$data/nas.away" "$data/nas"
: >"$FAKE_RESTIC_LOG"
check "library/ is optional (Immich's storage template off): up" 0 "OK: snapshot" -- off_run
same "  Kuma up again" "$(kuma OFFSITE | cut -d' ' -f1)" "up"
check "  ... and pruned" 0 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "  a full folder is not compared with the history" 1 "" -- grep -q "^ls --json 5a1b .*$data/nas$" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "library/ gone, the last complete snapshot had files in it: down" 1 "$data/immich/library/library (GONE, the off-site copy has files in it)" -- off_run LS_OUT="$data/immich/library/library
$data/immich/library/library/1.jpg
"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "two failed attempts, the third works: up" 0 "attempt 3 of 3" -- off_run BACKUP_FAILS=2
: >"$FAKE_RESTIC_LOG"
check "three failed attempts: down" 1 "restic backup failed 3 times" -- off_run BACKUP_FAILS=3
check "  ... and a message" 0 "failed 3 times" -- telegrams
: >"$FAKE_RESTIC_LOG"
check "no repository (restic rc 10): down, says restic init" 1 "create it once with restic init" -- off_run BACKUP_RC=10
same "  ... at once, without more attempts" "$(grep -c "^backup" "$FAKE_RESTIC_LOG")" 1
check "forget/prune fails: down" 1 "forget/prune failed" -- off_run FORGET_RC=1
: >"$FAKE_RESTIC_LOG"
check "the complete tag cannot be set: down" 1 "cannot be tagged decolab-complete" -- off_run TAG_RC=1
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "the snapshot list cannot be read after the backup: down" 1 "snapshot list cannot be read" -- off_run SNAPSHOTS_RC=1
check "restic does not say which snapshot it made: down" 1 "does not say which snapshot it made" -- off_run NEW_ID=
# another host's snapshot, made while this one ran, is newer: the id comes
# from this run's own restic backup, never from "the newest in the list"
racing='[{"id":"9new","hostname":"pi","time":"2026-11-05T04:10:00Z","tags":["decolab","decolab-unconfirmed"]},
{"id":"o9","hostname":"other","time":"2026-11-05T04:11:00Z","tags":["decolab","decolab-unconfirmed"]}]'
: >"$FAKE_RESTIC_LOG"
check "another host's newer snapshot in the list: up" 0 "OK: snapshot" -- off_run NEW="$racing"
check "  this run's snapshot tagged complete" 0 "" -- grep -x -- "tag --add decolab-complete --remove decolab-unconfirmed 9new" "$FAKE_RESTIC_LOG"
check "  never the other host's" 1 "" -- grep -E "^(tag|dump|ls|ls --json) o9( |$)" "$FAKE_RESTIC_LOG"
# a folder that leaves while restic starts is not in the snapshot at all:
# with no files in the history (a first backup) it must not pass as "empty"
: >"$FAKE_RESTIC_LOG"
check "the share leaves while restic starts, first backup: down" 1 "$data/nas (NOT IN the new snapshot as a folder" -- off_run BACKUP_MOVE="$data/nas"
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
check "  never tagged complete" 1 "" -- grep -q "^tag --add decolab-complete" "$FAKE_RESTIC_LOG"
mv "$data/nas.raced" "$data/nas"
# a file or a link in its place is in the snapshot, but it is not the share
for kind in file link; do
  : >"$FAKE_RESTIC_LOG"
  check "a $kind takes the share's place while restic starts, first backup: down" 1 "$data/nas (NOT IN the new snapshot as a folder" -- off_run BACKUP_MOVE="$data/nas" BACKUP_REPLACE=$kind
  check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
  check "  never tagged complete" 1 "" -- grep -q "^tag --add decolab-complete" "$FAKE_RESTIC_LOG"
  rm -f "$data/nas" && mv "$data/nas.raced" "$data/nas"
done
: >"$FAKE_RESTIC_LOG"
check "read-back differs: down" 1 "read-back failed" -- off_run DUMP_WRONG=1
check "  never tagged complete, nothing pruned" 1 "" -- grep -qE "^(tag|forget)" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "a good run with an error in the history: down before any prune" 1 "cannot be read in full" -- off_run SNAPSHOTS_ERR=1
check "  nothing pruned" 1 "" -- grep -q "^forget" "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "a good run does not drop snapshots one by one when nothing is old" 0 "OK: snapshot" -- off_run
check "  ... no forget by id" 1 "" -- grep -E "^forget [0-9a-z]+$" "$FAKE_RESTIC_LOG"
# partial and unconfirmed groups get nothing new: this host's older than its
# oldest complete snapshot go; v0.3.1's (only "decolab") and other hosts' stay
hist='[{"id":"l1","hostname":"pi","time":"2026-10-01T04:10:00Z","tags":["decolab"]},
{"id":"x1","hostname":"other","time":"2026-10-15T04:10:00Z","tags":["decolab","decolab-partial"]},
{"id":"p1","hostname":"pi","time":"2026-11-01T04:10:00Z","tags":["decolab","decolab-partial"]},
{"id":"u1","hostname":"pi","time":"2026-11-02T02:00:00Z","tags":["decolab","decolab-unconfirmed"]},
{"id":"c1","hostname":"pi","time":"2026-11-02T04:10:00.123456789+01:00","tags":["decolab","decolab-complete"]},
{"id":"p2","hostname":"pi","time":"2026-11-03T04:10:00Z","tags":["decolab","decolab-partial"]},
{"id":"u9","hostname":"pi","time":"2026-11-04T04:10:00Z","tags":["decolab","decolab-unconfirmed"]}]'
: >"$FAKE_RESTIC_LOG"
check "partial snapshots older than the oldest complete one: dropped" 0 "OK: snapshot" -- off_run SNAPSHOTS="$hist"
check "  exactly those of this host" 0 "" -- grep -x "forget p1 u1" "$FAKE_RESTIC_LOG"
check "  before the prune" 0 "" -- awk '/^forget p1/{a=NR} /^forget --host/{b=NR} END{exit !(a && b && a < b)}' "$FAKE_RESTIC_LOG"
: >"$FAKE_RESTIC_LOG"
check "dropping them fails: down" 1 "cannot drop the partial snapshots" -- off_run SNAPSHOTS="$hist" FAKE_RESTIC="case \$1 in forget) [ \$2 = --host ] || exit 1 ;; esac
$FAKE_RESTIC"
check "  nothing pruned" 1 "" -- grep -q "^forget --host" "$FAKE_RESTIC_LOG"
mv "$backups" "$backups.away"
check "no complete local backup: down" 1 "no complete local backup" -- off_run
mv "$backups.away" "$backups"

echo "check-restic-integrity.sh"
chk_run() { env DECOLAB_CONF="$t_tmp/restic.conf" "$@" "$t_root/scripts/check-restic-integrity.sh" </dev/null; } # [VAR=value...]
check "switched off: quiet" 0 "off-site backup is off" -- script check-restic-integrity.sh
check "repository without errors: up" 0 "repository without errors: 1 snapshots, 5% of the data read back" -- chk_run
same "  Kuma got up" "$(kuma RESTIC | cut -d' ' -f1)" "up"
check "  reads data back, not only the structure" 0 "" -- grep -x -- "check --read-data-subset=5%" "$FAKE_RESTIC_LOG"
check "an empty repository is no success" 1 "NO snapshot tagged decolab" -- chk_run SNAPSHOTS='[]'
check "check fails: down" 1 "restic check rc=1" -- chk_run CHECK_RC=1 CHECK_OUT="pack 1a2b: not referenced"
check "rc 0 without the all-clear: down" 1 "without 'no errors were found'" -- chk_run CHECK_OUT="warning: something"
check "  ... and a message" 0 "without 'no errors were found'" -- telegrams

t_finish
