"""KU5P fixed Ethernet diagnostic. Default is open-only, never promiscuous."""
import argparse
import ctypes as c
import os
from pathlib import Path
import subprocess
import time

# Npcap device name of the NIC wired to the KU5P board. It is machine-specific, so the
# defaults are placeholders: override with the KU5P_NPF_DEV / KU5P_IF_MAC environment
# variables, or edit these two lines. Run this file with --list (or pcap_findalldevs)
# to find your device name and MAC.
PLACEHOLDER_GUID = '{00000000-0000-0000-0000-000000000000}'
GUID = os.environ.get('KU5P_NPF_GUID', PLACEHOLDER_GUID)
PC = bytes.fromhex(os.environ.get('KU5P_IF_MAC', '020000000001'))
BOARD = bytes.fromhex('001122334455')
HEADER = bytes.fromhex('cafe cafe 11 0000000000 40')
REQ = (BOARD + PC + HEADER).ljust(60, b'\0')
RESP = PC + BOARD + HEADER + bytes(range(64))
assert len(RESP) == 87


def devname():
    """Return the Npcap device name for the board NIC; fail clearly while unset."""
    if GUID == PLACEHOLDER_GUID:
        raise SystemExit(
            'KU5P_NPF_GUID is not set. Run "python scripts/packet_pc.py --list", then set'
            ' KU5P_NPF_GUID={...} and KU5P_IF_MAC=<12 hex digits> to the NIC wired to the board.')
    return '\\Device\\NPF_' + GUID


class Header(c.Structure):
    _fields_ = [('sec', c.c_long), ('usec', c.c_long),
                ('caplen', c.c_uint), ('size', c.c_uint)]


class Filter(c.Structure):
    _fields_ = [('length', c.c_uint), ('insns', c.c_void_p)]


def api():
    path = Path(os.environ['WINDIR']) / 'System32' / 'Npcap'
    with os.add_dll_directory(str(path)):
        dll = c.CDLL(str(path / 'wpcap.dll'))
    ptr, string, num = c.c_void_p, c.c_char_p, c.c_int
    for name, ret, args in (
        ('open_live', ptr, (string, num, num, num, string)),
        ('datalink', num, (ptr,)), ('close', None, (ptr,)),
        ('geterr', string, (ptr,)), ('setnonblock', num, (ptr, num, string)),
        ('setmintocopy', num, (ptr, num)),
        ('compile', num, (ptr, ptr, string, num, c.c_uint)),
        ('setfilter', num, (ptr, ptr)), ('freecode', None, (ptr,)),
        ('next_ex', num, (ptr, ptr, ptr)), ('sendpacket', num, (ptr, string, num)),
        ('stats', num, (ptr, ptr)),
    ):
        func = getattr(dll, 'pcap_' + name)
        func.restype, func.argtypes = ret, args
    return dll


def run(dll, handle, seconds, interval):
    def check(rc):
        if rc < 0:
            raise RuntimeError(dll.pcap_geterr(handle))
        return rc

    if dll.pcap_datalink(handle) != 1:
        raise RuntimeError('not Ethernet')
    filt = Filter()
    check(dll.pcap_compile(handle, c.byref(filt),
                           b'ether proto 0xcafe and (ether src 00:11:22:33:44:55 or '
                           b'ether dst 00:11:22:33:44:55)', 1, 0xffffffff))
    try:
        check(dll.pcap_setfilter(handle, c.byref(filt)))
    finally:
        dll.pcap_freecode(c.byref(filt))
    check(dll.pcap_setmintocopy(handle, 0))
    check(dll.pcap_setnonblock(handle, 1, c.create_string_buffer(256)))
    print('OPEN', GUID, REQ.hex(), RESP.hex(), flush=True)
    if not seconds:
        return
    hdr, data = c.POINTER(Header)(), c.c_void_p()
    hp, dp = c.byref(hdr), c.byref(data)
    stats = (c.c_uint * 16)()
    counts = dict(send=0, tx=0, rx=0, bad=0)
    clock = time.perf_counter_ns
    with open('packets.csv', 'x', encoding='ascii', buffering=1) as log:
        log.write('host_ns,pcap_us,event,wire_bytes,hex\n')
        start = due = clock()
        stop = start + seconds * 10**9
        while (now := clock()) < stop + 100_000_000:
            if due <= now < stop:
                check(dll.pcap_sendpacket(handle, REQ, len(REQ)))
                counts['send'] += 1
                log.write(f'{time.time_ns()},,send,60,{REQ.hex()}\n')
                due = now + interval * 1000
            if check(dll.pcap_next_ex(handle, hp, dp)):
                h = hdr.contents
                buf = c.string_at(data, h.caplen)
                event = 'tx' if buf == REQ else 'rx' if buf == RESP else 'bad'
                if h.caplen != h.size:
                    event = 'bad'
                counts[event] += 1
                stamp = h.sec * 1000000 + h.usec
                log.write(f'{time.time_ns()},{stamp},{event},{h.size},{buf.hex()}\n')
        check(dll.pcap_stats(handle, c.byref(stats)))
        print(counts, 'recv/drop/ifdrop', stats[:3], flush=True)
        if not counts['rx'] or counts['bad'] or stats[1]:
            raise RuntimeError('missing or malformed reply, or capture drops')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--seconds', type=int, default=0)
    parser.add_argument('--interval-us', type=int, default=400)
    parser.add_argument('--list', action='store_true',
                        help='list physical NICs with their Npcap GUID, MAC, speed and status')
    opt = parser.parse_args()
    if opt.list:
        subprocess.run(['powershell.exe', '-NoProfile', '-Command',
                        "Get-NetAdapter -Physical | Select-Object Name,InterfaceGuid,MacAddress,"
                        "LinkSpeed,Status | Format-Table -AutoSize"])
        raise SystemExit(0)
    if not 0 <= opt.seconds <= 600 or not 300 <= opt.interval_us <= 100000:
        parser.error('seconds 0..600, interval 300..100000 us')
    mac = '-'.join('%02X' % b for b in PC)
    cmd = ("$a=Get-NetAdapter -Physical | Where-Object InterfaceGuid -eq '" + GUID +
           "'; if ($a.Status -ne 'Up' -or $a.MacAddress -ne '" + mac + "' "
           "-or $a.LinkSpeed -ne '1 Gbps') { exit 1 }")
    subprocess.run(['powershell.exe', '-NoProfile', '-Command', cmd], check=True)
    lib = api()
    err = c.create_string_buffer(256)
    dev = lib.pcap_open_live(devname().encode(), 2048, 0, 1, err)
    if not dev:
        raise RuntimeError(err.value)
    try:
        run(lib, dev, opt.seconds, opt.interval_us)
    finally:
        lib.pcap_close(dev)
