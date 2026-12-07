#!/bin/bash
# Download the UNVR firmware and repack its Ubiquiti packages into
# firmware/*.deb (+ version, MANIFEST), all inside a throwaway rootless Podman
# container (`podman run --rm`).
#
# Nothing is installed on the host and nothing runs as the host's root:
# src/fwextract.sh needs apt, binwalk and real file ownership for
# dpkg-repack, and gets them as "root" in your user namespace. The download
# and the multi-GB extraction tree stay in ./cache and are deleted afterwards.
#
# Usage, from anywhere:
#   ./extract-firmware.sh <UNVR firmware .bin URL>
#
# Needs ~5 GB free next to this script during the run.
# FLOCK_KEEP_SCRATCH=1 keeps ./cache (the .bin is then reused by the next run);
# remove it later with `podman unshare rm -rf cache`, because the extracted
# files belong to your container's users.

set -euo pipefail

url=${1:?usage: $0 <UNVR firmware .bin URL from ui.com/download>}
repo=$(cd "$(dirname "$0")" && pwd)

mkdir -p "$repo/cache" "$repo/firmware"

# Native (amd64) container: extraction needs no emulation, dpkg-repack is told
# --arch=arm64 explicitly.
podman run --rm \
    -v "$repo/src/fwextract.sh:/work/fwextract.sh:ro" \
    -v "$repo/firmware:/out" \
    -v "$repo/cache:/cache" \
    -e FLOCK_CACHE=/cache \
    -e FLOCK_FW_OUT=/out \
    -e FLOCK_KEEP_SCRATCH="${FLOCK_KEEP_SCRATCH:-}" \
    -e FLOCK_FW_TAG="${FLOCK_FW_TAG:-}" \
    docker.io/library/debian:trixie-slim \
    bash /work/fwextract.sh "$url"

rmdir "$repo/cache" 2>/dev/null || true

cd "$repo/firmware"
echo
echo "firmware version : $(cat version)"
echo "packages         : $(ls ./*.deb | wc -l)"
echo "Protect          : $(ls | grep '^unifi-protect_' || echo 'MISSING')"
echo "unifi-core       : $(ls | grep '^unifi-core_' || echo 'MISSING')"
echo "MANIFEST         : $(wc -l < MANIFEST) entries"
echo
echo "Next: podman build -t localhost/unifi-unvr-emu:latest ."
