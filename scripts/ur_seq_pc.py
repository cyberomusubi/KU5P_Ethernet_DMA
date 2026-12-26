#!/usr/bin/env python3
"""ur_seq_pc.py -- 16B-read a list of addresses in order and record the status (hunting for a wedge)
Usage: python ur_seq_pc.py <addr> [<addr> ...] [--len N]
"""
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import dma_pc as D
import mem_pc as M

args = sys.argv[1:]
ln = 16
if '--len' in args:
    i = args.index('--len')
    ln = int(args[i + 1], 0)
    args = args[:i] + args[i + 2:]
print('regs before', [D.regr(x, 1.5) for x in (0x000, 0x004, 0x008)])
for a in [int(x, 0) for x in args]:
    M.set_window(a)
    off = a & (M.WIN - 1)
    t0 = time.monotonic()
    st, data = D.memread(M.AXI_BASE + off, ln, 3.0)
    print('read %#010x -> status=%s %.1f ms data=%s' % (a, st, (time.monotonic() - t0) * 1000, data.hex()[:32]))
print('regs after', [D.regr(x, 1.5) for x in (0x000, 0x004, 0x008)])
