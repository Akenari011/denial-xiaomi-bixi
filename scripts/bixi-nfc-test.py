#!/usr/bin/env python3
"""Read-only Linux NFC (nfc0) Generic Netlink smoke test for Xiaomi MIX Flip 2.

Tests DEV_UP -> START_POLL -> card UID readout -> DEV_DOWN over standard
Linux NFC Generic Netlink. Never touches firmware download or eSE.
"""
import errno
import os
import select
import socket
import struct
import sys
import time

NETLINK_GENERIC = 16
SOL_NETLINK = 270
NETLINK_ADD_MEMBERSHIP = 1
NLMSG_ERROR = 2
NLMSG_DONE = 3
NLM_F_REQUEST = 0x01
NLM_F_ACK = 0x04
NLM_F_DUMP = 0x300

GENL_ID_CTRL = 0x10
CTRL_CMD_GETFAMILY = 3
CTRL_ATTR_FAMILY_ID = 1
CTRL_ATTR_FAMILY_NAME = 2
CTRL_ATTR_MCAST_GROUPS = 7
CTRL_ATTR_MCAST_GRP_NAME = 1
CTRL_ATTR_MCAST_GRP_ID = 2

NFC_CMD_GET_DEVICE = 1
NFC_CMD_DEV_UP = 2
NFC_CMD_DEV_DOWN = 3
NFC_CMD_START_POLL = 6
NFC_CMD_STOP_POLL = 7
NFC_CMD_GET_TARGET = 8
NFC_EVENT_TARGETS_FOUND = 9

NFC_ATTR_DEVICE_INDEX = 1
NFC_ATTR_DEVICE_NAME = 2
NFC_ATTR_PROTOCOLS = 3
NFC_ATTR_TARGET_INDEX = 4
NFC_ATTR_TARGET_SENS_RES = 5
NFC_ATTR_TARGET_SEL_RES = 6
NFC_ATTR_TARGET_NFCID1 = 7
NFC_ATTR_TARGET_SENSB_RES = 8
NFC_ATTR_TARGET_SENSF_RES = 9
NFC_ATTR_DEVICE_POWERED = 12
NFC_ATTR_IM_PROTOCOLS = 13
NFC_ATTR_TARGET_ISO15693_UID = 27
NFC_ATTR_TARGET_ATS = 32

PROTO_NAMES = {
    1 << 1: 'JEWEL',
    1 << 2: 'MIFARE',
    1 << 3: 'FELICA',
    1 << 4: 'ISO14443-A',
    1 << 5: 'NFC-DEP',
    1 << 6: 'ISO14443-B',
    1 << 7: 'ISO15693',
}

def nla(attr_type, payload):
    length = 4 + len(payload)
    pad = (-length) & 3
    return struct.pack('HH', length, attr_type) + payload + (b'\x00' * pad)

def nla_u32(attr_type, val):
    return nla(attr_type, struct.pack('I', val))

def nla_str(attr_type, s):
    return nla(attr_type, s.encode() + b'\x00')

def parse_nlas(buf):
    attrs = {}
    off = 0
    while off + 4 <= len(buf):
        length, atype = struct.unpack_from('HH', buf, off)
        if length < 4:
            break
        attrs[atype & 0x3FFF] = buf[off + 4 : off + length]
        off += (length + 3) & ~3
    return attrs

def genl_msg(family_id, flags, seq, cmd, attrs=b''):
    body = struct.pack('BBH', cmd, 1, 0) + attrs
    hdr = struct.pack('IHHII', 16 + len(body), family_id, flags, seq, 0)
    return hdr + body

class GenlClient:
    def __init__(self):
        self.sock = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC)
        self.sock.bind((0, 0))
        self.sock.settimeout(5.0)
        self.seq = 1

    def call(self, family_id, cmd, attrs=b'', dump=False):
        seq = self.seq
        self.seq += 1
        flags = NLM_F_REQUEST | (NLM_F_DUMP if dump else NLM_F_ACK)
        self.sock.send(genl_msg(family_id, flags, seq, cmd, attrs))
        results = []
        while True:
            data = self.sock.recv(16384)
            off = 0
            done = False
            while off + 16 <= len(data):
                mlen, mtype, mflags, mseq, _mpid = struct.unpack_from('IHHII', data, off)
                payload = data[off + 16 : off + mlen]
                off += (mlen + 3) & ~3
                if mtype == NLMSG_ERROR:
                    err = struct.unpack_from('i', payload, 0)[0]
                    if err != 0:
                        raise OSError(-err, os.strerror(-err))
                    done = True
                elif mtype == NLMSG_DONE:
                    done = True
                else:
                    rcmd, _rver, _res = struct.unpack_from('BBH', payload, 0)
                    results.append((rcmd, parse_nlas(payload[4:])))
                    if not dump and not (mflags & 2):
                        pass
            if done:
                return results

def fmt_protos(mask):
    return ','.join(name for bit, name in PROTO_NAMES.items() if mask & bit) or hex(mask)

def main():
    timeout_s = int(sys.argv[1]) if len(sys.argv) > 1 else 15
    c = GenlClient()
    fam_res = c.call(GENL_ID_CTRL, CTRL_CMD_GETFAMILY, nla_str(CTRL_ATTR_FAMILY_NAME, 'nfc'))
    if not fam_res:
        print('ERROR: nfc generic netlink family not found')
        return 1
    fam_attrs = fam_res[0][1]
    nfc_fam = struct.unpack('H', fam_attrs[CTRL_ATTR_FAMILY_ID])[0]
    evt_grp = None
    if CTRL_ATTR_MCAST_GROUPS in fam_attrs:
        for _k, grp_raw in parse_nlas(fam_attrs[CTRL_ATTR_MCAST_GROUPS]).items():
            ga = parse_nlas(grp_raw)
            gname = ga.get(CTRL_ATTR_MCAST_GRP_NAME, b'').rstrip(b'\x00').decode(errors='ignore')
            if gname == 'events':
                evt_grp = struct.unpack('I', ga[CTRL_ATTR_MCAST_GRP_ID])[0]
    devs = c.call(nfc_fam, NFC_CMD_GET_DEVICE, dump=True)
    if not devs:
        print('ERROR: no NFC devices found (nfc0 missing)')
        return 1
    da = devs[0][1]
    idx = struct.unpack('I', da[NFC_ATTR_DEVICE_INDEX])[0]
    name = da.get(NFC_ATTR_DEVICE_NAME, b'nfc0').rstrip(b'\x00').decode(errors='ignore')
    protos = struct.unpack('I', da[NFC_ATTR_PROTOCOLS])[0]
    powered = da.get(NFC_ATTR_DEVICE_POWERED, b'\x00')[0]
    print(f'Device: {name} (idx={idx}), powered={powered}, protocols={fmt_protos(protos)}')

    esock = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC)
    esock.bind((0, 0))
    if evt_grp is not None:
        esock.setsockopt(SOL_NETLINK, NETLINK_ADD_MEMBERSHIP, evt_grp)

    powered_by_us = False
    try:
        if not powered:
            print('Powering ON nfc0 (NCI CORE_RESET + CORE_INIT)...')
            c.call(nfc_fam, NFC_CMD_DEV_UP, nla_u32(NFC_ATTR_DEVICE_INDEX, idx))
            powered_by_us = True
            print('DEV_UP OK! SN220 NCI 2.0 initialized cleanly.')
        poll_mask = protos & ((1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 7))
        if not poll_mask:
            poll_mask = protos
        print(f'Starting RF poll ({fmt_protos(poll_mask)}) for {timeout_s}s -- tap a card on the back now...')
        c.call(
            nfc_fam,
            NFC_CMD_START_POLL,
            nla_u32(NFC_ATTR_DEVICE_INDEX, idx) + nla_u32(NFC_ATTR_IM_PROTOCOLS, poll_mask),
        )
        deadline = time.monotonic() + timeout_s
        found = False
        while time.monotonic() < deadline:
            rem = max(0.1, deadline - time.monotonic())
            r, _, _ = select.select([esock], [], [], rem)
            if not r:
                break
            data = esock.recv(16384)
            off = 0
            while off + 16 <= len(data):
                mlen, mtype, _mflags, _mseq, _mpid = struct.unpack_from('IHHII', data, off)
                payload = data[off + 16 : off + mlen]
                off += (mlen + 3) & ~3
                if mtype == nfc_fam and len(payload) >= 4:
                    rcmd = payload[0]
                    if rcmd == NFC_EVENT_TARGETS_FOUND:
                        found = True
                        break
            if found:
                break
        if not found:
            print('No card detected within timeout (RF poll itself succeeded).')
            return 0
        targets = c.call(nfc_fam, NFC_CMD_GET_TARGET, nla_u32(NFC_ATTR_DEVICE_INDEX, idx), dump=True)
        print(f'CARD DETECTED! ({len(targets)} target(s))')
        for _cmd, ta in targets:
            tidx = struct.unpack('I', ta[NFC_ATTR_TARGET_INDEX])[0] if NFC_ATTR_TARGET_INDEX in ta else -1
            tproto = struct.unpack('I', ta[NFC_ATTR_PROTOCOLS])[0] if NFC_ATTR_PROTOCOLS in ta else 0
            parts = [f'target={tidx}', f'proto={fmt_protos(tproto)}']
            if NFC_ATTR_TARGET_NFCID1 in ta:
                parts.append('UID=' + ta[NFC_ATTR_TARGET_NFCID1].hex().upper())
            if NFC_ATTR_TARGET_SENS_RES in ta:
                parts.append('ATQA=' + ta[NFC_ATTR_TARGET_SENS_RES].hex().upper())
            if NFC_ATTR_TARGET_SEL_RES in ta:
                parts.append('SAK=' + ta[NFC_ATTR_TARGET_SEL_RES].hex().upper())
            if NFC_ATTR_TARGET_SENSB_RES in ta:
                parts.append('SENSB=' + ta[NFC_ATTR_TARGET_SENSB_RES].hex().upper())
            if NFC_ATTR_TARGET_SENSF_RES in ta:
                parts.append('FELICA=' + ta[NFC_ATTR_TARGET_SENSF_RES].hex().upper())
            if NFC_ATTR_TARGET_ISO15693_UID in ta:
                parts.append('15693_UID=' + ta[NFC_ATTR_TARGET_ISO15693_UID].hex().upper())
            if NFC_ATTR_TARGET_ATS in ta:
                parts.append('ATS=' + ta[NFC_ATTR_TARGET_ATS].hex().upper())
            print('  ' + '  '.join(parts))
        return 0
    except OSError as e:
        print(f'NFC ERROR: {e} (errno={e.errno})')
        return 1
    finally:
        try:
            c.call(nfc_fam, NFC_CMD_STOP_POLL, nla_u32(NFC_ATTR_DEVICE_INDEX, idx))
        except OSError:
            pass
        if powered_by_us:
            try:
                c.call(nfc_fam, NFC_CMD_DEV_DOWN, nla_u32(NFC_ATTR_DEVICE_INDEX, idx))
                print('DEV_DOWN OK.')
            except OSError as e:
                print(f'DEV_DOWN warn: {e}')

if __name__ == '__main__':
    sys.exit(main())
