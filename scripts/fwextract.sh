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
#   script after a 0.74 GB download; dpkg-repack runs as root so file
#   ownership inside the repacked debs is preserved.
#
# Run this through ../extract-firmware.sh, never directly on the host. It
# installs packages with apt, runs binwalk's extractors as root and unpacks
# an untrusted multi-GB firmware image; the wrapper does all of that inside a
# throwaway rootless Podman container, where "root" is only your own user.
# The guard below refuses to run anywhere else.
#
# Output, in $FLOCK_FW_OUT (default ../firmware):
#   *.deb      the repacked Ubiquiti packages
#   version    the firmware's /usr/lib/version
#   MANIFEST   sha256 of version and every deb. The Containerfile copies it in
#              before installing the debs, so that new debs invalidate the
#              build cache (bind-mounted files are not part of the cache key).
# ---------------------------------------------------------------------------

if [[ ! -e /run/.containerenv && ! -e /.dockerenv ]]; then
  echo "ERROR: $0 must run inside a throwaway container." >&2
  echo "       Use ./extract-firmware.sh <firmware_url> from the repository root." >&2
  exit 1
fi
if [[ $(id -u) -ne 0 ]]; then
  echo "ERROR: $0 must run as root inside its container." >&2
  exit 1
fi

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

# binutils provides `ar`, used below to validate every deb; binwalk needs
# unsquashfs (squashfs-tools) for the rootfs.
apt-get update -qq
apt-get -y -qq install --no-install-recommends \
  curl ca-certificates binwalk dpkg-repack dpkg binutils squashfs-tools >/dev/null

mkdir -p "${scratch_dir}"
cd "${scratch_dir}"

# Clear only a previous extraction tree -- never the download. A failed run
# should not cost another 754 MB pull.
rm -rf "_${firmware_filename}.extracted"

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
# explicitly. Upstream's bare `binwalk -e` aborts on any current binwalk.
binwalk --run-as=root -e "${firmware_filename}"

extracted="_${firmware_filename}.extracted/squashfs-root"
if [[ ! -d "${extracted}" ]]; then
  echo "ERROR: expected ${extracted} -- binwalk layout changed (v3?)." >&2
  echo "Contents of extraction dir:" >&2
  ls -la "_${firmware_filename}.extracted/" >&2 || true
  exit 1
fi

echo
echo "==> identifying Ubiquiti packages"
# Everything that is not Ubiquiti is installed natively by apt from the trixie
# repos, so repacking the firmware's copy would only override the distro build.
# Two signals are needed because the Maintainer field is inconsistent:
#   @ui.com / @ubnt.com / bare "Ubiquiti" -> ds, ms, msf, msp, msr, mst, ...
#   unifi-protect-ai                      -> ai-feature-console
#   uos-fw-dev                            -> unifi-rclone
#   admin@opencv.org                      -> ubnt-opencv4-libs
# hence the package-name test as well. Status is checked too: a virtual
# dependency (dnsutils, provided by bind9-dnsutils) has an `un` stub that
# dpkg-query -W matches, but dpkg-repack calls dpkg-query -s, which fails, and
# `set -e` then aborts the whole repack loop.
declare -A pkg_maint pkg_state
while IFS=$'\t' read -r name maint state; do
  pkg_maint["$name"]=$maint
  pkg_state["$name"]=$state
done < <(dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W \
           -f='${Package}\t${Maintainer}\t${db:Status-Status}\n')

is_ubiquiti() {
  local pkg=$1 maint
  [[ ${pkg_state[$pkg]:-} == installed ]] || return 1
  maint=${pkg_maint[$pkg]:-}
  [[ $maint =~ (ubnt\.com|ui\.com|Ubiquiti|unifi|uos-fw-dev|opencv\.org) ]] && return 0
  [[ $pkg =~ ^(unifi|ubnt|uos|ai-feature) ]] && return 0
  return 1
}

while read -r pkg; do
  if is_ubiquiti "$pkg"; then echo "$pkg"; fi
done < <(dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W -f='${Package}\n' | sort -u) \
  > packages.txt

# Safety net: a hard dependency of unifi-protect or unifi-core that is
# Ubiquiti-built must be repacked even if both signals missed it. Non-Ubiquiti
# dependencies are the common case and are left to apt.
for anchor in unifi-protect unifi-core; do
  dpkg-query --admindir="${extracted}/var/lib/dpkg/" -W -f='${Depends}\n' "${anchor}" 2>/dev/null \
    | tr ',' '\n' | sed 's/ *(.*//; s/|.*//; s/^ *//; s/ *$//' | grep -v '^$' | while read -r dep; do
      if grep -qx "$dep" packages.txt; then continue; fi
      if is_ubiquiti "$dep"; then
        echo "    + closure: $dep"
        echo "$dep" >> packages.txt
      elif [[ -n ${pkg_state[$dep]:-} ]]; then
        echo "    - native: $dep"
      fi
    done
done
sort -u -o packages.txt packages.txt
echo "    $(wc -l < packages.txt) of ${#pkg_maint[@]} installed packages are Ubiquiti; the rest come from apt"

echo
echo "==> repacking"
# dpkg-repack is not a trustworthy success signal against a pruned rootfs:
#
#   * dpkg-deb refuses to build a package that is missing one of its own
#     conffiles ("conffile X does not appear in package"). dpkg-repack calls
#     that "the package may be broken" and exits 0 anyway, so the package is
#     silently skipped -- or worse, a control-only stub (debian-binary +
#     control.tar.*, no data.tar) is left behind and only fails later, inside
#     the image build, ~15 minutes in.
#   * files that are merely listed in *.list and absent from disk are dropped
#     with a warning and no error at all.
#
# Both happen here because the firmware is pruned after installation: every
# /usr/share/doc/*/changelog.gz is gone (0 of 408 survive), yet dpkg's records
# still list some of those paths. So drop the stale Conffiles entries from the
# status database, repack, restore it, then verify what came out.
#
# The edit has to target /var/lib/dpkg/status: dpkg-repack runs
# `dpkg-query -s` and parses the Conffiles field from there. Rewriting
# var/lib/dpkg/info/<pkg>.conffiles has no effect on it at all.
failed=()
while read -r pkg; do
  [[ -z "$pkg" ]] && continue

  info="${extracted}/var/lib/dpkg/info/${pkg}.conffiles"
  status="${extracted}/var/lib/dpkg/status"
  stale=()
  if [[ -f "$info" ]]; then
    while read -r conffile; do
      [[ -z "$conffile" ]] && continue
      [[ -e "${extracted}${conffile}" ]] || stale+=("$conffile")
    done < "$info"
  fi
  if (( ${#stale[@]} )); then
    printf '    %s: %d stale conffile record(s) absent from the rootfs:\n' \
      "$pkg" "${#stale[@]}"
    printf '        %s\n' "${stale[@]}"
    cp -p "$status" "${status}.flock-orig"
    # exact string match on the path, not a regex -- these contain @ . and -
    printf '%s\n' "${stale[@]}" \
      | awk -v target="$pkg" '
          NR == FNR            { skip[$0] = 1; next }
          /^Package: /         { pkg = $2; inconf = 0 }
          /^Conffiles:/        { inconf = 1 }
          /^$/                 { inconf = 0 }
          inconf && pkg == target && ($1 in skip) { next }
          { print }
        ' - "$status" \
      | tee "${status}.flock-new" >/dev/null
    mv -f "${status}.flock-new" "$status"
  fi

  if ! dpkg-repack --root="${extracted}/" --arch=arm64 "${pkg}"; then
    echo "ERROR: dpkg-repack failed for ${pkg}" >&2
    failed+=("$pkg")
  fi

  if [[ -f "${status}.flock-orig" ]]; then
    mv -f "${status}.flock-orig" "$status"
  fi

  deb=$(ls -1 -- "${pkg}"_*_arm64.deb 2>/dev/null | head -n1 || true)
  if [[ -z "$deb" ]]; then
    echo "ERROR: dpkg-repack produced no .deb for ${pkg}" >&2
    failed+=("$pkg")
  elif ! ar t "$deb" | grep -q '^data\.tar'; then
    echo "ERROR: ${deb} has no data.tar member (truncated archive)" >&2
    failed+=("$pkg")
  fi
done < packages.txt

if (( ${#failed[@]} )); then
  echo >&2
  echo "ERROR: ${#failed[@]} package(s) did not repack cleanly:" >&2
  printf '       %s\n' "${failed[@]}" >&2
  echo "       ${firmware_dir} would be incomplete -- not moving anything." >&2
  exit 1
fi

cp -p "${extracted}/usr/lib/version" ./version

# Packages the container does not need. Tolerate absent globs: with `set -e`,
# upstream's bare `rm` aborted the whole run when a pattern matched nothing.
#
# systemd-networkd-fallbacker and ubnt-sfp-handler are dropped for a second
# reason as well: their .list names the same file twice, once as /lib/x and
# once as /usr/lib/x (usrmerge). dpkg-repack copies each entry verbatim, so the
# deb carries the unit twice, and dpkg then aborts the install of the whole
# batch with "unable to install new version of /usr/lib/systemd/system/<unit>:
# No such file or directory". Only these two of the 56 packages duplicate an
# actual file -- duplicating the ./lib/ and ./usr/lib/ *directories* is
# harmless and very common -- so dropping them is cheaper than de-duplicating.
# Neither is needed: nothing Depends/Recommends/Suggests them, nothing but
# their own units references their binaries, and on the appliance both are
# masked (*.wants/* -> /dev/null). The fallbacker additionally Requires=
# systemd-networkd.service, which this image does not install at all.
for pattern in 'ble-http-transport*.deb' 'kmod*.deb' 'linux-image*.deb' \
               'ubnt-rpsd*.deb' 'ustd*.deb' \
               'systemd-networkd-fallbacker*.deb' 'ubnt-sfp-handler*.deb'; do
  # shellcheck disable=SC2086
  rm -f $pattern
done

echo
echo "==> moving build inputs into the project"
mkdir -p "${firmware_dir}"
rm -f "${firmware_dir}"/*.deb "${firmware_dir}/version" "${firmware_dir}/MANIFEST"
mv ./*.deb ./version "${firmware_dir}/"
# Written last: a MANIFEST only exists next to a complete set of debs.
(cd "${firmware_dir}" && sha256sum version ./*.deb > MANIFEST)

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
  rm -rf "${scratch_dir}"
fi

echo
echo "==> done. build inputs in ${firmware_dir}:"
ls -lh "${firmware_dir}" | tail -n +2
echo
echo "    firmware version: $(cat "${firmware_dir}/version" 2>/dev/null)"
echo "    bundled Protect : $(ls "${firmware_dir}" | grep -i '^unifi-protect' || echo 'none found')"
