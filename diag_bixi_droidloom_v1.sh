#!/usr/bin/env bash
set -euo pipefail

echo "=== 1. Droidloom / KeyMint / Phonewave 已装软件包与运行状态 ==="
pacman -Q 2>/dev/null | grep -iE 'droidloom|keymint|phonewave|tee|gatekeeper|fprint|encrypt' || true
echo "--- systemd 服务状态 ---"
systemctl is-active droidloomd.service qcom-keymint.service qcom-keymint.socket qcom-qti-keymint-setup.service qcom-onekm-keymint-setup.service goodix-secure-storage.service qseecom-secure-storage.service 2>/dev/null | paste -sd' ' || true
systemctl list-unit-files '*droidloom*' '*keymint*' '*gatekeeper*' '*secure-storage*' --no-legend --no-pager 2>/dev/null || true
echo "--- droidloomctl status ---"
droidloomctl status 2>&1 || true

echo ""
echo "=== 2. /etc/droidloom 配置与共享文件夹 (排查图片传不进来) ==="
if [[ -r /etc/droidloom/cell.json ]]; then
  cat /etc/droidloom/cell.json
else
  sudo cat /etc/droidloom/cell.json 2>/dev/null || echo "(no /etc/droidloom/cell.json)"
fi
echo "--- 宿主机 XDG 与 ~/Pictures / ~/Downloads 属主权限 ---"
id
ls -ld "$HOME" "$HOME/Downloads" "$HOME/Pictures" "$HOME/Documents" "$HOME/Music" "$HOME/Videos" 2>&1 || true
if [[ -f "$HOME/.config/user-dirs.dirs" ]]; then
  cat "$HOME/.config/user-dirs.dirs"
else
  echo "(no ~/.config/user-dirs.dirs)"
fi
echo "--- 容器内共享挂载检查 (cell mountinfo) ---"
CELL_PID="$(pgrep -f 'droidloom.*init|/system/bin/init' 2>/dev/null | head -n 1 || true)"
if [[ -n "$CELL_PID" ]]; then
  echo "Android init PID=${CELL_PID}"
  sudo grep -E 'Pictures|Download|storage|emulated|fuse|keymint|binder' "/proc/${CELL_PID}/mountinfo" 2>/dev/null | head -n 30 || true
else
  echo "(Android cell init PID not found)"
fi

echo ""
echo "=== 3. TEE / KeyMint / Gatekeeper 硬件接口与 Tail 配置 ==="
ls -la /dev/tee* /dev/qseecom* /run/keymint /run/phonewave-keymint /usr/lib/phonewave-keymint /usr/bin/*keymint* /usr/lib/*keymint* 2>/dev/null || true
KREL="$(uname -r)"
echo "--- /usr/lib/modules/${KREL}/phone.conf & keymint.conf ---"
cat "/usr/lib/modules/${KREL}/phone.conf" 2>/dev/null || echo "(no phone.conf)"
cat "/usr/lib/modules/${KREL}/keymint.conf" 2>/dev/null || echo "(no keymint.conf)"
echo "--- dmesg TEE / QTEE / QSEECOM / ICE 摘要 ---"
sudo dmesg | grep -iE 'qcomtee|tee0|qseecom|keymaster|keymint|inlinecrypt|ice|ufs.*crypto' | tail -n 25 || true

echo ""
echo "=== 4. Google GApps / GSF 就绪状态 (绝不打印实际 GSF ID) ==="
if pacman -Q droidloom-gapps >/dev/null 2>&1; then
  echo "droidloom-gapps: INSTALLED ($(pacman -Q droidloom-gapps))"
else
  echo "droidloom-gapps: NOT INSTALLED"
fi
if GID_OUT="$(droidloomctl google-id 2>&1)"; then
  if echo "$GID_OUT" | grep -qE '[0-9a-fA-F]{12,}'; then
    echo "droidloomctl google-id: READY (已生成本机 GSF ID，已隐藏保护隐私)"
  else
    echo "droidloomctl google-id 输出摘要: $(echo "$GID_OUT" | head -n 3 | sed -E 's/[0-9a-fA-F]{10,}/<REDACTED>/g')"
  fi
else
  echo "droidloomctl google-id 返回非零: $(echo "$GID_OUT" | head -n 3 | sed -E 's/[0-9a-fA-F]{10,}/<REDACTED>/g')"
fi

echo ""
echo "=== 5. Droidloom 日志摘要 (KeyMint / RKP / Media / Storage / Vold / GMS 错误) ==="
droidloomctl logs 2>&1 | grep -iE 'keymint|keymaster|rkp|attest|keystore|vold|incfs|mediaprovider|media_scan|user_folder|externalstorage|gapps|gms|gsf|play|certif|fscrypt|permission|denied' | tail -n 45 | sed -E 's/[0-9]{9,}/<REDACTED>/g' || true
echo "--- droidloomd journald 最近关键日志 ---"
sudo journalctl -u droidloomd.service -b --no-pager -n 40 2>/dev/null | grep -iE 'keymint|folder|picture|storage|gapps|warn|err|fail|mount|media' | tail -n 25 || true
echo "==> Droidloom 只读摸底完成！"
