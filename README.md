# unifi-unvr-emu

**Runs real UniFi Protect in a Docker container on non-Ubiquiti arm64 hardware —
a Raspberry Pi, for instance — so UniFi cameras can be adopted, streamed and
steered without a Cloud Key, UDM or UNVR.**

UniFi Protect officially runs only on Ubiquiti console hardware, and Ubiquiti's
self-hosted product excludes it. Without a console, a UniFi camera has no
standalone mode, no ONVIF, doesn't serve RTSP, and its gimbal can't be driven —
because pan/tilt/zoom is controller-mediated. This container is a console.

It works: a UVC G5 PTZ adopts, streams three channels, and **PTZ works from the
Protect UI**. Full state of play in [Status](#status--it-boots-it-runs-and-it-mostly-works)
below.

> **It ships no Ubiquiti software.** You download the firmware yourself from
> Ubiquiti's public download service and the build extracts the packages locally.
> `.gitignore` blocks `firmware/`, `*.deb` and `*.bin` so none of it can ever be
> committed.

## Quick start

```bash
git clone https://github.com/rjmotion/unifi-unvr-emu && cd unifi-unvr-emu
scripts/fwextract.sh <UNVR_firmware_url>     # from ui.com/download/releases/firmware
docker build -t unifi-unvr-emu .
# then the docker run / compose example further down
```

Requires **arm64** (the packages are UNVR aarch64 builds) and around 5 GB free for
the build. Read [Status](#status--it-boots-it-runs-and-it-mostly-works) and
[`BREAK-LOG.md`](BREAK-LOG.md) first — several gotchas will cost you an evening
otherwise, starting with the fact that **the setup wizard hides the username and
it is `root`**.

## What this is a fork of, and why

A fork of [`snowsnoot/unifi-unvr-arm64`](https://github.com/snowsnoot/unifi-unvr-arm64),
itself a fork of [`markdegrootnl/unifi-protect-arm64`](https://github.com/markdegrootnl/unifi-protect-arm64)
(archived March 2026). **Upstream no longer builds** against current firmware or a
current Debian host; this fork fixes that and adds storage reporting.

Every failure and its cause is recorded in [`BREAK-LOG.md`](BREAK-LOG.md) — five
build-stopping bugs, the Docker-storage trap, the cgroup-v2 correction, and the
storage-detection chain. That log is the point of this repo as much as the
Dockerfile is: nobody else keeps one, and most of these fail with an error
pointing somewhere other than the cause.

**Licensing:** see [`NOTICE`](NOTICE). Upstream carries no licence, so this fork
asserts none over their work; contributions original to this fork are MIT.

## Related

| Repo | What it is |
|---|---|
| [`unifi-guides`](https://github.com/rjmotion/unifi-guides) | The camera↔controller protocol, reverse-engineered. Much of it measured using this container |
| [`unifi-library`](https://github.com/rjmotion/unifi-library) | Fetches every related project for offline reading |

---

## Status — it boots, it runs, and it mostly works

Verified 2026-07-25 on a **Raspberry Pi Compute Module 4** (aarch64, 8 GB),
Debian 13 host, Docker 29.6.2, **cgroup v2**, storage on a USB SSD.
Built from **UNVR firmware v5.1.19** → `unifi-protect 7.1.77` +
`unifi-core 5.1.117` + `uos 5.1.4` + `node24 24.8.0` + `postgresql-14`.

**Working:**

| | |
|---|---|
| Build | ✅ clean, after the five fixes in `BREAK-LOG.md` |
| Boot | ✅ systemd as PID 1. **No cgroup v1 needed** — omit upstream's `-v /sys/fs/cgroup:...:ro`; on a v2 host that bind mount *is* what causes `Failed to allocate manager object` |
| Web UI | ✅ serves on :443, setup wizard completes |
| Camera adoption | ✅ **UVC G5 PTZ adopts and reaches CONNECTED** |
| Streaming | ✅ three channels push to :7550, snapshots return |
| **PTZ** | ✅ **works well from the Protect UI** — pan/tilt/zoom all responsive |
| Smart detection | ✅ `ai-feature-console` runs |

**Partly working:**

- **Storage shows as unconfigured.** Upstream deletes `ustd*.deb` and substitutes
  a fake `ustorage` shell script; since UniFi OS 4.1.11 storage moved to gRPC
  `ustate`, which needs the real daemon. Reinstalling `ustd` restores the chain
  (`usdbd` → `/run/ustd.sock` → `ustate`) and stops Protect's permanent gRPC
  code-14 retry loop — but `ustate` then reports four **empty bays**, because
  slot mapping comes from enclosure hardware a container doesn't have. Recording
  gating therefore still sees no primary space. Full detail, including the
  `ustate dump states` output, in [`BREAK-LOG.md`](BREAK-LOG.md) §5a. **If you
  just want working storage, use
  [dciancu's fix](https://github.com/dciancu/unifi-protect-unvr-docker-arm64)** —
  it mocks unifi-core's gRPC storage client and is proven. Ours restores the real
  daemon instead, which is more faithful but does not yet yield a primary space.

**Gotchas that cost real time:**

- **The setup wizard hides the username — it is `root`.** With "samba compatible"
  off you get a password-only *"Set Console password"* screen. There is no default
  account to fall back on, and a wrong username returns **403**, which reads like a
  lockout rather than a bad username.
- **Don't pass `STORAGE_DISK`.** Nothing in the image reads it, upstream's own
  compose file omits it, and on a single-disk host it points at the disk holding
  everything.
- The documented "100 GB or Protect won't start" is really **~52 GB** — that is
  the `UFP_RECORDING_DISABLED` threshold in `unifi-protect.service`. 100 GB is
  where *full-time* recording begins.

**Note: This image does not support migration from UNVR 2.x.**

## Docker run example

```
docker run -d --name unifi-unvr  \
    --privileged \
    --tmpfs /run \
    --tmpfs /run/lock \
    --tmpfs /tmp \
    --tmpfs /var/opt/unifi-protect/tmp \
    -v /sys/fs/cgroup:/sys/fs/cgroup:ro \
    -v /storage/srv:/srv \
    -v /storage/data:/data \
    -v /storage/persistent:/persistent \
    --network host \
    snowsnoot/unifi-unvr:latest
```

## Docker compose example

```
version: '3'
services:
  unifi-protect:
    container_name: unifi-unvr
    privileged: true
    tmpfs:
      - '/run'
      - '/run/lock'
      - '/tmp'
      - '/var/opt/unifi-protect/tmp'
    volumes:
      - '/sys/fs/cgroup:/sys/fs/cgroup:ro'
      - '/storage/srv:/srv'
      - '/storage/data:/data'
      - '/storage/persistent:/persistent'
    network_mode: 'host'
    restart: unless-stopped
    image: 'snowsnoot/unifi-unvr:latest'
```

## Systemd unit file example

This systemd unit file assumes the above `docker-compose.yml` is placed in `/root/docker/compose`. Install it in `/etc/systemd/system/unifi-unvr.service` and then run `systemctl daemon-reload` and `systemctl enable unifi-unvr`

```
[Unit]
Description=Unifi UNVR
Requires=docker.service
After=docker.service
RequiresMountsFor=/storage

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/root/docker/compose
ExecStart=/usr/bin/docker compose -f docker-compose.yml up -d --remove-orphans
ExecStop=/usr/bin/docker compose -f docker-compose.yml down
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
```

## Issues with remote access

There is a known issue that remote access to your UNVR (via the Ubnt cloud) will not work with the console unless the primary network interface is named `enp0s2`. To achieve this on a Raspberry Pi 4, create the `/etc/systemd/network/99-enp0s2.link` file with the below content, replacing `xx:xx:xx:xx:xx:xx` with your actual MAC address, run `sudo update-initramfs -u` and then reboot.

```
[Match]
MACAddress=xx:xx:xx:xx:xx:xx

[Link]
Name=enp0s2

[Network]
DHCP=yes
```

## Issues running Systemd inside Docker

If you're getting the following error (or any systemd error):
```
Failed to create /init.scope control group: Read-only file system
Failed to allocate manager object: Read-only file system
[!!!!!!] Failed to allocate manager object.
Exiting PID 1...
```
Boot the system with kernel parameter `systemd.unified_cgroup_hierarchy=0`

See: https://github.com/moby/moby/issues/42275

## Build Instructions

The image can be built from the GitHub repo https://github.com/snowsnoot/unifi-unvr-arm64

```
git clone https://github.com/snowsnoot/unifi-unvr-arm64
cd unifi-unvr-arm64
scripts/fwextract.sh {unvr_firmware_download_url}
docker build -t {tag_name} .
```
Note: The UNVR firmware bundled on UBNT's website contains an outdated Protect deb file. You can fetch the newer deb file by checking the JSON output of the command below and looking in it for the Protect deb file. Then you can replace the .deb file in the `firmware` directory with the updated one before running `docker build`.

```
curl https://fw-update.ubnt.com/api/firmware-latest | jq
curl -o firmware/unifi_protect_<version>.deb {updated_protect_deb_url}
rm firmware/unifi_protect_<old_unifi_protect_version>.deb
```

Disclaimer: This creators of this repo and associated container images are not affiliated with Ubiquiti Networks in any way and no license or warranty is provided or implied. This repo only uses data and files that can be freely found on the internet. Use at your own risk.

Credits: This repo and container image is a fork of https://github.com/markdegrootnl/unifi-protect-arm64
