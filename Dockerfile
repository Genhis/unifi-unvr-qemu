# The firmware payload is aarch64-only (every unpacked UNVR package is an
# arm64 .deb) and the image only has a purpose on arm64 hardware, so the
# platform is pinned rather than inherited from the builder. On an arm64 host
# this is a no-op; on an x86_64 host it makes the build cross-build under
# binfmt/qemu instead of dying at the dpkg step with "package architecture
# (arm64) does not match system (amd64)".
#
# The pin goes through a build arg rather than a literal only to keep the
# buildx lint FromPlatformFlagConstDisallowed quiet; overriding it is a
# mistake, the deb payload below is arm64-only regardless.
ARG BASE_PLATFORM=linux/arm64
FROM --platform=${BASE_PLATFORM} debian:trixie-slim AS os

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get -y install --no-install-recommends \
            curl \
            ca-certificates \
            iproute2 \
            ethtool \
            avahi-daemon \
            sysstat \
            openssh-server \
            systemd \
            systemd-sysv \
 && rm -rf /var/lib/apt/lists/*
# openssh-server is what provides /etc/ssh/sshd_config, which the sed further
# down rewrites. Without it that step dies with "can't read ... No such file",
# and the "PermitRootLogin yes" tweak silently had no meaning.

# Checkpoint: base OS + tooling. `docker build --target os` stops here.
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

# A fresh container has no older Protect database to migrate: drop the
# upgrade/migrate/cleanup oneshots and their drop-ins so boot can't block on them.
RUN sed -i "s|data_directory = '/var/lib/postgresql/14/main'|data_directory = '/data/postgresql/14/main/data'|g" /etc/postgresql/14/main/postgresql.conf \
 && sed -i "s|#PermitRootLogin prohibit-password|PermitRootLogin yes|g" /etc/ssh/sshd_config \
 && rm -rf /lib/systemd/system/postgresql-cluster-14-main-upgrade.service \
           /lib/systemd/system/postgresql-cluster-14-protect-cleanup.service \
           /lib/systemd/system/postgresql-cluster-14-protect-migrate.service \
           /lib/systemd/system/postgresql-cluster-14-protect-upgrade.service \
           /lib/systemd/system/postgresql-cluster@14-main.service.d \
           /lib/systemd/system/postgresql-cluster@14-protect.service.d \
           /lib/systemd/system/postgresql-cluster-14-*.service.d \
 && rm -rf /lib/modules-load.d/*

RUN usermod -aG unifi-streaming unifi-protect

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
# Recording was never blocked by any of this - footage was being written to /srv
# throughout. This fixes reporting, and unblocks the camera settings UI.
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
FROM patched AS final

# usrmerge: /lib and /sbin are symlinks to usr/lib and usr/sbin, and BuildKit's
# COPY refuses to descend into a symlinked directory ("cannot copy to
# non-directory"). The trees that sit behind a symlink are therefore mapped to
# their real paths; everything else lands exactly where it is spelled.
# Consequence: a new top-level directory under static_files/ must be added here.
COPY static_files/usr /usr
COPY static_files/lib /usr/lib
COPY static_files/sbin /usr/sbin
COPY static_files/etc /etc

RUN systemctl enable fix-protect-perms.service

VOLUME ["/srv", "/data", "/persistent"]

# systemd treats SIGTERM as a re-exec; SIGRTMIN+3 is its shutdown signal.
# Without this, `docker stop` waits 10s and then SIGKILLs PID 1 (exit 137).
STOPSIGNAL SIGRTMIN+3

CMD ["/lib/systemd/systemd"]
