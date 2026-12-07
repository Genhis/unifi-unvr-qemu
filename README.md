# unifi-unvr-qemu

**Runs real UniFi OS and UniFi Protect from UNVR firmware on an ordinary x86-64
Linux machine, in a rootless Podman container, under qemu-user emulation.** The
web UI is reachable from the LAN, so you can adopt UniFi devices (e.g. PoE sensors)
without a Cloud Key, UDM or UNVR.

> **It ships no Ubiquiti software.** You download the firmware yourself from
> Ubiquiti's public download service and it is repacked locally. `.gitignore`
> blocks `firmware/`, `*.deb` and `*.bin` so none of it can ever be committed.

## Status

Tested with UNVR firmware **6.0.11** (`unifi-protect 7.2.105`, `unifi-core 6.0.123`)
on a Debian 13 x86-64 host.

**Works:** firmware extraction, build and first boot from scratch; console setup
and login; stop/start and recreating the container without data loss; discovery,
adoption and history of a UP-AirQuality PoE sensor; a host firewall with the rules
in [INSTALL.md](INSTALL.md#6-firewall).

**Not done yet:**
- Sensor alerts and cameras are untested (upstream adopted a UVC G5 PTZ on native
  arm64).
- Full-time recording may be gated: the storage shim fakes a disk but no primary
  space ([COMPATIBILITY.md](COMPATIBILITY.md#storage)).
- PostgreSQL accepts every connection from the host's localhost without a password
  (host networking), and the container can reach the internet, Ubiquiti's cloud
  included.
- Log growth under `~/unvr/data` is unverified; check `du -sh ~/unvr/data` now and then.

## What to expect

- **Everything is emulated.** The firmware contains only arm64 packages, so every
  process runs through QEMU. The build takes 20–40 minutes, the first boot 5–10.
  Expect a slow UI and high CPU use.
- **The container shares the host's network**, so Protect can discover devices on
  the LAN. It still runs in your user's namespace and can't change the host's
  network configuration.
- **The UI is on `https://HOST:8443`**, because a rootless container can't bind
  443/80. Other services on the host may keep using 80 and 443.
- **No updates from the web UI.** Leave UniFi OS and Protect auto-updates off; update
  by extracting new firmware and rebuilding.

Docker might work for building (`docker build -f Containerfile .`), and the image
should also run on a native arm64 host, but neither is tested or a goal.

## Quick start

```bash
sudo apt install podman uidmap passt dbus-user-session qemu-user-binfmt   # admin, once
./extract-firmware.sh <UNVR firmware .bin URL>
podman build -t localhost/unifi-unvr-emu:latest .
./start.sh                      # then https://<host-ip>:8443/
./stop.sh                       # never plain `podman stop`
```

Read [INSTALL.md](INSTALL.md) before the first run: it has the checks for when the
console is ready, the setup steps that lose the owner account if done too early,
and the firewall rules discovery needs.

## Documentation

| File | Contents |
|---|---|
| [INSTALL.md](INSTALL.md) | Setup step by step, start at boot, backups, updates, starting over |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | Devices that don't show up, harmless errors, debugging |
| [COMPATIBILITY.md](COMPATIBILITY.md) | What runs as real firmware, what is patched or faked, and which file does it |
| [BREAK-LOG.md](BREAK-LOG.md) | Every build and boot failure met so far, how it presented, and the fix |

## Repository layout

| Path | Purpose |
|---|---|
| `Containerfile` | The image |
| `extract-firmware.sh` | Downloads the firmware and repacks it into `firmware/`, inside a throwaway container |
| `src/fwextract.sh` | The extraction itself; mounted into that container and runs only there |
| `start.sh` / `stop.sh` | Start (creating the container on first use) and cleanly stop |
| `autostart.sh` | Install a systemd user unit that runs them at boot and shutdown |
| `static_files/` | Files copied into the image at the same path (`lib/` and `sbin/` land under `/usr`) |
| `src/qemu-peergroups-fix.c` | qemu-user workaround library, compiled during the build |
| `firmware/` | Extraction output: `*.deb`, `version`, and `MANIFEST` (sha256 of both, so new debs invalidate the build cache; BREAK-LOG 7) |

## Disclaimer

The creators of this repo are not affiliated with Ubiquiti Networks in
any way and no license or warranty is provided or implied. Use at your own risk.
