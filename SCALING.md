# Scaling the Appliance

This appliance was built for one household: about 25 reserved devices, 10–15 of them
active at a time, on one /24 behind a consumer ISP gateway. This page explains where its
limits are, what happens as the number of client devices grows, and how the network around
it (the router, the Wi-Fi, the way the network is split into segments) decides how well DNS
works long before the box itself runs out of anything.

None of this is a recommendation to change the household build. Its ceilings sit well
above anything it has measured. The page is for anyone who runs the image on a bigger
network, or who wants to know what a single small resolver can and cannot carry.

A single-board computer is also a scale model of larger network equipment. Every limit
described here (descriptor budgets, worker counts, queue depths, one network port, one
storage device, one power supply) exists in a purpose-built DNS appliance or an enterprise
firewall too, only further out and usually hidden. The section
[From Single-Board Computers to Purpose-Built Devices](#from-single-board-computers-to-purpose-built-devices)
maps one onto the other, so a measurement taken on this box means something on bigger
gear, and the reverse.

The numbers come from this repository's configuration, the effective values on a running
appliance (`unbound-checkconf -o`, `/proc/sys`, `ss -ltn`), and the compile-time constants
in Pi-hole FTL v6.9 (`src/dnsmasq/config.h`). Measurements are from the live appliance in
November 2026.

## What One Box Carries Today

| Measure | Value | Source |
| --- | --- | --- |
| Household load | ~0.3 queries/s on average (3,502 queries in 3.2 h from 10 active clients, about 0.03 queries/s per device) | Pi-hole statistics, 2026-11-22 |
| Tested throughput | 1.35–1.4k queries/s from one load source with no knee found; a multi-source test that would find the real ceiling has not been run | Load test, November 2026 |
| Headroom | roughly 400× the household's average load | the two rows above |
| Recursion time (cache miss) | average 0.25–0.31 s, median ~0.27 s; most recursions take 0.13–0.52 s | Unbound hourly statistics |
| Answered without recursion | about half: Pi-hole's cache plus blocked answers; Unbound's own cache hit rate is only 2–7% because Pi-hole answers repeats first | Pi-hole and Unbound statistics |
| Unbound request list | lookups in progress inside Unbound at the busiest moment of each hour, not connections: typical peak ~20 (90th percentile 32), evening return bursts up to 93, each finishing in about 0.25 s; 512 per thread, never exceeded or jostled | Unbound hourly statistics, 2026-11-22 to 11-24 |
| Concurrent DoT connections | at most 3 phones at once, each keeping its session for 1–5 minutes (median about 1 minute); Unbound saw 0–2 TCP connections from Pi-hole at each hourly sample | stunnel log and hourly `ss` snapshots, 2026-11-22 to 11-24 |
| CPU | 0.08% busy since boot; load average 0.00 | `/proc/stat` |
| Memory | about 250 MiB used a few hours after boot, ~325 MiB after 2.5 days, of 8 GiB | `free -m`, November 2026 |
| Power | ~2.5 W estimated input | `power-report.sh` |

The box is not the bottleneck at household scale, and it would not be at ten times that
scale either. What changes first as a network grows is the **shape** of the traffic
(more concurrent TCP and DoT connections, more clients behind one address, bigger
reconnection storms), not the query rate.

## Sizing Memory: 512 MB to 1 GB

The appliance needs far less memory than the 8 GB board it runs on. **Plan on 512 MB as
the floor for a household and 1 GB as the comfortable size.** More memory does not add DNS
capacity unless the caches are raised with it.

Where the memory goes on the reference appliance 61 hours after boot (325 MiB used in all):

| Part | Measured | How it grows |
| --- | --- | --- |
| Pi-hole FTL | 61 MB (42 MB three hours after boot) | Keeps the last 24 hours of queries in memory, roughly 1 KB per query: about 20–25 MB for this household's ~25,000 queries a day |
| Unbound | 29 MB (18 MB at start) | Fills toward its caches (16 MiB of messages and 16 MiB of records here); plan on about twice the configured cache sizes |
| stunnel (DoT) | 11 MB | A little per open DoT connection |
| Rest of the system (systemd services, kernel) | ~220 MB | Mostly fixed; somewhat smaller on a smaller board |
| Weekly blocklist rebuild, package upgrades | not measured | Temporary. The 1.3-million-domain blocklist database is 83 MB on disk, and the rebuild needs room beside the running services |

What that means by board size:

- **512 MB** (a Pi Zero 2 W, for example): a household. The steady state fits; the tight
  moment is the weekly blocklist rebuild, so watch it after any change to the lists. Keep
  Unbound's caches at the shipped 16m/16m or lower (8m/16m). Do not add swap on an SD
  card: it trades memory pressure for card wear.
- **1 GB** (a Pi 3B+ or a 1 GB Pi 4): households and small offices up to about 100
  devices. This household asks about 1,600 queries per device per day, so 100 devices hold
  roughly 150 MB of query history in FTL, with room left for the rebuild and larger caches.
- **2 GB and more:** only when the caches grow for 250+ devices (see
  [Tuning Tips](#tuning-tips)) or when other services share the box.

## The Request Path and Its Limits

Every query passes through a chain of components, and each one has its own limit. Plain
DNS over UDP and DNS over TCP/TLS (DoT) take different paths through the same box:

```text
UDP clients ──► FTL :53 (UDP) ──► Unbound 127.0.0.1:5335 ──► internet
                150 outstanding     512 queries/thread         688 UDP sockets open
                forwards            1 thread                   at once (default 960),
                                                               10 TCP to authorities

DoT clients ──► stunnel :853 ──► FTL :53 (TCP) ──► Unbound :5335 (TCP) ──► internet
                TLS, backlog 4096   1 worker process  64 incoming TCP
                ~500 clients by fd  per connection,   buffers (default 10),
                limit; idle         at most 60, or    1,024-fd select() loop
                sessions closed     32 with the cap;
                after 30 s          ended after 300 s;
                                    backlog 32
```

| Rung | Limit | Where it is set | What happens at the limit |
| --- | --- | --- | --- |
| FTL forwards (UDP) | 150 outstanding queries to Unbound | `FTABSIZ` in FTL's dnsmasq; `dns-forward-max` | New cache misses are dropped and FTL logs "Maximum number of concurrent DNS queries reached (max: 150)"; clients retry after their timeout |
| FTL rate limit | 5,000 queries per 60 s **per client address** (Pi-hole's default is 1,000) | `dns.rateLimit` in `pihole.toml` | That client gets REFUSED until the interval ends |
| FTL TCP workers | 60 concurrent TCP connections (32 with `FTL_MAX_TCP_CONNECTIONS=32`), one forked process each, each holding one TCP connection to Unbound; a worker is ended 300 s after it starts (`CHILD_LIFETIME`) even if its client is idle; 32-entry listen backlog; at most 100 queries per connection | `MAX_PROCS`, `TCP_MAX_QUERIES` in FTL's dnsmasq; `max-tcp-connections` | New TCP connections wait in the backlog, and past 32 waiting connections the kernel drops them (`tcp_listen_overflow` in `net-snapshot.sh`) |
| FTL cache | 10,000 records | `dns.cache.size` | Older records are evicted; more queries go to Unbound |
| stunnel (DoT) | no connection cap; ~500 clients before the 1,024 soft descriptor limit (two descriptors per client); idle sessions kept 12 hours by default, 30 s with `DOT_IDLE_TIMEOUT=30` | systemd `LimitNOFILE` soft value; `TIMEOUTidle` | `accept` fails; the client's DoT connection is refused |
| Unbound incoming TCP | 10 by default, 64 on this appliance (`UNBOUND_INCOMING_NUM_TCP=64`) | `incoming-num-tcp` | Past **half** in use, each new connection gets a timeout of 1.2 s or less that keeps running while its query is resolved, so slow lookups are dropped; FTL retries once, then the client receives REFUSED with Extended DNS Error 23 ("Network Error"). With every buffer in use, new connections wait in Unbound's 256-entry backlog |
| Unbound descriptors | 1,024 in all, because this build uses Unbound's internal `select()` event loop (mini-event) | build choice in `scripts/build-unbound.sh` | Caps `outgoing-range` + `incoming-num-tcp` + 24 fixed descriptors at 1,024; the build refuses a pair that does not fit. This appliance uses 64 + 688 + 24 = 776, leaving 248 spare |
| Unbound queries | 512 per thread, 1 thread | `num-queries-per-thread`, `num-threads` | The oldest queries are jostled after 200 ms, then new ones are dropped (`requestlist exceeded`) |
| Unbound outbound | 960 UDP sockets open at once by default, 688 on this appliance (`UNBOUND_OUTGOING_RANGE=688`); 10 TCP connections to authoritative servers | `outgoing-range`, `outgoing-num-tcp` | A query that finds no free socket waits for one. Each query still uses a random source port from the whole permitted range, so a lower value does not weaken spoofing protection. The build keeps it at 600 or more, above the 512 queries per thread |
| Host | listen backlog cap 4,096 (`somaxconn`), SYN backlog 512, ephemeral ports 32768–60999, socket buffers up to 32 MiB | kernel defaults plus the image's sysctl files | Only relevant far above the rungs above |

### Ladder the Limits; Don't Align Them

Each rung should be at least as wide as the rung that feeds it, with headroom left for
traffic that does not come through the front door: health checks, the log collector,
clients that use plain DNS over TCP, retries after a truncated UDP answer. The narrowest
rung should be the first one. A refusal at the front door is cheap and clean, because the
client simply tries again or tries its next resolver. A refusal in the middle of the chain
turns into a confusing error for a query the front door already accepted.

Setting every rung to the same number ("aligning" them) looks tidy but breaks first:
any side traffic uses up a shared budget that has no slack left.

How the current build measures up:

- **The UDP path ladders correctly.** 150 outstanding forwards in FTL feed 512 query
  slots in Unbound, which feed 960 outbound ports.
- **The TCP/DoT path has one inversion, and its real limit is half of Unbound's
  buffers.** FTL can run 60 TCP workers, and each holds one TCP connection to Unbound,
  which has 10 incoming TCP buffers by default (64 on this appliance). Unbound sets each connection's
  timeout when it accepts it. Once more than half its buffers are in use, it cuts that
  timeout from 120 s to 1.2 s (240 ms past 65%, its 200 ms floor past 80%), and the timer
  keeps running while the query is being resolved. A cache miss slower than that is
  dropped unanswered (the median recursion here is ~0.27 s). FTL retries once on a fresh
  connection, which gets the same short timeout, and the client then receives REFUSED
  with EDE 23. A connection beyond the last buffer is not refused: it waits in Unbound's
  backlog. So with N buffers the errors start at connection N/2 + 1, not N + 1.
  The household runs 2–5 concurrent TCP workers. With the default 10 buffers (half: 5)
  it saw bursts of EDE 23 at busy moments, and none since the buffers were raised.

There are three ways to close the inversion. This appliance uses the first two together:

1. **Narrow FTL's rung to half of Unbound's** with `FTL_MAX_TCP_CONNECTIONS` (the dnsmasq
   option `max-tcp-connections`, added to `misc.dnsmasq_lines` at build time; the build
   refuses more than half of `UNBOUND_INCOMING_NUM_TCP`). Unbound then never shortens a
   timeout, and the next client waits at the front door: FTL stops accepting, connections
   queue in its 32-entry backlog, and past that the kernel drops them
   (`tcp_listen_overflow`) and the client retries. An Android phone in Automatic Private
   DNS mode that has to wait falls back to plain DNS for that lookup, which Pi-hole still
   filters. Matching FTL to Unbound's full buffer count instead would only move the wait
   for the last clients from Unbound to FTL; it would not stop the errors past half.
2. **Widen Unbound's rung so the cap can rise.** In the mini-event build the descriptor
   budget is `incoming-num-tcp + outgoing-range + 24 ≤ 1,024`, and `outgoing-range` (the
   number of outbound UDP sockets open at once) can give up descriptors it does not need.
   This appliance runs `UNBOUND_INCOMING_NUM_TCP=64` with `UNBOUND_OUTGOING_RANGE=688`:
   776 of 1,024 descriptors, 248 left spare, and an FTL cap of 32. 688 sockets is about
   7 times the household's peak of 93 lookups in flight. The build keeps `outgoing-range`
   at 600 or more, above the 512 queries per thread, which puts the ceiling at 400 buffers
   (an FTL cap of 200). Building Unbound against libevent removes the 1,024 cap
   altogether.
3. **Change the model at real scale.** FTL's embedded dnsmasq forks one process per TCP
   connection; that is fine for dozens of connections and wrong for thousands. A
   connection-multiplexing DNS proxy takes over the DoT port and carries many client
   connections over a few upstream ones, so DoT clients no longer each hold an FTL TCP
   worker. The proxy must sit **in front of Pi-hole**. Letting the Unbound behind Pi-hole
   terminate DoT would answer DoT clients with no filtering at all. Two candidates:
   - **dnsdist** (the better fit). It does not cache unless configured to, so every
     lookup still reaches Pi-hole's query log and blocking changes apply at once. It can
     also add each client's address to the forwarded query as EDNS Client Subnet, which
     Pi-hole honours by default (`dns.EDNS0ECS`), so DoT clients appear in Pi-hole as
     themselves instead of as 127.0.0.1. The cost is a new package to configure and
     harden.
   - **A second Unbound instance** on port 853 that forwards everything to Pi-hole over
     UDP. It needs no new software, and with the image's OpenSSL 3.5 it offers the ML-KEM
     hybrid key exchange first. But Unbound is a cache: repeat lookups are answered before
     they reach Pi-hole, which leaves gaps in the query log, and blocking that is
     re-enabled after a pause, or a gravity update, reaches DoT clients only as their
     cached answers expire. A lower `cache-max-ttl` narrows that gap but also lowers the
     TTLs clients see, so they ask more often. Clients still appear as 127.0.0.1 unless
     Unbound is built with `--enable-subnet`, which this build does not do. Its own TCP
     buffers follow the half rule above: set `incoming-num-tcp` to about twice the
     expected number of DoT clients.

**Free each worker sooner.** Independently of the rungs, how long a DoT session holds its
FTL worker decides how many phones a worker cap serves. FTL ends every TCP worker 300 s
after it starts, and some phones never close an idle session, so before the change those
sessions held a worker for the full 5 minutes: 32% of sessions held 75% of all worker
time while carrying the same dozen lookups as sessions that phones closed after ~23 s.
`DOT_IDLE_TIMEOUT=30` lets stunnel close a session after 30 s without traffic (it resets
both sockets; the phone reconnects on its next lookup) and waits at most 2 s for a close
to finish. A day-long trial on the appliance cut worker time per lookup by 55–72% (mean
concurrent workers 0.84 to 0.32), with no phone falling back to plain DNS and no change in
how often phones re-check their Private DNS server.

### Rate of Cache Misses (Little's Law)

The number of queries waiting on Unbound at any moment equals the rate of cache misses
times the average recursion time. With FTL's 150 outstanding forwards and a 0.3 s average
recursion, the UDP path sustains about **500 cache misses per second** before FTL starts
dropping. A slow upstream (an ISP problem, a congested uplink) shrinks that number in
direct proportion: at 1.5 s per recursion it is 100 per second. This is why upstream
latency, not CPU, is what a growing network notices first.

## Client Bands

Load estimates below use the household's measured 0.03 queries/s per device on average,
and assume sustained peaks of **20×** that average. The estimates are a planning aid, not a
measurement of any of these networks.

| Devices | Average load | Peak load (est.) | Peak share of tested throughput | What runs out first |
| --- | --- | --- | --- | --- |
| 10–20 | 0.3–0.6 q/s | 6–12 q/s | < 1% | Nothing on the box; Wi-Fi coverage and the gateway |
| 20–50 | 0.6–1.5 q/s | 12–30 q/s | ~2% | Unbound's default 10 incoming TCP buffers once DoT phones multiply; FTL's 150 outstanding forwards during return bursts |
| 50–100 | 1.5–3 q/s | 30–60 q/s | ~4% | FTL's 150 outstanding forwards during return bursts; more than 32 concurrent TCP/DoT clients (half of Unbound's 64); one DHCP scope; single point of failure |
| 100–250 | 3–7.5 q/s | 60–150 q/s | ~11% | The /24 address pool; broadcast and multicast load on one segment |
| 250–1,000 | 7.5–30 q/s | 150–600 q/s | up to ~45% | FTL's 150 outstanding forwards at the peaks; SD-card logging |
| 1,000–10,000 | 30–300 q/s | 0.6k–6k q/s | beyond one box | A single SBC; needs a resolver tier |
| 10,000–100,000 | 0.3k–3k q/s | 6k–60k q/s | beyond one box | Everything; this is campus or ISP resolver design |

**Bursts are sharper than any average.** When the household's wireless devices came back
on line together after a quiet spell, Unbound answered only ~340 queries in that hour
(about 0.1 per second on average), yet its request list peaked at **93 lookups in
flight**. Caches had expired during the quiet spell, so nearly every lookup was a miss. That count includes Unbound's
own sub-lookups (name-server addresses, DNSSEC keys), so FTL had at most 93 of its 150
forwards out, probably fewer. The first UDP limit a burst meets is FTL's 150 outstanding
forwards, and a household of 15 devices came within sight of it. A network of 30–50
devices that return together (after an outage, at the start of a school day) can pass it,
and FTL then drops queries and logs "Maximum number of concurrent DNS queries reached".
Measure bursts with Unbound's hourly `requestlist max`, not with averages, and raise
`dns-forward-max` (see [Tuning Tips](#tuning-tips)) before that message appears.

### 10–20 Devices: the Household

What the image was built for. Every rung has 10× or more headroom.

- **What matters:** the gateway and the Wi-Fi. If the access point is part of the ISP
  gateway, as here, a gateway reboot takes every wireless device off the network,
  including its path to the appliance (see
  [Routers, Outages and Timing](#routers-outages-and-timing)).
- **What to watch:** nothing beyond the regular collection. The scheduled reboot takes
  DNS away for about 10 s (FTL answers ~9.8 s after the kernel starts) at 05:10 on a
  Sunday, which nobody notices.

### 20–50 Devices: a Busy House or a Small Office

Query rate is still trivial. The change is in connection count: every phone with Private
DNS (DoT) holds a TLS connection, and every one of those becomes an FTL TCP worker and,
under load, an Unbound TCP connection.

- **Set `UNBOUND_INCOMING_NUM_TCP=64`, `UNBOUND_OUTGOING_RANGE=688`,
  `FTL_MAX_TCP_CONNECTIONS=32` and `DOT_IDLE_TIMEOUT=30`.** With the default 10 buffers,
  this household (about four DoT phones plus laptops) already saw EDE 23 REFUSED bursts
  at busy moments; 40 removed them. The FTL cap keeps them away at any load: past 32
  concurrent TCP/DoT clients, new ones wait instead of failing. The idle timeout frees
  each phone's worker about 30 s after its last lookup instead of after 5 minutes.
- **Pi-hole's global "disable blocking" switch becomes a blunt tool.** A household opens
  the blocker for a few minutes when setting up a new account, and everyone shares that
  window. With 30 people it unblocks everyone to help one. Use Pi-hole groups to give one
  client an exception instead.
- **The access point, not the resolver, sets the experience.** Consumer gateways
  struggle with dozens of active wireless clients sharing airtime, and a lost UDP packet
  costs a Linux client a 5 s resolver timeout.

### 50–100 Devices: a Small Business, a Church, a School Wing

Still under 5% of tested throughput at the estimated peaks. Design questions take over.

- **The TCP/DoT rung becomes reachable.** Past half of Unbound's buffers (32 with 64),
  Unbound starts dropping slow lookups ("network error" answers) unless FTL is capped at
  that half; with the cap, the next client waits for a free worker instead. With
  `DOT_IDLE_TIMEOUT=30` a cap of 32 covers many more phones than 32, because idle phones
  give their worker back. Widen Unbound's rung further (see
  [the ladder](#ladder-the-limits-dont-align-them)) before 32 phones are busy at once.
- **One resolver is a single point of failure for many people.** Hand out a second
  resolver by DHCP, either a second appliance or a resolver whose filtering policy you
  accept. Clients move to the next server on timeout, SERVFAIL or REFUSED, but not on
  NXDOMAIN. Schedule maintenance reboots for when the building is empty.
- **One DHCP scope.** The /24 pool holds 253 addresses. 100 devices fit, but some phones
  can rotate their private MAC address, and each new address takes a new lease. Watch
  pool use and the lease time together (2 days in the shipped template). Reserving known
  devices with an infinite lease and giving everything else 1–2 hours keeps the pool free
  without touching the devices that stay.
- **Query history grows with the query count.** The query database is kept for 91 days
  by design, so it grows with every client. At this size, put it on a USB SSD rather
  than the SD card instead of shortening the history.
- **Routers that relay DNS hide the clients.** If a downstream router, a mesh base
  station or a guest-network NAT forwards its clients' DNS to the appliance, they all
  arrive from one address. Pi-hole then shows one client instead of fifty, per-client
  groups stop working, and the per-client rate limit (5,000 queries per minute, about
  83 per second) applies to the whole segment. Point clients at the appliance directly,
  or give the relaying router's address its own higher limit.

### 100–100,000 Devices: Segments and Tiers

Beyond 100 devices one flat network with one small resolver stops being the right
design, whatever the box can carry. The sub-bands differ in kind:

| Devices | Shape of the network | DNS design |
| --- | --- | --- |
| 100–250 | The /24 is full. Split into segments (VLANs): staff, guests, devices that should not talk to each other | One resolver pair per site; DHCP per segment or through a relay; per-segment Pi-hole groups |
| 250–1,000 | Several segments, routed by a real router or firewall with headroom in its connection-tracking table | A resolver pair with Unbound built against libevent and several threads; query logs shipped off the box; monitoring with alerts, not weekly reviews |
| 1,000–10,000 | A campus: many segments, managed switching, wireless controllers | Separate tiers: filtering front ends behind a shared address (VRRP or anycast), a recursive tier behind them, a TCP/DoT proxy that multiplexes connections, and load tests from many sources |
| 10,000–100,000 | An ISP or large campus | Resolver farms in several places, anycast, protection against amplification abuse, and per-subnet policy. A single-board computer has a place here only as a lab reference or a per-segment edge cache |

At 100,000 devices the estimated average load is ~3,000 queries/s and the peaks
~60,000. On raw throughput that is a few dozen boxes like this one. It would still be the
wrong design, because the hard problems at that size are redundancy, policy and
operations, not queries per second.

## Tuning Tips

Change one setting at a time, starting from the first limit the measurements show, and
keep each rung at least as wide as the rung that feeds it. The values in brackets are what
this image ships.

| Setting | When to change it | Suggested change | What to watch |
| --- | --- | --- | --- |
| Unbound `msg-cache-size` / `rrset-cache-size` (16m / 16m) | A memory-tight board, or 250+ devices | 512 MB board: 8m / 16m. 1 GB: 16m / 32m. 2 GB and more: 64m / 128m. Keep the record cache about twice the message cache | Unbound's resident memory (about twice the configured sizes once full) |
| Unbound `incoming-num-tcp` (10; 64 with `UNBOUND_INCOMING_NUM_TCP=64`) | Any REFUSED answer with EDE 23 | Up to 400 in this build, as long as `incoming-num-tcp + outgoing-range + 24 ≤ 1,024` (next rows); FTL capped at half; beyond that see [the ladder](#ladder-the-limits-dont-align-them) | REFUSED with EDE 23; FTL connection errors |
| FTL `dns-forward-max` (150) | FTL logs "Maximum number of concurrent DNS queries reached", most likely first in return bursts from 30+ devices | 300, through `misc.dnsmasq_lines`; keep it below Unbound's 512 query slots per thread | That FTL message; Unbound's `requestlist max` |
| FTL `dns.cache.size` (10,000 records) | The cache's eviction count in `/api/info/metrics` rises above zero | 50,000–100,000; small next to the query history in memory | Cache evictions |
| FTL `max-tcp-connections` (60; 32 with `FTL_MAX_TCP_CONNECTIONS=32`) | Whenever Unbound's `incoming-num-tcp` is set, and on any REFUSED answer with EDE 23 | At most half of Unbound's `incoming-num-tcp` (32 with 64); the build refuses more | `tcp_listen_overflow`; REFUSED with EDE 23 |
| stunnel `TIMEOUTidle` (12 hours; 30 s with `DOT_IDLE_TIMEOUT=30`) | Any DoT deployment where some phones keep idle sessions open | 30 s, which also sets `TIMEOUTclose = 2` | Mean concurrent DoT sessions; phones' plain-DNS share (a rise means fallback) |
| FTL `dns.rateLimit` (5,000 per 60 s per client) | A router relays a whole segment's DNS from one address | Point those clients at the appliance directly, or raise the limit to fit the segment | REFUSED answers to that address |
| Unbound `num-threads` (1) and the `*-slabs` settings | Beyond the tested 1.35–1.4k queries/s, which no household reaches | One thread per core, slabs a power of 2 near the thread count, `so-reuseport: yes` (already set). This build's `select()` loop gives every thread one shared 1,024-descriptor budget, so build Unbound against libevent first | Per-thread `requestlist max` |
| Unbound `outgoing-range` (960; 688 with `UNBOUND_OUTGOING_RANGE=688`) | To make room for more incoming TCP buffers in this build | 600 to 960, within the descriptor budget; the build refuses less than 600 | Unbound's `requestlist max` stays well below the value |
| Unbound `outgoing-range` / `num-queries-per-thread` above 960 / 512 | Only in a libevent build | Unbound's guidance for libevent builds: 8192 / 4096 | `requestlist exceeded` and `jostled` |
| stunnel descriptor limit (1,024 soft) | Only after FTL's 60 TCP workers have been widened, around 400 DoT clients | A systemd drop-in for `stunnel@dot` with `LimitNOFILE=4096:524288` | stunnel `accept` errors |
| Query database (on the SD card, 91 days kept) | 100+ devices | Move it to a USB SSD (`files.database` in `pihole.toml`) and keep the history | SD-card writes per day |
| DHCP lease time (2 days in the template; 2 hours on this appliance) | Guest networks with many short visits, or once every known device has a reservation | A few hours on a guest segment; with infinite reservations for known devices, 1–2 hours for everything else (this appliance: 2 hours). The lease time is not an access control: an unknown device gets an address as soon as it asks | Free addresses in the pool |
| Unbound `prefetch` (on) | Not a capacity knob: it costs about 10% more upstream queries for fewer misses on popular names | Keep | Upstream query count |

None of these changes the household build, whose limits sit well above its measurements.

## From Single-Board Computers to Purpose-Built Devices

The same software stack (a filtering forwarder in front of a validating recursive
resolver) runs on hardware from a 512 MB board to a rack of servers. What changes with
the hardware is not what the software does but how far out each limit sits, and how many
of them are duplicated so one failure is not an outage.

### The Device Ladder

| Class | Typical example | Comfortable band | What sets its ceiling |
| --- | --- | --- | --- |
| Small single-board computer | Pi Zero 2 W (512 MB, Wi-Fi only), Pi 3B+ (1 GB, Ethernet over USB 2.0) | 10–20 devices | RAM headroom for caches and list updates; a Wi-Fi-only resolver shares airtime with its own clients; SD-card endurance |
| Capable single-board computer (this appliance) | Pi 5, 8 GB, gigabit Ethernet, SD or NVMe | 10–100 devices | The software rungs in the table above: FTL's TCP workers (60, or 32 with the cap) and 150 forwards, Unbound's 1,024-descriptor build; one of everything |
| Small x86 box or mini PC | 4–8 cores, SSD, one or two NICs | 100–1,000 devices, as a pair | Thread count and network port; redundancy only if you build the pair |
| Router or firewall with a DNS service | Business-class gateway or firewall | Per site, 50–1,000 devices | Usually forwarding and caching only; its connection-tracking table and CPU are shared with routing and inspection |
| Purpose-built DNS/DHCP appliance | Dedicated DNS/DHCP/IP-management appliances, often deployed in pairs | 1,000–100,000+ devices | Licensed capacity and the HA design; built for failover, logging and policy at scale |
| Resolver farm | Many servers behind anycast | ISP scale | Operations, not hardware |

A gigabit port is not the limit at any size this page covers. A thousand queries per
second is under 5 Mbit/s of DNS traffic. Even a Pi 3B+'s ~300 Mbit/s USB-attached
Ethernet carries far more DNS than its CPU and memory can answer. A Wi-Fi-only resolver
is a different matter: it competes for airtime with the clients it serves, which is the
worst place to put the one device everyone depends on.

### The Same Limit at Every Size

| Limit on this appliance | What a smaller board changes | What larger, purpose-built devices do instead |
| --- | --- | --- |
| Unbound's `select()` loop caps descriptors at 1,024 | Same cap; less RAM for `msg-cache` / `rrset-cache` (16 MiB each here) | `epoll`-based event loops, one resolver thread per core sharing the port (`so-reuseport`), descriptor budgets in the hundreds of thousands |
| FTL forks one process per TCP/DoT connection, 60 at most (32 with `FTL_MAX_TCP_CONNECTIONS=32`) | Each worker costs RAM it can spare less of | A connection-multiplexing proxy (or TLS offload) holding thousands of client connections over a few upstream ones |
| 150 outstanding forwards, sized by upstream latency (Little's law) | Same; a slower CPU adds little, because recursion time is dominated by the internet | Same law, bigger queues, and several upstream paths so one slow link does not shrink everyone's capacity |
| One NIC, one segment | Possibly no wired port at all | Bonded or multi-queue NICs, a leg in each VLAN, or a DHCP relay so one service covers many segments |
| SD card holds the OS and 91 days of query history | Less endurance and capacity | SSDs with endurance ratings, query logs streamed to a central store |
| One box: a reboot is an outage (about 10 s here) | Same, with slower boots | Active/active pairs behind a shared address (VRRP or anycast), DHCP failover, upgrades one node at a time |
| One power supply on its own UPS | Same | Dual power supplies on separate feeds |
| A weekly collection reviewed by a person | Same tools | Telemetry with thresholds and alerts on the same signals: request-list overflow, TCP refusals, listen-queue drops, rate-limit hits |
| A per-client rate limit at 5,000 queries/minute | Same | Per-client and per-subnet policies, response-rate limiting against amplification abuse |

### Reading the Bridge Both Ways

- **Upward:** a measurement on this box predicts the same symptom on bigger gear. EDE 23
  REFUSED bursts here meant an inverted TCP rung. On an enterprise appliance the same
  symptom points at the same kind of limit, only it hides behind a licence tier or a
  connection table.
- **Downward:** a feature of bigger gear explains a gap in the small one. A failover
  pair on the big device is what "hand out a second resolver" means here. Streaming
  logs is what "move the query database off the SD card" means.
- **The ladder rule holds at every size:** narrowest rung first, each later rung at
  least as wide, headroom for side traffic. A purpose-built appliance is a small box
  whose rungs were laddered by its vendor and then duplicated.

## Routers, Outages and Timing

A home network has two boxes that matter. The gateway owns the default route, the NAT
table and, in this household, the Wi-Fi radios. The appliance owns DHCP and DNS. Each
can fail without the other, and the client sees something different in each case.

### When the Router Restarts

ISPs push firmware to their gateways, and many gateways reboot to apply it, often
unannounced and sometimes in daytime. During that window:

- **Wireless clients lose the network entirely** if the access point is in the gateway.
  The appliance is up, but they cannot reach it.
- **Wired clients keep local service.** Local names and cached answers still resolve.
  Unbound serves expired records for up to a day (`serve-expired-ttl 86400`) when it
  cannot refresh them, and answers with the stale record if a refresh takes longer than
  1.8 s (`serve-expired-client-timeout 1800`), which keeps clients under their own
  timeouts.
- **Recursion for new names fails fast.** The appliance's outage signature is a burst of
  Unbound queries that fail in ~0.02 s, router advertisements dropping to zero,
  `v6_noroute` counts in the thousands per minute, and DoT connections stopping. It has
  ridden out every outage in this household without a failed service.
- **The return is the real load test.** When the gateway comes back, every device
  re-associates, renews its DHCP lease and re-resolves its names within a minute or two.
  That burst is where the 20× peak in the band table comes from, and it grows with the
  device count.

On a bigger network, keep the access points off the gateway, put the gateway, the
switches and the resolver on power that survives a short outage (separate UPSes are
fine), and schedule firmware upgrades yourself where the ISP allows it.

### Timing Budget

Users notice DNS as delay, and the delay comes from timeouts more than from work:

| Step | Typical time |
| --- | --- |
| Wired LAN round trip | < 1 ms |
| Wi-Fi round trip | 2–30 ms; more under airtime contention |
| Answer from Pi-hole's cache or a blocked name | well under 1 ms on the box |
| Recursion by Unbound | 0.1–1 s; median ~0.27 s here |
| DoT connection setup (TLS 1.3, one round trip) | one extra round trip per new connection; long-lived connections amortise it |
| A lost UDP query on a Linux client (glibc defaults) | 5 s before the retry |

One lost packet costs more than a thousand cache hits. As a segment grows, Wi-Fi
contention and loss grow with it, and the clients' 5 s timeouts become the "slow
internet" people report, even though the resolver is idle.

### What to Measure Per Segment

Before adding clients or splitting a network, measure each segment:

- **Client count and peak queries/s**: Pi-hole statistics.
- **Concurrent TCP/DoT connections**: FTL worker processes, Unbound's incoming TCP use,
  `tcp_listen_drop` / `tcp_listen_overflow` in `net-snapshot.sh`.
- **Resolver saturation**: Unbound's `requestlist exceeded` and `jostled` in the hourly
  statistics; FTL's "Maximum number of concurrent DNS queries reached" message;
  REFUSED answers with EDE 23.
- **Packet loss to the resolver**: `udp_rcvbuf_err` and `udp_in_err` on the appliance,
  plus round trip and loss from a client on that segment.
- **DHCP pool use and lease churn**: the lease file and FTL's DHCP log.
- **Broadcast and multicast load**: mDNS reflection, ARP, and the LAN-wide non-IP
  frames that show up as `eth0` RX `dropped` (about one per second here, a property of
  the LAN, not loss).
- **Where the segment's DNS really goes**: straight to the resolver, or through a router
  that relays it.

`home/scripts/network/collect-appliance-logs.sh` gathers most of these in one pass.

## What the Hardening Costs

v0.3.9 tightens the kernel and the network stack. Strict reverse-path filtering now
covers every interface, and IPv6 redirects are ignored. Three kernel features the
appliance never uses are switched off: legacy TIOCSTI terminal injection, automatic
line-discipline loading and io_uring.

These are switches, not filters that run for each query, so they cost nothing measurable:

- **Memory:** the same curve as v0.3.8. Use rises with uptime, from about 250 MiB a few
  hours after boot as Pi-hole's 24-hour query history and Unbound's cache fill. At the
  same uptime of about 2.5 days, v0.3.8 used 299 MiB and v0.3.9 325 MiB. The difference
  sits in Pi-hole and Unbound, whose use follows the household's query volume; the
  hardening adds none.
- **CPU and power:** 0.08% CPU busy since boot, load average 0.00, ~2.5 W, unchanged.
- **Reverse-path filtering** adds one route lookup per received packet. At household
  rates (~7 packets/s on average) that is unmeasurable, and it stays negligible at
  thousands of packets per second. It has dropped 0 packets since boot, so the LAN is
  currently clean. The setting is insurance against spoofed traffic, not a cleanup.
- **Post-quantum key exchange** (hybrid ML-KEM-768 with X25519 for SSH, and first in the
  DoT key-exchange list) adds about 1 KB to each full handshake and well under a
  millisecond of CPU. DoT connections are long-lived, so the cost per query is
  effectively zero.
- **The one real allocation** is Unbound's 40 incoming TCP buffers instead of 10.
  Unbound reserves those 30 extra buffers at start-up, about 2 MiB at 64 KiB each.

Only reverse-path filtering grows with traffic, and slowly, so the hardening carries to
the larger bands unchanged.

## See Also

- [CONFIG-OVERVIEW.md](CONFIG-OVERVIEW.md): how the configuration reaches the image, and
  the toggles named here (`UNBOUND_INCOMING_NUM_TCP`, `UNBOUND_OUTGOING_RANGE`,
  `FTL_MAX_TCP_CONNECTIONS`, `DOT_TERMINATOR`, `DOT_TLS_HARDENING`, `DOT_IDLE_TIMEOUT`,
  `SYSCTL_HARDENING`).
- [README.md](README.md): the request path, the DoT terminator and the maintenance schedule.
