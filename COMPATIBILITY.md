# Compatibility matrix

Which parts of the console are the real Ubiquiti firmware, which are patched,
faked or substituted, and which are missing, with what that means in practice.
Written from the Containerfile, `static_files/` and [BREAK-LOG.md](BREAK-LOG.md)
for firmware 6.0.11 under qemu-user. Where a row and the running system disagree,
the running system wins.

| Mark | Meaning |
|---|---|
| 🟢 Native | Real firmware package, unmodified |
| 🟠 Patched | Real firmware, changed slightly to run without console hardware |
| 🟡 Shimmed | A fake stands in for hardware the container doesn't have |
| ⚪ Substitute | A Debian / nginx.org / postgresql.org package fills the role |
| 🔴 Excluded | Not in the image, masked, or inert |

🟢/🟠 behaviour is real. 🟡 only proves a gate was satisfied, not that the feature
behind it works.

**Verified so far:** boot, web UI, console setup and login, restart without data
loss, discovery and adoption of a UP-AirQuality sensor, which survives recreating the
container.
Camera adoption, streaming, PTZ and smart detection were verified upstream on
native arm64 with firmware 5.1.19 (UVC G5 PTZ), not yet here.

## Applications

| Component | Status | Notes |
|---|---|---|
| `unifi-protect` | 🟠 | Adoption, recording, Protect UI, events. Code untouched; its config gets the host's LAN interface via `NODE_CONFIG`, or its discovery ignores the LAN (BREAK-LOG 14) |
| `unifi-core` | 🟠 | One import rewritten so storage state goes through `flockStorageDisk.js`; API, auth and UI otherwise untouched |
| `uos`, `uos-agent`, `uos-discovery-client` | 🟢 | UniFi OS layer, LAN discovery (UDP 10001), setup wizard |
| `ulp-go`, `unifi-directory`, `ucs-agent`, `uid-agent` | 🟢 | Accounts and sessions. `ulp-go` reaches `ubnt-tools` through the sudo shim |
| `ai-feature-console`, `ai-feature-controller` | 🟢 | Smart detection; untested under emulation and likely slow |
| `ds`, `ms`/`msf`/`msp`/`msr`/`mst` | 🟢 | Camera-facing controller (`:7442`), media servers (`:7550`), snapshots (`:7444`) |

## Runtime

| Component | Status | Notes |
|---|---|---|
| `systemd` (PID 1) | ⚪ 🟠 | Debian's. Service sandboxing and credentials are off for every unit (they fail under qemu), and a preloaded library works around `SO_PEERGROUPS` |
| `node24` | 🟢 | Shipped by the firmware |
| `postgresql-14` | ⚪ 🟠 | From pgdg. The package's default `main` cluster is removed so UniFi's `pg-cluster-setup` keeps every cluster under `/data/postgresql` (BREAK-LOG 8). Trusts all localhost connections |
| `nginx` | ⚪ 🟠 | nginx.org mainline. A wrapper moves listeners to `:8443`/`:8080` before every start and reload |
| `sudo` | 🟡 | Shim: setuid has no effect under qemu; runs `ubnt-tools id` directly, logs anything else |
| `openssh-server`, `avahi-daemon` | 🔴 | Not installed (masked if pulled in): with host networking they'd clash with the host's sshd and mDNS. Use `podman exec` |

## Identity and hardware

| Component | Status | Notes |
|---|---|---|
| `ubnt-tools` (board identity) | 🟡 | Reports a UNVR4 (`0xea16`), a random UUID (`/data/uuid.txt`) and a serial from a host NIC MAC, fixed after first use (`/data/serial.txt`). Cloud/remote access expects a real registered serial, so it is unreliable |
| Drive enclosure (i2c `ui-ese`, `ui-hdd-pwrctl`) | 🔴 | Absent; root cause of the storage gap below |
| LEDs, fans, RPS, SFP, HAL, SMART | 🔴 | No hardware telemetry |
| `ubnd` (hardware button) | 🔴 | Masked; restarted every 3 s without `/dev/input/event0` |
| `bootup-top-invoke`, `bootup-bottom-invoke` | 🔴 | Masked: they can erase `/srv` on a new container (BREAK-LOG 10) |
| `kmod`, `linux-image` | 🔴 | Host kernel is used |
| `ble-http-transport` | 🔴 | No Bluetooth onboarding; use the web wizard |

## Storage

| Component | Status | Notes |
|---|---|---|
| Recording to `/srv` | 🟢 | Footage is written to the `/srv` volume |
| Storage state (gRPC `ustate`) | 🟡 | `flockStorageDisk.js` reports a disk in bay 1 and a DATA space from `/srv`. No primary space, so full-time recording may stay gated; "Storage state unknown" blocks web power-off and firmware updates (BREAK-LOG 11) |
| `ustorage` CLI | 🟡 | Old-style stub answering from `df /srv`; mostly unused by current unifi-core |
| `ustd` | 🔴 | Dropped at extraction; would report four empty bays without enclosure hardware |

## Emulation and rootless limits

| Limit | Effect |
|---|---|
| Ports below 1024 | UI on 8443/8080 instead of 443/80 |
| Real-time signals renumbered | `podman stop` can't stop systemd cleanly; use `stop.sh` |
| setuid ignored | sudo shim (above) |
| No netlink sock_diag | `ss` fails inside the container; run it on the host |
| Hostname, `/etc/hosts` | Managed by Podman; UniFi's attempts to change them fail harmlessly |
| No cron | Console stays on UTC |
| Host networking | The LAN interface isn't `br0`; Protect's discovery is told about it at every boot. A stateful host firewall drops discovery replies (BREAK-LOG 15) |

## What the image changes, and where

| File (in `static_files/` unless noted) | Problem it solves |
|---|---|
| `src/qemu-peergroups-fix.c` | Preloaded into every process. (1) QEMU doesn't translate `getsockopt(SO_PEERGROUPS)`, and systemd (PID 1) spun at 100% CPU forever. (2) QEMU reports a 32-byte CPU cache line, and nginx then fails with `could not build map_hash`; it now reads 64, as on real ARM. |
| `etc/systemd/system/service.d/zz-unvr-nosandbox.conf` | systemd can't set up service credentials (exit 243) or mount namespaces (exit 226) under QEMU; switches both off for all services. |
| `usr/bin/sudo` | setuid has no effect under QEMU, so `sudo` never becomes root. `ulp-go` needs `sudo ubnt-tools id`; the shim runs that directly and logs anything else (`journalctl -t sudo-shim`). The real sudo is diverted to `sudo.real`. |
| `sbin/ubnt-tools` | Board identity. Works without a default route; keeps the serial in `/data/serial.txt`. |
| `etc/systemd/system/unvr-identity.service` | Creates the identity files as root at boot, before `ulp-go` needs them. |
| `usr/local/sbin/unvr-protect-interfaces`, `etc/systemd/system/unvr-protect-interfaces.service`, `etc/systemd/system/unifi-protect.service.d/zz-unvr.conf` | Protect only looks for new devices on `br*` interfaces. At every boot this adds the host's default-route interface to Protect's list (saved from the firmware at build time) through `NODE_CONFIG`. |
| `usr/local/sbin/unvr-remap-ids`, `etc/systemd/system/unvr-remap-ids.service` | Re-owns the files in the volumes when a rebuild renumbered the service users (BREAK-LOG 16). |
| `sbin/nginx`, `usr/local/sbin/unvr-nginx-ports`, `etc/systemd/system/unvr-nginx-ports.{path,service}`, `etc/systemd/system/nginx.service.d/zz-unvr-ports.conf` | Move nginx from 443/80 to 8443/8080 before every start, reload and config test, including the reloads `unifi-core` runs itself. The real nginx is diverted to `nginx.real`. |
| `usr/share/unifi-core/app/flockStorageDisk.js` (+ a `sed` on `service.js`) | Storage shim: a disk in bay 1 and a DATA space from `/srv` (see Storage above). |

In the `Containerfile` itself: the PostgreSQL package's default `main` cluster is
removed (BREAK-LOG 8); `bootup-*-invoke` and `ubnd` are masked, sshd and avahi aren't installed (and are
masked should a firmware package pull them in);
`firmware/MANIFEST` is copied in so new debs invalidate the build cache (BREAK-LOG 7).
