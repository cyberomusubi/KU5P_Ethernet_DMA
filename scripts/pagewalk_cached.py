#!/usr/bin/env python3
"""pagewalk_cached.py -- cache-enabled x86-64 page walk over DMA.

採用根拠（2026-12-26）:
  - 本エンジンは 1024B までのリードが長さに依らず 1 コマンド 64µs 固定
    (§34.1)。よって 8B エントリを都度読むのは損で、テーブルは 1024B
    (128 エントリ) 単位で読んで全部キャッシュするのが正しい。
  - DMA リードは 16B 境界に切り下げられる (§34.1)。チャンクは常に
    1024 整列で読むので丸めの影響を受けない。
  - 非 present でも Transition(bit11) が立っていれば RAM 常駐 (standby/
    modified) なので PFN で読める。真の paged-out だけ諦める。
    ※ Transition は「葉」の合図ではない: _resolvable を広げるだけで、
      葉/降下/ラージページの判定は従来どおり level+PS で行う
      （上位 Transition は次段テーブルが standby の意味なので降下する）。
  - KPTI の UserDirectoryTableBase は不要: kernel の DirectoryTableBase
    はユーザ空間も張る（notepad CR3 で 0xB7BA0FF6C0 が引けた実測が証拠）。
    DTB は読むときに & 0xFFF でマスクする。

使い方:
    import dmasearch_pc as S, pagewalk_cached as C
    f = S.Fast()
    pw = C.PageWalk(lambda pa, n: f.read(pa, n))
    tr = []
    pa, sz = pw.walk(0x128C1E9000, 0xB7BA0FF6C0, trace=tr)
    data = pw.read_va(0x128C1E9000, 0xB7BA0FF6C0, 24)
    print(pw.cmds, pw.hits)
"""


class PageWalk:
    PRESENT = 1 << 0
    PS = 1 << 7           # large page (PDPTE=1GiB / PDE=2MiB)
    PROTOTYPE = 1 << 10
    TRANSITION = 1 << 11
    PFN = 0x000FFFFFFFFFF000     # [51:12]
    PFN_1G = 0x000FFFFFC0000000  # [51:30]
    PFN_2M = 0x000FFFFFFFE00000  # [51:21]
    CH = 1024                    # chunk = 1 command (64us) == cost of 8B read

    def __init__(self, readfn):
        self.readfn = readfn     # readfn(pa, length) -> (status:int, data:bytes)
        self.tcache = {}         # table-chunk cache: base_pa -> bytes(1024)
        self.cmds = 0            # 発行コマンド数
        self.hits = 0            # キャッシュヒット数

    def clear(self):
        """スナップショット境界で必ず呼ぶ（ページテーブルは変わる）。"""
        self.tcache.clear()

    # --- low level -------------------------------------------------------
    def _chunk(self, base):
        b = self.tcache.get(base)
        if b is None:
            st, d = self.readfn(base, self.CH)
            if st != 0 or d is None or len(d) < self.CH:
                raise IOError('table read PA 0x%x status=%s len=%d'
                              % (base, st, 0 if d is None else len(d)))
            b = bytes(d[:self.CH])
            self.tcache[base] = b
            self.cmds += 1
        else:
            self.hits += 1
        return b

    def _q(self, pa):
        base = pa & ~(self.CH - 1)
        off = pa - base
        return int.from_bytes(self._chunk(base)[off:off + 8], 'little')

    def _data(self, pa, n):
        out = bytearray()
        while n:
            take = min(n, self.CH - (pa & (self.CH - 1)))
            st, d = self.readfn(pa, take)
            if st != 0 or d is None:
                raise IOError('data read PA 0x%x status=%s' % (pa, st))
            out += d[:take]
            pa += take
            n -= take
            self.cmds += 1
        return bytes(out)

    @classmethod
    def _resolvable(cls, e):
        if e & cls.PRESENT:
            return True
        return bool(e & cls.TRANSITION) and not (e & cls.PROTOTYPE)

    # --- walk ------------------------------------------------------------
    def walk(self, dtb, va, trace=None):
        """va -> (pa, page_size) か (None, reason)。trace に各段を積む。"""
        dtb &= self.PFN
        idx = ((va >> 39) & 0x1FF, (va >> 30) & 0x1FF,
               (va >> 21) & 0x1FF, (va >> 12) & 0x1FF)
        tbl = dtb
        for lvl, (name, i) in enumerate(zip(('PML4', 'PDPT', 'PD', 'PT'), idx)):
            epa = tbl + i * 8
            try:
                e = self._q(epa)
            except IOError as ex:
                return (None, 'read fail: %s' % ex)
            if trace is not None:
                trace.append((name, epa, i, e, e & self.PFN))
            if not self._resolvable(e):
                return (None, '%sE not resolvable (0x%x)' % (name, e))
            if lvl == 1 and (e & self.PS):
                return ((e & self.PFN_1G) + (va & 0x3FFFFFFF), 1 << 30)
            if lvl == 2 and (e & self.PS):
                return ((e & self.PFN_2M) + (va & 0x1FFFFF), 1 << 21)
            tbl = e & self.PFN
        return (tbl + (va & 0xFFF), 0x1000)

    def read_va(self, dtb, va, n):
        """DTB 空間の va から n バイト。ページ跨ぎは再 walk（上位は cache）。"""
        out = bytearray()
        while n:
            pa, info = self.walk(dtb, va)
            if pa is None:
                raise IOError('VA 0x%x unresolved: %s' % (va, info))
            take = min(info - (va & (info - 1)), n)
            out += self._data(pa, take)
            va += take
            n -= take
        return bytes(out)


if __name__ == '__main__':
    import sys
    import time
    import dmasearch_pc as S

    f = S.Fast()

    def rf(pa, n):
        return f.read(pa, n)

    pw = PageWalk(rf)
    dtb = int(sys.argv[1], 0) if len(sys.argv) > 1 else 0x128C1E9000
    va = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0xB7BA0FF6C0
    tr = []
    t0 = time.perf_counter()
    pa, sz = pw.walk(dtb, va, trace=tr)
    for name, epa, i, e, nxt in tr:
        print('%s[%d] @0x%x  entry=0x%016x -> 0x%x' % (name, i, epa, e, nxt))
    print('PA = %s  (%dK page)  cmds=%d  %.3f ms'
          % (hex(pa) if pa else None, sz >> 10 if pa else 0, pw.cmds,
             (time.perf_counter() - t0) * 1000))
    if pa:
        d = pw.read_va(dtb, va, 24)
        print('DATA: %r' % d.decode('utf-16-le', 'replace'))
        print('cmds=%d hits=%d' % (pw.cmds, pw.hits))
        # cache 効果: 同一 1GB/2MB 内の連続 VA を 64 本 walk
        pw.clear()
        c0 = pw.cmds
        h0 = pw.hits
        hh = 0
        for i in range(64):
            r = pw.walk(dtb, (va & ~0x1FFFFF) + i * 0x1000)
            hh += 1 if r[0] else 0
        print('64 walks in 2MB: cmds=%d hits=%d resolved=%d'
              % (pw.cmds - c0, pw.hits - h0, hh))
    f.close()
