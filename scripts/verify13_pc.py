#!/usr/bin/env python3
"""verify13_pc.py -- build13 (EHCI HCRESET) の判定用スナップショット。

出力:
  - PnP 状態 (VEN_10EE:DEV_9034 の Status/Problem/Code)
  - AXI-Lite 0x000 / 0x004 (BME bit2, MSE bit1) / 0x008
  - BME が立っているか

使い方: python verify13_pc.py   (デバイスが生きている時のみ 0x004 が読める)
"""
import subprocess
import sys

import dma_pc as D


def pnp():
    ps = (
        "$d=@(Get-PnpDevice -PresentOnly | Where-Object {$_.InstanceId -like '*VEN_10EE*'});"
        "if($d.Count -eq 0){'NO_DEVICE'}else{"
        "foreach($x in $d){"
        "  $p=@(Get-PnpDeviceProperty -InstanceId $x.InstanceId "
        "     -KeyName DEVPKEY_Device_ProblemCode -ErrorAction SilentlyContinue);"
        "  '{0}|Status={1}|Class={2}|Problem={3}' -f $x.InstanceId,$x.Status,$x.Class,$p.Data"
        "}}"
    )
    r = subprocess.run(
        ["powershell", "-NoProfile", "-Command", ps],
        capture_output=True,
    )
    out = r.stdout.decode("mbcs", errors="replace").strip()
    return out or ("(no output) " + r.stderr.decode("mbcs", errors="replace")[:200])


def pnp_absent():
    """リンク断の切り分け用: 非 Present も含めた同一 InstanceId のノード有無。"""
    ps = (
        "$a=@(Get-PnpDevice -ErrorAction SilentlyContinue | "
        "Where-Object {$_.InstanceId -like '*VEN_10EE*'});"
        "if($a.Count -eq 0){'NODE_ABSENT(all)'}else{"
        "foreach($x in $a){'{0}|Present={1}|Status={2}|Problem={3}' -f "
        "$x.InstanceId,$x.Present,$x.Status,$x.Problem}}"
    )
    r = subprocess.run(["powershell", "-NoProfile", "-Command", ps],
                       capture_output=True)
    return r.stdout.decode("mbcs", errors="replace").strip()


def regs():
    res = {}
    for off in (0x000, 0x004, 0x008):
        try:
            v = D.regr(off, 1.0)
        except Exception as e:  # noqa
            v = None
        res[off] = v
    return res


def main():
    print("=== PnP ===")
    print(pnp())
    print("=== PnP(all nodes) ===")
    print(pnp_absent())
    print("=== REGS ===")
    r = regs()
    for off, v in r.items():
        if v is None:
            print(f"0x{off:03X} = <no response>")
        else:
            # regr returns (status, value) or value depending on version
            print(f"0x{off:03X} = {v!r}")
    v4 = r.get(0x004)
    if isinstance(v4, (list, tuple)) and len(v4) >= 2:
        val = v4[1]
    elif isinstance(v4, int):
        val = v4
    else:
        val = None
    if val is not None:
        print(f"BME(bit2)={1 if val & 4 else 0} MSE(bit1)={1 if val & 2 else 0} "
              f"PCI_STATUS=0x{(val >> 16) & 0xFFFF:04X}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
