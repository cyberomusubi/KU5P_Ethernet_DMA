#!/usr/bin/env python3
"""mem_pc.py -- 任意の物理アドレスを Ethernet 経由で読み書きする。

経路: 制御 PC --Ethernet--> FPGA cmd_engine --AXI--> axib_bridge
      --S_AXI_B--> XDMA --> PCIe Memory TLP --> ホスト物理メモリ

アドレス変換 (実測 2026-12-24):
    pcie_addr = (axi_addr - 0x76000000) + AXIBAR2PCIBAR_0
    AXIBAR2PCIBAR_0 = { 0x208 (上位 32bit), 0x20C (下位 32bit, 1MB 粒度) }
    AXI 窓は 1MB (0x76000000-0x760FFFFF)

このため 1MB 境界をまたぐアクセスは窓を張り直して分割する。
1 コマンドの最大長は 1024B (cmd_engine MAX_LEN)、4KB 境界分割は
axib_bridge 側でも行われるが、こちらでも 4KB をまたがないよう刻む。

前提: ホスト側でドライバが当たり Command.BME(bit2)=1 であること。
      状態は `python postboot_pc.py` で確認できる。

注意 (2026-12-24 実測で確定): **RAM でない範囲を読んでも status=0 が返る**。
  応答は返るが、データは直前に読んだ応答の残骸 (stale) になる。
  実測した非 RAM 範囲: 0x8000_1000 (2GB) と 0x1_0040_0000-0x1_FFFF_FFFF
  (4GB+4MB .. 8GB)。このため書き込んで読み戻すと一致しない。
  アドレス妥当性は status では判定できないので SAFE_RANGES で守る。

注意 (2026-12-24 修正): 以前「MMIO ホールを読むと XDMA 読みチャネルが固着する」
  と書いたが、その後 0x80001000 を読んでも固着しなかった (status=0)。
  当時の観測 (読みが status=1 に固まる / 途中から全零) の一部は
  dma_pc.xfer が「自分の送信フレームの echo」や「遅延応答」を
  拾っていたことが原因だった (xfer 側で応答コード + addr 一致を必須化して修正)。
  固着の再現条件は依然として不明。復旧手順は従来どおり
  FPGA 再書込み or 電源再投入 + 管理者 pnputil /remove-device, /scan-devices。

SAFE_RANGES: 既定でここに入る範囲だけ許可する。範囲外は --force (FORCE=True)。
"""
import argparse
import sys

import dma_pc as D

AXI_BASE = 0x76000000
WIN = 0x100000           # AXI 窓 / 0x20C の粒度
MAX_LEN = 1024           # cmd_engine MAX_LEN
PAGE = 0x1000            # 4KB 境界
REG_HI = 0x208
REG_LO = 0x20C

# RAM 確定範囲 (このホスト = 128GB 構成, 2026-12-24 書込み/読戻しで実測確定)。
# 2026-12-25 訂正: 以前「非 RAM は stale データ」としていたが、実体は XDMA S_AXI_B の
# rvalid 滞留による read バグ (axib_bridge の A_RD_PRE drain で修正済み)。
# 未マップ/予約領域の応答は一定しない (全ゼロのことも、可変のこともある) ので書込み禁止は維持。
# 4GB+4MB..5.34GB (0x100400000-0x156400000) は 256MB 周期で内容が反復する予約ブロック (§23)。
# 0x17FFE0000 は 16B 書込み→読戻し→復元まで確認済み (§23 追記, dbg19_pc.py)。
SAFE_RANGES = (
    (0x00000000, 0x000A0000),      # コンベンショナルRAM
    (0x00100000, 0x48313000),      # 4GB 未満 RAM (0x48313000 で終端)
    (0x100000000, 0x100400000),    # 4GB .. 4GB+4MB (実測 RAM、ここまで有効)
    (0x17FFE0000, 0x17FFE1000),    # 6GB-128KB の 4KB (書込み確認済み)
    (0x17F000000, 0x180000000),    # 16MB (10/10 書込み検証, §24)
    (0x200000000, 0x2000000000),   # 8GB .. 128GB (実測 RAM)
)
FORCE = False            # True で範囲チェックを無効化 (CLI --force)

_cur = None              # 現在張ってある窓の base


def in_safe_range(addr, length):
    end = addr + length
    for lo, hi in SAFE_RANGES:
        if addr >= lo and end <= hi:
            return True
    return False


def check_safe(addr, length):
    if FORCE or in_safe_range(addr, length):
        return
    raise RuntimeError(
        'phys %#x..%#x is outside SAFE_RANGES; pass --force to override '
        '(non-RAM reads return stale data)' % (addr, addr + length - 1))


def set_window(phys):
    """phys を含む 1MB 窓を AXIBAR2PCIBAR_0 に設定する。"""
    global _cur
    base = phys & ~(WIN - 1)
    if _cur == base:
        return base
    hi, lo = base >> 32, base & 0xFFFFFFFF
    D.regw(REG_HI, hi)
    D.regw(REG_LO, lo)
    got_hi, got_lo = D.regr(REG_HI, 0.4)[1], D.regr(REG_LO, 0.4)[1]
    if got_hi != hi or (got_lo & ~(WIN - 1)) != lo:
        raise RuntimeError('AXIBAR2PCIBAR mismatch: want %08x/%08x got %08x/%08x'
                           % (hi, lo, got_hi, got_lo))
    _cur = base
    return base


def _chunk(addr, remaining):
    off = addr & (WIN - 1)
    n = min(remaining, MAX_LEN, PAGE - (addr & (PAGE - 1)), WIN - off)
    return off, n


def phys_read(addr, length, wait=0.5):
    """物理 addr から length バイト読む。"""
    check_safe(addr, length)
    out = bytearray()
    while length > 0:
        set_window(addr)
        off, n = _chunk(addr, length)
        r = D.memread(AXI_BASE + off, n, wait)
        if not r:
            raise RuntimeError('no response at phys %#x (len %d)' % (addr, n))
        st, data = r
        if st != 0:
            raise RuntimeError('status=%d at phys %#x (len %d)' % (st, addr, n))
        if len(data) < n:
            raise RuntimeError('short read %d/%d at phys %#x' % (len(data), n, addr))
        out += data[:n]
        addr += n
        length -= n
    return bytes(out)


def phys_write(addr, data, wait=0.5):
    """物理 addr へ data を書く。"""
    data = bytes(data)
    check_safe(addr, len(data))
    i = 0
    while i < len(data):
        a = addr + i
        set_window(a)
        off, n = _chunk(a, len(data) - i)
        r = D.xfer(0x02, AXI_BASE + off, n, data[i:i + n], wait)
        if not r:
            raise RuntimeError('no response writing phys %#x (len %d)' % (a, n))
        st = r[-1]['status']
        if st != 0:
            raise RuntimeError('status=%d writing phys %#x (len %d)' % (st, a, n))
        i += n
    return len(data)


def hexdump(data, base=0):
    lines = []
    for i in range(0, len(data), 16):
        row = data[i:i + 16]
        hexs = ' '.join('%02x' % b for b in row)
        txt = ''.join(chr(b) if 32 <= b < 127 else '.' for b in row)
        lines.append('%08x  %-47s  %s' % (base + i, hexs, txt))
    return '\n'.join(lines)


def main():
    ap = argparse.ArgumentParser(description='physical memory access over Ethernet')
    sub = ap.add_subparsers(dest='cmd', required=True)
    r = sub.add_parser('rd', help='read bytes')
    r.add_argument('addr', type=lambda s: int(s, 0))
    r.add_argument('len', type=lambda s: int(s, 0), nargs='?', default=16)
    r.add_argument('--wait', type=float, default=0.5)
    r.add_argument('--raw', action='store_true', help='print hex only')
    w = sub.add_parser('wr', help='write bytes (hex string or @file)')
    w.add_argument('addr', type=lambda s: int(s, 0))
    w.add_argument('data')
    w.add_argument('--wait', type=float, default=0.5)
    s = sub.add_parser('win', help='set the 1MB window base')
    s.add_argument('base', type=lambda x: int(x, 0))
    sub.add_parser('map', help='print the allowed physical ranges')
    for p in (r, w, s):
        p.add_argument('--force', action='store_true',
                       help='allow addresses outside SAFE_RANGES')
    o = ap.parse_args()

    global FORCE
    FORCE = bool(getattr(o, 'force', False))

    if o.cmd == 'map':
        for lo, hi in SAFE_RANGES:
            print('%012x - %012x  (%d MB)' % (lo, hi - 1, (hi - lo) >> 20))
        return 0
    if o.cmd == 'rd':
        data = phys_read(o.addr, o.len, o.wait)
        if o.raw:
            print(data.hex())
        else:
            print(hexdump(data, o.addr))
    elif o.cmd == 'wr':
        if o.data.startswith('@'):
            with open(o.data[1:], 'rb') as f:
                data = f.read()
        else:
            data = bytes.fromhex(o.data)
        n = phys_write(o.addr, data, o.wait)
        print('wrote %d bytes at %#x' % (n, o.addr))
    else:
        print('window base set to %#x' % set_window(o.base))
    return 0


if __name__ == '__main__':
    sys.exit(main())
