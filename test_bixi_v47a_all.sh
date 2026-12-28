#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
OV50_KO="ov50e40_v47a.ko"
OV50_SHA="28ec1c4b30af1cb78ccdcc642dec679393fe3412c0291a68ef6d9830f59d8d0b"
CLK_KO="cambistmclkcc_v47a.ko"
CLK_SHA="5ccdcdcd87209e736e7098ac0bc30bbbedb1edb44f656e17c0744ea07928fea8"

WORKDIR="$(mktemp -d /tmp/bixi_v47a_work.XXXXXX)"
OV50_PATH="/tmp/bixi_v47a_ov50e40.ko"
CLK_PATH="/tmp/bixi_v47a_cambistmclkcc.ko"

TOUCHED_HW=0
FINALIZED=0
CLK_SWAPPED=0
CLK_KEEP_V47A=0
LAST_ANALYZE_FLAG=""

safe_unload_sensor() {
  local drv
  drv="$1"
  local -a unbound_ids=()
  local devpath devid

  if [[ ! -d "/sys/module/${drv}" ]]; then
    return 0
  fi

  # qcom-camss 持有已绑定 V4L2 async subdev 的模块引用计数，必须先 unbind I2C 设备再 rmmod；
  # 若 rmmod 仍失败，立即按记录的 devid 显式写回 bind，绝不留下已加载未绑定的传感器。
  if [[ -d "/sys/bus/i2c/drivers/${drv}" ]]; then
    for devpath in "/sys/bus/i2c/drivers/${drv}"/*-*; do
      if [[ -e "$devpath" ]]; then
        devid="$(basename "$devpath")"
        if echo "$devid" | sudo tee "/sys/bus/i2c/drivers/${drv}/unbind" >/dev/null 2>&1; then
          unbound_ids+=("$devid")
        fi
      fi
    done
  fi

  if sudo rmmod "$drv" 2>/dev/null; then
    return 0
  fi
  sleep 0.1
  if sudo rmmod "$drv" 2>/dev/null; then
    return 0
  fi

  for devid in "${unbound_ids[@]}"; do
    echo "$devid" | sudo tee "/sys/bus/i2c/drivers/${drv}/bind" >/dev/null 2>&1 || true
  done
  return 1
}

safe_rmmod_clk() {
  local refcnt
  if [[ ! -d /sys/module/cambistmclkcc_sm8750 ]]; then
    return 0
  fi
  refcnt="$(cat /sys/module/cambistmclkcc_sm8750/refcnt 2>/dev/null || echo 99)"
  if [[ "$refcnt" != "0" ]]; then
    echo "  [SKIP] cambistmclkcc_sm8750 refcnt=${refcnt} != 0，绝不强行 unbind 时钟控制器"
    return 1
  fi
  sudo rmmod cambistmclkcc_sm8750 2>/dev/null
}

rollback_clk_to_stock() {
  local all_unloaded=1
  local drv

  echo "  [回滚] 将 cambistmclkcc_v47a.ko 恢复回系统原厂 cambistmclkcc_sm8750..."
  sudo systemctl stop braun.service 2>/dev/null || true
  for drv in ov50e40 s5kjn5 ov32b40; do
    if ! safe_unload_sensor "$drv"; then
      all_unloaded=0
    fi
  done
  if [[ "$all_unloaded" -eq 1 ]]; then
    if safe_rmmod_clk; then
      sudo modprobe cambistmclkcc_sm8750 2>/dev/null || true
      CLK_SWAPPED=0
      CLK_KEEP_V47A=0
      echo "  [回滚完成] 已恢复系统原厂 cambistmclkcc_sm8750"
    else
      echo "  [WARN] cambistmclkcc_v47a 仍有引用，暂保留在线避免破坏时钟树"
    fi
  else
    echo "  [WARN] 部分传感器卸载受阻，暂保留当前时钟模块"
  fi
  sudo modprobe s5kjn5 2>/dev/null || true
  sudo modprobe ov32b40 2>/dev/null || true
  if [[ ! -e /sys/bus/i2c/drivers/ov50e40/7-0010 ]]; then
    sudo modprobe ov50e40 2>/dev/null || true
  fi
}

ensure_braun_running() {
  if ! sudo systemctl is-active --quiet braun.service 2>/dev/null; then
    sudo systemctl start braun.service 2>/dev/null || true
    sleep 1.3
  fi
}

restore_safe_state() {
  set +e
  echo ""
  echo "  [异常保护] 触发自动恢复，确保三摄与 braun.service 处于安全可用状态..."
  if [[ "$CLK_SWAPPED" -eq 1 && "$CLK_KEEP_V47A" -eq 0 ]]; then
    rollback_clk_to_stock
  fi
  if [[ ! -d /sys/module/cambistmclkcc_sm8750 ]]; then
    sudo modprobe cambistmclkcc_sm8750 2>/dev/null || true
  fi
  sudo modprobe s5kjn5 2>/dev/null || true
  sudo modprobe ov32b40 2>/dev/null || true
  if [[ ! -e /sys/bus/i2c/drivers/ov50e40/7-0010 ]]; then
    safe_unload_sensor ov50e40 || true
    sudo modprobe ov50e40 2>/dev/null || true
  fi
  ensure_braun_running
}

cleanup() {
  local rc=$?
  if [[ "$TOUCHED_HW" -eq 1 && "$FINALIZED" -eq 0 ]]; then
    restore_safe_state
  fi
  rm -rf "$WORKDIR" "$OV50_PATH" "$CLK_PATH"
  return "$rc"
}
trap cleanup EXIT

download_and_verify() {
  local name
  name="$1"
  local expect_sha
  expect_sha="$2"
  local dest
  dest="$3"
  local got_sha

  curl -fsSL "${RAW_BASE}/${name}" -o "$dest"
  got_sha="$(sha256sum "$dest" | awk '{print $1}')"
  if [[ "$got_sha" != "$expect_sha" ]]; then
    echo "[ERR] ${name} SHA256 不匹配: got=${got_sha} expect=${expect_sha}" >&2
    exit 1
  fi
  echo "  [校验通过] ${name} (${got_sha:0:12}...)"
}

echo "==> [v47a] 1. 下载并校验热测内核模块"
download_and_verify "$OV50_KO" "$OV50_SHA" "$OV50_PATH"
download_and_verify "$CLK_KO" "$CLK_SHA" "$CLK_PATH"

analyze_ppm() {
  local tag
  tag="$1"
  local ppm
  ppm="$2"
  local line

  line="$(python3 - "$tag" "$ppm" <<'PY'
import sys, math, statistics

tag, path = sys.argv[1], sys.argv[2]
try:
    with open(path, 'rb') as f:
        data = f.read()
    idx = 0
    tokens = []
    while len(tokens) < 4 and idx < len(data):
        while idx < len(data) and data[idx] in b' \t\r\n':
            idx += 1
        if idx < len(data) and data[idx] == ord('#'):
            while idx < len(data) and data[idx] != ord('\n'):
                idx += 1
            continue
        start = idx
        while idx < len(data) and data[idx] not in b' \t\r\n':
            idx += 1
        if idx > start:
            tokens.append(data[start:idx])
    if len(tokens) < 4 or tokens[0] != b'P6':
        print(f"  [{tag:14s}] CORRUPT bad_ppm_header")
        sys.exit(0)
    idx += 1
    w, h = int(tokens[1]), int(tokens[2])
    pix = memoryview(data)[idx:]
    if w <= 0 or h <= 0 or len(pix) < w * h * 3:
        print(f"  [{tag:14s}] CORRUPT truncated_ppm({len(pix)}<{w*h*3})")
        sys.exit(0)
    col_r = [0.0] * w
    col_g = [0.0] * w
    col_b = [0.0] * w
    ny = (h + 1) // 2
    for y in range(0, h, 2):
        row_off = y * w * 3
        for x in range(w):
            o = row_off + x * 3
            col_r[x] += pix[o]
            col_g[x] += pix[o + 1]
            col_b[x] += pix[o + 2]
    for x in range(w):
        col_r[x] /= ny
        col_g[x] /= ny
        col_b[x] /= ny
    rg = [col_r[x] - col_g[x] for x in range(w)]
    bg = [col_b[x] - col_g[x] for x in range(w)]

    def hp(arr, rad=4):
        n = len(arr)
        out = []
        for i in range(n):
            lo = max(0, i - rad)
            hi = min(n, i + rad + 1)
            out.append(arr[i] - sum(arr[lo:hi]) / (hi - lo))
        return out

    hp_rg = hp(rg)
    hp_bg = hp(bg)
    sr = statistics.pstdev(hp_rg)
    sb = statistics.pstdev(hp_bg)
    st_r = sum(1 for v in hp_rg if v > 4.0)
    st_b = sum(1 for v in hp_bg if v > 4.0)

    def dft(arr):
        n = len(arr)
        bm, bk = 0.0, 0
        for k in range(15, 100):
            re = 0.0
            im = 0.0
            ang = -2.0 * math.pi * k / n
            for x in range(n):
                a = ang * x
                re += arr[x] * math.cos(a)
                im += arr[x] * math.sin(a)
            m = math.hypot(re, im) / n
            if m > bm:
                bm, bk = m, k
        return bm, bk

    mr, kr = dft(hp_rg)
    mb, kb = dft(hp_bg)
    flag = "CLEAN" if (st_r == 0 and st_b == 0 and sr < 0.6) else "STRIPE!"
    print(f"  [{tag:14s}] {flag:7s} hpR={sr:4.2f} hpB={sb:4.2f} stR={st_r:2d} stB={st_b:2d} | DFT_R={mr:.2f}(k={kr}) DFT_B={mb:.2f}(k={kb})")
except Exception as e:
    print(f"  [{tag:14s}] CORRUPT exc={e}")
PY
)"
  echo "$line"
  if [[ "$line" == *"STRIPE!"* ]]; then
    LAST_ANALYZE_FLAG="STRIPE"
  elif [[ "$line" == *"] CLEAN "* ]]; then
    LAST_ANALYZE_FLAG="CLEAN"
  else
    LAST_ANALYZE_FLAG="UNKNOWN"
  fi
}

diff_irq_snapshots() {
  local before_f
  before_f="$1"
  local after_f
  after_f="$2"

  python3 - "$before_f" "$after_f" <<'PY'
import sys

def parse(path):
    res = {}
    with open(path, 'r', encoding='utf-8', errors='replace') as f:
        for line in f:
            parts = line.split()
            if not parts or not parts[0].endswith(':'):
                continue
            irq = parts[0][:-1]
            total = 0
            idx = 1
            while idx < len(parts) and parts[idx].isdigit():
                total += int(parts[idx])
                idx += 1
            desc = " ".join(parts[idx:])
            low = desc.lower()
            if any(k in low for k in ("csid", "vfe", "csiphy")):
                name = parts[-1] if parts else irq
                res[f"{name}(irq{irq})"] = total
    return res

b = parse(sys.argv[1])
a = parse(sys.argv[2])
keys = sorted(set(b) | set(a))
if not keys:
    print("  [IRQ] 未匹配到 csid/vfe/csiphy 中断行")
else:
    items = [f"{k}:+{a.get(k, 0) - b.get(k, 0)}" for k in keys]
    print("  [IRQ diff] " + " ".join(items))
PY
}

dump_1760000_regmap() {
  local label
  label="$1"
  local out_file
  out_file="$2"

  {
    echo "  [1760000 regmap @ ${label}]"
    sudo bash -c 'f=$(ls -1 /sys/kernel/debug/regmap/*1760000*/registers 2>/dev/null | head -n 1); if [ -n "$f" ]; then timeout 2 awk "/^(000[048c]|001[048c]|002[048c]|0030|401c|402[048c]|403[48c]|404[048]|4050):/" "$f" | paste -sd " " - | sed "s/^/    /"; else echo "    REGMAP_NOT_FOUND"; fi' 2>&1 || true
  } >"$out_file"
}

dump_clk_summary() {
  local out_file
  out_file="$1"

  {
    echo "  [clk_summary]"
    sudo grep -E "cam_bist_mclk_cc_(pll0|mclk1|mclk2)|cam_cc_(csiphy1|csi1phytimer|cphy_rx|csid)" /sys/kernel/debug/clk/clk_summary 2>/dev/null | sed 's/^/    /' || true
  } >"$out_file"
}

reload_ov50() {
  local args
  args="$1"
  local -a arg_arr
  arg_arr=()
  if [[ -n "$args" ]]; then
    read -r -a arg_arr <<< "$args"
  fi

  TOUCHED_HW=1
  sudo systemctl stop braun.service 2>/dev/null || true
  if [[ -d /sys/module/ov50e40 ]]; then
    if ! safe_unload_sensor ov50e40; then
      echo "  [ERR] rmmod ov50e40 失败（设备仍忙），保持原驱动在线并重启 braun"
      ensure_braun_running
      return 1
    fi
  fi
  if ! sudo insmod "$OV50_PATH" "${arg_arr[@]}"; then
    echo "  [ERR] insmod ov50e40 失败: args='${args}'，恢复系统原厂模块并重启 braun"
    sudo dmesg | grep -i ov50e40 | tail -n 6 | sed 's/^/    /' || true
    sudo modprobe ov50e40 2>/dev/null || true
    ensure_braun_running
    return 1
  fi
  sleep 0.3
  if [[ ! -e /sys/bus/i2c/drivers/ov50e40/7-0010 ]]; then
    echo "  [ERR] ov50e40 7-0010 未成功绑定，回退系统原厂模块"
    safe_unload_sensor ov50e40 || true
    sudo modprobe ov50e40 2>/dev/null || true
    ensure_braun_running
    return 1
  fi
  sudo systemctl start braun.service || true
  sleep 1.3
  return 0
}

probe_case() {
  local tag
  tag="$1"
  local args
  args="$2"
  local sample_hw
  sample_hw="$3"
  local ppm
  ppm="${WORKDIR}/${tag}.ppm"
  local logf
  logf="${WORKDIR}/${tag}.log"
  local irq0
  irq0="${WORKDIR}/${tag}.irq0"
  local irq1
  irq1="${WORKDIR}/${tag}.irq1"
  local regf
  regf="${WORKDIR}/${tag}.regmap"
  local clkf
  clkf="${WORKDIR}/${tag}.clk"
  local pid
  local rc
  local load_args

  load_args="$args"
  if [[ "$sample_hw" -eq 1 ]]; then
    load_args="${args} diag_readback=1"
  fi

  echo ""
  echo "--- [${tag}] 参数: ${load_args} ---"
  if ! reload_ov50 "$load_args"; then
    LAST_ANALYZE_FLAG="LOAD_FAIL"
    return 1
  fi

  cat /proc/interrupts >"$irq0"
  rm -f "$ppm" "$logf" "$regf" "$clkf"

  if [[ "$sample_hw" -eq 1 ]]; then
    timeout 12 braunctl preview ov50e40 "$ppm" >"$logf" 2>&1 &
    pid=$!
    sleep 0.6
    dump_1760000_regmap "$tag" "$regf"
    dump_clk_summary "$clkf"
    rc=0
    wait "$pid" || rc=$?
  else
    rc=0
    timeout 12 braunctl preview ov50e40 "$ppm" >"$logf" 2>&1 || rc=$?
    dump_clk_summary "$clkf"
  fi

  cat /proc/interrupts >"$irq1"

  if [[ "$rc" -eq 0 && -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
  else
    LAST_ANALYZE_FLAG="NO_FRAME"
    echo "  [${tag:14s}] NO_FRAME (rc=${rc}): $(tail -n 2 "$logf" | tr '\n' ' ')"
  fi

  diff_irq_snapshots "$irq0" "$irq1"
  if [[ -f "$regf" ]]; then
    cat "$regf"
  fi
  if [[ -f "$clkf" ]]; then
    cat "$clkf"
  fi
  echo "  [dmesg ov50e40]"
  sudo dmesg | grep -i ov50e40 | tail -n 8 | sed 's/^/    /' || true

  if [[ "$rc" -eq 0 && -s "$ppm" ]]; then
    return 0
  fi
  return 1
}

shoot_cold_one() {
  local tag
  tag="$1"
  local ppm
  ppm="${WORKDIR}/${tag}.ppm"
  local out
  local rc

  rm -f "$ppm"
  rc=0
  out="$(timeout 12 braunctl preview ov50e40 "$ppm" 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 && -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
    return 0
  fi
  LAST_ANALYZE_FLAG="NO_FRAME"
  echo "  [${tag:14s}] NO_FRAME (rc=${rc}): $(echo "$out" | tail -n 2 | tr '\n' ' ')"
  return 1
}

echo ""
echo "==> [Part A] 主摄 19.2 MHz 纯晶振出图热测（HTS=420 灵敏探测器）"

CASE1_CLEAN=0
RES7_WIN_NAME=""
RES7_WIN_PROBE_ARGS=""
RES7_WIN_NORMAL_ARGS=""

if probe_case "Case1_hyb2817" "mode19p2=2 hts_override=420 serial_power=1" 1 && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
  CASE1_CLEAN=1
fi

if probe_case "Case2_res7" "mode19p2=1 hts_override=420 serial_power=1" 1 && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
  RES7_WIN_NAME="Case2_res7"
  RES7_WIN_PROBE_ARGS="mode19p2=1 hts_override=420 serial_power=1"
  RES7_WIN_NORMAL_ARGS="mode19p2=1 serial_power=1"
elif probe_case "Case2b_480_64" "mode19p2=1 force_480m_phy=1 reg4800=100 hts_override=420 serial_power=1" 0 && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
  RES7_WIN_NAME="Case2b_480_64"
  RES7_WIN_PROBE_ARGS="mode19p2=1 force_480m_phy=1 reg4800=100 hts_override=420 serial_power=1"
  RES7_WIN_NORMAL_ARGS="mode19p2=1 force_480m_phy=1 reg4800=100 serial_power=1"
elif probe_case "Case2c_stkon" "mode19p2=1 force_480m_phy=1 reg4800=100 stock_stream_on=1 hts_override=420 serial_power=1" 0 && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
  RES7_WIN_NAME="Case2c_stkon"
  RES7_WIN_PROBE_ARGS="mode19p2=1 force_480m_phy=1 reg4800=100 stock_stream_on=1 hts_override=420 serial_power=1"
  RES7_WIN_NORMAL_ARGS="mode19p2=1 force_480m_phy=1 reg4800=100 stock_stream_on=1 serial_power=1"
fi

WIN_NAME=""
WIN_PROBE_ARGS=""
WIN_NORMAL_ARGS=""
if [[ -n "$RES7_WIN_NAME" ]]; then
  WIN_NAME="$RES7_WIN_NAME"
  WIN_PROBE_ARGS="$RES7_WIN_PROBE_ARGS"
  WIN_NORMAL_ARGS="$RES7_WIN_NORMAL_ARGS"
elif [[ "$CASE1_CLEAN" -eq 1 ]]; then
  WIN_NAME="Case1_hyb2817"
  WIN_PROBE_ARGS="mode19p2=2 hts_override=420 serial_power=1"
  WIN_NORMAL_ARGS="mode19p2=2 serial_power=1"
fi

PASS_COUNT=0
STRIPE_COUNT=0
NOFRAME_COUNT=0

if [[ -n "$WIN_NAME" ]]; then
  echo ""
  echo "==> [Part A 压测] 选定获胜 CLEAN 19.2 MHz 档位: ${WIN_NAME} (${WIN_PROBE_ARGS})"
  echo "    连续执行 8 次彻底断电冷重启压测（每次间隔 1.6s 触发 autosuspend，无 diag 延时）"
  if reload_ov50 "$WIN_PROBE_ARGS"; then
    for i in 1 2 3 4 5 6 7 8; do
      if [[ "$i" -gt 1 ]]; then
        sleep 1.6
      fi
      if shoot_cold_one "Cold19_${i}"; then
        if [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
          PASS_COUNT=$((PASS_COUNT + 1))
        else
          STRIPE_COUNT=$((STRIPE_COUNT + 1))
        fi
      else
        NOFRAME_COUNT=$((NOFRAME_COUNT + 1))
      fi
    done
  else
    echo "  [WARN] 压测前加载 ${WIN_NAME} 失败，跳过 8 连压测"
  fi
  echo "==> [Part A 汇总] ${WIN_NAME}: ${PASS_COUNT}/8 CLEAN (STRIPE=${STRIPE_COUNT}, NO_FRAME=${NOFRAME_COUNT})"
else
  echo ""
  echo "==> [Part A 兜底路径 B] 无 19.2 MHz CLEAN 档位，采集 s5kjn5 对照并安全测试 cambistmclkcc_v47a.ko PLL0 修复"

  # B1: 先确保 braun 在线，采一次 s5kjn5 (mclk2 19.2 MHz) 1760000 regmap 黄金对照
  ensure_braun_running
  echo "--- [B1] s5kjn5 (mclk2 19.2MHz) 1760000 regmap 对照 ---"
  S5K_PPM="${WORKDIR}/s5kjn5_ref.ppm"
  S5K_LOG="${WORKDIR}/s5kjn5_ref.log"
  S5K_REG="${WORKDIR}/s5kjn5_ref.regmap"
  timeout 12 braunctl preview s5kjn5 "$S5K_PPM" >"$S5K_LOG" 2>&1 &
  S5K_PID=$!
  sleep 0.6
  dump_1760000_regmap "s5kjn5_19p2" "$S5K_REG"
  S5K_RC=0
  wait "$S5K_PID" || S5K_RC=$?
  echo "  [s5kjn5] rc=${S5K_RC} bytes=$(stat -c%s "$S5K_PPM" 2>/dev/null || echo 0)"
  cat "$S5K_REG"

  # B2: 严禁手动 unbind 时钟控制器；仅在三摄全部干净 rmmod 且 refcnt==0 时直接 rmmod 替换
  echo "--- [B2] 尝试零风险热替换 cambistmclkcc_v47a.ko（PLL0 DISABLE_TO_OFF + hw_clk_ctrl）---"
  sudo systemctl stop braun.service 2>/dev/null || true
  ALL_SENS_UNLOADED=1
  for drv in ov50e40 s5kjn5 ov32b40; do
    if ! safe_unload_sensor "$drv"; then
      echo "  [SKIP] 传感器 ${drv} 仍在占用无法 rmmod，安全跳过时钟热替"
      ALL_SENS_UNLOADED=0
    fi
  done

  if [[ "$ALL_SENS_UNLOADED" -eq 1 ]]; then
    if safe_rmmod_clk; then
      if sudo insmod "$CLK_PATH"; then
        CLK_SWAPPED=1
        echo "  [热替成功] cambistmclkcc_v47a.ko 已加载！"
      else
        echo "  [WARN] insmod cambistmclkcc_v47a.ko 失败，恢复系统原厂模块"
        sudo modprobe cambistmclkcc_sm8750 2>/dev/null || true
      fi
    fi
  fi

  # 立即恢复超广角与前摄
  sudo modprobe s5kjn5 2>/dev/null || true
  sudo modprobe ov32b40 2>/dev/null || true

  if [[ "$CLK_SWAPPED" -eq 1 ]]; then
    echo "--- [B3] cambistmclkcc_v47a.ko + 24 MHz (HTS=420) 6 连冷重启验证 ---"
    B_PASS=0
    if probe_case "PLL0fix_1" "mode19p2=0 force_24m=1 hts_override=420 serial_power=1" 1; then
      if [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
        B_PASS=1
      fi
      # 去掉 diag_readback，纯测连续 5 次冷启动
      if reload_ov50 "mode19p2=0 force_24m=1 hts_override=420 serial_power=1"; then
        for j in 2 3 4 5 6; do
          sleep 1.6
          if shoot_cold_one "PLL0fix_${j}" && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
            B_PASS=$((B_PASS + 1))
          fi
        done
      fi
    fi
    echo "==> [路径 B 汇总] PLL0 DISABLE_TO_OFF 24MHz: ${B_PASS}/6 CLEAN"
    if [[ "$B_PASS" -eq 6 ]]; then
      CLK_KEEP_V47A=1
      echo "  [达标] cambistmclkcc_v47a.ko 达成 6/6 CLEAN，保留在线！"
    else
      rollback_clk_to_stock
    fi
  fi
fi

echo ""
echo "==> [Part A 收尾留驻与健康验收]"
if [[ -n "$WIN_NAME" && "$PASS_COUNT" -eq 8 ]]; then
  echo "  19.2 MHz (${WIN_NAME}) 达成 8/8 CLEAN！切换标准 HTS=400 (${WIN_NORMAL_ARGS}) 并验收 1 帧..."
  if reload_ov50 "$WIN_NORMAL_ARGS" && shoot_cold_one "Final19_norm" && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
    echo "  FINAL_NORMAL=CLEAN (主摄已留驻 19.2 MHz 纯晶振模式，无 diag 延时)"
  else
    echo "  [WARN] 标准 HTS=400 验收未达 CLEAN (${LAST_ANALYZE_FLAG})，安全回退 24 MHz"
    if ! reload_ov50 "mode19p2=0 force_24m=1 serial_power=1"; then
      sudo modprobe ov50e40 2>/dev/null || true
      ensure_braun_running
    fi
    shoot_cold_one "Fallback24_ok" || true
  fi
elif [[ "$CLK_KEEP_V47A" -eq 1 ]]; then
  echo "  cambistmclkcc_v47a.ko 达成 6/6 CLEAN！切换标准 HTS=400 24 MHz 模式并验收 1 帧..."
  if reload_ov50 "mode19p2=0 force_24m=1 serial_power=1" && shoot_cold_one "Final24_pll0" && [[ "$LAST_ANALYZE_FLAG" == "CLEAN" ]]; then
    echo "  FINAL_NORMAL=CLEAN (主摄已留驻 cambistmclkcc_v47a + 24 MHz 标准模式，无 diag 延时)"
  else
    echo "  [WARN] 标准 HTS=400 验收未达 CLEAN (${LAST_ANALYZE_FLAG})，回滚 cambistmclkcc_v47a.ko 至系统原厂"
    rollback_clk_to_stock
    if ! reload_ov50 "mode19p2=0 force_24m=1 serial_power=1"; then
      sudo modprobe ov50e40 2>/dev/null || true
      ensure_braun_running
    fi
    shoot_cold_one "Fallback24_ok" || true
  fi
else
  echo "  回退至 24 MHz 标准安全模式 (mode19p2=0 force_24m=1 serial_power=1) 并验收 1 帧..."
  if ! reload_ov50 "mode19p2=0 force_24m=1 serial_power=1"; then
    sudo modprobe ov50e40 2>/dev/null || true
    ensure_braun_running
  fi
  shoot_cold_one "Fallback24_ok" || true
fi

# 验证超广角与 braun 服务仍完全健康
ensure_braun_running
S5K_CHK="${WORKDIR}/s5kjn5_final.ppm"
if timeout 12 braunctl preview s5kjn5 "$S5K_CHK" >/dev/null 2>&1 && [[ -s "$S5K_CHK" ]]; then
  echo "  [三摄健康验收] s5kjn5 超广角恢复出图 OK ($(stat -c%s "$S5K_CHK") bytes), braun=$(systemctl is-active braun.service 2>/dev/null || true)"
else
  echo "  [WARN] s5kjn5 最终验收未出图，braun=$(systemctl is-active braun.service 2>/dev/null || true)"
fi

FINALIZED=1

echo ""
echo "==> [Part B] 内屏花一下免刷机二分参数配置"
if [[ -e /sys/module/panel_xiaomi_bixi/parameters/defer_display_on && -e /sys/module/panel_xiaomi_bixi/parameters/bl_delay_ms ]]; then
  echo 0 | sudo tee /sys/module/panel_xiaomi_bixi/parameters/defer_display_on >/dev/null
  echo 1000 | sudo tee /sys/module/panel_xiaomi_bixi/parameters/bl_delay_ms >/dev/null
  CUR_DEFER="$(cat /sys/module/panel_xiaomi_bixi/parameters/defer_display_on)"
  CUR_DELAY="$(cat /sys/module/panel_xiaomi_bixi/parameters/bl_delay_ms)"
  echo "  [回读确认] defer_display_on=${CUR_DEFER} bl_delay_ms=${CUR_DELAY}"
else
  echo "  [WARN] 未找到 /sys/module/panel_xiaomi_bixi/parameters/{defer_display_on,bl_delay_ms}"
fi

echo ""
echo "================ 下一步只需做 1 件事 ================"
echo "1. 已切好内屏二分参数: defer_display_on=0, bl_delay_ms=1000。"
echo "2. 请先复制粘贴以上全部输出；然后锁屏等 2 秒再重亮/开盖，看 1 秒后亮屏瞬间是否完全不花。"
echo "3. 若 1 秒后依然花一下，再试一次在 1 秒暗屏期间手指持续滑动屏幕重亮看还花不花，并一起反馈即可！"
echo "====================================================="
