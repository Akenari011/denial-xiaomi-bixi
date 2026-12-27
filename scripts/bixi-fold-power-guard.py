#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Xiaomi MIX Flip 2 (bixi) host fold/cover wakeup, idle cpufreq & Droidloom keep-frozen guard.

- Subscribes to Qualcomm ADSP SSC `hinge_angle` (`oem_hinge_angle`, service 400) strictly via
  `ENABLE_ON_CHANGE` (514) with empty payload (never `ENABLE_CONTINUOUS`).
- Emits virtual `/dev/uinput` `SW_LID` + `KEY_WAKEUP` (tagged `ID_INPUT_SWITCH=1`) so `deniald`
  cleanly switches between `DSI-1` (inner) and `DSI-2` (cover) and wakes the active panel
  without inhibiting touch devices.
- Unlocks Oryon CPU idle frequency down to 384 MHz and caps max freq only when all DRM panels
  are DPMS Off.
- Preserves Droidloom's automatic background freeze (`cached_apps_freezer=enabled`) while
  disabling Android's PhantomProcessKiller and low-ceiling cached-app killing.
"""
import ctypes
import fcntl
import glob
import os
import select
import signal
import struct
import subprocess
import sys
import time

AF_QIPCRTR = 42
PORT_CTRL = 0xFFFFFFFE
TYPE_NEW_SERVER = 4
TYPE_NEW_LOOKUP = 10
SSC_SERVICE = 400
QMI_REQ = 0x0020
QMI_IND_SMALL = 0x0021
QMI_IND_LARGE = 0x0022

MSG_DISABLE = 10
MSG_REQUEST_SUID = 512
MSG_ENABLE_ON_CHANGE = 514
MSG_SUID_OR_CONFIG = 768
MSG_MEASUREMENT = 1025

FALLBACK_UID_HIGH = 0x72E3913A344A6212
FALLBACK_UID_LOW = 0xE1563575E23FB5A3

UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_SWBIT = 0x4004556D
UI_DEV_SETUP = 0x405C5503
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
EV_SYN, SYN_REPORT = 0x00, 0
EV_KEY, KEY_WAKEUP = 0x01, 143
EV_SW, SW_LID = 0x05, 0x00

CLOSE_ANGLE_DEG = 18.0
OPEN_ANGLE_DEG = 35.0


def log(msg: str) -> None:
    print(f"[bixi-hinge] {msg}", flush=True)


def clear_all_inhibits() -> None:
    for inh in glob.glob("/sys/class/input/input*/inhibited"):
        try:
            with open(inh, "w") as f:
                f.write("0\n")
        except OSError:
            pass


def any_drm_active() -> bool:
    drms = glob.glob("/sys/class/drm/card*-DSI-*/dpms")
    if drms:
        for d in drms:
            try:
                if open(d).read().strip().lower() == "on":
                    return True
            except OSError:
                return True
        return False
    return True


def get_policies():
    pols = []
    for p in sorted(glob.glob("/sys/devices/system/cpu/cpufreq/policy*")):
        try:
            cmin = int(open(f"{p}/cpuinfo_min_freq").read().strip())
            cmax = int(open(f"{p}/cpuinfo_max_freq").read().strip())
            avail = (
                [int(x) for x in open(f"{p}/scaling_available_frequencies").read().split()]
                if os.path.exists(f"{p}/scaling_available_frequencies")
                else [cmin, cmax]
            )
            cap_target = 1350000 if "policy0" in p else cmin
            cands = [f for f in avail if f <= cap_target]
            sleep_max = max(cands) if cands else min(avail)
            pols.append((p, cmin, cmax, sleep_max))
        except (OSError, ValueError):
            pass
    return pols


POLS = get_policies()


def set_cpu_sleep_mode(sleep_mode: bool) -> None:
    for p, cmin, cmax, smax in POLS:
        try:
            with open(f"{p}/scaling_min_freq", "w") as f:
                f.write(f"{cmin}\n")
            with open(f"{p}/scaling_max_freq", "w") as f:
                f.write(f"{smax if sleep_mode else cmax}\n")
        except OSError:
            pass


def ensure_android_tuned() -> bool:
    for p in glob.glob("/proc/[0-9]*/comm"):
        try:
            if open(p).read().strip() == "system_server":
                ss_pid = p.split("/")[2]
                raw_env = open(f"/proc/{ss_pid}/environ", "rb").read().split(b"\x00")
                exports = []
                has_path = False
                keep_keys = (
                    "PATH",
                    "BOOTCLASSPATH",
                    "SYSTEMSERVERCLASSPATH",
                    "ANDROID_ROOT",
                    "ANDROID_DATA",
                    "ANDROID_ART_ROOT",
                    "ANDROID_I18N_ROOT",
                    "ANDROID_TZDATA_ROOT",
                )
                for item in raw_env:
                    if b"=" in item:
                        k, v = item.decode("utf-8", "ignore").split("=", 1)
                        if k in keep_keys:
                            if k == "PATH":
                                has_path = True
                            safe_v = v.replace("'", "'\"'\"'")
                            exports.append(f"export {k}='{safe_v}'")
                if not has_path:
                    exports.append(
                        "export PATH='/product/bin:/apex/com.android.runtime/bin:/apex/com.android.art/bin:/system_ext/bin:/system/bin:/system/xbin:/odm/bin:/vendor/bin'"
                    )
                cmds = (
                    "; ".join(exports)
                    + "; "
                    "settings put global cached_apps_freezer enabled; "
                    "settings put global settings_enable_monitor_phantom_procs false; "
                    "device_config set_sync_disabled_for_tests persistent; "
                    "device_config put activity_manager max_phantom_processes 2147483647; "
                    "device_config put activity_manager max_cached_processes 128; "
                    "device_config put activity_manager kill_bg_restricted_cached_idle false; "
                    "settings put global activity_manager_constants max_cached_processes=128,kill_bg_restricted_cached_idle=false; "
                    "pm disable-user --user 0 com.android.bluetooth >/dev/null 2>&1 || true"
                )
                subprocess.run(
                    ["nsenter", "-t", str(ss_pid), "-m", "-u", "-i", "-n", "-p", "/system/bin/sh", "-c", cmds],
                    capture_output=True,
                    timeout=15,
                )
                return True
        except Exception:
            pass
    return False


class UInputLid:
    def __init__(self) -> None:
        self.fd = None
        try:
            subprocess.run(["modprobe", "uinput"], capture_output=True)
            fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
            fcntl.ioctl(fd, UI_SET_EVBIT, EV_SW)
            fcntl.ioctl(fd, UI_SET_SWBIT, SW_LID)
            fcntl.ioctl(fd, UI_SET_EVBIT, EV_KEY)
            fcntl.ioctl(fd, UI_SET_KEYBIT, KEY_WAKEUP)
            setup = struct.pack("<HHHH80sI", 0x19, 0x2717, 0x0B18, 2, b"Xiaomi MIX Flip 2 Hinge Lid", 0)
            fcntl.ioctl(fd, UI_DEV_SETUP, setup)
            fcntl.ioctl(fd, UI_DEV_CREATE)
            self.fd = fd
            time.sleep(0.5)
            log("uinput virtual hinge lid switch ready (ID_INPUT_SWITCH=1)")
        except Exception as e:
            log(f"uinput init failed: {e}")

    def emit(self, ev_type: int, code: int, val: int) -> None:
        if self.fd is not None:
            os.write(self.fd, struct.pack("<qqHHi", 0, 0, ev_type, code, val))

    def set_lid_and_wake(self, closed: bool) -> None:
        self.emit(EV_SW, SW_LID, 1 if closed else 0)
        self.emit(EV_SYN, SYN_REPORT, 0)
        time.sleep(0.08)
        self.emit(EV_KEY, KEY_WAKEUP, 1)
        self.emit(EV_SYN, SYN_REPORT, 0)
        time.sleep(0.03)
        self.emit(EV_KEY, KEY_WAKEUP, 0)
        self.emit(EV_SYN, SYN_REPORT, 0)

    def close(self) -> None:
        if self.fd is not None:
            try:
                fcntl.ioctl(self.fd, UI_DEV_DESTROY)
            except OSError:
                pass
            os.close(self.fd)
            self.fd = None


class PbWriter:
    def __init__(self) -> None:
        self.buf = bytearray()

    def _varint_raw(self, v: int) -> None:
        v &= 0xFFFFFFFFFFFFFFFF
        while v >= 0x80:
            self.buf.append((v & 0x7F) | 0x80)
            v >>= 7
        self.buf.append(v)

    def _key(self, field: int, wire: int) -> None:
        self._varint_raw((field << 3) | wire)

    def varint(self, field: int, v: int) -> "PbWriter":
        self._key(field, 0)
        self._varint_raw(v)
        return self

    def boolean(self, field: int, v: bool) -> "PbWriter":
        return self.varint(field, 1 if v else 0)

    def fixed32(self, field: int, v: int) -> "PbWriter":
        self._key(field, 5)
        self.buf.extend(struct.pack("<I", v & 0xFFFFFFFF))
        return self

    def fixed64(self, field: int, v: int) -> "PbWriter":
        self._key(field, 1)
        self.buf.extend(struct.pack("<Q", v & 0xFFFFFFFFFFFFFFFF))
        return self

    def bytes_field(self, field: int, b: bytes) -> "PbWriter":
        self._key(field, 2)
        self._varint_raw(len(b))
        self.buf.extend(b)
        return self

    def message(self, field: int, sub: "PbWriter") -> "PbWriter":
        return self.bytes_field(field, bytes(sub.buf))

    def finish(self) -> bytes:
        return bytes(self.buf)


def pb_parse(data: bytes):
    i, n, out = 0, len(data), []
    while i < n:
        v, shift = 0, 0
        while True:
            if i >= n or shift >= 64:
                return out
            b = data[i]
            i += 1
            v |= (b & 0x7F) << shift
            if (b & 0x80) == 0:
                break
            shift += 7
        field, wire = v >> 3, v & 7
        if wire == 0:
            val, shift = 0, 0
            while True:
                if i >= n or shift >= 64:
                    return out
                b = data[i]
                i += 1
                val |= (b & 0x7F) << shift
                if (b & 0x80) == 0:
                    break
                shift += 7
            out.append((field, 0, val))
        elif wire == 1:
            if i + 8 > n:
                return out
            out.append((field, 1, struct.unpack("<Q", data[i : i + 8])[0]))
            i += 8
        elif wire == 2:
            ln, shift = 0, 0
            while True:
                if i >= n or shift >= 64:
                    return out
                b = data[i]
                i += 1
                ln |= (b & 0x7F) << shift
                if (b & 0x80) == 0:
                    break
                shift += 7
            if i + ln > n:
                return out
            out.append((field, 2, data[i : i + ln]))
            i += ln
        elif wire == 5:
            if i + 4 > n:
                return out
            out.append((field, 5, struct.unpack("<I", data[i : i + 4])[0]))
            i += 4
        else:
            return out
    return out


class SockaddrQrtr(ctypes.Structure):
    _fields_ = [("sq_family", ctypes.c_ushort), ("sq_node", ctypes.c_uint32), ("sq_port", ctypes.c_uint32)]


libc = ctypes.CDLL("libc.so.6", use_errno=True)


class QrtrSock:
    def __init__(self) -> None:
        fd = libc.socket(AF_QIPCRTR, 2 | 0o2000000, 0)
        if fd < 0:
            raise OSError(ctypes.get_errno(), "AF_QIPCRTR socket failed")
        self.fd = fd
        sa = SockaddrQrtr()
        slen = ctypes.c_uint32(ctypes.sizeof(sa))
        if libc.getsockname(self.fd, ctypes.byref(sa), ctypes.byref(slen)) < 0:
            os.close(self.fd)
            raise OSError(ctypes.get_errno(), "getsockname failed")
        bind_sa = SockaddrQrtr(AF_QIPCRTR, sa.sq_node, 0)
        if libc.bind(self.fd, ctypes.byref(bind_sa), ctypes.sizeof(bind_sa)) < 0:
            os.close(self.fd)
            raise OSError(ctypes.get_errno(), "bind failed")
        if libc.getsockname(self.fd, ctypes.byref(sa), ctypes.byref(slen)) < 0:
            os.close(self.fd)
            raise OSError(ctypes.get_errno(), "getsockname2 failed")
        self.local_node = sa.sq_node

    def sendto(self, data: bytes, node: int, port: int) -> None:
        sa = SockaddrQrtr(AF_QIPCRTR, node, port)
        buf = ctypes.create_string_buffer(data, len(data))
        if libc.sendto(self.fd, buf, len(data), 0, ctypes.byref(sa), ctypes.sizeof(sa)) < 0:
            raise OSError(ctypes.get_errno(), "sendto failed")

    def recvfrom(self, max_len: int = 16384):
        buf = ctypes.create_string_buffer(max_len)
        sa = SockaddrQrtr()
        slen = ctypes.c_uint32(ctypes.sizeof(sa))
        n = libc.recvfrom(self.fd, buf, max_len, 0, ctypes.byref(sa), ctypes.byref(slen))
        if n < 0:
            raise OSError(ctypes.get_errno(), "recvfrom failed")
        return buf.raw[:n], (sa.sq_node, sa.sq_port)

    def close(self) -> None:
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def find_ssc_service():
    ctrl = QrtrSock()
    try:
        pkt = struct.pack("<IIIII", TYPE_NEW_LOOKUP, SSC_SERVICE, 0, 0, 0)
        ctrl.sendto(pkt, ctrl.local_node, PORT_CTRL)
        best = None
        p = select.poll()
        p.register(ctrl.fd, select.POLLIN)
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            if not p.poll(300):
                continue
            data, (_, from_port) = ctrl.recvfrom(256)
            if from_port != PORT_CTRL or len(data) < 20:
                continue
            cmd, sid, raw_inst, node, port = struct.unpack("<IIIII", data[:20])
            if cmd == TYPE_NEW_SERVER and sid == 0 and port == 0:
                break
            if cmd == TYPE_NEW_SERVER and sid == SSC_SERVICE:
                inst = raw_inst >> 8
                if best is None or inst < best[0]:
                    best = (inst, node, port)
        return (best[1], best[2]) if best else None
    finally:
        ctrl.close()


def build_ssc_qmi(txn: int, uid_low: int, uid_high: int, msg_id: int, payload: bytes) -> bytes:
    uid_pb = PbWriter().fixed64(1, uid_low).fixed64(2, uid_high)
    cfg_pb = PbWriter().varint(1, 1).varint(2, 0)
    body_pb = PbWriter().bytes_field(2, payload)
    req_pb = PbWriter().message(1, uid_pb).fixed32(2, msg_id).message(3, cfg_pb).message(4, body_pb).finish()
    tlv01 = struct.pack("<H", len(req_pb)) + req_pb
    tlvs = bytes([0x01]) + struct.pack("<H", len(tlv01)) + tlv01 + bytes([0x10, 1, 0, 1])
    return struct.pack("<BHHH", 0, txn & 0xFFFF, QMI_REQ, len(tlvs)) + tlvs


def decode_qmi_tlvs(pkt: bytes):
    if len(pkt) < 7:
        return None
    kind = pkt[0]
    txn, mid, blen = struct.unpack("<HHH", pkt[1:7])
    if blen != len(pkt) - 7:
        return None
    tlvs = {}
    i = 7
    while i + 3 <= len(pkt):
        t = pkt[i]
        ln = struct.unpack("<H", pkt[i + 1 : i + 3])[0]
        if i + 3 + ln > len(pkt):
            break
        tlvs[t] = pkt[i + 3 : i + 3 + ln]
        i += 3 + ln
    return kind, txn, mid, tlvs


def decode_ssc_indication(tlv02: bytes):
    if len(tlv02) < 2:
        return []
    plen = struct.unpack("<H", tlv02[:2])[0]
    if 2 + plen > len(tlv02):
        return []
    buf = tlv02[2 : 2 + plen]
    uid_low, uid_high = None, None
    events = []
    for f, w, v in pb_parse(buf):
        if f == 1 and w == 2:
            for uf, uw, uv in pb_parse(v):
                if uf == 1 and uw == 1:
                    uid_low = uv
                elif uf == 2 and uw == 1:
                    uid_high = uv
        elif f == 2 and w == 2:
            mid, ts, pay = None, 0, b""
            for ef, ew, ev in pb_parse(v):
                if ef == 1 and ew in (0, 5):
                    mid = ev
                elif ef == 2 and ew in (0, 1):
                    ts = ev
                elif ef == 3 and ew == 2:
                    pay = ev
            if mid is not None:
                events.append((uid_low, uid_high, mid, ts, pay))
    return events


def extract_floats(payload: bytes):
    vals = []
    for f, w, v in pb_parse(payload):
        if f == 1:
            if w == 5:
                vals.append(struct.unpack("<f", struct.pack("<I", v))[0])
            elif w == 2:
                for j in range(0, len(v) - 3, 4):
                    vals.append(struct.unpack("<f", v[j : j + 4])[0])
    return vals


def main() -> int:
    clear_all_inhibits()
    set_cpu_sleep_mode(False)
    uinput_dev = UInputLid()
    ssc_sock = None
    ssc_addr = None
    active_uid = (FALLBACK_UID_LOW, FALLBACK_UID_HIGH)
    txn_seq = 1

    def cleanup_and_exit(_signum, _frame):
        try:
            if ssc_sock is not None and ssc_addr is not None:
                pkt = build_ssc_qmi(99, active_uid[0], active_uid[1], MSG_DISABLE, b"")
                ssc_sock.sendto(pkt, ssc_addr[0], ssc_addr[1])
        except Exception:
            pass
        if ssc_sock is not None:
            ssc_sock.close()
        uinput_dev.close()
        clear_all_inhibits()
        set_cpu_sleep_mode(False)
        sys.exit(0)

    signal.signal(signal.SIGTERM, cleanup_and_exit)
    signal.signal(signal.SIGINT, cleanup_and_exit)

    def connect_hinge() -> bool:
        nonlocal ssc_sock, ssc_addr, active_uid, txn_seq
        if ssc_sock is not None:
            ssc_sock.close()
            ssc_sock = None
        addr = find_ssc_service()
        if not addr:
            return False
        ssc_addr = addr
        sock = QrtrSock()
        lookup_pay = PbWriter().bytes_field(1, b"hinge_angle").boolean(2, False).boolean(3, True).finish()
        sock.sendto(
            build_ssc_qmi(txn_seq, 0xABABABABABABABAB, 0xABABABABABABABAB, MSG_REQUEST_SUID, lookup_pay),
            addr[0],
            addr[1],
        )
        txn_seq += 1
        p = select.poll()
        p.register(sock.fd, select.POLLIN)
        dl = time.monotonic() + 1.5
        while time.monotonic() < dl:
            if not p.poll(200):
                continue
            pkt, _ = sock.recvfrom()
            dec = decode_qmi_tlvs(pkt)
            if not dec:
                continue
            kind, _, mid, tlvs = dec
            if kind == 4 and mid in (QMI_IND_SMALL, QMI_IND_LARGE) and 2 in tlvs:
                for _ul, _uh, emid, _, epay in decode_ssc_indication(tlvs[2]):
                    if emid == MSG_SUID_OR_CONFIG:
                        for pf, pw, pv in pb_parse(epay):
                            if pf == 2 and pw == 2:
                                sl, sh_val = None, None
                                for uf, uw, uv in pb_parse(pv):
                                    if uf == 1 and uw == 1:
                                        sl = uv
                                    elif uf == 2 and uw == 1:
                                        sh_val = uv
                                if sl and sh_val:
                                    active_uid = (sl, sh_val)
                                    break
        sock.sendto(build_ssc_qmi(txn_seq, active_uid[0], active_uid[1], MSG_ENABLE_ON_CHANGE, b""), addr[0], addr[1])
        txn_seq += 1
        ssc_sock = sock
        log(f"subscribed to oem_hinge_angle SUID={active_uid[1]:016x}{active_uid[0]:016x}")
        return True

    connect_hinge()
    android_tuned = ensure_android_tuned()
    last_android_check = time.monotonic()

    lid_closed = False
    max_seen_angle = 0.0
    last_drm_on = any_drm_active()

    while True:
        if ssc_sock is None:
            time.sleep(2.0)
            connect_hinge()
        else:
            p = select.poll()
            p.register(ssc_sock.fd, select.POLLIN)
            if p.poll(500):
                try:
                    pkt, _ = ssc_sock.recvfrom()
                    dec = decode_qmi_tlvs(pkt)
                    if dec and dec[0] == 4 and dec[2] in (QMI_IND_SMALL, QMI_IND_LARGE) and 2 in dec[3]:
                        for ul, uh, emid, _ts, epay in decode_ssc_indication(dec[3][2]):
                            if (ul, uh) == active_uid and emid == MSG_MEASUREMENT:
                                vals = extract_floats(epay)
                                if vals:
                                    angle = vals[0]
                                    state_code = vals[3] if len(vals) > 3 else -1.0
                                    if 0.0 <= angle <= 200.0 and angle > max_seen_angle:
                                        max_seen_angle = angle
                                    with open("/run/bixi-hinge-angle", "w") as f:
                                        f.write(f"{angle:.1f} (state={state_code})\n")

                                    if max_seen_angle >= 40.0:
                                        if not lid_closed and (0.0 <= angle <= CLOSE_ANGLE_DEG or state_code == 1.0):
                                            lid_closed = True
                                            log(f"LID CLOSED (angle={angle:.1f} state={state_code}) -> cover DSI-2 wake")
                                            set_cpu_sleep_mode(False)
                                            uinput_dev.set_lid_and_wake(True)
                                        elif lid_closed and angle >= OPEN_ANGLE_DEG and state_code != 1.0:
                                            lid_closed = False
                                            log(f"LID OPENED (angle={angle:.1f} state={state_code}) -> main DSI-1 wake")
                                            set_cpu_sleep_mode(False)
                                            uinput_dev.set_lid_and_wake(False)
                except Exception as e:
                    log(f"QRTR error: {e}, reconnecting")
                    ssc_sock.close()
                    ssc_sock = None

        drm_on = any_drm_active()
        if drm_on != last_drm_on:
            set_cpu_sleep_mode(not drm_on)
            last_drm_on = drm_on

        if not android_tuned and time.monotonic() - last_android_check > 10.0:
            last_android_check = time.monotonic()
            android_tuned = ensure_android_tuned()


if __name__ == "__main__":
    sys.exit(main())
