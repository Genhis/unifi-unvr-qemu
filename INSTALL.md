# Install and run

**Setup:**
[1. Host packages](#1-host-packages) ·
[2. Firmware](#2-firmware) ·
[3. Build](#3-build) ·
[4. Start](#4-start) ·
[5. Console setup](#5-console-setup) ·
[6. Firewall](#6-firewall) ·
[7. Adopting devices](#7-adopting-devices) ·
[8. Start at boot](#8-start-at-boot-optional)

**Running it:**
[Stop](#stop) ·
[Backups](#backups) ·
[Updating the firmware](#updating-the-firmware) ·
[Starting over](#starting-over)

Problems: [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

---

## 1. Host packages

As an admin, once:
```bash
sudo apt install podman uidmap passt dbus-user-session qemu-user-binfmt
grep flags /proc/sys/fs/binfmt_misc/qemu-aarch64     # must contain F
```

Everything below runs as your **normal user**, in a real login session (desktop
terminal or SSH; not `sudo -u`), and needs no admin rights unless noted.

Check that arm64 emulation works:
```bash
podman run --rm --platform linux/arm64 docker.io/library/debian:trixie-slim uname -m    # aarch64
```

## 2. Firmware

```bash
git clone <this repository> unifi-unvr-qemu && cd unifi-unvr-qemu
./extract-firmware.sh https://fw-download.ubnt.com/data/unifi-nvr/103b-UNVR-6.0.11-4a40c99d-9c96-4b76-9962-331648d35fdb.bin
```

The download and extraction run inside a throwaway `podman run --rm` container;
nothing is installed on the host. This downloads about 800 MB and needs about 5 GB
of temporary space in `./cache` (deleted afterwards). It should list
`unifi-protect_7.2.105…` and `unifi-core_6.0.123…`. Firmware downloads are listed at
<https://ui.com/download/software/unvr>.

## 3. Build

```bash
podman build -t localhost/unifi-unvr-emu:latest .
```

The image is stored in `~/.local/share/containers`; keep about 10 GB free there.

Quick check before the first boot. There must be no `main` entry:
```bash
podman run --rm --entrypoint ls localhost/unifi-unvr-emu:latest -la /etc/postgresql/14/
```

## 4. Start

```bash
./start.sh
```

- **First run:** creates the container. Data goes to `~/unvr/` (`data/`, `srv/`,
  `persistent/`, plus a fixed `machine-id`). `UNVR_HOME=/some/path` changes that.
- **Later runs:** start the same container again.
- **After a rebuild:** recreate the container with `UNVR_RECREATE=1 ./start.sh`.
  Everything that matters is in `~/unvr`, adopted devices included.

Follow the boot with `podman exec -it unifi-unvr journalctl -f` (Ctrl-C leaves; the
container keeps running).

**Ready means:**
```bash
podman exec unifi-unvr systemctl is-active unvr-identity ulp-go unifi-core unifi-protect nginx   # all "active"
ss -tln | grep -E ':(8443|9080) '                                                               # both listed
curl -s -m 10 -o /dev/null -w '%{http_code} %{time_total}s\n' http://127.0.0.1:9080/api/v2/info  # 200, well under 1 s
podman exec unifi-unvr systemctl show -p NRestarts unifi-core                                   # stays the same over a few minutes
```
Run `ss` on the host, not in the container: QEMU doesn't support the kernel
interface it uses.

Ports the container takes on the host (they must be free):

| Ports | Used by |
|---|---|
| 8443, 8080 | Web UI (nginx) |
| 5432, 5433 | PostgreSQL (localhost only) |
| 1112, 7005, 7080, 7086, 7440–7451, 7550, 7552, 7600, 7700–7707, 7888 | Protect and its media services |
| 6080, 6443, 6666, 9080, 9081, 9443, 9680, 11002, 11010, 11011, 11051, 11081, 11082, 13080 | UniFi OS services |
| UDP 10001 | Device discovery |

## 5. Console setup

1. Open `https://<host-ip>:8443/` from another machine and accept the self-signed certificate.
2. Wait until the readiness checks above pass. If the wizard runs while `ulp-go` is
   still slow to answer, the owner account may not get created.
3. Offline setup works. It doesn't ask for a username; the owner is stored under the
   name in `setupData.username` (`admin` with 6.0.11; older firmware used `root`):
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

## 6. Firewall

Several UniFi OS services listen on all interfaces, so without a firewall they are
reachable from the LAN. Discovery needs one rule a usual stateful ruleset lacks: the
console probes `255.255.255.255:10001` and devices answer from their own address,
which conntrack doesn't match to the probe, so the replies are dropped and nothing
can be adopted.

Tested in a `table inet filter` input chain with `policy drop`, after
`ct state established,related accept` (adjust `LAN`):
```nft
define LAN = 192.168.1.0/24

ip saddr $LAN udp sport 10001 udp dport 32768-60999 accept   # discovery replies
ip saddr $LAN udp dport 10001 accept                          # device announcements
ip saddr $LAN tcp dport { 8443, 8080 } accept                 # web UI
ip saddr $LAN tcp dport { 7440-7451, 7550, 7552, 7600, 7700-7707, 7888 } accept   # Protect devices
```
Everything else, PostgreSQL and the other UniFi OS ports included, stays closed to
the LAN. `32768-60999` is Linux's default ephemeral port range
(`sysctl net.ipv4.ip_local_port_range`).

## 7. Adopting devices

New devices on the LAN appear in Protect → Devices with an Adopt option. Tested with
a UP-AirQuality sensor (white LED = waiting for adoption, blue = adopted; its
coloured ring shows air quality, not network state).

At every boot the image adds the host's default-route interface to the interfaces
Protect scans for devices (it otherwise only scans `br*`). If your devices are on
another interface, put its name in `~/unvr/data/unvr-lan-interfaces` (several names
separated by spaces) and restart the container. To see what Protect got:
```bash
podman exec unifi-unvr systemctl status unvr-protect-interfaces --no-pager | tail -n 2
```

A device that doesn't show up: [TROUBLESHOOTING.md](TROUBLESHOOTING.md#a-device-doesnt-show-up).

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
which the emulated systemd never receives (see [Stop](#stop)), so PostgreSQL would be
killed at every host shutdown. The container is created with `--cgroups=split`, so it
lives inside the unit and `stop.sh` runs before anything else touches it. That's why
the unit creates the container once.

A clean poweroff can take a few minutes under emulation, and the host only waits as
long as your user manager may take to stop. Check, and raise it if it's below 6 minutes:
```bash
systemctl show "user@$(id -u).service" -p TimeoutStopUSec
sudo systemctl edit "user@$(id -u).service"    # add: [Service] / TimeoutStopSec=6min
```

---

## Stop

```bash
./stop.sh               # with autostart: systemctl --user stop unifi-unvr
```

This asks systemd inside the container to power off, and waits up to 5 minutes
(`UNVR_STOP_TIMEOUT` changes that). Only if that doesn't work does it force the
container to stop. Don't use plain `podman stop`: QEMU renumbers the real-time
signal Podman sends, systemd never sees it, and after the timeout everything is
killed, PostgreSQL included. Powering off from the web UI is refused ("Storage state
unknown"), because the storage is faked.

To check that the last shutdown was clean, after the next start:
```bash
podman exec unifi-unvr sh -c 'grep -hE "database system was|automatic recovery" /var/log/postgresql/*.log'
podman exec unifi-unvr sh -c 'journalctl -b --no-pager | grep -c "creating cluster"'    # 0 = no database recreated
```
Both databases should say `database system was shut down at …`.

## Backups

All persistent state is in `~/unvr`. For a consistent copy, stop the container first:
```bash
./stop.sh && podman unshare tar czf ~/unvr-backup-$(date +%F).tgz -C ~ unvr && ./start.sh
```

`podman unshare` is needed because the files belong to the container's users.
Restore with `podman unshare tar xzf … -C ~` while the container is stopped.

Also export a backup from Protect's own settings now and then. That's the file you
would try to restore on real hardware (untested from this emulated console).

## Updating the firmware

Take a backup first.
```bash
./stop.sh
./extract-firmware.sh <new firmware URL>
podman build -t localhost/unifi-unvr-emu:latest .
UNVR_RECREATE=1 ./start.sh
```
With autostart, stop with `systemctl --user stop unifi-unvr`, and instead of the last
line run `podman rm unifi-unvr && systemctl --user start unifi-unvr`.

A new firmware can break any of the workarounds: the build stops with an error if the
storage patch no longer applies, and other problems only show at boot.

- **Edited `firmware/` by hand** (e.g. swapped in a newer Protect deb)? Regenerate
  its checksum list, or the build reuses the old packages:
  `(cd firmware && sha256sum version ./*.deb > MANIFEST)`.
- **User IDs.** The service users (`postgres`, `unifi-protect`, …) get their numeric
  IDs at build time, in install order, so a rebuild can renumber them while the files
  in `~/unvr` keep the old numbers. At every boot `unvr-remap-ids` compares the
  image's users with the ones recorded in `~/unvr/data/.unvr-emu/` and re-owns the
  files of any user whose ID changed (that boot takes longer). See what it did with
  `podman exec unifi-unvr journalctl -b -u unvr-remap-ids`. Volumes from before this
  existed must be seeded once if their IDs differ: BREAK-LOG 16.

## Starting over

```bash
./stop.sh
podman unshare rm -rf ~/unvr          # wipes the console: database, settings, history
UNVR_RECREATE=1 ./start.sh
```

Remove everything: `./autostart.sh disable` (if used),
`podman rm -f unifi-unvr && podman rmi localhost/unifi-unvr-emu:latest`, then
`podman unshare rm -rf ~/unvr`.
