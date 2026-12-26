#!/usr/bin/env python3
"""demo_notepad_walk.py -- pure-DMA page-table walk demo
low stub (0x1000) -> kernel DTB -> PDB symbols -> EPROCESS list -> Notepad DTB
-> walk 0xB7BA0FF6C0 -> read page -> needle "Can read this from KU5P"

5 reads (4 walk + 1 data), measured ~1ms.
"""
import struct
import sys
import time
import os

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import kwalk as K
import dmasearch_pc as S
import pagewalk_pc as P
import epoc

TARGET_VA = 0xB7BA0FF6C0
NEEDLE = 'Can read this from KU5P'.encode('utf-16-le')
LOWSTUB_MAGIC = 0x00000001000600E9


def find_lowstub(f):
    """scan 0x1000..0xA0000 for MemProcFS low stub: (dtb, kernel_entry_va)"""
    for pa in range(0x1000, 0xA0000, 0x1000):
        st, d = f.read(pa, 1024)
        if st != 0:
            continue
        q = struct.unpack_from('<Q', d, 0)[0]
        if (q & 0xFFFFFFFFFFFF00FF) != LOWSTUB_MAGIC:
            continue
        ke = struct.unpack_from('<Q', d, 0x70)[0]
        dtb = struct.unpack_from('<Q', d, 0xa0)[0]
        if (dtb & 0xFFFFFF0000000FFF) or (dtb & 0xFFF):
            continue
        if (ke & 0xFFFFF80000000003) != 0xFFFFF80000000000:
            continue
        return pa, dtb, ke
    return None, None, None


def u64(f, dtb, va):
    b = K.read_va(f, dtb, va, 8)
    return None if b is None else struct.unpack('<Q', b)[0]


def main():
    t_all = time.perf_counter()
    f = S.Fast()
    # 1) low stub -> kernel DTB
    pa_stub, dtb, ke = find_lowstub(f)
    print('lowstub @%#x  kernel DTB=%#x  kernel entry=%#x' % (pa_stub, dtb, ke if ke else 0))
    if not dtb:
        print('no low stub'); return 1
    # 2) PDB publics -> symbols
    m = epoc.pdbpub.MSF(epoc.PDB)
    idx, sr = epoc.load_symrec(m)
    secs = epoc.get_sections(f, dtb)
    sym = {}
    for nm, seg, off in epoc.iter_pubs(sr):
        if nm in ('PsInitialSystemProcess', 'PsActiveProcessHead'):
            sym[nm] = K.KBASE_VA + secs[seg - 1][1] + off
    print('symbols', {k: hex(v) for k, v in sym.items()})
    # 3) System EPROCESS -> offsets
    sys_ep = u64(f, dtb, sym['PsInitialSystemProcess'])
    head = sym['PsActiveProcessHead']
    fl = u64(f, dtb, head)
    links_off = fl - sys_ep
    print('System EPROCESS %#x  ActiveProcessLinks off %#x' % (sys_ep, links_off))
    # 4) process list walk -> notepad
    cur = fl
    notepad = None
    n = 0
    while cur and cur != head and n < 2000:
        ep = cur - links_off
        nm = K.read_va(f, dtb, ep + 0x338, 16)
        nm = nm.split(b'\0')[0].decode('latin1', 'replace').lower() if nm else '?'
        if nm == 'notepad.exe' and notepad is None:
            notepad = ep
            print('  [%d] Notepad.exe EPROCESS %#x' % (n, ep))
        cur = u64(f, dtb, cur)
        n += 1
    if not notepad:
        print('notepad not found (%d procs)' % n); return 1
    ndtb = u64(f, dtb, notepad + 0x28)
    print('Notepad CR3 (DTB) = %#x' % ndtb)
    # 5) final: 4-level walk + 1 data read
    t0 = time.perf_counter()
    r = P.walk(f, ndtb, TARGET_VA, verbose=True)
    if not r:
        print('walk failed'); return 1
    pg = K.fread(f, r[0] & ~0xFFF, 0x1000)
    dt = (time.perf_counter() - t0) * 1000
    off = TARGET_VA & 0xFFF
    print('PA = %#x   page read at off %#x   (%.3f ms)' % (r[0], off, dt))
    s = pg[off:off + len(NEEDLE)].decode('utf-16-le', 'replace')
    print('DATA: %r' % s)
    print('NEEDLE MATCH:', pg.find(NEEDLE) >= 0)
    print('total %.1f ms' % ((time.perf_counter() - t_all) * 1000))
    f.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
