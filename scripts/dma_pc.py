#!/usr/bin/env python3
"""dma_pc.py -- KU5P DMA PoC v2 (cmd_engine_v2) 向け Ethernet コマンド送出/応答表示。

Npcap(GUID) 経路 (packet_pc.py と同じ)。scapy sendp はこの NIC では
ワイヤに出ないため使わない。

frame   : dst=ff:ff:ff:ff:ff:ff  src=<このPC>  type=0xcafe
payload : CA FE <op> <flags> addr[7:0] len[1:0] [data]
          op 01=READ 02=WRITE 03=REG_WRITE 04=REG_READ
          addr はバイト列 (big-endian, MSB 先) で 8 バイト
          len  は 16 倍数 (0 は 16 扱い), 最大 1024
          data は WRITE/REG_WRITE のときのみ (REG_WRITE は 4 バイト little-endian)
rsp     : CA FE <11|12|13|14> <status> addr[7:0] len[1:0] [read data]

ライブラリ利用: xfer / regw / regr / memread を import 可。
"""
import argparse
import ctypes as c
import time

from packet_pc import GUID, PC, api, Header
BCAST = b'\xff' * 6
OPS = {'read': 0x01, 'write': 0x02, 'regw': 0x03, 'regr': 0x04}
RSPS = {0x11: 'READ', 0x12: 'WRITE', 0x13: 'REG_WRITE', 0x14: 'REG_READ'}


def build(op, addr, length=16, wdata=b''):
    p = bytes([0xCA, 0xFE, op, 0x00]) + addr.to_bytes(8, 'big') + length.to_bytes(2, 'big')
    if op in (0x02, 0x03):
        p += wdata
    p = p.ljust(46, b'\x00')
    return BCAST + PC + bytes.fromhex('cafe') + p


def decode(p):
    if len(p) < 26 or p[0:2] != b'\xca\xfe':
        return None
    op = p[2]
    status = p[3]
    addr = int.from_bytes(p[4:12], 'big')
    ln = int.from_bytes(p[12:14], 'big')
    data = p[14:14 + ln]
    return dict(name=RSPS.get(op, hex(op)), status=status, addr=addr, len=ln, data=data)


def xfer(op, addr, length=16, wdata=b'', wait=1.0):
    """1 コマンド送出して応答フレームのデコード結果リストを返す (ライブラリ用)。

    注意 (2026-12-24 判明): Npcap はこの NIC で **自分の送信フレームも捕捉する**
    (payload が CA FE <op> で始まるため READ 応答と見分けがつかない) ほか、
    ハンドルを閉じた間に届いた応答が次の open で遅れて出てくることがある。
    そのため「応答コード (0x11-0x14)」「addr」「len」が要求と一致する最初の
    フレームだけを採用する。以前は r[-1] を無条件に使っていたため、echo や
    遅延応答を掴んでデータが化けることがあった。
    """
    want = {0x01: 0x11, 0x02: 0x12, 0x03: 0x13, 0x04: 0x14}[op]
    lib = api()
    err = c.create_string_buffer(256)
    dev = lib.pcap_open_live(('\\Device\\NPF_' + GUID).encode(), 2048, 0, 1, err)
    if not dev:
        raise RuntimeError(err.value)
    out = []
    try:
        frame = build(op, addr, length, wdata)
        if lib.pcap_sendpacket(dev, frame, len(frame)) != 0:
            raise RuntimeError(lib.pcap_geterr(dev))
        t0 = time.monotonic()
        hdr, data = c.POINTER(Header)(), c.c_void_p()
        while time.monotonic() - t0 < wait:
            if lib.pcap_next_ex(dev, c.byref(hdr), c.byref(data)):
                buf = c.string_at(data, hdr.contents.caplen)
                raw = buf[14:]
                if len(raw) < 14 or raw[0:2] != b'\xca\xfe' or raw[2] != want:
                    continue                      # echo / 無関係なフレーム
                if int.from_bytes(raw[4:12], 'big') != addr:
                    continue                      # 遅延して出てきた別要求の応答
                d = decode(raw)
                if d:
                    out.append(d)
                    break
    finally:
        lib.pcap_close(dev)
    return out


def regw(addr, val, wait=0.6):
    return xfer(0x03, addr, 16, int(val).to_bytes(4, 'little'), wait)


def regr(addr, wait=0.6):
    r = xfer(0x04, addr, 16, b'\x00' * 4, wait)
    if not r:
        return None
    return (r[-1]['status'], int.from_bytes(r[-1]['data'][:4], 'little'))


def memread(addr, length=16, wait=1.0):
    r = xfer(0x01, addr, length, b'', wait)
    if not r:
        return None
    return (r[-1]['status'], r[-1]['data'])


def memwrite(addr, data, wait=1.5):
    r = xfer(0x02, addr, len(data), data, wait)
    if not r:
        return None
    return (r[-1]['status'], r[-1]['len'])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--op', default='read', choices=list(OPS))
    ap.add_argument('--addr', default='0x0')
    ap.add_argument('--len', type=int, default=16)
    ap.add_argument('--data', default='')
    ap.add_argument('--count', type=int, default=1)
    ap.add_argument('--wait', type=float, default=1.0)
    ap.add_argument('--raw', action='store_true')
    o = ap.parse_args()
    op = OPS[o.op]
    addr = int(o.addr, 0)
    if op in (0x03, 0x04):
        ln = 16
        wdata = int(o.data, 0).to_bytes(4, 'little') if o.data else b'\x00' * 4
    else:
        ln = o.len
        wdata = bytes.fromhex(o.data) if o.data else b''
    frame = build(op, addr, ln, wdata)
    lib = api()
    err = c.create_string_buffer(256)
    dev = lib.pcap_open_live(('\\Device\\NPF_' + GUID).encode(), 2048, 0, 1, err)
    if not dev:
        raise RuntimeError(err.value)
    try:
        for _ in range(o.count):
            rc = lib.pcap_sendpacket(dev, frame, len(frame))
            if rc != 0:
                raise RuntimeError(lib.pcap_geterr(dev))
            time.sleep(0.01)
        t0 = time.monotonic()
        hdr, data = c.POINTER(Header)(), c.c_void_p()
        n = 0
        while time.monotonic() - t0 < o.wait:
            if lib.pcap_next_ex(dev, c.byref(hdr), c.byref(data)):
                h = hdr.contents
                buf = c.string_at(data, h.caplen)
                n += 1
                if o.raw:
                    print(f'RX {len(buf)}B {buf.hex()}')
                    continue
                d = decode(buf[14:])
                if d:
                    print(f"RX {d['name']} status={d['status']} addr={d['addr']:#018x} "
                          f"len={d['len']} data={d['data'].hex()}")
                else:
                    print(f'RX {len(buf)}B {buf[14:].hex()}')
        print(f'sent {o.count} frame(s) of {len(frame)}B op={o.op} addr={addr:#x} '
              f'len={ln}; got {n} frame(s)')
    finally:
        lib.pcap_close(dev)


if __name__ == '__main__':
    main()
