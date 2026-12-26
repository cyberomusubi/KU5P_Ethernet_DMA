#!/usr/bin/env python3
"""selftest_pc.py -- data-path self-test for DMA over Ethernet (write -> readback).

Writes a unique pattern into the confirmed-RAM range (around 0x1F_0000_0000 = 124GB) and reads it
back, verifying in one go the split handling of the path (4KB page crossing / 1MB window crossing /
max length 1024B / multiple chunks).

Usage: python selftest_pc.py [--base 0x1F00000000]
Note: the destination is real RAM; it may still be a page the OS is using (16B..4KB).
      --write-free runs a read-only test (the pattern is not compared).
"""
import argparse
import time

import mem_pc as M

CASES = [
    ('T1 16B  single beat',        0x0000000,   16),
    ('T2 256B single command',     0x0001000,  256),
    ('T3 256B 4KB page crossing',  0x0002F80,  256),
    ('T4 256B 1MB window crossing', 0x00FF800, 256),
    ('T5 1024B max length',        0x0010000, 1024),
    ('T6 2048B multiple chunks',   0x0020000, 2048),
    ('T7 4096B 4 pages',           0x0030000, 4096),
]


def pat(n, seed):
    return bytes(((seed + i * 7) & 0xFF) for i in range(n))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', type=lambda s: int(s, 0), default=0x1F00000000)
    ap.add_argument('--noverify', action='store_true', help='write only (no readback)')
    o = ap.parse_args()

    npass = nfail = 0
    for i, (name, off, ln) in enumerate(CASES):
        a = o.base + off
        data = pat(ln, 0x11 + i)
        t0 = time.monotonic()
        try:
            M.phys_write(a, data)
            if o.noverify:
                print('%-24s %#014x len=%-5d written' % (name, a, ln))
                npass += 1
                continue
            got = M.phys_read(a, ln)
            ok = got == data
            dt = time.monotonic() - t0
            print('%-24s %#014x len=%-5d %s %.1fs%s'
                  % (name, a, ln, 'PASS' if ok else 'FAIL', dt,
                     '' if ok else ' got=' + got[:32].hex()))
            npass += ok
            nfail += not ok
        except Exception as e:
            print('%-24s %#014x len=%-5d ERROR %s' % (name, a, ln, e))
            nfail += 1
    print('SUMMARY pass=%d fail=%d' % (npass, nfail))
    return 0 if nfail == 0 else 1


if __name__ == '__main__':
    raise SystemExit(main())
