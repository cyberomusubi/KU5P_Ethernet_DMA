#!/usr/bin/env python3
"""mem_pc.py -- read/write arbitrary physical addresses over Ethernet.

Path: control PC --Ethernet--> FPGA cmd_engine --AXI--> axib_bridge
      --S_AXI_B--> XDMA --> PCIe Memory TLP --> host physical memory

Address translation (measured 2026-12-24):
    pcie_addr = (axi_addr - 0x76000000) + AXIBAR2PCIBAR_0
    AXIBAR2PCIBAR_0 = { 0x208 (upper 32 bits), 0x20C (lower 32 bits, 1MB granularity) }
    the AXI window is 1MB (0x76000000-0x760FFFFF)

Therefore accesses crossing a 1MB boundary re-program the window and split.
One command is at most 1024B (cmd_engine MAX_LEN); 4KB boundary splitting is also
done in axib_bridge, but we split here too so that we never cross 4KB.

Assumption: the host driver is bound and Command.BME(bit2)=1.
       Check that state with `python postboot_pc.py`.

Note (confirmed by measurement 2026-12-24): **reading a non-RAM range still returns status=0**.
   The response comes back, but the data is stale debris from the previously read response.
   Non-RAM ranges measured: 0x8000_1000 (2GB) and 0x1_0040_0000-0x1_FFFF_FFFF
   (4GB+4MB .. 8GB). So write-then-readback does not match.
   Address validity cannot be judged from status, so SAFE_RANGES guards it.

Note (corrected 2026-12-24): we used to write "reading an MMIO hole wedges the XDMA read channel",
   but later reading 0x80001000 did not wedge it (status=0).
   Part of the observations at the time (reads stuck at status=1 / all zeros midway) were caused by
   dma_pc.xfer picking up "the echo of our own transmitted frame" or "late responses"
   (fixed on the xfer side by requiring the response code + addr to match).
   The conditions that reproduce the wedge are still unknown. Recovery is as before:
   re-flash the FPGA, or power cycle + admin pnputil /remove-device, /scan-devices.

SAFE_RANGES: by default only ranges inside it are allowed. Out-of-range needs --force (FORCE=True).
"""
import argparse
import sys

import dma_pc as D

AXI_BASE = 0x76000000
WIN = 0x100000           # AXI window / granularity of 0x20C
MAX_LEN = 1024           # cmd_engine MAX_LEN
PAGE = 0x1000            # 4KB boundary
REG_HI = 0x208
REG_LO = 0x20C

# Confirmed RAM ranges (this host = 128GB config; confirmed by write/readback on 2026-12-24).
# 2026-12-25 correction: we used to call non-RAM "stale data", but the real cause was a read bug
# from stale rvalid on XDMA S_AXI_B (fixed by the A_RD_PRE drain in axib_bridge).
# Responses for unmapped/reserved areas are not consistent (all zeros, or varying), so the write ban stays.
# 4GB+4MB..5.34GB (0x100400000-0x156400000) is a reserved block whose contents repeat every 256MB (§23).
# 0x17FFE0000 was verified with a 16B write -> readback -> restore (§23 addendum, dbg19_pc.py).
SAFE_RANGES = (
    (0x00000000, 0x000A0000),      # conventional RAM
    (0x00100000, 0x48313000),      # RAM below 4GB (ends at 0x48313000)
    (0x100000000, 0x100400000),    # 4GB .. 4GB+4MB (measured RAM, valid up to here)
    (0x17FFE0000, 0x17FFE1000),    # 4KB at 6GB-128KB (write verified)
    (0x17F000000, 0x180000000),    # 16MB (10/10 write verified, §24)
    (0x200000000, 0x2000000000),   # 8GB .. 128GB (measured RAM)
)
FORCE = False            # True disables the range check (CLI --force)

_cur = None              # base of the window currently programmed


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
    """Program the 1MB window containing phys into AXIBAR2PCIBAR_0."""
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
    """Read length bytes from physical addr."""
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
    """Write data to physical addr."""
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
