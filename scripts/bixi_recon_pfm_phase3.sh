#!/system/bin/sh
# Read-only Phase 3 recon: inspect feature_enabler_client, qwesd, and linked vendor libs
# to find the exact IPFM / featenabler QTEE UID and SMC Invoke library names.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_pfm_phase3.txt
{
  echo "=== 1. Find feature_enabler_client & qwes/pfm libs ==="
  ls -la /vendor/bin/feature_enabler* /vendor/lib64/*qwes* /vendor/lib64/*pfm* /vendor/lib64/*feat* 2>&1 || true
  echo "=== 2. DT_NEEDED of qwesd & feature_enabler_client ==="
  for b in /vendor/bin/qwesd /vendor/bin/feature_enabler_client; do
    [ -f "$b" ] || continue
    echo "--- $b ---"
    strings "$b" | grep -E "^lib.*\.so$" | sort -u | head -n 40 || true
  done
  echo "=== 3. Symbols / strings in feature_enabler_client ==="
  if [ -f /vendor/bin/feature_enabler_client ]; then
    strings /vendor/bin/feature_enabler_client | grep -iE "pfm|feat|license|install|qsee|smcinvoke|client|uid|ta_|tz|qwes|store|1118" | head -n 80 || true
  fi
  echo "=== 4. IPFM / CFeatureEnabler symbols in qwesd & libs ==="
  for f in /vendor/bin/qwesd /vendor/lib64/*qwes* /vendor/lib64/*pfm* /vendor/lib64/*feat*; do
    [ -f "$f" ] || continue
    echo "--- $f ---"
    strings "$f" | grep -iE "IPFM|CFeature|FeatureEnabler|IClientEnv|CPFM|open.*pfm|UID|qtee|featenabler" | head -n 60 || true
  done
  echo "=== 5. Check /vendor/firmware_mnt/image/featenabler* exists & size ==="
  ls -lh /vendor/firmware_mnt/image/featenabler* 2>&1 || true
} > "$OUT"
echo "PHASE3_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
