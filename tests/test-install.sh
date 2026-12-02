#!/usr/bin/env bash
# Contract tests for install.sh: a foreign configuration (user, paths and
# network of nobody real), every host path below $t_tmp/root, host commands
# as stubs. What a real host adds (owners, sudo, systemd) is the VM probe's
# job (package G); here: the plan, the checks, the secrets, the record of
# written files, and that a second run changes nothing.
# shellcheck disable=SC2016 # single-quoted fake code is evaluated by the fakes
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

me=$(id -un)
gid=$(id -g)
stub=$t_tmp/bin
mkdir -p "$stub"
export PATH="$stub:$t_root/tests/fakes:$PATH"

# Host programs: present, doing nothing. argon2 answers like the real one.
for c in arp-scan logrotate unattended-upgrade librespeed-cli rsync restic \
  systemd-tmpfiles udevadm sysctl lsusb nvme upsc upsd i2cdetect nft; do
  printf '#!/bin/sh\necho "${0##*/} $*" >>"%s"\n' "$t_tmp/host.log" >"$stub/$c"
done
cat >"$stub/argon2" <<'EOF'
#!/bin/sh
# argon2 SALT -e -id ...: hash of stdin, encoded
printf '$argon2id$v=19$m=65540,t=3,p=4$%s$%s\n' "$1" "$(cat | shasum -a 256 | cut -c1-43)"
EOF
cat >"$stub/visudo" <<'EOF'
#!/bin/sh
# FAKE_VISUDO_BAD: a file name part that visudo rejects
case "$*" in *"${FAKE_VISUDO_BAD:-nothing-is-bad}"*) echo "syntax error" >&2; exit 1 ;; esac
exit 0
EOF
cat >"$stub/getent" <<'EOF'
#!/bin/sh
# the docker group as the test says; anything else as the host says (a
# host with private groups, like Debian's, must stay one in the tests)
if [ "$1 $2" = "group docker" ]; then
  printf 'docker:x:%s:%s\n' "${FAKE_DOCKER_GID}" "${FAKE_DOCKER_MEMBERS}"
elif [ -x /usr/bin/getent ]; then
  exec /usr/bin/getent "$@"
else
  exit 2
fi
EOF
cat >"$stub/ss" <<'EOF'
#!/bin/sh
# ss -Hlntu "sport = :N": a listener on N if N is in FAKE_SS_PORTS
for a in "$@"; do n=${a##*:}; done
case " ${FAKE_SS_PORTS:-} " in *" $n "*) echo "tcp LISTEN 0 4096 127.0.0.53%lo:$n 0.0.0.0:*" ;; esac
EOF
cat >"$stub/findmnt" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_FINDMNT:-/dev/nvme0n1p1}"
EOF
chmod +x "$stub"/*

export FAKE_DOCKER_GID=$gid FAKE_DOCKER_MEMBERS=$me
export FAKE_DOCKER_LOG=$t_tmp/docker.log
export FAKE_DOCKER_POOLS='[{"Base":"10.210.0.0/16","Size":24}]'
export FAKE_DOCKER_DRIVER='[["Backing Filesystem","extfs"],["Supports d_type","true"]]'
export FAKE_DOCKER='case "$*" in
  "compose version --short") echo 2.29.1 ;;
  info) echo ok ;;
  "info --format {{json .DefaultAddressPools}}") echo "$FAKE_DOCKER_POOLS" ;;
  "info --format {{json .DriverStatus}}") echo "$FAKE_DOCKER_DRIVER" ;;
  "info --format {{.ServerVersion}}") echo "${FAKE_DOCKER_VERSION:-29.1.2}" ;;
  inspect\ -f*) echo "running none 0" ;;
  inspect*) exit 1 ;;
  *"config --format json") echo "{\"services\":{}}" ;;
esac'
export FAKE_SYSTEMCTL_DIR=$t_tmp/units
export FAKE_SYSTEMCTL='mkdir -p "$FAKE_SYSTEMCTL_DIR"
case $1 in
  is-active) [ "$2" = systemd-resolved ] && [ -n "${FAKE_RESOLVED:-}" ] && { echo active; exit 0; }
    [ "$2" = decolab-panel.service ] && [ -n "${FAKE_PANEL_ACTIVE:-}" ] && { echo active; exit 0; }
    [ "$2" = ufw ] && [ -n "${FAKE_UFW:-}" ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
  is-enabled) if [ -e "$FAKE_SYSTEMCTL_DIR/$2" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  enable) touch "$FAKE_SYSTEMCTL_DIR/$2" ;;
esac
echo "$*" >>"$FAKE_SYSTEMCTL_DIR/log"'
tsjson() { printf '{"BackendState":"Running","Self":{"DNSName":"decolab.%s.ts.net."}}' "$1"; }
export FAKE_TAILSCALE_JSON
FAKE_TAILSCALE_JSON=$(tsjson tail1234)
export INSTALL_SUDO="" INSTALL_ASK=0 INSTALL_HEALTH_WAIT_S=1 INSTALL_SETTLE_S=0 INSTALL_STEP_S=1
export INSTALL_DETECT_HW_FAN=no INSTALL_DETECT_HW_OLED=no INSTALL_DETECT_HW_NVME=no INSTALL_DETECT_HW_UPS=no

# box NAME [SED-EXPR...] - a fresh host: config from the example with
# everything below $t_tmp/NAME; sets B (the box) and the DECOLAB_* paths
box() {
  B=$t_tmp/$1
  shift
  rm -rf "$B"
  mkdir -p "$B/root" "$B/log" "$B/state" "$B/run" "$B/textfile"
  export INSTALL_ROOT=$B/root DECOLAB_LOG_DIR=$B/log DECOLAB_STATE_DIR=$B/state
  export DECOLAB_RUN_DIR=$B/run DECOLAB_TEXTFILE_DIR=$B/textfile DECOLAB_CONF=$B/decolab.conf
  local args=(-e "s#^DECOLAB_USER=.*#DECOLAB_USER=$me#" -e "s#^DECOLAB_DIR=.*#DECOLAB_DIR=$t_root#"
    -e "s#^DATA_DIR=.*#DATA_DIR=$B/data#" -e "s#^SECRETS_DIR=.*#SECRETS_DIR=$B/secrets#"
    -e "s#^BACKUP_DIR=.*#BACKUP_DIR=$B/data/backups#")
  local e
  for e in "$@"; do args+=(-e "$e"); done
  sed "${args[@]}" "$t_root/decolab.conf.example" >"$DECOLAB_CONF"
  : >"$FAKE_DOCKER_LOG"
  rm -rf "$FAKE_SYSTEMCTL_DIR"
}
inst() { "$t_root/install.sh" "$@" </dev/null; }
# tree - every file of the box with its checksum and mode (logs aside)
tree() {
  (cd "$B" && find . -path ./log -prune -o -type f -print | sort | while read -r f; do
    printf '%s %s %s\n' "$f" "$(shasum -a 256 <"$f" | cut -c1-16)" "$(find "$f" -prune -perm 600 | wc -l | tr -d ' ')$(find "$f" -prune -perm 644 | wc -l | tr -d ' ')"
  done)
}

echo "dry run with a foreign configuration"
box dry
check "dry run passes" 0 "Dry run: nothing was changed" -- inst --dry-run --fresh
check "  lists the host files" 0 "new       $B/root/etc/tmpfiles.d/decolab.conf" -- printf '%s' "$out"
check "  names the schedules" 0 "$B/root/etc/cron.d/decolab-root" -- printf '%s' "$out"
check "  names the stacks" 0 "pull, then start: core immich vaultwarden uptime-kuma" -- printf '%s' "$out"
check "  plans the secrets" 0 "new       immich.env (generated)" -- printf '%s' "$out"
same "  writes nothing" "$(find "$B/root" "$B/state" -type f | wc -l | tr -d ' ')" 0
check "  creates no secrets directory" 1 "" -- test -e "$B/secrets"
check "  no docker change" 1 "" -- grep -E 'pull|up -d' "$FAKE_DOCKER_LOG"
check "  no log file" 1 "" -- sh -c "ls '$B/log'/install-* 2>/dev/null | grep ."
check "first run needs a mode" 1 "say --fresh" -- inst --dry-run

echo "the checks stop a real run before any change"
box checks
FAKE_DOCKER_GID=4711 FAKE_DOCKER_MEMBERS=nobody check "not in the docker group" 1 "usermod -aG docker $me" -- inst --fresh
FAKE_DOCKER_GID=4711 check "in the group, but not in this session" 1 "log out and in again" -- inst --fresh
same "  nothing written" "$(find "$B/root" "$B/state" -type f | wc -l | tr -d ' ')" 0
check "  no secrets directory" 1 "" -- test -e "$B/secrets"
# hidden from PATH, the fake and a real one alike (an installed host has it)
mv "$stub/arp-scan" "$t_tmp/arp-scan.away"
nopath=$(printf '%s' "$PATH" | tr ':' '\n' | while read -r d; do [ -x "$d/arp-scan" ] || printf '%s:' "$d"; done)
PATH=${nopath%:} INSTALL_SBIN_PATH="" check "a missing program names the apt command" 1 "sudo apt install arp-scan" -- inst --fresh
mv "$t_tmp/arp-scan.away" "$stub/arp-scan"
mv "$stub/upsd" "$t_tmp/upsd.away"
INSTALL_DETECT_HW_UPS=yes check "UPS found: NUT is needed" 1 "nut-server" -- inst --dry-run --fresh
mv "$t_tmp/upsd.away" "$stub/upsd"
FAKE_TAILSCALE_JSON=$(tsjson tail9999) check "another tailnet" 1 "TAILNET_NAME is tail1234" -- inst --fresh
FAKE_TAILSCALE_JSON='{"BackendState":"Stopped"}' check "Tailscale not connected" 1 "not connected (Stopped)" -- inst --fresh
INSTALL_DETECT_HW_NVME=yes FAKE_FINDMNT=/dev/mmcblk0p2 check "NVMe there, data disk not mounted" 1 "not on the NVMe disk" -- inst --fresh
FAKE_DOCKER_VERSION=27.5.1 check "Docker 27: stop" 1 "Docker 27.5.1 is too old: 28 or newer" -- inst --fresh
FAKE_DOCKER_POOLS=null check "Docker without DOCKER_ADDRESS_POOL: stop" 1 "Docker does not number its networks from DOCKER_ADDRESS_POOL (10.210.0.0/16)" -- inst --fresh
FAKE_DOCKER_POOLS='[{"Base":"10.99.0.0/16","Size":24}]' check "  ... nor with another pool" 1 "does not number its networks" -- inst --fresh
check "  with it: fine" 0 "Docker numbers its networks from 10.210.0.0/16" -- inst --dry-run --fresh
FAKE_DOCKER_DRIVER='[["driver-type","io.containerd.snapshotter.v1"]]' check "Docker with containerd's image store: stop" 1 "cAdvisor would see no container" -- inst --fresh
check "  the classic store: fine" 0 "Docker keeps images in its classic store" -- inst --dry-run --fresh
FAKE_SS_PORTS=53 FAKE_RESOLVED=1 check "port 53 held by systemd-resolved: stop" 1 "systemd-resolved's stub listener" -- inst --fresh
FAKE_SS_PORTS=445 check "port 445 held by another program: stop" 1 "port 445 is in use" -- inst --fresh
FAKE_SS_PORTS=53 FAKE_DOCKER='case "$*" in "compose version --short") echo 2.29.1 ;; info) echo ok ;; "info --format {{json .DefaultAddressPools}}") echo "$FAKE_DOCKER_POOLS" ;; "info --format {{json .DriverStatus}}") echo "$FAKE_DOCKER_DRIVER" ;; "info --format {{.ServerVersion}}") echo 29.1.2 ;;
  "ps -q --filter publish=53") echo abc123 ;; inspect\ -f*) echo "running none 0" ;; inspect*) exit 1 ;;
  *"config --format json") echo "{\"services\":{}}" ;; esac' \
  check "  ... by Decolab's own Pi-hole: fine" 0 "" -- inst --dry-run --fresh
INSTALL_DETECT_HW_NVME=yes check "  mounted: fine" 0 "is on the NVMe disk (/dev/nvme0n1p1)" -- inst --dry-run --fresh
box hard 's/^HARDENING=.*/HARDENING=yes/'
FAKE_UFW=1 check "HARDENING=yes with UFW active: stop" 1 "but ufw is active" -- inst --fresh
check "HARDENING=yes: files in place, firewall left to a trial" 0 "sudo $t_root/bin/decolab-firewall apply" -- inst --fresh
check "  the way back is installed" 0 "" -- test -x "$B/root/usr/local/sbin/decolab-firewall-boot"
check "  the unit is there" 0 "" -- test -f "$B/root/etc/systemd/system/decolab-firewall.service"
check "  ... but install.sh does not enable it" 1 "" -- test -e "$FAKE_SYSTEMCTL_DIR/decolab-firewall.service"
check "  no SSH drop-in from install.sh" 1 "" -- sh -c "ls '$B/root/etc/ssh/sshd_config.d/' 2>/dev/null | grep ."
check "  no rules loaded by install.sh" 1 "" -- grep -q "^nft" "$t_tmp/host.log"
box tg 's/^NOTIFY=.*/NOTIFY=telegram/'
check "Telegram without a terminal: say how" 1 "telegram.env missing: create it" -- inst --fresh
check "  the dry run would ask" 0 "telegram.env: the notification details are asked for" -- inst --dry-run --fresh
box ntfy 's/^NOTIFY=.*/NOTIFY=ntfy/'
check "ntfy without a terminal: say how" 1 "ntfy.env missing: create it (NTFY_URL=" -- inst --fresh
check "  the dry run would ask" 0 "ntfy.env: the notification details are asked for" -- inst --dry-run --fresh
export FAKE_CURL_LOG=$t_tmp/ntfy-curl.log
: >"$FAKE_CURL_LOG"
FAKE_CURL_REPLY='{"id":"a","event":"message"}' check "ntfy, Enter for both questions: done" 0 "ntfy test message sent" -- sh -c 'printf "\n\n" | INSTALL_ASK=always "$1/install.sh" --fresh' _ "$t_root"
check "  a random topic on ntfy.sh" 0 "" -- grep -E "^NTFY_URL=https://ntfy\.sh/decolab-[A-Za-z0-9]{24}$" "$B/secrets/ntfy.env"
check "  no token line without a token" 1 "" -- grep NTFY_TOKEN "$B/secrets/ntfy.env"
check "  the file is private" 0 "" -- sh -c "find '$B/secrets/ntfy.env' -perm 600 | grep ."
check "  the test message went to ntfy.sh" 0 "" -- grep -x 'STDIN:url = "https://ntfy.sh/"' "$FAKE_CURL_LOG"
box ntfy2 's/^NOTIFY=.*/NOTIFY=ntfy/'
FAKE_CURL_REPLY='{"id":"a","event":"message"}' check "ntfy, own server and token" 0 "ntfy test message sent" -- sh -c 'printf "https://push.example/alerts\ntk_abc123\n" | INSTALL_ASK=always "$1/install.sh" --fresh' _ "$t_root"
check "  both kept" 0 "" -- sh -c "grep -x 'NTFY_URL=https://push.example/alerts' '$B/secrets/ntfy.env' && grep -x 'NTFY_TOKEN=tk_abc123' '$B/secrets/ntfy.env'"
box ntfy3 's/^NOTIFY=.*/NOTIFY=ntfy/'
check "ntfy, an URL without a topic: stop" 1 "no topic URL" -- sh -c 'printf "https://push.example\n\n" | INSTALL_ASK=always "$1/install.sh" --fresh' _ "$t_root"
check "  ... and no file" 1 "" -- test -e "$B/secrets/ntfy.env"
box pg
mkdir -p "$B/data/immich/postgres" && : >"$B/data/immich/postgres/PG_VERSION"
check "a database without its password: stop" 1 "would not open it" -- inst --fresh
# The checkout itself: only root and the user may change what root runs.
co=$t_tmp/checkout
mkdir -p "$co" && (cd "$t_root" && tar cf - --exclude .git .) | (cd "$co" && tar xf -)
box co "s#^DECOLAB_DIR=.*#DECOLAB_DIR=$co#"
chmod o+w "$co/scripts"
check "scripts writable by others: stop" 1 "only root and $me may change it" -- "$co/install.sh" --dry-run --fresh
chmod o-w "$co/scripts"
# Group write: only harmless for a private group (Debian 13's umask 0002).
# Here the group is a shared one (macOS: staff), so it must stop.
chmod g+w "$co/scripts/backup.sh"
if [ "$(id -gn)" != "$me" ]; then
  check "a script writable by a shared group: stop" 1 "backup.sh (writable by others)" -- "$co/install.sh" --dry-run --fresh
fi
chmod g-w "$co/scripts/backup.sh"
chmod g+w "$co"
if [ "$(id -gn)" != "$me" ]; then
  check "the checkout writable by a shared group: stop" 1 "checkout(writable)" -- "$co/install.sh" --dry-run --fresh
fi
chmod g-w "$co"
check "  fixed: fine" 0 "only root and $me can change it" -- "$co/install.sh" --dry-run --fresh
check "run from another checkout" 1 "but DECOLAB_DIR is $co" -- inst --dry-run --fresh

echo "a fresh installation"
box fresh 's#^USB_BACKUP_DIR=.*#USB_BACKUP_DIR=/media/usb#' 's#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=/srv/restic#'
check "runs" 0 "change(s)" -- inst --fresh
first=$out
for f in compose-secrets.env samba_password panel-token immich.env vaultwarden.env restic-password runtime.env; do
  check "  $f is there, mode 600" 0 "" -- sh -c "[ -n \"\$(find '$B/secrets/$f' -perm 600)\" ]"
done
check "  no nut.env without a UPS" 1 "" -- test -e "$B/secrets/nut.env"
check "  Immich login complete" 0 "" -- grep -qE '^DB_PASSWORD=[A-Za-z0-9]{32}$' "$B/secrets/immich.env"
check "  Vaultwarden keeps only the hash, quoted for Compose" 0 "" -- grep -qE "^ADMIN_TOKEN='[\$]argon2id[\$]" "$B/secrets/vaultwarden.env"
check "  the plain admin token is for the user" 0 "password manager" -- printf '%s' "$first"
check "  restic password: to the emergency sheet" 0 "emergency sheet" -- printf '%s' "$first"
check "  panel token: 48 random characters" 0 "" -- grep -qE '^[A-Za-z0-9]{48}$' "$B/secrets/panel-token"
check "  ... and where to find it" 0 "$B/secrets/panel-token" -- printf '%s' "$first"
check "  the panel is enabled and started" 0 "" -- grep -qx "enable decolab-panel.service --now" "$FAKE_SYSTEMCTL_DIR/log"
check "  ... its unit rendered with the LAN" 0 "" -- grep -qx "IPAddressAllow=localhost $(sed -n 's/^LAN_SUBNET=//p' "$DECOLAB_CONF")" "$B/root/etc/systemd/system/decolab-panel.service"
check "  the restart message reports a firewall that failed to load" 0 "systemctl is-failed -q decolab-firewall.service || exit 0; exec $t_root/bin/decolab-notify" -- cat "$B/root/etc/systemd/system/decolab-boot-notify.service"
check "  runtime.env measured" 0 "" -- grep -qx "VAULTWARDEN_DOMAIN=decolab.tail1234.ts.net" "$B/secrets/runtime.env"
check "  every manifest line for this host is placed" 0 "" -- test -f "$B/root/etc/cron.d/decolab-root"
check "  templates rendered" 0 "" -- grep -q "^30 3 \* \* \* $me $t_root/scripts/verify-backup.sh" "$B/root/etc/cron.d/decolab"
check "  samba.yml in SECRETS_DIR" 0 "" -- grep -q "$me" "$B/secrets/samba.yml"
check "  no hardware files without hardware" 1 "" -- test -e "$B/root/etc/nut/ups.conf"
check "  every written file recorded" 0 "" -- test "$(wc -l <"$B/state/installed.tsv")" -ge 10
check "  Kuma's networks" 0 "" -- grep -q "name: decolab-immich_default" "$B/state/compose.networks.yml"
check "  data directories" 0 "" -- test -d "$B/data/uptime-kuma" -a -d "$B/data/immich/library" -a -d "$B/data/vaultwarden"
check "  root's logs created by the user" 0 "" -- test -f "$B/log/device-watch.log"
check "  everything pulled before anything starts" 0 "" -- awk '/ pull /{p=NR} / up -d /{if(!u)u=NR} END{exit !(p && u && p < u)}' "$FAKE_DOCKER_LOG"
check "  Kuma started last" 0 "" -- sh -c "grep ' up -d ' '$FAKE_DOCKER_LOG' | tail -1 | grep -q uptime-kuma"
check "  Immich gets its login" 0 "" -- grep -q "env-file $B/secrets/immich.env .*stacks/immich/compose.yml" "$FAKE_DOCKER_LOG"
check "  the watchdog last" 0 "" -- sh -c "tail -1 '$FAKE_SYSTEMCTL_DIR/log' | grep -q 'enable decolab-watchdog.timer --now'"
check "  mode remembered" 0 "" -- grep -qx fresh "$B/state/install-mode"
check "  todo: Kuma monitors with names" 0 "PROBE_VAULTWARDEN_OFFSITE" -- printf '%s' "$first"

echo "a registry that refuses for a moment"
# the first FAKE_PULL_FAILS pulls fail, as Docker Hub's rate limit does
pullfake='case "$*" in *" pull --quiet") n=$(wc -l <"$PULLS" | tr -d " "); echo x >>"$PULLS"
  [ "$n" -ge "$FAKE_PULL_FAILS" ] || { echo "toomanyrequests" >&2; exit 1; } ;; esac'
export PULLS=$t_tmp/pulls INSTALL_PULL_PAUSE_S=0
box pullretry
: >"$PULLS"
FAKE_PULL_FAILS=2 FAKE_DOCKER="$FAKE_DOCKER
$pullfake" check "refused twice, then fine: installed" 0 "pulling core failed: attempt 3 of 3" -- inst --fresh
check "  ... and started" 0 "" -- grep -q " up -d " "$FAKE_DOCKER_LOG"
box pullfail
: >"$PULLS"
FAKE_PULL_FAILS=99 FAKE_DOCKER="$FAKE_DOCKER
$pullfake" check "refused three times: error" 1 "pulling core failed 3 times: nothing started" -- inst --fresh
check "  ... nothing started" 1 "" -- grep -q " up -d " "$FAKE_DOCKER_LOG"
check "  todo: mark the USB disk" 0 ".decolab-usb-backup" -- printf '%s' "$first"
log=$(find "$B/log" -name 'install-*.log' | head -1)
check "  a log of the run" 0 "" -- test -s "$log"
leak=""
for f in "$B"/secrets/*; do
  [ "${f##*/}" != runtime.env ] || continue # measured ids and a host name, no secret
  while IFS= read -r line; do
    v=${line#*=} v=${v#\'} v=${v%\'}
    [ ${#v} -ge 12 ] || continue
    grep -qF -- "$v" "$log" && leak="$leak ${f##*/}"
  done <"$f"
done
same "  no secret in the log" "$leak" ""

echo "a second run changes nothing"
before=$(tree)
check "runs" 0 "0 change(s)" -- inst
same "  same files, same content, same modes" "$(tree)" "$before"
check "  not a single new or update line" 1 "" -- sh -c "printf '%s' \"\$1\" | grep -E '^  (new|update|write|enabled) '" _ "$out"

echo "a new release: images that change are update.sh's (a backup first)"
# Pi-hole (core) as the compose file wants it and as it runs (FAKE_PIHOLE_RUNS;
# empty: no such container); its health as FAKE_PIHOLE_STATE
newimg="pihole/pihole@sha256:$(printf 'a%.0s' $(seq 64))"
oldimg="pihole/pihole@sha256:$(printf 'b%.0s' $(seq 64))"
hold_fake='case "$*" in
  *"compose/core.yml config --format json") printf "{\"services\":{\"pihole\":{\"container_name\":\"pihole\",\"image\":\"%s\"}}}" "$FAKE_PIHOLE_WANTS"; exit 0 ;;
  *"compose/core.yml config") echo "    container_name: pihole"; exit 0 ;;
  "ps -a --format {{.Names}}") [ -z "${FAKE_PIHOLE_RUNS:-}" ] || echo pihole; exit 0 ;;
  "inspect -f {{.Config.Image}} pihole") [ -n "${FAKE_PIHOLE_RUNS:-}" ] || exit 1; echo "$FAKE_PIHOLE_RUNS"; exit 0 ;;
  "inspect -f {{.State.Status}}"*" pihole") echo "${FAKE_PIHOLE_STATE:-running healthy 0}"; exit 0 ;;
esac'
export FAKE_PIHOLE_WANTS=$newimg
hold() { FAKE_DOCKER="$hold_fake
$FAKE_DOCKER" FAKE_PIHOLE_RUNS="$1" inst "${@:2}"; }
: >"$FAKE_DOCKER_LOG"
check "a running container would get a new image: held" 0 "hold      for scripts/update.sh (new images): core" -- hold "$oldimg"
check "  ... and the way on" 0 "scripts/update.sh --dry-run  then  scripts/update.sh" -- printf '%s' "$out"
check "  not started" 1 "" -- grep -E "compose/core\.yml up -d" "$FAKE_DOCKER_LOG"
check "  but pulled (update.sh is quicker then)" 0 "" -- grep -E "compose/core\.yml pull" "$FAKE_DOCKER_LOG"
check "  the other stacks start as before" 0 "" -- grep -E "stacks/vaultwarden/compose\.yml up -d" "$FAKE_DOCKER_LOG"
check "  the dry run says it" 0 "would     hold for scripts/update.sh (new images): core" -- hold "$oldimg" --dry-run
: >"$FAKE_DOCKER_LOG"
check "the same image: started" 0 "running and healthy: pihole" -- hold "$newimg"
refute "  nothing held" "hold      for"
check "  ... started" 0 "" -- grep -E "compose/core\.yml up -d" "$FAKE_DOCKER_LOG"
: >"$FAKE_DOCKER_LOG"
check "no such container yet (a new service): started" 0 "running and healthy: pihole" -- hold ""
check "  ... started" 0 "" -- grep -E "compose/core\.yml up -d" "$FAKE_DOCKER_LOG"

echo "Docker fails the inventory once: a database with an old image"
# Vaultwarden's database lives in its container, which runs an old image. The
# first look at which containers exist and which image they run fails; Docker
# answers again right after (the compose up would work). Not knowing is not
# "missing": the stack must stay as it is, or the new image would start on
# the old database without the backup update.sh makes first.
dbnew="vaultwarden/server@sha256:$(printf 'c%.0s' $(seq 64))"
dbold="vaultwarden/server@sha256:$(printf 'd%.0s' $(seq 64))"
export FAKE_DB_WANTS=$dbnew FAKE_GLITCHED=$t_tmp/docker-glitched
# The glitch is armed when the installer starts on Vaultwarden's plan: the
# next look at the containers (FAKE_GLITCH=any) or at an image (=inspect) fails.
db_fake='glitch() { [ -n "${FAKE_GLITCH:-}" ] && [ -e "$FAKE_GLITCHED.armed" ] && [ ! -e "$FAKE_GLITCHED" ] || return 1
  case "$FAKE_GLITCH:$1" in any:*|inspect:inspect) : >"$FAKE_GLITCHED"; echo "Cannot connect to the Docker daemon. Is the docker daemon running?" >&2 ;; *) return 1 ;; esac; }
case "$*" in
  *"stacks/vaultwarden/compose.yml config --format json") : >"$FAKE_GLITCHED.armed"; printf "{\"services\":{\"vaultwarden\":{\"container_name\":\"vaultwarden\",\"image\":\"%s\"}}}" "$FAKE_DB_WANTS"; exit 0 ;;
  *"stacks/vaultwarden/compose.yml config") echo "    container_name: vaultwarden"; exit 0 ;;
  "ps -a --format {{.Names}}") glitch ps && exit 1; [ -z "${FAKE_DB_RUNS:-}" ] || echo vaultwarden; exit 0 ;;
  "inspect -f {{.Config.Image}} vaultwarden") glitch inspect && exit 1; [ -n "${FAKE_DB_RUNS:-}" ] || { echo "Error: No such object: vaultwarden" >&2; exit 1; }; echo "$FAKE_DB_RUNS"; exit 0 ;;
  "inspect -f {{.State.Status}}"*" vaultwarden") echo "running healthy 0"; exit 0 ;;
esac'
db() { rm -f "$FAKE_GLITCHED" "$FAKE_GLITCHED.armed"; FAKE_DOCKER="$db_fake
$FAKE_DOCKER" FAKE_DB_RUNS="$1" FAKE_GLITCH="$2" inst "${@:3}"; }
: >"$FAKE_DOCKER_LOG"
check "the first inventory fails, then Docker answers: an error" 1 "vaultwarden: left as it is" -- db "$dbold" any
check "  says why" 0 "cannot tell which containers run which image" -- printf '%s' "$out"
check "  Docker did answer again (the glitch was real, and only once)" 0 "" -- test -e "$FAKE_GLITCHED"
check "  no compose up for this stack" 1 "" -- grep -E "stacks/vaultwarden/compose\.yml up -d" "$FAKE_DOCKER_LOG"
check "  the other stacks start as before" 0 "" -- grep -E "compose/core\.yml up -d" "$FAKE_DOCKER_LOG"
: >"$FAKE_DOCKER_LOG"
check "the listing works, the image query fails once: an error" 1 "vaultwarden: left as it is" -- db "$dbold" inspect
check "  no compose up for this stack" 1 "" -- grep -E "stacks/vaultwarden/compose\.yml up -d" "$FAKE_DOCKER_LOG"
: >"$FAKE_DOCKER_LOG"
check "the same on a dry run: says it" 1 "vaultwarden: left as it is" -- db "$dbold" any --dry-run
refute "  does not plan to start it" "start: core immich vaultwarden"
: >"$FAKE_DOCKER_LOG"
check "Docker answers at once, an old image: held for update.sh" 0 "hold      for scripts/update.sh (new images): vaultwarden" -- db "$dbold" ""
check "  no compose up for this stack" 1 "" -- grep -E "stacks/vaultwarden/compose\.yml up -d" "$FAKE_DOCKER_LOG"
: >"$FAKE_DOCKER_LOG"
check "a container proven missing (a new module): started" 0 "running and healthy:" -- db "" ""
check "  compose up for this stack" 0 "" -- grep -E "stacks/vaultwarden/compose\.yml up -d" "$FAKE_DOCKER_LOG"

echo "Immich's regenerated folders after a restore"
lib=$B/data/immich/library
check "fresh: no folder of Immich's made up" 1 "" -- test -e "$lib/thumbs"
mkdir -p "$lib/upload" "$lib/thumbs" && : >"$lib/upload/.immich"
check "photos back: the missing folders with markers" 0 "new       $lib/encoded-video (with .immich)" -- inst
check "  ... all three" 0 "" -- test -f "$lib/encoded-video/.immich" -a -f "$lib/backups/.immich"
check "  an existing folder is left alone" 1 "" -- test -e "$lib/thumbs/.immich"
check "  a second run: nothing" 0 "0 change(s)" -- inst
rm -rf "$lib/upload" "$lib/thumbs" "$lib/encoded-video" "$lib/backups"

echo "files changed on the host are kept"
lr=$B/root/etc/logrotate.d/decolab
echo "# my own line" >>"$lr"
mine=$(shasum <"$lr")
check "a changed file: exit 2" 2 "KEPT      $lr: changed on this host" -- inst
check "  the difference is shown" 0 "-# my own line" -- printf '%s' "$out"
same "  and the file untouched" "$(shasum <"$lr")" "$mine"
check "  named in the summary" 0 "kept because changed on this host: $lr" -- printf '%s' "$out"
# The repository changed a file that is still as install.sh wrote it: as if
# an older version were installed and recorded.
tf=$B/root/etc/tmpfiles.d/decolab.conf
echo "# older release" >"$tf"
awk -F'\t' -v d="$tf" -v h="$(shasum -a 256 <"$tf" | cut -d' ' -f1)" 'BEGIN{OFS="\t"} $1 == d { $2 = h } { print }' \
  "$B/state/installed.tsv" >"$B/state/x" && mv "$B/state/x" "$B/state/installed.tsv"
check "an untouched file is updated" 2 "update    $tf (the old one: $tf.decolab-old)" -- inst
check "  the old one kept" 0 "" -- grep -q "older release" "$tf.decolab-old"
check "  the new one in place" 0 "" -- grep -q "^d /run/decolab" "$tf"
: >"$t_tmp/host.log"
check "  a run without change" 2 "" -- inst
check "    ... not without one" 1 "" -- grep -q systemd-tmpfiles "$t_tmp/host.log"
echo "# older release" >"$tf"
awk -F'\t' -v d="$tf" -v h="$(shasum -a 256 <"$tf" | cut -d' ' -f1)" 'BEGIN{OFS="\t"} $1 == d { $2 = h } { print }' \
  "$B/state/installed.tsv" >"$B/state/x" && mv "$B/state/x" "$B/state/installed.tsv"
inst >/dev/null
check "    ... but after one" 0 "" -- grep -q "systemd-tmpfiles --create $B/root/etc/tmpfiles.d/decolab.conf" "$t_tmp/host.log"

echo "sudoers are checked by visudo"
box sudo
INSTALL_DETECT_HW_NVME=yes FAKE_VISUDO_BAD=staged_etc_sudoers.d_decolab-nvme check "rejected: not installed" 1 "visudo rejects it; not installed" -- inst --fresh
check "  no sudoers file" 1 "" -- test -e "$B/root/etc/sudoers.d/decolab-nvme"
INSTALL_DETECT_HW_NVME=yes check "accepted: installed 0440" 0 "new       $B/root/etc/sudoers.d/decolab-nvme" -- inst
check "  mode 440" 0 "" -- sh -c "[ -n \"\$(find '$B/root/etc/sudoers.d/decolab-nvme' -perm 440)\" ]"
INSTALL_DETECT_HW_UPS=yes check "with a UPS: NUT files and password" 0 "new       $B/root/etc/nut/upsmon.conf" -- inst
ups=$out
upw=$(sed 's/.*=//' "$B/secrets/nut.env")
check "  the UPS password is not in the output" 1 "" -- grep -qF -- "$upw" <<<"$ups"
check "  upsmon.conf 640" 0 "" -- sh -c "[ -n \"\$(find '$B/root/etc/nut/upsmon.conf' -perm 640)\" ]"
echo "# mine" >>"$B/root/etc/nut/upsd.users"
INSTALL_DETECT_HW_UPS=yes check "  a changed file with a password: kept, no difference shown" 2 "difference not shown: the file holds a password" -- inst
check "  ... really not shown" 1 "" -- grep -qF -- "$upw" <<<"$out"
check "  rendered with it" 0 "" -- grep -q "upsmon $(sed 's/.*=//' "$B/secrets/nut.env") primary" "$B/root/etc/nut/upsmon.conf"

echo "restore mode"
box rest
check "secrets missing: restore them first" 1 "restore $B/secrets from the backup first" -- inst --restore
check "  nothing written" 1 "" -- test -e "$B/secrets"
mkdir -p "$B/secrets" && chmod 700 "$B/secrets"
printf 'DB_PASSWORD=restored\nDB_USERNAME=immich\nDB_DATABASE_NAME=immich\n' >"$B/secrets/immich.env"
chmod 600 "$B/secrets/immich.env"
check "secrets back: the host is set up" 0 "restore the data (RESTORE.md), then ./install.sh --restore-done" -- inst --restore
check "  the restored password stays" 0 "" -- grep -qx DB_PASSWORD=restored "$B/secrets/immich.env"
check "  no schedule yet" 1 "" -- test -e "$B/root/etc/cron.d/decolab"
check "  no root schedule yet" 1 "" -- test -e "$B/root/etc/cron.d/decolab-root"
check "  nothing started" 1 "" -- grep -E 'pull|up -d' "$FAKE_DOCKER_LOG"
check "  no watchdog" 1 "" -- test -e "$FAKE_SYSTEMCTL_DIR/decolab-watchdog.timer"
check "a fresh run on it is refused" 1 "set up with --restore" -- inst --fresh
FAKE_PIHOLE_STATE="exited none 0" check "--restore-done, a stack does not get healthy: error" 1 "not healthy: pihole(exited none)" -- hold "" --restore-done
check "  ... and says how on" 0 "then run ./install.sh --restore-done again" -- printf '%s' "$out"
check "  not confirmed" 1 "" -- test -f "$B/state/restore-confirmed"
check "  no schedule" 1 "" -- test -e "$B/root/etc/cron.d/decolab"
check "  no watchdog" 1 "" -- test -e "$FAKE_SYSTEMCTL_DIR/decolab-watchdog.timer"
check "  a plain run still starts nothing" 0 "nothing started: restore the data" -- inst
: >"$FAKE_DOCKER_LOG"
check "--restore-done starts it all, also a new image (the data is from a backup)" 0 "restore confirmed: the stacks run healthy" -- hold "$oldimg" --restore-done
refute "  nothing held" "hold      for"
check "  ... started" 0 "" -- grep -E "compose/core\.yml up -d" "$FAKE_DOCKER_LOG"
check "  now the schedules" 0 "" -- test -f "$B/root/etc/cron.d/decolab-root" -a -f "$B/root/etc/cron.d/decolab"
check "  and the stacks" 0 "" -- grep -q 'up -d' "$FAKE_DOCKER_LOG"
check "  and the watchdog" 0 "" -- test -e "$FAKE_SYSTEMCTL_DIR/decolab-watchdog.timer"
check "  confirmed for later runs" 0 "" -- test -f "$B/state/restore-confirmed"
check "  later runs need no flag" 0 "0 change(s)" -- inst

echo "the panel runs the code of this checkout"
# It loads its code once, at start: after a release it must be restarted.
box pan "s#^DECOLAB_DIR=.*#DECOLAB_DIR=$co#"
pinst() { "$co/install.sh" "$@" </dev/null; }
slog=$FAKE_SYSTEMCTL_DIR/log
mark=$B/state/panel-started.sha
check "fresh: the panel is started" 0 "" -- pinst --fresh
refute "  ... not restarted on top" "restarted"
check "  the code it started with is recorded" 0 "" -- test -s "$mark"
FAKE_PANEL_ACTIVE=1 check "the same code: no restart" 0 "0 change(s)" -- pinst
check "  ... none" 1 "" -- grep -q "^restart decolab-panel" "$slog"
echo "# a new release" >>"$co/panel/server.py"
FAKE_PANEL_ACTIVE=1 check "new panel code: the dry run names the restart" 0 "would     restart decolab-panel.service" -- pinst --dry-run
check "  ... and does not do it" 1 "" -- grep -q "^restart decolab-panel" "$slog"
FAKE_PANEL_ACTIVE=1 check "new panel code: restarted" 0 "restarted decolab-panel.service (its code or unit changed)" -- pinst
check "  ... by systemctl" 0 "" -- grep -qx "restart decolab-panel.service" "$slog"
: >"$slog"
FAKE_PANEL_ACTIVE=1 check "  the next run: no restart again" 0 "0 change(s)" -- pinst
check "  ... none" 1 "" -- grep -q "^restart decolab-panel" "$slog"
rm -f "$mark"
FAKE_PANEL_ACTIVE=1 check "a host from before the record: restarted once" 0 "restarted decolab-panel.service" -- pinst
echo "# one more" >>"$co/panel/server.py"
: >"$slog"
check "the panel does not run: no restart" 0 "" -- pinst
check "  ... none" 1 "" -- grep -q "^restart decolab-panel" "$slog"
FAKE_PANEL_ACTIVE=1 check "  ... but recorded: its next start loads the new code" 0 "0 change(s)" -- pinst

echo "Uptime Kuma monitors"
box mon 's#^USB_BACKUP_DIR=.*#USB_BACKUP_DIR=/media/usb#' 's#^RESTIC_REPOSITORY=.*#RESTIC_REPOSITORY=/srv/restic#'
all=$(INSTALL_DETECT_HW_NVME=yes INSTALL_DETECT_HW_UPS=yes inst --list-monitors | sort)
pushed=$(cd "$t_root" && {
  grep -ohE 'CHECK_MONITOR=[A-Z_]+|kuma_push [A-Z_]+|probe_init [a-z-]+ [A-Z_]+' scripts/*.sh lib/*.sh | sed 's/.* //; s/.*=//'
  grep -ohE 'monitor=[A-Z_]+' scripts/restore-probe-vaultwarden*.sh | sed 's/.*=//'
} | sort -u)
same "every monitor a script pushes to is listed" "$(comm -23 <(printf '%s\n' "$pushed") <(printf '%s\n' "$all"))" ""
same "  and nothing else" "$(comm -13 <(printf '%s\n' "$pushed") <(printf '%s\n' "$all"))" ""
box mon2 's/^MODULE_IMMICH=.*/MODULE_IMMICH=no/'
check "a module off: its monitors are not asked for" 1 "" -- sh -c "'$t_root/install.sh' --list-monitors | grep IMMICH"

t_finish
