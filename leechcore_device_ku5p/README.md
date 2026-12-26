# leechcore_device_ku5p

LeechCore device plugin for the KU5P FPGA (Xilinx XDMA PCIe endpoint mock,
`VEN_10EE:DEV_9034`) used as a DMA memory-acquisition backend over its
raw-Ethernet control path.

With this DLL next to `leechcore.dll` / `memprocfs.exe`:

```
memprocfs.exe -device ku5p
pcileech.exe  <cmd> -device ku5p        (read-only: no WriteScatter)
```

## What it does

* `LcPluginCreate()` opens the Ethernet transport (Npcap/`wpcap.dll`), checks
  that the PCI command register `0x004` has BME=1 (bit 2), sets up the
  callbacks and registers the confirmed-RAM memory map.
* `pfnReadScatter` is backed by `ku5p_eth.c`: every `MEM_SCATTER` entry (<= 4096B,
  within one 4KB page) is split into 1024B-aligned chunk commands, pipelined
  8-deep; a chunk with hardware status != 0 (UR/DECERR) makes that scatter entry
  `f = FALSE` (MemProcFS then treats the page as not-present).
* `pfnWriteScatter` is **not** provided (NULL) -> read-only device.
* Memory map: the three probe-confirmed RAM ranges are added via
  `LcMemMap_AddRange()` (`0x0..0xA0000`, `0x100000..0x48313000`,
  `0x100000000..0x2090000000`), so UR holes / blank space are never touched by
  MemProcFS. Holes smaller than the 1MB probe step are handled by the
  per-chunk status backstop (`f = FALSE`).

Device-specific facts baked in (see `docs/protocol.md`):

| item | value |
|---|---|
| frame | EtherType `0xCAFE`, dst broadcast, src `<control-PC NIC MAC>` (set PC in `scripts/packet_pc.py`) |
| READ | op `0x01`, addr = `AXI_BASE + (phys & 0xFFFFF)`, len 16..1024 (multiple of 16) |
| window | 1MB, REG_HI `0x208` / REG_LO `0x20C` (4B little-endian) |
| REGR | op `0x04` |
| response | `CA FE <0x11..> <status> <addr 8B BE> <len 2B BE> [data]` |
| status | 0 OK, 1 AXI timeout, 2 link/reset, 3 bad length, 4 RRESP/BRESP error (UR), 5 protocol abort |
| cost | ~64us per command regardless of length -> 1024B chunks, 8 in flight |

The raw read path also rounds addresses down to 16B, so the transport always
reads from a 1024-aligned base and slices.

## Build

Requires MSVC x64 (`cl.exe`) and the Windows 10 SDK. Npcap must be installed
(`C:\Windows\System32\Npcap\wpcap.dll`, loaded at runtime - no import lib).

```
build.cmd
```

Outputs `build\leechcore_device_ku5p.dll` and `build\ku5p_selftest.exe`.

## Self-test (no LeechCore needed)

```
build\ku5p_selftest.exe 0x2C0000000          # read 16B, print hex
build\ku5p_selftest.exe 0x2C0000000 64       # batch 64 pages, timing
build\ku5p_selftest.exe --mix                # mixed good/UR pipeline test
```

`--mix` interleaves known-good pages (window 0x0: 0x1000..0x8000) with known-UR
pages (0xA0000..0xA7000, status=4) in one 16-entry scatter batch and checks that
`f` lands on the right entry and that good-page data equals a solo read; scenario
B puts four UR pages first, then twelve good. Current result: PASS (0 failures).

The 16B read at `0x2C0000000` is the same probe used by the Python reference
implementation; the bytes must match `scripts/dmasearch_pc.py`.

## Machine-specific settings (not stored in the repo)

The NIC wired to the board differs per PC, so the Npcap device name is a placeholder in
`ku5p_eth.c`. Override it with an environment variable, or edit `KU5P_GUID_DEV_DEFAULT`:

```
set KU5P_NPF_DEV=\Device\NPF_{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}
```

Find the device name with `python scripts\packet_pc.py --list` (runs
`Get-NetAdapter -Physical`) or any `pcap_findalldevs` listing.

## Status / limits

* Verified with real MemProcFS v5.19.7 (LeechCore ABI 2.23) on 2026-12-26:
  `memprocfs.exe -device ku5p` mounts `M:\` (294-311 processes); reading
  `M:\name\Notepad.exe-16000\memory.vmem` at `0xB7BA0FF6C0` returns the
  expected UTF-16 string.
* Transport verified in C (same bytes as `dmasearch_pc.py` on the live device).
* Read-only. WriteScatter is intentionally absent; any write path would need
  the save->write->readback->restore rule.
* BME=1 must already hold (cold boot -> remove/scan -> BME=1 runbook); the
  plugin refuses to open otherwise.
* Performance ceiling is the Ethernet control path (~15 MB/s with depth 8);
  full dumps are slow, MemProcFS analysis is fine.
