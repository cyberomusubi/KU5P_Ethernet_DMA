#!/usr/bin/env python3
"""epoc.py -- PDB publics -> PsInitialSystemProcess -> EPROCESS layout."""
import struct
import sys
import os

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import pdbpub
import kwalk as K
import dmasearch_pc as S

# ntkrnlmp.pdb (from the Microsoft symbol server) is not in this repo.
# Put it next to this script or point KU5P_NT_PDB at it.
PDB = os.environ.get('KU5P_NT_PDB', os.path.join(HERE, 'ntkrnlmp.pdb'))
KBASE = K.KBASE_VA
DTB = K.DTB


def load_symrec(m):
    dbi = m.stream(3)
    idx = struct.unpack_from('<H', dbi, 0x14)[0]
    return idx, m.stream(idx)


def iter_pubs(sr):
    pos = 0
    L = len(sr)
    while pos + 4 <= L:
        rl, kind = struct.unpack_from('<HH', sr, pos)
        if rl < 2:
            break
        if kind == 0x110E:
            flags, off, seg = struct.unpack_from('<IIH', sr, pos + 4)
            nm = sr[pos + 14:pos + 2 + rl].split(b'\0')[0]
            yield nm.decode('latin1'), seg, off
        pos += 2 + rl


def get_sections(f, dtb):
    h = K.read_va(f, dtb, KBASE, 0x1000)
    lf = struct.unpack_from('<I', h, 0x3c)[0]
    nsec = struct.unpack_from('<H', h, lf + 6)[0]
    optsz = struct.unpack_from('<H', h, lf + 20)[0]
    secoff = lf + 24 + optsz
    secs = []
    for i in range(nsec):
        o = secoff + i * 40
        nm = h[o:o + 8].rstrip(b'\0').decode('latin1')
        vsz, va, rsz, rptr = struct.unpack_from('<IIII', h, o + 8)
        secs.append((nm, va, vsz))
    return secs


if __name__ == '__main__':
    m = pdbpub.MSF(PDB)
    idx, sr = load_symrec(m)
    print('symrec stream', idx, 'size', len(sr), 'head', sr[:16].hex())
    want = {b'PsInitialSystemProcess', b'PsActiveProcessHead', b'PsLoadedModuleList'}
    found = {}
    n = 0
    for nm, seg, off in iter_pubs(sr):
        n += 1
        if nm in ('PsInitialSystemProcess', 'PsActiveProcessHead', 'PsLoadedModuleList'):
            found[nm] = (seg, off)
    print('pubs scanned', n, 'found', found)
    f = S.Fast()
    secs = get_sections(f, DTB)
    print('nsec', len(secs))
    for nm, (seg, off) in found.items():
        va = KBASE + secs[seg - 1][1] + off
        print('%s seg=%d off=%#x -> VA %#x (sec %s)' % (nm, seg, off, va, secs[seg - 1][0]))
    seg, off = found['PsInitialSystemProcess']
    va = KBASE + secs[seg - 1][1] + off
    b = K.read_va(f, DTB, va, 8)
    ep = struct.unpack('<Q', b)[0]
    print('System EPROCESS VA = %#x' % ep)
    pg = K.read_va(f, DTB, ep & ~0xFFF, 0x1000)
    print('page %#x first 64: %s' % (ep & ~0xFFF, pg[:64].hex()))
    i = pg.find(b'System\x00')
    print('System string at page off %#x -> EPROCESS+%#x' % (i, i - (ep & 0xFFF)))
    hits = []
    for o in range(0, 0x1000 - 8, 8):
        v = struct.unpack_from('<Q', pg, o)[0]
        if v == DTB:
            hits.append(hex(o - (ep & 0xFFF)))
    print('DTB value 0x1ae000 found at EPROCESS+', hits)
    f.close()
