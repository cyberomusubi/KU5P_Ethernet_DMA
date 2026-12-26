import sys
sys.path.insert(0, '.')
import dmasearch_pc as S
import pagewalk_pc as P

DTB = 0x1AE000
KBASE_VA = 0xFFFFF801E6200000


def fread(f, pa, n):
    """Read n bytes from pa, compensating for the 16B alignment rounding of DMA reads"""
    out = bytearray()
    pos = pa
    rem = n
    while rem > 0:
        base = pos & ~0xF
        off = pos & 0xF
        ln = min(rem + off, 1024)
        st, d = f.read(base, ln)
        if st != 0:
            return None
        out += d[off:off + min(rem, ln - off)]
        got = min(rem, ln - off)
        pos += got
        rem -= got
    return bytes(out)


def read_va(f, dtb, va, n, dtb_cache=None):
    """read n bytes from VA via DTB; returns bytes or None"""
    out = bytearray()
    cur = va
    while len(out) < n:
        r = P.walk(f, dtb, cur)
        if not r:
            return None
        pa_end = r[0] | 0xFFF
        m = min(pa_end + 1 - r[0], n - len(out))
        got = fread(f, r[0], m)
        if got is None:
            return None
        out += got
        cur += m
    return bytes(out[:n])


if __name__ == '__main__':
    f = S.Fast()
    h = read_va(f, DTB, KBASE_VA, 0x1000)
    print('hdr len', None if h is None else len(h))
    if h:
        import struct
        print('mz', h[:2], 'lfanew', hex(struct.unpack_from('<I', h, 0x3c)[0]))
        lf = struct.unpack_from('<I', h, 0x3c)[0]
        print('pe sig', h[lf:lf+4])
        nsec = struct.unpack_from('<H', h, lf+6)[0]
        optsz = struct.unpack_from('<H', h, lf+20)[0]
        opt = lf+24
        magic = struct.unpack_from('<H', h, opt)[0]
        print('magic', hex(magic), 'nsec', nsec, 'optsz', optsz)
        so = opt+56  # SizeOfImage for PE32+
        sizeimg = struct.unpack_from('<I', h, so)[0]
        print('SizeOfImage', hex(sizeimg), '(%d MB)' % (sizeimg//1048576))
        secoff = opt + optsz
        secs = []
        for i in range(nsec):
            o = secoff + i*40
            nm = h[o:o+8].rstrip(b'\0').decode('latin1')
            vsz, va, rsz, rptr = struct.unpack_from('<IIII', h, o+8)
            secs.append((nm, va, vsz, rptr, rsz))
            print('  %-8s va=%#x vsz=%#x rptr=%#x rsz=%#x' % (nm, va, vsz, rptr, rsz))
        # debug dir: for PE32+, data dir index 6 at opt+112+6*8
        ddoff = opt + 112 + 6*8
        dd_rva, dd_sz = struct.unpack_from('<II', h, ddoff)
        print('debug dir rva', hex(dd_rva), 'sz', dd_sz)
    f.close()
