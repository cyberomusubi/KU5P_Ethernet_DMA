#!/usr/bin/env python3
"""postboot_pc.py -- flash 書込み後の再起動検証。

順序:
 1. Ethernet 制御パス復帰待ち (regr 0x000 status=0 が返るまで最大 90 秒)
 2. PCIe Command/Status (AXI-Lite 0x004) を読む。BME(bit2) と MSE(bit1) が
    BIOS により立っているか確認 (期待: Command = 0x0006 または 0x0007)
 3. AXI Bridge の AXI→PCIe アドレス変換レジスタを 0 に設定
    (実測で有効なのは 0x208 = AXIBAR2PCIBAR_0U / 0x20C = AXIBAR2PCIBAR_0L。
     0x20C は 1MB 粒度。0xEE0/0xEE4 はこのビルドでは書込み非保持)
 4. DMA READ を物理 0x0 (BDA 先頭) と 0x400 (BDA) で実施し、
    0x413 の 640KB ワードなどでホスト側の既知値と照合
 5. 併せて ACPI/RSMB ファームウェアテーブルをホスト側で取得し、
    物理アドレスが分かれば DMA READ で内容一致を比較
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
    """ファームウェアテーブルを取得する ('ACPI' / 'RSMB' / 'FIRM')。

    provider シグネチャは DWORD を ASCII 4 文字として渡す
    ('ACPI' = 0x41435049) ので big-endian で詰める。little で渡すと
    常に 0 バイトが返る (以前のバグ)。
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
            print(f'    BDA[0x413] (base memory KB) = {base} (expected 640; 0 は UEFI で BDA が使われない場合)')

    print('--- firmware tables (host side)')
    acpi = fw('ACPI')
    rsmb = fw('RSMB')
    print(f'  ACPI {len(acpi)}B sig={acpi[:4]!r}')
    print(f'  RSMB {len(rsmb)}B head={rsmb[:8].hex()}')
    if len(rsmb) > 0x10:
        # GetSystemFirmwareTable('RSMB') は生の SMBIOS 構築テーブルを返す
        # (エントリポイントではない)。先頭は version[0], ver[1], length 等。
        print(f'    SMBIOS raw: ver={rsmb[0]}.{rsmb[1]} tlen={int.from_bytes(rsmb[2:4], "little")} head={rsmb[:16].hex()}')
        import re as _re
        strs = _re.findall(rb'[ -~]{6,}', rsmb)
        for s in strs[:12]:
            print('    ', s[:72].decode('ascii', 'replace'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
