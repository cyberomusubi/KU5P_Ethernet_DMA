#!/usr/bin/env python3
"""pdbpub.py -- read MSF7 PDB, dump public symbol RVAs (S_PUB32)."""
import struct
import sys


class MSF:
    def __init__(self, path):
        self.f = open(path, 'rb')
        h = self.f.read(64)
        assert h[:4] == b'Micr', h[:16]
        self.bs = struct.unpack_from('<I', h, 32)[0]
        self.free = struct.unpack_from('<I', h, 36)[0]
        self.nblocks = struct.unpack_from('<I', h, 40)[0]
        self.ndirbytes = struct.unpack_from('<I', h, 44)[0]
        self.unknown = struct.unpack_from('<I', h, 48)[0]
        self.blockmap = struct.unpack_from('<I', h, 52)[0]
        self._load_dir()

    def _blk(self, i):
        self.f.seek(i * self.bs)
        return self.f.read(self.bs)

    def _load_dir(self):
        bs = self.bs
        nblocks = (self.ndirbytes + bs - 1) // bs
        idxtxt = self._blk(self.blockmap)
        dirblocks = struct.unpack_from('<%dI' % nblocks, idxtxt, 0)
        d = b''.join(self._blk(b) for b in dirblocks)[:self.ndirbytes]
        pos = 0
        nstreams = struct.unpack_from('<I', d, 0)[0]
        pos = 4
        sizes = struct.unpack_from('<%dI' % nstreams, d, pos)
        pos += 4 * nstreams
        self.streams = []
        for s in sizes:
            nb = (s + bs - 1) // bs
            blks = struct.unpack_from('<%dI' % nb, d, pos)
            pos += 4 * nb
            self.streams.append((s, blks))

    def stream(self, i):
        s, blks = self.streams[i]
        data = b''.join(self._blk(b) for b in blks)
        return data[:s]


def load_pubs(path):
    m = MSF(path)
    dbi = m.stream(3)
    symrec = struct.unpack_from('<H', dbi, 22)[0]
    print('dbi age', struct.unpack_from('<I', dbi, 8)[0], 'gsi', struct.unpack_from('<i', dbi, 12)[0],
          'psi', struct.unpack_from('<H', dbi, 18)[0], 'symrec', symrec)
    sr = m.stream(symrec)
    pos = 0
    pubs = {}
    n = 0
    L = len(sr)
    while pos + 4 <= L:
        rl, kind = struct.unpack_from('<HH', sr, pos)
        if rl < 2:
            break
        if kind == 0x110E:
            flags, off, seg = struct.unpack_from('<IIH', sr, pos + 4)
            nm = sr[pos + 14:pos + rl + 4].split(b'\0')[0].decode('latin1')
            pubs[nm] = (seg, off)
            n += 1
        pos += 2 + rl
    return m, pubs, n


if __name__ == '__main__':
    m, pubs, n = load_pubs(sys.argv[1])
    print('pubs', n)
    for k in ('PsInitialSystemProcess', 'PsActiveProcessHead', 'PsLoadedModuleList',
              'PsActiveProcessHead', 'KiSystemProcess'):
        print(k, pubs.get(k))
    for k, v in list(pubs.items())[:5]:
        print(' ', k, v)
