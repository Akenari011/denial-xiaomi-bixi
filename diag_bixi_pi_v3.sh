#!/usr/bin/env bash
set -uo pipefail

OUT="/home/a/Downloads/bixi_v223_diag3.txt"
mkdir -p /home/a/Downloads 2>/dev/null || true

find_container_init_pid() {
  python3 - <<'PY'
from pathlib import Path

for entry in sorted(Path("/proc").iterdir(), key=lambda p: int(p.name) if p.name.isdigit() else 0):
    if not entry.name.isdigit():
        continue
    try:
        raw = (entry / "cmdline").read_bytes()
    except OSError:
        continue
    if not raw:
        continue
    argv0 = raw.split(b"\x00", 1)[0].decode("utf-8", "ignore")
    if argv0 not in ("/system/bin/init", "/init"):
        continue
    if (entry / "root" / "system" / "build.prop").is_file():
        print(entry.name)
        break
PY
}

PID="$(find_container_init_pid 2>/dev/null || true)"
NSENTER_BIN="$(command -v nsenter 2>/dev/null || echo /usr/bin/nsenter)"

in_ct() {
  "$NSENTER_BIN" -t "$PID" -m -u -i -n -p /system/bin/env -i PATH=/system/bin:/system/xbin:/vendor/bin "$@"
}

{
  echo "=== TIME ==="
  date -Is
  echo "=== UNAME ==="
  uname -a
  echo "=== CONTAINER_INIT_PID ==="
  echo "${PID:-NONE}"

  echo "=== 1. /etc/droidloom/stock-fp/bixi-init-wrap ==="
  cat /etc/droidloom/stock-fp/bixi-init-wrap 2>&1 || true

  echo "=== 2. /etc/droidloom/droidloom-framework.rc ==="
  cat /etc/droidloom/droidloom-framework.rc 2>&1 || true

  echo "=== 3. droidloom-supervisor & selinux_compat ELF 依赖检查 ==="
  ls -la /usr/bin/droidloom-supervisor /usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so /etc/droidloom/identity.conf 2>&1 || true
  if [ -r /usr/bin/droidloom-supervisor ]; then
    python3 -c '
data = open("/usr/bin/droidloom-supervisor", "rb").read()
for kw in [b"identity.conf", b"androidboot.selinux=", b"libclang_rt.hwasan", b"vendor_dlkm"]:
    print(f"supervisor_has[{kw.decode()}]: {kw in data}")
' 2>&1 || true
  fi
  if [ -r /usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so ]; then
    if command -v readelf >/dev/null 2>&1; then
      readelf -d /usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so 2>&1 | grep -E 'NEEDED|SONAME|VERDEF' || true
      readelf -V /usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so 2>&1 | head -n 40 || true
    else
      python3 -c '
import re
data = open("/usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so", "rb").read()
hits = sorted(set(m.group(0).decode("ascii") for m in re.finditer(rb"[A-Za-z0-9_.-]+\.so(?:\.[0-9]+)?|LIBSELINUX_[A-Z0-9_]+", data)))
print("elf_strings:", hits[:40])
' 2>&1 || true
    fi
  fi

  if [ -n "$PID" ] && [ -d "/proc/${PID}/root" ]; then
    echo "=== 4. container /proc/cmdline, /proc/1/environ(脱敏), selinuxfs ==="
    cat "/proc/${PID}/root/proc/cmdline" 2>&1 || true
    tr '\0' '\n' < "/proc/${PID}/environ" 2>/dev/null | grep -iE '^(LD_|PATH|ANDROID_|DROIDLOOM)' || true
    ls -la "/proc/${PID}/root/sys/fs/selinux" 2>&1 || true
    in_ct /system/bin/sh -c 'echo "id=$(id 2>&1)"; echo "idZ=$(id -Z 2>&1)"; echo "getenforce=$(getenforce 2>&1)"' 2>&1 || true

    echo "=== 5. container key props ==="
    in_ct /system/bin/getprop 2>&1 \
      | grep -iE 'bixi|xiaomi|droidloom|selinux|crypto|fingerprint|security_patch|first_api|build\.flavor|build\.description|build\.tags|build\.type|build\.version\.release|build\.id|hardware|serial|rkp|remote_provisioning|test-keys|userdebug|vbmeta|verifiedboot|flash\.locked|adb|usb|qemu|emulator' \
      | sort || true

    echo "=== 6. GMS / Play Store / GSF 安装路径与权限状态 ==="
    for pkg in com.google.android.gms com.android.vending com.google.android.gsf com.google.android.odad; do
      echo "--- $pkg ---"
      in_ct /system/bin/pm path "$pkg" 2>&1 || true
      in_ct /system/bin/dumpsys package "$pkg" 2>&1 \
        | grep -E 'codePath=|resourcePath=|versionCode=|versionName=|pkgFlags=|privateFlags=|signatures:|signingDetails' \
        | head -n 12 || true
    done

    echo "=== 7. android 系统包签名 & features ==="
    in_ct /system/bin/dumpsys package android 2>&1 \
      | grep -E 'codePath=|versionCode=|signatures:|signingDetails|pkgFlags=' | head -n 10 || true
    in_ct /system/bin/cmd package list features 2>&1 \
      | grep -iE 'key|strongbox|attest|security|verity|selinux|rkp|identity' | sort || true

    echo "=== 8. logcat: Finsky / DroidGuard / Integrity / Keystore / KeyMint / RKP ==="
    in_ct /system/bin/logcat -d 2>&1 \
      | grep -iE 'HybridTa|SocketTa|LocalTa|Host KeyMint|keymint|keystore2|rkpd|RemotelyProvisioned|Integrity|DroidGuard|attestation|Finsky' \
      | tail -n 160 || true
  else
    echo "=== 容器未运行 (未找到容器 init PID) ==="
  fi
} > "$OUT" 2>&1

if id -u a >/dev/null 2>&1; then
  chown a:a "$OUT" 2>/dev/null || true
fi
chmod 0644 "$OUT" 2>/dev/null || true
echo "[OK] 诊断报告已保存到 $OUT ($(wc -l < "$OUT") 行)"
