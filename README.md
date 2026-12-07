# unifi-unvr-qemu

**Runs real UniFi OS and UniFi Protect from UNVR firmware on an ordinary x86-64
Linux machine, in a rootless Podman container, under qemu-user emulation.** The
web UI is reachable from the LAN, so you can adopt UniFi devices (e.g. PoE sensors)
without a Cloud Key, UDM or UNVR.

Rootless Podman, no privileged ports, no system service. Started by hand, or at boot
through a systemd user unit (section 8).

Status: extracts, builds and boots from scratch, survives `stop.sh` / `start.sh` and
recreating the container, keeps the console account, and adopts a UP-AirQuality PoE
sensor (see [7. Adopting devices](#7-adopting-devices)). Tested with UNVR firmware
**6.0.11** (`unifi-protect 7.2.105`, `unifi-core 6.0.123`) on a Debian 13 x86-64 host.

> **It ships no Ubiquiti software.** You download the firmware yourself from
> Ubiquiti's public download service and it is repacked locally. `.gitignore`
> blocks `firmware/`, `*.deb` and `*.bin` so none of it can ever be committed.

Docker might work for building (`docker build -f Containerfile .`), and the image
should also run on a native arm64 host, but neither is tested or a goal.

## How it works, and what to expect

- **Everything is emulated.** The firmware contains only arm64 packages, so every
  process runs through QEMU (`qemu-user` via binfmt). The image build takes 20–40
  minutes, and the first boot about 5–10 minutes. Expect a slow UI and high CPU
  use. None of this says anything about speed on real ARM hardware.
- **The container shares the host's network.** That lets Protect discover devices
  on the LAN (UDP 10001 broadcast). It still runs inside your user's namespace, so
  it can't change the host's network configuration.
- **The UI is on `https://HOST:8443`** (and 8080 for http), because a rootless
  container can't bind 443/80. Anything else on the host may keep using 80 and 443.
- **No updates from the web UI.** Leave UniFi OS and Protect auto-updates off. A
  firmware update would replace parts of the emulation. To update, extract new
  firmware and rebuild (see "Updating the firmware").

## Repository layout

| Path | Purpose |
|---|---|
| `Containerfile` | The image. Podman picks it up automatically |
| `extract-firmware.sh` | Downloads the firmware and repacks it into `firmware/`, inside a throwaway container |
| `scripts/fwextract.sh` | The extraction itself; runs only inside that container |
| `start.sh` / `stop.sh` | Start (creating the container on first use) and cleanly stop |
| `autostart.sh` | Install a systemd user unit that runs them at boot and shutdown |
| `static_files/` | Files copied into the image at the same path (`lib/` and `sbin/` land under `/usr`) |
| `src/qemu-peergroups-fix.c` | qemu-user workaround library, compiled during the build |
| `BREAK-LOG.md` | Every build/boot failure met so far and its cause |
| `COMPATIBILITY.md` | Which parts of the firmware run unmodified, patched, faked or not at all |

### `firmware/` and its MANIFEST

`extract-firmware.sh` leaves three kinds of file in `firmware/`:

- `*.deb`: the Ubiquiti packages, repacked from the firmware's root filesystem
- `version`: the firmware's `/usr/lib/version`
- `MANIFEST`: a `sha256sum` of `version` and every deb, written last

The `Containerfile` installs the debs through a bind mount
(`RUN --mount=type=bind,source=firmware,...`). The contents of a bind mount are
**not** part of the build cache key, so without help a rebuild after extracting
different debs reports that layer as cached and silently keeps the old packages
(BREAK-LOG 7). The `Containerfile` therefore copies `MANIFEST` into the image
just before the install. Different debs give a different MANIFEST, which
invalidates the cache from that point, so the packages are installed again. As a
side effect, every image records which payload it was built from, in
`/usr/lib/unvr-emu-firmware.sha256`.

If you edit `firmware/` by hand (e.g. swap in a newer Protect deb), regenerate it:
```bash
(cd firmware && sha256sum version ./*.deb > MANIFEST)
```

### qemu-user and rootless workarounds in the image

| File (in `static_files/` unless noted) | Problem it solves |
|---|---|
| `src/qemu-peergroups-fix.c` | Preloaded into every process. (1) QEMU doesn't translate `getsockopt(SO_PEERGROUPS)`, and systemd (PID 1) spun at 100% CPU forever. (2) QEMU reports a 32-byte CPU cache line, and nginx then fails with `could not build map_hash`; it now reads 64, as on real ARM. |
| `etc/systemd/system/service.d/zz-unvr-nosandbox.conf` | systemd can't set up service credentials (exit 243) or mount namespaces (exit 226) under QEMU; switches both off for all services. |
| `usr/bin/sudo` | setuid has no effect under QEMU, so `sudo` never becomes root. `ulp-go` (sign-in service) needs `sudo ubnt-tools id`; the shim runs that directly and logs anything else (`journalctl -t sudo-shim`). The real sudo is diverted to `sudo.real`. |
| `sbin/ubnt-tools` | Board identity. Works without a default route; keeps the serial in `/data/serial.txt`. |
| `etc/systemd/system/unvr-identity.service` | Creates the identity files as root at boot, before `ulp-go` needs them. |
| `usr/local/sbin/unvr-protect-interfaces`, `etc/systemd/system/unvr-protect-interfaces.service`, `etc/systemd/system/unifi-protect.service.d/zz-unvr.conf` | Protect only looks for new devices on `br*` interfaces (a real UNVR's LAN is `br0`). At every boot this adds the host's default-route interface to Protect's list through `NODE_CONFIG`. |
| `sbin/nginx`, `usr/local/sbin/unvr-nginx-ports`, `etc/systemd/system/unvr-nginx-ports.{path,service}`, `etc/systemd/system/nginx.service.d/zz-unvr-ports.conf` | Move nginx from 443/80 to 8443/8080 before every start, reload and config test, including the reloads `unifi-core` runs itself. The real nginx is diverted to `nginx.real`. |

Other changes in the `Containerfile`:
- The PostgreSQL package's default `main` cluster is removed. Otherwise UniFi's
  `pg-cluster-setup` wiped the main database, which holds all accounts, on every boot.
- sshd and avahi are not installed (and masked should a firmware package pull them
  in). Use `podman exec`.
- File owners in the volumes follow the image's user IDs: `unvr-remap-ids.service`
  re-owns them at boot if a rebuild renumbered the service users (see "User IDs").
- The hardware boot scripts (`bootup-*-invoke`) are masked; upstream found they can
  erase `/srv` on new container creation. The button daemon `ubnd` is masked too.
- Protect's own list of discovery interfaces is saved at build time
  (`/usr/lib/unvr-emu/protect-interfaces.json`) for the boot-time script above.

## 1. Host packages (admin account)

```bash
sudo apt install podman uidmap passt dbus-user-session qemu-user-binfmt
grep flags /proc/sys/fs/binfmt_misc/qemu-aarch64     # must contain F
```

Everything below runs as your **normal user**, in a real login session (desktop
terminal or SSH; not `sudo -u`). It needs no further admin rights.

Check that arm64 emulation works:
```bash
podman run --rm --platform linux/arm64 docker.io/library/debian:trixie-slim uname -m    # aarch64
```

## 2. Repository and firmware

```bash
git clone <this repository> unifi-unvr-qemu && cd unifi-unvr-qemu
./extract-firmware.sh https://fw-download.ubnt.com/data/unifi-nvr/103b-UNVR-6.0.11-4a40c99d-9c96-4b76-9962-331648d35fdb.bin
```

The download and extraction run inside a throwaway `podman run --rm` container;
nothing is installed on the host. This downloads about 800 MB and needs about
5 GB of temporary space in `./cache` (deleted afterwards). It should list
`unifi-protect_7.2.105…` and `unifi-core_6.0.123…`. Firmware downloads are listed
at <https://ui.com/download/software/unvr>.

## 3. Build

```bash
podman build -t localhost/unifi-unvr-emu:latest .
```

The image is stored in `~/.local/share/containers`; keep about 10 GB free there.

Quick check of the image before the first boot. There must be no `main` entry:
```bash
podman run --rm --entrypoint ls localhost/unifi-unvr-emu:latest -la /etc/postgresql/14/
```

## 4. Start

```bash
./start.sh
```

- **First run:** creates the container. Data goes to `~/unvr/` (`data/`, `srv/`,
  `persistent/`, plus a fixed `machine-id`). `UNVR_HOME=/some/path` changes that.
- **Later runs:** start the same container again, so nothing inside it is lost.
- **After a rebuild:** recreate the container on purpose with
  `UNVR_RECREATE=1 ./start.sh`. Your data in `~/unvr` stays, including adopted
  devices.

Follow the boot with `podman exec -it unifi-unvr journalctl -f` (Ctrl-C leaves;
the container keeps running).

**Ready means:**
```bash
podman exec unifi-unvr systemctl is-active unvr-identity ulp-go unifi-core unifi-protect nginx   # all "active"
ss -tln | grep -E ':(8443|9080) '                                                               # both listed
curl -s -m 10 -o /dev/null -w '%{http_code} %{time_total}s\n' http://127.0.0.1:9080/api/v2/info  # 200, well under 1 s
podman exec unifi-unvr systemctl show -p NRestarts unifi-core                                   # stays the same over a few minutes
```

Don't run `ss` inside the container; QEMU doesn't support the kernel interface it
uses (`Cannot open netlink socket`).

Ports the container takes on the host (they must be free):

| Ports | Used by |
|---|---|
| 8443, 8080 | Web UI (nginx) |
| 5432, 5433 | PostgreSQL (localhost only) |
| 1112, 7005, 7080, 7086, 7440–7451, 7550, 7552, 7600, 7700–7707, 7888 | Protect and its media services |
| 6080, 6443, 6666, 9080, 9081, 9443, 9680, 11002, 11010, 11011, 11051, 11081, 11082, 13080 | UniFi OS services |
| UDP 10001 | Device discovery |

If the host has an inbound firewall, see "Firewall" in section 7 first: a usual
stateful ruleset drops the devices' replies to discovery, and nothing can be adopted.

## 5. Console setup

1. Open `https://<host-ip>:8443/` from another machine and accept the self-signed certificate.
2. Wait until the readiness checks above pass. If the wizard runs while `ulp-go` is
   still slow to answer, the owner account may not get created.
3. Offline setup works. It doesn't ask for a username; the owner is stored under the
   name in `setupData.username` (`admin` in testing with 6.0.11; older firmware used
   `root`, see BREAK-LOG 13):
   ```bash
   podman exec unifi-unvr grep -A3 '^setupData' /data/unifi-core/config/settings.yaml
   ```
4. At the end, setup tries to update the firmware. Under emulation that is blocked
   ("Storage state unknown"), and setup still completes.
5. Before logging out, check that the account exists. This must print `1`:
   ```bash
   podman exec unifi-unvr psql -U postgres -p 5432 -d ulp-go -Atc 'select count(*) from "user"'
   ```
6. In the console settings, switch off automatic updates for UniFi OS and Protect.

**About login errors.** If the local account doesn't exist, the login is passed on
to Ubiquiti's cloud. "SSO Account locked" or "too many login attempts" then refers
to some cloud account with that name, not yours. Check the count above instead of
retrying.

## 6. Stop

```bash
./stop.sh
```

This asks systemd inside the container to power off, and waits up to 5 minutes
(`UNVR_STOP_TIMEOUT` changes that). Only if that doesn't work does it force the
container to stop. Don't use plain `podman stop`: QEMU renumbers the real-time
signal Podman sends, systemd never sees it, and after the timeout everything is
killed, PostgreSQL included.

Powering off from the web UI is refused ("Storage state unknown"), because the
storage is faked. Use `stop.sh`.

To check that the last shutdown was clean, after the next start:
```bash
podman exec unifi-unvr sh -c 'grep -hE "database system was|automatic recovery" /var/log/postgresql/*.log'
podman exec unifi-unvr sh -c 'journalctl -b --no-pager | grep -c "creating cluster"'    # 0 = no database recreated
```
Both databases should say `database system was shut down at …`.

## 7. Adopting devices

New devices on the LAN appear in Protect → Devices with an Adopt option. Tested with
a UP-AirQuality sensor (white LED = waiting for adoption, blue = adopted; its
coloured ring shows air quality, not network state).

**Which interface Protect scans.** At every boot `unvr-protect-interfaces` adds the
host's default-route interface to Protect's discovery list. If your devices are on
another interface, put its name in `~/unvr/data/unvr-lan-interfaces` (several names
separated by spaces) and restart the container. To see what Protect got:
```bash
podman exec unifi-unvr systemctl status unvr-protect-interfaces --no-pager | tail -n 2
```

**Firewall.** The console sends discovery probes to `255.255.255.255:10001`, and
devices answer from their own address. conntrack doesn't match that answer to the
probe, so a stateful ruleset (`ct state established,related accept`, then drop)
drops it and nothing can be adopted. These rules, added to an input chain with
`policy drop`, were tested with discovery, the web UI and sensor reconnects
(adjust `LAN`):
```nft
define LAN = 192.168.1.0/24
# in table inet filter, chain input, after "ct state established,related accept":
ip saddr $LAN udp sport 10001 udp dport 32768-60999 accept   # discovery replies
ip saddr $LAN udp dport 10001 accept                          # device announcements
ip saddr $LAN tcp dport { 8443, 8080 } accept                 # web UI
ip saddr $LAN tcp dport { 7440-7451, 7550, 7552, 7600, 7700-7707, 7888 } accept   # Protect devices
```
Everything else, PostgreSQL (5432, 5433) and the other UniFi OS ports included,
stays closed to the LAN. `32768-60999` is Linux's default ephemeral port range
(`sysctl net.ipv4.ip_local_port_range`).

**If a device doesn't show up**, in this order:
1. `sudo tcpdump -ni <lan-if> udp port 10001` on the host: probes go out from two
   source ports (unifi-core changes it every second, Protect keeps one), and the
   device replies. No replies: cabling, PoE, VLAN or subnet. Replies but no device:
   check the firewall (tcpdump sees packets before nftables drops them).
2. unifi-core's view: `/data/unifi-core/logs/discovery.client.log`. A one-time
   "new device" pop-up comes from here, not from Protect.
3. Protect's view: `/srv/unifi-protect/logs/discovery.client.log` must not be
   empty. If it is, check `NODE_CONFIG` in Protect's environment:
   `podman exec unifi-unvr sh -c 'tr "\0" "\n" < /proc/$(systemctl show -p MainPID --value unifi-protect)/environ | grep NODE_CONFIG'`
4. Adoption itself: `tail -F /srv/unifi-protect/logs/devices.*.log` while clicking Adopt.
5. Only then factory-reset the device, after removing any stale entry in Protect.

**Recreating the container keeps adoptions** (tested with `UNVR_RECREATE=1`).
Protect stores devices and its device certificate in its PostgreSQL database under
`/data`; `/etc/unifi-protect/jsonDb` inside the container is only an export it
rewrites from there.

## 8. Start at boot (optional)

```bash
./stop.sh && podman rm unifi-unvr     # once, so the unit creates the container (data in ~/unvr stays)
./autostart.sh enable
sudo loginctl enable-linger $USER     # admin, once: run user units without a login
```

`autostart.sh enable` installs `~/.config/systemd/user/unifi-unvr.service`, which runs
`start.sh` at boot and `stop.sh` at shutdown, and starts it now. From then on use
`systemctl --user start|stop|status unifi-unvr`; `./autostart.sh disable` removes it.
Re-run `enable` after moving the repository or changing `UNVR_HOME`.

Why not a Podman restart policy or Quadlet: they stop the container with a signal,
which the emulated systemd never receives (section 6), so PostgreSQL would be killed
at every host shutdown. The container is created with `--cgroups=split`, so it lives
inside the unit and `stop.sh` runs before anything else touches it. That's why the
container is recreated by the unit once.

A clean poweroff can take a few minutes under emulation, and the host only waits as
long as its user manager may take to stop. Check, and raise it if it's below 6 minutes:
```bash
systemctl show "user@$(id -u).service" -p TimeoutStopUSec
sudo systemctl edit "user@$(id -u).service"    # add: [Service] / TimeoutStopSec=6min
```

## Backups

All persistent state is in `~/unvr`. For a consistent copy, stop the container first:
```bash
./stop.sh && podman unshare tar czf ~/unvr-backup-$(date +%F).tgz -C ~ unvr && ./start.sh
```

`podman unshare` is needed because the files belong to the container's users.
Restore with `podman unshare tar xzf … -C ~` while the container is stopped.

Also export a backup from Protect's own settings now and then. That's the file you
would try to restore on real hardware. A restore from this emulated console onto
real hardware is untested.

## Updating the firmware

```bash
./stop.sh
./extract-firmware.sh <new firmware URL>
podman build -t localhost/unifi-unvr-emu:latest .
UNVR_RECREATE=1 ./start.sh
```
With autostart (section 8), stop with `systemctl --user stop unifi-unvr`, and instead
of the last line run `podman rm unifi-unvr && systemctl --user start unifi-unvr`.

Take a backup first. The new MANIFEST makes the build reinstall the packages. A new
firmware can break any of the workarounds: the build stops with an error if the
storage patch no longer applies, and other problems only show at boot.

### User IDs

The service users (`postgres`, `unifi-protect`, `ms`, …) get their numeric IDs when
the image is built, in install order, so a rebuild with a changed package list can
renumber them. The files in `~/unvr` keep the old numbers. At every boot
`unvr-remap-ids` compares the image's users with the ones recorded in
`~/unvr/data/.unvr-emu/` and re-owns the files of any user whose ID changed. That
boot takes longer, since it walks all of `/srv`. See what happened with
`podman exec unifi-unvr journalctl -b -u unvr-remap-ids`.

Volumes from before this was added have no record and must be seeded once from
the old image if their IDs differ: see BREAK-LOG 16.

## Starting over

```bash
./stop.sh
podman unshare rm -rf ~/unvr          # wipes the console: database, settings, history
UNVR_RECREATE=1 ./start.sh
```

Remove everything: `podman rm -f unifi-unvr && podman rmi localhost/unifi-unvr-emu:latest`,
then `podman unshare rm -rf ~/unvr`.

## Known harmless errors

These appear in `/data/unifi-core/logs/errors.log` and don't affect the UI:

| Error | Cause |
|---|---|
| `open '/run/systemd/resolve/resolv.conf'` | No systemd-resolved in the container |
| `Failed to change the timezone … cron.service not found` | No cron in the image. As a result, the console stays on UTC. |
| `Failed to set hostname … /proc/sys/kernel/hostname: Permission denied` | Podman manages the hostname and `/etc/hosts` |
| `Storage state unknown (ustorage disconnected …)` | Faked storage. Blocks web power-off and firmware updates. |
| `ULP does not appear to be running` / `ECONNREFUSED 127.0.0.1:11052` shortly after boot | Services starting in a different order; goes away once everything is up |
| `nginx: [warn] could not build optimal proxy_headers_hash` | Warning only; nginx works around it |
| `Failed to fetch cloud status` / `AJV_PARSE_ERROR … cloudStatusResponseZodSchema` (Protect) | Offline setup without a cloud account; may affect Alarm Manager |
| `SpaceState` / `PeripheralState stream error … UNAVAILABLE` (Protect) | Faked hardware state services |

## Troubleshooting

Useful views:
```bash
podman exec unifi-unvr systemctl list-units --failed
podman exec unifi-unvr journalctl -b -u unifi-core -u unifi-protect -u ulp-go -u nginx --no-pager | tail -n 100
podman exec unifi-unvr sh -c 'grep -E "^20" /data/unifi-core/logs/errors.log | grep -vE "resolv.conf|timezone|hostname" | tail -n 30'
podman exec unifi-unvr tail -n 30 /data/ulp-go/log/warning.log
podman exec unifi-unvr nginx -t
```

If systemd itself hangs (PID 1 at 100% CPU, `systemctl` doesn't answer), find the
system call it loops on. Run `podman inspect -f '{{.State.Pid}}' unifi-unvr` as
your user, then as admin `sudo timeout 10 strace -f -c -p <PID>`. QEMU can also
trace a single program: run it with `QEMU_STRACE=1` set.

To inspect an intermediate build state, stop at a stage:
`podman build --target firmware -t unvr-debug .` (stages: `os`, `repos`,
`firmware`, `patched`, `final`).

## Not done yet

- **Sensors:** history works; alerts are untested. Cameras are untested here
  (upstream adopted a UVC G5 PTZ on native arm64).
- **Full-time recording** may still be gated: the storage shim fakes a disk but no
  primary space (COMPATIBILITY.md, Storage).
- **Restrictions on the host**:
  - PostgreSQL accepts every localhost connection without a password, and with host
    networking that is the host's localhost.
  - Several services listen on all interfaces; without the firewall rules in
    section 7 they are reachable from the LAN.
  - The container has internet access, including Ubiquiti's cloud.
- **Log rotation** under `~/unvr/data` is unverified. Check `du -sh ~/unvr/data` now and then.

## History and credits

A fork of [`volopasse/unifi-unvr-emu`](https://github.com/volopasse/unifi-unvr-emu)
(the Debian 13 / firmware 6.0.11 rework), which forked
[`rjmotion/unifi-unvr-emu`](https://github.com/rjmotion/unifi-unvr-emu)
(native arm64 / Docker, e.g. Raspberry Pi), itself a fork of
[`snowsnoot/unifi-unvr-arm64`](https://github.com/snowsnoot/unifi-unvr-arm64) and
[`markdegrootnl/unifi-protect-arm64`](https://github.com/markdegrootnl/unifi-protect-arm64).
This fork retargets it to x86-64 hosts and rootless Podman. The storage approach is
credited to [dciancu](https://github.com/dciancu/unifi-protect-unvr-docker-arm64).

**No licence.** The upstream repositories carry none, so this one asserts none either.

Disclaimer: the creators of this repo are not affiliated with Ubiquiti Networks in
any way and no license or warranty is provided or implied. Use at your own risk.
