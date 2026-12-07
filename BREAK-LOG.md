# emu — break log

Everything that had to be fixed to get real UniFi Protect running off-hardware,
and what it cost. The off-hardware guide says this log is the project's real
long-term value, because nobody else keeps one:

> **Record what breaks between Protect releases.** That log is the project's real
> long-term value — nobody else is keeping one.

Entries are newest-first within each section. Each says what broke, how it
presented, and what the fix was — the presentation matters, because most of these
fail with an error pointing somewhere other than the cause.

**Baseline that works:** UNVR firmware **v5.1.19** (built 2026-06-13) →
`unifi-protect 7.1.77` + `unifi-core 5.1.117` + `uos 5.1.4` + `node24 24.8.0` +
`postgresql-14`, on `arm64v8/debian:11`, Docker 29.6.2, cgroup v2, Raspberry Pi
CM4 (aarch64), Debian 13 host.

---

## Upstream repo bugs — `snowsnoot/unifi-unvr-arm64`

Upstream is archived/stale. All three of these are hard stops today; none are
version-specific to our firmware.

### 1. `fwextract.sh` maintainer filter silently drops real dependencies

**Cost: several hours, and a wrong conclusion that nearly changed the design.**

Upstream selects packages to repack with:

```sh
dpkg-query … -f='${package} | ${Maintainer}\n' | grep -E "@ubnt.com|@ui.com"
```

Ubiquiti is not consistent about that field, so this drops **ten hard
dependencies of `unifi-protect`**:

| Package | Maintainer | Matches filter? |
|---|---|---|
| `ai-feature-console` | `unifi-protect-ai` | ✗ |
| `ds`, `ms`, `msr`, `msp`, `mst`, `msf` | `Ubiquiti` *(bare, no domain)* | ✗ |
| `unifi-rclone` | `uos-fw-dev` | ✗ |
| `ubnt-opencv4-libs` | `admin@opencv.org` | ✗ |
| `ai-feature-controller` | `UI AI Team <ai@ui.com>` | ✓ |

**How it presents:** not as a missing file. `unifi-protect` pins
`ai-feature-console (= 1.10.5)` exactly, and that version is published in **no
apt suite** — not `bullseye` (which has 1.8.4 and 1.11.0), not `trixie` (1.11.0
only), and `alpha`/`dev`/`internal` publish no arm64 index at all. So the build
fails at `apt-get install` looking like an unsatisfiable-dependency problem in
Ubiquiti's repo, and the natural conclusion is "the bundled Protect can't be
installed, swap it".

**That conclusion is wrong, and both escape routes are dead ends:**
`uos-deb11-arm64` 7.1.87 has the *same* `= 1.10.5` pin plus
`ai-feature-controller (= 2.0.17)` (repo max 2.0.9); `uos-deb13-arm64` 7.0.104
needs `ai-feature-console (= 1.10.4)` and `ds (<< 2.0.0)`, and trixie has
neither.

**Fix:** widened the filter to match package name as well as maintainer, and
added a dependency-closure pass that repacks anything `unifi-protect` or
`unifi-core` depends on which is installed in the image, regardless of
maintainer. Also added `FLOCK_KEEP_SCRATCH=1`, which dumps the full installed
inventory — 431 packages with versions and maintainers — because that inventory
is what settles this class of question in one look.

**Lesson:** when a vendor dependency is unsatisfiable at an exact pin, suspect
the extraction before suspecting the repo.

### 2. `sudo binwalk -e` aborts on any current binwalk

binwalk ≥ 2.3 refuses to run its third-party extractors as root without an
explicit opt-in:

```
Extractor Exception: Binwalk extraction uses many third party utilities …
use '--run-as=root' (binwalk itself must be run as root).
```

**Fix:** `sudo binwalk --run-as=root -e`. Verified against binwalk 2.4.3 on
Debian 13. (Binwalk v3 is a Rust rewrite with different output paths; if a distro
ships it, `_firmware.bin.extracted/squashfs-root` will not exist and the script
needs more than this fix. Guarded with an explicit check and error.)

### 3. `set -e` plus unmatched globs aborts *after* the 754 MB download

Upstream's cleanup is a bare `rm ble-http-transport*.deb kmod*.deb …`. If any
pattern matches nothing, `rm` returns non-zero, `set -e` kills the script, and
the download is discarded.

**Fix:** loop with `rm -f` per pattern. Separately, made the download reusable
across failed runs — the script now only clears the extraction tree, never the
`.bin`. This paid for itself immediately when bug 2 hit.

### 4. Dockerfile: `deb.nodesource.com/setup_16.x`

Node 16 is long EOL; the setup script exits non-zero and fails the build. It is
also unnecessary — the firmware ships `node20` and `node24` as debs, and
`unifi-protect` 7.1.77 requires `node24 >= 24.8.0`.

**Fix:** removed the line entirely.

### 5. Dockerfile: `pg_dropcluster --stop 9.6 main`

Nothing pulls PostgreSQL 9.6 any more — it survives only as an *alternative* to
`postgresql-14` in `ucs-agent` and `unifi-directory`, and apt picks 14. The
command then fails on a non-existent cluster and kills the build.

**Fix:** made it conditional on a 9.6 cluster actually existing.

---

### 5a. `fwextract.sh` deletes `ustd` — which breaks storage entirely

**Prior art: this is already solved elsewhere, by a different route.**
[dciancu/unifi-protect-unvr-docker-arm64#23](https://github.com/dciancu/unifi-protect-unvr-docker-arm64/issues/23)
identified that "since UniFi OS 4.1.11 (and up) storage management has been moved
completely to gRPC `ustate` (`ustate-exporter` package)". That issue and its
follow-up [#26](https://github.com/dciancu/unifi-protect-unvr-docker-arm64/issues/26)
are **closed and fixed** — dciancu bypasses `ustate` entirely by `sed`-ing
unifi-core's bundle to swap the real gRPC client for a mock:

```
import {StorageAPIClient} from '@ubnt/unifi-protobufs/.../api_grpc_pb.js'
  ->  import {StorageAPIClient} from './mockStorageAPIClient.js'
```

The mock shells out to `df -B1 /srv` and synthesises space figures. **If you just
want working storage in a container, use that approach** — it is proven and it
produces a populated Storage Manager.

What follows is a *different* route to the same problem — restoring the real
daemon rather than mocking its client. It is more faithful, currently less
complete, and it identifies the underlying cause in upstream's own cleanup line.

Upstream's `fwextract.sh` ends with:

```sh
rm ble-http-transport*.deb kmod*.deb linux-image*.deb ubnt-rpsd*.deb ustd*.deb
```

`ustd` — *"UStD contains status management for all unifi consoles"* — provides:

| Ships | Role |
|---|---|
| **`usdbd.service`** | the **sdb daemon**, serving `/run/ustd.sock` |
| **`/usr/bin/ustorage`** | the **real** binary (349 KB), which upstream overwrites with a 1115-byte fake shell script |
| `usd.service`, `uhwd.service` | hardware/disk probing |
| `uscsi-*.service`, `99-ustd.rules` | disk management and udev hooks |

**The broken chain:**

```
Protect ──gRPC peripheralState──► unifi-core ──► ustate (ustated) ──► sdb ──► ✗ nothing
```

`ustated` fails with **`failed to init sdb client: can not prepare connect`**,
Protect logs gRPC **code 14 (UNAVAILABLE)** in a permanent retry loop,
`storage_peripherals` stays empty, and the UI reports no storage.

Upstream's fake `ustorage` is a **CLI** answering `disk`/`space`/`config`
subcommands — the interface of an *older* ustorage. `unifi-core` 5.1.117 talks
**gRPC** (`PeripheralState` appears 171× in its bundle, with error strings like
`Received UNSPECIFIED type for … from ustorage`). The stub cannot satisfy it.

**Fix — install `ustd` and start its daemons:**

```bash
# mask the disk-management units FIRST; this works before the units exist, and
# dpkg's `systemctl preset` will then refuse to enable them
systemctl mask uscsi-reset-wipe.service uscsi-rescan.service uscsi-disk-ready.service
apt-get install -y /path/to/ustd_*.deb
systemctl daemon-reload
systemctl start usdbd ustated usd uhwd
```

**Result:** `ustated` starts clean (`Registered filesystem poller for /`),
`/run/ustd.sock` appears, and Protect's storage log goes from a continuous
code-14 retry loop to **`Starting SpaceState stream` / `Starting PeripheralState
stream` and then silence** — measured at 0 new log lines over 45 s, against
constant churn before.

⚠️ **Why the masking matters.** `uscsi-reset-wipe.service` is a *"Reset-format
Monitor"* with `WantedBy=local-fs-pre.target` — enabling it wires it to run at
every boot, before local filesystems mount. On real hardware its trigger is a
physical reset signal; in a container that trigger is absent, but on a host whose
only disk holds the project, Docker's store and Protect's data, that is not a
risk worth taking on trust. Masking first is verified to work — the install logs
`Failed to preset unit: Unit file … is masked`. The udev rule
(`99-ustd.rules`) runs `uhardware block prob` on `sd*` add/remove, which is a
probe; the SSD was verified byte-intact (label, UUID, ext4, contents) afterwards.

**Still unsolved: no `SPACE_TYPE_PRIMARY`.** With all four daemons up, `ustate`
correctly models the chassis but finds no disks:

```json
{"disks":[{"slot":1,"state":"DISK_STATE_EMPTY_SLOT"}, …4 slots…],
 "spaces":[{"device":"overlay","info":{"type":"SPACE_TYPE_ROOT", …}}]}
```

Four bays because `/usr/lib/version` reads `UNVR4.al324` — ustd models a 4-bay
UNVR. `/dev/sda` is visible in the container but is not mapped to a bay: slot
mapping comes from enclosure hardware (i2c `ui-ese`, `ui-hdd-pwrctl`) that a
container does not have. Protect needs a **primary** space for recording, and
only a root space exists.

**Next avenue:** make a block device appear *in a slot* — either by faking the
enclosure interface, or by finding what `uhardware block prob` keys on. The
`ustd` Python modules are compiled `.so` (cpython-39-aarch64), so this needs
binary analysis. Worth reporting the findings above to issue #23 regardless: the
`ustd` deletion is the root cause, and that is new information.

---

## Platform / host

### 6. Docker 28+ — `data-root` no longer moves image storage

**Cost: would have silently filled the boot media.**

Docker 29 defaults to the **containerd snapshotter**
(`Storage Driver: overlayfs`, `driver-type: io.containerd.snapshotter.v1`), and
under it **image layers live in containerd's root, not Docker's `data-root`**.

**How it presents:** it doesn't. `docker info` reports the `Docker Root Dir` you
configured, and looks correct. Measured here: with `data-root` correctly set to
`/mnt/flock/docker`, one base-image pull put **184 MB into `/var/lib/containerd`**
on the boot media while `data-root` stayed at 212 KB.

**Fix:** move both roots —

```jsonc
// /etc/docker/daemon.json
{ "data-root": "/mnt/flock/docker" }
```
```toml
# /etc/containerd/config.toml
root = "/mnt/flock/containerd"
```

Write `daemon.json` **before the first daemon start** and `/var/lib/docker` is
never created at all.

**Verify with a pull, never with `docker info`:**
`df -h / /mnt/flock; docker pull alpine; df -h / /mnt/flock`.

### 7. `nofail` mounts + Docker = silent split-brain

If the storage volume is mounted `nofail` (correct, so a missing disk doesn't
strand the host at boot) and it is absent, `/mnt/flock` is just an empty
directory on the root filesystem — and Docker cheerfully recreates its store
*underneath the mountpoint*, filling the boot media.

**Fix:** make both services refuse to start instead.

```ini
# /etc/systemd/system/docker.service.d/10-flock-storage.conf
# /etc/systemd/system/containerd.service.d/10-flock-storage.conf
[Unit]
RequiresMountsFor=/mnt/flock
```

**The `containerd.service` drop-in matters as much as the Docker one** — per
entry 6, that is where the images actually are.

### 8. cgroup v2: drop the read-only cgroup bind mount

Upstream's run invocation includes `-v /sys/fs/cgroup:/sys/fs/cgroup:ro`, and the
off-hardware guide documents the resulting failure —
`Failed to allocate manager object: Read-only file system` — with a fix of
rebooting into cgroup v1 via `systemd.unified_cgroup_hierarchy=0`.

**On a cgroup v2 host that bind mount is the *cause*.** Docker 29 sets cgroups up
correctly by itself.

**Fix:** omit the flag. systemd came up as PID 1 first try, no error, no kernel
parameter, no reboot. The guide's cgroup v1 workaround was not needed.

### 9. `STORAGE_DISK` is vestigial — and dangerous to guess at

Upstream's documented `docker run` passes `-e STORAGE_DISK=/dev/sda1`. **Nothing
in the repo or the built image reads it**, and upstream's own
`docker-compose.yml` omits it.

On a single-disk host, `/dev/sda1` is likely to be the disk holding the project,
Docker, and everything else. **Omit it.**

### 10. `docker stop` SIGKILLs systemd

Default 10 s grace is not enough for systemd plus PostgreSQL on slow storage;
the container exits **137**. Harmless here (PostgreSQL is crash-safe and
recovered cleanly), but use `docker stop -t 30` for a clean shutdown.

---

## Protect behaviour

### 11. The setup wizard hides the username — it is `root`

**Cost: a full teardown and rebuild.**

If "samba compatible" is off, the setup wizard shows a **password-only** screen
titled *"Set Console password"* with no username field. The account is still
created with a fixed username, and there is **no default account to fall back
on** — UniFi OS creates only what the wizard makes.

From `unifi-core`'s own code: the username field renders only when
`sambaCompatible` is set (`sambaCompatible && l("localUsername")`), and the
server side hardcodes `user: 'root'` / `username:"root"`.

**How it presents:** `POST /api/auth/login` returns **403**, repeatedly, for any
username you guess. A 403 rather than 401 reads like a lockout, so the natural
assumption is a rate limit or a wrong password — when in fact the username simply
does not exist.

**Log in as `root`.** `auth.log` records the attempted username and the real
reason, and is worth reading before retrying.

### 12. The 100 GB storage requirement is really ~52 GB

The guides state Protect "refuses to start with less than 100 GB free". What the
code does, in `unifi-protect.service`'s `ExecStartPre`:

- `UFP_RECORDING_DISABLED=true` when `/srv` is **≤ 54,683,238 KB (~52 GB)**
- `UFP_RECORDING_MOTION_ONLY=true` when `/srv` is between ~30 GB and ~100 GB

So 100 GB is the threshold for **full-time recording**, not for starting.
Protect starts and runs below it, with recording degraded or disabled.

### 13. Cosmetic, unresolved

- `unable to resolve host <hostname>` in logs — the container's hostname has no
  `/etc/hosts` entry. Harmless so far.
- `unifi-core` probes an interface named `enp0s1`, which does not exist on this
  host (`eth0`). Same family as the off-hardware guide's `enp0s2` note. No
  observed impact on adoption or streaming.
- Container hostname drifts across boots (`pi4cm` → `UNVR` → `unifi-emu`).
- Build warns `failed to read current commit information with git rev-parse` —
  the project is not a git repository yet.

---

## Firmware v6.0.11 bring-up — build and packaging

**Scope:** the v6.0.11 bring-up — the firmware payload, the repack pipeline and
the image build — which supersedes the v5.1.19 / Debian 11 baseline described in
the sections above. Written 2026-10-20.

Files involved: `Dockerfile`, `docker-compose.yml`, `.gitignore`, `.dockerignore`,
`scripts/fwextract.sh`, `NOTES.md`, `static_files/etc/apt/preferences.d/99nginx`,
and `static_files/lib/systemd/system/fix-protect-perms.service` (mode 755 → 644,
so systemd stops warning about an executable unit).

**State this section describes:**

| Component | Value |
|---|---|
| Firmware image | `UNVR4.al324.v6.0.11.dd9ab55.260930.0750` (`firmware.bin`, 801 MB on disk) |
| Protect | `unifi-protect 7.2.105` |
| Core | `unifi-core 6.0.123` |
| OS | Debian 13 `trixie-slim`, arm64 payload only |
| PostgreSQL | `postgresql-14 14.24` + `14-pgvector` from pgdg (installed natively, not repacked) |
| Node | `node24 24.15.0`, taken from the firmware payload |
| Repack | 61 packages selected, 54 shipped, 336 installed in the final image |
| Firmware inventory | 429 packages installed on the real UNVR (see `cache/fwextract/all-installed-packages.txt`) |

Build time on the reference x86_64 host with QEMU/binfmt (`FROM --platform=linux/arm64`):
**~14 min** for the deb-install layer, **~2.5 min** for image export. Every other
layer is seconds. That cost is what makes the two silent-failure entries below
expensive.

### 14. A repacked `.deb` can be a control-only stub, and the build blames itself

**Cost: one wasted 15-minute build cycle per occurrence.**

`firmware/ulp-go_1.14.7+19_arm64.deb` was 2,208 bytes and contained:

```
debian-binary
control.tar.xz      ← no data.tar.xz
```

**How it presents:** deep inside the `firmware` stage, after `apt-get update`
and a partial unpack:

```
E: This is not a valid DEB archive, missing 'data.tar' member
E: Could not read meta data from /var/tmp/firmware/ulp-go_1.14.7+19_arm64.deb
E: Sub-process /usr/bin/dpkg returned an error code (1)
```

Nothing points at the *file*. The natural first guess — the `*` glob, the bind
mount, `--force-confnew`, a buildkit bug — is wrong.

**Cause:** `dpkg-repack` writes the control archive, then builds `data.tar`. If
the run is interrupted between the two (disk pressure, an OOM kill, `set -e` in
an enclosing loop) the half-written `.deb` survives and is a structurally valid
`ar` archive. `firmware/` is gitignored, so nothing notices: the file simply
sits in the build context, timestamped later than its neighbours.

**Fix:** re-run the repack, and validate every produced archive. A package
without a `data.tar` member is never valid:

```sh
ar t firmware/<pkg>.deb | grep -q '^data\.tar' || echo "BAD: <pkg>"
```

`dpkg-deb --contents <deb>` also rejects them (exit 2) if `ar` is unavailable.
Both checks are now in `fwextract.sh`.

### 15. `fwextract.sh` reports success after a failed repack — and silently loses whole packages

**Cost: one entire package (469 files) missing from every image built so far,
invisible for two firmware generations.**

The loop is `sudo dpkg-repack … ; done < packages.txt` under `set -e`, which
looks safe. It is not: when `dpkg-deb --build` fails, `dpkg-repack` prints
`problems found processing <pkg>, the package may be broken` **and exits 0**.
`set -e` never fires, no `.deb` is produced, and `mv ./*.deb …` moves whatever
happens to exist.

**What it lost:** `unvr-al324-base-files` (469 files: systemd drop-ins,
`/etc/sysctl.d`, `/etc/default` overrides, `/usr/sbin` helpers, udev rules,
initramfs hooks). It was present in `packages.txt`, so the script *intended* to
repack it. 409 of its 469 paths were absent from every image.

**How it presents:** not at all, from the build. It took a full inventory diff
(firmware `dpkg-query` output vs the image's) to see it:

| Side | Packages |
|---|---|
| firmware image | 429 |
| built image (before this fix) | 340 |
| built image (after) | 336 |

**Fix:** validate each output and fail the run before moving anything, so a
partial `firmware/` can never masquerade as a good one:

```sh
deb=$(ls -1 -- "${pkg}"_*_arm64.deb 2>/dev/null | head -n1 || true)
if [[ -z "$deb" ]]; then                                    failed+=("$pkg")
elif ! ar t "$deb" | grep -q '^data\.tar'; then             failed+=("$pkg")
fi
…
(( ${#failed[@]} )) && { printf '       %s\n' "${failed[@]}" >&2; exit 1; }
```

The guard proved itself immediately: on the next run it aborted with
`ERROR: 1 package(s) did not repack cleanly: unvr-al324-base-files` and left the
previously good 55 debs in place instead of half-overwriting them.

### 16. Stale conffile records live in `/var/lib/dpkg/status`, not in `info/*.conffiles`

**Cost: two failed attempts, each caught only by running the repack.**

With the guard from entry 15 in place, `unvr-al324-base-files` still failed:

```
dpkg-deb: error: conffile '/etc/logrotate.d/syslog-ng-base-files' does not appear in package
dpkg-repack: error: dpkg-deb --build … subprocess returned exit status 2
```

The package lists 38 conffiles; one of them does not exist on disk. Obvious fix:
filter the missing path out of `var/lib/dpkg/info/unvr-al324-base-files.conffiles`.
That changed nothing, because **`dpkg-repack` runs `dpkg-query -s` and parses the
`Conffiles:` field from the status database**. The `info/*.conffiles` file is
not consulted at all.

**Why the record is stale:** the firmware rootfs is pruned after installation.
Evidence: `/usr/share/doc` holds **408** package directories, and **zero** of
them contain a `changelog*` file (all still carry `copyright`). Debian packages
routinely list those changelogs, so dpkg's records inevitably point at files the
image build deleted. `unvr-al324-base-files` just happens to be the one package
where a *conffile* was pruned — its `/etc/logrotate.d/syslog-ng-base-files`.

**Fix:** edit the status database (backup → strip the missing paths from that
package's stanza → repack → restore), matching on exact strings, since the paths
contain `@ . -`:

```sh
sudo awk -v target="$pkg" '
  NR == FNR            { skip[$0] = 1; next }
  /^Package: /         { pkg = $2; inconf = 0 }
  /^Conffiles:/        { inconf = 1 }
  /^$/                 { inconf = 0 }
  inconf && pkg == target && ($1 in skip) { next }
  { print }
' - "$status"
```

Result: a 56 KB deb, 467 files, 37 conffiles — the two pruned paths correctly
absent, matching what the appliance actually ships.

### 17. usrmerge: the same *file* twice in one deb aborts the entire batch install

**Cost: a second 15-minute build, then a package audit to decide what to drop.**

Two packages failed with, of all things, `ENOENT` on a file whose directory
exists:

```
dpkg: error processing archive …/systemd-networkd-fallbacker_0.5.1_arm64.deb (--unpack):
 unable to install new version of '/usr/lib/systemd/system/systemd-networkd-fallbacker@.service': No such file or directory
dpkg: error processing archive …/ubnt-sfp-handler_1.0-10+g633447e873a0_arm64.deb (--unpack):
 unable to install new version of '/usr/lib/systemd/system/sfpd.service': No such file or directory
```

**Cause:** on this rootfs, `/lib`, `/bin` and `/sbin` are symlinks into `/usr`,
and the `.list` of these packages names the unit **twice** — `/lib/systemd/system/sfpd.service`
*and* `/usr/lib/systemd/system/sfpd.service`. `dpkg-repack` copies `.list`
entries verbatim, so the resulting deb carries both, and dpkg aborts the whole
batch (not just the one package).

Not all duplicates are fatal, which is what made the first diagnosis wrong:

| Duplicate kind | Packages | Effect |
|---|---|---|
| `./lib/` + `./usr/lib/` **directories** | 17 of 56 | harmless |
| the same **file** under both trees | 2 of 56 | kills the install |

**Are they needed?** No, on four independent grounds:

- nothing `Depends`/`Recommends`/`Suggests` either package (only their own
  stanzas mention them),
- nothing references `sfpd`, `sfpd-cli` or `systemd-networkd-fallbacker` except
  their own units,
- on the appliance **both are masked** — `*.wants/* -> /dev/null`,
- `systemd-networkd-fallbacker@.service` has `Requires=systemd-networkd.service`,
  and `systemd-networkd` is **not installed** in this image at all.

**Fix:** drop both in `fwextract.sh` next to the existing exclusions. Their
private libraries leave with them (`libi2c0`, `libevent-2.1-7t64`, `libnl-3-200`,
`libnl-route-3-200`); `dpkg --audit` stays clean.

Worth knowing for a future firmware bump: `ubnt-sfp-handler`'s postinst had
**enabled** `sfpd.service` in our image (unlike the appliance, which masks it),
so it was restart-looping against hardware that isn't there. Dropping it removes
that churn.

If another package ever duplicates a file this way, the correct fix is
de-duplicating the `.list` by realpath, not dropping the package.

### 18. `openssh-server` was never installed, so the `sshd_config` sed had nothing to edit

**Cost: one build cycle, and a masked bug that had never been reached.**

```
sed: can't read /etc/ssh/sshd_config: No such file or directory
```

This appeared the first time the `patched` stage was ever *reached* — the
corrupt `ulp-go` deb (entry 14) had been failing the stage before it. `/etc/ssh`
contained only `ssh_config.d`, from `openssh-client`.

**How we know it was an omission:** the line being sed'd is

```sh
sed -i "s|#PermitRootLogin prohibit-password|PermitRootLogin yes|g" /etc/ssh/sshd_config
```

`#PermitRootLogin prohibit-password` is **Debian's stock** `sshd_config` text; the
real UNVR config has it uncommented as `yes`. So the intent was always to have
Debian's `openssh-server` installed.

**Fix:** add `openssh-server` to the base apt list.

**Side effect to be aware of:** its postinst generates host keys at install time,
so `/etc/ssh/ssh_host_*_key` are baked into the image and shared by every
deployment. That needs a first-boot `ssh-keygen -A` unit if it ever matters.

**This fork:** `openssh-server` and the sed are gone again, on purpose. With
host networking sshd fights the host's for port 22, and shared baked-in host
keys plus `PermitRootLogin yes` is not something to put on a LAN. `ssh` is
masked and host keys deleted in case a firmware package pulls it in. Use
`podman exec`.

### 19. `COPY static_files/ /` cannot work under BuildKit

**Cost: one build cycle; a classic-builder-vs-BuildKit difference.**

```
ERROR: cannot copy to non-directory: /var/lib/docker/buildkit/containerd-overlayfs/cachemounts/buildkit…/lib
```

`static_files/` mirrors the container root — including `lib/systemd/system/…`
and `sbin/ubnt-tools`. On this base `/lib` and `/sbin` are **symlinks** to
`usr/lib` and `usr/sbin`, and BuildKit refuses to descend into a symlinked
directory. The legacy builder followed symlinks, which is why the pre-BuildKit
builds worked.

**Fix:** map the trees behind a symlink to their real paths, and keep the rest:

```dockerfile
COPY static_files/usr /usr
COPY static_files/lib /usr/lib
COPY static_files/sbin /usr/sbin
COPY static_files/etc /etc
```

Consequence to remember: **a new top-level directory under `static_files/` must
be added to that list**, or it is silently not copied.

### 20. Buildx attestations make `--platform` fail on the classic image store

**Cost: one diagnosis detour; it breaks `docker compose up` outright.**

With the daemon on the classic `overlayfs` store, an image built by default
settings behaves like this:

| Command | Result |
|---|---|
| `docker run unifi-unvr-emu:latest uname -m` | `aarch64` (works) |
| `docker run --platform linux/arm64 unifi-unvr-emu:latest …` | `Unable to find image locally … pull access denied` |
| `docker create --platform linux/arm64 …` | same |

Buildx attaches a **provenance attestation** by default, so the export is a
manifest *list*. The classic store cannot resolve a platform out of a local
index, treats `--platform` as a registry request, and tries to pull a name that
only exists locally.

**Fix:** drop the attestations so the image is a plain single-manifest arm64
image. In `docker-compose.yml`:

```yaml
    build:
      provenance: false
      sbom: false
```

or, for a manual build, `docker build --provenance=false …`. **A plain
`docker build` recreates the index and `platform:`/`--platform` starts failing
again.** (Switching the daemon to the containerd image store also fixes it, and
is the better long-term answer.)

**This fork:** Docker-only; `docker-compose.yml` is gone. `podman build` writes
a plain image and `podman run` needs no `--platform`.

### 21. The firmware layer's cache key ignores the contents of `firmware/`

**Cost: a rebuild that silently keeps the old packages.**

```dockerfile
RUN --mount=type=bind,source=firmware,target=/var/tmp/firmware,ro \
    apt-get update && apt-get -y install … /var/tmp/firmware/*.deb …
```

BuildKit does **not** hash bind-mount sources into the cache key (it warns about
this). Replacing every `.deb` in `firmware/` and rebuilding therefore reports
`CACHED` for this layer and installs the *previous* payload — no error, no hint.

**Fix:** force that layer explicitly after regenerating `firmware/`:

```sh
docker build --no-cache-filter firmware -t unifi-unvr-emu:latest .
```

The only other thing that invalidates it is `COPY firmware/version` changing
(it sits directly above), i.e. a firmware bump. Treat "`firmware/` changed but
version didn't" as a case that needs `--no-cache-filter`.

**Fixed in this fork:** `fwextract.sh` writes `firmware/MANIFEST` (sha256 of
`version` and every deb) after a complete extraction, and the Containerfile
`COPY`s it right before the install. Any change to the debs changes a copied
file, which invalidates the layer like any other `COPY`. No flag to remember.
A hand-edited `firmware/` needs the MANIFEST regenerated (see README).

### 22. The `bootup-*-invoke` mask was dropped by the Debian 13 rework

**Cost: nothing yet, but a data-loss risk on `/srv`.**

snowsnoot masked `bootup-top-invoke` and `bootup-bottom-invoke` in `fd0c292`,
"to prevent from erasing /srv on new container creation". The Debian 13
rework (`00e8b49`) rewrote the Dockerfile and left the mask out, while
COMPATIBILITY.md kept describing the units as masked.

**Fix:** masked again in the Containerfile's final stage.

### 23. PostgreSQL's default `main` cluster makes UniFi wipe its accounts on every boot

**Cost: the console owner account, repeatedly; looked like a login lockout.**

The `postgresql-14` package creates `/etc/postgresql/14/main` (a real
directory) at install time, and `static_files/etc` used to add
`main/pg_hba.conf` to it. UniFi's `pg-cluster-setup` then runs
`ln -snf /data/postgresql/14/main/conf /etc/postgresql/14/main`; with a real
directory at the target, `ln` puts the link *inside* it. The cluster config
never reaches `/data`, so on the next boot `pg-cluster-setup` sees an empty
`conf/` and recreates the main cluster, deleting all UniFi OS accounts. The
login then gets forwarded to Ubiquiti's cloud, which answers with "SSO Account
locked" for whatever cloud account has that name.

The old `data_directory` sed edited exactly that directory's
`postgresql.conf`, which only hid the problem.

**Fix:** drop the cluster and its directories at build time, delete
`static_files/etc/postgresql/14/main/pg_hba.conf` (`pg-cluster-setup`
generates the same trust rules), and fail the build if
`/etc/postgresql/14/main` exists in the final image.

### 24. qemu-user on an x86-64 host

**Cost: most of the port; each presented as a firmware problem.**

Running the arm64 payload under qemu-user (binfmt, `F` flag) instead of on
arm64 hardware hit these, all fixed or worked around in the image:

| Symptom | Cause | Fix |
|---|---|---|
| PID 1 at 100% CPU, empty journal, `systemctl` hangs | qemu passes a 4-byte buffer for `getsockopt(SO_PEERGROUPS)` and never reports the size needed; systemd retries forever on `ERANGE` | `src/qemu-peergroups-fix.c`, preloaded everywhere, returns `ENOPROTOOPT` |
| `nginx: could not build map_hash` | qemu reports a 32-byte L1 cache line, nginx sizes hash buckets from it | same library reports 64; explicit bucket sizes in `nginx.conf` |
| journald, logind, udevd, tmpfiles … exit 243 / 226 | systemd can't set up credentials or mount namespaces under qemu | `service.d/zz-unvr-nosandbox.conf` |
| `ulp-go` fails until its start limit; setup can't create the owner | setuid has no effect, `sudo ubnt-tools id` never becomes root | `/usr/bin/sudo` shim + `unvr-identity.service` |
| `podman stop` waits, then kills everything incl. PostgreSQL | real-time signals are renumbered; `SIGRTMIN+3` never reaches systemd | `stop.sh` runs `systemctl poweroff` inside |
| empty serial number | `ip route get 8.8.8.8` prints nothing without a default route | `ubnt-tools` falls back to any NIC, persists the serial |
| `ss` inside the container: `Cannot open netlink socket` | qemu doesn't support the netlink interface `ss` uses | run `ss` on the host (host networking) |

---

### Packaging inventory — what is deliberately absent

The image is a strict subset of the firmware: it contains **no package the
appliance doesn't have**. The reverse diff is empty. Everything missing is either
excluded on purpose or irrelevant to a container.

| Package | Why it is not in the image |
|---|---|
| `ustd` | needs enclosure hardware (`i2c ui-ese`/`ui-hdd-pwrctl`); reports 4 empty bays. Replaced by the `flockStorageDisk.js` decorator — see entry 5a |
| `ubnt-rpsd` | Rapid Provisioning, no purpose off-hardware |
| `kmod` / `kmod-debbox-modules` | kernel module tooling; container shares the host kernel |
| `linux-image-4.19.152-alpine-unvr` | the appliance's kernel |
| `ble-http-transport` | Bluetooth transport (no radio) |
| `systemd-networkd-fallbacker` | entry 17 |
| `ubnt-sfp-handler` | entry 17 |
| `postgresql-16`, `postgresql-client-16` | present in firmware, but nothing in the image references PG16 — no `/etc/postgresql/16`, no `cluster@16` units; every cluster is `14-{main,protect,apps}` |
| `python3-requests`/`certifi`/`chardet`/`idna`/`urllib3`, `python3-systemd`, `syslog-ng-core`, `cron`, `cifs-utils`, `iptables`, `mdadm`, `sg3-utils`, `hdparm`, `vim-*`, `htop`, `wget`, `gnupg`, … | Debian comfort packages from the appliance's installed set; no `Depends` requires them and nothing in `/etc` or the unit files references them |

`dpkg --audit` is clean and nothing is left unconfigured, which is the evidence
that none of the above are hard dependencies.

One inert leftover worth knowing about: `/etc/postgresql-conf.d/010-async.conf`
(`synchronous_commit = off`, `wal_writer_delay = 10000ms`) is now installed with
`unvr-al324-base-files`, but no config in the image `include`s that directory,
so it has no effect. If it is ever wired in, it is a large
durability/throughput trade.

### Rebuilding from scratch

```sh
# 1. repack the firmware payload, in a throwaway container
#    (FLOCK_KEEP_SCRATCH=1 keeps ./cache and reuses the download next time)
./extract-firmware.sh https://fw-download.ubnt.com/data/unifi-nvr/103b-UNVR-6.0.11-4a40c99d-9c96-4b76-9962-331648d35fdb.bin

# 2. build; the new firmware/MANIFEST invalidates the deb layer by itself
podman build -t localhost/unifi-unvr-emu:latest .
```

`firmware/` is gitignored, and `.containerignore` deliberately keeps it in the
build context (the `RUN --mount` sources from there).

### Verifying a build

```sh
# every archive is complete
for d in firmware/*.deb; do ar t "$d" | grep -q '^data\.tar' || echo "BAD: $d"; done

img=localhost/unifi-unvr-emu:latest
run() { podman run --rm --entrypoint "$1" "$img" "${@:2}"; }

# installed set, and no broken deps
run dpkg-query -W -f='${Package}\n' | wc -l
run dpkg --audit

# which payload the image was built from (must match firmware/MANIFEST)
run cat /usr/lib/unvr-emu-firmware.sha256 | diff - firmware/MANIFEST

# storage shim, no default "main" cluster, wrappers in place
run grep -c flockStorageDisk /usr/share/unifi-core/app/service.js
run ls -la /etc/postgresql/14/                     # no main
run dpkg-divert --list                             # sudo and nginx diverted
run cat /etc/ld.so.preload                         # libunvr-qemufix.so

# inspecting an intermediate state
podman build --target firmware -t dbg:fw .   # stops after the debs are installed
podman build --target patched  -t dbg:pt .   # stops after service.js is rewritten
```

---

## Cost summary

| Failure | Presented as | Actually |
|---|---|---|
| Maintainer filter | unsatisfiable apt dependency in Ubiquiti's repo | our extraction dropped 10 packages |
| Setup wizard username | login lockout / wrong password | username `root`, never shown |
| `data-root` | correctly configured storage | images going to containerd's root |
| cgroup bind mount | needing a cgroup v1 reboot | the bind mount was the cause |
| `set -e` + globs | download failure | cleanup glob matched nothing |

Four of five pointed somewhere other than the cause. That is the pattern the
camera guide already warns about, in a different domain:

> **when this camera appears broken, the fault has been in the tooling.**
