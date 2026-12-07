# Break log

What broke while getting UniFi OS and Protect from UNVR firmware to build and run
off-hardware, how it presented, and the fix. The presentation matters: most of
these fail with an error that points somewhere other than the cause.

**Current baseline:** UNVR firmware **6.0.11** (`UNVR4.al324.v6.0.11`) →
`unifi-protect 7.2.105` + `unifi-core 6.0.123` + `node24 24.15.0` (from the
firmware) + `postgresql-14` (pgdg), on `debian:trixie-slim` arm64, run under
qemu-user in rootless Podman on an x86-64 Debian 13 host. 54 repacked debs;
336 packages in the final image.

Entries that only applied to earlier setups (native arm64 under Docker, Debian 11,
firmware 5.1.19) were dropped; they are in git history before `72d1032`.

---

## Firmware extraction (`scripts/fwextract.sh`)

### 1. Selecting packages by Maintainer silently drops dependencies

Upstream repacked only packages whose Maintainer matched `@ubnt.com|@ui.com`.
Ubiquiti is inconsistent about that field, so ten hard dependencies of
`unifi-protect` were dropped: `ai-feature-console` (`unifi-protect-ai`),
`ds`/`ms`/`msr`/`msp`/`mst`/`msf` (bare `Ubiquiti`), `unifi-rclone`
(`uos-fw-dev`), `ubnt-opencv4-libs` (`admin@opencv.org`).

**How it presents:** as an unsatisfiable dependency in Ubiquiti's apt repo.
`unifi-protect` pins `ai-feature-console` to an exact version that no apt suite
publishes, so it looks like the bundled Protect can't be installed. It can; the
extraction lost the package.

**Fix:** match package names as well as maintainers, plus a dependency-closure
pass over `unifi-protect` and `unifi-core`. `FLOCK_KEEP_SCRATCH=1` dumps the
firmware's full package inventory, which settles this kind of question at once.

**Lesson:** when a vendor dependency is unsatisfiable at an exact pin, suspect
the extraction before the repo.

### 2. `dpkg-repack` exits 0 on failure, leaving missing or truncated debs

`dpkg-repack` prints `problems found processing <pkg>, the package may be broken`
and **exits 0** when `dpkg-deb --build` fails. An interrupted run can also leave a
control-only stub (`debian-binary` + `control.tar.xz`, no `data.tar`).

**How it presents:** a missing package doesn't present at all; the image just
lacks it (`unvr-al324-base-files`, 469 files, was absent from every image for
two firmware generations). A stub fails ~15 minutes into the image build with
`This is not a valid DEB archive, missing 'data.tar' member`, which looks like a
build problem, not a bad file.

**Fix:** after each repack, require a `.deb` with a `data.tar` member; if any
package fails, abort before touching `firmware/`.

### 3. Stale conffile records live in `/var/lib/dpkg/status`

The firmware rootfs is pruned after installation (no changelogs survive in
`/usr/share/doc`), so dpkg's records name files that no longer exist.
`dpkg-deb` refuses to build a package missing one of its conffiles
(`conffile '/etc/logrotate.d/syslog-ng-base-files' does not appear in package`).

Editing `var/lib/dpkg/info/<pkg>.conffiles` changes nothing: `dpkg-repack` reads
the `Conffiles:` field via `dpkg-query -s`, i.e. from the status database.

**Fix:** back up `status`, strip the missing paths from that package's stanza
(exact string match), repack, restore.

### 4. usrmerge: the same file twice in one deb aborts the whole install

`/lib`, `/bin` and `/sbin` are symlinks into `/usr`. `systemd-networkd-fallbacker`
and `ubnt-sfp-handler` list a unit under both `/lib/...` and `/usr/lib/...`;
`dpkg-repack` copies both, and dpkg aborts the **entire batch** with
`unable to install new version of '/usr/lib/systemd/system/sfpd.service': No such
file or directory`. Duplicated *directories* (17 packages) are harmless.

**Fix:** both packages are dropped. Nothing depends on them and the appliance
masks both. If another package ever duplicates a *file*, de-duplicate its `.list`
by realpath instead of dropping it.

### 5. Smaller fixes

- binwalk ≥ 2.3 refuses to run extractors as root without `--run-as=root`.
  binwalk v3 (Rust) uses different output paths; the script checks for
  `_firmware.bin.extracted/squashfs-root` and stops with an error.
- `set -e` + a cleanup `rm` glob that matched nothing aborted the run after the
  800 MB download. Now `rm -f` per pattern, and the download is kept until the
  run succeeds.

---

## Image build (`Containerfile`)

### 6. `COPY static_files/ /` fails on a usrmerge base

`COPY` refuses to descend into the `/lib` and `/sbin` symlinks
(`cannot copy to non-directory: …/lib`). The trees behind a symlink are copied
to their real paths (`static_files/lib` → `/usr/lib`, `static_files/sbin` →
`/usr/sbin`). **A new top-level directory under `static_files/` must be added to
the `COPY` list**, or it is silently not copied.

### 7. The firmware layer's cache key ignores the contents of `firmware/`

The debs are installed from a bind mount, and bind-mount contents are not part
of the cache key. Replacing every deb and rebuilding reported `CACHED` and kept
the previous packages: no error, no hint.

**Fix:** `fwextract.sh` writes `firmware/MANIFEST` (sha256 of `version` and every
deb) after a complete extraction, and the Containerfile `COPY`s it just before
the install. New debs change a copied file, which invalidates the layer.

### 8. PostgreSQL's default `main` cluster made UniFi wipe its accounts on every boot

**How it presents:** after a restart, login fails with "SSO Account locked" or
"too many login attempts". The local account no longer exists, so the login was
forwarded to Ubiquiti's cloud, which answers for whatever cloud account has
that name.

**Cause:** the `postgresql-14` package creates `/etc/postgresql/14/main` as a real
directory (and `static_files/` used to add `pg_hba.conf` to it). UniFi's
`pg-cluster-setup` runs `ln -snf /data/postgresql/14/main/conf
/etc/postgresql/14/main`; with a directory at the target, the link lands *inside*
it, the config never reaches `/data`, and on the next boot `pg-cluster-setup`
sees an empty `conf/` and recreates the cluster.

**Fix:** drop the cluster and its directories at build time; the build fails if
`/etc/postgresql/14/main` exists in the final image. `pg-cluster-setup` generates
the trust rules itself.

---

## Running under qemu-user (x86-64 host)

### 9. qemu-user breaks systemd, sudo, nginx and signals

Each of these first looked like a firmware problem:

| Symptom | Cause | Fix |
|---|---|---|
| PID 1 at 100% CPU, empty journal, `systemctl` hangs | qemu passes a 4-byte buffer for `getsockopt(SO_PEERGROUPS)` and never reports the size needed; systemd retries forever on `ERANGE` | `src/qemu-peergroups-fix.c`, preloaded everywhere, returns `ENOPROTOOPT` |
| `nginx: could not build map_hash` | qemu reports a 32-byte L1 cache line; nginx sizes hash buckets from it | same library reports 64; explicit bucket sizes in `nginx.conf` |
| journald, logind, udevd, tmpfiles … exit 243 / 226 | systemd can't set up credentials or mount namespaces under qemu | `service.d/zz-unvr-nosandbox.conf` |
| `ulp-go` fails until its start limit; setup can't create the owner | setuid has no effect, so `sudo ubnt-tools id` never becomes root | `/usr/bin/sudo` shim + `unvr-identity.service` |
| `podman stop` waits, then kills everything incl. PostgreSQL | real-time signals are renumbered; `SIGRTMIN+3` never reaches systemd | `stop.sh` runs `systemctl poweroff` inside |
| empty serial number | `ip route get 8.8.8.8` prints nothing without a default route | `ubnt-tools` falls back to any NIC and persists the serial |
| `ss` inside the container: `Cannot open netlink socket` | qemu doesn't support the netlink interface `ss` uses | run `ss` on the host (host networking) |

### 10. `bootup-*-invoke` must stay masked; `ubnd` is masked too

These hardware bring-up units (LEDs, fans, drive bays) were masked upstream
because they can erase `/srv` when a new container is created. A later rewrite
of the Dockerfile dropped the mask by accident. They are masked in the
Containerfile's final stage.

`ubnd`, the hardware button daemon, restarted every 3 s
(`/dev/input/event0: Permission denied`), costing CPU under qemu. Masked as well.

---

## Storage

### 11. Why storage is faked, and what is still missing

Since UniFi OS 4.1.11 storage state comes over gRPC from `ustate`, backed by the
`ustd` daemons. `fwextract.sh` drops `ustd*.deb`, so that chain is absent;
`static_files/usr/bin/ustorage` is an old-style CLI stub that unifi-core no longer
uses for this.

Reinstalling `ustd` was tried. The daemons come up, but `ustate` reports four
**empty bays**: slot mapping comes from enclosure hardware (i2c `ui-ese`,
`ui-hdd-pwrctl`) no container has. No block device fixes that, because the bay
is the gate, not the disk. If you try it anyway, **mask
`uscsi-reset-wipe.service` before installing**: it is a reset-format monitor
wired to run before local filesystems mount.

What the image does instead (after dciancu's approach): `flockStorageDisk.js`
wraps unifi-core's real `StorageAPIClient` and rewrites only `diskState`,
`flashState` and `spaceState`, so a disk appears in bay 1 with a DATA space
from `/srv`. An earlier attempt that *replaced* the client with a mock hung the
storage pane: the guessed object shape was wrong.

**Still missing:** no `SPACE_TYPE_PRIMARY`, so full-time recording may stay
gated. The UI also reports "Storage state unknown", which blocks power-off and
firmware updates from the web UI.

### 12. The "100 GB minimum" is really ~52 GB

`unifi-protect.service`'s `ExecStartPre` sets `UFP_RECORDING_DISABLED=true` when
`/srv` is ≤ ~52 GB, and `UFP_RECORDING_MOTION_ONLY=true` between ~30 GB and
~100 GB. 100 GB is the threshold for full-time recording, not for starting.

---

## Setup

### 13. The setup wizard may not show the username

With "samba compatible" off, the wizard shows a password-only screen. The
account still gets a fixed username: `root` on firmware 5.1.x, `admin` in
testing with 6.0.11. Check rather than guess:

```bash
podman exec unifi-unvr grep -A3 '^setupData' /data/unifi-core/config/settings.yaml
```

A wrong username is not reported as such; see entry 8 for what failed logins
look like.

---

## Device adoption

Setup: INSTALL.md, "7. Adopting devices"; troubleshooting: TROUBLESHOOTING.md.

### 14. Protect only discovers devices on `br*` interfaces

**How it presents:** unifi-core finds a new device and shows the adoption pop-up
once, but the device never appears in Protect → Devices, and Adopt only opens
Protect's device list. Protect's `discovery.client.log` stays empty.

**Cause:** Protect runs its own discovery, and `getNetworkInterfaces` only keeps
interfaces from its config (`br0`, `eth0`, …) or matching `/^br\d+$/`. With host
networking the LAN is the host's interface (`enp34s0`), so Protect created no
discovery client. unifi-core has no such filter.

**Fix:** Protect reads its config with node-config, which lays the
`NODE_CONFIG` environment variable over the config files. The build saves the
firmware's own list; at every boot `unvr-protect-interfaces.service` adds the
host's default-route interface (from `/proc/net/route`) and writes
`NODE_CONFIG='{"networkInterfaces":[…]}'` for Protect's unit. node-config
replaces lists, so the firmware's list must be repeated; the single quotes keep
systemd from stripping the JSON's double quotes.

### 15. A stateful host firewall drops the replies to discovery

**How it presents:** like entry 14, and tcpdump on the host *does* show the
device's replies (tcpdump sees packets before nftables).

**Cause:** the probe goes to `255.255.255.255:10001`, so conntrack records that
as the connection. The device answers from its own address, which doesn't match,
so the reply counts as a new inbound packet and the default-drop policy drops it.

**Fix:** allow UDP from source port 10001 on the LAN to the ephemeral port range.
The rules in INSTALL.md, "6. Firewall", are tested with discovery, the web UI
and sensor reconnects.

### 16. A changed package list renumbers the service users

**How it presents:** after rebuilding with a shorter base package list and
recreating the container, PostgreSQL fails with `Could not create log file
/var/log/postgresql/postgresql-14-main.log` and systemd result `protocol`
(`Can't open PID file`). Everything that needs the database restart-loops
(`unifi-core`, `ulp-go`, `unifi-directory`, `ucs-agent`, Protect): high CPU,
memory going up and down, no web UI.

**Cause:** system users get their numeric IDs at build time, in install order.
Dropping `openssh-server` and `avahi-daemon` (their `sshd` and `avahi` users)
moved `postgres` from 994 to 996. The database under `/data` stayed owned by
994; `pg_ctlcluster` runs as the data directory's owner, and that user can't
write to `/var/log/postgresql`. Compare `ls -lnd /data/postgresql/14/main` with
`getent passwd postgres`.

**Fix:** `unvr-remap-ids.service` runs before anything uses the volumes. It
keeps the users and groups the volumes were last used with in
`/data/.unvr-emu/`, and when the image gives a name a different ID it re-owns
every file in `/data`, `/srv` and `/persistent` in one pass.

**Volumes from before the record existed** (made with an image without this
service) are recorded as they are on first boot, unless `/data/postgresql`
belongs to a different ID than the image's `postgres`. Then the service refuses
to guess, fails, and nothing comes up. Seed the record from the image the volumes
were made with, then recreate:
```bash
podman images -a                          # the old image: untagged <none>, older than the current one
mkdir -p ~/unvr/data/.unvr-emu
podman run --rm --entrypoint cat <old-image-id> /etc/passwd > ~/unvr/data/.unvr-emu/passwd
podman run --rm --entrypoint cat <old-image-id> /etc/group  > ~/unvr/data/.unvr-emu/group
UNVR_RECREATE=1 ./start.sh
```

---

## Packaging inventory: what is deliberately absent

The image contains no package the appliance doesn't have. Missing on purpose:

| Package | Why |
|---|---|
| `ustd` | needs enclosure hardware; see entry 11 |
| `ubnt-rpsd` | Rapid Provisioning, no purpose off-hardware |
| `kmod`, `kmod-debbox-modules`, `linux-image-*` | the container uses the host kernel |
| `ble-http-transport` | Bluetooth onboarding; use the web wizard |
| `systemd-networkd-fallbacker`, `ubnt-sfp-handler` | entry 4 |
| `postgresql-16` | nothing in the image references PG16; every cluster is `14-{main,protect,apps}` |
| `cron`, `syslog-ng-core`, `iptables`, `mdadm`, `hdparm`, `vim-*`, … | Debian packages from the appliance; nothing depends on them. (No cron is why the console stays on UTC.) |

`/etc/postgresql-conf.d/010-async.conf` (`synchronous_commit = off`) ships with
`unvr-al324-base-files` but nothing includes it, so it has no effect.

## Verifying a build

```sh
img=localhost/unifi-unvr-emu:latest
run() { podman run --rm --entrypoint "$1" "$img" "${@:2}"; }

run dpkg --audit                                    # no output = no broken packages
run cat /usr/lib/unvr-emu-firmware.sha256 | diff - firmware/MANIFEST
run grep -c flockStorageDisk /usr/share/unifi-core/app/service.js
run ls -la /etc/postgresql/14/                      # no main
run dpkg-divert --list                              # sudo and nginx diverted
run cat /etc/ld.so.preload                          # libunvr-qemufix.so

# inspect an intermediate state
podman build --target firmware -t dbg:fw .   # after the debs are installed
podman build --target patched  -t dbg:pt .   # after service.js is rewritten
```
