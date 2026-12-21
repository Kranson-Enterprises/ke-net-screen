#!/bin/bash
# validate-deploy-artifacts.sh — post-build validation of the latest build, in two phases:
#
#   1. Deploy artifacts: deployed.json, config.yaml.zst, manifest.zst, *.img.zst, *.sbom.zst
#      and the IDP bundle's image.json + partition payloads. With --image-only (a build with
#      KE_DEPLOY_IMAGE_ONLY=y): deployed.json, config.yaml, manifest and a plain *.img, and
#      no SBOM, IDP bundle or compressed file. With --no-image (ke-net-screen.sh --no-image):
#      the same metadata and no image, SBOM, IDP bundle or compressed file.
#   2. Rootfs contents, when the build's rootfs is still on disk: ~70 read-only checks of
#      what the image actually contains — build integrity, SSH, accounts and privilege,
#      file permissions, kernel/sysctl/modules, systemd units, service configuration,
#      private configuration and leak checks. Ownership is only visible inside the rootless
#      build namespace, so this phase re-runs the script under `podman unshare`; already
#      root (the CI build container, whose rootfs is built in root mode), it runs directly.
#      The checks follow the build's own settings: source or packaged Unbound from the
#      build directory's ke-build.env, DOT_TERMINATOR from bootstrap/final.env.
#      Comparisons against the PRIVATE build sources (private/pihole.toml,
#      private/adlists_export.csv, .env.production) run only when those files exist;
#      secret values are never printed — only file names and counts.
#
# Usage:
#   scripts/validate-deploy-artifacts.sh [deploy_dir] [options]
#     --rootfs DIR        rootfs to check (default: newest ke-net-screen-build/chroot-*/filesystem)
#     --build-log FILE    also scan the build log for copy/missing-file and apt/dpkg errors
#     --artifacts-only    phase 1 only
#     --rootfs-only       phase 2 only
#     --image-only        phase 1 expects the image-only deploy set (KE_DEPLOY_IMAGE_ONLY=y)
#     --no-image          phase 1 expects the no-image deploy set (ke-net-screen.sh --no-image)
#
# Exit: 0 when nothing failed (warnings allowed), 1 on any failure, 2 on a usage error.
# Phase-2 lines are PASS / WARN / FAIL, followed by a "pass / warn / fail" summary.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./common.sh
source "$SCRIPT_DIR/common.sh"

ROOT_DIR="$(get_repo_root "${BASH_SOURCE[0]}")"
DEPLOY_DIR_GLOB="$ROOT_DIR/ke-net-screen-build/deploy-*"
USAGE="Usage: $0 [deploy_dir] [--rootfs DIR] [--build-log FILE] [--artifacts-only|--rootfs-only] [--image-only|--no-image]"

DEPLOY_ARG=""; ROOTFS=""; BUILD_LOG=""; DO_ARTIFACTS=1; DO_ROOTFS=1; IMAGE_ONLY=0; NO_IMAGE=0
while (( $# )); do
  case "$1" in
    --rootfs)         ROOTFS=${2:?--rootfs needs a directory}; shift ;;
    --build-log)      BUILD_LOG=${2:?--build-log needs a file}; shift ;;
    --artifacts-only) DO_ROOTFS=0 ;;
    --rootfs-only)    DO_ARTIFACTS=0 ;;
    --image-only)     IMAGE_ONLY=1 ;;
    --no-image)       NO_IMAGE=1 ;;
    -h|--help)        sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)               echo "$USAGE"; exit 2 ;;
    *)                [[ -z "$DEPLOY_ARG" ]] || { echo "$USAGE"; exit 2; }; DEPLOY_ARG=$1 ;;
  esac
  shift
done
(( IMAGE_ONLY + NO_IMAGE < 2 )) || { echo "--image-only and --no-image exclude each other"; echo "$USAGE"; exit 2; }

# ---------------------------------------------------------------- phase 2 worker
# Runs only inside `podman unshare` (KE_VALIDATE_ROOTFS_WORKER=1, set by the driver below).
# It is its own process, so its counting pass/warn/fail helpers may shadow common.sh's
# fail(). The checks test exit codes themselves, so -e is switched off for them: under -e
# the first `grep -c` with no match would abort the run.
rootfs_checks() {   # rootfs_checks <rootfs-dir> [build-log]
set +e
ROOT=$1
BUILD_LOG=${2:-}
REPO=$ROOT_DIR
[[ -d "$ROOT/etc" && -d "$ROOT/usr" ]] || { echo "not a rootfs: $ROOT" >&2; return 2; }

P=0; W=0; F=0
pass() { P=$((P+1)); printf 'PASS  %s\n' "$*"; }
warn() { W=$((W+1)); printf 'WARN  %s\n' "$*"; }
fail() { F=$((F+1)); printf 'FAIL  %s\n' "$*"; }
sec()  { printf '\n--- %s\n' "$*"; }
note() { printf 'NOTE  %s\n' "$*"; }                        # informational, not counted
# ok <description> <command...>  — PASS when the command succeeds, else FAIL
ok()   { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }
has()  { grep -qE -- "$2" "$ROOT/$1" 2>/dev/null; }          # has <file> <regex>
same() { [[ -f "$ROOT/$2" ]] && cmp -s "$1" "$ROOT/$2"; }     # same <source> <rootfs-path>
inroot() { chroot "$ROOT" "$@"; }                             # host and image are both arm64

# ------------------------------------------------------------------ A. build integrity
sec "A. Build integrity"
# What this build was asked to make, so the checks follow the build's own settings (the CI
# build uses the public template: packaged Unbound, DoT off). ke-net-screen.sh records the
# Unbound mode in the build directory (ke-build.env); DOT_TERMINATOR comes from rpi-image-gen's
# resolved config, bootstrap/final.env, read one key at a time (the file also holds the
# password; nothing else is read or printed). Without the record (a build from before
# 2026-12-09, or a rootfs outside a build directory) the Unbound mode is read from the image
# and DoT is expected, as in production.
BUILDDIR=$(cd "$ROOT/../.." 2>/dev/null && pwd)
UMODE=$(sed -n 's/^KE_BUILD_UNBOUND=//p' "$BUILDDIR/ke-build.env" 2>/dev/null | head -1)
if [[ "$UMODE" == source || "$UMODE" == package ]]; then UHOW="ke-build.env"
elif (( $(inroot dpkg-divert --list 2>/dev/null | grep -c unbound) > 0 )); then UMODE=source; UHOW="no ke-build.env; the image diverts unbound"
else UMODE=package; UHOW="no ke-build.env; the image has no unbound diversion"; fi
DOTV=$(sed -n 's/^IGconf_ke_dot_terminator="\{0,1\}\([yn]\)"\{0,1\}$/\1/p' "$BUILDDIR/bootstrap/final.env" 2>/dev/null | head -1)
if [[ "$DOTV" == y || "$DOTV" == n ]]; then DHOW="bootstrap/final.env"; else DOTV=y; DHOW="no bootstrap/final.env; expected as in production"; fi
note "build settings: Unbound $UMODE ($UHOW); DOT_TERMINATOR $DOTV ($DHOW)"
ok "Pi-hole installer present (basic-install.sh)" test -s "$ROOT/usr/local/src/pihole-installer/basic-install.sh"
ok "first-boot runner present and executable" test -x "$ROOT/usr/local/sbin/run-pihole-firstboot.sh"
ok "first-boot service enabled" test -L "$ROOT/etc/systemd/system/multi-user.target.wants/run-pihole-firstboot.service"
# PIHOLE_EXACT_ALLOW: importer shipped and called at first boot; the staged list (empty by
# default) holds only plain domain names, as the layer hook enforces.
ok "exact-allow importer present and executable" test -x "$ROOT/usr/local/src/pihole/import_exact_allow.py"
ok "first boot runs the exact-allow importer" has usr/local/sbin/run-pihole-firstboot.sh 'import_exact_allow\.py'
XA="$ROOT/usr/local/src/pihole/exact_allow.txt"
if [[ ! -f "$XA" ]]; then fail "exact-allow staging file missing (usr/local/src/pihole/exact_allow.txt)"
elif grep -qvE '^[A-Za-z0-9_.-]+$' "$XA"; then fail "exact-allow staging file holds a line that is not a plain domain name"
else pass "exact-allow staging file: $(grep -c . "$XA") domain(s) for first boot"; fi
if [[ $UMODE == source ]]; then
    for b in unbound unbound-anchor unbound-checkconf unbound-control unbound-host; do
        ok "source-built $b installed" test -x "$ROOT/usr/sbin/$b"
    done
else
    for b in unbound unbound-checkconf unbound-control; do
        ok "packaged $b installed" test -x "$ROOT/usr/sbin/$b"
    done
    note "packaged Unbound: unbound-anchor and unbound-host are separate Debian packages, not installed"
fi
UV=$(inroot /usr/sbin/unbound -V 2>/dev/null | head -1)
if [[ "$UV" =~ ^Version\ 1\.26\. ]]; then pass "unbound runs in the image: $UV"; else fail "unbound -V unexpected: '${UV:-no output}'"; fi
UVFULL=$(inroot /usr/sbin/unbound -V 2>/dev/null)
for feat in "dns64" "validator" "iterator"; do
    if grep -q "$feat" <<<"$UVFULL"; then pass "unbound module linked: $feat"; else fail "unbound module missing: $feat"; fi
done
if CC=$(inroot /usr/sbin/unbound-checkconf /etc/unbound/unbound.conf 2>&1); then
    pass "unbound-checkconf accepts the shipped configuration (inside the image)"
else
    # the trust anchor is created at first boot; that alone is not a config fault
    if grep -qiE "root\.key|auto-trust-anchor|anchor" <<<"$CC"; then
        warn "unbound-checkconf: only the first-boot trust anchor is missing ($(tail -1 <<<"$CC" | cut -c1-90))"
    else
        fail "unbound-checkconf rejects the shipped configuration: $(tail -1 <<<"$CC" | cut -c1-120)"
    fi
fi
if command -v readelf >/dev/null; then
    for b in usr/sbin/unbound usr/sbin/unbound-control; do
        h=$(readelf -hldW "$ROOT/$b" 2>/dev/null); s=$(readelf -sW --dyn-syms "$ROOT/$b" 2>/dev/null)
        grep -q "Type:.*DYN" <<<"$h"      && pass "$b: PIE"            || fail "$b: not PIE"
        grep -q "GNU_RELRO" <<<"$h"       && pass "$b: RELRO"          || fail "$b: no RELRO"
        grep -qE "BIND_NOW|FLAGS.*NOW" <<<"$h" && pass "$b: BIND_NOW (full RELRO)" || warn "$b: lazy binding (partial RELRO)"
        grep -q "GNU_STACK.*RW " <<<"$h"  && pass "$b: non-executable stack" || fail "$b: executable stack"
        grep -q "__stack_chk_fail" <<<"$s" && pass "$b: stack protector" || warn "$b: no stack protector symbol"
        grep -qE "__[a-z]+_chk" <<<"$s"    && pass "$b: FORTIFY_SOURCE"  || warn "$b: no fortified calls seen"
    done
else
    warn "readelf not on this host — binary hardening flags not checked"
fi
if AUD=$(inroot dpkg --audit 2>&1) && [[ -z "$AUD" ]]; then pass "dpkg --audit: no half-installed or unconfigured packages"; else fail "dpkg --audit reports problems: $(head -2 <<<"$AUD" | tr '\n' ' ' | cut -c1-120)"; fi
ND=$(inroot dpkg-divert --list 2>/dev/null | grep -c unbound)
if [[ $UMODE == source ]]; then
    (( ND > 0 )) && pass "dpkg diversions protect the source-built unbound ($ND)" || fail "no unbound dpkg diversions (did ke-unbsrccfg fall back to the package?)"
else
    (( ND == 0 )) && pass "packaged Unbound: no dpkg diversions, the Debian binaries are in place" || fail "the build asked for packaged Unbound, but the image diverts unbound ($ND)"
    inroot dpkg -S /usr/sbin/unbound >/dev/null 2>&1 && pass "packaged Unbound: /usr/sbin/unbound belongs to a Debian package" || fail "packaged Unbound: /usr/sbin/unbound is not from a Debian package"
fi
if [[ -n "$BUILD_LOG" && -f "$BUILD_LOG" ]]; then
    # "cp: " only at line start or after a space: the log echoes hook source, and a bare
    # "cp: " also matches inside words like "incoming-num-tcp: " (false FAIL, 2026-11-22).
    n=$(grep -a -cE "cannot access|No such file|(^|[[:space:]])cp: " "$BUILD_LOG")
    (( n == 0 )) && pass "build log: no 'cannot access / No such file / cp:' lines" || fail "build log: $n copy/missing-file lines (inspect; never quote IGconf lines)"
    n=$(grep -a -ciE "\b(E:|dpkg: error|Traceback|Segmentation fault)" "$BUILD_LOG")
    (( n == 0 )) && pass "build log: no apt/dpkg errors or tracebacks" || fail "build log: $n apt/dpkg error lines"
fi

# ------------------------------------------------------------------ B. SSH
sec "B. SSH"
SC=etc/ssh/sshd_config.d/local_network_only.conf
ok "ssh policy file installed" test -s "$ROOT/$SC"
has $SC '^PermitRootLogin no'                  && pass "PermitRootLogin no" || fail "PermitRootLogin is not 'no'"
has $SC '^AddressFamily inet'                  && pass "ssh AddressFamily inet" || fail "ssh AddressFamily not pinned"
if has $SC 'IGconf_'; then fail "ssh policy still contains an unrendered IGconf_ placeholder"; else pass "ssh policy placeholders rendered"; fi
if has $SC '^ListenAddress ([0-9]{1,3}\.){3}[0-9]{1,3}$'; then pass "ssh ListenAddress is a single IPv4 address"; else fail "ssh ListenAddress missing or not an IPv4 address"; fi
has $SC '^KbdInteractiveAuthentication no'      && pass "keyboard-interactive auth off" || fail "keyboard-interactive auth not disabled"
if grep -hE '^(Ciphers|MACs|KexAlgorithms)' "$ROOT/$SC" | grep -qiE 'cbc|arcfour|3des|hmac-md5|hmac-sha1[^-]|hmac-sha1$|umac-64|diffie-hellman-group1-|group14-sha1|group-exchange-sha1'; then
    fail "weak ssh cipher/MAC/KEX present"; else pass "ssh ciphers/MACs/KEX: no CBC, SHA-1, MD5 or legacy DH"; fi
has $SC '^MACs .*-etm@' && pass "ssh MACs are encrypt-then-MAC" || warn "ssh MACs not restricted to ETM"
has $SC '^KexAlgorithms .*mlkem768x25519-sha256' && pass "ssh offers the ML-KEM post-quantum hybrid key exchange" || warn "ssh KexAlgorithms lacks mlkem768x25519-sha256 (no PQ hybrid for OpenSSH 10 clients)"
# sshd -t on the image itself: a mistyped algorithm or option stops sshd at boot and
# leaves only the console. Host keys are generated per device at first boot, so a
# throwaway key is used (the "Unable to load host key" line for the configured path is
# expected). /dev and /run are tmpfs mounts in a throwaway mount namespace: the rootfs
# is not written.
if [[ -x "$ROOT/usr/sbin/sshd" ]] && command -v unshare >/dev/null; then
    SSHDT=$(unshare -m sh -c '
        for d in run dev; do mount -t tmpfs -o mode=0755 tmpfs "$1/$d" || exit 90; done
        for n in null zero urandom random; do { : > "$1/dev/$n" && mount --bind "/dev/$n" "$1/dev/$n"; } || exit 90; done
        mkdir -p "$1/run/sshd"
        chroot "$1" /usr/bin/ssh-keygen -q -t ed25519 -N "" -f /run/ke-sshd-t-key || exit 90
        chroot "$1" /usr/sbin/sshd -t -h /run/ke-sshd-t-key' sh "$ROOT" 2>&1)
    RC=$?
    SSHDT=$(grep -v '^Unable to load host key: /etc/ssh/ssh_host_' <<<"$SSHDT")
    if (( RC == 0 )) && [[ -z "$SSHDT" ]]; then pass "sshd -t accepts the image's sshd configuration"
    elif (( RC == 0 )); then warn "sshd -t passed with messages: $(head -2 <<<"$SSHDT" | tr '\n' ' ')"
    elif (( RC == 90 )); then warn "sshd -t not run (private /dev, /run or throwaway key failed): $(head -1 <<<"$SSHDT")"
    else fail "sshd -t rejects the image's sshd configuration: $(head -2 <<<"$SSHDT" | tr '\n' ' ')"; fi
else
    warn "sshd -t not run (no sshd in the image, or no unshare on the build host)"
fi
if has etc/ssh/sshd_config '^Include /etc/ssh/sshd_config\.d/\*\.conf'; then pass "sshd_config includes the drop-in directory"; else fail "sshd_config does not include sshd_config.d"; fi
OTHER=$(ls "$ROOT/etc/ssh/sshd_config.d/" 2>/dev/null | grep -v '^local_network_only.conf$' | tr '\n' ' ')
[[ -z "$OTHER" ]] && pass "no other sshd drop-ins that could override the policy" || warn "other sshd drop-ins present (first match wins): $OTHER"
HK=$(ls "$ROOT"/etc/ssh/ssh_host_*_key 2>/dev/null | wc -l)
(( HK == 0 )) && pass "no ssh host keys baked into the image (generated per device)" || fail "$HK ssh host private key(s) baked into the image — every flashed card would share them"
if [[ -s "$ROOT/root/.ssh/authorized_keys" ]]; then fail "root has authorized_keys"; else pass "no authorized_keys for root"; fi
AK=$(find "$ROOT/home" -name authorized_keys -size +0 2>/dev/null | wc -l)
(( AK == 0 )) && pass "no authorized_keys baked in for any user" || warn "$AK authorized_keys file(s) baked into the image"

# ------------------------------------------------------------------ C. accounts and privilege
sec "C. Accounts and privilege"
U0=$(awk -F: '$3==0{print $1}' "$ROOT/etc/passwd" | tr '\n' ' ')
[[ "$U0" == "root " ]] && pass "only root has uid 0" || fail "uid 0 accounts: $U0"
RH=$(awk -F: '$1=="root"{print $2}' "$ROOT/etc/shadow")
[[ "$RH" == "*" || "$RH" == "!"* ]] && pass "root password locked" || fail "root has a usable password hash"
EMPTY=$(awk -F: '$2==""{print $1}' "$ROOT/etc/shadow" | tr '\n' ' ')
[[ -z "$EMPTY" ]] && pass "no account with an empty password" || fail "empty password: $EMPTY"
WITHPW=$(awk -F: '$2 ~ /^\$/{print $1}' "$ROOT/etc/shadow" | tr '\n' ' ')
NPW=$(wc -w <<<"$WITHPW")
(( NPW <= 1 )) && pass "accounts with a password hash: ${WITHPW:-none}" || warn "more than one account has a password hash: $WITHPW"
WEAKH=$(awk -F: '$2 ~ /^\$(1|5)\$/ || ($2 !~ /^[\$!*]/ && $2 != ""){print $1}' "$ROOT/etc/shadow" | tr '\n' ' ')
[[ -z "$WEAKH" ]] && pass "password hashes use yescrypt/SHA-512 (no MD5/SHA-256/DES)" || fail "weak password hash scheme: $WEAKH"
LOGINSH=$(awk -F: '$3>0 && $3<1000 && $7 !~ /(nologin|false|sync)$/{print $1}' "$ROOT/etc/passwd" | tr '\n' ' ')
[[ -z "$LOGINSH" ]] && pass "no system account has a login shell" || warn "system accounts with a login shell: $LOGINSH"
SM="$(stat -c '%a' "$ROOT/etc/shadow") $(inroot stat -c '%U:%G' /etc/shadow)"
[[ "$SM" == "640 root:shadow" || "$SM" == "600 root:root" ]] && pass "/etc/shadow is $SM" || fail "/etc/shadow is $SM"
BADSUDO=0
for f in "$ROOT"/etc/sudoers "$ROOT"/etc/sudoers.d/*; do
    [[ -f "$f" ]] || continue
    m=$(stat -c '%a %u' "$f")
    [[ "$m" == "440 0" ]] && continue
    if [[ "$m" =~ ^[0-7][0145][0145]\ 0$ ]]; then BADSUDO=$((BADSUDO<1?1:BADSUDO)); else BADSUDO=2; fi
    echo "      ${f#$ROOT} is mode ${m% *} uid ${m#* }"
done
case $BADSUDO in
    0) pass "sudoers files are 0440 root" ;;
    1) warn "sudoers file(s) root-owned and not writable by others, but not the 0440 that visudo -c demands (listed above)" ;;
    *) fail "sudoers file writable by non-root or not root-owned" ;;
esac
NOPW=$(grep -rhE '^[^#].*NOPASSWD' "$ROOT/etc/sudoers" "$ROOT/etc/sudoers.d" 2>/dev/null | wc -l)
(( NOPW == 0 )) && pass "no NOPASSWD sudo rule in the image (cache-dump grant stays an operator opt-in)" || fail "$NOPW NOPASSWD sudo rule(s) baked into the image"
VS=$(inroot visudo -c 2>&1 | grep -v "parsed OK")
if [[ -z "$VS" ]]; then pass "visudo -c: sudoers syntax and modes valid"
elif grep -qv "bad permissions" <<<"$VS"; then fail "visudo -c: $(grep -v 'bad permissions' <<<"$VS" | head -1 | cut -c1-120)"
else pass "visudo -c: every sudoers file parses (mode complaint reported above)"; fi

# ------------------------------------------------------------------ D. filesystem permissions
sec "D. Filesystem permissions"
WW=$(find "$ROOT" -xdev \( -path "$ROOT/proc" -o -path "$ROOT/sys" -o -path "$ROOT/dev" \) -prune -o -type f -perm -0002 -print 2>/dev/null | wc -l)
(( WW == 0 )) && pass "no world-writable files" || fail "$WW world-writable file(s)"
WWD=$(find "$ROOT" -xdev \( -path "$ROOT/proc" -o -path "$ROOT/sys" -o -path "$ROOT/dev" \) -prune -o -type d -perm -0002 ! -perm -1000 -print 2>/dev/null | wc -l)
(( WWD == 0 )) && pass "no world-writable directory without the sticky bit" || fail "$WWD world-writable non-sticky directories"
SUID=$(find "$ROOT" -xdev -type f -perm -4000 -printf '/%P\n' 2>/dev/null | sort)
EXPECT_SUID='^/usr/(bin/(chfn|chsh|gpasswd|mount|newgrp|passwd|su|sudo|umount|fusermount3?|pkexec)|lib/(dbus-1\.0/dbus-daemon-launch-helper|openssh/ssh-keysign|polkit-1/polkit-agent-helper-1)|sbin/(mount\.nfs|unix_chkpwd))$'
UNX=$(grep -vE "$EXPECT_SUID" <<<"$SUID" | grep . | tr '\n' ' ')
[[ -z "$UNX" ]] && pass "setuid binaries: $(grep -c . <<<"$SUID"), all on the expected Debian list" || warn "setuid binaries outside the expected list: $UNX"
UNOWN=$(inroot find / -xdev \( -path /proc -o -path /sys -o -path /dev \) -prune -o \( -nouser -o -nogroup \) -print 2>/dev/null | wc -l)
(( UNOWN == 0 )) && pass "no files with an unknown owner or group" || warn "$UNOWN file(s) owned by a uid/gid not in the image's passwd/group"
NRX=0
for f in "$ROOT"/usr/local/bin/* "$ROOT"/usr/local/sbin/*; do
    [[ -f "$f" ]] || continue
    [[ "$(stat -c '%u' "$f")" == 0 && ! $(stat -c '%a' "$f") =~ [2367]$ && ! $(stat -c '%a' "$f") =~ ^.?[2367].$ ]] || { NRX=$((NRX+1)); echo "      ${f#$ROOT} $(stat -c '%a %U' "$f")"; }
done
(( NRX == 0 )) && pass "operator scripts in /usr/local/{bin,sbin} are root-owned, not group/world-writable" || fail "$NRX operator script(s) writable by non-root"
UNITW=$(find "$ROOT/etc/systemd/system" -type f \( -perm -0020 -o -perm -0002 \) 2>/dev/null | wc -l)
(( UNITW == 0 )) && pass "systemd unit files are not group/world-writable" || fail "$UNITW writable unit file(s)"

# ------------------------------------------------------------------ E. kernel / sysctl / modules
sec "E. Kernel, sysctl, modules"
for f in etc/sysctl.d/00-swappiness.conf etc/sysctl.d/20-iodiskperf.conf etc/sysctl.d/99-unbound-tuning.conf etc/modprobe.d/ke-appliance-blacklist.conf; do
    same "$REPO/$f" "$f" && pass "$f matches the repo" || fail "$f missing or differs from the repo"
done
# In systemd-sysctl's order: every *.conf of /usr/lib, /usr/local/lib and /etc sysctl.d,
# sorted by file NAME, a name in /etc masking the same name below it; the last
# assignment of a key wins (so 60-* overrides systemd's 50-default.conf).
declare -A SYSF=()
for f in "$ROOT"/usr/lib/sysctl.d/*.conf "$ROOT"/usr/local/lib/sysctl.d/*.conf "$ROOT"/etc/sysctl.d/*.conf; do
    [[ -f "$f" ]] && SYSF[${f##*/}]=$f
done
ALLSYS=$(for n in $(printf '%s\n' "${!SYSF[@]}" | LC_ALL=C sort); do sed 's/#.*//' "${SYSF[$n]}"; done)
want_sysctl() { # key value; the key may be a sysctl.d pattern (net.ipv4.conf.*.rp_filter), matched literally
    local re last; re=$(sed 's/[][\.*^$]/\\&/g' <<<"$1")
    last=$(grep -E "^\s*$re\s*=" <<<"$ALLSYS" | tail -1 | sed -E 's/.*=\s*//; s/\s+$//')
    [[ "$last" == "$2" ]] && pass "sysctl $1 = $2" || fail "sysctl $1 = '${last:-unset}' (want $2)"
}
# 60-net-observe.conf is the repo's OPTIONAL anti-spoof/redirect file: no layer installs it.
if [[ -f "$ROOT/etc/sysctl.d/60-net-observe.conf" ]]; then
    same "$REPO/etc/sysctl.d/60-net-observe.conf" etc/sysctl.d/60-net-observe.conf && pass "60-net-observe.conf matches the repo" || fail "60-net-observe.conf differs from the repo"
    for k in net.ipv4.conf.all.accept_redirects net.ipv4.conf.default.accept_redirects net.ipv4.conf.all.send_redirects \
             net.ipv4.conf.all.accept_source_route net.ipv6.conf.all.accept_redirects net.ipv6.conf.all.accept_source_route \
             net.ipv4.conf.all.secure_redirects; do want_sysctl "$k" 0; done
    want_sysctl net.ipv4.conf.all.rp_filter 1
    want_sysctl 'net.ipv4.conf.*.rp_filter' 1          # else eth0 keeps systemd's loose 2
    want_sysctl 'net.ipv6.conf.*.accept_redirects' 0   # else eth0 keeps the kernel's 1
    want_sysctl net.ipv4.conf.all.log_martians 1
    same "$REPO/etc/sysctl.d/61-kernel-harden.conf" etc/sysctl.d/61-kernel-harden.conf && pass "61-kernel-harden.conf matches the repo" || fail "61-kernel-harden.conf missing or differs (SYSCTL_HARDENING installs both files)"
else
    warn "posture: SYSCTL_HARDENING is off — optional etc/sysctl.d/60-net-observe.conf is NOT in the image — ICMP redirects accepted and sent, martians not logged, rp_filter left at the distro default"
fi
# One-file kernel toggles (SYSCTL_NO_*), independent of SYSCTL_HARDENING; absent = off.
for spec in "62-ke-no-tiocsti.conf:dev.tty.legacy_tiocsti:0:SYSCTL_NO_TIOCSTI" \
            "63-ke-no-ldisc-autoload.conf:dev.tty.ldisc_autoload:0:SYSCTL_NO_LDISC_AUTOLOAD" \
            "64-ke-no-io-uring.conf:kernel.io_uring_disabled:2:SYSCTL_NO_IO_URING"; do
    IFS=: read -r tf tk tv tt <<<"$spec"
    if [[ -f "$ROOT/etc/sysctl.d/$tf" ]]; then
        same "$REPO/etc/sysctl.d/$tf" "etc/sysctl.d/$tf" && pass "$tf matches the repo ($tt=y)" || fail "$tf differs from the repo"
        want_sysctl "$tk" "$tv"
    else
        note "$tt off: $tf not in the image ($tk stays at the kernel default)"
    fi
done
if grep -qE '^\s*net\.ipv4\.ip_forward\s*=\s*1|^\s*net\.ipv6\.conf\.all\.forwarding\s*=\s*1' <<<"$ALLSYS"; then fail "IP forwarding enabled by a sysctl file"; else pass "no sysctl file enables IP forwarding"; fi
# hardening sysctls the repo does not set today: report as advisory, not failure
# (unprivileged_bpf_disabled=2 and tcp_syncookies=1 are this kernel's built-in defaults,
#  read on the live appliance 2026-11-15; the Yama LSM is not built into the Pi kernel.)
for kv in "kernel.kptr_restrict=1" "kernel.dmesg_restrict=1" "fs.protected_hardlinks=1" "fs.protected_symlinks=1"; do
    k=${kv%%=*}; v=${kv##*=}; last=$(grep -E "^\s*$k\s*=" <<<"$ALLSYS" | tail -1 | sed -E 's/.*=\s*//; s/\s+$//')
    if [[ -z "$last" ]]; then warn "advisory: $k not set by any sysctl file (kernel default applies; hardened value $v)"
    elif (( last >= v )); then pass "sysctl $k = $last"; else warn "advisory: $k = $last (hardened value $v)"; fi
done

# ------------------------------------------------------------------ F. systemd units
sec "F. systemd units"
for t in dns-health-check ke-maintenance net-snapshot power-report pihole-gravity pihole-logflush; do
    ok "$t.timer enabled" test -L "$ROOT/etc/systemd/system/timers.target.wants/$t.timer"
    ok "$t.service present" test -s "$ROOT/etc/systemd/system/$t.service"
done
# RA watch (NET_RA_WATCH, default n): the tool ships either way; only y writes the settings
# line that makes the hourly snapshot call it. The toggle is read from bootstrap/final.env.
RAWV=$(sed -n 's/^IGconf_ke_net_ra_watch="\{0,1\}\([yn]\)"\{0,1\}$/\1/p' "$BUILDDIR/bootstrap/final.env" 2>/dev/null | head -1)
[[ "$(stat -c '%a %U' "$ROOT/usr/local/bin/ra-watch.py" 2>/dev/null)" == "755 root" ]] && pass "ra-watch.py installed 0755 root" || fail "ra-watch.py missing, or not 0755 root"
RAST=$(inroot /usr/local/bin/ra-watch.py --selftest 2>&1); RASTRC=$?
if (( RASTRC == 0 )); then pass "ra-watch.py --selftest passes in the image"
else fail "ra-watch.py --selftest failed in the image"; sed 's/^/      /' <<<"$RAST"; fi
if [[ "${RAWV:-n}" == y ]]; then
    has etc/default/net-snapshot '^RA_WATCH=1$' && pass "RA watch on (NET_RA_WATCH=y): /etc/default/net-snapshot holds RA_WATCH=1" || fail "NET_RA_WATCH=y but /etc/default/net-snapshot lacks the line RA_WATCH=1"
else
    [[ ! -e "$ROOT/etc/default/net-snapshot" ]] && pass "RA watch off (NET_RA_WATCH=n): no /etc/default/net-snapshot" || fail "NET_RA_WATCH is not y but /etc/default/net-snapshot exists"
fi
if [[ $DOTV == y ]]; then
    ok "stunnel-cert-watch.path enabled" test -L "$ROOT/etc/systemd/system/multi-user.target.wants/stunnel-cert-watch.path"
    ok "stunnel cert guard executable" test -x "$ROOT/usr/local/sbin/stunnel-cert-guard.sh"
else
    # DoT off: none of its pieces may ship (first boot enables stunnel@dot when dot.conf exists).
    DOTX=""
    [[ -e "$ROOT/etc/stunnel/dot.conf" ]] && DOTX+="/etc/stunnel/dot.conf "
    [[ -e "$ROOT/usr/local/sbin/stunnel-cert-guard.sh" ]] && DOTX+="stunnel-cert-guard.sh "
    [[ -L "$ROOT/etc/systemd/system/multi-user.target.wants/stunnel-cert-watch.path" ]] && DOTX+="stunnel-cert-watch.path "
    [[ -z "$DOTX" ]] && pass "DOT_TERMINATOR off: no stunnel DoT config, cert guard or cert watch in the image" || fail "DOT_TERMINATOR off, but the image has: $DOTX"
fi
DANG=$(inroot find /etc/systemd/system -xtype l ! -lname /dev/null 2>/dev/null | tr '\n' ' ')
[[ -z "$DANG" ]] && pass "no dangling unit symlinks" || fail "dangling unit symlinks: $DANG"
# Lesson of 2026-11-15: systemd expands %X specifiers and \${VAR} inside Exec lines.
BADX=0
while IFS= read -r line; do
    f=${line%%:*}; body=${line#*:}
    stripped=${body//%%/}
    if grep -qE '%[A-Za-z]' <<<"$stripped" && grep -qE '(/bin/(ba)?sh -c|date \+)' <<<"$body"; then
        BADX=$((BADX+1)); echo "      ${f#$ROOT}: single % in a shell Exec line"
    fi
    if grep -qE '\$\{[A-Za-z_][A-Za-z0-9_]*[^A-Za-z0-9_}]' <<<"$body"; then
        BADX=$((BADX+1)); echo "      ${f#$ROOT}: \${...} with a shell operator in an Exec line (systemd expands it to empty)"
    fi
done < <(grep -rHE '^Exec(Start|StartPre|StartPost|Stop|Reload)=' "$ROOT/etc/systemd/system" 2>/dev/null)
(( BADX == 0 )) && pass "no Exec line with an unescaped % specifier or shell-style \${...}" || fail "$BADX Exec line(s) that systemd would rewrite before the shell runs"
EXMISS=0
while IFS= read -r line; do
    f=${line%%:*}; exe=$(sed -E 's/^Exec[A-Za-z]+=[-@:+!]*//' <<<"${line#*:}" | awk '{print $1}')
    [[ "$exe" == /* ]] || continue
    [[ -e "$ROOT$exe" || -L "$ROOT$exe" ]] || { EXMISS=$((EXMISS+1)); echo "      ${f#$ROOT}: $exe not in the image"; }
done < <(grep -rHE '^Exec(Start|StartPre|StartPost)=' "$ROOT/etc/systemd/system" 2>/dev/null)
(( EXMISS == 0 )) && pass "every Exec binary named by a ke unit exists in the image" || warn "$EXMISS Exec target(s) absent at build time (expected only for binaries the first-boot installer provides)"
if command -v systemd-analyze >/dev/null; then
    VOUT=$(systemd-analyze verify --root="$ROOT" --man=no "$ROOT"/etc/systemd/system/{dns-health-check,ke-maintenance,net-snapshot,power-report}.{service,timer} 2>&1 | grep -vE "^$" | grep -E "/etc/systemd/system/(dns-health-check|ke-maintenance|net-snapshot|power-report)" )
    [[ -z "$VOUT" ]] && pass "systemd-analyze verify: ke monitoring/maintenance units parse cleanly" || warn "systemd-analyze verify: $(wc -l <<<"$VOUT") note(s): $(head -2 <<<"$VOUT" | cut -c1-140 | tr '\n' '|')"
fi
MID=$(stat -c%s "$ROOT/etc/machine-id" 2>/dev/null || echo 0)
if (( MID <= 1 )) || grep -qx uninitialized "$ROOT/etc/machine-id" 2>/dev/null; then pass "machine-id not baked in (unique per device)"; else fail "machine-id is baked into the image — every card would share it"; fi

# ------------------------------------------------------------------ G. services configuration
sec "G. Service configuration"
same "$REPO/etc/unbound/unbound.conf.d/pi-hole.conf" etc/unbound/unbound.conf.d/pi-hole.conf && pass "unbound pi-hole.conf matches the repo" || fail "unbound pi-hole.conf missing or differs"
same "$REPO/etc/unbound/unbound.conf.d/ke-observability.conf" etc/unbound/unbound.conf.d/ke-observability.conf && pass "unbound ke-observability.conf matches the repo" || fail "ke-observability.conf missing or differs"
UC=etc/unbound/unbound.conf.d/pi-hole.conf
# UNBOUND_INCOMING_NUM_TCP: a drop-in only when the value is not Unbound's default 10.
UT=etc/unbound/unbound.conf.d/ke-incoming-tcp.conf
if [[ -f "$ROOT/$UT" ]]; then
    NTCP=$(sed -n 's/^[[:space:]]*incoming-num-tcp:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$ROOT/$UT")
    [[ -n "$NTCP" ]] || fail "$UT: no incoming-num-tcp line"
else
    note "UNBOUND_INCOMING_NUM_TCP default: Unbound's incoming-num-tcp 10 (no drop-in)"
fi
# UNBOUND_OUTGOING_RANGE: a drop-in only when the value is not Unbound's default 960.
UR=etc/unbound/unbound.conf.d/ke-outgoing-range.conf
if [[ -f "$ROOT/$UR" ]]; then
    NOUT=$(sed -n 's/^[[:space:]]*outgoing-range:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$ROOT/$UR")
    [[ -n "$NOUT" ]] || fail "$UR: no outgoing-range line"
else
    note "UNBOUND_OUTGOING_RANGE default: no drop-in ($([[ $UMODE == source ]] && echo "Unbound's 960 in this select() build" || echo "the packaged build's own default"))"
fi
UN=${NTCP:-10}; UO=${NOUT:-960}
if [[ $UMODE == source ]]; then
    # Budget of this select()-loop build (daemon/unbound.c checkrlimits; 1 thread, 1 interface):
    # incoming + outgoing + 24 <= 1,024, outgoing >= 600 (above 512 queries per thread).
    if (( UN >= 1 && UO >= 600 && UN + UO + 24 <= 1024 )); then
        pass "unbound descriptor budget: incoming-num-tcp $UN + outgoing-range $UO + 24 = $((UN + UO + 24)) of 1,024 ($((1024 - UN - UO - 24)) spare)"
    else
        fail "unbound descriptor budget broken: incoming-num-tcp $UN, outgoing-range $UO (need >= 1, >= 600, sum + 24 <= 1,024)"
    fi
else
    note "packaged Unbound (Debian's libevent build): the select() descriptor budget does not apply"
    UO=${NOUT:-}
fi
# What Unbound itself resolves from the whole config (works although the first-boot trust
# anchor is missing in the image). Packaged Unbound without a drop-in: its own default, noted.
for o in incoming-num-tcp:$UN outgoing-range:$UO; do
    got=$(inroot /usr/sbin/unbound-checkconf -o "${o%%:*}" /etc/unbound/unbound.conf 2>/dev/null | tail -1 || true)
    if [[ -z "${o#*:}" ]]; then note "unbound-checkconf -o ${o%%:*} = ${got:-?} (the packaged build's default; no drop-in)"
    elif [[ "$got" == "${o#*:}" ]]; then pass "unbound-checkconf -o ${o%%:*} = $got"
    else fail "unbound-checkconf -o ${o%%:*} = '${got:-?}', expected ${o#*:}"; fi
done
# FTL_MAX_TCP_CONNECTIONS: a misc.dnsmasq_lines entry only when the value is not FTL's 60.
# Rung rule: at most half of Unbound's incoming-num-tcp. Past half, Unbound gives each new
# connection a timeout of 1.2 s or less that also runs during recursion (EDE 23 rung).
PH=etc/pihole/pihole.toml
FM=$(grep -oE '"max-tcp-connections=[0-9]+"' "$ROOT/$PH" 2>/dev/null | grep -oE '[0-9]+' || true)
FC=$(grep -c . <<<"$FM" || true)
if (( FC > 1 )); then fail "$PH: $FC max-tcp-connections entries (expected at most one)"
elif [[ -n "$FM" ]]; then
    if (( FM >= 1 && FM <= UN / 2 )); then pass "FTL max-tcp-connections $FM, at most half of Unbound's $UN incoming TCP (FTL_MAX_TCP_CONNECTIONS; overflow waits at FTL)"
    else fail "FTL max-tcp-connections $FM is above half of Unbound's incoming-num-tcp $UN (Unbound would shorten timeouts: EDE 23)"; fi
elif (( 60 <= UN / 2 )); then
    pass "FTL_MAX_TCP_CONNECTIONS default: FTL's 60 TCP workers, at most half of Unbound's $UN incoming TCP"
else
    note "FTL_MAX_TCP_CONNECTIONS default: FTL's 60 TCP workers feed Unbound's $UN incoming TCP buffers (inverted rung, see SCALING.md)"
fi
has $UC '^\s*interface: 127\.0\.0\.1'       && pass "unbound listens on loopback only" || fail "unbound interface is not loopback"
if grep -E '^\s*interface:' "$ROOT/$UC" | grep -qvE '127\.0\.0\.1|::1'; then fail "unbound has a non-loopback interface line"; else pass "no non-loopback unbound interface"; fi
has $UC '^\s*harden-glue: yes'              && pass "unbound harden-glue" || fail "harden-glue off"
has $UC '^\s*harden-dnssec-stripped: yes'   && pass "unbound harden-dnssec-stripped" || fail "harden-dnssec-stripped off"
has $UC 'validator'                         && pass "DNSSEC validator in module-config" || fail "validator missing from module-config"
has $UC '^\s*private-address: 192\.168\.0\.0/16' && pass "DNS-rebinding protection (private-address)" || fail "private-address rebinding protection missing"
if grep -rqE '^\s*(forward-addr|forward-host):' "$ROOT/etc/unbound" 2>/dev/null; then warn "unbound has a forwarder configured (design is full recursion)"; else pass "unbound is a full recursor (no forwarders)"; fi
if grep -rqE '^\s*control-interface:\s*(0\.0\.0\.0|::0|::$|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)' "$ROOT/etc/unbound" 2>/dev/null && ! grep -rqE '^\s*control-interface:\s*127\.' "$ROOT/etc/unbound"; then fail "unbound remote-control bound beyond loopback"; else pass "unbound remote-control not exposed beyond loopback"; fi
SD=etc/stunnel/dot.conf
if [[ $DOTV == y ]]; then
ok "stunnel DoT config present" test -s "$ROOT/$SD"
has $SD '^\s*setuid = stunnel4' && has $SD '^\s*setgid = stunnel4' && pass "stunnel drops privilege to stunnel4" || fail "stunnel privilege drop missing"
has $SD '^\s*sslVersionMin = TLSv1\.[23]' && pass "stunnel minimum TLS 1.2+" || fail "stunnel sslVersionMin not pinned"
has $SD '^\s*connect = 127\.0\.0\.1:53' && pass "stunnel forwards to the local resolver only" || fail "stunnel connect target unexpected"
# DOT_TLS_HARDENING=y: ML-KEM-first key exchange and AEAD-only TLS 1.2.
if has $SD '^\s*curves\s*=' || has $SD '^\s*ciphers\s*='; then
    has $SD '^curves = X25519MLKEM768:' && pass "DoT key exchange offers ML-KEM-768 + X25519 first (DOT_TLS_HARDENING=y)" || fail "DoT curves line present but X25519MLKEM768 is not first"
    has $SD '^ciphers = ECDHE\+AESGCM:ECDHE\+CHACHA20$' && pass "DoT TLS 1.2 limited to AEAD suites (no CBC, no SHA-1 MAC)" || fail "DoT ciphers line is not the AEAD-only list"
elif [[ -s "$ROOT/$SD" ]]; then
    note "DOT_TLS_HARDENING off: stunnel default groups (no ML-KEM) and TLS 1.2 CBC suites accepted"
fi
# DOT_IDLE_TIMEOUT: TIMEOUTidle (5-3600) plus TIMEOUTclose = 2, appended to [dns-over-tls].
if has $SD '^\s*TIMEOUT(idle|close)\s*='; then
    DI=$(sed -n 's/^TIMEOUTidle = \([0-9][0-9]*\)$/\1/p' "$ROOT/$SD")
    if [[ -n "$DI" ]] && (( DI >= 5 && DI <= 3600 )) && has $SD '^TIMEOUTclose = 2$' \
        && [[ "$(grep -E '^\[|^TIMEOUT' "$ROOT/$SD" | sed -n '/^\[dns-over-tls\]/,$p' | grep -c '^TIMEOUT')" == 2 ]]; then
        pass "DoT sessions: TIMEOUTidle $DI, TIMEOUTclose 2 in [dns-over-tls] (DOT_IDLE_TIMEOUT; idle sessions free their FTL worker)"
    else
        fail "DoT TIMEOUT lines present but not TIMEOUTidle 5-3600 + TIMEOUTclose 2 inside [dns-over-tls]"
    fi
elif [[ -s "$ROOT/$SD" ]]; then
    note "DOT_IDLE_TIMEOUT off: stunnel's default timeouts (idle 12 h; FTL ends DoT workers after 300 s)"
fi
else
    note "DOT_TERMINATOR off: stunnel DoT configuration checks skipped (section F checks that none ships)"
fi
if [[ -e "$ROOT/etc/pihole/tls.pem" ]]; then fail "tls.pem (private key) baked into the image"; else pass "no TLS private key baked in (issued at first boot)"; fi
KEYS=$(grep -rlE -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----' "$ROOT/etc" "$ROOT/usr/local" "$ROOT/root" "$ROOT/home" 2>/dev/null | grep -vE '/ssl/private/ssl-cert-snakeoil\.key$' | sed "s|$ROOT||" | tr '\n' ' ')
[[ -z "$KEYS" ]] && pass "no private keys anywhere under /etc, /usr/local, /root, /home" || fail "private key material in the image: $KEYS"
same "$REPO/etc/systemd/journald.conf.d/ke-journald.conf" etc/systemd/journald.conf.d/ke-journald.conf && pass "journald budget drop-in matches the repo" || fail "journald drop-in missing or differs"
same "$REPO/etc/systemd/timesyncd.conf.d/ke-timesync.conf" etc/systemd/timesyncd.conf.d/ke-timesync.conf && pass "timesyncd drop-in matches the repo" || fail "timesyncd drop-in missing or differs"
same "$REPO/etc/avahi/avahi-daemon.conf" etc/avahi/avahi-daemon.conf && pass "avahi-daemon.conf matches the repo" || warn "avahi-daemon.conf differs from the repo (rendered at build?)"
same "$REPO/etc/apt/apt.conf.d/52ke-unattended-upgrades" etc/apt/apt.conf.d/52ke-unattended-upgrades && pass "unattended-upgrades policy matches the repo" || fail "unattended-upgrades policy missing or differs"
same "$REPO/etc/apt/apt.conf.d/20auto-upgrades" etc/apt/apt.conf.d/20auto-upgrades && pass "auto-upgrades switch matches the repo" || fail "20auto-upgrades missing or differs"
has etc/apt/apt.conf.d/52ke-unattended-upgrades 'Automatic-Reboot "false"' && pass "unattended-upgrades never reboots on its own" || fail "Automatic-Reboot not false"
inroot dpkg -s unattended-upgrades >/dev/null 2>&1 && pass "unattended-upgrades package installed" || fail "unattended-upgrades package not installed"
BADPK=""
for p in telnetd inetutils-telnetd rsh-server rsh-redone-server vsftpd proftpd-basic tftpd-hpa nfs-kernel-server samba snmpd xinetd rpcbind apache2 nginx lighttpd; do
    inroot dpkg -s "$p" 2>/dev/null | grep -q '^Status: install ok installed' && BADPK+="$p "
done
[[ -z "$BADPK" ]] && pass "no legacy/unneeded network daemons installed (telnet, ftp, rsh, nfs, samba, snmp, rpcbind, web servers)" || fail "unwanted network daemon package(s): $BADPK"
if grep -rhE -v '^\s*(//|#)' "$ROOT/etc/apt/sources.list" "$ROOT/etc/apt/sources.list.d" "$ROOT/etc/apt/apt.conf.d" 2>/dev/null | grep -qE 'http://(localhost|127\.|192\.168\.|10\.)|file:/home|Acquire::.*Proxy|Dir::Cache'; then fail "apt config points at a build-host cache/proxy"; else pass "apt config carries no build-host cache or proxy"; fi
if grep -rhE '^\s*(deb|URIs:)' "$ROOT/etc/apt/sources.list" "$ROOT/etc/apt/sources.list.d" 2>/dev/null | grep -q 'http://'; then
    if grep -rqE 'Signed-By|signed-by' "$ROOT/etc/apt/sources.list" "$ROOT/etc/apt/sources.list.d" 2>/dev/null; then pass "apt sources are signature-pinned (Signed-By) — plain http transport is integrity-protected"; else warn "apt sources use http without Signed-By pinning"; fi
else pass "apt sources use https only"; fi
# NETWORK_IPV6_LOCAL_PREFIX (ke-netcfg): IPv6 off on the LAN link (the default), or the
# appliance announces a unique local /64 with router lifetime 0, no DHCPv6, no DNS servers,
# no search domains and no forwarding, and takes no address in it.
NW=$(cd "$ROOT" && ls etc/systemd/network/01-*.network 2>/dev/null | head -1)
if [[ -z "$NW" ]]; then fail "no etc/systemd/network/01-*.network (ke-netcfg)"
elif has "$NW" '^IPv6SendRA=yes$'; then
    NWP=$(sed -n 's/^Prefix=//p' "$ROOT/$NW" | head -1)
    MISS=""
    for k in IPv6AcceptRA=no LinkLocalAddressing=ipv6 IPv6Forwarding=no RouterLifetimeSec=0 Managed=no \
             OtherInformation=no EmitDNS=no EmitDomains=no UplinkInterface=:none Assign=no; do
        has "$NW" "^${k}\$" || MISS+=" $k"
    done
    if [[ -z "$MISS" ]] && grep -qE '^fd[0-9a-f]{2}(:[0-9a-f]{1,4}){2,3}::/64$' <<<"$NWP"; then
        pass "IPv6 local addresses: $NW announces $NWP (router lifetime 0, no DHCPv6, no DNS, no forwarding)"
    else fail "IPv6 local addresses: $NW is incomplete (missing:${MISS:- none}; prefix '$NWP')"; fi
    # ke-avhicfg: IPv6 mDNS stays on for paired devices, but no reflecting between IPv4 and
    # IPv6 on the one LAN link (avahi counts eth0.IPv4 and eth0.IPv6 as two networks).
    if has etc/avahi/avahi-daemon.conf '^reflect-ipv=no$' && has etc/avahi/avahi-daemon.conf '^use-ipv6=yes$'; then
        pass "avahi with IPv6 local addresses: use-ipv6=yes, reflect-ipv=no"
    else fail "avahi with IPv6 local addresses: want use-ipv6=yes and reflect-ipv=no in etc/avahi/avahi-daemon.conf"; fi
elif has "$NW" '^LinkLocalAddressing=no$' && has "$NW" '^IPv6AcceptRA=no$'; then
    pass "IPv6 off on the LAN link ($NW: no link-local address, Router Advertisements ignored)"
    RIPV=$(sed -n 's/^reflect-ipv=//p' "$REPO/etc/avahi/avahi-daemon.conf" | head -1)
    if has etc/avahi/avahi-daemon.conf "^reflect-ipv=${RIPV}\$"; then pass "avahi reflect-ipv as in the repository (${RIPV}; inert without IPv6)"
    else fail "avahi reflect-ipv differs from the repository although IPv6 is off"; fi
else fail "$NW: IPv6 is neither off nor in local-prefix mode"; fi

# ------------------------------------------------------------------ H. private configuration and leak checks
sec "H. Private configuration and leaks"
if [[ -f "$REPO/private/pihole.toml" ]]; then
    PT=""
    c=etc/pihole/pihole.toml
    # Report key NAMES only. Other differing lines (list entries such as dhcp.hosts
    # "MAC,IP,name", comments) are counted, never printed: they hold household data.
    # Undo the build-added FTL_MAX_TCP_CONNECTIONS entry first (ke-piholecfg makes it the
    # first element of misc.dnsmasq_lines); section G checks its value.
    DIFFL=$(diff "$REPO/private/pihole.toml" <(sed -E -e 's/^(\s*dnsmasq_lines = \[) "max-tcp-connections=[0-9]+" \]/\1]/' \
        -e 's/^(\s*dnsmasq_lines = \[) "max-tcp-connections=[0-9]+",/\1/' "$ROOT/$c" 2>/dev/null) 2>/dev/null | grep '^[<>]' | sed -E 's/^[<>]\s*//' || true)
    DK=$(grep -E '^[A-Za-z0-9_.-]+\s*=' <<<"$DIFFL" | sed -E 's/\s*=.*//' | sort -u | tr '\n' ' ')
    NL=$(grep -cvE '^[A-Za-z0-9_.-]+\s*=|^\s*$' <<<"$DIFFL")
    if [[ ! -f "$ROOT/$c" ]]; then fail "no pihole.toml in the image"
    elif [[ -z "$DIFFL" ]]; then pass "image carries the PRIVATE pihole.toml, byte-identical"
    elif [[ "$DK" == "IPv4 " && "$NL" == 0 ]]; then pass "image carries the PRIVATE pihole.toml (only the build-rendered IPv4 line differs)"
    else fail "image pihole.toml differs from the private source: keys [${DK% }] and $NL other line(s) (list entries/comments, not printed)"; fi
    cmp -s "$ROOT/etc/pihole/pihole.toml" "$ROOT/usr/local/src/pihole/pihole.toml" && pass "first-boot seed copy of pihole.toml matches /etc/pihole" || fail "the two pihole.toml copies in the image differ"
    NRES=$(grep -cE '^\s*"[0-9A-Fa-f:]{17},' "$REPO/private/pihole.toml")
    (( NRES > 0 )) && pass "private pihole.toml holds $NRES static DHCP reservation line(s)" || warn "no static DHCP reservations found in the private toml (pattern may not match its format)"
fi
if [[ -f "$REPO/private/adlists_export.csv" ]]; then
    AL=$(find "$ROOT/usr/local" "$ROOT/home" -name adlists_export.csv 2>/dev/null | head -1)
    [[ -n "$AL" ]] && cmp -s "$REPO/private/adlists_export.csv" "$AL" && pass "image carries the PRIVATE adlist export" || fail "image adlist export is not the private build source"
fi
if grep -rqsF 'Ch@ngeM3' "$ROOT/etc" "$ROOT/usr/local" "$ROOT/root" "$ROOT/home" 2>/dev/null; then fail "the PUBLIC example password is present in the image"; else pass "public example password not present in the image"; fi
ENVF="$REPO/.env.production"
if [[ -r "$ENVF" ]]; then
    PW=$(grep -m1 -E '^PIHOLE_PASSWORD=' "$ENVF" | sed -E "s/^PIHOLE_PASSWORD=//; s/^['\"]//; s/['\"]$//")
    if [[ ${#PW} -ge 6 ]]; then
        mapfile -t HITS < <(grep -rlsF -- "$PW" "$ROOT/etc" "$ROOT/usr/local" "$ROOT/root" "$ROOT/home" "$ROOT/var/lib" "$ROOT/opt" 2>/dev/null)
        LEAK=0
        for h in "${HITS[@]}"; do
            m=$(stat -c '%a' "$h")
            if [[ $m =~ [4567]$ ]]; then LEAK=$((LEAK+1)); echo "      world-readable file contains the admin password: ${h#$ROOT} ($m)"; else echo "      (restricted) password present in ${h#$ROOT} mode $m"; fi
        done
        (( LEAK == 0 )) && pass "admin password is not in any world-readable file (${#HITS[@]} restricted file(s) hold it for first boot)" || fail "$LEAK world-readable file(s) contain the admin password"
    else warn "could not read PIHOLE_PASSWORD from .env.production — plaintext-password scan skipped"; fi
    unset PW
    # The staged exact-allow list must be the private build source's PIHOLE_EXACT_ALLOW.
    XWANT=$(grep -m1 -E '^PIHOLE_EXACT_ALLOW=' "$ENVF" | sed -E "s/^PIHOLE_EXACT_ALLOW=//; s/^['\"]//; s/['\"]$//" \
        | tr ';' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' || true)
    XHAVE=$(grep -v '^$' "$ROOT/usr/local/src/pihole/exact_allow.txt" 2>/dev/null || true)
    if [[ "$XWANT" == "$XHAVE" ]]; then pass "image stages the private PIHOLE_EXACT_ALLOW list ($(grep -c . <<<"$XHAVE") domain(s))"
    else fail "image exact-allow list differs from .env.production PIHOLE_EXACT_ALLOW"; fi
    # The announced IPv6 local prefix must be the private build source's NETWORK_IPV6_LOCAL_PREFIX.
    V6WANT=$(grep -m1 -E '^NETWORK_IPV6_LOCAL_PREFIX=' "$ENVF" | sed -E "s/^NETWORK_IPV6_LOCAL_PREFIX=//; s/^['\"]//; s/['\"]$//" | tr 'A-F' 'a-f' || true)
    V6HAVE=$(sed -n 's/^Prefix=//p' "$ROOT"/etc/systemd/network/01-*.network 2>/dev/null | head -1)
    if [[ "$V6WANT" == "$V6HAVE" ]]; then pass "image IPv6 local prefix matches .env.production NETWORK_IPV6_LOCAL_PREFIX ($([[ -n "$V6HAVE" ]] && echo set || echo 'empty: IPv6 off'))"
    else fail "image IPv6 local prefix differs from .env.production NETWORK_IPV6_LOCAL_PREFIX"; fi
fi
ENVIN=$(find "$ROOT" -xdev \( -name '.env' -o -name '.env.production' -o -name '.env.*' \) -type f 2>/dev/null | grep -vE '/(node_modules|python3?[^/]*)/' | sed "s|$ROOT||" | tr '\n' ' ')
[[ -z "$ENVIN" ]] && pass "no .env file copied into the image" || fail ".env file(s) in the image: $ENVIN"
BH=$(hostname)
if grep -rqsF -- "$BH" "$ROOT/etc" 2>/dev/null; then warn "build host name appears under /etc in the image: $(grep -rlsF -- "$BH" "$ROOT/etc" | sed "s|$ROOT||" | head -3 | tr '\n' ' ')"; else pass "build host name not present under /etc"; fi
if grep -rqsF -- "$REPO" "$ROOT/etc" "$ROOT/usr/local" 2>/dev/null; then warn "build host repo path appears in the image: $(grep -rlsF -- "$REPO" "$ROOT/etc" "$ROOT/usr/local" | sed "s|$ROOT||" | head -3 | tr '\n' ' ')"; else pass "no build-host path leaked into /etc or /usr/local"; fi
HIST=$(find "$ROOT/root" "$ROOT/home" -maxdepth 2 \( -name '.bash_history' -o -name '.viminfo' -o -name '.lesshst' -o -name '.python_history' \) -size +0 2>/dev/null | wc -l)
(( HIST == 0 )) && pass "no shell/editor history files in the image" || warn "$HIST history file(s) in the image"
has etc/hostname '^ke-' && pass "hostname set ($(cat "$ROOT/etc/hostname"))" || warn "hostname is '$(cat "$ROOT/etc/hostname" 2>/dev/null)'"
# First boot runs systemd-sysusers. rpi-image-gen >= v2.10.0's 00-account-registry.conf repeats
# accounts packages declare, and every non-identical repeat logs a warning; the ke-00 late hook
# postbuild20-sysusers-registry drops those lines.
if [[ -x "$ROOT/usr/bin/systemd-sysusers" ]]; then
    SUC=$(inroot systemd-sysusers --dry-run 2>&1 | grep -c 'Conflict with earlier configuration')
    (( SUC == 0 )) && pass "systemd-sysusers: no conflicting sysusers.d lines (first boot logs none)" \
        || fail "systemd-sysusers: $SUC conflicting sysusers.d line(s); see layer/ke-00-layer.d/hooks/late/postbuild20-sysusers-registry"
fi
# Orphaned packages would be removed by unattended-upgrades on a new card's first day; the
# ke-00 late hook customize90-purge-orphans purges them at build.
ORPH=$(inroot apt-get -s autoremove 2>/dev/null | awk '$1 == "Remv" || $1 == "Purg" { printf "%s ", $2 }')
[[ -z "$ORPH" ]] && pass "apt-get -s autoremove removes nothing (no orphaned packages)" \
    || fail "orphaned packages in the image: $ORPH(see layer/ke-00-layer.d/hooks/late/customize90-purge-orphans)"
# udevd logs a warning at every boot for each broken rule line (the ke-03 hook masks the
# packaged 90-alsa-restore.rules for that reason).
UDV=$(inroot udevadm verify --resolve-names=never 2>&1); UDRC=$?
if (( UDRC == 0 )); then pass "udevadm verify: every udev rules file is clean ($(grep -oE '[0-9]+ udev rules files' <<<"$UDV"))"
else fail "udevadm verify: broken udev rules (each line is a boot-time udevd warning)"; grep -E 'rules:[0-9]+ ' <<<"$UDV" | sed "s|$ROOT||; s/^/      /" | head -8; fi

# ------------------------------------------------------------------ I. home guide
# KE_HOME_GUIDE (default y; ke-guide layer): all of the guide or none of it. The README is
# rendered from build values, so it is checked for leftovers and for household data: the
# only IPv4 address it may name is the box's own, and no DHCP reservation name may appear
# (names are counted, never printed).
sec "I. Home guide (KE_HOME_GUIDE)"
GS=usr/local/share/ke-net-screen
GUIDE_FILES=(usr/local/bin/ke-menu "$GS/ke-menu-groups.map" "$GS/ke-net-screen-home-README.txt" "$GS/image-info" etc/update-motd.d/95-ke-net-screen)
NPRES=0; for g in "${GUIDE_FILES[@]}"; do [[ -e "$ROOT/$g" ]] && NPRES=$((NPRES+1)); done
HGWANT=""
[[ -r "$REPO/.env.production" ]] && HGWANT=$(grep -m1 -E '^KE_HOME_GUIDE=' "$REPO/.env.production" | sed -E "s/^KE_HOME_GUIDE=//; s/^['\"]//; s/['\"]$//")
if (( NPRES == 0 )); then
    HLINK=$(find "$ROOT/home" -maxdepth 2 -name ke-net-screen-home-README.txt 2>/dev/null | head -1)
    [[ -z "$HLINK" ]] && pass "home guide not installed (KE_HOME_GUIDE=n): no file of it in the image" || fail "home guide off but ${HLINK#$ROOT} exists"
    [[ -r "$REPO/.env.production" && "${HGWANT:-y}" == y ]] && fail ".env.production wants the home guide (KE_HOME_GUIDE=${HGWANT:-y, the default}) but the image has none"
elif (( NPRES < ${#GUIDE_FILES[@]} )); then
    fail "home guide incomplete: $NPRES of ${#GUIDE_FILES[@]} files present"
else
    [[ -r "$REPO/.env.production" && "${HGWANT:-y}" == n ]] && fail ".env.production sets KE_HOME_GUIDE=n but the image has the home guide"
    [[ "$(stat -c '%a %U' "$ROOT/usr/local/bin/ke-menu")" == "755 root" ]] && pass "ke-menu installed 0755 root" || fail "ke-menu mode/owner is $(stat -c '%a %U' "$ROOT/usr/local/bin/ke-menu")"
    ok "ke-menu parses (bash -n)" bash -n "$ROOT/usr/local/bin/ke-menu"
    KMC=$(inroot /usr/local/bin/ke-menu --check --allow-missing pihole 2>&1); KMRC=$?
    if (( KMRC == 0 )); then pass "ke-menu --check: map matches /usr/local/bin ($(tail -n1 <<<"$KMC"))"
    else fail "ke-menu --check failed"; sed 's/^/      /' <<<"$KMC"; fi
    KMS=$(inroot env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /usr/local/bin/ke-menu --status 2>&1); KMSRC=$?
    (( KMSRC == 0 )) && grep -q 'OK means working' <<<"$KMS" && pass "ke-menu --status runs in the image" || fail "ke-menu --status failed in the image (rc $KMSRC)"
    RD="$ROOT/$GS/ke-net-screen-home-README.txt"
    [[ "$(stat -c '%a %U' "$RD")" == "644 root" ]] && pass "home README installed 0644 root" || fail "home README mode/owner is $(stat -c '%a %U' "$RD")"
    if grep -q '@@' "$RD"; then fail "home README has unrendered placeholders: $(grep -o '@@[A-Za-z0-9_]*@@' "$RD" | sort -u | tr '\n' ' ')"; else pass "home README fully rendered (no @@ placeholders)"; fi
    awk 'length > 74 { bad = 1 } END { exit !bad }' "$RD" && fail "home README has lines over 74 characters (the whiptail viewer width)" || pass "home README lines fit 74 columns"
    IC=$(sed -n 's/^IMAGE_COMMIT=//p' "$ROOT/$GS/image-info"); BD=$(sed -n 's/^BUILD_DATE=//p' "$ROOT/$GS/image-info")
    [[ -n "$IC" && "$IC" != unknown && -n "$BD" ]] && grep -qF "$IC" "$RD" && pass "image-info and README name the build: $IC, $BD" || fail "image-info lacks IMAGE_COMMIT/BUILD_DATE or the README does not name the commit"
    # The hooks run while /etc/hostname still holds the build host's name; the guide must
    # name the image's own (IGconf_device_hostname).
    IHN=$(cat "$ROOT/etc/hostname" 2>/dev/null)
    [[ -n "$IHN" ]] && grep -qE "^  Name, address +$IHN," "$RD" && pass "home README names the image's hostname ($IHN)" || fail "home README does not name the image's hostname ($IHN)"
    [[ "$(hostname)" != "$IHN" ]] && grep -qwiF -- "$(hostname)" "$RD" && fail "home README names the build host" || pass "home README does not name the build host"
    NIP=$(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$RD" | sort -u | wc -l)
    (( NIP <= 1 )) && pass "home README names at most one IPv4 address (the box's own)" || fail "home README names $NIP different IPv4 addresses"
    grep -qiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' "$RD" && fail "home README contains a MAC address" || pass "home README contains no MAC address"
    if [[ -f "$REPO/private/pihole.toml" ]]; then
        NHIT=0
        while IFS= read -r n; do
            (( ${#n} >= 3 )) && grep -qwiF -- "$n" "$RD" && NHIT=$((NHIT+1))
        done < <(grep -oE '^\s*"[0-9A-Fa-f:]{17},[^,]*,[^,"]+' "$REPO/private/pihole.toml" | sed -E 's/.*,//')
        (( NHIT == 0 )) && pass "home README names no DHCP reservation from the private toml" || fail "home README contains $NHIT DHCP reservation name(s) (not printed)"
    fi
    HLINK=$(find "$ROOT/home" -maxdepth 2 -name ke-net-screen-home-README.txt 2>/dev/null | head -1)
    [[ -n "$HLINK" && "$(readlink "$HLINK")" == "/$GS/ke-net-screen-home-README.txt" ]] && pass "home link ${HLINK#$ROOT} points to the rendered README" || fail "no ~/ke-net-screen-home-README.txt link to /$GS"
    [[ "$(stat -c '%a' "$ROOT/etc/update-motd.d/95-ke-net-screen")" == 755 ]] && [[ "$(inroot /bin/sh /etc/update-motd.d/95-ke-net-screen | wc -l)" == 1 ]] \
        && pass "login hint prints exactly one line (update-motd.d/95-ke-net-screen)" || fail "login hint missing, not executable, or not one line"
fi

printf '\n===== rootfs hardening check: %d pass / %d warn / %d fail =====\n' "$P" "$W" "$F"
(( F == 0 ))
}

if [[ "${KE_VALIDATE_ROOTFS_WORKER:-}" == 1 ]]; then
  rootfs_checks "$ROOTFS" "$BUILD_LOG"
  exit $?
fi

# ---------------------------------------------------------------- phase 1: deploy artifacts
if (( DO_ARTIFACTS )); then
  DEPLOY_DIR="$(resolve_deploy_dir "$ROOT_DIR" "$DEPLOY_ARG")"

  if [[ -z "${DEPLOY_DIR:-}" || ! -d "$DEPLOY_DIR" ]]; then
    echo "[fail] no deploy directory found"
    echo "       expected pattern: $DEPLOY_DIR_GLOB"
    exit 1
  fi

  echo "[check] deploy directory: $DEPLOY_DIR"

  # The build's own record (ke-net-screen.sh, since 2026-12-09) says whether it made an image;
  # a mismatch with the mode asked for here is a wrong switch, not a broken build.
  BIMG=$(sed -n 's/^KE_BUILD_IMAGE=//p' "$(dirname "$DEPLOY_DIR")/ke-build.env" 2>/dev/null | head -1 || true)
  if [[ "$BIMG" == n ]] && (( ! NO_IMAGE )); then
    echo "[fail] this build made no image (ke-net-screen.sh --no-image): check it with --no-image"; exit 1
  fi
  if [[ "$BIMG" == y ]] && (( NO_IMAGE )); then
    echo "[fail] this build made an image: check it without --no-image (--image-only for KE_DEPLOY_IMAGE_ONLY=y)"; exit 1
  fi

  # Validate presence of core metadata emitted by the build pipeline.
  # rpi-image-gen >= v2.8.0-54 ("deploy: one basename per build") no longer places
  # image.json or the per-partition sparse images at the top level: they are the
  # payload of the IDP bundle (<image name>.idp.tar.zst), checked further down.
  # An image-only build (KE_DEPLOY_IMAGE_ONLY=y: IGconf_deploy_compression=none, SBOM and
  # IDP off) deploys the same metadata uncompressed and a plain image.
  if (( IMAGE_ONLY || NO_IMAGE )); then
    required_files=(deployed.json config.yaml manifest)
    if ls "$DEPLOY_DIR"/*.img.zst >/dev/null 2>&1; then
      if (( NO_IMAGE )); then
        echo "[fail] --no-image, but this is a compressed (full) deploy set (*.img.zst):"
        echo "       the build ran without --no-image; see the build log's [image] and [deploy] lines."
      else
        echo "[fail] --image-only, but this is a compressed (full) deploy set (*.img.zst):"
        echo "       KE_DEPLOY_IMAGE_ONLY=y did not take effect; see the build log's [deploy] line."
      fi
      exit 1
    fi
  else
    required_files=(deployed.json config.yaml.zst manifest.zst)
    if ! ls "$DEPLOY_DIR"/*.img.zst >/dev/null 2>&1 && ls "$DEPLOY_DIR"/*.img >/dev/null 2>&1; then
      echo "[fail] no compressed image artifact (*.img.zst) found, but a plain *.img is there:"
      echo "       an image-only build (KE_DEPLOY_IMAGE_ONLY=y)? Check it with --image-only."
      exit 1
    fi
  fi

  for f in "${required_files[@]}"; do
    if [[ ! -f "$DEPLOY_DIR/$f" ]]; then
      echo "[fail] missing required file: $DEPLOY_DIR/$f"
      exit 1
    fi
  done
fi

# Then one of two sets. Image-only (--image-only): the plain image and nothing the toggle
# should have skipped; anything extra means an override did not take effect (and the CI
# build is not as short as intended). Otherwise the full set: .img.zst, SBOM, IDP bundle.
if (( DO_ARTIFACTS && NO_IMAGE )); then
  shopt -s nullglob
  extras=("$DEPLOY_DIR"/*.img "$DEPLOY_DIR"/*.img.* "$DEPLOY_DIR"/*.sbom* "$DEPLOY_DIR"/*.idp.* "$DEPLOY_DIR"/*.zst)
  shopt -u nullglob
  if (( ${#extras[@]} )); then
    echo "[fail] the no-image deploy set holds more than the build metadata: ${extras[*]##*/}"
    echo "       --no-image did not take full effect; see the build log's [image] and [deploy] lines."
    exit 1
  fi
  echo "[ok] no-image deploy set: the build metadata only; no image, SBOM, IDP bundle or compressed file"
  ls -lh "$DEPLOY_DIR"
elif (( DO_ARTIFACTS && IMAGE_ONLY )); then
  shopt -s nullglob
  images=("$DEPLOY_DIR"/*.img)
  extras=("$DEPLOY_DIR"/*.sbom* "$DEPLOY_DIR"/*.idp.* "$DEPLOY_DIR"/*.zst)
  shopt -u nullglob
  if (( ${#images[@]} == 0 )) || [[ ! -s "${images[0]}" ]]; then
    echo "[fail] no image artifact (*.img) found"
    exit 1
  fi
  if (( ${#extras[@]} )); then
    echo "[fail] the image-only deploy set holds more than the image: ${extras[*]##*/}"
    echo "       KE_DEPLOY_IMAGE_ONLY=y did not take full effect; see the build log's [deploy] line."
    exit 1
  fi
  echo "[ok] image-only deploy set: ${images[0]##*/} and the build metadata; no SBOM, IDP bundle or compressed file"
  ls -lh "$DEPLOY_DIR"
elif (( DO_ARTIFACTS )); then
  if ! ls "$DEPLOY_DIR"/*.img.zst >/dev/null 2>&1; then
    echo "[fail] no compressed image artifact (*.img.zst) found"
    exit 1
  fi

  if ! ls "$DEPLOY_DIR"/*.sbom.zst >/dev/null 2>&1; then
    echo "[fail] no compressed SBOM artifact (*.sbom.zst) found"
    exit 1
  fi

  # IDP bundle: must exist and carry image.json plus the partition payloads.
  idp_bundles=("$DEPLOY_DIR"/*.idp.tar.zst)
  if [[ ! -f "${idp_bundles[0]}" ]]; then
    echo "[fail] no IDP bundle (*.idp.tar.zst) found"
    exit 1
  fi
  if ! command -v zstd >/dev/null 2>&1; then
    echo "[warn] zstd not installed; skipping IDP bundle content check"
  else
    idp_listing="$(zstd -dc "${idp_bundles[0]}" | tar -t 2>/dev/null || true)"
    for member in image.json boot.vfat.sparse root.ext4.sparse; do
      if ! grep -qx "$member" <<< "$idp_listing"; then
        echo "[fail] IDP bundle ${idp_bundles[0]##*/} lacks $member"
        exit 1
      fi
    done
  fi

  echo "[ok] required deploy artifacts are present"
  ls -lh "$DEPLOY_DIR"
fi

# ---------------------------------------------------------------- phase 2: rootfs contents
if (( DO_ROOTFS )); then
  [[ -n "$ROOTFS" ]] || ROOTFS="$(ls -1dt "$ROOT_DIR"/ke-net-screen-build/chroot-*/filesystem 2>/dev/null | head -1 || true)"
  if [[ -z "$ROOTFS" || ! -d "$ROOTFS/etc" ]]; then
    if (( DO_ARTIFACTS )); then echo "[warn] no build rootfs on disk — rootfs content checks skipped"; exit 0; fi
    echo "[fail] no build rootfs found (pass --rootfs DIR)"; exit 1
  fi
  # A rootless build's ownership is only visible inside its user namespace (podman unshare).
  # Already root, as in the CI build container whose rootfs is built in root mode, the
  # ownership on disk is the real one and the checks run directly.
  if (( EUID == 0 )); then
    RUN_AS=(env)
  elif command -v podman >/dev/null 2>&1; then
    RUN_AS=(podman unshare env)
  else
    if (( DO_ARTIFACTS )); then echo "[warn] podman not installed — rootfs content checks need the rootless build namespace; skipped"; exit 0; fi
    echo "[fail] podman not installed — rootfs content checks need the rootless build namespace"; exit 1
  fi
  if [[ -n "$BUILD_LOG" && ! -r "$BUILD_LOG" ]]; then
    echo "[fail] build log not readable: $BUILD_LOG"; exit 1
  fi
  echo ""
  echo "[check] rootfs contents: $ROOTFS${BUILD_LOG:+ (build log: $BUILD_LOG)}$( (( EUID == 0 )) && echo ' (as root: no podman unshare)')"
  set +e
  "${RUN_AS[@]}" KE_VALIDATE_ROOTFS_WORKER=1 bash "$SCRIPT_DIR/validate-deploy-artifacts.sh" \
      --rootfs "$ROOTFS" ${BUILD_LOG:+--build-log "$BUILD_LOG"}
  rc=$?
  set -e
  if (( rc == 0 )); then
    echo "[ok] rootfs content checks passed (warnings above are advisory)"
  else
    echo "[fail] rootfs content checks failed (exit $rc; see the FAIL lines above)"
    exit 1
  fi
fi
