#!/system/bin/sh
# Read-only Phase 2 recon: inspect qwesd.rc, ssgtzd.rc, featenabler/qwesd/ssgqmigd strings,
# and check whether Smart Transmit license is queried via smcinvoke/QTEE or QMI/QRTR.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_pfm_phase2.txt
{
  echo "=== 1. qwesd.rc & ssgtzd.rc ==="
  cat /vendor/etc/init/qwesd.rc 2>&1 || true
  echo "--- ssgtzd.rc ---"
  cat /vendor/etc/init/ssgtzd.rc 2>&1 || true
  echo "--- qmipriod.rc ---"
  cat /vendor/etc/init/qmipriod.rc 2>&1 || true
  echo "=== 2. Check /dev/smcinvoke / /dev/qseecom / tee devices in Android ==="
  ls -la /dev/smcinvoke /dev/qseecom /dev/spcom* /dev/tee* 2>&1 || true
  echo "=== 3. Extract QTEE/TA/QMI/QRTR strings from qwesd and ssgqmigd ==="
  echo "--- qwesd ---"
  strings /vendor/bin/qwesd 2>/dev/null | grep -iE "featenabler|sp_license|smcinvoke|qseecom|qmi|qrtr|license|pfm|store_|tz|qtee|uuid|service" | head -n 60 || true
  echo "--- ssgqmigd ---"
  strings /vendor/bin/ssgqmigd 2>/dev/null | grep -iE "featenabler|sp_license|smcinvoke|qseecom|qmi|qrtr|license|pfm|service|ssg|qwes|modem|mpss" | head -n 60 || true
  echo "=== 4. Check running qwes/ssg processes & logcat hints ==="
  ps -A | grep -iE "qwes|ssg|tz|spu|feat" || true
  logcat -d 2>/dev/null | grep -iE "qwes|pfm|featenabler|smart.?tx|1118|ssgqmig" | tail -n 50 || true
  echo "=== 5. Check /mnt/vendor/persist/data/pfm/licenses/store_0 magic ==="
  od -An -tx1 -N 64 /mnt/vendor/persist/data/pfm/licenses/store_0 2>&1 || true
} > "$OUT"
echo "PHASE2_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
