FROM arm64v8/debian:11

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get -y install --no-install-recommends \
            curl \
            gnupg2 \
            apt-transport-https \
            ca-certificates \
            pcregrep \
            iproute2 \
            ethtool \
            avahi-daemon \
            avahi-utils \
            lsb-release \
            sysstat \
            debian-archive-keyring

# flock: removed `curl deb.nodesource.com/setup_16.x | bash -`.
# Node 16 is long EOL (the setup script now exits non-zero and fails the build),
# and it is unnecessary regardless: the firmware ships node20 and node24 as debs,
# and unifi-protect 7.1.77 / unifi-core 5.1.117 both require node24 >= 24.8.0.

RUN curl https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor | tee /etc/apt/trusted.gpg.d/apt.postgresql.org.gpg >/dev/null \
 && echo "deb http://apt.postgresql.org/pub/repos/apt/ bullseye-pgdg main" > /etc/apt/sources.list.d/postgresql.list

RUN apt-get -y install --no-install-recommends systemd

COPY firmware/*.deb /var/tmp/
COPY firmware/version /usr/lib/version

RUN apt-get -y install --no-install-recommends /var/tmp/ubnt-archive-keyring_*_arm64.deb

RUN echo 'deb https://apt.artifacts.ui.com bullseye main release beta' > /etc/apt/sources.list.d/ubiquiti.list \
 && chmod 666 /etc/apt/sources.list.d/ubiquiti.list

RUN curl https://nginx.org/keys/nginx_signing.key | gpg --dearmor > /usr/share/keyrings/nginx-archive-keyring.gpg 

RUN echo "deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/mainline/debian `lsb_release -cs` nginx" > /etc/apt/sources.list.d/nginx.list

RUN apt-get update \
 && apt-get -y install --no-install-recommends nginx \
 && apt-get -y install --no-install-recommends -o Dpkg::Options::="--force-confnew" /var/tmp/*.deb

RUN rm -f /var/tmp/*.deb \
 && sed -i "s|data_directory = '/var/lib/postgresql/14/main'|data_directory = '/data/postgresql/14/main/data'|g" /etc/postgresql/14/main/postgresql.conf \
 && sed -i "s|#PermitRootLogin prohibit-password|PermitRootLogin yes|g" /etc/ssh/sshd_config \
 && rm -rf /lib/systemd/system/postgresql-cluster@9.6-protect.service.d \
           /lib/systemd/system/postgresql-cluster-14-main-upgrade.service \
           /lib/systemd/system/postgresql-cluster-14-protect-cleanup.service \
           /lib/systemd/system/postgresql-cluster-14-protect-migrate.service \
           /lib/systemd/system/postgresql-cluster-14-protect-upgrade.service \
           /lib/systemd/system/postgresql-cluster\@14-main.service.d \
           /lib/systemd/system/postgresql-cluster\@14-protect.service.d \
 && (pg_lsclusters -h 2>/dev/null | awk '$1=="9.6"{print $2}' | xargs -r -n1 pg_dropcluster --stop 9.6) \
 && rm -rf /lib/modules-load.d/*

RUN usermod -G unifi-streaming unifi-protect
RUN systemctl disable bootup-top-invoke.service \
 && systemctl mask bootup-top-invoke.service \
 && systemctl disable bootup-bottom-invoke.service \
 && systemctl mask bootup-bottom-invoke.service

# flock: report /srv as a SPACE_TYPE_DATA space so Protect stops treating storage
# as unconfigured. Since UniFi OS 4.1.11 storage comes from the gRPC ustate
# service backed by ustd; in a container ustd finds four EMPTY BAYS because slot
# mapping needs enclosure hardware (i2c ui-ese / ui-hdd-pwrctl) no container has.
# Swap unifi-core's StorageAPIClient for one that reports the truth about /srv
# (static_files/usr/share/unifi-core/app/mockStorageAPIClient.js, copied below).
#
# Approach credited to dciancu/unifi-protect-unvr-docker-arm64, which solved this
# first; the implementation is our own, as their repo carries no licence.
#
# NOTE recording was never actually blocked by this: UFP_RECORDING_DISABLED was
# empty and footage was written to /srv throughout. This fixes the reporting.
#
# The trailing grep makes the build FAIL LOUDLY if the bundle changes and the
# import string no longer matches, rather than silently shipping an unpatched image.
RUN set -eux; \
    cd /usr/share/unifi-core/app; \
    grep -qF "storage/v2/api_grpc_pb.js" service.js; \
    sed -i "s|import {StorageAPIClient}from'@ubnt/unifi-protobufs/unifi/firmware/storage/v2/api_grpc_pb.js';|import {StorageAPIClient}from'./mockStorageAPIClient.js';|" service.js; \
    grep -qF "from'./mockStorageAPIClient.js'" service.js

COPY static_files/etc /etc/
COPY static_files/usr /usr/
COPY static_files/sbin /sbin/
COPY static_files/lib /lib/

RUN systemctl enable fix-protect-perms.service

VOLUME ["/srv", "/data", "/persistent"]

CMD ["/lib/systemd/systemd"]

