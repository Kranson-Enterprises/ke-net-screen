#!/bin/bash
# render-home-guide.sh — render the appliance's home README and its image-info file at
# build time (ke-guide layer, KE_HOME_GUIDE=y) from the values this build itself uses.
#
# Usage: render-home-guide.sh ROOTFS SRCROOT OUTDIR
#   ROOTFS   the image's root filesystem (read: os-release, pihole.toml, unbound)
#   SRCROOT  the repository (read: git describe of the repo and of vendors/pi-hole)
#   OUTDIR   receives ke-net-screen-home-README.txt and image-info
# Settings come from the build's IGconf_* environment (unset or empty = the default):
#   IGconf_device_hostname, IGconf_network_ipaddress, IGconf_ke_dot_terminator,
#   IGconf_ke_dot_tls_hardening, IGconf_ke_dot_idle_timeout,
#   IGconf_ke_unbound_incoming_num_tcp, IGconf_ke_unbound_outgoing_range,
#   IGconf_ke_ftl_max_tcp_connections
#
# Exit 1 when the template is missing or a placeholder stays unrendered. The output holds
# no private data beyond the box's own address: no password, no DHCP reservations.
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true   # bash >= 5.2: keep "&" in a value literal

USAGE="usage: render-home-guide.sh ROOTFS SRCROOT OUTDIR"
ROOTFS=${1:?$USAGE}
SRC=${2:?$USAGE}
OUT=${3:?$USAGE}
TPL=$SRC/home/guide/ke-net-screen-home-README.txt.in
[[ -r $TPL ]] || { echo "render-home-guide: template missing: $TPL" >&2; exit 1; }
[[ -d $OUT ]] || { echo "render-home-guide: no output directory: $OUT" >&2; exit 1; }

# gitdesc <dir>: `git describe` of the checkout at <dir>, or "unknown". A submodule that is
# not checked out is an empty directory, where git would describe the superproject instead.
gitdesc() {
    local top
    top=$(git -c safe.directory='*' -C "$1" rev-parse --show-toplevel 2>/dev/null) || { echo unknown; return; }
    [[ $(cd "$1" 2>/dev/null && pwd -P) == "$(cd "$top" && pwd -P)" ]] || { echo unknown; return; }
    git -c safe.directory='*' -C "$1" describe --tags --always 2>/dev/null || echo unknown
}

# The value of <key> in pihole.toml's [dhcp] table (quotes and trailing comments dropped).
toml_dhcp() {
    awk -v k="$1" '/^[[:space:]]*\[/ { s = $0; gsub(/[[:space:]]/, "", s) }
        s == "[dhcp]" && $1 == k && $2 == "=" { v = $3; gsub(/"/, "", v); print v; exit }' \
        "$ROOTFS/etc/pihole/pihole.toml" 2>/dev/null || true
}

lease_words() {   # Pi-hole leaseTime ("2h", "1d", "infinite", "") in words
    local v=$1 n u
    case $v in
        '')       echo "Pi-hole's default length"; return ;;
        infinite) echo "no end"; return ;;
    esac
    if [[ $v =~ ^([0-9]+)([smhdw]?)$ ]]; then
        n=${BASH_REMATCH[1]}
        case ${BASH_REMATCH[2]} in
            m) u=minute ;; h) u=hour ;; d) u=day ;; w) u=week ;; *) u=second ;;
        esac
        (( 10#$n == 1 )) || u+=s
        echo "$n $u"
    else
        echo "$v"
    fi
}

NL=$'\n'
IND13='             '            # continuation indent of the top block's values
IND25='                         '  # continuation indent of a "Settings" value

declare -A V

V[IMAGE_COMMIT]=$(gitdesc "$SRC")
if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then V[BUILD_DATE]=$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y-%m-%d)
else V[BUILD_DATE]=$(date -u +%Y-%m-%d); fi
OSR=$ROOTFS/usr/lib/os-release; [[ -r $OSR ]] || OSR=$ROOTFS/etc/os-release
V[DEBIAN]=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$OSR" 2>/dev/null | head -n1 || true)
V[DEBIAN]=${V[DEBIAN]:-unknown}
# The image's name comes from the build setting: while the layer hooks run, the rootfs's
# /etc/hostname still holds the BUILD HOST's name (mmdebstrap copies it in). The file is the
# fallback for tests only.
V[HOSTNAME]=${IGconf_device_hostname:-$(head -n1 "$ROOTFS/etc/hostname" 2>/dev/null || true)}
V[HOSTNAME]=${V[HOSTNAME]:-unknown}
ADDR=${IGconf_network_ipaddress:-}; ADDR=${ADDR%%/*}
V[ADDRESS]=${ADDR:-<this box\'s address>}
V[PIHOLE_CORE]=$(gitdesc "$SRC/vendors/pi-hole")

UV=$(chroot "$ROOTFS" /usr/sbin/unbound -V 2>/dev/null | sed -n '1s/^Version //p' || true)
if [[ -e $ROOTFS/usr/sbin/unbound.distrib ]]; then UP="built from source"; else UP="Debian package"; fi
V[UNBOUND_VERSION]="${UV:-version unknown}, $UP"

# DNS over TLS (stunnel on port 853)
DOT=${IGconf_ke_dot_terminator:-n}
IDLE=${IGconf_ke_dot_idle_timeout:-0}
if [[ $DOT == y ]]; then
    V[DOT_LINE]="on: phones set to automatic Private DNS use encrypted DNS${NL}${IND13}(DNS over TLS, port 853) here, with the same filtering."
    if [[ $IDLE =~ ^[0-9]+$ ]] && (( 10#$IDLE > 0 )); then V[DOT_TUNING]="an idle phone session closes after $((10#$IDLE)) seconds"
    else V[DOT_TUNING]="stunnel's default session timeouts"; fi
    [[ ${IGconf_ke_dot_tls_hardening:-n} == y ]] && V[DOT_TUNING]+="${NL}${IND25}post-quantum key exchange offered first"
else
    V[DOT_LINE]="off on this box."
    V[DOT_TUNING]="off"
fi

# Pi-hole DHCP, from the pihole.toml this image ships. WITHOUT_BOX finishes step 4 of
# IF SOMETHING IS WRONG: how the house gets its network back while this box is out.
IND5='     '
if [[ $(toml_dhcp active) == true ]]; then
    LEASE=$(toml_dhcp leaseTime)
    V[DHCP_LINE]="on: Pi-hole gives each device its address; a lease lasts${NL}${IND13}$(lease_words "$LEASE")."
    case $LEASE in
        infinite) MOVE="Devices move to the router when${NL}${IND5}they are restarted." ;;
        '')       MOVE="Devices move to the router within${NL}${IND5}one lease, or at once when restarted." ;;
        *)        MOVE="Devices move to the router within${NL}${IND5}$(lease_words "$LEASE"), or at once when restarted." ;;
    esac
    # Both settings: the cutover pointed the router's DNS at this box as well as handing it DHCP.
    V[WITHOUT_BOX]="in the internet router's${NL}${IND5}settings, turn its own DHCP back on and set its DNS server back to${NL}${IND5}automatic, then unplug this box. $MOVE"
else
    V[DHCP_LINE]="off on this box: another device, usually the router, gives${NL}${IND13}out the addresses."
    V[WITHOUT_BOX]="in the internet router's${NL}${IND5}settings, set the DNS server back to automatic, then unplug this${NL}${IND5}box. Devices follow at their next renewal, or when restarted."
fi

UIN=${IGconf_ke_unbound_incoming_num_tcp:-10}; UOUT=${IGconf_ke_unbound_outgoing_range:-960}
if [[ $UIN == 10 && $UOUT == 960 ]]; then V[UNBOUND_TCP]="Unbound's default connection limits"
else V[UNBOUND_TCP]="$UIN TCP connections in, $UOUT sockets out"; fi
FTL=${IGconf_ke_ftl_max_tcp_connections:-60}
if [[ $FTL == 60 ]]; then V[FTL_TCP]="FTL's default of 60 TCP workers"
else V[FTL_TCP]="up to $FTL TCP workers"; fi

txt=$(<"$TPL")
for k in "${!V[@]}"; do txt=${txt//"@@$k@@"/"${V[$k]}"}; done
LEFT=$(grep -o '@@[A-Za-z0-9_]*@@' <<<"$txt" | sort -u | tr '\n' ' ' || true)
[[ -z $LEFT ]] || { echo "render-home-guide: unrendered placeholder(s): $LEFT" >&2; exit 1; }
printf '%s\n' "$txt" > "$OUT/ke-net-screen-home-README.txt"

cat > "$OUT/image-info" <<EOF
# ke-net-screen image facts, written at build by render-home-guide.sh (ke-guide layer).
IMAGE_COMMIT=${V[IMAGE_COMMIT]}
BUILD_DATE=${V[BUILD_DATE]}
PIHOLE_INSTALLER=${V[PIHOLE_CORE]}
UNBOUND=${UV:-unknown}
DOT_TERMINATOR=$DOT
EOF
echo "render-home-guide: wrote ke-net-screen-home-README.txt and image-info (${V[IMAGE_COMMIT]}, ${V[BUILD_DATE]})"
