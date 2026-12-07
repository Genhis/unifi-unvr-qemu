#!/bin/bash
# Start the UniFi Protect test container by hand (no service, no autostart).
# Data lives in ~/unvr (override with UNVR_HOME=/some/path ./start.sh).
#
# The container is created once and then reused: some UniFi OS state lives
# inside the container, outside the mounted folders, and recreating the
# container would wipe it (this is how the console's owner account got lost).
# After rebuilding the image, recreate it explicitly:
#   ./stop.sh && UNVR_RECREATE=1 ./start.sh
set -euo pipefail

name=unifi-unvr
image=localhost/unifi-unvr-emu:latest
base=${UNVR_HOME:-$HOME/unvr}
mkdir -p "$base/srv" "$base/data" "$base/persistent"

# A fixed machine ID, so it stays the same if the container is recreated.
if [ ! -s "$base/machine-id" ]; then
    tr -d '-' < /proc/sys/kernel/random/uuid > "$base/machine-id"
fi

lan_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')

if podman container exists "$name" && [ "${UNVR_RECREATE:-0}" != 1 ]; then
    if [ "$(podman inspect -f '{{.State.Running}}' "$name")" = "true" ]; then
        echo "$name is already running."
        exit 0
    fi
    podman start "$name" >/dev/null
    echo "Started the existing container."
else
    if podman container exists "$name"; then
        echo "UNVR_RECREATE=1: removing the old container. State kept only inside it" >&2
        echo "(such as the main PostgreSQL database, unless it is under /data) is lost." >&2
        podman rm -f "$name" >/dev/null
    fi
    # --cgroups=split: the container runs inside the cgroup of whatever starts
    # it. Started by the autostart unit (autostart.sh), it then belongs to that
    # unit, so at host shutdown systemd runs stop.sh (clean poweroff) before
    # anything else signals the container's processes.
    #
    # Host networking: Protect discovers PoE devices by LAN broadcast (UDP 10001)
    # and devices connect back to the host's IP. The container still runs inside
    # your user namespace, so it cannot change the host's network configuration.
    podman run -d --name "$name" \
        --privileged --systemd=always \
        --cgroups=split \
        --network host \
        --hostname unvr --add-host unvr:127.0.1.1 \
        --tmpfs /var/opt/unifi-protect/tmp \
        -v "$base/srv:/srv" \
        -v "$base/data:/data" \
        -v "$base/persistent:/persistent" \
        -v "$base/machine-id:/etc/machine-id:ro" \
        --stop-timeout 180 \
        "$image" >/dev/null
    echo "Created and started a new container."
fi

echo "Booting under emulation takes a while; follow it with:"
echo "  podman exec -it $name journalctl -f"
echo "Web UI once nginx is up: https://${lan_ip:-<this-host-IP>}:8443/"
echo "Stop with: ./stop.sh (or systemctl --user stop unifi-unvr, with autostart)"
