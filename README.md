# ke-net-screen

Raspberry Pi 5 Image Builder for Home DNS

**Status: v1.0.0, in maintenance.** The feature set is complete. Releases from here are
v1.0.x: each brings upstream updates (Debian, Pi-hole, Unbound, rpi-image-gen) or a bug fix,
with the same build, validation and card trial as every release before it. The latest tag is
the supported one; see [Releases](#releases) and [SECURITY.md](SECURITY.md).

**NOTICE:** These instructions reconfigure your home network, and you are responsible for it. If it goes wrong you may need to reset or reboot your Internet Service Provider (ISP) modem — everything here is fixable, but plan for patience: this repository was made simple over the course of multiple weekends of network up-and-down exercises.

Expect browsing habits to change once filtering is live — some search results need a second look to reach the direct link instead of one parlayed through an advertiser. Prove success through the validation and testing sections rather than assuming it.

If this project saves you time or helps your network setup, you can support ongoing maintenance through the GitHub Sponsors button for this repository.

You must review assigned values in defaults before building or deploying the resulting image. While efforts have been made to provide generic and friendly defaults, these defaults may not work in your network environment.

## Description

AdBlock and Privacy Stripped Recursive DNS Resolver image builder using rpi-image-gen, pi-hole, unbound. Additional configuration of Avahi-daemon for local services discovery such as screen cast, printers, other '.local' services.

**Repository:** kranson-enterprises/ke-net-screen
**Purpose:** Custom Raspberry Pi image builder combining rpi-image-gen with Pi-hole, Unbound, and Avahi-daemon for a dedicated local DNS appliance.

The MIT license in this repository applies to the original ke-net-screen code and documentation; bundled submodules and other third-party components remain under their own licenses.

### Third-Party Components

- `rpi-image-gen`: Included as a git submodule and licensed separately by Raspberry Pi. See `rpi-image-gen/LICENSE`.
- `pi-hole`: Included as a git submodule under `vendors/pi-hole` and licensed separately by Pi-hole, LLC. See `vendors/pi-hole/LICENSE`.
- `unbound`: Referenced as a git submodule in `.gitmodules` and licensed separately by NLnet Labs. See the upstream `NLnetLabs/unbound` repository license when that submodule is initialized locally.

## Table of Contents

- [Description](#description)
- [Documentation](#documentation)
- [Overview](#overview)
  - [Project Goals](#project-goals)
  - [What the Image Ships](#what-the-image-ships)
  - [Architecture](#architecture)
  - [Network Configuration](#network-configuration)
  - [Access Points](#access-points)
- [Hardware Requirements](#hardware-requirements)
- [Quick Start](#quick-start)
  - [Preflight and Build-Only Modes](#preflight-and-build-only-modes)
- [Preparing the Build Host](#preparing-the-build-host)
- [Configure](#configure)
  - [Current Router Network Information](#current-router-network-information)
  - [Config Layer Update](#config-layer-update)
  - [Unbound Build Options](#unbound-build-options)
  - [Image Size](#image-size)
- [Build](#build)
  - [Image Tuning Highlights](#image-tuning-highlights)
  - [Build With Password](#build-with-password)
  - [Build Success](#build-success)
- [Source-Built Unbound Mode](#source-built-unbound-mode)
- [First Boot and Verification](#first-boot-and-verification)
  - [System Checks](#system-checks)
  - [Network Checks](#network-checks)
  - [Network Lookup Checks](#network-lookup-checks)
  - [Post-Boot Acceptance Checks](#post-boot-acceptance-checks)
- [Router Cutover Workflow](#router-cutover-workflow)
- [Operating the Appliance](#operating-the-appliance)
  - [Home Guide and ke-menu](#home-guide-and-ke-menu)
  - [Collecting Logs from a LAN Host](#collecting-logs-from-a-lan-host)
  - [Adlist Backups](#adlist-backups)
  - [Env Toggles and Regex Deny (WPAD)](#env-toggles-and-regex-deny-wpad)
  - [Certificate Verification](#certificate-verification)
  - [Monthly Maintenance and Scheduled Reboot](#monthly-maintenance-and-scheduled-reboot)
  - [Network Test Battery](#network-test-battery)
  - [Bootloader EEPROM](#bootloader-eeprom)
- [Security Posture](#security-posture)
- [Releases](#releases)
- [Development Notes](#development-notes)
  - [VSCode Remote SSH](#vscode-remote-ssh)
  - [Working with the Submodules](#working-with-the-submodules)
  - [V2 RPI-IMAGE-GEN CLI](#v2-rpi-image-gen-cli)

## Documentation

- **README** (this file) — build, deploy, cut over, operate.
- **[CONFIG-OVERVIEW.md](CONFIG-OVERVIEW.md)** — how the appliance works and why: configuration flow from `.env` to the layers, deliberate platform decisions, the scheduled-maintenance table, log locations.
- **[SCALING.md](SCALING.md)** — where the appliance's limits are, how much memory it needs (512 MB to 1 GB), what changes from 10 to 100,000 client devices, tuning tips, how routers, segments and timing shape DNS quality, and how a single-board computer maps onto purpose-built network devices.
- **[RELEASE.md](RELEASE.md)** — the release process; see [Releases](#releases).

## Overview

### Project Goals

- Create reproducible Raspberry Pi 5 images with Pi-hole and a source-built, DNSSEC-validating recursive Unbound
- Implement DNS hardening and privacy features, including an opportunistic encrypted-DNS (DNS-over-TLS) tier
- Configure systemd-resolved networking
- Enable mDNS via Avahi for local service discovery
- Build observability and verification in: monitors, health checks, and acceptance procedures ship in the image

### What the Image Ships

- **Filtering recursive DNS:** Pi-hole FTL answers the LAN on port 53 and forwards to Unbound on loopback port 5335, which resolves from the root servers directly and enforces DNSSEC — no public forwarder in the resolution path.
- **Encrypted DNS for phones** (`DOT_TERMINATOR=y`): a privilege-dropped stunnel terminator serves DNS-over-TLS on port 853 with FTL's own certificate. Android and Apple devices on default "Automatic" Private DNS upgrade to it opportunistically — no per-phone setup, filtering intact.
- **Certificate lifecycle handled:** FTL auto-rotates its certificate ~2 days before expiry; a path unit propagates the new certificate to the DoT terminator (fingerprint-guarded so only real changes restart it), and `verify-certs.sh` proves the served-vs-file state across every TLS consumer on demand.
- **Observability:** hourly `net-snapshot` and `power-report` monitors and a daily DNS health check, each writing one journald record per run with full reports in self-rotating `/var/log` files; a monthly read-only maintenance bundle (full-card read scrub, database checks, journal verify, config backup); a log collector run from any LAN host.
- **Unattended security upgrades** stay current daily; kernel/EEPROM activation is bounded by an optional operator-scheduled proving reboot (`schedule-reboot.sh`), and bootloader EEPROM updates are staged manually, never silently.
- **Explains itself:** `~/ke-net-screen-home-README.txt` states this image's facts (build commit and date, versions, DoT, tuning, DHCP lease) and daily and after-reflash steps; `ke-menu` gives a status screen and the tools in groups. One login line names `ke-menu` (`KE_HOME_GUIDE`, default y).
- **SBOM per build**, corrected after source-built Unbound so the recorded package data matches what actually ships.
- **Experiments are opt-in:** features arrive as `.env` toggles that default to current behavior (`DOT_TERMINATOR`, `DOT_TLS_HARDENING`, `UNBOUND_EXTRA_HARDENING`, `UNBOUND_INCOMING_NUM_TCP`, `UNBOUND_OUTGOING_RANGE`, `FTL_MAX_TCP_CONNECTIONS`, `DOT_IDLE_TIMEOUT`, `SYSCTL_HARDENING`, `SYSCTL_NO_TIOCSTI`, `SYSCTL_NO_LDISC_AUTOLOAD`, `SYSCTL_NO_IO_URING`, `PIHOLE_REGEX_DENY`, `PIHOLE_EXACT_ALLOW`, `NETWORK_IPV6_LOCAL_PREFIX`, `NET_RA_WATCH`, `KE_FLASH_DISCARD`, ...). One toggle defaults on by the owner's decision: `KE_HOME_GUIDE=y` (the box's own guide and menu, below).

### Architecture

```mermaid
flowchart LR
    C[LAN clients - port 53] --> F
    P[Phones - Private DNS] -- DoT 853 --> S[stunnel terminator]
    S -- loopback 53 --> F[Pi-hole FTL<br/>filtering, DHCP, NTP, admin 443]
    F -- loopback 5335 --> U[Unbound<br/>recursive + DNSSEC]
    U --> R[(Root / TLD / authoritative<br/>DNS servers)]
    A[Avahi mDNS - .local] -.- C
    F --> M[Monitors + health checks<br/>journald + /var/log]
    M -. collector pulls via SSH .-> H[LAN host]
```

Unbound accepts queries only from loopback, so the LAN's one DNS door is FTL (plus the TLS-wrapped 853 path, which also lands on FTL). The admin UI is served over HTTPS on the appliance's LAN address.

### Network Configuration

Where the appliance sits on a home network after cutover (roles and ports only; the inside
of the box is the [Architecture](#architecture) diagram above):

```mermaid
graph TD
    ISP[Cloud: ISP] --> HomeGateway[Gateway: Home Gateway<br/>routing, Wi-Fi]
    HomeGateway --> LAN[LAN: switch and Wi-Fi]
    LAN --> Appliance[ke-net-screen appliance<br/>Pi-hole: DNS 53, DHCP 67, NTP 123, admin 443]
    LAN --> Clients[Computers, TVs, printers]
    LAN --> Phones[Phones: Private DNS automatic]
    HomeGateway -.->|DHCP handed over at cutover| Appliance
    Clients -->|DNS, port 53| Appliance
    Phones -->|DNS over TLS, port 853| Appliance
    Appliance -->|same box| Resolver[Unbound: recursive resolver<br/>loopback port 5335]
    Resolver -->|out through the gateway| Roots[Root and authoritative DNS servers]
```

The gateway keeps routing and Wi-Fi. Its DHCP server is switched off at cutover, and the
appliance's DHCP gives every device its address with the appliance as the DNS server, so no
device needs manual settings. Phones that try DNS over TLS on their own get it on port 853,
with the same filtering. Unbound's lookups leave through the gateway like any other traffic.

What the appliance provides to the LAN once deployed:

- DNS on port 53 for every client (filtering, then full recursion — see the diagram above)
- DNS-over-TLS on port 853 for clients that probe for it (optional tier)
- DHCP and NTP served by Pi-hole after cutover
- Admin UI over HTTPS on port 443 at the appliance's static IP
- `.local` service discovery via Avahi mDNS
- On the appliance itself, lookups go through systemd-resolved to FTL; Unbound's port 5335 and control port are loopback-only and never reachable from the LAN

### Access Points

- Router admin: `http://<your-router-ip>/` — needed for recon and cutover
- Appliance admin UI: `https://<appliance-ip>/admin/` (self-signed certificate; the appliance gets a static IP you choose in `.env`)
- SSH: `ssh localadmin@<appliance-ip>` (any OS; on Windows, OpenSSH is built in)

Finding the appliance's address the first time: **before cutover**, the freshly booted build host appears in your **router's** DHCP client table. **After cutover**, DHCP is served by Pi-hole, so leases live in the appliance admin UI instead — the router's table goes stale. The deployed appliance itself always sits at the static IP you configured, so you rarely need either table for it.

## Hardware Requirements

### Required Components

1. Raspberry Pi 5 Starter Kit
2. USB 3.0 64GB USB stick (build host)
3. MicroSD card (target deployment, comes with kit)
4. USB keyboard and mouse
5. Monitor with HDMI cable
6. Ethernet cable (required, not WiFi)

## Quick Start

For experienced users who have the prerequisites:

```bash
cd ke-net-screen
cp .env.example .env
# edit .env and set a strong PIHOLE_PASSWORD value
./ke-net-screen.sh --preflight
./ke-net-screen.sh
# Insert SD card when prompted
# SD card gets erased!!
# Wait ~15-20 minutes for build completion (hardware-dependent; often lower)
# Image is copied onto SD card
sudo shutdown now
# Remove USB, reboot, it will run from the SD card
```

### Preflight and Build-Only Modes

Use preflight mode to validate host prerequisites before any destructive actions:

```bash
./ke-net-screen.sh --preflight
```

This also checks the SD-card tools (`sudo fdisk parted mkfs dd lsblk rpi-imager`). On a host
that only builds, `./ke-net-screen.sh --preflight --build-only` checks just what a build needs.

Use build-only mode to generate artifacts without writing to SD card:

```bash
./ke-net-screen.sh --build-only
```

Build-only output is written under the generated build directory (for example: `ke-net-screen-build/`).

`KE_DEPLOY_IMAGE_ONLY=y` in `.env` (default `n`) shortens a build that needs only the image:
`deploy-*/` then holds a plain `.img` and the build metadata, with no SBOM, no IDP
provisioning bundle and no compression. A release build keeps the default.

`--build-only --no-image` goes one step further, as the CI build does by default: it builds
the root filesystem (every layer and hook) and makes no `.img` (`rpi-image-gen build -f`).
The IDP bundle requires the image, and the SBOM, the image's bill of materials, is left out
with it, so `deploy-*/` holds the build metadata only. The build log says so in its
`[image]` and `[deploy]` lines. Check such a build with
`./scripts/validate-deploy-artifacts.sh --no-image`: phase 2's root filesystem checks run as
usual.

Check a finished build with `./scripts/validate-deploy-artifacts.sh`. Phase 1 checks the deploy
artifacts (image, SBOM, manifest, IDP bundle); phase 2 runs read-only checks of what the
image's root filesystem contains: SSH, accounts and privilege, file permissions, kernel and
sysctl settings, systemd units, service configuration, leak checks and the home guide. Add
`--build-log FILE` to also scan the build log for copy and missing-file errors. Every release
runs it ([RELEASE.md](RELEASE.md), section 4).
If you run the default mode and provide a missing/nonexistent device path, the script automatically falls back to build-only and skips flashing.
The `PIHOLE_PASSWORD` value is embedded into a one-time secret file on the boot partition during image build, applied on first boot, and then deleted by the first-boot setup script.

## Preparing the Build Host

This repository is built on the target hardware class itself — a Raspberry Pi 5 running from a USB stick builds the SD-card image. The resulting image is not GUI or Desktop enabled; it is purely a DNS server.

### 1. Boot Initialization

1. Assemble Raspberry Pi hardware
2. Connect keyboard, mouse, and monitor
3. **Do NOT** insert microSD card
4. **Do** insert USB 3.0 64GB stick
5. Connect Ethernet cable
6. Hold Shift key and power on

This triggers NetBoot to install base OS via internet to USB stick.

We use `localadmin` as the default user with a password of our choosing. The `root` user will also exist and should be given a different password. Be sure to write down the passwords!

### 2. Initial System Upgrade

```bash
sudo apt update && sudo apt upgrade
```

#### Optional RPI-UPDATE

`rpi-update` provides newer kernels than stable APT repository. Mixing kernels during an image build process assumes risk to any incompatibilities between kernels. If this is your first time, you can skip this step.

```bash
sudo rpi-update
sudo reboot
sudo apt update && sudo apt upgrade
```

### 3. Clone the Repository and Submodules

On the build host clone this repository and make the submodule code available:

```bash
mkdir -p ~/source/github && cd ~/source/github
git clone https://github.com/kranson-enterprises/ke-net-screen.git
cd ke-net-screen
git submodule init
git submodule update
cd rpi-image-gen
sudo ./install_deps.sh
```

The `.gitmodules` file contains reference to the actual builder executables required. This repository provides a layering template example to enable a small lab or home network DNS server. See [Working with the Submodules](#working-with-the-submodules) for forking options and update commands.

### 4. What the Build Host Must Provide

What the build, the validator and the release check assume of the host. `./ke-net-screen.sh
--preflight` checks the rows marked *preflight* and stops at the first one missing.

| Requirement | Needed by | When it is missing |
|---|---|---|
| Raspberry Pi OS or Debian 12/13 on arm64 | rpi-image-gen (its supported hosts); the validator, which runs the image's own binaries in a chroot | Other hosts need QEMU and are unsupported; the validator's chroot checks fail |
| rpi-image-gen's packages: `sudo ./install_deps.sh` in `rpi-image-gen/` (mmdebstrap, podman, uidmap, dosfstools, ...) | rpi-image-gen | The build stops at the missing tool |
| A subordinate ID range for the build user in `/etc/subuid` and `/etc/subgid` (Debian's `adduser` adds one) | The rootless build (mmdebstrap and `podman unshare`) | The build cannot create files owned by the image's accounts |
| `git` | `ke-net-screen.sh` in every mode (*preflight*) | Preflight stops: `Error: git is not installed` |
| `sudo fdisk parted mkfs dd lsblk rpi-imager` | Writing the SD card (*preflight*): a run or `--preflight` without `--build-only`; `--build-only` needs none of them | Preflight stops: `Error: <tool> is not installed`, with a pointer to `--build-only` |
| 12 GiB free (`MIN_FREE_MB=12288`) on the repository's file system | The build (*preflight*) | Preflight stops |
| The submodules checked out (`rpi-image-gen/rpi-image-gen` executable) | The build (*preflight*) | Preflight stops: run `git submodule init && git submodule update` |
| `PIHOLE_PASSWORD`, in `.env` or the shell | The build (*preflight*) | Preflight stops |
| `deb.debian.org` resolves | The build fetches every package | Preflight only warns; the build then fails |
| `gcc make libssl-dev libexpat1-dev` | `--source-unbound` (`scripts/build-unbound.sh`) | `build-unbound.sh` stops and names the package |
| `podman` | The validator's rootfs checks; removing build-owned files | After a build the rootfs checks are skipped with a warning; removal falls back to `sudo rm` |
| `zstd`, `readelf` (binutils), `systemd-analyze`, `unshare` | Single validator checks (image bundle, hardening flags, unit files, `sshd -t`) | That check is skipped |
| `bash python3 git`; `systemd-analyze` and `shellcheck` optional | `scripts/pre-release-check.sh` | Without `systemd-analyze` the unit checks are skipped; without `shellcheck` the lint step prints a note (the Gitea CI job requires it) |

The LAN tools in `home/scripts/network/` run from any LAN host, not only the build host:
`collect-appliance-logs.sh` needs `ssh`, `dns-battery.py` needs `python3`.

## Configure

Before you build and test you will need to do a bit of detective work to identify your current network configuration.

### Current Router Network Information

This is your connection to the internet. It is your 'gateway' modem. If you cannot get to or access this information you need to go to your ISP support or stop here. You may continue to review and build the image anyhow but you will not be able to reconfigure DNS for your entire home default DNS network without this access.

Below is simply an example. Your network may be 192.168.1, 10.x, or 172.x. These are all considered "private" networks. If you see other numbers, aka 68.x, 69.x, then you are looking at the WAN configuration and not the LAN configuration.

1. Navigate to Modem/Router Host
   `http://192.168.0.1/admin`

2. Login
   - username: admin
   - password: default is printed on label, otherwise recorded elsewhere

3. Navigate to LAN Setup > LAN Settings
   - DHCP Server Settings
      - Checked on/Enabled
      - Start IP: 192.168.0.2
      - End IP  : 192.168.0.254
      - Domain Name: empty
      - This will be turned OFF once the appliance is in place
   - DNS Override
      - Enable DNS Override
         - Uncheck/clear. No custom DNS configuration
      - Current Assigned examples:
         - DNS: 8.8.8.8 9.9.9.9

You need to know your ISP default DNS. You are free to choose other DNS if your ISP allows it. The intent here is to improve local DNS security and simultaneously take advantage of our ISP's DNS and DNS defenses.

### Config Layer Update

Now that you have found which public DNS servers you will use, set the values
in `.env` (create it from `.env.example` if you have not already). The main
configuration file `./config/ke-net-screen.yaml` does not hold literal
values — it references environment variables that the build script loads from
`.env`:

```yaml
# ./config/ke-net-screen.yaml excerpt (env-driven; edit .env, not this file)
network:
  interface: $NETWORK_INTERFACE
  use_dhcp: $NETWORK_USE_DHCP
  ipaddress: $NETWORK_IPADDRESS
  ipnetmask: $NETWORK_IPNETMASK
  netmask: $NETWORK_NETMASK
  gateway: $NETWORK_GATEWAY
  dns0: $NETWORK_DNS0
  dns1: $NETWORK_DNS1
  dns2: $NETWORK_DNS2
  domain: $NETWORK_DOMAIN
```

```bash
# .env excerpt (example values)
NETWORK_INTERFACE=eth0
NETWORK_USE_DHCP=n
NETWORK_IPADDRESS=192.168.0.53   # static IP for your new DNS server
NETWORK_IPNETMASK=24
NETWORK_NETMASK=255.255.255.0
NETWORK_GATEWAY=192.168.0.1      # your router
NETWORK_DNS0=127.0.0.1           # purposely localhost for first-order lookup
NETWORK_DNS1=8.8.8.8             # second-order lookup
NETWORK_DNS2=9.9.9.9             # third-order lookup
NETWORK_DOMAIN=lan               # your local domain.
                                 # Do not use 'local'!! It is reserved for
                                 # Avahi-Daemon. It will be in /etc/networks
                                 # for kernel lookups.
```

### Unbound Build Options

`UNBOUND_ENABLE_TFO_SERVER` (in `.env`, default `n`) compiles TCP Fast Open
server support into the source-built Unbound (`--enable-tfo-server`). Set it to
`y` only together with the `net.ipv4.tcp_fastopen` sysctl shipped in
`etc/sysctl.d/99-unbound-tuning.conf`; the wrapper exports it to
`scripts/build-unbound.sh`, and a change of value triggers a reconfigure of the
cached build.

### Image Size

The default image sizes work for most installations. Percentage sizes are relative to the built content (not the SD card), so the image will not fill the entire SD disk. If you want to fill the entire SD disk you must also have enough space on the host USB key to create the image (as well as significantly more time). Once you feel comfortable and have tested your configuration you might go back and recreate the final image with larger sizes. Like the network settings, sizes are set in `.env`:

```yaml
# ./config/ke-net-screen.yaml excerpt (env-driven; edit .env, not this file)
image:
  layer: image-rpios
  boot_part_size: $IMAGE_BOOT_PART_SIZE
  root_part_size: $IMAGE_ROOT_PART_SIZE
  name: deb13-arm64-splash
```

```bash
# .env excerpt (example values)
IMAGE_BOOT_PART_SIZE=200%
IMAGE_ROOT_PART_SIZE=500%
# Static sizes fill a specific device, only needed on final prod deploy build
#IMAGE_BOOT_PART_SIZE=512M
#IMAGE_ROOT_PART_SIZE=115G
```

Note: partitions are not expanded at first boot — the root filesystem keeps its build-time size until resized manually.

## Build

```mermaid
flowchart LR
    E[.env<br/>your values] --> Y[config/ke-net-screen.yaml]
    Y --> G[rpi-image-gen<br/>submodule]
    L[layer/ke-00 .. ke-30] --> G
    V[vendors/unbound<br/>source build] -- staged artifacts<br/>+ dpkg diversions --> G
    G --> I[deb13-arm64-splash.img<br/>+ SBOM + manifest]
    I -- SD write --> SD[(SD card)]
    K[pre-release-check +<br/>check-unbound-build +<br/>validate-deploy-artifacts] -. verify .-> I
```

The build uses the submodule rpi-image-gen executable. It utilizes configuration from the ke-net-screen config and layer folders.

The ./config/ke-net-screen.yaml provides the configuration values.

The ./layer folder utilize META dependencies and variable expansion to feed the rpi-image-gen executable.

```bash
./config/ke-net-screen   # Assigned values
./layer/ke-00-layer      # X-Env-Layer-Requires creates ordered dependencies; its late hooks quiet first-boot sysusers and purge orphaned packages
./layer/ke-03-knlcfg     # Set US locale, assigns kernel, cmdline, config.txt settings
./layer/ke-05-netcfg     # Variable expansion to configure network
./layer/ke-08-unbsrccfg  # Optional source-built unbound artifact install layer (from build staging)
./layer/ke-10-unbcfg     # Variable expansion to configure unbound, requires knlcfg settings
./layer/ke-15-piholecfg  # Stages and configures first boot install and configure pi-hole with unbound
./layer/ke-20-avhicfg    # Install and secure hardening of mDNS/AppleTalk/Avahi-daemon
./layer/ke-25-monitor    # Monitoring: dns-health-check, net-snapshot, power-report timers + log collector; requires avhicfg
./layer/ke-30-guide      # Home guide: rendered README, ke-menu, login hint (KE_HOME_GUIDE); requires monitor, unbsrccfg
```

Run the build:

- Execute `./ke-net-screen.sh`.
- The full run takes about 15–20 minutes depending on network and device speed. Timings are hardware-dependent and can be considerably lower — a warm rebuild with `--apt-cache` on fast storage completes in a few minutes.
- At the first prompt during the build, insert the target SD card into the Pi.
- The script downloads and builds the image, wipes the SD card partitions, and writes the new image to the SD card.

### Image Tuning Highlights

The layers and boot files bake in a few appliance-focused defaults:

- CPU frequency scaling uses `schedutil` (`cpufreq.default_governor=` in the kernel
  command-line drop-in `layer/ke-03-knlcfg.d/for/linux-base/cmdline.d/60-ke-appliance`;
  rpi-image-gen assembles `/boot/firmware/cmdline.txt` from such fragments) for fast ramp
  on sporadic DNS bursts at ondemand-class idle power.
- Wi-Fi and Bluetooth are disabled at the firmware level
  (`dtoverlay=disable-wifi`, `dtoverlay=disable-bt`) and the `iwd` wireless
  daemon is removed from the image — this is a wired-only appliance. The late hook
  `layer/ke-00-layer.d/hooks/late/customize90-purge-orphans` then purges the libraries only
  such removed packages used, so unattended-upgrades has nothing to remove on a new card's
  first day; the deploy validator checks that `apt-get -s autoremove` in the image removes
  nothing.
- Audio is off (`dtparam=audio=off`). `alsa-utils` stays installed because raspi-config
  depends on it, but its udev rule `90-alsa-restore.rules` is masked (a link to `/dev/null`
  in `/etc/udev/rules.d`): the packaged rule jumps to a label it no longer defines, and
  udevd warned about it on every boot. The deploy validator runs `udevadm verify` on every
  udev rules file in the image.
- Dirty writeback is bounded in bytes (`etc/sysctl.d/20-iodiskperf.conf`,
  64 MiB hard / 16 MiB background) so write bursts cannot queue minutes of
  SD-card flushing.
- Kernel socket buffer limits (`etc/sysctl.d/99-unbound-tuning.conf`) match
  Unbound's `so-rcvbuf`/`so-sndbuf` settings.
- `KE_FLASH_DISCARD=1` (in `.env`, default `0`) adds a stepped full-device
  discard before flashing to reset the card's wear-leveling state; the default
  keeps the fast 34-sector wipe only.
- A quiet first boot: rpi-image-gen's account registry
  (`/usr/lib/sysusers.d/00-account-registry.conf`, since v2.10.0) repeats system accounts
  that packages also declare, and systemd-sysusers warns about each repeat. The late hook
  `layer/ke-00-layer.d/hooks/late/postbuild20-sysusers-registry` removes the repeats; the
  registry still pins every account no package declares, and the deploy validator checks
  that a sysusers dry run in the image reports no conflicts.

### Build With Password

The `PIHOLE_PASSWORD` environment variable is required for the build. It can be set in two ways, with the following precedence (first match wins):

1. **From `.env` file** (if present, takes highest precedence):
   - The script automatically sources `.env` at startup if it exists.
   - Set `PIHOLE_PASSWORD=YourPassword` in `.env`
   - This method keeps sensitive values out of shell history.

2. **From command line** (if `.env` is not present or does not define `PIHOLE_PASSWORD`):
   - To keep the password out of the shell history, type a space before the command:
   - `PIHOLE_PASSWORD=Chang3M@! ./ke-net-screen.sh`
   - Debian's default `.bashrc` sets `HISTCONTROL=ignoreboth`, which keeps commands that start with a space out of the history.

**Password Requirements:**

- Must meet complexity rules: one lowercase, one uppercase, one number, one special character, minimum 8 characters
- If requirements are not met, the build will error
- This validation is built into rpi-image-gen layers
- `Chang3M@!` is an example only
- This password will be the host login password after first boot

**Recommendation:** For security, use the `.env` file approach rather than command line, and ensure `.env` is never committed to version control.

### Build Success

Once completed you will see:

```bash
Write successful.                         ..
SD card setup complete.
```

Then power down and swap media:

- When writing completes, run `sudo shutdown now` on the USB-hosted system.
- Remove the USB stick, connect the Ethernet (`eth0`) cable to the Pi, and insert the SD card.
- Power the Pi on and allow it to boot from the SD card. The SD card takes first priority — if you forget to take out the USB it will start from the SD anyway!

## Source-Built Unbound Mode

By default, the image uses package-managed Unbound behavior.

Layer wiring for source-mode support is controlled in `layer/ke-00-layer.yaml` under `X-Env-Layer-Requires`.

Current default includes `ke-unbsrccfg`:

```text
# X-Env-Layer-Requires: systemd-net-min,ke-unbsrccfg,ke-unbcfg,ke-piholecfg,ke-avhicfg,ke-monitor,ke-guide
```

To disable source-artifact install behavior, remove `ke-unbsrccfg` from the list:

```text
# X-Env-Layer-Requires: systemd-net-min,ke-unbcfg,ke-piholecfg,ke-avhicfg,ke-monitor,ke-guide
```

To re-enable it later, add `ke-unbsrccfg` back into `X-Env-Layer-Requires`.
When present, the `ke-unbsrccfg` layer installs staged source-built Unbound artifacts when available and safely falls back to package-managed Unbound when artifacts are not present.

Enable source-built Unbound explicitly:

```bash
./ke-net-screen.sh --source-unbound
```

Build-only variant:

```bash
./ke-net-screen.sh --source-unbound --build-only
```

Optional: validate your runtime Unbound config against the staged source binary during build:

```bash
./scripts/build-unbound.sh ./ke-net-screen-build --with-pihole-conf-check
```

The source build caches its objects in `.unbound-build/` (gitignored). A change
to `vendors/unbound` or to the configure options triggers a reconfigure
automatically, but for a release build start clean so no stale object survives:

```bash
rm -rf .unbound-build            # or: ./scripts/build-unbound.sh ./ke-net-screen-build --fresh-build
./ke-net-screen.sh --source-unbound --apt-cache --build-only
```

### APT package cache (faster repeat builds)

Pass `--apt-cache` to enable a host-side APT package cache. The cache lives in
`apt-cache/` in the project directory (excluded from git, like the source-Unbound
build directory) and is handed to rpi-image-gen via `IGconf_sys_apt_cachedir`:

```bash
./ke-net-screen.sh --source-unbound --apt-cache --build-only
```

The first run populates the cache; subsequent runs retrieve packages from it when
the repository metadata allows. You will still see `I: running apt-get update...`,
but `I: downloading packages with apt...` should pass quickly or be skipped.

If a cache already exists when you start an **interactive** run with `--apt-cache`,
the script prompts before building:

- `[K] Keep` — reuse the existing cache (default; also used for non-interactive runs).
- `[R] Refresh` — empty the cache, then repopulate it during this build.
- `[D] Delete` — remove the cache directory and build without a cache this run.

> Requires an rpi-image-gen that supports `IGconf_sys_apt_cachedir` (the
> `sys: implement apt package cache` change in the `rpi-image-gen` submodule).

### Upgrade Protection and SBOM Accuracy

Source mode registers local dpkg diversions for every Unbound binary it
installs (`/usr/sbin/unbound`, `unbound-anchor`, `unbound-checkconf`,
`unbound-control`, `unbound-control-setup`, `unbound-host`). The
package-managed copies are parked at `<path>.distrib`, and any later
`apt upgrade`/reinstall of the `unbound` package unpacks to `*.distrib`
instead of overwriting the source-built binaries. To return a path to the
distro binary later, remove its diversion with
`dpkg-divert --remove --rename <path>`.

Because dpkg still records the distro package version, the wrapper also
rewrites the deploy SBOM after a source build
(`scripts/patch-sbom-source-unbound.sh`): the `unbound` entry gets the real
source version, a `git+` VCS reference to the exact built commit, corrected
CPE/purl identifiers, and `deployed.json` is refreshed so the recorded
size/sha1 of the SBOM still match.

### Success Criteria

When source mode is enabled, all of the following should be true:

1. Build log shows source mode execution:
   - `[unbound-source] Building Unbound from source before image assembly...`
2. Build log shows upgrade-protection diversions being registered:
   - `Adding 'local diversion of /usr/sbin/unbound to /usr/sbin/unbound.distrib'`
3. Build log confirms rootfs inclusion:
   - `[unbound-source] Verified: source-built unbound present in rootfs ...`
4. Build log shows the SBOM correction:
   - `[sbom-patch] patched 1 SBOM package entry`
5. Rootfs contains source-built binaries and library:

```bash
./scripts/check-unbound-build.sh ./ke-net-screen-build
```

Expected checker summary:

- `RESULT: ... 0 failed ...`

### Fallback Behavior Meaning

Layer `ke-unbsrccfg` installs source-built artifacts only when they exist under build staging.
If artifacts are absent, it logs an informational fallback and leaves package-managed Unbound in place.

Fallback message:

- `INFO: ke-unbsrccfg: no source-built Unbound artifacts detected ...; falling back to package-managed unbound`

This fallback is intentional for safe default behavior and non-source builds.

### Source Mode Troubleshooting

1. Source build did not run.
   - Confirm you passed `--source-unbound`.
   - Confirm submodule exists: `git submodule status vendors/unbound`.

2. Source artifacts not discovered by layer.
   - Verify staged binary path exists:
     - `ke-net-screen-build/build/staging/<gnu-type>/usr/sbin/unbound`
   - Re-run source build:
     - `./scripts/build-unbound.sh ./ke-net-screen-build`

3. Config/module mismatch during staged config validation.
   - Re-run with config check:
     - `./scripts/build-unbound.sh ./ke-net-screen-build --with-pihole-conf-check`
   - If `unbound-checkconf` fails, adjust `etc/unbound/unbound.conf.d/pi-hole.conf` or build options.

4. Rootfs validation fails after source mode build.
   - Re-run:
     - `./scripts/check-unbound-build.sh ./ke-net-screen-build`
   - Inspect `ke-unbsrccfg` hook output in build logs for copy-stage messages.

## First Boot and Verification

The first-boot will take 2-5 minutes to actually complete. You will be able to log into it almost immediately. The DNS services will not be fully available until the Pi-Hole installation completes.

You can have more than one DNS server on your network. It typically will not break your environment.

- `cat /etc/os-release`: the Debian release the image runs.
- `pihole -v`: the Pi-hole core, FTL and web versions. First boot installs the newest release
  of that day, so a new card needs no `sudo pihole -up`. How fixes reach a running appliance
  later is in [SECURITY.md](SECURITY.md#supported-versions).
- `sudo pihole -g`: refresh the blocklists now; otherwise the weekly timer does it.

### System Checks

- journalctl -b | more
- systemctl status
- resolvectl status

### Network Checks

**Quick command-line validation:**

```bash
sudo ip addr show eth0          # Verify static IP assignment and interface status
ss -tunlp                       # Confirm listening ports (53 for DNS, SSH on 22, etc.)
cat /etc/nsswitch.conf          # Verify the hosts lookup order (explained below)
resolvectl status               # Confirm resolved forwards to Pi-hole (DNS: 127.0.0.1)
resolvectl query example.com    # Test end-to-end resolution through the stack
grep -v '#' /run/systemd/resolve/stub-resolv.conf   # What resolv.conf points at
```

**Configuration Architecture (Modern systemd-based design):**

This image deliberately does NOT include legacy networking components:

| File/Component | Status | Reason |
| --- | --- | --- |
| `/etc/network/interfaces` | **Absent** | Uses systemd-networkd instead (declarative, service-based configuration) |
| `/etc/dhcp/dhclient.conf` | **Absent** | Static IP configured in systemd-networkd (no DHCP client needed) |
| `/etc/mdns.allow` | **Absent** | Uses NSS mDNS through libnss-mdns (modern, no separate service config) |
| `/etc/resolv.conf` | **Link to `/run/systemd/resolve/stub-resolv.conf`** | Managed by systemd-resolved. With the stub listener disabled (`DNSStubListener=no`, so Pi-hole owns port 53) resolved writes it in "uplink" mode: `127.0.0.1` (Pi-hole) first, then the two fallback resolvers from `NETWORK_DNS1`/`NETWORK_DNS2`. glibc's classic resolver reads this file, so every lookup on the appliance tries Pi-hole first |

**Security and Best Practices:**

- **No legacy ifupdown:** Removes obsolete networking stack and reduces attack surface
- **systemd-resolved stub listener disabled:** `DNSStubListener=no` frees port 53 for Pi-hole; resolved itself (for `resolvectl` callers) forwards to Pi-hole at 127.0.0.1 (see `/etc/systemd/resolved.conf.d/unbound.conf`)
- **Pi-hole as primary DNS:** Runs on port 53 and answers LAN clients (DHCP hands out only the appliance) as well as the appliance's own lookups, which try `127.0.0.1` before the fallback resolvers
- **Unbound as upstream resolver:** Isolated on port 5335, only accessible from Pi-hole (defense-in-depth)
- **NSS hosts order:** `mymachines resolve [!UNAVAIL=return] files myhostname mdns4_minimal [NOTFOUND=return] dns` — but the `mymachines`, `resolve` and `myhostname` modules are not installed, so glibc skips them and the effective order is `files`, `mdns4_minimal`, `dns` (explained below)
- **No embedded secrets:** Configuration uses environment variables, one-time boot secrets destroyed after use

**How the NSS hosts order works** (`/etc/nsswitch.conf`):

| Entry | Role on this image |
| --- | --- |
| `mymachines` | systemd-machined container/VM names. Module (`libnss-mymachines`) not installed: skipped |
| `resolve [!UNAVAIL=return]` | Would hand lookups to systemd-resolved. Module (`libnss-resolve`) not installed, so it reports UNAVAIL and glibc moves on. Installing it would switch every lookup to resolved with `DNSSEC=yes` — a separately evaluated design, not the current behaviour |
| `files` | `/etc/hosts` — the first entry that actually answers |
| `myhostname` | Would guarantee the host's own name. Module (`libnss-myhostname`) not installed: skipped; `/etc/hosts` covers the hostname |
| `mdns4_minimal [NOTFOUND=return]` | Avahi IPv4 mDNS for `.local` names. `[NOTFOUND=return]` stops `.local` queries from leaking on to unicast DNS servers |
| `dns` | Classic resolver via `/etc/resolv.conf` — the everyday path: `127.0.0.1` (Pi-hole) first, then the two fallback resolvers |

In normal operation the classic resolver asks Pi-hole for every name. glibc moves on to the next server in `/etc/resolv.conf` only when Pi-hole returns SERVFAIL or REFUSED or does not answer (an FTL restart, first boot before Pi-hole is installed). Unbound itself refuses bogus DNSSEC answers; whether a fallback resolver also validates depends on that resolver (the ISP's do at the reference site). `.local` service discovery is primarily provided by the Avahi daemon and its tools (`avahi-browse`, `avahi-resolve`), with `mdns4_minimal` supplying glibc-level `.local` lookups.

### Network Lookup Checks

Note: on the appliance, plain `dig example.com` reads `/etc/resolv.conf` and asks `127.0.0.1` (Pi-hole) first; give `@server` to test one resolver explicitly. Unbound answers only on the appliance's loopback.

- dig example.com @127.0.0.1                (on the appliance: Pi-hole)
- dig example.com @127.0.0.1 -p 5335        (on the appliance: Unbound directly)
- dig example.com @192.168.0.53             (from a LAN client: the appliance's Pi-hole)
- dig -4 example.com @127.0.0.1
- dig -6 example.com @::1

### Post-Boot Acceptance Checks

After first boot, validate service readiness:

```bash
sudo systemctl status pihole-FTL unbound avahi-daemon systemd-resolved
sudo systemctl status dns-health-check.timer
sudo journalctl -u dns-health-check.service -n 100 --no-pager
dig @127.0.0.1 github.com
# Hourly monitors (first run 5 min after boot): journald holds one record per run,
# the full reports are in /var/log/net-snapshot.log and /var/log/power-report.log
systemctl list-timers 'net-snapshot*' 'power-report*' 'ke-*' 'pihole-*' 'logrotate*'
# schedule (or remove) a periodic proving reboot: sudo schedule-reboot.sh (ke-scheduled-reboot.timer)
# why mitigations=off / no swap / single NTP owner: CONFIG-OVERVIEW.md "Deliberate Platform Decisions"
journalctl -u net-snapshot.service -u power-report.service -o cat --no-pager | tail -n 4
```

## Router Cutover Workflow

Use this sequence to reduce outage risk during deployment:

1. Prepare and validate
   - Confirm ISP modem/router admin access and credentials.
   - Build and verify locally before changing network settings.
   - Update project settings in config/ and .env for your target network.

2. Create and boot target image
   - Build image artifacts and write the SD card.
   - Boot the appliance and verify services are healthy.

3. Cut over router settings
   - Back up current LAN/DHCP/DNS settings on the router first.
   - Set router DNS to the appliance's IP.
   - Disable router DHCP. In this project design, DHCP is served by the Pi-hole configuration on the appliance.
   - Do not run router DHCP and Pi-hole DHCP at the same time. Dual DHCP servers can issue conflicting leases, gateways, and DNS settings, causing intermittent connectivity and name resolution failures.

4. Reboot and confirm client registration
   - Reboot router and selected clients in a stable order.
   - Re-check DNS on clients and verify expected filtering behavior.

5. Roll back quickly if needed
   - Restore saved router DNS/LAN settings.
   - Reboot router and clients to re-register leases/resolvers.

```mermaid
flowchart TD
    A[Verify Router Access] --> B[Configure Project Values]
    B --> C[Build and Validate Image]
    C --> D[Boot the Appliance]
    D --> E{Services Healthy?}
    E -- No --> C
    E -- Yes --> F[Backup Router LAN and DNS Settings]
    F --> G[Update Router DNS to the Appliance]
    G --> H[Reboot Router and Clients]
    H --> I{DNS Working End to End?}
    I -- Yes --> J[Cutover Complete]
    I -- No --> K[Restore Previous Router Settings]
    K --> L[Reboot and Re-Validate]
```

**Be ready to use a wired connection to your ISP modem/router during cutover and rollback.**

## Operating the Appliance

### Home Guide and ke-menu

With `KE_HOME_GUIDE=y` (the default) the box explains itself. The `ke-guide` layer renders
`~/ke-net-screen-home-README.txt` at build time from the values the build uses: build commit
and date, Debian, Pi-hole installer and Unbound versions, DoT on or off, the Unbound and FTL
connection settings, the DHCP lease, the admin page address, the logs, what to do when
something is wrong (including how to run the house without the box), and the steps after a
reflash (first-boot wait, host-key check, card-local settings to set again). The template is
`home/guide/ke-net-screen-home-README.txt.in`; it holds placeholders, never site data.

`ke-menu` opens a status screen (Pi-hole, Unbound, DoT and DHCP up, uptime, card, SoC
temperature, last health check, scheduled reboot, admin certificate expiry; every state in
words: OK, off or PROBLEM) and the appliance tools in groups, with whiptail (arrow keys,
Enter, Esc) or as plain numbered text (`--plain`, easier with a screen reader). It only
looks by default: choices marked `[sudo]` show the exact command and ask before they run.
The groups come from `home/guide/ke-menu-groups.map`; `ke-menu --check` fails when a tool in
`/usr/local/bin` is missing from the map, and the deploy validator runs it on every build.
One login line from `/etc/update-motd.d/95-ke-net-screen` names `ke-menu`, which also opens
the guide; the menu never opens by itself. `KE_HOME_GUIDE=n` installs none of it.

### Collecting Logs from a LAN Host

`home/scripts/network/collect-appliance-logs.sh <appliance-ip>` pulls the journal, the
Unbound cache dump and a `tar.gz` of the monitor logs with a host-facts snapshot into
`private/inbox/` and prints a short review. Add `--since-last` for an incremental journal;
see `--help` for the operator opt-in (`sudo enable-cache-dump.sh` on the appliance) that lets
the cache dump run unattended. The image also
ships the script at `~/scripts/collect-appliance-logs.sh` (the `ke-monitor` layer); run there
against the appliance's own name or address it collects locally without SSH and writes to
`~/appliance-logs/`. Run it as your normal user, never under `sudo`: interactive runs prompt
for your sudo password only for the cache dump.

### Adlist Backups

`sudo ~/scripts/export-adlist.sh` saves the adlists to `~/pihole-adlist-backups/` as a
timestamped CSV and diffs it against the previous one; `import-adlist.sh FILE --apply`
re-adds missing lists from such a file. `--domains` exports the realized block list (every
domain the adlists resolved to) for comparison between updates. The first-boot import from the
image's CSV is unchanged.

### Env Toggles and Regex Deny (WPAD)

Set `PIHOLE_REGEX_DENY` in `.env` (for example `^wpad\.`) to import Pi-hole regex deny entries
on first boot; it is empty by default. On the appliance, `~/scripts/wpad-block.sh --on` or `--off`
toggles the WPAD entry at run time with a domain-list backup in `~/pihole-backups/` and a
`--restore` path. See CONFIG-OVERVIEW for how the `ke.` variables flow from `.env` to the layers.

`PIHOLE_EXACT_ALLOW` (for example `github.com`, semicolon-separated, empty by default) imports
Pi-hole exact allow entries on first boot the same way. Use it when a blocklist starts listing a
domain you need: the allow entry wins for that one name and the rest of the list keeps working.

`NETWORK_IPV6_LOCAL_PREFIX` (a unique local /64 such as `fd12:3456:789a:1::/64`, empty by
default) makes the appliance announce that prefix on the LAN, so devices give themselves private
IPv6 addresses for traffic inside the house. The announcement says "not a router" and names no
DNS server: the internet stays on IPv4, and devices keep the appliance's IPv4 address for DNS.
Avahi keeps mDNS on IPv6, so paired devices can use local IPv6 links, but its reflector stops
copying between IPv4 and IPv6 on the one link (`reflect-ipv=no`). Empty keeps IPv6 off on the
link, as before. Details and the prefix generator are in
CONFIG-OVERVIEW (IPv6 Local Addresses).

`NET_RA_WATCH` (y/n, default n) makes the hourly `net-snapshot` ask which devices announce
themselves as IPv6 routers. On a home LAN any device can do that, and can name itself as the
IPv6 DNS server too; phones and computers then prefer it, and most home switches cannot filter
it. With y, `ra-watch.py` sends one Router Solicitation, listens for 4 seconds, and the snapshot
record ends with `ra_src=` (senders heard), `ra_def=` (senders offering a default route) and
`ra_dns=` (senders announcing a DNS server); each sender's details are in
`/var/log/net-snapshot.log`, and the log collector's review shows the highest counts. The tool
counts and lists, it does not judge or block: a gateway without IPv6 service and this appliance
with `NETWORK_IPV6_LOCAL_PREFIX` both announce "not a router, no DNS server", so `ra_def=0` and
`ra_dns=0` is the quiet state, and a value above 0 means some device now offers the LAN an IPv6
route or DNS server. It cannot hear a sender that answers only chosen devices, or DHCPv6. The
tool ships either way: `sudo ra-watch.py` (also in `ke-menu`) shows the senders now, and a
running box is switched on with the line `RA_WATCH=1` in `/etc/default/net-snapshot`.

Two more `.env` toggles follow the same pattern (default off; development/production enable
them): `UNBOUND_EXTRA_HARDENING=y` compiles the source-built Unbound with fortify level 3 and
stack-clash protection (toolchain-probed; the build stops rather than silently shipping
without them), and `DOT_TERMINATOR=y` serves DNS-over-TLS on port 853 via stunnel with FTL's
own certificate, which default-mode Android/Apple Private DNS picks up opportunistically.

### Certificate Verification

`sudo verify-certs.sh` checks every TLS/crypto consumer on the appliance in one pass: the
certificate FTL serves on 443 and the DoT terminator serves on 853 against the on-disk file
(the staleness and privilege-drop proof), Unbound's DNSSEC trust-anchor age and control
certificates, and a live DNSSEC validation. Run unprivileged it still probes the served
certificates. `--journal-summary` emits a one-line `certcheck` record for trending. The
script's header also documents the host's TLS centralization for anyone bringing a managed
certificate.

### Monthly Maintenance and Scheduled Reboot

A monthly read-only maintenance bundle (`ke-maintenance.timer`, 1st of the month) performs a
full-card read scrub, SQLite checks on the Pi-hole databases, a journal verify, and keeps
rotating Teleporter config backups on the device — one `maintenance` journald record per run.
`sudo schedule-reboot.sh` interactively sets (or removes) a periodic proving reboot — it shows
the full existing schedule first, offers weekly through yearly cadences at 05:10, and bounds
how long installed kernel/EEPROM/library updates can sit inactive.
`schedule-reboot.sh --print CADENCE [DIR]` renders the same two unit files without
installing anything (no root); `scripts/pre-release-check.sh` uses it to verify every
cadence before a release.

### Network Test Battery

`home/scripts/network/dns-battery.py [appliance-ip]` runs a read-only, root-free test battery
from any LAN host (~2 minutes): port surface (5335/8953 must be unreachable), latency across
cache-hit/cold/blocked paths, DNSSEC enforcement (AD on valid, SERVFAIL on bogus), TCP and
TCP-Fast-Open, NTP quality, rebinding/negative-cache/PTR-leak probes, and an informational
posture section (WPAD state, TLS expiry).

### Bootloader EEPROM

The boot-time `rpi-eeprom-update -s -a` applies critical minimums only, so the bootloader can
lag the images shipped in the `rpi-eeprom` package by months while reporting "up to date".
`~/scripts/eeprom-update.sh` shows installed vs latest for the configured channel; `sudo
eeprom-update.sh --apply` stages the latest and offers a reboot, which flashes it. The daily
health check prints the gap as an ℹ line.

## Security Posture

What a deployed appliance enforces, and where the boundaries are:

- **DNSSEC is validated and enforced** by Unbound (bogus answers SERVFAIL; the trust anchor
  self-updates via RFC 5011 and is checked by the health tooling).
- **One DNS door:** Unbound and its control port are loopback-only; the LAN reaches DNS only
  through FTL on 53 and, optionally, TLS-wrapped 853. `dns-battery.py` verifies the port
  surface from the outside.
- **TLS floor is 1.2** on the DoT terminator (1.3 preferred), and the terminator runs
  privilege-dropped after loading the certificate as root — `verify-certs.sh` proves the drop
  held.
- **No embedded secrets:** the Pi-hole password rides a one-time boot secret destroyed on
  first boot; `.env` stays out of version control.
- **Patching:** unattended security upgrades run daily; EEPROM changes are manual and shown
  before staging.
- **Known trade-offs are documented, not hidden** — `mitigations=off`, no swap, and the other
  deliberate platform decisions live in CONFIG-OVERVIEW with their reasoning.
- The DoT tier is **opportunistic** (self-signed certificate, no hostname validation): it
  protects against passive observation on the LAN/Wi-Fi path, not against an active
  man-in-the-middle with network control. A public-CA strict tier was assessed and parked.

To report a security issue in this repository's code or configuration, use GitHub's private
vulnerability reporting on the repository (Security tab), per [SECURITY.md](SECURITY.md).

## Releases

Versioned releases are tagged with release notes on the GitHub Releases page. v1.0.0 closed
the feature work of the v0.x releases; the project is now in maintenance, and each v1.0.x
release brings upstream updates or a bug fix. Every release is developed on its own branch,
verified with a full build and an on-device trial, then squash-merged. [RELEASE.md](RELEASE.md)
documents the local preparation flow (`scripts/release-local.sh`: checks, build-only,
artifact validation), the checklist and how a maintenance release runs.

## Development Notes

Here we describe how the project was built and configured so that you may have greater success to build your own deployed server image.

### VSCode Remote SSH

This repository is intended to be hosted on the target hardware for the resulting image - a Raspberry Pi 5 single-board computer. Experience has shown that running WSL, Windows Subsystem Linux, does not allow running various root file system creation tools. Security measures are likely due to nested-hosting and virtualization risk vectors. You may read and trial these steps on any machine but they are only proven to work on a Raspberry Pi 5 host accessed via SSH through VSCode.

1. Go to VSCode extensions
2. Install **Remote Development Extension**
   1. ms-vscode-remote.vscode-remote-extensionpack
3. Go to the Raspberry Pi machine
   1. Execute `sudo raspi-config`
   2. Select Interface Options > SSH
   3. Enable SSH Server
4. Go to VSCode
   1. CTL-SHIFT-P for Extension action
   2. Remote-SSH: Connect Current Window to Host
   3. Configure new host, use `username@ip.address` (<localadmin@192.xx.xx.xx>)
   4. Connect and authenticate using username password
5. Clone and manage repository on remote host

Verify connectivity to the remote SSH host. You may also execute these steps directly on the host in the Debian desktop on the Raspberry Pi.

### Working with the Submodules

```bash
# .gitmodules
[submodule "rpi-image-gen"]
 path = rpi-image-gen
 url = https://github.com/raspberrypi/rpi-image-gen
[submodule "vendors/pi-hole"]
 path = vendors/pi-hole
 url = https://github.com/pi-hole/pi-hole.git
[submodule "vendors/unbound"]
 path = vendors/unbound
 url = https://github.com/NLnetLabs/unbound.git
```

Change the URL to match your fork repository or keep main rpi-image-gen repository.

#### Option A: RPI-IMAGE-GEN Submodule

The rpi-image-gen repository is its own source of truth. Any modifications or changes to the repository are bound by the maintainer(s). To respect and honor this to allow variations that can be easily contributed back to the maintainers, a targeted or forked repository configuration can be used private use.

1. Using Github credentials, fork the rpi-image-gen repository
   1. This allows for localized changes with ability to inherit upstream changes; don't forget to update your fork!
2. In your local repository add the forked repository as a submodule
   1. The local repository is created as private.
   2. The forked repository is public.
   3. The submodule treats the rpi-image-gen tool and software as an external dependency.

```bash
# Delete the current submodule setup and configuration
# rm -Rf .gitsubmodules rpi-image-gen

# Add a submodule
# git submodule add <remote_url> <destination_folder>

# Add the "rpi-image-gen" forked repository as a submodule in the project root folder
git submodule add https://github.com/your-github-id/rpi-image-gen.git rpi-image-gen
```

#### Initializing and Updating Submodules

When you clone a repository that contains submodules, the submodule directories will be present but empty. To initialize and update the submodules, run:

```bash
git submodule init
git submodule update
```

Alternatively, use the `--recurse-submodules` option with `git clone` to initialize and update the submodules during cloning:

```bash
git clone --recurse-submodules <repository_url>
```

To update an existing submodule to the latest commit from the remote repository:

```bash
git submodule update --remote --merge
```

### Build Alternatives

You could use Docker/Podman to build images, but you would still need to convert or export the image and burn it to an SD card for the Pi. This guide uses direct image creation and SD write for simplicity and reproducibility.

### V2 RPI-IMAGE-GEN CLI

Current output of the pinned submodule (v2.10.0); `rpi-image-gen <cmd> -h` gives
command-specific help, and `rpi-image-gen docs` serves the full project documentation
locally:

```text
Supported commands:
  help                Show this help message
  build    [options]    Filesystem and image construction
  clean    [options]    Clean work tree
  layer    [options]    Layer operations (delegated)
  metadata [options]    Layer metadata operations (delegated)
  config   [options]    Config file operations (delegated)
  docs     [port]       Serve project documentation on http://<host>:<port> (default 3142)
```

```text
Usage
  rpi-image-gen build [options] [-- key=value ...]

Options:
  [-c <config>]    Path to config file.
  [-S <src dir>]   Directory holding custom sources of config, profile, image
                   layout and layers.
  [-B <build dir>] Use this as the root directory for generation and build.
                   Sets IGconf_sys_workroot.
  [-I]             Interactive. Prompt at different stages.

  Developer Options
  [-f]             setup, build filesystem, skip image generation.
  [-i]             setup, skip building filesystem, generate image(s).

  Variable Overrides:
    Use -- to separate options from overrides.
    Any number of key=value pairs can be provided.
    Use single quotes to enable variable expansion.
```
