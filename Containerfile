# UniFi OS + Protect (UNVR firmware) for an x86-64 host, built and run with
# rootless Podman:
#
#   ./extract-firmware.sh <UNVR firmware .bin URL>   # fills firmware/
#   podman build -t localhost/unifi-unvr-emu:latest .
#   ./start.sh
#
# The firmware payload is arm64-only, so the image is arm64 and every process
# in it, at build time and at run time, runs under qemu-user via binfmt_misc.
# The pin goes through a build arg only to keep the buildx lint
# FromPlatformFlagConstDisallowed quiet; do not override it. On an arm64 host
# the pin is a no-op and the qemu workarounds below are harmless.
#
# Docker can build this file too (`docker build -f Containerfile .`), but only
# Podman is tested; start.sh and stop.sh are Podman-only.
ARG BASE_PLATFORM=linux/arm64
FROM --platform=${BASE_PLATFORM} docker.io/library/debian:trixie-slim AS os

ARG DEBIAN_FRONTEND=noninteractive

# sshd and avahi are not installed on purpose: with host networking sshd would
# fight the host's for port 22 and avahi would announce a second mDNS host on
# the LAN. Use `podman exec`. If a firmware package pulls either in as a
# dependency, it is masked further down.
#
# Changing what is installed can renumber the system users (IDs are handed out
# in install order). unvr-remap-ids.service re-owns the files in the volumes
# at the next boot, so existing installs keep working (BREAK-LOG 16).
RUN apt-get update \
 && apt-get -y install --no-install-recommends \
            curl \
            ca-certificates \
            iproute2 \
            ethtool \
            sysstat \
            systemd \
            systemd-sysv \
 && rm -rf /var/lib/apt/lists/*

# Checkpoint: base OS + tooling. `podman build --target os` stops here.
# ARG does not cross a stage boundary - every stage that runs apt has to
# re-declare DEBIAN_FRONTEND or the installs turn interactive.
FROM os AS repos
ARG DEBIAN_FRONTEND=noninteractive

RUN install -d /usr/share/postgresql-common/pgdg \
 && curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
            https://www.postgresql.org/media/keys/ACCC4CF8.asc \
 && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" > /etc/apt/sources.list.d/postgresql.list \
 && curl -fsSL -o /usr/share/keyrings/nginx-archive-keyring.asc \
            https://nginx.org/keys/nginx_signing.key \
 && echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.asc] https://nginx.org/packages/mainline/debian trixie nginx" > /etc/apt/sources.list.d/nginx.list \
 && apt-get update \
 && apt-get -y install --no-install-recommends nginx postgresql-14 postgresql-14-pgvector \
 && rm -rf /var/lib/apt/lists/*

# Checkpoint: nginx + postgresql-14 + pgvector from upstream repos.
FROM repos AS firmware
ARG DEBIAN_FRONTEND=noninteractive

COPY firmware/version /usr/lib/version
# The debs below come in through a bind mount, and bind-mount contents are not
# part of the build cache key (BREAK-LOG 7). firmware/MANIFEST holds the
# sha256 of every deb, so copying it here makes the cache key follow the
# actual packages: new debs -> new MANIFEST -> this layer and the install
# below are rebuilt. It also records in the image which payload it was built
# from. scripts/fwextract.sh writes it.
COPY firmware/MANIFEST /usr/lib/unvr-emu-firmware.sha256

RUN --mount=type=bind,source=firmware,target=/var/tmp/firmware,ro \
    apt-get update \
 && apt-get -y install --no-install-recommends -o Dpkg::Options::="--force-confnew" \
        /var/tmp/firmware/*.deb \
 && rm -rf /var/lib/apt/lists/*

# Checkpoint: every Ubiquiti deb installed, nothing patched yet. Under
# `--target firmware` the files worth looking at are
# /usr/share/unifi-core/app/service.js and /lib/systemd/system/postgresql-*.
FROM firmware AS patched
ARG DEBIAN_FRONTEND=noninteractive

# Remove the default "main" cluster that the postgresql-14 package creates at
# build time. UniFi's pg-cluster-setup links
# /etc/postgresql/14/main -> /data/postgresql/14/main/conf with `ln -snf`;
# with a real directory already there, the link lands inside it, the cluster
# config never reaches /data, and at the next boot pg-cluster-setup sees an
# empty conf/ and wipes the main database (all UniFi OS accounts with it).
# pg-cluster-setup creates the cluster itself, with trust auth on localhost.
#
# A fresh container has no older Protect database to migrate: drop the
# upgrade/migrate/cleanup oneshots and their drop-ins so boot can't block on them.
RUN pg_dropcluster 14 main || true; \
    rm -rf /etc/postgresql/14/main /var/lib/postgresql/14/main; \
    test ! -e /etc/postgresql/14/main \
 && rm -rf /lib/systemd/system/postgresql-cluster-14-main-upgrade.service \
           /lib/systemd/system/postgresql-cluster-14-protect-cleanup.service \
           /lib/systemd/system/postgresql-cluster-14-protect-migrate.service \
           /lib/systemd/system/postgresql-cluster-14-protect-upgrade.service \
           /lib/systemd/system/postgresql-cluster@14-main.service.d \
           /lib/systemd/system/postgresql-cluster@14-protect.service.d \
           /lib/systemd/system/postgresql-cluster-14-*.service.d \
 && rm -rf /lib/modules-load.d/*

RUN usermod -aG unifi-streaming unifi-protect

# static_files/ replaces the firmware's Protect pre-start hook with an older
# copy. Keep the firmware's own next to it, so the two can be diffed if
# Protect fails during startup.
RUN hook=/usr/share/unifi-protect/app/hooks/pre-start; \
    if [ -e "$hook" ]; then cp -a "$hook" "$hook.firmware-orig"; fi

# static_files/ puts wrappers at /usr/bin/sudo and /usr/sbin/nginx. Divert the
# real binaries first (to sudo.real / nginx.real, which the wrappers call), so
# the COPY below does not overwrite them:
#   sudo  - setuid has no effect under qemu-user, so sudo never becomes root
#           for service users. ulp-go needs `sudo ubnt-tools id` to start.
#   nginx - unifi-core rewrites its nginx config and runs `nginx -s reload`
#           itself; the wrapper moves the listeners off 443/80 first.
RUN dpkg-divert --local --rename --divert /usr/bin/sudo.real  --add /usr/bin/sudo \
 && dpkg-divert --local --rename --divert /usr/sbin/nginx.real --add /usr/sbin/nginx \
 && test -x /usr/bin/sudo.real && test -x /usr/sbin/nginx.real

# flock: present /srv as a disk in bay 1 so Protect reports storage as operational.
# Protect gates on DISK PRESENCE, not capacity: with no drive in a bay it shows
# "Drive Not Found" on the Control Plane storage pane and "Please insert a
# compatible storage disk" on every camera's settings tab. Since UniFi OS 4.1.11
# that state comes from the gRPC ustate service backed by ustd, and in a container
# ustd reports four EMPTY bays because slot mapping needs enclosure hardware
# (i2c ui-ese / ui-hdd-pwrctl) that no container has. No block device fixes this -
# not a loop device, not iSCSI - because the BAY is the gate, not the disk.
#
# flockStorageDisk.js decorates the real client, rewriting only diskState,
# flashState and spaceState; everything else passes through untouched.
# Approach credited to dciancu/unifi-protect-unvr-docker-arm64 (no licence there,
# so this is an independent implementation).
#
# The trailing grep makes the build FAIL LOUDLY if the bundle changes and the
# import string stops matching, rather than silently shipping an unpatched image.
RUN set -eux; \
    cd /usr/share/unifi-core/app; \
    grep -qF "storage/v2/api_grpc_pb.js" service.js; \
    sed -i "s|import {StorageAPIClient}from'@ubnt/unifi-protobufs/unifi/firmware/storage/v2/api_grpc_pb.js';|import {StorageAPIClient}from'./flockStorageDisk.js';|" service.js; \
    grep -qF "from'./flockStorageDisk.js'" service.js

# Checkpoint: service.js now imports ./flockStorageDisk.js. The decorator
# itself only arrives in the COPY below, so `--target patched` legitimately
# does NOT contain it.

# qemu-user workaround library, built for arm64 (src/qemu-peergroups-fix.c):
# makes getsockopt(SO_PEERGROUPS) fail cleanly so systemd (PID 1) does not
# spin at 100% CPU, and reports a 64-byte cache line so nginx can size its
# hash tables. Preloaded into every process at the very end of the build.
FROM os AS qemufix
ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get -y install --no-install-recommends gcc libc6-dev \
 && rm -rf /var/lib/apt/lists/*
COPY src/qemu-peergroups-fix.c /tmp/
RUN gcc -O2 -Wall -shared -fPIC -o /tmp/libunvr-qemufix.so /tmp/qemu-peergroups-fix.c

FROM patched AS final

# usrmerge: /lib and /sbin are symlinks to usr/lib and usr/sbin, and COPY
# refuses to descend into a symlinked directory ("cannot copy to
# non-directory"). The trees that sit behind a symlink are therefore mapped to
# their real paths; everything else lands exactly where it is spelled.
# Consequence: a new top-level directory under static_files/ must be added here.
COPY static_files/usr /usr
COPY static_files/lib /usr/lib
COPY static_files/sbin /usr/sbin
COPY static_files/etc /etc

# nginx: UI on 8443/8080 instead of 443/80 (a rootless container on the host
# network cannot bind privileged ports), and hash bucket sizes that fit under
# qemu. Applied now as well as at every start: nginx's own `nginx -t` runs
# before any drop-in, so the hash-size fix must already be in nginx.conf.
#
# Masked units:
#   bootup-*-invoke - hardware bring-up on a real UNVR (LEDs, fans, drive
#                     bays). Upstream masked them because they can erase /srv
#                     when a new container is created (fd0c292); a later
#                     rework dropped the mask by accident.
#   ubnd            - hardware button daemon; with no /dev/input/event0 it
#                     restarts every 3 s, which costs CPU under qemu.
#   ssh, avahi      - see the package list at the top; only matter if a
#                     firmware package pulled them in.
#
# The final `test` guards against static_files/etc ever shipping
# /etc/postgresql/14/main again (see the cluster comment above).
RUN /usr/local/sbin/unvr-nginx-ports \
 && grep -q map_hash_bucket_size /etc/nginx/nginx.conf \
 && systemctl enable fix-protect-perms.service \
                     unvr-remap-ids.service \
                     unvr-identity.service \
                     unvr-nginx-ports.path \
 && systemctl mask bootup-top-invoke.service bootup-bottom-invoke.service \
                   ssh.service ssh.socket \
                   avahi-daemon.service avahi-daemon.socket \
                   ubnd.service \
 && rm -f /etc/ssh/ssh_host_* \
 && test ! -e /etc/postgresql/14/main

# Protect runs its own device discovery, but only on interfaces listed in its
# config or named br<N> (a real UNVR's LAN is br0). With host networking the
# LAN is the host's interface (e.g. enp34s0), so Protect never saw unadopted
# devices, although unifi-core did and showed its adoption pop-up.
# unvr-protect-interfaces.service adds the host's default-route interface at
# every boot, through NODE_CONFIG (see static_files/usr/local/sbin/
# unvr-protect-interfaces). node-config replaces lists, so it needs the
# firmware's own list, saved here. The build stops if the setting can't be read.
RUN cd /usr/share/unifi-protect/app \
 && install -d /usr/lib/unvr-emu \
 && NODE_ENV=production /usr/bin/node24 -e 'process.stdout.write(JSON.stringify(require("config").get("networkInterfaces")))' \
        > /usr/lib/unvr-emu/protect-interfaces.json \
 && v=$(cat /usr/lib/unvr-emu/protect-interfaces.json) \
 && case "$v" in '["'*'"]') echo "Protect's own discovery interfaces: $v" ;; \
        *) echo "could not read Protect's networkInterfaces: $v" >&2; exit 1 ;; esac \
 && systemctl enable unvr-protect-interfaces.service

# Load the qemu workaround into every process, PID 1 included.
# Must be the last RUN: it applies to all later build steps too.
COPY --from=qemufix /tmp/libunvr-qemufix.so /usr/lib/aarch64-linux-gnu/libunvr-qemufix.so
RUN echo /usr/lib/aarch64-linux-gnu/libunvr-qemufix.so > /etc/ld.so.preload

VOLUME ["/srv", "/data", "/persistent"]

# systemd's shutdown signal. Under qemu-user real-time signals are renumbered
# and systemd never sees it, so stop the container with ./stop.sh, which asks
# systemd to power off directly instead of sending a signal.
STOPSIGNAL SIGRTMIN+3

CMD ["/lib/systemd/systemd"]
