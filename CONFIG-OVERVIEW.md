# DNS Infrastructure Configuration Overview

This configuration implements a comprehensive DNS infrastructure for local network management.

## Architecture Components

### DNS Resolution Chain

1. **Client Request** → **Pi-hole (port 53)** → **Unbound (port 5335)** → **root, TLD and
   authoritative servers**. Unbound resolves each name itself; no public DNS service is
   asked on the way
2. **Local/mDNS** → **Avahi**: the appliance's `.local` name and one published service; glibc
   `.local` lookups via `mdns4_minimal` (systemd-resolved has `MulticastDNS=no`). The reflector
   is configured but inert on a single IPv4-only interface — every option is explained in
   [AVAHI.md](AVAHI.md)
3. **LAN time** → **FTL NTP (port 123)**, advertised to clients via DHCP option 42
4. **Appliance clock** ← **systemd-timesyncd** ← Debian NTP pool / time.google.com, then Google
   IP literals in the same `NTP=` list when the names cannot be resolved (boot, resolver outage)
5. **Appliance's own lookups** (apt, gravity downloads, NTP names) → glibc classic resolver via
   `/etc/resolv.conf` → **Pi-hole (127.0.0.1)** first; the two fallback resolvers
   (`NETWORK_DNS1/2`) are asked only after a SERVFAIL, REFUSED or timeout from Pi-hole

### Service Ports

- Pi-hole FTL: 53 (DNS), 443 (web interface over HTTPS, the address the guides use) and 80
  (the same interface over plain HTTP), 67/udp (DHCP), 123/udp (NTP LAN time service)
- stunnel: 853 (DNS over TLS), only with `DOT_TERMINATOR=y`
- Unbound: 5335 (Recursive DNS)
- Avahi: 5353 (mDNS), plus four random-port UDP sockets held by the reflector and wide-area
  settings ([AVAHI.md](AVAHI.md#sockets-avahi-holds))
- SSH: 22 (bound to the static LAN IP only)

### Key Features

- **Ad/Tracker Blocking**: Pi-hole filters malicious domains
- **Privacy**: Unbound provides recursive DNS resolution
- **Performance**: Optimized caching and minimal latency
- **Outage Resilience**: serve-expired keeps answers flowing from stale cache when the WAN is down
- **Local Discovery**: Avahi enables .local domain resolution
- **Wired-only Slimming**: Wi-Fi/Bluetooth disabled in firmware, wireless modules blacklisted, iwd removed

## Network Configuration

### Static IP Setup

```text
Interface: eth0
IP: 192.168.0.53/24
Gateway: 192.168.0.1
DNS: 127.0.0.1 (local), 8.8.8.8, 9.9.9.9 (fallback)
```

### IPv6 Local Addresses (optional)

By default the appliance has no IPv6 address on `eth0` (`LinkLocalAddressing=no`, Router
Advertisements ignored), and every LAN device uses its IPv4 address for DNS.

`NETWORK_IPV6_LOCAL_PREFIX` in `.env` (a unique local /64, empty by default) gives LAN devices
private IPv6 addresses for traffic inside the house, without changing DNS or the internet path.
It flows as `ke.ipv6_local_prefix` → `IGconf_ke_ipv6_local_prefix`, and `ke-netcfg` adds
systemd-networkd Router Advertisements to `01-eth0.network`:

- `[IPv6Prefix]`: the prefix, on-link and autoconfigured, preferred 30 minutes and valid one
  hour, so devices drop the addresses within an hour after the announcements stop.
  `Assign=no`: the appliance takes no address in it.
- `[IPv6SendRA]`: router lifetime 0, so devices get no IPv6 default route and keep reaching the
  internet over IPv4. No M or O flag (no DHCPv6). `EmitDNS=no` and `EmitDomains=no`: both
  default to yes and would otherwise fall back to an uplink's servers, so no IPv6 DNS server is
  announced and devices keep the IPv4 DNS address that DHCP hands out.
- `[Network]`: `LinkLocalAddressing=ipv6` (announcements are sent from the link-local address),
  `IPv6AcceptRA=no` (the gateway's own announcements stay ignored) and `IPv6Forwarding=no`
  (sending announcements would otherwise switch IPv6 forwarding on for the link).

The build stops on a value that is not a unique local /64 (`fd` plus a 40-bit global ID and a
subnet ID). Make a random prefix once, as RFC 4193 asks, and keep it so device addresses stay
the same across reflashes:

```bash
printf 'fd%02x:%02x%02x:%02x%02x:1::/64\n' $(od -An -N5 -tu1 /dev/urandom)
```

With the link-local address up, the services that already listen on every IPv6 address answer
on it too: DNS (53), DoT (853, with `DOT_TERMINATOR=y`), NTP (123) and mDNS (5353). Nothing
announces that address to devices. SSH (`AddressFamily inet`) and the admin web server
(`webserver.port = "80,443s"`) stay IPv4-only. Avahi's IPv6 side becomes active, so paired devices
can use local IPv6 links, and `ke-avhicfg` writes `reflect-ipv=no` so the reflector does not copy
mDNS between IPv4 and IPv6 on the one LAN link (see `AVAHI.md`).

This does not cover an ISP that delegates a real IPv6 prefix to the gateway. The gateway would
then announce its own prefix as a router and, most likely, its own IPv6 DNS servers, and devices
could send lookups there instead of to the appliance.

### Time Service (NTP)

- FTL serves NTP to the LAN (`ntp.ipv4`/`ntp.ipv6` active on port 123).
- `ntp.sync.active = false`: FTL never steers the system clock — systemd-timesyncd
  solely disciplines it (two NTP clients steering one clock oscillate).
- FTL advertises the appliance as the LAN time server via DHCP option 42
  automatically — native behavior whenever its NTP server and DHCP are both
  active (no manual `dnsmasq_lines` entry; one would be ignored as a
  duplicate). Caveat: Windows ignores option 42 by default; DHCP-respecting
  clients (Linux, Apple, IoT) pick it up as their leases renew.
- timesyncd drop-in `SaveIntervalSec=600` reduces clock-file writes ~10× (wear
  cadence; the Pi 5's real RTC covers boot-time plausibility).
- Known trade-off (accepted): with `ntp.sync` off, FTL serves time at
  stratum 0 — SNTP/IoT clients accept it, but strict NTP clients (chrony,
  ntpd) reject stratum 0 and fall back to their configured servers.

### Security Considerations

- SSH restricted to local network only (ListenAddress bound to the static LAN IP)
- SSH accepts both password and public-key authentication; key-only mode (`AuthenticationMethods publickey`) is present but commented in the policy pending debugging of remote-login issues — see "SSH Debugging Quick Reference" below
- Unbound is source-built (1.26.x, hardened compile flags) and protected by local dpkg diversions so package upgrades cannot overwrite it
- TCP Fast Open server support compiled into Unbound (opt-in `UNBOUND_ENABLE_TFO_SERVER` in `.env`); with `net.ipv4.tcp_fastopen = 3` the DNS-over-TCP fallback path accepts query-in-SYN — verified end-to-end via the kernel's `TCPFastOpenPassive` counter
- Kernel module blacklist (`/etc/modprobe.d/ke-appliance-blacklist.conf`): Wi-Fi, camera, and unused buses disabled; display stack, fan control, power button, and under-voltage monitoring deliberately kept
- IPv6 off on the LAN link by default; `NETWORK_IPV6_LOCAL_PREFIX` adds local IPv6 addresses for
  devices only (no IPv6 route out, no IPv6 DNS server announced; see IPv6 Local Addresses)
- DNS-over-HTTPS/DNS-over-TLS not used; recursive resolution handled by local Unbound
- DNSSEC: Unbound validates (bogus answers SERVFAIL); FTL forwards the validated AD bit to clients via `proxy-dnssec` (safe: the only upstream is our own validating Unbound on loopback)
- Rate limiting enabled for Avahi

### DHCP Authority

- DHCP is served by Pi-hole (`etc/pihole/pihole.toml`, `[dhcp] active = true`).
- Lease time is 2 days (renewals begin at ~24 h).
- DHCP option 42 advertises this appliance's NTP service to clients.
- Router DHCP should be disabled during cutover to avoid lease and resolver conflicts.
- Do not run router DHCP and Pi-hole DHCP at the same time.

## Caching and Timing Architecture

Two cache layers sit in front of the internet, each with a distinct job:

- **FTL (client-facing)**: 10,000-entry cache with `optimizer = 3600` —
  answers expired-by-≤1h entries *instantly* while revalidating in the
  background (latency stale-serving).
- **Unbound (resolver)**: 16 MB msg/rrset caches (single-slab, matching
  `num-threads: 1`), `prefetch` + `prefetch-key`, and `serve-expired` with a
  1800 ms client-timeout — if recursion exceeds 1.8 s (slow or dead WAN),
  answer from stale cache instead; `serve-expired-ttl-reset` keeps answers
  flowing through outages longer than a day (resilience stale-serving).

### TTL Ladder

| Rung | Setting | Value |
| --- | --- | --- |
| TTL floor | unbound `cache-min-ttl` | 60 s |
| Blocked-answer TTL | FTL `blockTTL` | 180 s |
| Instant-stale window | FTL `optimizer` | 3600 s |
| TTL cap / stale reservoir | `cache-max-ttl` / `serve-expired-ttl` | 86400 s |

Each rung divides the next cleanly (60 → 180 → 3600 → 86400), so refresh
events align rather than beat against each other.

### Timeout Nesting

`376 ms` upstream probe budget < `1800 ms` stale fallback < `~5 s` client
stub retry < `~10 s` FTL forward-slot expiry — every inner layer resolves or
falls back before the outer layer retries, so a slow upstream produces one
answer path, not competing ones.

TCP reuse rung: unbound holds idle client TCP connections for `120 s`
(`tcp-idle-timeout`, raised from 30 s) so FTL's keepalive-unaware socket
reuse rarely races an idle close. The timeout also shrinks under load:
unbound sets it per connection when it accepts it, and once more than
50 % / 65 % / 80 % of `incoming-num-tcp` is in use (counting the new
connection) it cuts it to 1 % / 0.2 % / 0 (200 ms floor). That timer keeps
running while the connection's query is being resolved, so a cache miss
slower than it is dropped unanswered. FTL retries once on a fresh
connection, which gets the same short timeout; when that fails too, FTL logs
"TCP connection failed ... prematurely closed" (CONNECTION_ERROR) and the
client receives REFUSED with EDE 23 ("Network Error"). With unbound's
default of 10 buffers this started at the 6th concurrent FTL connection: up
to 78 errors and 29 such REFUSED answers a day on the appliance.
Raising `UNBOUND_INCOMING_NUM_TCP` (see Other Build Toggles) moves the point
to N/2 + 1: none were seen at 40 in the days measured, and the appliance now
runs 64. `FTL_MAX_TCP_CONNECTIONS` (32 here) caps FTL's TCP workers (one
unbound connection each) at that half, so the shortening never starts and
extra clients wait in FTL's 32-entry listen backlog instead. A connection
beyond the last buffer is not refused by unbound either: it waits in
unbound's 256-entry backlog.

DoT session rung: FTL ends every TCP worker 300 s after it starts
(`CHILD_LIFETIME` in its dnsmasq), and stunnel by default keeps an idle
session for 12 hours, so a phone that never closes its DoT session held a
worker until that 300 s kill. `DOT_IDLE_TIMEOUT=30` (see Other Build Toggles)
lets stunnel reset a session after 30 s without traffic, which frees the
worker; the phone reconnects on its next lookup.

### Cache Metrics: Why Unbound Reports Recursions, Not a Hit Ratio

The Unbound-layer hit ratio is structurally near zero (observed 0.4 % over
three weeks) and says nothing about health: FTL fronts Unbound, answers
60–85 % of client queries from its own cache and serves stale answers for
`dns.cache.optimizer` seconds while refreshing, so Unbound only ever sees
names that have already expired in both caches. The health check therefore
reports Unbound's *recursion rate* next to FTL's 24 h cached/forwarded split:
recursions per day summed from the last 24 hourly `server stats` blocks in the
journal. (Unbound's live counters cannot give that rate: `ke-observability.conf`
sets `statistics-interval: 3600` with `statistics-cumulative: no`, so Unbound
resets them after every hourly block and `stats_noreset` covers only the time
since the last one.) The number that reflects user experience
is FTL's cached/(cached+forwarded) ratio; Unbound's recursions/day should
sit in the same order as FTL's forwarded count (somewhat higher, since
Unbound also absorbs FTL's stale-refresh and retry traffic). A sudden jump in
recursions/day with a flat FTL forwarded count points at FTL's cache, not at
Unbound.

### Write-Cadence Ladder

`5 s` dirty flusher | `30 s` dirty-expire = `30 s` ext4 commit | `600 s` FTL
`DBinterval` = `600 s` timesyncd `SaveIntervalSec` — storage writes coalesce
onto shared boundaries instead of scattering.

## Deliberate Platform Decisions

These are design choices, not omissions; revisit them only with measurements.

- **`mitigations=off` on the kernel command line.** CPU side-channel mitigations are
  disabled for throughput on a single-purpose, LAN-only resolver that runs no untrusted
  code and serves no untrusted clients. The trade: local code execution could exploit
  speculative side channels — acceptable on this appliance, wrong on a multi-user host.
  Lives in `layer/ke-03-knlcfg.d/for/linux-base/cmdline.d/60-ke-appliance`.
- **No swap, deliberately.** 8 GB RAM against a ~400 MB peak working set; the only path to
  memory exhaustion is a software leak. Without swap the OOM killer ends the leaking
  process in moments and systemd restarts it (FTL, unbound and avahi all carry
  Restart=on-failure) — a logged blip. With SD-backed swap the same leak would thrash the
  card for hours, stalling every DNS answer on the LAN, before failing anyway. The shipped
  `vm.swappiness` sysctl is dormant unless swap is ever added.
- **One clock owner.** systemd-timesyncd disciplines the system clock (server names followed
  by IP literals in the same `NTP=` list of `etc/systemd/timesyncd.conf.d/ke-timesync.conf`:
  timesyncd steps on to a literal when the names cannot be resolved, so time sync neither
  waits for the local resolver at boot nor stalls during a resolver outage; `FallbackNTP=`
  only applies when `NTP=` is empty). FTL's own NTP client is off (`ntp.sync.active = false` in
  pihole.toml); FTL still *serves* NTP to the LAN from the system clock. Two active NTP
  clients would fight over the clock.
- **Query history is kept 91 days** (`database.maxDBdays`, the FTL default) as a deliberate
  choice: enough depth to reconcile an intrusion or unknown-traffic question months later,
  accepted over the smaller privacy/write footprint of a short window.
- **Bootloader changes are manual.** EEPROM updates and the hardening preset
  (`eeprom-update.sh --harden`: SD-only boot order, power-off on halt) are operator
  actions that show their diff and ask; nothing writes the EEPROM silently.
- **SD write rate is measured and accepted** (week-long attribution study, Nov 2026):
  ~687 MiB/day ≈ 0.25 TB/yr — a steady ~410 MiB/day floor (journald > FTL > stunnel
  direct writes plus their writeback and ext4 journal overhead) plus APT's twice-daily
  list refreshes (100–340 MiB each) and the weekly gravity rebuild. No tuning ships:
  the refresh cadence is what keeps unattended security upgrades current, query
  retention stays at 91 days, and the write load is an endurance non-issue.

## Scheduled Maintenance

| Timer | Schedule | Purpose |
| --- | --- | --- |
| `dns-health-check.timer` | 2 min after boot, then every 23 h (rotating hour) | Full stack health + observability snapshot |
| `net-snapshot.timer` | 5 min after boot, then hourly | Kernel network counters (`nstat`) + socket summary/listeners (`ss`) to `/var/log/net-snapshot.log`; one `snapshot …` record per run in journald. With `NET_RA_WATCH=y` each run also asks which devices announce themselves as IPv6 routers (`ra-watch.py`) |
| `power-report.timer` | 5 min after boot, then hourly | Throttle flags, PMIC rail power, temperatures, energy forecast to `/var/log/power-report.log`; one `trend …` record per run in journald |
| `ke-maintenance.timer` | monthly, 1st 03:40 (+ random ≤20 min) | Read-only device maintenance: full-card read scrub, SQLite `quick_check` on the Pi-hole databases, `journalctl --verify`, Teleporter config backup (keep 6) to `/var/lib/ke-maintenance`; one `maintenance …` record per run in journald |
| `pihole-gravity.timer` | Sun 03:00 + up to 90 min jitter, `Persistent=true` | Weekly blocklist refresh; always finishes before a scheduled 05:10 reboot (a run cut by a reboot is not retried that week, since the trigger already happened) |
| `pihole-logflush.timer` | Daily 00:10 + 30 min jitter | Rotates the Pi-hole logs with `logrotate /etc/logrotate.d/pihole` (no `--force`), sharing logrotate's state with `logrotate.timer` |
| `logrotate.timer` (Debian) | Daily 00:00 + up to 1 h | Runs every `/etc/logrotate.d/*`, which since Pi-hole v6.6 includes `pihole`; whichever of the two timers fires first rotates, the other sees today's date and skips |
| `ke-scheduled-reboot.timer` | Not on a new card: set up or removed with `schedule-reboot.sh`. Then 05:10 at the cadence chosen, weekly (Sunday) to yearly; bi-weekly fires every Sunday and reboots in even ISO weeks only. `Persistent=false` | Proving reboot that also activates pending kernel/library updates; one `ke-scheduled-reboot` journal line per run (reboot, or skip in an odd bi-weekly week) |

The two Pi-hole timers were added after a build whose unattended installer
left no working `/etc/cron.d/pihole` (12 days of runtime with zero cron
activity — stale blocklists and an unbounded query log). Each job now has one
scheduler: the first-boot script strips the installer's gravity and
nightly-flush lines from `/etc/cron.d/pihole`, which keeps only
`pihole updatechecker` (daily and `@reboot`); if the installer left no cron
file at all, first boot writes the `@reboot` logrotate and updatechecker
entries itself, on logrotate's default state file. The other cron entries
(`e2scrub_all`, `cron.daily/apt-compat|dpkg|logrotate`) are no-ops under
systemd, and `cron.hourly` is empty.

```bash
# Inspect all maintenance and monitoring timers
systemctl list-timers 'pihole-*' 'dns-*' 'net-snapshot*' 'power-report*' 'ke-*' 'logrotate*'
```

## Maintenance Commands

### Service Management

```bash
# Check all DNS services
systemctl status pihole-FTL unbound avahi-daemon systemd-resolved

# Restart DNS stack
systemctl restart systemd-resolved unbound pihole-FTL

# Check DNS resolution
dig @127.0.0.1 google.com

# Check periodic health-check status
systemctl status dns-health-check.timer dns-health-check.service
journalctl -u dns-health-check.service -n 100 --no-pager

# Certificates/keys across all loaders (pihole 443, stunnel 853, unbound anchor +
# control certs): served-vs-file fingerprints, expiry, DNSSEC live check. Also the
# enterprise-certificate integration map (see the script header).
sudo verify-certs.sh

# Scheduled reboots: show the full cron+timer schedule, then set weekly..yearly
# cadence (or remove); confirms before writing ke-scheduled-reboot.timer (05:10).
# Dry run, no root: print the units a cadence would install (1-6 or weekly..yearly)
sudo schedule-reboot.sh
schedule-reboot.sh --print biweekly

# Bootloader EEPROM: installed vs the channel's latest (the boot-time service applies
# critical minimums only); stage an update deliberately, then reboot to flash
eeprom-update.sh
sudo eeprom-update.sh --apply
```

### Pi-hole Management

```bash
# Update blocklists
pihole -g

# Check query log
pihole tail

# Flush network tables
pihole networkflush
```

### Unbound Management

```bash
# Check configuration
unbound-checkconf

# Monitor statistics
unbound-control stats_noreset

# Flush cache
unbound-control reload
```

### Performance Observability

```bash
# Verify kernel network buffers expected by DNS stack
sysctl net.core.rmem_max net.core.wmem_max net.core.netdev_max_backlog

# Review Unbound cache behavior (hits/misses plus stale-serves and prefetches)
unbound-control stats_noreset | grep -E 'total\.num\.cachehits|total\.num\.cachemiss|total\.num\.expired|total\.num\.prefetch'

# Check CPU governor state (expected: schedutil, set via the kernel command-line drop-in layer/ke-03-knlcfg.d/for/linux-base/cmdline.d/60-ke-appliance)
grep -H . /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null
```

The daily health check logs all of this automatically: unbound recursions
per day with prefetch and expired-served counts, unbound version + dpkg diversion
count, gravity blocklist age, FTL 24 h cached/forwarded split with the
client-perceived cache ratio, NTP sync state + port-123 listener, and SoC
throttle state.

## Troubleshooting

### SSH Debugging Quick Reference

For validating remote login when testing a freshly flashed host:

```bash
# Effective server config as sshd actually resolved it (drop-ins included)
sudo sshd -T | grep -Ei 'addressfamily|listenaddress|permitrootlogin|passwordauthentication|pubkeyauthentication|authenticationmethods|kbdinteractive'
sudo sshd -T | grep -Ei '^(kexalgorithms|ciphers|macs) '

# Key exchange a client actually negotiated (OpenSSH 10: mlkem768x25519-sha256;
# upstream OpenSSH 9.x: sntrup761x25519-sha512 in one of its two spellings; Windows'
# bundled OpenSSH_for_Windows 9.5 has no PQ hybrid and settles on curve25519-sha256)
ssh -vv <user>@<appliance> true 2>&1 | grep 'kex: algorithm'

# Validate config syntax before restarting sshd
sudo sshd -t

# Confirm sshd is listening on the expected (static) address only
ss -tlnp | grep ':22'

# Watch auth attempts server-side while a client connects
sudo journalctl -u ssh -f

# Client side: verbose handshake shows which auth methods are offered/tried
ssh -vv localadmin@192.168.0.53
```

Notes:

- `ListenAddress` binds only the static LAN IP, and `ssh.service` waits for
  `network-online.target` — if the address is wrong or the link is down, sshd
  will be unreachable or fail to bind. Check `systemctl status ssh` and the
  journal first.
- Key logins require correct permissions on the target: `~/.ssh` 700,
  `~/.ssh/authorized_keys` 600, home directory not group-writable.
- The build injects the build user's `id_ed25519.pub` into `authorized_keys`
  via `SSH_PUBKEY_USER1`; verify with `cat ~/.ssh/authorized_keys` on the host.
- When re-testing key-only mode, uncomment `PubkeyAuthentication yes` and
  `AuthenticationMethods publickey` in
  `etc/ssh/sshd_config.d/local_network_only.conf` — and update the matching
  assertions in `scripts/pre-release-check.sh`, which pins the current
  commented state.

### Common Issues

1. **DNS not resolving**: Check service status and port conflicts
2. **Slow resolution**: Unbound asks the root, TLD and authoritative servers itself, so there is no upstream server to check. Look at the health check's recursion and cache lines, and at `gw_up=` and `upstream_ok=` in the hourly `snapshot` record for the path out
3. **Local domains not working**: Check Avahi configuration and mDNS setup
4. **Pi-hole not blocking**: Update blocklists and check configuration
5. **Intermittent client connectivity**: Ensure only one DHCP server is active (Pi-hole OR router)
6. **Blocklists stale**: Check `systemctl status pihole-gravity.timer` and the health check's gravity-age line
7. **Clients using vendor time servers**: DHCP option 42 applies at lease renewal (up to ~24 h); Windows ignores it by default and needs manual configuration

### Log Locations

- Pi-hole (v6): `/var/log/pihole/pihole.log` (daily, 5 kept) and `/var/log/pihole/FTL.log` + `webserver.log` (weekly, 3 kept), all by `/etc/logrotate.d/pihole`, run by `pihole-logflush.timer` and Debian's `logrotate.timer` on one shared state so each rotation happens once. The files are 0640 `pihole`; FTL's recent log is also served by the admin API (`/api/logs/ftl`), whose buffer restarts whenever FTL restarts its resolver
- Health check: `/var/log/dns-health.log` — self-rotates at 256 KiB, one previous generation kept (~512 KiB ceiling); journald holds the primary copy (`journalctl -u dns-health-check`)
- Network snapshot: `/var/log/net-snapshot.log` — the full hourly `nstat`/`ss` dump, self-rotates at 2 MiB (about two weeks) with one previous generation; journald carries only the one-line `snapshot ts=… udp_in=… tcp_retrans=…` record per run (since v0.3.6 the record ends `gw_up=… upstream_ok=…`: 1/0 reachability of the default gateway and 1.1.1.1, or 9.9.9.9 when 1.1.1.1 is silent; up to three pings each and the first reply counts, so a WAN outage is a row of zeros in hourly history) (`journalctl -u net-snapshot`), absolute counters since boot, so two records give the load or loss in between; with `NET_RA_WATCH=y` (or the line `RA_WATCH=1` in `/etc/default/net-snapshot`) each run also sends one Router Solicitation through `ra-watch.py`, lists the IPv6 routers that answer in this file (`ra sender=…` lines: router lifetime, prefixes, DNS servers) and ends the record with the counts `ra_src= ra_def= ra_dns=`
- DoT connections: `/var/log/stunnel-dot.log` (owner stunnel4, group adm, rotated weekly
  keep-4) — per-connection accept/close lines, the only per-client attribution for
  encrypted DNS since FTL sees tunneled queries as 127.0.0.1; journald carries service
  lifecycle only. The collector packages it and reports adoption per client
- Maintenance: `/var/log/ke-maintenance.log` — the monthly bundle report; journald carries one `maintenance ts=… scrub_err=… db_gravity=…` record per run. Journald itself is bounded by `etc/systemd/journald.conf.d/ke-journald.conf`: 14-month retention, weekly sealed files, 3 GB cap, 15-min write batching
- Power report: `/var/log/power-report.log` — the full hourly report, self-rotates at 2 MiB (about a month) with one previous generation; journald carries only the one-line `trend ts=… rail_w=… est_w=… fan_state=… fan_rpm=…` record per run (fan fields since v0.3.5; the collector summarizes duty as "fan on N/M") (`journalctl -u power-report`). Weekly average: see the awk one-liner in the script header
- Unbound: `journalctl -u unbound` (file logging disabled: `verbosity: 0`, no `logfile` configured)
- Avahi: `journalctl -u avahi-daemon`
- systemd-resolved: `journalctl -u systemd-resolved`

### Adlist Export and Import

`sudo ~/scripts/export-adlist.sh` writes the current adlists to
`~/pihole-adlist-backups/adlists-<stamp>.csv` (the same CSV format the first-boot import
uses) and prints what changed since the previous export; `--diff` compares any two exports,
`--list` shows them. `import-adlist.sh [FILE]` is a dry run of what a CSV would add;
`sudo import-adlist.sh FILE --apply [--gravity]` adds the missing lists (existing ones are
never touched), after taking an export of the current state. Keep an export per release to
compare list sets, or to rebuild the lists if the appliance is lost. `sudo export-adlist.sh
--domains` writes the realized block list instead, every domain gravity imported from those
lists (`gravity-domains-<stamp>.txt`, one per line, about a million lines), with per-list
counts; `--domains-diff` shows which domains appeared or vanished between two such exports.

### Regex Deny Entries and the WPAD Toggle

`PIHOLE_REGEX_DENY` in `.env` (semicolon-separated, empty by default) flows through
`config/ke-net-screen.yaml` as `ke.pihole_regex_deny` → `IGconf_ke_pihole_regex_deny`, declared
in `layer/ke-00-layer.yaml` and consumed by `ke-piholecfg`, which stages the patterns and imports
them into gravity.db as regex deny entries on first boot. The recommended value `^wpad\.` keeps
Windows Web Proxy Auto-Discovery lookups on the LAN and, because Pi-hole answers them, also stops
the client's LLMNR fallback. On the appliance `~/scripts/wpad-block.sh` shows the state and
`sudo wpad-block.sh --on|--off` toggles the entry; every change is preceded by a backup of the
domain lists in `~/pihole-backups/`, and `--restore` puts a backup back.

### Exact Allow Entries

`PIHOLE_EXACT_ALLOW` in `.env` (semicolon-separated domains, empty by default) follows the same
path as `ke.pihole_exact_allow` → `IGconf_ke_pihole_exact_allow`. `ke-piholecfg` stages one domain
per line in `/usr/local/src/pihole/exact_allow.txt` (the build stops if an entry contains anything
but letters, digits, `-`, `_` and `.`), and `import_exact_allow.py` adds each as an exact allow
entry on first boot, after the adlists and before the first gravity run. An exact allow entry
overrides every blocklist and regex deny for that one name, which is the fix when an adlist starts
listing a domain the household needs (on 2026-12-06 a DoH-server list began listing `github.com`):
the list keeps blocking everything else. Entries added later in the admin UI are not affected.

### Other Build Toggles

`KE_HOME_GUIDE` (y/n, default **y**, the one toggle that defaults on) installs the home
guide from `layer/ke-30-guide.yaml`: `home/guide/render-home-guide.sh` renders
`/usr/local/share/ke-net-screen/ke-net-screen-home-README.txt` (linked as
`~/ke-net-screen-home-README.txt`) and `image-info` from this build's values, and the layer
installs `ke-menu`, its groups map and `/etc/update-motd.d/95-ke-net-screen`. The build fails
if a placeholder stays unrendered. n installs none of them.

`UNBOUND_EXTRA_HARDENING` (y/n, default n) adds `-D_FORTIFY_SOURCE=3` and
`-fstack-clash-protection` to the Unbound source build after a toolchain probe; the build
refuses to continue if the toolchain cannot honor it. `DOT_TERMINATOR` (y/n, default n)
installs a stunnel DNS-over-TLS listener on 853 in front of FTL using FTL's self-generated
certificate; first boot enables it once the certificate exists, and a path unit restarts the
listener whenever FTL rotates the certificate (~47-day validity). `DOT_TLS_HARDENING` (y/n,
default n; only with `DOT_TERMINATOR=y`) names the ML-KEM-768 + X25519 post-quantum hybrid
first in stunnel's key-exchange list (stunnel's own default has no ML-KEM and replaces
OpenSSL's PQ-first default) and limits TLS 1.2 to AEAD suites (AES-GCM, ChaCha20-Poly1305:
no CBC, no SHA-1 MAC). TLS 1.3 is unchanged and TLS 1.2 stays available for older clients;
read the negotiated version and group per connection with `debug = info` in
`/etc/stunnel/dot.conf`. `DOT_IDLE_TIMEOUT` (0 or 5-3600 seconds, default 0 = stunnel's
own timeouts; only with `DOT_TERMINATOR=y`) appends `TIMEOUTidle = N` and
`TIMEOUTclose = 2` to the `[dns-over-tls]` section (see the DoT session rung above).
`UNBOUND_INCOMING_NUM_TCP` (default 10 = Unbound's own) writes
`etc/unbound/unbound.conf.d/ke-incoming-tcp.conf` when it is not 10 (see the TCP reuse
rung above for why it matters), and `UNBOUND_OUTGOING_RANGE` (default 960 = Unbound's own)
writes `ke-outgoing-range.conf` when it is not 960. This Unbound uses its built-in event
loop with 1,024 descriptors, so the build refuses any pair where
`incoming-num-tcp + outgoing-range + 24` exceeds 1,024, or where `outgoing-range` is below
600 (it must stay above the 512 queries per thread). `outgoing-range` is how many outbound
UDP queries can be open at once, not the source-port pool: each query still uses a random
port from the whole permitted range. `FTL_MAX_TCP_CONNECTIONS` (an integer, default 60 = FTL's own)
adds `max-tcp-connections=N` as the first entry of `misc.dnsmasq_lines` in both
`pihole.toml` copies when it is not 60. Any other value must be 1 to half of
`UNBOUND_INCOMING_NUM_TCP` (32 with 64), or the build refuses it (see the TCP reuse rung
above). `SYSCTL_HARDENING` (y/n,
default n) installs `60-net-observe.conf` (no ICMP redirects in or out, strict reverse-path
filter, martian logging) and `61-kernel-harden.conf` (`kptr_restrict`, `dmesg_restrict`;
`dmesg` then needs sudo) under `/etc/sysctl.d`. The first file also carries
`net.ipv4.conf.*.rp_filter = 1` and `net.ipv6.conf.*.accept_redirects = 0`: systemd's
`50-default.conf` sets every interface's rp_filter to loose (2), the kernel uses the higher of
"all" and the interface value, and IPv6 "default" never reaches an interface that already
exists, so without the patterns `eth0` stays loose and accepts IPv6 redirects (read
`/proc/sys/net/ipv4/conf/eth0/rp_filter`). `SYSCTL_NO_TIOCSTI`, `SYSCTL_NO_LDISC_AUTOLOAD`
and `SYSCTL_NO_IO_URING` (y/n, default n; independent of each other and of
`SYSCTL_HARDENING`) each install one file: `62-ke-no-tiocsti.conf`
(`dev.tty.legacy_tiocsti = 0`, no keystroke injection into another session's terminal),
`63-ke-no-ldisc-autoload.conf` (`dev.tty.ldisc_autoload = 0`, users cannot trigger
line-discipline module loads) and `64-ke-no-io-uring.conf` (`kernel.io_uring_disabled = 2`;
software that requires io_uring then fails). Each file's header gives its runtime rollback,
since removing a file and running `sysctl --system` does not reset a value.

### Collecting Logs for Review

From any LAN host with SSH access, `home/scripts/network/collect-appliance-logs.sh <appliance>`
pulls the current boot's journal, the Unbound cache dump and a `tar.gz` of the three monitor
logs plus a host-facts snapshot (card, sectors written, failed units, timers, versions, apt
history) into `private/inbox/`, then prints a one-screen review (failed units, health ⚠/✗,
under-voltage, SSH password logins, last health verdict, last `trend` and `snapshot`
records). `--since-last` makes the journal incremental for a weekly cron. The cache dump
needs root on the appliance: interactive runs prompt for your sudo password once; for
unattended runs an operator may grant exactly that one command with
`sudo enable-cache-dump.sh` on the appliance (deliberately a manual post-deploy opt-in,
never applied at build or first boot — the dump exposes the household's resolved-name
cache; a reflash removes the grant, so re-run the script after flashing). Everything else
is collected without it. Run as your normal user (not under `sudo`). On the appliance itself the script
works locally without SSH and writes to `~/appliance-logs/`. All monitoring pieces are
installed by `layer/ke-25-monitor.yaml`, which also puts the collector itself in
`/usr/local/bin` (`~/scripts/`) on the appliance.

## Backup and Recovery

### Backup Targets

- `/etc/pihole/`
- `/etc/unbound/`
- `/etc/avahi/`
- `/etc/systemd/resolved.conf.d/`
- `/etc/systemd/network/`
- `/etc/systemd/timesyncd.conf.d/`

### Manual Backup Command

```bash
sudo tar -czf /var/backups/ke-net-screen-config-$(date +%F).tgz \
 /etc/pihole /etc/unbound /etc/avahi /etc/systemd/resolved.conf.d \
 /etc/systemd/network /etc/systemd/timesyncd.conf.d
```

### Restore Command

```bash
sudo tar -xzf /var/backups/ke-net-screen-config-YYYY-MM-DD.tgz -C /
sudo systemctl restart systemd-resolved unbound pihole-FTL avahi-daemon
```

## Incident Response Quick Steps

1. Confirm DNS stack process state:

```bash
sudo systemctl status pihole-FTL unbound avahi-daemon systemd-resolved
```

1. Inspect health-check service output:

```bash
sudo journalctl -u dns-health-check.service -n 200 --no-pager
```

1. Validate resolver behavior:

```bash
dig @127.0.0.1 github.com
dig @127.0.0.1 pi-hole.net
```

1. If needed, restart the stack:

```bash
sudo systemctl restart systemd-resolved unbound pihole-FTL avahi-daemon
```
