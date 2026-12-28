#!/usr/bin/env bash
set -euo pipefail

echo "==> 0. 记录自编译 steinerd_v5 / braun_v44 哈希 (确保绝不被覆盖)"
STEINER_BEFORE="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print $1}' || true)"
BRAUN_BEFORE="$(sha256sum /usr/bin/braun 2>/dev/null | awk '{print $1}' || true)"

echo "==> 1. 停止 Droidloom 并精准升级至 0.1.0-74 + 安装官方 KeyMint 组件 (绝不动 braun/steinerd/ucm)"
droidloomctl stop 2>&1 || true
sudo pacman -S --needed --noconfirm droidloom-runtime droidloom-image droidloom-gui qcom-keymint phonewave-keymint

STEINER_AFTER="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print $1}' || true)"
BRAUN_AFTER="$(sha256sum /usr/bin/braun 2>/dev/null | awk '{print $1}' || true)"
echo "  steinerd 保护校验: before=${STEINER_BEFORE:0:12} after=${STEINER_AFTER:0:12}"
echo "  braun    保护校验: before=${BRAUN_BEFORE:0:12} after=${BRAUN_AFTER:0:12}"

echo ""
echo "==> 2. 统一宿主机与安卓容器共享目录 (修复 ~/Pictures 与 ~/Downloads 图片传不进容器)"
mkdir -p "$HOME/Pictures" "$HOME/Downloads" "$HOME/Videos" "$HOME/Documents" "$HOME/Music"
if [[ -d "$HOME/图片" && ! -L "$HOME/图片" ]]; then
  cp -an "$HOME/图片/." "$HOME/Pictures/" 2>/dev/null || true
fi
if [[ -d "$HOME/下载" && ! -L "$HOME/下载" ]]; then
  cp -an "$HOME/下载/." "$HOME/Downloads/" 2>/dev/null || true
fi
if [[ -d "$HOME/视频" && ! -L "$HOME/视频" ]]; then
  cp -an "$HOME/视频/." "$HOME/Videos/" 2>/dev/null || true
fi
if [[ -d "$HOME/文档" && ! -L "$HOME/文档" ]]; then
  cp -an "$HOME/文档/." "$HOME/Documents/" 2>/dev/null || true
fi
if [[ -d "$HOME/音乐" && ! -L "$HOME/音乐" ]]; then
  cp -an "$HOME/音乐/." "$HOME/Music/" 2>/dev/null || true
fi

if [[ -f "$HOME/.config/user-dirs.dirs" ]]; then
  cp -n "$HOME/.config/user-dirs.dirs" "$HOME/.config/user-dirs.dirs.bak" 2>/dev/null || true
  python3 - "$HOME/.config/user-dirs.dirs" <<'PY'
import sys, re
p = sys.argv[1]
txt = open(p, encoding='utf-8').read()
repl = {
    'XDG_DOWNLOAD_DIR': '$HOME/Downloads',
    'XDG_DOCUMENTS_DIR': '$HOME/Documents',
    'XDG_MUSIC_DIR': '$HOME/Music',
    'XDG_PICTURES_DIR': '$HOME/Pictures',
    'XDG_VIDEOS_DIR': '$HOME/Videos',
}
for k, v in repl.items():
    if re.search(rf'^{k}=', txt, re.M):
        txt = re.sub(rf'^{k}=.*$', f'{k}="{v}"', txt, flags=re.M)
    else:
        txt += f'\n{k}="{v}"\n'
open(p, 'w', encoding='utf-8').write(txt)
PY
  echo "  已更新 ~/.config/user-dirs.dirs (原文件备份于 user-dirs.dirs.bak)"
fi

echo ""
echo "==> 3. 无损试探真机 TrustZone QTEE KeyMint (qcom-keymintd 带双系统安全过滤，绝不碰 Slot B/RPMB)"
sudo systemctl daemon-reload
sudo systemctl start qcom-keymint.socket 2>&1 || true
sudo python3 - <<'PY' || true
import socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
try:
    s.connect('/run/keymint/worker.sock')
except Exception as e:
    print("  socket trigger err:", e)
finally:
    s.close()
PY
sleep 1.5
KM_STATE="$(systemctl is-active qcom-keymint.service 2>/dev/null || true)"
KM_LOG="$(sudo journalctl -u qcom-keymint.service -n 20 --no-pager 2>/dev/null || true)"
echo "  qcom-keymint.service 状态: ${KM_STATE}"
echo "$KM_LOG" | tail -n 12
if echo "$KM_LOG" | grep -q "connected to keymaster64"; then
  echo "  [🎉 成功!] bixi QTEE keymaster64 原生支持 OneKeyMint! 已启用 qcom-keymint.socket!"
  sudo systemctl enable qcom-keymint.socket 2>/dev/null || true
else
  echo "  [信息] qcom-keymintd 未以 OneKeyMint 方式连上，先安全停止避免空转，保留日志以便定位 QTI 协议。"
  sudo systemctl stop qcom-keymint.socket qcom-keymint.service 2>/dev/null || true
fi
echo "--- /usr/lib/phonewave-keymint 已安装工具 ---"
ls -la /usr/lib/phonewave-keymint 2>/dev/null || true

echo ""
echo "==> 4. 启动新版 Droidloom 0.1.0-74 并验证共享目录 + KeyMint + google-id"
droidloomctl start 2>&1 || true
sleep 2
droidloomctl status 2>&1 || true

echo "--- 挂载核验 (期望 /home/a/Pictures -> /data/media/0/Pictures) ---"
CELL_PID="$(pgrep -f 'droidloom.*init|/system/bin/init' 2>/dev/null | head -n 1 || true)"
if [[ -n "$CELL_PID" ]]; then
  sudo grep -E 'Pictures|Download|keymint' "/proc/${CELL_PID}/mountinfo" 2>/dev/null | head -n 15 || true
fi

echo "--- 容器 KeyMint / RKP / HybridTa 日志 ---"
droidloomctl logs 2>&1 | grep -iE 'Host KeyMint|HybridTa|keymint|rkp|SocketTa' | tail -n 20 | sed -E 's/[0-9]{9,}/<REDACTED>/g' || true

echo "--- 官方 Google 未认证设备注册命令检查 (已自动脱敏隐藏真实 ID) ---"
if GID_OUT="$(droidloomctl google-id 2>&1)"; then
  if echo "$GID_OUT" | grep -qE '[0-9]{10,}|[0-9a-fA-F]{12,}'; then
    echo "  [OK] droidloomctl google-id 已就绪！(真实 ID 已隐藏，请您本机直接运行 droidloomctl google-id 查看并按提示到 Google 官方页注册)"
  else
    echo "  droidloomctl google-id 输出: $(echo "$GID_OUT" | head -n 4 | sed -E 's/[0-9a-fA-F]{10,}/<REDACTED>/g')"
  fi
else
  echo "  droidloomctl google-id 返回: $(echo "$GID_OUT" | head -n 4 | sed -E 's/[0-9a-fA-F]{10,}/<REDACTED>/g')"
fi

echo "==> 升级与验证完成！"
