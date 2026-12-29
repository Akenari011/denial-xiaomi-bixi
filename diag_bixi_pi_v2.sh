#!/usr/bin/env bash
set -uo pipefail

OUT="/home/a/Downloads/bixi_v223_diag.txt"
mkdir -p /home/a/Downloads 2>/dev/null || true

PID="$(pgrep -f '/system/bin/init' 2>/dev/null | head -n 1 || true)"
if [ -z "$PID" ]; then
  PID="$(pgrep -f 'droidloom.*init' 2>/dev/null | head -n 1 || true)"
fi

{
  echo "=== TIME ==="
  date -Is
  echo "=== UNAME ==="
  uname -a

  echo "=== 1. bixi-keymint-ctl status ==="
  /usr/local/bin/bixi-keymint-ctl status 2>&1 || true

  echo "=== 2. /etc/bixi-keymint/config.toml (无私钥) ==="
  cat /etc/bixi-keymint/config.toml 2>&1 || true

  echo "=== 3. /var/lib/bixi-keymint/active_pif.json ==="
  cat /var/lib/bixi-keymint/active_pif.json 2>&1 || true

  echo "=== 4. /etc/droidloom/cell.json overrides & stock-fp ==="
  ls -la /etc/droidloom/stock-fp /var/backups/bixi-keymint/stock-fp-orig 2>&1 || true
  python3 -c 'import json; s=json.load(open("/etc/droidloom/cell.json",encoding="utf-8")); print("\n".join(str(x) for x in (s.get("android_file_overrides") or [])))' 2>&1 || true

  echo "=== 5. journalctl -u bixi-keymint.service (last 60) ==="
  journalctl -u bixi-keymint.service -n 60 --no-pager 2>&1 || true

  if [ -n "$PID" ] && [ -d "/proc/${PID}/root" ]; then
    echo "=== 6. container /proc/cmdline & selinuxfs ==="
    cat "/proc/${PID}/root/proc/cmdline" 2>&1 || true
    ls -la "/proc/${PID}/root/sys/fs/selinux" 2>&1 || true

    echo "=== 7. otacerts.zip & framework signing certs ==="
    python3 - "/proc/${PID}/root/system/etc/security/otacerts.zip" <<'PY' 2>&1 || true
import subprocess, sys, zipfile
p = sys.argv[1]
with zipfile.ZipFile(p) as zf:
    for name in zf.namelist():
        data = zf.read(name)
        out = subprocess.run(["openssl", "x509", "-noout", "-subject", "-issuer", "-dates"], input=data, capture_output=True)
        print("FILE:", name)
        print((out.stdout or out.stderr).decode("utf-8", "replace").strip())
PY

    echo "=== 8. container key props ==="
    env -i PATH=/system/bin:/system/xbin:/vendor/bin nsenter -t "$PID" -m -u -i -n -p /system/bin/getprop 2>&1 \
      | grep -iE 'bixi|xiaomi|droidloom|selinux|crypto|fingerprint|security_patch|first_api|build\.flavor|build\.description|build\.tags|build\.type|build\.version\.release|build\.id|hardware|serial|rkp|remote_provisioning|test-keys|userdebug|vbmeta|verifiedboot|flash\.locked|adb' \
      | sort || true

    echo "=== 9. container features & GMS/Play versions ==="
    env -i PATH=/system/bin:/system/xbin:/vendor/bin nsenter -t "$PID" -m -u -i -n -p /system/bin/cmd package list features 2>&1 \
      | grep -iE 'key|strongbox|attest|security|verity|selinux|rkp|identity' | sort || true
    env -i PATH=/system/bin:/system/xbin:/vendor/bin nsenter -t "$PID" -m -u -i -n -p /system/bin/dumpsys package com.google.android.gms 2>&1 \
      | grep -m 4 -E 'versionName|versionCode|signatures' || true
    env -i PATH=/system/bin:/system/xbin:/vendor/bin nsenter -t "$PID" -m -u -i -n -p /system/bin/dumpsys package com.android.vending 2>&1 \
      | grep -m 4 -E 'versionName|versionCode|signatures' || true

    echo "=== 10. logcat KeyMint / HybridTa / SocketTa / rkpd / Finsky / DroidGuard / Integrity ==="
    env -i PATH=/system/bin:/system/xbin:/vendor/bin nsenter -t "$PID" -m -u -i -n -p /system/bin/logcat -d 2>&1 \
      | grep -iE 'HybridTa|SocketTa|LocalTa|Host KeyMint|keymint|keystore2|rkpd|RemotelyProvisioned|Integrity|DroidGuard|attestation|Finsky.*(integrity|attest|device|key)' \
      | tail -n 140 || true
  else
    echo "=== 容器未运行 (PID 空) ==="
  fi
} > "$OUT" 2>&1

if id -u a >/dev/null 2>&1; then
  chown a:a "$OUT" 2>/dev/null || true
fi
chmod 0644 "$OUT" 2>/dev/null || true
echo "[OK] 诊断报告已保存到 $OUT ($(wc -l < "$OUT") 行)"
