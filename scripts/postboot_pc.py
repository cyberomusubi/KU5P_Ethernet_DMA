#!/usr/bin/env python3
"""postboot_pc.py -- verification after flashing and rebooting.

Order:
  1. wait for the Ethernet control path to come back (up to 90 s until regr 0x000 returns status=0)
  2. read PCIe Command/Status (AXI-Lite 0x004). Check that BME(bit2) and MSE(bit1) are
     set by the BIOS (expected: Command = 0x0006 or 0x0007)
  3. program the AXI Bridge AXI->PCIe address translation registers to 0
     (measured: 0x208 = AXIBAR2PCIBAR_0U / 0x20C = AXIBAR2PCIBAR_0L are the effective ones.
      0x20C is 1MB granular; 0xEE0/0xEE4 do not retain writes on this build)
  4. DMA READ physical 0x0 (start of the BDA) and 0x400 (BDA), and compare against known
     host values such as the 640KB word at 0x413
  5. also fetch the ACPI/RSMB firmware tables on the host side and, when the physical
     address is known, compare the contents via DMA READ
"""
import ctypes as c
import sys
import time

import dma_pc as D


def alive(wait_s=90):
    t0 = time.time()
    while time.time() - t0 < wait_s:
        r = D.regr(0x000, 0.5)
        if r and r[0] == 0:
            return r[1]
        time.sleep(2)
    return None


def fw(provider):
    """Fetch a firmware table ('ACPI' / 'RSMB' / 'FIRM').

    The provider signature is a DWORD passed as 4 ASCII chars
    ('ACPI' = 0x41435049), so pack it big-endian. Passing it little-endian
    always returns 0 bytes (an old bug).
    """
    k32 = c.windll.kernel32
    k32.GetSystemFirmwareTable.restype = c.c_uint
    k32.GetSystemFirmwareTable.argtypes = [c.c_uint, c.c_uint, c.c_void_p, c.c_uint]
    prov = int.from_bytes(provider.encode(), 'big')
    n = k32.GetSystemFirmwareTable(prov, 0, None, 0)
    if not n:
        return b''
    buf = c.create_string_buffer(n)
    k32.GetSystemFirmwareTable(prov, 0, buf, n)
    return buf.raw[:n]


def main():
    idv = alive(90)
    if idv is None:
        print('LINK: no response from FPGA (Ethernet dead or not configured)')
        return 1
    print(f'LINK OK: regr 0x000 = {idv:#010x}')
    v = D.regr(0x004, 0.5)
    cmd = v[1] & 0xFFFF
    sts = (v[1] >> 16) & 0xFFFF
    print(f'0x004 = {v[1]:#010x}  Command={cmd:#06x} Status={sts:#06x}')
    print(f'  BOE(bit0)={cmd & 1} MSE(bit1)={(cmd >> 1) & 1} BME(bit2)={(cmd >> 2) & 1}')
    if not (cmd & 4):
        print('BME is NOT set -> host-side enumeration did not happen')

    print('--- AXI->PCIe BAR mapping setup')
    for a, nm in ((0x20C, 'AXIBAR2PCIBAR_0L'), (0x208, 'AXIBAR2PCIBAR_0U'),
                  (0xEE4, 'unused_0xEE4'), (0xEE0, 'unused_0xEE0')):
        w = D.regw(a, 0)
        r = D.regr(a, 0.5)
        print(f'  {nm} @{a:#05x}: write_status={w[-1]["status"] if w else None} '
              f'readback={r}')

    print('--- DMA READ tests')
    for addr, ln, label in ((0x76000000, 64, 'phys 0x000'),
                            (0x76000400, 256, 'phys 0x400 (BDA)'),
                            (0x76001000, 64, 'phys 0x1000')):
        r = D.memread(addr, ln, 1.5)
        if not r:
            print(f'  {label}: NO RESPONSE')
            continue
        st, data = r
        print(f'  {label}: status={st} len={len(data)} data={data[:48].hex()}')
        if st == 0 and label.startswith('phys 0x400'):
            base = int.from_bytes(data[0x13:0x15], 'little') if len(data) > 0x15 else None
            print(f'    BDA[0x413] (base memory KB) = {base} (expected 640; 0 means UEFI does not use the BDA)')

    print('--- firmware tables (host side)')
    acpi = fw('ACPI')
    rsmb = fw('RSMB')
    print(f'  ACPI {len(acpi)}B sig={acpi[:4]!r}')
    print(f'  RSMB {len(rsmb)}B head={rsmb[:8].hex()}')
    if len(rsmb) > 0x10:
        # GetSystemFirmwareTable('RSMB') returns the raw SMBIOS structure table
        # (not an entry point). It starts with version[0], ver[1], length, ...
        print(f'    SMBIOS raw: ver={rsmb[0]}.{rsmb[1]} tlen={int.from_bytes(rsmb[2:4], "little")} head={rsmb[:16].hex()}')
        import re as _re
        strs = _re.findall(rb'[ -~]{6,}', rsmb)
        for s in strs[:12]:
            print('    ', s[:72].decode('ascii', 'replace'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
