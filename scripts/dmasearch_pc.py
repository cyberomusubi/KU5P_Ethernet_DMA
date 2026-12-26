#!/usr/bin/env python3
"""dmasearch_pc.py -- fast DMA READ scan client (Npcap nonblock + pipelining).
Usage:
  python dmasearch_pc.py bench <phys> [n]
  python dmasearch_pc.py scan <lo> <hi> <utf16|ascii> <text> [depth]
  python dmasearch_pc.py small <utf16|ascii> <text>     # only the small SAFE_RANGES window
"""
import collections
import ctypes as c
import sys
import time

from packet_pc import GUID, api, Header
import dma_pc as D

AXI_BASE = 0x76000000
WIN = 0x100000
MAX_LEN = 1024
REG_HI = 0x208
REG_LO = 0x20C
DEPTH = 8


class Fast:
    def __init__(self, snaplen=2048):
        self.lib = api()
        err = c.create_string_buffer(256)
        self.dev = self.lib.pcap_open_live(('\\Device\\NPF_' + GUID).encode(), snaplen, 0, 1, err)
        if not self.dev:
            raise RuntimeError(err.value)
        try:
            c.windll.winmm.timeBeginPeriod(1)
        except Exception:
            pass
        self.lib.pcap_setnonblock.argtypes = [c.c_void_p, c.c_int, c.c_char_p]
        self.lib.pcap_setnonblock.restype = c.c_int
        self.lib.pcap_setnonblock(self.dev, 1, err)
        self.hdr = c.POINTER(Header)()
        self.dat = c.c_void_p()
        self.rxbuf = {}
        self.junk = 0
        self.win = None

    def close(self):
        self.lib.pcap_close(self.dev)

    def send(self, op, addr, length=MAX_LEN, wdata=b''):
        fr = D.build(op, addr, length, wdata)
        if self.lib.pcap_sendpacket(self.dev, fr, len(fr)) != 0:
            raise RuntimeError('send failed')

    def _poll(self):
        while True:
            if self.lib.pcap_next_ex(self.dev, c.byref(self.hdr), c.byref(self.dat)) > 0:
                raw = c.string_at(self.dat, self.hdr.contents.caplen)[14:]
                if len(raw) >= 26 and raw[0:2] == b'\xca\xfe' and raw[2] in (0x11, 0x12, 0x13, 0x14):
                    return D.decode(raw)
            else:
                return None

    def await_resp(self, addr, timeout=0.5):
        r = self.rxbuf.pop(addr, None)
        if r is not None:
            return r
        deadline = time.perf_counter() + timeout
        while time.perf_counter() < deadline:
            r = self._poll()
            if r is None:
                continue
            if r['addr'] == addr:
                return r
            if len(self.rxbuf) > 64:
                self.rxbuf.clear()
            self.rxbuf[r['addr']] = r
        return None

    def sync_cmd(self, op, addr, length=16, wdata=b''):
        self.send(op, addr, length, wdata)
        return self.await_resp(addr)

    def setwin(self, base):
        base &= ~(WIN - 1)
        if self.win == base:
            return True
        r1 = self.sync_cmd(0x03, REG_HI, 16, (base >> 32).to_bytes(4, 'little'))
        r2 = self.sync_cmd(0x03, REG_LO, 16, (base & 0xFFFFFFFF).to_bytes(4, 'little'))
        if (r1 and r1['status'] == 0) and (r2 and r2['status'] == 0):
            self.win = base
            return True
        return False

    def read(self, phys, n=MAX_LEN, timeout=0.5):
        self.setwin(phys)
        off = phys & (WIN - 1)
        r = self.sync_cmd(0x01, AXI_BASE + off, n)
        if not r:
            return None, b''
        return r['status'], r['data'][:n]


def bench(phys, n=64):
    c0 = Fast()
    t0 = time.perf_counter()
    tot = 0
    for i in range(n):
        st, d = c0.read(phys + i * MAX_LEN)
        if st != 0:
            print('status', st, 'at', hex(phys + i * MAX_LEN))
            break
        tot += len(d)
    dt = time.perf_counter() - t0
    c0.close()
    print('%d chunks, %d bytes in %.2fs -> %.1f ms/chunk, %.0f KB/s'
          % (n, tot, dt, dt / n * 1000, tot / dt / 1024))


def scan(lo, hi, kind, text, depth=DEPTH):
    needle = text.encode('utf-16-le') if kind == 'utf16' else text.encode()
    f = Fast()
    hits = []
    errs = 0
    t0 = time.perf_counter()
    a = lo
    tail = b''
    done_bytes = 0
    while a < hi:
        wb = a & ~(WIN - 1)
        wend = min(hi, wb + WIN)
        if not f.setwin(wb):
            print('setwin failed at', hex(wb))
            break
        n = (wend - a + MAX_LEN - 1) // MAX_LEN
        pend = collections.deque()
        si = 0

        def issue(i):
            addr = AXI_BASE + (a + i * MAX_LEN - wb)
            f.send(0x01, addr, MAX_LEN)
            pend.append((i, addr))

        while si < min(n, depth):
            issue(si)
            si += 1
        while pend:
            i, addr = pend.popleft()
            r = f.await_resp(addr)
            if r is None or r['status'] != 0:
                errs += 1
                r = None
                for _ in range(3):
                    rr = f.sync_cmd(0x01, addr, MAX_LEN)
                    if rr and rr['status'] == 0:
                        r = rr
                        break
            if si < n:
                issue(si)
                si += 1
            if r is None:
                tail = b''
                continue
            d = r['data'][:MAX_LEN]
            buf = tail + d
            j = buf.find(needle)
            while j >= 0:
                p = a + i * MAX_LEN - len(tail) + j
                hits.append(p)
                print('HIT phys=%#x %r' % (p, buf[max(0, j - 32):j + len(needle) + 48]))
                sys.stdout.flush()
                j = buf.find(needle, j + 1)
            tail = d[-64:]
            done_bytes += MAX_LEN
            if i == n - 1:
                el = time.perf_counter() - t0
                print('... win %#x cum %.0f MB %.1f MB/s errs=%d'
                      % (wend, (a + MAX_LEN - lo) / 1048576.0,
                         done_bytes / max(el, 1e-9) / 1048576.0, errs))
                sys.stdout.flush()
        a = wend
    f.close()
    print('done %#x..%#x positions=%s hits=%d errs=%d %.0fs'
          % (lo, a, [hex(p) for p in hits], len(hits), errs, time.perf_counter() - t0))
    return hits


if __name__ == '__main__':
    if sys.argv[1] == 'bench':
        bench(int(sys.argv[2], 0), int(sys.argv[3]) if len(sys.argv) > 3 else 64)
    elif sys.argv[1] == 'scan':
        scan(int(sys.argv[2], 0), int(sys.argv[3], 0), sys.argv[4], sys.argv[5],
             int(sys.argv[6]) if len(sys.argv) > 6 else DEPTH)
