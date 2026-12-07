#!/bin/bash
# Shut the container down cleanly.
#
# `podman stop` alone does not work here: it sends SIGRTMIN+3 to systemd, and
# qemu-user renumbers real-time signals, so the emulated systemd never sees a
# halt request and podman kills everything after the timeout (PostgreSQL
# included). Asking systemd directly avoids signals altogether.

name=unifi-unvr
timeout_s=${UNVR_STOP_TIMEOUT:-300}

if [ "$(podman inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != "true" ]; then
    echo "$name is not running."
    exit 0
fi

echo "Asking systemd in $name to power off (up to ${timeout_s}s under emulation)..."
podman exec "$name" systemctl --no-block poweroff 2>/dev/null

if timeout "$timeout_s" podman wait "$name" >/dev/null 2>&1; then
    echo "Stopped cleanly."
else
    echo "Still running after ${timeout_s}s; forcing it to stop." >&2
    podman stop -t 10 "$name"
fi
