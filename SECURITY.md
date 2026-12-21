# Security Policy

## Reporting a Vulnerability

Please report suspected vulnerabilities in this repository's code, layers, or shipped
configuration privately via **GitHub's private vulnerability reporting** on this repository
(Security tab → "Report a vulnerability"). Do not open a public issue for a security report.

You can expect an acknowledgement within a week. Please include the release tag or commit,
what you observed, and reproduction steps if you have them.

## Scope

In scope: the ke-net-screen build system, layers, shipped configuration, and the scripts this
repository installs on the appliance (`home/scripts/`, `scripts/`).

Out of scope: vulnerabilities in the bundled third-party components themselves — report those
upstream (Pi-hole, NLnet Labs Unbound, Raspberry Pi rpi-image-gen); this project tracks their
releases through submodule updates. The README's **Security Posture** section documents the
appliance's deliberate security trade-offs (for example the opportunistic, self-signed
DNS-over-TLS tier) — these are design decisions, not vulnerabilities, though reports that
show a documented trade-off is more dangerous than stated are very welcome.

## Supported Versions

| Version | Supported |
| --- | --- |
| v1.0.x, the latest tag | yes |
| older v1.0.x tags and all v0.x tags | no |

The project is in maintenance: a v1.0.x release brings security and upstream updates or a
bug fix. Older tags receive no backports; upgrading is a rebuild and reflash with your
existing `.env`.

How a fix reaches a running appliance depends on where it comes from:

- **Debian packages:** unattended upgrades install Debian security and stable updates daily.
- **Pi-hole (core, FTL, web):** installed at first boot, at the newest release of that day.
  A running appliance keeps those versions until it is reflashed or updated with Pi-hole's
  own `pihole -up`.
- **Source-built Unbound:** fixed at the pinned commit of the release that built the image.
  A newer Unbound comes with a newer release and a reflash.
