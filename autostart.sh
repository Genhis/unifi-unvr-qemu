#!/bin/bash
# Start the console when the host boots, and shut it down cleanly when the
# host shuts down, through a systemd user unit that runs start.sh / stop.sh.
#
#   ./autostart.sh enable     install the unit, enable it, start it now
#   ./autostart.sh disable    stop running it at boot (the container keeps running)
#   ./autostart.sh status
#
# Not a Podman restart policy or Quadlet unit: those stop the container with a
# signal, which systemd inside never sees under qemu (see stop.sh), so
# PostgreSQL would be killed at every host shutdown.
#
# Without lingering, user units only run while you are logged in. Enabling
# lingering needs an admin once: sudo loginctl enable-linger <user>
set -euo pipefail

repo=$(cd "$(dirname "$0")" && pwd)
unit=unifi-unvr.service
unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
stop_timeout=${UNVR_STOP_TIMEOUT:-300}

write_unit() {
    mkdir -p "$unit_dir"
    {
        cat <<EOF
# Installed by $repo/autostart.sh; re-run it after moving the repository.
[Unit]
Description=UniFi OS console (unifi-unvr container)

[Service]
Type=oneshot
RemainAfterExit=yes
EOF
        # Keep the settings start.sh and stop.sh were run with.
        [[ -n ${UNVR_HOME:-} ]] && echo "Environment=\"UNVR_HOME=$UNVR_HOME\""
        echo "Environment=\"UNVR_STOP_TIMEOUT=$stop_timeout\""
        cat <<EOF
ExecStart="$repo/start.sh"
ExecStop="$repo/stop.sh"
TimeoutStartSec=5min
# stop.sh waits up to UNVR_STOP_TIMEOUT for a clean poweroff, then forces it.
TimeoutStopSec=$((stop_timeout + 60))

[Install]
WantedBy=default.target
EOF
    } > "$unit_dir/$unit"
}

case ${1:-} in
enable)
    write_unit
    systemctl --user daemon-reload
    systemctl --user enable --now "$unit"
    echo "Enabled. Start and stop with: systemctl --user start|stop $unit"
    if [[ $(loginctl show-user "$USER" -p Linger --value 2>/dev/null) != yes ]]; then
        echo
        echo "Lingering is off, so the console only starts when you log in and stops"
        echo "when you log out. To start it at boot, an admin must run once:"
        echo "  sudo loginctl enable-linger $USER"
    fi
    ;;
disable)
    systemctl --user disable "$unit" 2>/dev/null || true
    rm -f "$unit_dir/$unit"
    systemctl --user daemon-reload
    echo "Disabled. The container keeps running; stop it with ./stop.sh."
    ;;
status)
    systemctl --user status "$unit" --no-pager || true
    echo "Linger: $(loginctl show-user "$USER" -p Linger --value 2>/dev/null || echo unknown)"
    ;;
*)
    echo "usage: $0 enable|disable|status" >&2
    exit 1
    ;;
esac
