#!/usr/bin/env python3
"""remap_pc.py -- remap physical memory above 4GB with window setup (readback verified) and per-read status.

Uses the Fast prober (dmasearch_pc.Fast: reuses a single handle). The old version opened/closed
pcap for every command (dma_pc.xfer), which was ~10ms per point (over 20 min for 129k points).

Usage:
  python remap_pc.py --list 0x160000000,0x15AC00000
  python remap_pc.py                # 4GB..total at 64MB steps + 1MB fine detail at the boundary + 4KB around 0x160000000
  python remap_pc.py --fine-1m      # hole search 4GB..0x2090000000 at 1MB steps
"""
import ctypes
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mem_pc as M
import dmasearch_pc as S

PROBE = 16
FINE_BOUNDS = [0x100400000, 0x156400000, 0x15AC00000, 0x160000000, 0x174000000]
TOP = 0x2090000000


def total_phys():
    class MEMORYSTATUSEX(ctypes.Structure):
        _fields_ = [("dwLength", ctypes.c_ulong), ("dwMemoryLoad", ctypes.c_ulong),
                    ("ullTotalPhys", ctypes.c_ulonglong), ("ullAvailPhys", ctypes.c_ulonglong),
                    ("ullTotalPageFile", ctypes.c_ulonglong), ("ullAvailPageFile", ctypes.c_ulonglong),
                    ("ullTotalVirtual", ctypes.c_ulonglong), ("ullAvailVirtual", ctypes.c_ulonglong),
                    ("ullAvailExtendedVirtual", ctypes.c_ulonglong)]
    m = MEMORYSTATUSEX()
    m.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
    ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(m))
    return m.ullTotalPhys


class Prober:
    """Window write -> readback verify -> read, on a single handle."""
    def __init__(self):
        self.f = S.Fast()
        self.nwin = 0

    def close(self):
        self.f.close()

    def probe(self, a):
        base = a & ~(S.WIN - 1)
        if self.f.win != base:
            r1 = self.f.sync_cmd(0x03, S.REG_HI, 16, (base >> 32).to_bytes(4, 'little'))
            r2 = self.f.sync_cmd(0x03, S.REG_LO, 16, (base & 0xFFFFFFFF).to_bytes(4, 'little'))
            if not (r1 and r2 and r1['status'] == 0 and r2['status'] == 0):
                return ('WINERR', b'')
            g1 = self.f.sync_cmd(0x04, S.REG_HI, 16, b'\0\0\0\0')
            g2 = self.f.sync_cmd(0x04, S.REG_LO, 16, b'\0\0\0\0')
            if not (g1 and g2):
                return ('WINERR', b'')
            hi = int.from_bytes(g1['data'][:4], 'little')
            lo = int.from_bytes(g2['data'][:4], 'little')
            if hi != (base >> 32) or (lo & ~(S.WIN - 1)) != (base & 0xFFFFFFFF):
                return ('MISMATCH %08x/%08x' % (hi, lo), b'')
            self.f.win = base
            self.nwin += 1
        r = self.f.sync_cmd(0x01, S.AXI_BASE + (a & (S.WIN - 1)), PROBE)
        if not r:
            return (None, b'')
        return (r['status'], r['data'][:PROBE])


def runs(samples, step):
    out = []
    for a, st in samples:
        if out and out[-1][2] == st and out[-1][1] + step == a:
            out[-1][1] = a
        else:
            out.append([a, a, st])
    return out


def main():
    args = sys.argv[1:]
    P = Prober()
    if '--list' in args:
        for a in [int(x, 0) for x in args[args.index('--list') + 1].split(',')]:
            st, data = P.probe(a)
            print('%#012x status=%s %s' % (a, st, data.hex()[:32]))
        P.close()
        return 0
    if '--fine-1m' in args:
        a = 0x100000000
        n = 0
        holes = 0
        t0 = time.time()
        while a < TOP:
            st, _ = P.probe(a)
            n += 1
            if st != 0:
                holes += 1
                print('  hole %#012x status=%s' % (a, st), flush=True)
                if holes >= 50:
                    print('  ... stopping after 50 holes')
                    break
            if n % 10000 == 0:
                print('  %d pts (%.0fs, %#x, %.1f pts/s)' % (n, time.time() - t0, a, n / (time.time() - t0)),
                      flush=True)
            a += 0x100000
        P.close()
        print('fine-1m: %d points, holes=%d, %.0fs' % (n, holes, time.time() - t0))
        return 0
    r4 = P.f.sync_cmd(0x04, 0x004, 16, b'\0\0\0\0')
    print('reg 0x004 =', r4['data'][:4].hex('little') if r4 else 'regr failed')
    tot = total_phys()
    print('ullTotalPhys = %#x (%d MB)' % (tot, tot >> 20))
    top = tot & ~0xFFFFF
    samples = []
    a = 0x100000000
    while a < top:
        st, _ = P.probe(a)
        samples.append((a, st))
        a += 0x4000000
    bad = [(x, s) for x, s in samples if s != 0]
    print('coarse: %d points, non-zero=%d' % (len(samples), len(bad)))
    for lo, hi, st in runs(samples, 0x4000000):
        if st != 0:
            print('  %#012x..%#012x status=%s' % (lo, hi, st))
    print('--- fine (1MB) around boundaries ---')
    for b in FINE_BOUNDS:
        base = b & ~0xFFFFF
        for k in range(-3, 4):
            x = base + k * 0x100000
            if x < 0x100000000 or x >= top:
                continue
            st, data = P.probe(x)
            print('  %#012x status=%s %s' % (x, st, data.hex()[:32]))
    print('--- 4KB steps around 0x160000000 ---')
    for k in range(-2, 3):
        x = 0x160000000 + k * 0x1000
        st, data = P.probe(x)
        print('  %#012x status=%s %s' % (x, st, data.hex()[:32]))
    P.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
