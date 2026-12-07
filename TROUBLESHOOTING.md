# Troubleshooting

[Console doesn't come up](#console-doesnt-come-up) ·
[A device doesn't show up](#a-device-doesnt-show-up) ·
[Known harmless errors](#known-harmless-errors) ·
[Build problems](#build-problems)

Many failures here point somewhere other than their cause; [BREAK-LOG.md](BREAK-LOG.md)
lists the ones met so far, with how each presented.

## Console doesn't come up

Start with the readiness checks in [INSTALL.md](INSTALL.md#4-start), then:
```bash
podman exec unifi-unvr systemctl list-units --failed
podman exec unifi-unvr sh -c 'for u in unifi-core unifi-protect ulp-go nginx postgresql@14-main; do echo "$u $(systemctl is-active $u) restarts=$(systemctl show -p NRestarts --value $u)"; done'
podman exec unifi-unvr journalctl -b -u unifi-core -u unifi-protect -u ulp-go -u nginx --no-pager | tail -n 100
podman exec unifi-unvr sh -c 'grep -E "^20" /data/unifi-core/logs/errors.log | grep -vE "resolv.conf|timezone|hostname" | tail -n 30'
podman exec unifi-unvr tail -n 30 /data/ulp-go/log/warning.log
podman exec unifi-unvr nginx -t
```

- **Everything restart-loops, high CPU, memory going up and down:** usually
  PostgreSQL isn't running and everything that needs it keeps retrying. Check
  `journalctl -b -u postgresql@14-main`. `Could not create log file` there means the
  data belongs to other user IDs than the image's (BREAK-LOG 16):
  `podman exec unifi-unvr journalctl -b -u unvr-remap-ids`.
- **systemd itself hangs** (PID 1 at 100% CPU, `systemctl` doesn't answer): find the
  system call it loops on. Run `podman inspect -f '{{.State.Pid}}' unifi-unvr` as your
  user, then as admin `sudo timeout 10 strace -f -c -p <PID>`. QEMU can also trace a
  single program: run it with `QEMU_STRACE=1` set.

## A device doesn't show up

In this order:

1. **Does it answer?** `sudo tcpdump -ni <lan-if> udp port 10001` on the host: probes
   go out from two source ports (unifi-core changes it every second, Protect keeps
   one), and the device replies. No replies: cabling, PoE, VLAN or subnet. Replies but
   no device: check the firewall ([INSTALL.md](INSTALL.md#6-firewall)); tcpdump sees
   packets before nftables drops them.
2. **unifi-core's view:** `/data/unifi-core/logs/discovery.client.log`. A one-time
   "new device" pop-up comes from here, not from Protect.
3. **Protect's view:** `/srv/unifi-protect/logs/discovery.client.log` must not be
   empty. If it is, check which interfaces Protect was given:
   `podman exec unifi-unvr sh -c 'tr "\0" "\n" < /proc/$(systemctl show -p MainPID --value unifi-protect)/environ | grep NODE_CONFIG'`
   (see [INSTALL.md](INSTALL.md#7-adopting-devices) to change them).
4. **Adoption itself:** `tail -F /srv/unifi-protect/logs/devices.*.log` while clicking Adopt.
5. **Only then** factory-reset the device, after removing any stale entry in Protect.

## Known harmless errors

These appear in `/data/unifi-core/logs/errors.log` or Protect's logs and don't
affect the UI:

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

## Build problems

The build stops on purpose when a firmware change breaks a patch (storage shim,
Protect's interface list) or `firmware/` is incomplete. To inspect an intermediate
state, stop at a stage: `podman build --target firmware -t unvr-debug .` (stages:
`os`, `repos`, `firmware`, `patched`, `final`). Extraction and packaging pitfalls are
in BREAK-LOG 1–7.
