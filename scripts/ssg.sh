#!/system/bin/sh
# Read-only: pack /vendor/bin/ssgtzd so we can see how it registers
# the QTEE /dev/smcinvoke listener / store_0..6 callback for IPFM.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi-ssgtzd.tar.gz
tar -czf "$OUT" -C / vendor/bin/ssgtzd
ls -lh "$OUT"
sha256sum "$OUT"
echo "PACKED_OK=$OUT"
