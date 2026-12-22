#!/system/bin/sh
# Read-only: pack ONLY the 3 small vendor binaries (qwesd, feature_enabler_client,
# libloc_qwes_iface.so) into /sdcard/Download/bixi-pfm-bins.tar.gz (~120KB) so we
# can inspect the exact IPFM UID and SMC Invoke op numbers on the build host.
# Does NOT copy any device-unique keys or .pfm.inst license files.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi-pfm-bins.tar.gz
tar -czf "$OUT" -C / vendor/bin/qwesd vendor/bin/feature_enabler_client vendor/lib64/libloc_qwes_iface.so
ls -lh "$OUT"
sha256sum "$OUT"
echo "PACKED_OK=$OUT"
