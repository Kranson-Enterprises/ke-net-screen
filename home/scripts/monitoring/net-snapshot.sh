#!/bin/bash
# net-snapshot.sh — periodic kernel network-stats snapshot for the weekly review.
# Read-only: dumps nstat (IP/TCP/UDP/ICMP SNMP counters) + ss (socket summary and
# listeners) and ends with one grep-able "snapshot" record. Changes nothing.
# Paired with net-snapshot.timer (see etc/systemd/system/).
#
# Usage:
#   ./net-snapshot.sh                    # DEFAULT: nstat shows only counters > 0 (compact)
#   ./net-snapshot.sh --full             # nstat shows ALL counters, including zeros
#   ./net-snapshot.sh --journal-summary  # body to the log file only; print just the "snapshot" record
#                                        # (the service unit runs this way, so journald gets one line per run)
#   ./net-snapshot.sh --help
#
# Record: snapshot ts=<ISO> ip_in= udp_in= udp_noport= udp_in_err= udp_rcvbuf_err= tcp_pass=
#         tcp_act= tcp_retrans= tcp_listen_drop= tcp_listen_overflow= v6_noroute= ra_in=
#         listeners= estab= gw_up= upstream_ok=   (reachability fields appended since
#         v0.3.6: 1 = a reply within 3 s to up to three pings, 0 = none; gateway = the default
#         route, internet = 1.1.1.1, or 9.9.9.9 when 1.1.1.1 is silent; na = no ping)
#         Counters are absolute since boot (nstat -a), so a week of load or loss is the
#         difference between two records:  grep '^snapshot ' /var/log/net-snapshot.log | sed -n '1p;$p'
#         A counter that nstat omits (zero, without -z) prints as 0.
#         With the RA watch on (RA_WATCH=1 in /etc/default/net-snapshot; the image writes it
#         for NET_RA_WATCH=y) the record ends ra_src= ra_def= ra_dns=: the IPv6 routers that
#         answered one solicitation (see ra-watch.py); their details are in the log file.
#
# Log: /var/log/net-snapshot.log is the full record; self-rotates at 2 MiB (about two weeks
#      of hourly runs) with one previous generation kept. Runs by a user who cannot write
#      /var/log print to the terminal only.
#
# Diff a week:  compare two snapshots to spot floods, listen-queue drops, retransmit
#               storms, or unexpected new listeners.
# nstat flags:  -a absolute values, -s do NOT touch the shared history file (so this
#               won't disturb an interactive `nstat` you run by hand), -z include zeros.

set -euo pipefail

FULL=0; JOURNAL_SUMMARY=0
while (( $# )); do
    case "$1" in
        ""|--nonzero|-n)      FULL=0 ;;
        -f|--full|full)       FULL=1 ;;
        -j|--journal-summary) JOURNAL_SUMMARY=1 ;;
        -h|--help)
            sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *)
            echo "net-snapshot.sh: unknown argument '$1' (see --help)" >&2
            exit 2 ;;
    esac
    shift
done
# -z (include zeros) only when --full is requested; default = non-zero counters only.
if (( FULL )); then NSTAT_FLAGS="-asz"; else NSTAT_FLAGS="-as"; fi

LOG_FILE="${LOG_FILE:-/var/log/net-snapshot.log}"   # env override is for tests only
# Self-rotate: the file is the full record; cap it and keep one previous generation.
LOG_MAX_BYTES=2097152   # 2 MiB ≈ two weeks of hourly runs per generation
if [[ -f "$LOG_FILE" ]] && (( $(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0) >= LOG_MAX_BYTES )); then
    mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
fi
# Manual runs without write access to /var/log go to the terminal only.
if ! ( : >> "$LOG_FILE" ) 2>/dev/null; then
    echo "net-snapshot.sh: $LOG_FILE not writable, output to terminal only" >&2
    LOG_FILE=/dev/null
    JOURNAL_SUMMARY=0      # nowhere else for the body to go
fi
TS=$(date '+%Y-%m-%d %H:%M:%S')

# Output plumbing. body: the report — file + stdout normally, file only with
# --journal-summary. record: the one-line snapshot — always file + stdout.
if (( JOURNAL_SUMMARY )); then body() { cat >> "$LOG_FILE"; }; else body() { tee -a "$LOG_FILE"; }; fi
emit()   { echo "$*" | body; }
record() { echo "$*" | tee -a "$LOG_FILE"; }

emit "===== net-snapshot $TS ($( ((FULL)) && echo 'full/all counters' || echo 'non-zero counters only' )) ====="

emit "--- nstat $NSTAT_FLAGS (absolute SNMP counters; retrans/drops/overflows tell the story) ---"
NSTAT_OUT=""
if command -v nstat >/dev/null 2>&1; then
    NSTAT_OUT=$(nstat $NSTAT_FLAGS 2>/dev/null || true)
    printf '%s\n' "$NSTAT_OUT" | body
else
    emit "nstat not installed (package: iproute2)"
fi

emit "--- ss -s (socket summary) ---"
ss -s 2>/dev/null | body || true

emit "--- ss listeners (tcp/udp, with process) ---"
LISTENERS=$(ss -tulpnH 2>/dev/null || true)
printf '%s\n' "$LISTENERS" | body

emit "--- ss established TCP (who is connected) ---"
ESTAB=$(ss -tanH state established 2>/dev/null || true)
printf '%s\n' "$ESTAB" | body

# Optional extras (uncomment if the tools are installed / a firewall uses conntrack):
# emit "--- conntrack flow count (needs conntrack-tools + nf_conntrack) ---"
# command -v conntrack >/dev/null && conntrack -C 2>/dev/null | body || true
# emit "--- recent martian/redirect kernel signals (needs 60-net-observe.conf) ---"
# journalctl -k --since "1 hour ago" 2>/dev/null | grep -iE 'martian|redirect' | tail -20 | body || true

# Reachability: pings to the default gateway and an internet anchor, so a
# WAN or gateway outage is a first-class 0 in hourly history instead of a forensic
# reconstruction (the 2026-10-24 and 10-26 gateway outages were rebuilt from RA deltas).
# A target is up at its first reply to up to three pings 1 s apart, so one lost packet is
# not an outage: -c1 -w3 = stop at one reply, give up after 3 s (with -w, -c counts the
# replies required, so -c3 -w3 would need three). The anchor is 1.1.1.1, then 9.9.9.9 only
# when 1.1.1.1 is silent. Worst case, nothing answers: 3 s gateway + 3 s + 3 s = 9 s.
GW_IP=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
GW_UP=na; UPSTREAM_OK=na; UPSTREAM_VIA=1.1.1.1,9.9.9.9
reach() { ping -c1 -w3 "$1" >/dev/null 2>&1; }
if command -v ping >/dev/null 2>&1; then
    if [[ -n "$GW_IP" ]]; then reach "$GW_IP" && GW_UP=1 || GW_UP=0; fi
    UPSTREAM_OK=0
    for anchor in 1.1.1.1 9.9.9.9; do
        if reach "$anchor"; then UPSTREAM_OK=1; UPSTREAM_VIA=$anchor; break; fi
    done
fi
emit "--- path: gateway(${GW_IP:-?})=$GW_UP internet($UPSTREAM_VIA)=$UPSTREAM_OK ---"

# Optional RA watch: which devices announce themselves as IPv6 routers on this link.
# ra-watch.py sends one Router Solicitation and listens for 4 s; it needs root, and without
# root or without the helper the three fields read na. Off unless the settings file holds
# the line RA_WATCH=1 (the image writes it for NET_RA_WATCH=y); the file is read, never
# sourced.
CONF_FILE="${CONF_FILE:-/etc/default/net-snapshot}"   # env override is for tests only
RA_FIELDS=""
if grep -qx 'RA_WATCH=1' "$CONF_FILE" 2>/dev/null; then
    RA_BIN="$(dirname "$(readlink -f "$0")")/ra-watch.py"
    emit "--- IPv6 router advertisements (ra-watch.py: one solicitation, then 4 s) ---"
    RA_OUT=$(timeout 20 "$RA_BIN" 2>&1 || true)
    printf '%s\n' "$RA_OUT" | body
    RA_FIELDS=$(grep -E '^ra_src=([0-9]+|na) ra_def=([0-9]+|na) ra_dns=([0-9]+|na)$' <<<"$RA_OUT" | tail -n 1 || true)
    RA_FIELDS=${RA_FIELDS:-ra_src=na ra_def=na ra_dns=na}
fi

# One grep-able record per run (see header). The only line journald sees under --journal-summary.
cnt() { local v; v=$(awk -v k="$1" '$1 == k { print $2; exit }' <<<"$NSTAT_OUT"); echo "${v:-0}"; }
n_listen=$(grep -c . <<<"$LISTENERS" || true)
n_estab=$(grep -c . <<<"$ESTAB" || true)
if [[ -n "$NSTAT_OUT" ]]; then
    RECORD=$(printf 'snapshot ts=%s ip_in=%s udp_in=%s udp_noport=%s udp_in_err=%s udp_rcvbuf_err=%s tcp_pass=%s tcp_act=%s tcp_retrans=%s tcp_listen_drop=%s tcp_listen_overflow=%s v6_noroute=%s ra_in=%s listeners=%s estab=%s' \
        "${TS// /T}" "$(cnt IpInReceives)" "$(cnt UdpInDatagrams)" "$(cnt UdpNoPorts)" "$(cnt UdpInErrors)" "$(cnt UdpRcvbufErrors)" \
        "$(cnt TcpPassiveOpens)" "$(cnt TcpActiveOpens)" "$(cnt TcpRetransSegs)" "$(cnt TcpExtListenDrops)" "$(cnt TcpExtListenOverflows)" \
        "$(cnt Ip6OutNoRoutes)" "$(cnt Icmp6InRouterAdvertisements)" "$n_listen" "$n_estab")
    RECORD="$RECORD gw_up=$GW_UP upstream_ok=$UPSTREAM_OK${RA_FIELDS:+ $RA_FIELDS}"
else
    RECORD="snapshot ts=${TS// /T} nstat=unavailable listeners=$n_listen estab=$n_estab gw_up=$GW_UP upstream_ok=$UPSTREAM_OK${RA_FIELDS:+ $RA_FIELDS}"
fi
emit
record "$RECORD"
emit "===== end net-snapshot ====="
