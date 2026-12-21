#!/bin/bash

# ke-net-screen
# Raspberry Pi 5 image builder for a home DNS stack based on Pi-hole,
# Unbound, Avahi, and rpi-image-gen.
#
# Script role:
#   Entry point for preflight validation, image assembly, optional source-built
#   Unbound staging, and SD-card flashing workflows.
#
# Versioning:
#   Release and artifact versions are repository/tag driven. This script uses the
#   current project state and the underlying rpi-image-gen versioning flow rather
#   than a hardcoded script version.
#
# Documentation:
#   README.md    Build, deployment, and source-Unbound workflow guidance.
#   RELEASE.md   Release preparation, validation, and publication checklist.
#
# Usage:
#   ./ke-net-screen.sh [--preflight] [--build-only [--no-image]] [--source-unbound] [--apt-cache]

set -e  # Exit immediately if a command exits with a non-zero status.
set -u  # Treat unset variables as an error when substituting.
set -o pipefail  # Prevent errors in a pipeline from being masked.
# set -x  # Print each command before executing it.

IFS=$'\n\t' # Set the Internal Field Separator to newline and tab.

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR" && pwd)"
LAYER="$SCRIPT_DIR/layer/ke-00-layer.yaml"
LAYER_CONFIG="ke-net-screen.yaml"
DEFAULT_SD_DEVICE="/dev/mmcblk0"
ENV_FILE="$PROJECT_ROOT/.env"
BUILD_ONLY=0
NO_IMAGE=0
PREFLIGHT_ONLY=0
UNBOUND_SOURCE=0
APT_CACHE=0
APT_CACHE_DIR="$SCRIPT_DIR/apt-cache"
MIN_FREE_MB=12288

resolve_build_user_pubkey() {
  if [[ -n "${SSH_PUBKEY_USER1:-}" ]]; then
    return 0
  fi

  local build_user="${SUDO_USER:-${USER:-}}"
  local build_home=""
  local key_path=""

  if [[ -n "$build_user" ]]; then
    build_home=$(getent passwd "$build_user" | cut -d: -f6)
  fi

  if [[ -z "$build_home" ]]; then
    build_home="${HOME:-}"
  fi

  key_path="$build_home/.ssh/id_ed25519.pub"

  if [[ -z "$build_home" || ! -f "$key_path" ]]; then
    echo "Error: SSH public key for build user is missing: $key_path"
    echo "Create one with:"
    echo "  ssh-keygen -t ed25519 -a 100 -f \"$build_home/.ssh/id_ed25519\" -C \"${build_user:-localadmin}@$(hostname -s)\""
    echo "Then re-run this script."
    return 1
  fi

  SSH_PUBKEY_USER1="$(< "$key_path")"
  export SSH_PUBKEY_USER1

  return 0
}

usage() {
  cat <<'EOF'
Usage: ./ke-net-screen.sh [option]

Options:
  --preflight       Run prerequisite checks only and exit.  Checks the
                    SD-card tools too, unless --build-only is also given.
  --build-only      Build image artifacts without writing to an SD card.
                    Needs none of the SD-card tools (sudo, fdisk, parted,
                    mkfs, dd, lsblk, rpi-imager).
  --no-image        With --build-only: build and check the root filesystem
                    but make no .img (rpi-image-gen build -f).  The IDP
                    bundle and the SBOM go with the image, so deploy-*/
                    holds the build metadata only.  For CI and quick checks.
  --source-unbound  Build Unbound from source (vendors/unbound) before
                    assembling the image.  Requires the vendors/unbound
                    submodule and libssl-dev + libexpat1-dev.
  --apt-cache       Enable a host-side APT package cache in the project
                    directory (apt-cache/) to speed up repeat builds.
                    Passes IGconf_sys_apt_cachedir to rpi-image-gen.
  --help            Show this help text.
EOF
}

force_rm() {
  # Remove a path that may contain files owned by build subuids (created by the
  # rootless mmdebstrap build).  Try a plain removal, then a user-namespace
  # removal, and finally sudo when the host has it (a build-only host may not).
  local target="$1"
  rm -rf "$target" 2>/dev/null && return 0
  if command -v podman >/dev/null 2>&1 && podman unshare rm -rf "$target" 2>/dev/null; then
    return 0
  fi
  if ! command -v sudo >/dev/null 2>&1; then
    echo "Error: cannot remove $target (plain and podman unshare removal failed; sudo is not installed)." >&2
    return 1
  fi
  sudo rm -rf "$target"
}

# When the APT cache is enabled and already present, give an interactive user the
# chance to refresh or delete it before the build starts.  Non-interactive runs
# (CI, background builds) silently reuse the existing cache.
manage_existing_apt_cache() {
  if [[ $APT_CACHE -ne 1 || ! -d "$APT_CACHE_DIR" ]]; then
    return 0
  fi

  # Tolerate du failing (e.g. cache subdirs owned by build subuids are
  # unreadable); never let the size probe abort the script under set -e/pipefail.
  local size=""
  size=$(du -sh "$APT_CACHE_DIR" 2>/dev/null | cut -f1) || true

  if [[ ! -t 0 ]]; then
    echo "[apt-cache] Existing cache detected at $APT_CACHE_DIR (${size:-unknown}); reusing (non-interactive)."
    return 0
  fi

  echo "[apt-cache] Existing APT package cache detected at $APT_CACHE_DIR (${size:-unknown})."
  echo "  [K] Keep and reuse it          (default)"
  echo "  [R] Refresh - empty it, then repopulate during this build"
  echo "  [D] Delete it and build without a cache this run"
  local choice=""
  read -r -p "Choose [K/r/d]: " choice || choice=""
  case "${choice,,}" in
    r|refresh)
      echo "[apt-cache] Refreshing cache (clearing contents)..."
      force_rm "$APT_CACHE_DIR"
      mkdir -p "$APT_CACHE_DIR"
      ;;
    d|delete)
      echo "[apt-cache] Deleting cache; this run will build without a cache."
      force_rm "$APT_CACHE_DIR"
      APT_CACHE=0
      ;;
    *)
      echo "[apt-cache] Keeping existing cache."
      ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --preflight)
      PREFLIGHT_ONLY=1
      shift
      ;;
    --build-only)
      BUILD_ONLY=1
      shift
      ;;
    --no-image)
      NO_IMAGE=1
      shift
      ;;
    --source-unbound)
      UNBOUND_SOURCE=1
      shift
      ;;
    --apt-cache)
      APT_CACHE=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option $1"
      usage
      exit 1
      ;;
  esac
done

# Writing an SD card needs the .img, so --no-image only makes sense with --build-only.
if [[ $NO_IMAGE -eq 1 && $BUILD_ONLY -eq 0 ]]; then
  echo "Error: --no-image needs --build-only (writing an SD card needs the .img)." >&2
  exit 1
fi

if [[ -f "$ENV_FILE" ]]; then
  echo "Loading environment from $ENV_FILE"
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  # Optional keys: an unset placeholder must still expand (to empty) in the config.
  export PIHOLE_REGEX_DENY="${PIHOLE_REGEX_DENY:-}"
  export PIHOLE_EXACT_ALLOW="${PIHOLE_EXACT_ALLOW:-}"
  # IPv6 local addresses: a unique local /64 the appliance announces to the LAN (router
  # lifetime 0, no DNS servers); empty (the default) keeps IPv6 off on the link.
  export NETWORK_IPV6_LOCAL_PREFIX="${NETWORK_IPV6_LOCAL_PREFIX:-}"
  # Unbound extra toolchain hardening (fortify 3 + stack-clash): y/n toggle from
  # .env; default off so builds stay portable to toolchains without support.
  export UNBOUND_EXTRA_HARDENING="${UNBOUND_EXTRA_HARDENING:-n}"
  # DNS-over-TLS terminator on 853 (stunnel in front of FTL, FTL's own cert):
  # y/n toggle from .env; default off = nothing installed, behavior unchanged.
  export DOT_TERMINATOR="${DOT_TERMINATOR:-n}"
  # Hardened DoT TLS (ML-KEM first, AEAD-only TLS 1.2): y/n toggle from .env;
  # default off = stunnel's defaults, dot.conf unchanged.
  export DOT_TLS_HARDENING="${DOT_TLS_HARDENING:-n}"
  # Unbound incoming-num-tcp and outgoing-range share one 1,024-descriptor budget
  # (incoming + outgoing + 24 <= 1,024). Defaults 10 and 960 (Unbound's own) write
  # nothing. The ke-unbcfg hook validates the budget too.
  export UNBOUND_INCOMING_NUM_TCP="${UNBOUND_INCOMING_NUM_TCP:-10}"
  export UNBOUND_OUTGOING_RANGE="${UNBOUND_OUTGOING_RANGE:-960}"
  # DoT session idle timeout in seconds (stunnel TIMEOUTidle, plus TIMEOUTclose = 2);
  # only with DOT_TERMINATOR=y. 0 (the default) writes nothing: stunnel's defaults.
  export DOT_IDLE_TIMEOUT="${DOT_IDLE_TIMEOUT:-0}"
  # Pi-hole FTL TCP workers (dnsmasq max-tcp-connections): 60 (FTL's own) writes
  # nothing; another value must be at most half of UNBOUND_INCOMING_NUM_TCP.
  export FTL_MAX_TCP_CONNECTIONS="${FTL_MAX_TCP_CONNECTIONS:-60}"
  # Optional sysctl hardening files (60-net-observe, 61-kernel-harden): y/n toggle
  # from .env; default off = neither installed, behavior unchanged.
  export SYSCTL_HARDENING="${SYSCTL_HARDENING:-n}"
  # One sysctl file each (62/63/64-ke-no-*.conf): y/n toggles from .env; default off =
  # not installed, kernel default applies.
  export SYSCTL_NO_TIOCSTI="${SYSCTL_NO_TIOCSTI:-n}"
  export SYSCTL_NO_LDISC_AUTOLOAD="${SYSCTL_NO_LDISC_AUTOLOAD:-n}"
  export SYSCTL_NO_IO_URING="${SYSCTL_NO_IO_URING:-n}"
  # Home guide (rendered README, ke-menu, one login line): y/n toggle from .env.
  # Default y by the owner's decision (2026-12-06): the guide ships unless turned off.
  export KE_HOME_GUIDE="${KE_HOME_GUIDE:-y}"
  # RA watch in the hourly net-snapshot (which devices announce themselves as IPv6
  # routers): y/n toggle from .env; default off = nothing sent, record unchanged.
  export NET_RA_WATCH="${NET_RA_WATCH:-n}"
  set +a
fi

# Fail fast on an unusable Unbound descriptor budget: the ke-unbcfg hook refuses it too,
# but only minutes into the build. This Unbound uses its built-in select() loop, so one
# thread on one interface needs incoming-num-tcp + outgoing-range + 24 <= 1,024
# (daemon/unbound.c checkrlimits). outgoing-range stays at 600 or more, above the 512
# queries per thread, so Unbound's request list (its visible overload counters) fills
# before the outbound sockets do; a query that finds no free socket only waits.
for v in UNBOUND_INCOMING_NUM_TCP UNBOUND_OUTGOING_RANGE; do
  case "${!v:-0}" in   # unset or empty = the default, applied below
    *[!0-9]*) echo "$v must be an integer (got '${!v:-}')" >&2; exit 1 ;;
  esac
done
UNB_IN=$(( 10#${UNBOUND_INCOMING_NUM_TCP:-10} )); UNB_OUT=$(( 10#${UNBOUND_OUTGOING_RANGE:-960} ))
if (( UNB_IN < 1 || UNB_OUT < 600 || UNB_IN + UNB_OUT + 24 > 1024 )); then
  echo "UNBOUND_INCOMING_NUM_TCP=$UNB_IN / UNBOUND_OUTGOING_RANGE=$UNB_OUT: need incoming >= 1, outgoing >= 600 and incoming + outgoing + 24 <= 1,024 (Unbound descriptor budget)" >&2; exit 1
fi

# Fail fast on an unusable DOT_IDLE_TIMEOUT: 0 (stunnel's defaults) or 5-3600 seconds.
case "${DOT_IDLE_TIMEOUT:-0}" in
  ''|*[!0-9]*) echo "DOT_IDLE_TIMEOUT must be 0 or 5-3600 seconds (got '${DOT_IDLE_TIMEOUT}')" >&2; exit 1 ;;
esac
if (( 10#${DOT_IDLE_TIMEOUT:-0} != 0 && ( 10#${DOT_IDLE_TIMEOUT:-0} < 5 || 10#${DOT_IDLE_TIMEOUT:-0} > 3600 ) )); then
  echo "DOT_IDLE_TIMEOUT=${DOT_IDLE_TIMEOUT} must be 0 or 5-3600 seconds" >&2; exit 1
fi

# Fail fast on an unusable FTL_MAX_TCP_CONNECTIONS (the ke-piholecfg hook refuses it too).
# Unbound gives every TCP connection it accepts past half its buffers a much shorter
# timeout, which also runs while the query is being resolved, so a slow cache miss is
# dropped and FTL answers REFUSED (EDE 23). Capping FTL at half keeps Unbound below that
# point; extra clients then wait at FTL's front door instead.
case "${FTL_MAX_TCP_CONNECTIONS:-60}" in
  ''|*[!0-9]*) echo "FTL_MAX_TCP_CONNECTIONS must be an integer (got '${FTL_MAX_TCP_CONNECTIONS}')" >&2; exit 1 ;;
esac
FTL_TCP_RUNG=$(( 10#${UNBOUND_INCOMING_NUM_TCP:-10} / 2 ))
if (( 10#${FTL_MAX_TCP_CONNECTIONS:-60} != 60 )) && (( 10#${FTL_MAX_TCP_CONNECTIONS:-60} < 1 || 10#${FTL_MAX_TCP_CONNECTIONS:-60} > FTL_TCP_RUNG )); then
  echo "FTL_MAX_TCP_CONNECTIONS=${FTL_MAX_TCP_CONNECTIONS} must be 1-${FTL_TCP_RUNG} (at most half of UNBOUND_INCOMING_NUM_TCP=${UNBOUND_INCOMING_NUM_TCP:-10}), or 60 for FTL's default" >&2; exit 1
fi

# Fail fast on an unusable NETWORK_IPV6_LOCAL_PREFIX (the ke-netcfg hook refuses it too):
# empty, or a unique local /64 (fd + 40-bit global ID + subnet ID), e.g. fd12:3456:789a:1::/64.
if [[ -n "${NETWORK_IPV6_LOCAL_PREFIX:-}" ]] && ! grep -qiE '^fd[0-9a-f]{2}(:[0-9a-f]{1,4}){2,3}::/64$' <<<"${NETWORK_IPV6_LOCAL_PREFIX}"; then
  echo "NETWORK_IPV6_LOCAL_PREFIX=${NETWORK_IPV6_LOCAL_PREFIX} must be empty or a unique local /64 such as fd12:3456:789a:1::/64" >&2; exit 1
fi

# KE_DEPLOY_IMAGE_ONLY (y/n, default n) shapes the deploy set; it is read where the
# rpi-image-gen overrides are put together, below. Refuse a typo before the build starts.
case "${KE_DEPLOY_IMAGE_ONLY:-n}" in
  y|n) ;;
  *) echo "KE_DEPLOY_IMAGE_ONLY must be y or n (got '${KE_DEPLOY_IMAGE_ONLY}')" >&2; exit 1 ;;
esac

# What every run needs, a build-only run included. rpi-image-gen checks its own
# packages (rpi-image-gen/depends) when it starts.
require_build_commands() {
  local cmd commands=(git)
  for cmd in "${commands[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "Error: $cmd is not installed. Please install it and try again."
      return 1
    fi
  done

  return 0
}

# What writing the SD card needs. Checked only when a card will be written (no
# --build-only), so a build host or CI job without these tools can still build.
require_card_write_commands() {
  local cmd commands=(sudo fdisk parted mkfs dd lsblk rpi-imager)
  for cmd in "${commands[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "Error: $cmd is not installed. Please install it and try again."
      echo "It is needed to write the SD card; --build-only builds without it."
      return 1
    fi
  done

  return 0
}

check_prereqs() {
  resolve_build_user_pubkey || return 1

  require_build_commands || return 1
  if [[ $BUILD_ONLY -eq 0 ]]; then
    require_card_write_commands || return 1
  fi

  if [[ ! -x "$PROJECT_ROOT/rpi-image-gen/rpi-image-gen" ]]; then
    echo "Error: rpi-image-gen tool is missing at $PROJECT_ROOT/rpi-image-gen/rpi-image-gen"
    echo "Run: git submodule init && git submodule update"
    return 1
  fi

  if [[ ! -f "$PROJECT_ROOT/config/$LAYER_CONFIG" ]]; then
    echo "Error: missing config file $PROJECT_ROOT/config/$LAYER_CONFIG"
    return 1
  fi

  if [[ -z "${PIHOLE_PASSWORD:-}" ]]; then
    echo "Error: PIHOLE_PASSWORD is not set."
    echo "Set it in your shell or create $ENV_FILE from .env.example."
    return 1
  fi

  local free_mb
  free_mb=$(df -Pm "$PROJECT_ROOT" | awk 'NR==2 {print $4}')
  if [[ -z "$free_mb" || "$free_mb" -lt "$MIN_FREE_MB" ]]; then
    echo "Error: at least ${MIN_FREE_MB}MB free disk space is required in $PROJECT_ROOT."
    echo "Available: ${free_mb:-unknown}MB"
    return 1
  fi

  if ! getent hosts deb.debian.org >/dev/null 2>&1; then
    echo "Warning: deb.debian.org could not be resolved. Build may fail without internet access."
  fi

  return 0
}

if ! check_prereqs; then
  exit 1
fi

if [[ $PREFLIGHT_ONLY -eq 1 ]]; then
  echo "Preflight checks passed."
  exit 0
fi

# Detect a pre-existing APT cache and, when interactive, let the user refresh or
# delete it before the run commences.
manage_existing_apt_cache

# Tell user to insert the SD card and warn it will be erased
# read -p "Insert the SD card before continuing...it will be erased!"

if [[ $BUILD_ONLY -eq 0 ]]; then
  # Flashing needs sudo twice: dd before the build and rpi-imager after it.
  # Cache the credential once now and keep it fresh in the background so the
  # post-build flash never re-prompts - answer the prompts below, then the
  # rest of the run is unattended. Do NOT run this script itself with sudo:
  # a root-owned build tree breaks subsequent rootless builds.
  echo "Authorizing sudo for device operations (single password prompt)..."
  sudo -v
  ( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null || true; sleep 60; done ) &
  SUDO_KEEPALIVE_PID=$!
  trap 'kill "${SUDO_KEEPALIVE_PID:-0}" 2>/dev/null || true' EXIT

  # Show available devices only when flashing is requested.
  echo "-------------------------------------------------------------------------"
  echo "Available devices:"
  lsblk -d -o NAME,SIZE,MODEL,TYPE | grep disk
  echo "-------------------------------------------------------------------------"
  echo "WARNING: All data on the selected device will be erased!"
  echo "Please ensure you have selected the correct device."
  echo "If you are unsure, please check the output of 'lsblk' above."
  echo "You can also use 'lsblk -f' to see the filesystem type and mount points."
  echo "If you are sure, please proceed with the next steps."
  echo "If you are not sure, please abort the script and check the device path."
  echo "-------------------------------------------------------------------------"
  echo ""

  # Tell user to insert the SD card and warn it will be erased
  read -p "Insert the SD card before continuing...it will be erased!"

  # Prompt for device
  read -p "Enter the device path for the SD card (e.g., /dev/mmcblk0): " SD_DEVICE
  SD_DEVICE=${SD_DEVICE:-$DEFAULT_SD_DEVICE}
  if [[ ! -b "$SD_DEVICE" ]]; then
    echo "Warning: $SD_DEVICE is not a valid block device. Skipping SD card write."
    BUILD_ONLY=1
  else
    MOUNTED_PARTITIONS="$(lsblk -nr -o MOUNTPOINT "$SD_DEVICE" | sed '/^$/d' || true)"
    if [[ -n "$MOUNTED_PARTITIONS" ]]; then
      echo "Error: $SD_DEVICE has mounted partitions. Unmount before continuing:"
      echo "$MOUNTED_PARTITIONS"
      # exit 1
    fi

    echo "WARNING: About to erase and overwrite $SD_DEVICE"
    read -p "Type the exact device path to confirm: " CONFIRM_DEVICE
    if [[ "$CONFIRM_DEVICE" != "$SD_DEVICE" ]]; then
      echo "Aborted: confirmation did not match selected device."
      exit 1
    fi

    # Optional full-device discard (KE_FLASH_DISCARD=1): resets the card's FTL so
    # wear leveling restarts from a clean slate. NOT the default: on 2026-10-17 a
    # SanDisk SH32G stalled the kernel's mmc host for 4+ minutes after one whole-
    # device discard and the following rpi-imager write failed. If requested, issue
    # it in bounded 1 GiB steps so no single ioctl can wedge the card, and treat
    # any failure as advisory.
    if [[ "${KE_FLASH_DISCARD:-0}" == 1 ]]; then
      echo "KE_FLASH_DISCARD=1: discarding $SD_DEVICE in 1 GiB steps (may take a while)"
      sudo blkdiscard -f -v --step 1G "$SD_DEVICE" \
        && echo "blkdiscard completed" \
        || echo "blkdiscard failed or unsupported; continuing with the dd wipe"
      sleep 3   # let the card settle and udev re-read before the next step
    fi

    echo "Deleting contents of SD with DD"
    # This writes the first 34 blocks (17KB) of zeros to the SD card to clear partition table
    if ! sudo dd if=/dev/zero of="$SD_DEVICE" bs=512 count=34 status=progress; then
      echo "dd failed!"
      exit 1
    fi

    echo "Target device is $SD_DEVICE"
  fi
fi

# echo "WARNING: All data on $SD_DEVICE will be erased!"
# read -p "Type 'YES' to continue: " CONFIRM
# if [[ "$CONFIRM" != "YES" ]]; then
#   echo "Aborted."
#   exit 1
# fi

# read -t 5 -p "I am going to wait for 5 seconds before deleting target device contents ..."

# echo "Creating partition table"
# sudo mkfs -t vfat "$SD_DEVICE"
# if [[ $? -ne 0 ]]; then
#   echo "mkfs failed!"
#   exit 1
# fi
# sudo parted "$SD_DEVICE" mklabel msdos
# if [[ $? -ne 0 ]]; then
#   echo "parted failed!"
#   exit 1
# fi
# sudo parted "$SD_DEVICE" mkpart primary fat32 0% 100%
# if [[ $? -ne 0 ]]; then
#   echo "parted failed!"
#   exit 1
# fi
# sudo parted "$SD_DEVICE" set 1 lba on
# if [[ $? -ne 0 ]]; then
#   echo "parted failed!"
#   exit 1
# fi
# sudo parted "$SD_DEVICE" set 1 msdos on
# if [[ $? -ne 0 ]]; then
#   echo "parted failed!"
#   exit 1
# fi

# Change to the submodule hosting the rpi-image-gen tool
cd "$PROJECT_ROOT/rpi-image-gen"

./rpi-image-gen metadata --lint "$LAYER"

# Remove the existing work directory inside rpi-image-gen
# This is the working directory for the default build process
# sudo rm -Rf work

# Define output directory for the built image
# Use current script name minus .sh with -build suffix for output
OUTDIR="$PROJECT_ROOT/$(basename "$0" .sh)-build"
# Clean up any existing output directory
echo "Cleaning up existing output directory at $OUTDIR"

# Clean up stale mount points from interrupted runs so rm does not fail.
if [[ -d "$OUTDIR" ]]; then
  while IFS= read -r mount_point; do
    umount -lf "$mount_point" >/dev/null 2>&1 || sudo umount -lf "$mount_point" >/dev/null 2>&1 || true
  done < <(mount | awk '{print $3}' | grep "^$OUTDIR" | sort -r || true)
fi

force_rm "$OUTDIR"
mkdir -p "$OUTDIR"

# What this build is asked to make, for scripts/validate-deploy-artifacts.sh: it picks the
# checks that apply (source-built or packaged Unbound) and the deploy set to expect. The
# ke-unbsrccfg hook falls back to the package when no source build is staged; recording the
# intent here lets the validator catch that fallback instead of accepting it.
{
  echo "# Written by ke-net-screen.sh: what this build was asked to make (read by the validator)."
  echo "KE_BUILD_UNBOUND=$([[ $UNBOUND_SOURCE -eq 1 ]] && echo source || echo package)"
  echo "KE_BUILD_IMAGE=$([[ $NO_IMAGE -eq 1 ]] && echo n || echo y)"
} > "$OUTDIR/ke-build.env"

if [[ $UNBOUND_SOURCE -eq 1 ]]; then
  echo "[unbound-source] Building Unbound from source before image assembly...--with-pihole-conf-check"
  bash "$SCRIPT_DIR/scripts/build-unbound.sh" "$OUTDIR" --with-pihole-conf-check
  echo "[unbound-source] Source build complete."
else
  echo "[unbound-source] Source mode disabled; image will use package-managed unbound (default)."
fi

# rpi-image-gen configuration overrides (IGconf_<key>=<value>), handed over after one `--`.
IG_OVERRIDES=()

# Optional host-side APT package cache. Lives in the project directory so it
# persists across builds (it is excluded from git, like the Unbound build dir)
# and is handed to rpi-image-gen via IGconf_sys_apt_cachedir.
if [[ $APT_CACHE -eq 1 ]]; then
  mkdir -p "$APT_CACHE_DIR"
  echo "[apt-cache] Using host-side APT package cache at $APT_CACHE_DIR"
  IG_OVERRIDES+=("IGconf_sys_apt_cachedir=$APT_CACHE_DIR")
else
  echo "[apt-cache] Cache disabled; packages will be downloaded fresh (pass --apt-cache to enable)."
fi

# No image (--no-image, CI's default): rpi-image-gen builds the root filesystem (every layer
# and hook up to its SBOM step) and skips image generation (genimage and the pre/postimage
# hooks). The IDP bundle is made from the image's partitions, so it cannot be built; the
# SBOM could still be scanned from the root filesystem, but it is the image's bill of
# materials, so it is left out with the image. Metadata is deployed uncompressed.
# Image-only deploy set (KE_DEPLOY_IMAGE_ONLY=y, meant for CI): skip the SBOM (syft) and
# the IDP provisioning bundle, and deploy plain files instead of zstd-compressed ones, so
# deploy-*/ holds the .img and the build metadata only. The image comes from the same
# layers either way. Default n: the full set a release build verifies.
IG_FLAGS=()
if [[ $NO_IMAGE -eq 1 ]]; then
  echo "[image] --no-image: rpi-image-gen builds the root filesystem only (build -f); no .img is made."
  echo "[deploy] --no-image: the IDP bundle requires the image (it packs the image's partitions), so it is off."
  echo "[deploy] --no-image: the SBOM is the image's bill of materials, so it is off with the image (syft could still scan the root filesystem)."
  echo "[deploy] --no-image: deploy-*/ holds the build metadata only, uncompressed; KE_DEPLOY_IMAGE_ONLY does not apply."
  IG_FLAGS=(-f)
  IG_OVERRIDES+=(IGconf_sbom_enable=n IGconf_image_idp_enable=n IGconf_deploy_compression=none)
elif [[ "${KE_DEPLOY_IMAGE_ONLY:-n}" == y ]]; then
  echo "[deploy] KE_DEPLOY_IMAGE_ONLY=y: image only (no SBOM, no IDP bundle, uncompressed .img)."
  IG_OVERRIDES+=(IGconf_sbom_enable=n IGconf_image_idp_enable=n IGconf_deploy_compression=none)
else
  echo "[deploy] Full deploy set: .img.zst, SBOM and IDP bundle (KE_DEPLOY_IMAGE_ONLY=n)."
fi

BUILD_ARGS=()
if (( ${#IG_OVERRIDES[@]} )); then
  BUILD_ARGS=(-- "${IG_OVERRIDES[@]}")
fi

# Execute with the options file
./rpi-image-gen build "${IG_FLAGS[@]}" -S "$SCRIPT_DIR" -c "$LAYER_CONFIG" -B "$OUTDIR" "${BUILD_ARGS[@]}"

sleep 2

cd "$PROJECT_ROOT"

# Validate source-built Unbound presence in the rootfs when source mode was used.
if [[ $UNBOUND_SOURCE -eq 1 ]]; then
  shopt -s nullglob
  unbound_candidates=("$OUTDIR"/chroot-*/filesystem/usr/sbin/unbound)
  shopt -u nullglob

  ROOTFS_UNBOUND="${unbound_candidates[0]:-}"
  if [[ -z "$ROOTFS_UNBOUND" ]]; then
    echo "ERROR: --source-unbound was set but unbound was not found in the image rootfs." >&2
    echo "       Check ke-08-unbsrccfg hook output in the build log." >&2
    exit 1
  fi
  echo "[unbound-source] Verified: source-built unbound present in rootfs at $ROOTFS_UNBOUND"

  # syft records unbound from the dpkg DB (distro package version), not the
  # source build that actually ships; rewrite the SBOM to match reality.
  bash "$SCRIPT_DIR/scripts/patch-sbom-source-unbound.sh" "$OUTDIR"
fi

# First boot cannot recover from a missing Pi-hole installer: verify it landed in the rootfs
# (the ke-piholecfg setup hook copies it from vendors/pi-hole). Caught on 2026-10-09 when a
# split hook lost REPO_ROOT and the image shipped without it.
shopt -s nullglob
installer_candidates=("$OUTDIR"/chroot-*/filesystem/usr/local/src/pihole-installer/basic-install.sh)
shopt -u nullglob
if [[ -z "${installer_candidates[0]:-}" ]]; then
  echo "ERROR: Pi-hole installer missing from the image rootfs (usr/local/src/pihole-installer/basic-install.sh)." >&2
  echo "       First boot would fail with exit 127. Check the ke-piholecfg setup hooks in the build log." >&2
  exit 1
fi
echo "[pihole] Verified: first-boot installer present in rootfs at ${installer_candidates[0]}"

if [[ $BUILD_ONLY -eq 0 ]]; then
  # rpi-image-gen >= v2.10.0 appends its version to the image directory
  # (image-deb13-arm64-splash-v2.10.0); older releases used the bare name. Take the newest.
  IMAGE_FILE=$(ls -1t "$OUTDIR"/image-deb13-arm64-splash*/deb13-arm64-splash.img 2>/dev/null | head -n1 || true)
  if [[ -z "$IMAGE_FILE" ]]; then
    echo "ERROR: no deb13-arm64-splash.img under $OUTDIR/image-deb13-arm64-splash*/; nothing to flash." >&2
    exit 1
  fi
  echo "Flashing $IMAGE_FILE to $SD_DEVICE"
  sudo rpi-imager --cli --disable-verify "$IMAGE_FILE" "$SD_DEVICE"
  echo "SD card setup complete."
else
  if [[ $NO_IMAGE -eq 1 ]]; then
    echo "Build-only mode complete (--no-image): no .img; the root filesystem is in $OUTDIR/chroot-*/filesystem and the build metadata in $OUTDIR/deploy-*/"
  else
    echo "Build-only mode complete. Image artifacts are in $OUTDIR"
  fi
fi