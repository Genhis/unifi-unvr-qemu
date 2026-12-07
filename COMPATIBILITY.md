# Compatibility matrix

**What actually runs when real UniFi Protect boots in this container — which pieces
are the genuine Ubiquiti firmware, which are faked to stand in for absent hardware,
which are patched to survive off-console, and which are gone entirely — with the
consequence of each.**

This is the emu counterpart to
[unifi-guides' conformance matrix](https://github.com/rjmotion/unifi-guides/blob/master/conformance-matrix.md):
that one is about the camera↔controller *protocol*; this one is about the
*console* the protocol runs against. It was written from the `Dockerfile`,
`static_files/`, and [`BREAK-LOG.md`](BREAK-LOG.md) for upstream's documented build
(UNVR firmware v5.1.19 → `unifi-protect 7.1.77` + `unifi-core 5.1.117` +
`uos 5.1.4`, native arm64 on a Raspberry Pi CM4, cgroup v2), not from a live
probe — where a row and the running system disagree, the running system wins.

This fork runs the same payload (now firmware 6.0.11) on **x86-64 under qemu-user
in rootless Podman**. The rows below are updated for that; the extra workarounds
emulation needs are in [qemu-user and rootless](#qemu-user-and-rootless) at the end.
Camera-plane rows (adoption, streaming, PTZ) were measured on native arm64 and
are not yet re-verified under emulation.

## Status legend

| Mark | Meaning |
|---|---|
| 🟢 **Native** | The real Ubiquiti firmware package, running unmodified. |
| 🟠 **Patched** | Real firmware, a line or two changed so it runs without console hardware. |
| 🟡 **Shimmed** | A fake stands in for something that needs hardware the container can't have. |
| ⚪ **Substitute** | A non-Ubiquiti package (Debian / nginx.org / postgresql.org) fills the role. |
| 🔴 **Excluded / inert** | Removed from the image, or present but non-functional without hardware. |

The important line is between 🟢/🟠 (the behaviour is *real*, so anything measured
against it is trustworthy) and 🟡 (the behaviour is *manufactured*, so it proves
only that a gate was satisfied, not that the real thing works).

---

## Core application

| Component | Status | What it is | Implication |
|---|---|---|---|
| `unifi-protect` (7.1.77) | 🟢 Native | The NVR application — adoption logic, recording, the Protect UI, event pipeline | The whole point. Every camera-facing behaviour is the genuine article, so adoption/PTZ/detection measured here are real Protect behaviour, not an approximation. |
| `unifi-core` (5.1.117) | 🟠 Patched | The console API and web layer (`:8443` here, `:443` on hardware) | One import is rewritten (`StorageAPIClient` → `flockStorageDisk.js`); everything else is untouched. The API, auth, and UI are real — only storage *reporting* is decorated. |
| `uos` / `uos-agent` / `uos-discovery-client` | 🟢 Native | UniFi OS layer — device identity, LAN discovery, update orchestration | The console announces and identifies itself as real UniFi OS; discovery and the setup wizard work. |
| `unifi-directory`, `ucs-agent`, `uid-agent` | 🟢 Native | Identity/user directory and console agents (Postgres-backed) | Accounts, sessions, and console state are real. (Setup-wizard username is `root` — see README.) |
| `ai-feature-console` / `ai-feature-controller` | 🟢 Native | On-console smart detection | Object/person/vehicle detection runs for real; those events reach the camera and the UI. |

## Camera & media plane

*This is the half the flock tools imitate — its being native is why the measured protocol is genuine.*

| Component | Status | What it is | Implication |
|---|---|---|---|
| `ds` (device server) | 🟢 Native | The camera-facing controller on `:7442` — adoption handshake, settings suite, PTZ (`ptz1`) | This is the real peer **cuckoo** imitates and **finch** adopts to. The handshake, ack-gating, timeSync ping-pong and PTZ verbs measured off it are authentic. It also self-logs plaintext (guides techniques §1), which is how most of the protocol was read. |
| `ms` / `msf` / `msp` / `msr` / `mst` (unifi-streaming) | 🟢 Native | The media servers that receive the `extendedFlv` push on `:7550`, mux and record it | Streaming is real end to end: a G5 PTZ pushes three channels and they record. finch's stream is validated against these, not a mock. |
| `ubnd`, `msf` proxying, snapshot upload (`:7444`) | 🟢 Native | Device-management daemon and the snapshot upload endpoint | Snapshots round-trip for real; the management channel behaves as on hardware. |

## Runtime & platform

| Component | Status | What it is | Implication |
|---|---|---|---|
| `systemd` (PID 1) | ⚪ Substitute (Debian) | Init inside the container | Boots the firmware's units on a stock Debian systemd. On a **cgroup-v2** host you must *omit* the read-only `/sys/fs/cgroup` mount or PID 1 dies (`Failed to allocate manager object`) — see BREAK-LOG §8. |
| `node24` / `node20` | 🟢 Native | The JS runtimes protect/core require (`node24 ≥ 24.8.0`) | Shipped by the firmware itself; the old nodesource Node 16 install was dropped as EOL and unnecessary. |
| `postgresql-14` | ⚪ Substitute (postgresql.org) + 🟠 Patched | The database, at the version Protect expects | The package's default `main` cluster is removed at build time, so UniFi's own `pg-cluster-setup` creates every cluster under `/data/postgresql` (otherwise it wiped the accounts database on each boot); the upgrade/migrate cluster units are removed. Functionally real; just repointed. |
| `nginx` | ⚪ Substitute (nginx.org mainline) + 🟠 Patched | Front proxy for the UI | Serves the UI/API. Not the firmware's own nginx build, but transparent to Protect. A wrapper moves its listeners to `:8443`/`:8080` before every start/reload (rootless can't bind `:443`). |
| `avahi-daemon` | 🔴 Excluded | mDNS | Not installed (masked if pulled in): with host networking it would announce a second host on the LAN. Device adoption uses UDP 10001 discovery, not mDNS. |
| `openssh-server` | 🔴 Excluded | SSH into the console | Not installed (masked if pulled in): it would fight the host's sshd for port 22. Use `podman exec`. |

## Identity & hardware presence

| Component | Status | What it is | Implication |
|---|---|---|---|
| `ubnt-tools` (board identity) | 🟡 Shimmed (bash) | Reports `board.sysid=0xea16` (UNVR4), a UUID (random, persisted to `/data/uuid.txt`), and a serial derived from the **host NIC MAC** on first use, persisted to `/data/serial.txt` | Protect believes it is running on UNVR4 hardware. Identity is synthetic; the serial stays fixed once written, even if the NIC changes. `sudo ubnt-tools id` goes through a sudo shim (setuid doesn't work under qemu-user). Ubiquiti **cloud/remote access** expects a real registered serial and the primary NIC named `enp0s2`, so remote access is unreliable (see upstream's README). |
| Enclosure hardware — i2c `ui-ese`, `ui-hdd-pwrctl`, bay slot mapping | 🔴 Absent | The physical drive-bay controller a UNVR has | No container has it, so bays map to nothing. **This is the root cause of the storage gap** below, not a missing disk. |
| LEDs (`uled-control`, `libuled`), fans, RPS (`ubnt-rpsd`), SFP (`ubnt-sfp-handler`), `unifi-hal`, `ubnt-disk-smart-mon` | 🔴 Excluded / inert | Status-LED, fan, redundant-power, SFP, HAL and SMART daemons | No LEDs, fan control, redundant-power or SFP, and no SMART data. Harmless for an NVR-in-a-box; just don't expect any hardware telemetry. |
| `bootup-top-invoke` / `bootup-bottom-invoke` | 🔴 Masked | Hardware bootup scripts (LED/fan/enclosure bring-up) | Masked because they fail in a container and can erase `/srv` when a new container is created (upstream `fd0c292`). The Debian 13 rework dropped the mask by accident; it is back (BREAK-LOG 22). |

## Storage

| Component | Status | What it is | Implication |
|---|---|---|---|
| Recording to `/srv` | 🟢 Native (works) | Protect writes footage to the `/srv` volume | **Recording was never blocked** — video is written throughout. The problems below are all *reporting*, not capture. |
| `ustorage` CLI (`/usr/bin/ustorage`) | 🟡 Shimmed (bash) | Answers `disk`/`space`/`config` with JSON synthesised from `df /srv` | Stands in for the real 349 KB binary that upstream deleted. It satisfies the *old* CLI interface; unifi-core 5.1.117 mostly wants the gRPC path below. |
| Storage state (gRPC `ustate`/`ustd` chain) | 🟡 Shimmed (`flockStorageDisk.js`) | Decorates unifi-core's real `StorageAPIClient`, faking a **disk present in bay 1** and a **DATA space from `/srv`**; all other fields pass through | The UI stops showing "Drive Not Found", and every camera's settings tab unlocks. But there is **no `SPACE_TYPE_PRIMARY`**, so full-time-recording gating still sees no primary space. Restoring the real `ustd` daemon (BREAK-LOG §5a) is more faithful but still reports four **empty bays** — because the enclosure hardware above is absent. |
| `ustate-exporter` | 🔴 Inert | Metrics exporter for the storage daemon | Nothing to export while the real `ustd` chain is absent. |

## Excluded outright

| Component | Status | Implication |
|---|---|---|
| `kmod` / `linux-image` | 🔴 Excluded | The container uses the **host kernel** and runs `--privileged` (rootless, so only within your user namespace); the host must provide anything the firmware would have loaded as a module. |
| `ble-http-transport` | 🔴 Excluded | No Bluetooth onboarding — set the console up through the **web wizard** (username `root`, password-only screen). |
| Node 16 (nodesource) | 🔴 Removed | EOL and unnecessary; the firmware ships node20/node24. |
| `ustd*` disk-management units, `99-ustd.rules`, `uscsi-*` | 🔴 Removed by upstream `fwextract` | The removal is what breaks the storage chain in the first place (BREAK-LOG §5a); re-adding `ustd` is the faithful-but-incomplete alternative to the `flockStorageDisk.js` shim. |

---

## Net effect

**Real and trustworthy (🟢/🟠):** camera adoption, three-channel streaming, snapshots,
PTZ from the Protect UI, smart detection, the web UI and API, accounts, discovery.
Anything the flock tools measure against `ds`/`ms` is genuine Protect behaviour.

**Manufactured (🟡) — treat as "a gate was satisfied", not "the feature works":**
board identity (looks like a UNVR4) and storage *presence* (a fake disk unlocks the
UI). Footage records regardless, but full-time-recording gating and true bay/SMART
reporting do not.

**Absent (🔴):** all enclosure hardware and its telemetry (bays, LEDs, fans, RPS,
SFP, SMART), Bluetooth onboarding, and firmware kernel modules. The one that bites
is the drive-enclosure i2c: it is why storage can be *shown* but not *fully
configured*, and no block device fixes it because the bay, not the disk, is the gate.

**Remote/cloud access** sits across the line: it depends on a real registered serial
and the `enp0s2` NIC name, both of which the identity shim can only approximate, so
it is unreliable by design.

---

## qemu-user and rootless

Not part of the firmware, but in the way of every process in it. Details and the
files involved are in the README ("qemu-user and rootless workarounds").

| Problem | Status | Fix |
|---|---|---|
| `getsockopt(SO_PEERGROUPS)` not translated by qemu-user: systemd (PID 1) spins at 100% CPU | 🟡 Shimmed | `libunvr-qemufix.so` in `/etc/ld.so.preload` makes it fail with `ENOPROTOOPT`; systemd and dbus fall back |
| qemu reports a 32-byte cache line; nginx can't build UniFi's `map_hash` | 🟡 Shimmed | Same library reports 64; `unvr-nginx-ports` also sets explicit hash bucket sizes |
| systemd can't set up service credentials (exit 243) or mount namespaces (exit 226) | 🟠 Patched | `service.d/zz-unvr-nosandbox.conf` turns both off for every service |
| setuid has no effect: `sudo` never becomes root for service users | 🟡 Shimmed | `/usr/bin/sudo` shim runs `ubnt-tools id` directly; `unvr-identity.service` creates the identity files as root at boot |
| Real-time signals are renumbered: `podman stop` never reaches systemd | 🟠 Worked around | `stop.sh` runs `systemctl poweroff` inside instead |
| Rootless can't bind 443/80 | 🟠 Patched | nginx moved to 8443/8080 |
| Web UI power-off and firmware updates | 🔴 Refused | "Storage state unknown"; use `stop.sh` and rebuild with new firmware |
