# Release Process

This project uses a lightweight manual release process. CI is the Gitea workflow,
`.gitea/workflows/ci.yml`, for the self-hosted runner: it validates on a push, and the
integration build is started by hand. That build makes the root filesystem and runs the
validator's checks on it (phase 2 below); the `.img` and the full deploy set are inputs of
the run, off by default. The GitHub workflow, whose jobs were all disabled,
was retired on 2026-12-05.

Each release cycle runs on its own feature branch. The steps below run in order, and the
order is the point: a failure at any step leaves nothing published, no tag and nothing on
`main`. **Stop at the first failure and fix its cause**; do not re-run a step to get past it.

| Step | Where | What it proves |
| --- | --- | --- |
| 1. Pre-release checks | cycle branch | the repository is consistent |
| 2. Build | cycle branch | the image builds with the release settings |
| 3. Performance baseline | cycle branch | the tuning checks are in place |
| 4. Validate the build | cycle branch | the artifacts and the image contents are right |
| 5. Card trial | cycle branch | the image boots and serves a real network |
| 6. Privacy sweep | cycle branch | nothing from the real network is in the public diff |
| 7. Release notes | cycle branch | the notes exist before the tag |
| 8. Merge | `main` | the cycle lands as one reviewed change |
| 9. Post-merge validation | `main` | the merge changed nothing that was tested |
| 10. Tag | `main` | the tag names exactly what was trialled |
| 11. Push and publish | remote | the maintainer publishes |
| 12. Verify and close out | remote | the published release is what was built |

## Maintenance Releases (v1.0.x)

Since v1.0.0 the repository is in maintenance. A release carries an upstream update or a bug
fix, and nothing else: no new features and no new `.env` toggles. Each one is a patch
release (v1.0.1, v1.0.2, ...) and runs every step below, the card trial included.

**What starts one.** A defect found on a running appliance, or the upstream check:

```bash
for m in rpi-image-gen vendors/pi-hole vendors/unbound; do git -C "$m" fetch --tags -q origin; done
git -C rpi-image-gen describe --tags HEAD      # the pin follows release tags, not master
git -C vendors/pi-hole describe --tags HEAD    # compare with the newest pi-hole, FTL and web releases
git -C vendors/unbound rev-list --count HEAD..origin/master
apt-cache policy unbound                       # Debian's package, for builds without --source-unbound
```

A fetch moves no pin. Run the check on a regular schedule and after any upstream security
announcement.

**What each pin decides.**

- `vendors/unbound`: the source that `--source-unbound` compiles. A security fix reaches an
  image only when this pin moves.
- `vendors/pi-hole`: the installer the image carries. First boot installs the newest
  Pi-hole core, FTL and web released on that day, whatever the pin says. Moving the pin
  keeps the installer in step with what it installs, so only the card trial (step 5) proves
  a Pi-hole update.
- `rpi-image-gen`: the image builder, at its latest release tag.

**How one runs.**

1. Create the cycle branch from `main`.
2. Move the pin or make the fix, run a build with the release settings (steps 2 and 4), and
   commit the change only when that build passes.
3. Run steps 1 to 12. The release notes say which upstream versions and advisories the
   release covers, and what changes for someone who upgrades.

## One-Shot Local Preparation

Steps 1, 2 and 4 in one command (checks, build-only, artifact validation):

```bash
./scripts/release-local.sh
```

## 1. Pre-Release Checks

Run local checks on the cycle branch:

```bash
./scripts/pre-release-check.sh
```

This validates:

- Every tracked shell and Python script parses (`scripts/syntax-check.sh`: `bash -n` or `sh -n`,
  `ast.parse`), and shellcheck finds no errors (`-S error`; skipped with a note when shellcheck
  is not installed, required in CI)
- Monitor units pass `--journal-summary` (one journald record per run; full reports in /var/log)
- Monitoring unit files present for the layer to install (net-snapshot and power-report service + timer)
- No hardcoded Pi-hole password in layer definitions
- Scheduled-reboot units: `schedule-reboot.sh` writes its units on the device, where no build check sees them, so every cadence is rendered with `--print` and checked. The checks are `systemd-analyze verify` (any output fails), no lone `%` specifier and no `${`/`$$` in `ExecStart=`, `OnCalendar` at 05:10, and `Persistent=false`. The rendered command also runs under `/bin/sh` with `date` pinned to known Sundays and `logger`/`systemctl` stubbed: bi-weekly must skip ISO weeks 47, 9 and 53 and reboot in 48 and 8.
- SSH hardening policy baseline (password and public-key auth both accepted, no root login, no keyboard-interactive, strong ciphers/KEX/MACs with the post-quantum hybrids `mlkem768x25519-sha256` and `sntrup761x25519-sha512` offered; key-only mode is deliberately not enforced — see the commented directives in the policy file)
- Environment template contract: every `.env` toggle is in `.env.example`, `config/ke-net-screen.yaml`, the `ke-00` layer declarations and the build script's defaults
- Home guide: every tool the `ke-menu` map lists ships from the repository, and the home README template renders with no placeholder left
- Privacy sweep self-test: `scripts/privacy-sweep.sh` still flags a MAC address, a LAN address and a bare mention, and passes the documents' placeholders
- Preflight prerequisites (commands, free disk, network)

Verify no hardcoded Pi-hole password remains:

```bash
grep -R --line-number "pihole setpassword Ch@ngeM3" layer || true
```

## 2. Build Artifacts

Build with the same `.env` settings the release image will ship, without flashing media:

```bash
# runs rootless; sudo is only a last-resort cleanup fallback
./ke-net-screen.sh --build-only
```

Expected output root:

- `ke-net-screen-build/`

Important deploy metadata:

- `ke-net-screen-build/deploy-*/deployed.json`
- `ke-net-screen-build/deploy-*/config.yaml.zst`

After the build, search its log for copy and missing-file errors: a build can exit 0 with
a file silently missing from the image. Step 4's `--build-log FILE` does this scan.

## 3. Performance and Observability Baseline

After build-only, verify performance tuning is in place by checking health monitoring:

```bash
# Dry-run: check if performance observability functions exist
grep -q "check_sysctl_min\|check_cpu_governor\|check_unbound_cache_stats" home/scripts/monitoring/dns-health-check.sh && echo "Performance checks installed"
```

Key metrics to establish baseline post-deployment:

- Kernel buffer sizes (`net.core.rmem_max`, `net.core.wmem_max`)
- CPU governor state (expected: `schedutil`, set via `cpufreq.default_governor=` in the kernel command-line drop-in `layer/ke-03-knlcfg.d/for/linux-base/cmdline.d/60-ke-appliance`)
- Unbound recursions per day next to FTL's 24 h cached/forwarded split (a hit ratio is structurally ~0 % behind FTL)

## 4. Validate the Build (Artifacts and Image Contents)

```bash
./scripts/validate-deploy-artifacts.sh                     # both phases
./scripts/validate-deploy-artifacts.sh --build-log FILE    # plus the build-log scan
```

Phase 1 checks the newest `ke-net-screen-build/deploy-*/` directory for:

- Required named files: `deployed.json`, `config.yaml.zst`, `manifest.zst`
- At least one compressed image artifact (`*.img.zst`)
- At least one compressed SBOM (`*.sbom.zst`)
- The IDP bundle `<image name>.idp.tar.zst`, containing `image.json`,
  `boot.vfat.sparse` and `root.ext4.sparse`

A release build keeps the full set (`KE_DEPLOY_IMAGE_ONLY=n`, the default). A build with
`KE_DEPLOY_IMAGE_ONLY=y` (the CI default) deploys the image only; check it with
`--image-only`, which expects `deployed.json`, `config.yaml`, `manifest` and a plain `*.img`,
and fails on any SBOM, IDP bundle or compressed file. A `ke-net-screen.sh --build-only
--no-image` build (the CI default) makes no image; check it with `--no-image`, which expects
the same three metadata files and fails on any image, SBOM, IDP bundle or compressed file.

Phase 2 inspects what the image actually contains, from the build's rootfs
(`ke-net-screen-build/chroot-*/filesystem`, still on disk after a build): read-only
checks across build integrity (installer present, source-built Unbound runs and
accepts the config, binary hardening, `dpkg --audit`), SSH (including `sshd -t` on the
image's own configuration, with a throwaway host key and private `/dev` and `/run`
mounts, so a mistyped algorithm cannot ship), accounts and sudoers, file permissions,
sysctl (in systemd-sysctl's file order, per-interface patterns included) and modules,
systemd units, service configuration, leaks (no baked-in host keys, machine-id, TLS
key, `.env` or admin password) and the home guide (`ke-menu --check`, a fully rendered
README with no household data).
It re-runs itself under `podman unshare`, because rootfs ownership is only visible
in the rootless build namespace, and skips with a warning when the rootfs or podman
is absent. Already root, as in the CI build container (a root-mode build), it runs
directly. The checks follow the build's own settings: `ke-net-screen.sh` records in the
build directory (`ke-build.env`) whether Unbound was built from source and whether an image
was made, and the DoT toggle is read from rpi-image-gen's resolved `bootstrap/final.env`
(one key; nothing else is read or printed). A packaged-Unbound build (the CI build) gets the
package's checks instead of the source build's, and a DoT-off build is checked for having no
stunnel pieces at all. A build from before the record falls back to what the image shows. Checks against private build sources run only when those files exist and
never print secret values. `--artifacts-only` / `--rootfs-only` run one phase.

Since rpi-image-gen v2.8.0-54 ("deploy: one basename per build, one hook per
concern") every deliverable is named after `image.name`: `<name>.img.zst` is the
classic whole-disk image and `<name>.idp.tar.zst` the provisioning bundle. The
per-partition sparse images and `image.json` are no longer deployed as separate
top-level files, and `SOURCE_DATE_EPOCH` is recorded alongside for reproducible
builds.

Note: after a `--source-unbound` build, the SBOM's `unbound` entry is rewritten
with the real source version and VCS reference
(`scripts/patch-sbom-source-unbound.sh`), and `deployed.json` is refreshed so
the recorded size/sha1 still match.

Confirm deploy metadata exists and checksums are recorded before release publication.

## 5. Card Trial

Flash the validated build to a card and run it on the network it is meant for, before
anything is merged:

1. Keep the card that runs today untouched: it is the rollback (step 13).
2. Flash the new card from the step 2 build, boot it, and wait for first boot to finish
   (Pi-hole installs itself; 2-5 minutes).
3. Run the [Post-Boot Acceptance Checks](README.md#post-boot-acceptance-checks) and the
   [Network Test Battery](README.md#network-test-battery) from a LAN host.
4. Leave it serving until its first daily health check and hourly monitor records are
   clean, then collect and review its logs (`collect-appliance-logs.sh`).

A trial that fails ends the cycle's release attempt: put the previous card back, fix the
cause on the branch, and start again at step 1.

## 6. Privacy Sweep

The repository is public and the appliance serves a real household. Before the merge,
sweep everything the release will publish (the branch diff and the release notes) for:

- MAC addresses
- real LAN addresses (the documents use `192.168.0.53` as the appliance placeholder)
- host and device names from the real network
- passwords or keys
- a bare `@word` in anything GitHub renders: GitHub turns it into a mention and notifies
  that account (put code tokens such as `@reboot` in backticks)

```bash
./scripts/privacy-sweep.sh --range main...HEAD        # every line the branch adds
./scripts/privacy-sweep.sh --files RELEASE-NOTES.md   # the notes, whole
```

`scripts/privacy-sweep.sh` checks all five kinds. Host and device names come from a
private list (`private/privacy-names.txt`, one per line) and the password from
`.env.production`; neither is ever printed. Known public placeholders are listed in
`scripts/privacy-sweep.allow`. A local `pre-commit` hook that runs
`./scripts/privacy-sweep.sh --staged` catches the same things at every commit; the sweep
here still runs, because it also covers the release notes and anything committed before
the hook existed.

Site configuration (DHCP reservations, adlists, passwords) belongs only in files the
repository ignores; it reaches a build, never a commit.

## 7. Release Notes

Write the release notes before anything is tagged, so the tag and the notes describe the
same thing. They are public, paste-ready content only: title, highlights, upgrade notes,
verification, known limitations. Status, task lists and anything about one site stay out.

## 8. Merge to Main

1. Commit submodule pin updates on the branch first, so the tag records the exact build
   inputs (`rpi-image-gen`, `vendors/pi-hole`, `vendors/unbound`). The working tree,
   including submodule pointers, must be clean.
2. Squash-merge the cycle branch into `main` with a message that summarizes the cycle.
   Squash when the branch history holds anything that should not be public.

## 9. Post-Merge Validation (before tag)

Validate the merged state on `main`:

```bash
# Verify the merge is in main
git log --oneline --decorate -n 10

# Re-run pre-release checks on merged main
bash scripts/pre-release-check.sh

# Rebuild and re-validate on merged state (PIHOLE_PASSWORD from .env)
bash ke-net-screen.sh --build-only
bash scripts/validate-deploy-artifacts.sh
```

When `main`'s tree is identical to the trialled commit's tree
(`git rev-parse main^{tree}` equals `git rev-parse <trialled-commit>^{tree}`), the trialled
build already is the merged state and the rebuild may be skipped; say so in the release
record.

## 10. Tag

Tag on `main` only, with a clean tree:

```bash
git tag -a vX.Y.Z -m "Release vX.Y.Z"
```

## 11. Push and Publish

The maintainer pushes and publishes:

```bash
git push origin main vX.Y.Z
gh release create vX.Y.Z --verify-tag --title "<title>" --notes-file RELEASE-NOTES.md
```

Attach image artifacts only from a build made with template values. A build made with a
site's own configuration carries its DHCP reservations in the image and the first-boot
password in the image and in `deploy-*/config.yaml.zst`.

## 12. Verify and Close Out

- Open the published release page and the tag on the remote; check the title, the notes
  and the tagged commit.
- Say what was **not** verified (for example: no artifacts attached, the rebuild in step 9
  skipped because the trees matched).
- Delete the merged cycle branch if it is no longer wanted, and close the items the release
  delivered in the cycle's plan.

## 13. Rollback

If a release is bad:

1. Put the previous card back (kept in step 5), or reflash it from the previously
   validated image.
2. Restore router DNS settings if needed.
3. Rebuild from the previous known-good tag when no validated image is at hand.

## 14. Secrets and Safety

- Never commit `.env`.
- Set `PIHOLE_PASSWORD` in `.env` before build (takes precedence over command line).
- If `.env` is not present, set it on the command line with a leading space so it stays out of shell history: ` PIHOLE_PASSWORD='<your-password>' ./ke-net-screen.sh`.
- Treat built images as sensitive until first boot completes because the initial Pi-hole password is present in a one-time boot-partition secret file.
- Treat build logs and `deploy-*/config.yaml.zst` as sensitive too: rpi-image-gen prints the resolved configuration (including the device password) into the build output, and the stored deploy config carries it as well. Do not share or upload either.
- Use `--preflight` before every release build.
- Only flash to a device after explicit path verification.
