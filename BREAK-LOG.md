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
