#!/bin/bash
set -e

# ---------------------------------------------------------------------------
# flock divergence from upstream (snowsnoot/unifi-unvr-arm64):
#
#   Upstream does everything in ./firmware -- downloads the 0.74 GB .bin there,
#   binwalks a multi-gigabyte tree there, repacks there, then deletes the mess.
#   That mixes disposable scratch with the build inputs we actually keep.
#
#   flock splits them along the project/system boundary:
#     scratch (.bin + binwalk tree) -> $FLOCK_CACHE   (system, disposable)
#     repacked debs + version file  -> emu/firmware/  (project, build inputs)
#
#   Other fixes: `set -e` + unmatched globs in the cleanup `rm` aborted the
#   script after a 0.74 GB download; dpkg-repack now runs under sudo so file
#   ownership inside the repacked debs is preserved.
# ---------------------------------------------------------------------------

FLOCK_CACHE="${FLOCK_CACHE:-/mnt/flock/cache}"
# FLOCK_FW_TAG lets a second firmware be extracted without colliding with the
# first one's scratch (e.g. pulling the AI-variant image for packages the plain
# UNVR image lacks).
scratch_dir="${FLOCK_CACHE}/fwextract${FLOCK_FW_TAG:+-${FLOCK_FW_TAG}}"
# FLOCK_FW_OUT redirects the build inputs elsewhere. Needed when harvesting a
# second firmware for a few packages: the default target is wiped on each run,
# which would destroy the primary extraction.
firmware_dir="${FLOCK_FW_OUT:-$(cd "$(dirname "$0")/.." && pwd)/firmware}"
firmware_filename=firmware.bin

if [[ $# -ne 1 ]]; then
  echo "ERROR: Incorrect number of arguments"
  echo "Usage: $0 {firmware_url}"
  echo
  echo "  scratch : ${scratch_dir}"
  echo "  output  : ${firmware_dir}"
  exit 1
fi

echo "==> scratch : ${scratch_dir}"
echo "==> output  : ${firmware_dir}"
echo

sudo apt-get update
sudo apt-get -y install curl binwalk dpkg-repack dpkg

mkdir -p "${scratch_dir}"
cd "${scratch_dir}"

# Clear only a previous extraction tree -- never the download. A failed run
# should not cost another 754 MB pull.
sudo rm -rf "_${firmware_filename}.extracted"

echo
if [[ -s "${firmware_filename}" ]]; then
  echo "==> reusing existing download ($(du -h "${firmware_filename}" | cut -f1))"
  echo "    delete ${scratch_dir}/${firmware_filename} to force a re-fetch"
else
  echo "==> downloading firmware"
  curl -fL --no-progress-meter -o "${firmware_filename}" "$1"
  ls -lh "${firmware_filename}"
fi

echo
echo "==> binwalk extraction (this is the multi-GB transient peak)"
# binwalk >= 2.3 refuses to run its third-party extractors as root unless told
# explicitly. Upstream's bare `sudo binwalk -e` aborts on any current binwalk.
sudo binwalk --run-as=root -e "${firmware_filename}"

extracted="_${firmware_filename}.extracted/squashfs-root"
if [[ ! -d "${extracted}" ]]; then
  echo "ERROR: expected ${extracted} -- binwalk layout changed (v3?)." >&2
  echo "Contents of extraction dir:" >&2
  ls -la "_${firmware_filename}.extracted/" >&2 || true
  exit 1
fi

echo
echo "==> identifying vendor packages"
# Upstream filtered on maintainer "@ubnt.com|@ui.com" alone. That silently drops
# real Protect dependencies, because Ubiquiti is inconsistent about the field:
#   ai-feature-console            -> unifi-protect-ai
#   ds, ms, msr, msp, mst, msf    -> "Ubiquiti"       (bare, no domain)
#   unifi-rclone                  -> uos-fw-dev
#   ubnt-opencv4-libs             -> admin@opencv.org (upstream's address)
# Every one of those is a hard dependency of unifi-protect, and ai-feature-console
# is pinned to an exact version published in NO apt repo -- so dropping it makes
# the whole build unsatisfiable, with an error that points at apt rather than here.
# Match the package name as well as the maintainer, and verify closure below.
dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W -f='${package} | ${Maintainer}\n' \
  | grep -Ei '@ubnt\.com|@ui\.com|\| *Ubiquiti|unifi|uos-|ubnt' \
  | cut -d '|' -f 1 | tr -d ' ' | sort -u > packages.txt
echo "    $(wc -l < packages.txt) packages"

# Safety net: whatever the filter thinks, anything unifi-protect or unifi-core
# hard-depends on that is installed here must be repacked too.
for anchor in unifi-protect unifi-core; do
  dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W -f='${Depends}\n' "${anchor}" 2>/dev/null \
    | tr ',' '\n' | sed 's/ *(.*//; s/|.*//; s/^ *//; s/ *$//' | grep -v '^$' | while read -r dep; do
      grep -qx "$dep" packages.txt && continue
      # only if it is actually installed in this image
      dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W "$dep" >/dev/null 2>&1 || continue
      echo "    + closure: $dep"
      echo "$dep" >> packages.txt
    done
done
sort -u -o packages.txt packages.txt

echo
echo "==> repacking"
while read -r pkg; do
  [[ -z "$pkg" ]] && continue
  sudo dpkg-repack --root="${extracted}/" --arch=arm64 "${pkg}"
done < packages.txt

sudo cp -p "${extracted}/usr/lib/version" ./version
sudo chown "$(id -u):$(id -g)" ./version ./*.deb

# Packages the container does not need. Tolerate absent globs: with `set -e`,
# upstream's bare `rm` aborted the whole run when a pattern matched nothing.
for pattern in 'ble-http-transport*.deb' 'kmod*.deb' 'linux-image*.deb' \
               'ubnt-rpsd*.deb' 'ustd*.deb'; do
  # shellcheck disable=SC2086
  rm -f $pattern
done

echo
echo "==> moving build inputs into the project"
mkdir -p "${firmware_dir}"
rm -f "${firmware_dir}"/*.deb "${firmware_dir}/version"
mv ./*.deb ./version "${firmware_dir}/"

echo
if [[ -n "${FLOCK_KEEP_SCRATCH:-}" ]]; then
  echo "==> keeping scratch at ${scratch_dir} (FLOCK_KEEP_SCRATCH set)"
  echo "    full package inventory, including non-Ubiquiti maintainers:"
  dpkg-query --admindir="${extracted}/var/lib/dpkg/" \
    -W -f='${Package} ${Version} | ${Maintainer}\n' 2>/dev/null \
    > "${scratch_dir}/all-installed-packages.txt" || true
  echo "    -> ${scratch_dir}/all-installed-packages.txt ($(wc -l < "${scratch_dir}/all-installed-packages.txt" 2>/dev/null || echo 0) entries)"
else
  echo "==> discarding scratch"
  cd /
  sudo rm -rf "${scratch_dir}"
fi

echo
echo "==> done. build inputs in ${firmware_dir}:"
ls -lh "${firmware_dir}" | tail -n +2
echo
echo "    firmware version: $(cat "${firmware_dir}/version" 2>/dev/null)"
echo "    bundled Protect : $(ls "${firmware_dir}" | grep -i '^unifi-protect' || echo 'none found')"
