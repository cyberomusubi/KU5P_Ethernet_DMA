#!/usr/bin/env python3
"""pagewalk_pc.py -- DMA ページウォーカ (x86-64 4段, PS ビット対応) と PML4 探索。
使い方:
  python pagewalk_pc.py walk <pml4_pa> <va>
  python pagewalk_pc.py hunt <lo> <hi> [va]
"""
import sys
import time

sys.path.insert(0, '.')
import dmasearch_pc as S

KUSER_VA = 0x7FFE0030          # NtSystemRoot = "C:\\Windows" (UTF-16LE)
KUSER_EXP = 'C:\\WINDOWS'.encode('utf-16-le')


def xlate(f, pa, idx, n=8):
    """8B エントリを読む。DMA エンジンはアドレスを 16B 境界に丸めるため、
    16B アラインして読み、オフセット 0/8 で切り出す。"""
    a = pa + idx * 8
    base = a & ~0xF
    off = a & 0xF
    st, d = f.read(base, 16)
    if st != 0:
        return None
    return int.from_bytes(d[off:off + n], 'little')


def walk(f, pml4, va, verbose=False):
    """VA -> PA (walk 4 levels, PS 1GB/2MB short-circuit). returns (pa, page_size) or None"""
    idx = [(va >> 39) & 0x1FF, (va >> 30) & 0x1FF, (va >> 21) & 0x1FF, (va >> 12) & 0x1FF]
    names = ['PML4', 'PDPT', 'PD  ', 'PT  ']
    pa = pml4
    for lv in range(4):
        e = xlate(f, pa, idx[lv])
        if e is None or not (e & 1):
            if verbose:
                print('  %s[%d]: not present (%s)' % (names[lv], idx[lv], hex(e) if e else None))
            return None
        a = e & 0x000FFFFFFFFFF000
        if verbose:
            print('  %s[%d] @%#x  entry=%#018x  -> next=%#x' % (names[lv], idx[lv], pa + idx[lv] * 8, e, a))
        if (lv == 1 or lv == 2) and (e & 0x80):       # PS: 1GB / 2MB page
            size = 1 << (30 if lv == 1 else 21)
            return (a + (va & (size - 1)), size)
        pa = a
    return (pa + (va & 0xFFF), 0x1000)


def page_of(f, pa):
    out = b''
    base = pa & ~0xFFF
    for i in range(0, 4096, 1024):
        st, d = f.read(base + i, 1024)
        if st != 0:
            return None
        out += d
    return out


def entry0_present(f, pa):
    """1 回の 64B リード: PML4[0] (KUSER_SHARED_DATA を含む 512GB) が present か。"""
    st, d = f.read(pa, 16)
    if st != 0:
        return False
    v = int.from_bytes(d[:8], 'little')
    if not (v & 1):
        return False
    a = v & 0x000FFFFFFFFFF000
    return a < 0x4000000000 and (a & 0xFFF) == 0


def hunt(f, lo, hi, va=KUSER_VA, exp=KUSER_EXP):
    t0 = time.perf_counter()
    a = lo & ~0xFFF
    cand = []
    n = 0
    while a < hi:
        if entry0_present(f, a):
            r = walk(f, a, va)
            ok = None
            if r:
                pg = page_of(f, r[0])
                off = r[0] & 0xFFF
                ok = (pg is not None and pg[off:off + len(exp)] == exp)
            if ok:
                cand.append(a)
                print('*** PML4 FOUND %#x  (KUSER walk -> %#x OK)' % (a, r[0]))
            elif r:
                print('cand %#x walk=%#x match=False' % (a, r[0]))
            sys.stdout.flush()
        a += 0x1000
        n += 1
        if n % 16384 == 0:
            print('... %#x  %.0f MB  %.1f MB/s  cand=%d' % (a, (a - lo) / 1048576.0,
                  (a - lo) / (time.perf_counter() - t0) / 1048576.0, len(cand)))
            sys.stdout.flush()
    print('hunt done %.0fs cand=%d' % (time.perf_counter() - t0, len(cand)))
    return cand



def hunt_fast(f, lo, hi, depth=8):
    """1MiB 窓ごとに 8 並列でページ先頭 16B を読み、entry0 present のみ walk 検証。"""
    import collections
    t0 = time.perf_counter()
    found = []
    a = lo & ~0xFFF
    win_path = 0
    while a < hi:
        wb = a & ~(S.WIN - 1)
        wend = min(hi, wb + S.WIN)
        if not f.setwin(wb):
            print('setwin fail', hex(wb))
            break
        pages = list(range(a, wend, 0x1000))
        pend = collections.deque()
        si = 0

        def issue(pa):
            addr = S.AXI_BASE + (pa & (S.WIN - 1))
            f.send(0x01, addr, 16)
            pend.append((pa, addr))

        while si < min(len(pages), depth):
            issue(pages[si])
            si += 1
        while pend:
            pa, addr = pend.popleft()
            r = f.await_resp(addr)
            if si < len(pages):
                issue(pages[si])
                si += 1
            if not r or r['status'] != 0:
                continue
            v = int.from_bytes(r['data'][:8], 'little')
            if not (v & 1):
                continue
            aa = v & 0x000FFFFFFFFFF000
            if aa >= 0x4000000000 or (aa & 0xFFF):
                continue
            res = walk(f, pa, KUSER_VA)
            ok = False
            if res:
                pg = page_of(f, res[0])
                off = res[0] & 0xFFF
                ok = pg is not None and pg[off:off + len(KUSER_EXP)] == KUSER_EXP
            if ok:
                found.append(pa)
                print('*** PML4 FOUND %#x  (walk KUSER -> %#x text OK)' % (pa, res[0]))
                sys.stdout.flush()
        a = wend
        win_path += 1
        if win_path % 128 == 0:
            el = time.perf_counter() - t0
            print('... %#x  %.1f GB  %.1f MB/s  found=%d' % (a, (a - lo) / 2 ** 30,
                  (a - lo) / el / 1048576.0, len(found)))
            sys.stdout.flush()
    print('hunt_fast done %.0fs found=%s' % (time.perf_counter() - t0, [hex(x) for x in found]))
    return found

if __name__ == '__main__':
    f = S.Fast()
    cmd = sys.argv[1]
    if cmd == 'walk':
        pml4 = int(sys.argv[2], 0)
        va = int(sys.argv[3], 0)
        t0 = time.perf_counter()
        r = walk(f, pml4, va, verbose=True)
        print('=> PA %s  (%.2f ms)' % (hex(r[0]) if r else None, (time.perf_counter() - t0) * 1000))
        if r:
            pg = page_of(f, r[0])
            off = r[0] & 0xFFF
            print('bytes:', pg[off:off + 64].hex())
            print('ascii:', pg[off:off + 64])
    elif cmd == 'hunt2':
        hunt_fast(f, int(sys.argv[2], 0), int(sys.argv[3], 0))
    elif cmd == 'hunt':
        hunt(f, int(sys.argv[2], 0), int(sys.argv[3], 0),
             int(sys.argv[4], 0) if len(sys.argv) > 4 else KUSER_VA)
    f.close()

