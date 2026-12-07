https://ui.com/download/software/unvr

Tested firmware:
https://fw-download.ubnt.com/data/unifi-nvr/103b-UNVR-6.0.11-4a40c99d-9c96-4b76-9962-331648d35fdb.bin

Keep the download and extraction tree between runs (inspect with `podman unshare`):
FLOCK_KEEP_SCRATCH=1 ./extract-firmware.sh <url>
