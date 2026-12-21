#!/bin/bash
# collect-appliance-logs.sh — pull the appliance's journal, monitor logs and unbound cache
# dump to this LAN host for review, and package the monitor logs together with a snapshot
# of host facts. Read-only on the appliance; nothing there is changed.
#
# Usage:
#   ./collect-appliance-logs.sh [options] [user@]host
#   ./collect-appliance-logs.sh 192.168.0.53                 # whole current boot, into private/inbox/
#   ./collect-appliance-logs.sh --since-last 192.168.0.53    # journal since the previous run (state file in --dest)
#   ./collect-appliance-logs.sh --dest ~/drops --no-dump admin@ke-localdns
#   ./collect-appliance-logs.sh --help
#
# Produces in DEST (default: <repo>/private/inbox when run from the repository, otherwise
# ~/appliance-logs; --dest overrides). Run on the appliance itself (~/scripts/…), it works
# locally without SSH when the target is this host's name, address or localhost:
#   journal-<hostname>-<YYMMDD-HHMM>.txt          journalctl -b (or --since the last run), short format
#   dns-cache-as-of-<YYMMDD-HH-MM>.txt            unbound-control dump_cache (root on the appliance; see Access)
#   appliance-logs-<hostname>-<YYMMDD-HHMM>.tar.gz
#       host-info.txt   hostname, uptime, kernel, model, SD card and sectors written, root fs,
#                       memory, failed units, our timers, service states and restart counts,
#                       FTL/unbound versions and diversions, journald and log sizes, ext4 error
#                       count, throttle/temperature, apt history tail, this boot's warnings
#       logs/           /var/log/dns-health.log*, net-snapshot.log*, power-report.log*
#   pihole-FTL-log-<hostname>-<YYMMDD-HHMM>.txt / pihole-webserver-log-…  (--with-pihole-logs:
#                       they are 0640 pihole, so read through sudo like the cache dump)
# then prints a short review: failed units, health-check ⚠/✗, under-voltage, SSH password
# logins, the last health verdict, the last power "trend" and net "snapshot" records, the
# RX dropped rate against its LAN baseline (~1.0/s of non-IP frames the stack has no
# handler for; missed or errors > 0 would be real loss), the RA watch counts (if on), and —
# when the journal has them — unbound's hourly statistics and DNSSEC validation failures
# (ke-observability.conf switches both on: statistics-interval 3600, val-log-level 2).
# Absent lines produce no output, so the review stays short.
#
# Options:
#   --dest DIR            where to write (see above)
#   --since-last          journal since the time saved by the previous run for this host
#   --no-dump             skip the unbound cache dump
#   --no-package          skip the tar.gz
#   --with-pihole-logs    also fetch /var/log/pihole/FTL.log and webserver.log (root needed: an
#                         interactive run asks for your sudo password, cron runs skip them
#                         with a warning; FTL's recent log is also at the admin API
#                         /api/logs/ftl)
#   --keep-staging        leave the staging directory behind (debugging)
#   --review-journal FILE re-run only the journal review on an already collected journal (no SSH)
#
# Access: run as YOUR normal user, never under sudo (ssh would then log in as root, which the
#   appliance refuses). One SSH connection is shared. The journal is readable by members of
#   adm / systemd-journal; everything else in the package needs no privilege. Only the cache
#   dump needs root on the appliance: interactively you are asked for your sudo password
#   once; for unattended (cron) runs an operator may grant exactly that one command:
#   run `sudo enable-cache-dump.sh` ON THE APPLIANCE (installed by ke-25; validates
#   with visudo -cf, installs /etc/sudoers.d/ke-collect-dump 0440). The grant is a
#   deliberate post-deploy opt-in — the dump exposes the household's resolved-name
#   cache — and a reflash removes it; re-run the script after flashing.
#   Without it the dump is skipped and everything else is still collected.
#
# The image also installs this script on the appliance (~/scripts/collect-appliance-logs.sh,
# layer ke-25-monitor) so it travels with the box; run it from another host against the appliance.
#
# Cron on this host (weekly, Monday 06:00, incremental journal):
#   0 6 * * 1  /path/to/ke-net-screen/home/scripts/network/collect-appliance-logs.sh --since-last 192.168.0.53 >> ~/collect-appliance.log 2>&1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
DEST=""; SINCE_LAST=0; DO_DUMP=1; DO_PACKAGE=1; PIHOLE_LOGS=0; KEEP=0; TARGET=""; REVIEW_ONLY=""
WARNINGS=()

usage() { sed -n '2,61p' "$0" | sed 's/^# \{0,1\}//'; }
die()   { echo "collect-appliance-logs.sh: $*" >&2; exit 1; }
note()  { printf '==> %s\n' "$*"; }
warn()  { printf '!!  %s\n' "$*" >&2; WARNINGS+=("$*"); }

while (( $# )); do
    case "$1" in
        --dest)             DEST=${2:?--dest needs a directory}; shift ;;
        --since-last)       SINCE_LAST=1 ;;
        --no-dump)          DO_DUMP=0 ;;
        --no-package)       DO_PACKAGE=0 ;;
        --with-pihole-logs) PIHOLE_LOGS=1 ;;
        --keep-staging)     KEEP=1 ;;
        --review-journal)   REVIEW_ONLY=${2:?--review-journal needs a file}; shift ;;
        -h|--help)          usage; exit 0 ;;
        -*)                 die "unknown option '$1' (see --help)" ;;
        *)                  [[ -z "$TARGET" ]] || die "one target only (got '$TARGET' and '$1')"; TARGET=$1 ;;
    esac
    shift
done
# ---------------------------------------------------------------- journal review (shared)
cnt() { grep -c -E "$1" "$2" 2>/dev/null || true; }   # grep -c prints 0 and exits 1 on no match
review_journal() {
    local j=$1
    echo "  journal: boots=$(cnt 'Booting Linux' "$j") unit-failures=$(cnt 'Failed with result' "$j") under-voltage/throttle=$(cnt 'kernel: .*([Uu]nder-voltage|[Tt]hrottl)' "$j") health ✗=$(cnt 'dns-health-check\.sh\[[0-9]+\]: .*✗' "$j") ⚠=$(cnt 'dns-health-check\.sh\[[0-9]+\]: .*⚠' "$j") ssh password-logins=$(cnt 'Accepted password' "$j") failed-passwords=$(cnt 'Failed password' "$j")"
    # Optional: unbound periodic statistics (statistics-interval). Per-interval counters unless
    # statistics-cumulative is on; one block per thread per interval.
    local nblk; nblk=$(cnt 'server stats for thread [0-9]+: [0-9]+ queries' "$j")
    if (( nblk )); then
        grep -oE 'server stats for thread [0-9]+: [0-9]+ queries, [0-9]+ answers from cache, [0-9]+ recursions, [0-9]+ prefetch, [0-9]+ rejected by ip ratelimiting' "$j" \
        | awk -v n="$nblk" '{q+=$6; c+=$8; r+=$12; p+=$14; rl+=$16} END{printf "  unbound stats: %d interval blocks; queries=%d cache-answers=%d (%.0f%%) recursions=%d prefetch=%d ratelimited=%d\n", n, q, c, (q?100*c/q:0), r, p, rl}'
        local med; med=$(grep -oE 'median\[50%\]=[0-9.]+' "$j" | tail -1 | cut -d= -f2 || true)
        local avg; avg=$(grep -oE 'average recursion processing time [0-9.]+' "$j" | tail -1 | awk '{print $NF}' || true)
        [[ -n "$med$avg" ]] && echo "  unbound stats: last interval recursion time avg=${avg:-?}s median=${med:-?}s"
        local rq; rq=$(grep -oE 'requestlist max [0-9]+ avg [0-9.]+ exceeded [0-9]+ jostled [0-9]+' "$j" | awk 'NR>0{if($3>m)m=$3; e+=$7; jo+=$9} END{if(NR) printf "max=%d exceeded=%d jostled=%d", m, e, jo}' || true)
        [[ -n "$rq" ]] && echo "  unbound stats: requestlist $rq (exceeded/jostled >0 = overload)"
        local unw; unw=$(grep -oE 'unwanted replies[^,]*[0-9]+' "$j" | tail -1 || true); [[ -n "$unw" ]] && echo "  unbound stats: $unw"
    fi
    # Optional: DNSSEC validation failures (val-log-level >= 1): "validation failure <name type class>",
    # at level 2 followed by ": <reason> from <server> ..."; only the bracketed part is counted here.
    local nval; nval=$(cnt 'validation failure <' "$j")
    if (( nval )); then
        echo "  dnssec: $nval validation failure(s); top names:"
        grep -oE 'validation failure <[^>]+>' "$j" | sed -E 's/validation failure <([^ ]+) ([^ ]+) [^>]+>/\1 \2/' | sort | uniq -c | sort -rn | head -5 | awk '{printf "    %4d  %s %s\n", $1, $2, $3}'
    fi
    # Optional: unbound SERVFAIL reasons (log-servfail) share the "validation failure" prefix at
    # val-log-level 2; other servfail lines look like "SERVFAIL <name type class>: reason"
    local nsf; nsf=$(cnt 'SERVFAIL <' "$j")
    (( nsf )) && echo "  unbound servfail: $nsf logged (top: $(grep -oE 'SERVFAIL <[^>]+>: .{0,60}' "$j" | sed -E 's/SERVFAIL <[^>]+>: //' | sort | uniq -c | sort -rn | head -1 | sed -E 's/^ *//'))"
    return 0
}
if [[ -n "$REVIEW_ONLY" ]]; then
    [[ -r "$REVIEW_ONLY" ]] || die "cannot read $REVIEW_ONLY"
    echo "===== journal review of $REVIEW_ONLY ====="
    review_journal "$REVIEW_ONLY"
    exit 0
fi

[[ -n "$TARGET" ]] || die "target required, e.g. 192.168.0.53 or admin@ke-localdns (see --help)"
if (( EUID == 0 )) && [[ "$TARGET" != *@* ]]; then
    die "running as root: ssh would log in as root@$TARGET, which the appliance refuses (PermitRootLogin no). Run this as your normal user${SUDO_USER:+ ($SUDO_USER)}, or give user@host."
fi
for t in ssh tar gzip; do command -v "$t" >/dev/null 2>&1 || die "$t not found on this host"; done
if [[ -z "$DEST" ]]; then
    if [[ -d "$REPO_ROOT/private/inbox" ]]; then DEST="$REPO_ROOT/private/inbox"; else DEST="$HOME/appliance-logs"; fi
fi
mkdir -p "$DEST" 2>/dev/null || die "cannot create $DEST"
[[ -w "$DEST" ]] || die "$DEST is not writable by $(id -un); pick another with --dest"

# Running on the appliance itself? Then skip SSH and run everything locally.
LOCAL=0
host=${TARGET##*@}
if [[ "$host" == localhost || "$host" == 127.* || "$host" == "$(hostname)" || "$host" == "$(hostname -s 2>/dev/null)" ]]; then LOCAL=1; fi
for ip in $(hostname -I 2>/dev/null); do [[ "$ip" == "$host" ]] && LOCAL=1; done

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/collect-appliance.XXXXXX")
touch "$STAGE/journal.err" "$STAGE/package.err" "$STAGE/dump.err" "$STAGE/plog.err"
# One SSH connection shared by every step (at most one key/passphrase prompt).
SSH_OPTS=(-o ConnectTimeout=10 -o ControlMaster=auto -o ControlPersist=120 -o "ControlPath=$STAGE/ssh-%C")
[[ -t 0 ]] || SSH_OPTS+=(-o BatchMode=yes)
cleanup() {
    (( LOCAL )) || ssh "${SSH_OPTS[@]}" -O exit "$TARGET" >/dev/null 2>&1 || true
    (( KEEP )) && { echo "staging kept at $STAGE"; return; }
    rm -rf "$STAGE"
}
trap cleanup EXIT
if (( LOCAL )); then
    rssh()   { bash -c "$1"; }
    rssh_t() { bash -c "$1"; }
else
    rssh()   { ssh "${SSH_OPTS[@]}" "$TARGET" "$@"; }
    rssh_t() { ssh "${SSH_OPTS[@]}" -t "$TARGET" "$@"; }   # with a pty, so sudo can prompt
fi
# Run a root-only command on the appliance and capture its stdout locally.
#   rsudo_capture <local-file> <err-file> "<remote command>"
# Interactive (stdin is a terminal): sudo prompts for YOUR password on this terminal; the
# output goes to a remote temp file first so the prompt never lands in the capture. Cron
# (no terminal): sudo -n, which succeeds only with the NOPASSWD line from --help.
rsudo_capture() {
    local out=$1 err=$2 cmd=$3 tmp
    if [[ -t 0 ]]; then
        tmp="/tmp/ke-collect.$$.$RANDOM"
        if rssh_t "sudo -p '[sudo on %h] password for %u: ' $cmd > '$tmp'" 2>"$err"; then
            rssh "cat '$tmp'; rm -f '$tmp'" > "$out" 2>>"$err"
        else
            rssh "rm -f '$tmp'" >/dev/null 2>&1 || true
            return 1
        fi
    else
        rssh "sudo -n $cmd" > "$out" 2>"$err"
    fi
}

# ---------------------------------------------------------------- identify the appliance
if (( LOCAL )); then note "Target is this host; collecting locally (no SSH)"; else note "Connecting to $TARGET"; fi
REMOTE_ID=$(rssh 'printf "%s|%s\n" "$(hostname)" "$(date "+%Y-%m-%d %H:%M:%S")"') || die "$( ((LOCAL)) && echo "local probe failed" || echo "ssh to $TARGET failed")"
IFS='|' read -r RHOST RNOW <<<"$REMOTE_ID"
[[ -n "$RHOST" ]] || die "could not read the remote hostname"
STAMP=$(date '+%y%m%d-%H%M'); DUMP_STAMP=$(date '+%y%m%d-%H-%M')
STATE="$DEST/.collect-state-$RHOST"
note "$RHOST (remote clock $RNOW) -> $DEST"

# ---------------------------------------------------------------- journal
JOURNAL="$DEST/journal-$RHOST-$STAMP.txt"
JARGS=(-o short --no-pager -q)
if (( SINCE_LAST )) && [[ -s "$STATE" ]]; then
    SINCE=$(<"$STATE"); JARGS+=(--since "$SINCE"); note "Journal since $SINCE"
else
    JARGS+=(-b); note "Journal for the current boot$( ((SINCE_LAST)) && echo ' (no previous state for this host yet)')"
fi
JCMD="journalctl $(printf '%q ' "${JARGS[@]}")"
# adm / systemd-journal members read everything; anyone else sees only their own entries
# and a hint on stderr, in which case retry through sudo -n.
rssh "$JCMD" > "$JOURNAL" 2>"$STAGE/journal.err" || true
if [[ ! -s "$JOURNAL" ]] || grep -q 'not seeing messages' "$STAGE/journal.err"; then
    rsudo_capture "$JOURNAL" "$STAGE/journal.err" "$JCMD" || true
fi
if [[ -s "$JOURNAL" ]]; then
    note "journal: $(wc -l < "$JOURNAL") lines, $(stat -c%s "$JOURNAL") bytes"
    echo "$RNOW" > "$STATE"
else
    rm -f "$JOURNAL"; JOURNAL=""
    warn "journal empty: $(tr '\n' ' ' < "$STAGE/journal.err" | cut -c1-160)"
fi

# ---------------------------------------------------------------- package: host facts + monitor logs
PKG=""
if (( DO_PACKAGE )); then
    PKG="$DEST/appliance-logs-$RHOST-$STAMP.tar.gz"
    # The remote side builds a staging tree and streams it back as tar.gz on stdout; everything
    # it runs is unprivileged and read-only. $1 = include Pi-hole logs (0/1).
    if ! rssh "bash -s -- $PIHOLE_LOGS" > "$PKG" 2>"$STAGE/package.err" <<'REMOTE'
set -u
PIHOLE_LOGS=${1:-0}
T=$(mktemp -d /tmp/ke-collect.XXXXXX); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/logs"
{
    echo "# host-info — collected $(date '+%Y-%m-%d %H:%M:%S %Z') on $(hostname) by collect-appliance-logs.sh"
    sec() { printf '\n--- %s ---\n' "$*"; }
    sec "identity"; hostname; uname -a
    . /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-}"
    tr -d '\0' </proc/device-tree/model 2>/dev/null; echo
    sec "uptime / load"; uptime; cat /proc/loadavg
    sec "kernel cmdline"; cat /proc/cmdline
    sec "storage"; findmnt -no SOURCE,FSTYPE,OPTIONS /; df -h / /boot/firmware 2>/dev/null
    d=/sys/block/mmcblk0
    if [[ -d $d ]]; then
        echo "card: $(cat $d/device/name 2>/dev/null) manfid=$(cat $d/device/manfid 2>/dev/null) oemid=$(cat $d/device/oemid 2>/dev/null) date=$(cat $d/device/date 2>/dev/null) serial=$(cat $d/device/serial 2>/dev/null)"
        read -r _ _ _ _ _ _ wsect _ < $d/stat 2>/dev/null && echo "sectors written since boot: $wsect (= $(( wsect / 2048 )) MiB)"
    fi
    for e in /sys/fs/ext4/*/errors_count; do [[ -r $e ]] && echo "$(basename "$(dirname "$e")") ext4 errors_count=$(cat "$e")"; done
    journalctl -k -b -q --no-pager 2>/dev/null | grep -m2 -E 'mmc0: new|mmcblk0: mmc0' || true
    sec "memory"; free -m
    sec "network"; ip -br link; ip -br addr
    # One machine-readable line per interface for the review's RX-dropped check.
    for n in /sys/class/net/*; do
        i=${n##*/}; [[ "$i" == lo || ! -r $n/statistics/rx_packets ]] && continue
        echo "rxstats iface=$i packets=$(cat $n/statistics/rx_packets) dropped=$(cat $n/statistics/rx_dropped) missed=$(cat $n/statistics/rx_missed_errors) errors=$(cat $n/statistics/rx_errors) uptime_s=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)"
    done
    sec "failed units"; systemctl --failed --no-legend --no-pager 2>/dev/null || true
    sec "timers"; systemctl list-timers --all --no-pager 'dns-*' 'net-*' 'power-*' 'pihole-*' 'ke-*' 'apt-*' 'fstrim*' 'logrotate*' 2>/dev/null || true
    sec "services (state, restarts, since)"
    for u in pihole-FTL unbound avahi-daemon systemd-resolved systemd-timesyncd ssh cron; do
        printf '%-18s %s\n' "$u" "$(systemctl show "$u" -p ActiveState,SubState,NRestarts,ActiveEnterTimestamp --value 2>/dev/null | paste -sd' ')"
    done
    # Versions WITHOUT invoking pihole-FTL: an unprivileged FTL run cannot read
    # pihole.toml and logs an error-level line into the appliance's own journal on
    # every collection (self-noise in the exact section meant to catch real problems).
    # Pi-hole's updatechecker maintains the world-readable /etc/pihole/versions.
    sec "versions"
    if [[ -r /etc/pihole/versions ]]; then
        grep -E '^(CORE|WEB|FTL)_VERSION=' /etc/pihole/versions
    else
        echo "pihole versions: /etc/pihole/versions unreadable (skipped; not running FTL unprivileged)"
    fi
    unbound -V 2>/dev/null | head -1 || true
    echo "unbound dpkg diversions: $(dpkg-divert --list 2>/dev/null | grep -c unbound)"
    sec "journal + logs"; journalctl --disk-usage 2>/dev/null || true
    ls -la /var/log/*.log* 2>/dev/null; ls -la /var/log/pihole/ 2>/dev/null || true
    du -sh /etc/pihole/pihole-FTL.db /etc/pihole/gravity.db 2>&1 || true
    sec "power / thermal (vcgencmd needs group video)"
    vcgencmd get_throttled 2>/dev/null || echo "vcgencmd: n/a"; vcgencmd measure_temp 2>/dev/null || true
    for h in /sys/class/hwmon/hwmon*; do
        [[ -r $h/name && -r $h/temp1_input ]] && echo "$(cat "$h/name") $(( $(cat "$h/temp1_input") / 1000 ))'C"
    done
    sec "apt history (tail)"; tail -n 60 /var/log/apt/history.log 2>/dev/null || echo "(not readable or absent)"
    # Collection artifacts are filtered so the tail stays signal: FTL's toml-open
    # error from historical unprivileged probes, and the sudo audit lines of this
    # collector's own root reads (the cache dump, and the Pi-hole logs fetched by
    # --with-pihole-logs, which log "a password is required" when refused).
    # Everything else stays verbatim.
    sec "this boot: warnings and errors (last 40, collector's own noise filtered)"
    journalctl -b -p warning -q --no-pager 2>/dev/null \
        | grep -vE 'openFTLtoml\(\)|COMMAND=/usr/sbin/unbound-control -c /etc/unbound/unbound\.conf dump_cache|COMMAND=/usr/bin/cat /var/log/pihole/(FTL|webserver)\.log' \
        | tail -n 40 || true
} > "$T/host-info.txt" 2>&1
for f in /var/log/dns-health.log /var/log/dns-health.log.1 /var/log/net-snapshot.log /var/log/net-snapshot.log.1 \
         /var/log/stunnel-dot.log \
         /var/log/power-report.log /var/log/power-report.log.1; do
    [[ -r "$f" ]] && cp -p "$f" "$T/logs/" 2>/dev/null
done
if [[ "$PIHOLE_LOGS" == 1 ]]; then
    # Readable only on older images; on current ones (0640 pihole) the local side
    # fetches them through sudo after packaging.
    for f in /var/log/pihole/FTL.log /var/log/pihole/webserver.log; do [[ -r "$f" ]] && cp -p "$f" "$T/logs/" 2>/dev/null; done
fi
tar -C "$T" -czf - .
REMOTE
    then
        rm -f "$PKG"; PKG=""; warn "package failed: $(tr '\n' ' ' < "$STAGE/package.err" | cut -c1-160)"
    elif ! gzip -t "$PKG" 2>/dev/null; then
        rm -f "$PKG"; PKG=""; warn "package is not a valid gzip stream: $(tr '\n' ' ' < "$STAGE/package.err" | cut -c1-160)"
    else
        mkdir -p "$STAGE/pkg" && tar -xzf "$PKG" -C "$STAGE/pkg"
        note "package: $(stat -c%s "$PKG") bytes — $(cd "$STAGE/pkg" && find . -type f | sed 's|^\./||' | sort | tr '\n' ' ')"
    fi
fi

# ---------------------------------------------------------------- Pi-hole logs (root-only)
EXTRA_FILES=()
if (( PIHOLE_LOGS )); then
    for lf in FTL webserver; do
        [[ -f "$STAGE/pkg/logs/$lf.log" ]] && continue     # older image: already in the package
        out="$DEST/pihole-$lf-log-$RHOST-$STAMP.txt"
        if rsudo_capture "$out" "$STAGE/plog.err" "cat /var/log/pihole/$lf.log" && [[ -s "$out" ]]; then
            note "pihole $lf.log: $(wc -l < "$out") lines"; EXTRA_FILES+=("$out")
        else
            rm -f "$out"
            warn "pihole $lf.log skipped (0640 pihole, needs sudo): $(tr '\n' ' ' < "$STAGE/plog.err" | tr -d '\r' | cut -c1-100). FTL's recent log is also at the admin API /api/logs/ftl."
        fi
    done
fi

# ---------------------------------------------------------------- unbound cache dump
DUMP=""
if (( DO_DUMP )); then
    DUMP="$DEST/dns-cache-as-of-$DUMP_STAMP.txt"
    note "cache dump needs root on the appliance$( [[ -t 0 ]] && echo ' — enter YOUR sudo password if asked' )"
    if rsudo_capture "$DUMP" "$STAGE/dump.err" "/usr/sbin/unbound-control -c /etc/unbound/unbound.conf dump_cache" \
       && grep -q '^START_RRSET_CACHE' "$DUMP"; then
        note "cache dump: $(wc -l < "$DUMP") lines ($(grep -c '^;rrset' "$DUMP") rrsets, $(grep -c '^msg ' "$DUMP") messages)"
    else
        rm -f "$DUMP"; DUMP=""
        warn "cache dump skipped (needs sudo on the appliance): $(tr '\n' ' ' < "$STAGE/dump.err" | tr -d '\r' | cut -c1-140). Interactive runs prompt for your password; cron needs the NOPASSWD line from --help. Everything else was collected."
    fi
fi

# ---------------------------------------------------------------- review
HI="$STAGE/pkg/host-info.txt"; LOGS="$STAGE/pkg/logs"
echo
echo "===== $RHOST review ($STAMP) ====="
if [[ -f "$HI" ]]; then
    sed -n '/^--- identity ---/,/^--- uptime/p' "$HI" | sed -n '2,3p;5p' | sed 's/^/  /'
    sed -n '/^--- uptime/,+1p' "$HI" | tail -1 | sed 's/^/  /'
    grep -m1 -E '^card:' "$HI" | sed 's/^/  /' || true
    grep -m1 -E 'sectors written' "$HI" | sed 's/^/  /' || true
    failed=$(sed -n '/^--- failed units ---/,/^--- timers/p' "$HI" | sed '1d;$d' | grep -c . || true)
    echo "  failed units: $failed"
fi
if [[ -n "$JOURNAL" ]]; then review_journal "$JOURNAL"; fi
if [[ -f "$LOGS/dns-health.log" ]]; then
    echo "  health: $(grep -E 'DNS health check completed' "$LOGS/dns-health.log" | tail -1)"
    grep -E '✗|⚠' "$LOGS/dns-health.log" | tail -5 | sed 's/^/    /' || true
fi
if [[ -f "$LOGS/power-report.log" ]]; then
    echo "  power:  $(grep '^trend ' "$LOGS/power-report.log" | tail -1 || echo 'no trend records')"
    # DoT terminator adoption. Post-2026-10 images route stunnel to /var/log/stunnel-dot.log
    # (journald quiet); older images logged to the journal under two syslog tags. Prefer the
    # file; fall back to the journal. These lines are the only per-client DoT attribution
    # (FTL sees all tunneled queries as 127.0.0.1).
    DOT_SRC=""; DOT_LABEL=""
    if [[ -s "$LOGS/stunnel-dot.log" ]]; then
        DOT_SRC="$LOGS/stunnel-dot.log"; DOT_LABEL="file since last rotation"
    elif [[ -n "${JOURNAL:-}" && -s "${JOURNAL:-/nonexistent}" ]]; then
        DOT_SRC="$JOURNAL"; DOT_LABEL="journal window"
    fi
    if [[ -n "$DOT_SRC" ]]; then
        DOT_PEERS=$(grep -oE 'dns-over-tls\] accepted connection from [0-9a-fA-F:.]+' "$DOT_SRC" 2>/dev/null \
            | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+' | sort -u) || true
        if [[ -n "${DOT_PEERS:-}" ]]; then
            DOT_BY_IP=$(cut -d: -f1 <<<"$DOT_PEERS" | sort | uniq -c | sort -rn)
            echo "  dot:    $(wc -l <<<"$DOT_PEERS") TLS connection(s) from $(wc -l <<<"$DOT_BY_IP") client(s) [$DOT_LABEL]: $(awk '{printf "%s(%s) ", $2, $1}' <<<"$DOT_BY_IP" | head -c 120)"
        fi
    fi

    grep '^trend ' "$LOGS/power-report.log" | awk '{for(i=2;i<=NF;i++){split($i,kv,"="); if(kv[1]=="est_w") e+=kv[2]; if(kv[1]=="soc_c") t+=kv[2]; if(kv[1]=="fan_state"){fs++; if(kv[2]+0>0) fon++}}; n++} END{if(n) { printf "          %d runs: mean est-input %.3f W (%.2f kWh/yr), mean SoC %.1f C", n, e/n, e/n*8.76, t/n; if(fs) printf ", fan on %d/%d", fon, fs; printf "\n"}}'
fi
if [[ -f "$LOGS/net-snapshot.log" ]]; then
    # The appliance rotates net-snapshot.log by size, so the hours before a rotation are only
    # in net-snapshot.log.1 (packaged too): read both, oldest first. "since:" is the first
    # record of this collection's window, at or after the --since-last time; without that
    # time, the earliest record collected. No record in the window yet: no "since:" line.
    snaps=$(cat "$LOGS/net-snapshot.log.1" "$LOGS/net-snapshot.log" 2>/dev/null | grep '^snapshot ' || true)
    last=$(tail -n 1 <<<"$snaps")
    win=${SINCE:-}; win=${win/ /T}     # "2026-12-18 21:09:38" -> the records' ts= form
    first=$(awk -v s="ts=$win" '$2 >= s { print; exit }' <<<"$snaps")
    [[ -n "$first" ]] || first=$last
    if [[ -n "$last" ]]; then
        echo "  net:    $last"
        [[ "$first" != "$last" ]] && echo "   since: $first"
        # RA watch (images built with NET_RA_WATCH=y): the highest counts in this collection's
        # records. A device offering an IPv6 default route or DNS server is worth a look.
        ra=$(awk -v s="ts=$win" '$2 >= s { for (i = 3; i <= NF; i++) { split($i, kv, "=")
                 if (kv[1] !~ /^ra_(src|def|dns)$/) continue
                 if (kv[2] == "na") { na = 1; continue }
                 seen = 1; if (kv[2] + 0 > m[kv[1]]) m[kv[1]] = kv[2] + 0 } }
             END { if (seen) printf "%d %d %d", m["ra_src"], m["ra_def"], m["ra_dns"]; else if (na) printf "na" }' <<<"$snaps")
        if [[ "$ra" == na ]]; then
            echo "  ra:     the RA watch is on but could not listen in any record (na): see logs/net-snapshot.log"
        elif [[ -n "$ra" ]]; then
            read -r ra_src ra_def ra_dns <<<"$ra"
            echo "  ra:     IPv6 routers heard: at most $ra_src; offering a default route: $ra_def; announcing a DNS server: $ra_dns$( ((ra_def + ra_dns)) && echo '  <== see the "ra sender" lines in logs/net-snapshot.log')"
        fi
    else
        echo "  net:    no snapshot records yet (appliance predates --journal-summary)"
    fi
fi
# RX dropped: on this LAN the counter grows ~1.0/s from non-IP L2 frames no protocol handler
# takes (measured identical on the build host, Nov 2026); missed/errors > 0 is real loss.
if [[ -f "$HI" ]] && grep -q '^rxstats ' "$HI"; then
    grep '^rxstats ' "$HI" | awk '{for(i=2;i<=NF;i++){split($i,kv,"="); v[kv[1]]=kv[2]}; r=(v["uptime_s"]>0)?v["dropped"]/v["uptime_s"]:0; printf "  rx:     %s dropped %.2f/s over uptime (%s of %s packets), missed %s, errors %s%s\n", v["iface"], r, v["dropped"], v["packets"], v["missed"], v["errors"], ((v["missed"]+v["errors"]>0)?"  <- REAL LOSS":(r>2?"  <- above the ~1.0/s LAN baseline":"")) }'
fi
echo "  files:"
for f in "$JOURNAL" "$DUMP" "$PKG" "${EXTRA_FILES[@]}"; do [[ -n "$f" ]] && printf '    %9d  %s\n' "$(stat -c%s "$f")" "$f"; done
if (( ${#WARNINGS[@]} )); then
    echo "  warnings:"; printf '    %s\n' "${WARNINGS[@]}"
fi
