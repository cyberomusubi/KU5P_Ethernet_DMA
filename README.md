# KU5P Ethernet-Controlled PCIe DMA

A research project that turns a Xilinx Kintex UltraScale+ KU5P board (RK-XCKU5P-F V1.2) into a
**PCIe endpoint with a 1GbE control plane**, so that a control PC can **read the physical memory of a
target PC using nothing but raw Ethernet frames**.

```
control PC --1GbE(RGMII/PHY)--> FPGA cmd_engine --AXI4--> axib_bridge --S_AXI_B--> XDMA
                                                                           \- PCIe Memory TLP --> target PC physical RAM
```

**No driver, application, or configuration change is made to the target PC.** With IOMMU (VT-d) off, the
board simply sits on a PCIe slot and serves host RAM reads over Ethernet. The continuous reachable
physical-memory span (4GB .. 0x2090000000) has been measured, and read throughput is about 15.5MB/s.
The deliverable is a **LeechCore device plugin** (C): a real MemProcFS mounts `M:\` with `-device ku5p`,
enumerates processes, and reads arbitrary process memory.

This repository is the **minimal setup for someone who bought an RK-XCKU5P-F and wants to reproduce the
result**: only the RTL, constraints, and Tcl needed to build the bitstream, plus the control-PC tools,
the plugin, and the essential docs. Raw measurement logs and evidence (ILA captures, raw zips, vendor
manuals/schematics PDFs, etc.) are intentionally not included.

**Scope:** use this only on hardware you own or are explicitly authorized to test. The plugin is
read-only (no `WriteScatter`), and the Python tools refuse addresses outside `SAFE_RANGES` unless
`--force` is given; no driver, application or configuration change is made to the target PC.

---

## What it does

### 1. FPGA side (RTL)

| Block | File | Role |
|---|---|---|
| Top | `rtl/dma/top_kusp_pcie_dma.v` | Connects the XDMA IP (PCIe Gen3 x4 / AXI Bridge / clocking) to the Ethernet control plane |
| Ethernet MAC | `rtl/dma/ve_eth/`, `rtl/dma/ve_axis/` | verilog-ethernet `eth_mac_1g_rgmii_fifo` (MIT, Alex Forencich) for 1GbE RGMII; custom EtherType `0xCAFE` frames |
| Command engine | `rtl/dma/cmd_engine_v2.v` | Turns Ethernet READ / WRITE / REGW / REGR requests into AXI4-MM transactions. 1024B max, pipeline depth 8, per-command monitor, status returned per command |
| AXI bridge | `rtl/dma/axib_bridge.v` | Async AXI4 -> XDMA S_AXI_B bridge (125MHz <-> 250MHz), splits at 4KB boundaries. `REG_HI(0x208)`/`REG_LO(0x20C)` set `AXIBAR2PCIBAR_0` (the 1MB host-physical-address window) |
| EHCI stub | `rtl/dma/axi_slave_sink.v` | Returns minimal EHCI registers on XDMA BAR0. With the default XDMA class code `0C0320`, the Windows inbox `usbehci.sys` is intended to bind, after which `pci.sys` writes Command(MSE\|BME), which is what permits TLP issue (on a cold boot BME can stay 0 - see Limitations). `USBCMD.HCRESET` self-clears |
| Boot | QSPI flash | `scripts/flash_dma.tcl` writes the bitstream for power-on self-configuration (MX25U51245G, 512Mb) |

How the device enumerates: `PCI\VEN_10EE&DEV_9034` (XDMA mock), `0x000=0x903410EE`, `0x008=0x0C032000`.
Frame format and registers are documented in [`docs/protocol.md`](docs/protocol.md).

### 2. Control-PC side (Python tools)

| Script | Role |
|---|---|
| `scripts/packet_pc.py` | Raw Ethernet frame TX/RX layer; loads Npcap (`wpcap.dll`) dynamically via ctypes |
| `scripts/dma_pc.py` | Frame build/parse; READ/WRITE/REGW/REGR |
| `scripts/mem_pc.py` | High-level physical read/write API. 1MB window management (`set_window`: write -> readback verify), 4KB/1MB crossing splits, `SAFE_RANGES` guard against non-RAM access |
| `scripts/dmasearch_pc.py` | Single-handle fast prober `Fast` (depth-8 pipeline) |
| `scripts/remap_pc.py` | Memory-hole finder. `--list <addrs>` / `--fine-1m` (scans >4GB at 1MB steps; returns per-read status with window readback verification) |
| `scripts/selftest_pc.py` | Path self-test (7 cases: 16B / 256B / 4KB crossing / 1MB window crossing / 1024B / 2048B / 4096B) |
| `scripts/ur_seq_pc.py`, `verify13_pc.py`, `postboot_pc.py` | UR-sequence observation, bitstream verification, post-reboot PCI state check |
| `scripts/kwalk.py`, `pagewalk_pc.py`, `pagewalk_cached.py`, `epoc.py`, `pdbpub.py` | Page-table walk using physical memory alone (low stub -> kernel CR3 -> PDB symbols -> EPROCESS list -> target process CR3 -> VA->PA) |
| `scripts/demo_notepad_walk.py` | Demo of the above: 5 reads (4 walk + 1 data), measured ~1ms, retrieves a Notepad string |

### 3. LeechCore device plugin (`leechcore_device_ku5p/`)

- Drop `leechcore_device_ku5p.dll` next to `leechcore.dll` / `memprocfs.exe` and it is recognised as `-device ku5p`.
- `LcPluginCreate()`: opens the Ethernet transport with Npcap and verifies **BME(bit2)=1** in PCI Command
  register `0x004` (returns a clear error otherwise). Registers the three confirmed-RAM ranges via
  `LcMemMap_AddRange()`.
- `pfnReadScatter`: splits each entry (<=4096B, within one page) into 1024B chunks, pipelined 8-deep.
  A chunk with status!=0 (UR/DECERR) makes that entry `f=FALSE`.
- `pfnWriteScatter` is **not provided (NULL) -> read-only device**.
- Results (2026-12-26):
  - `MemProcFS.exe -device ku5p` -> **`M:\` mount succeeded** (after installing Dokan v2).
  - **294-311 processes** enumerated; `M:\sys\computername.txt` reports the host name.
  - `M:\name\Notepad.exe-16000\memory.vmem` seek to `0xB7BA0FF6C0` -> **`Can read this from KU5`** (UTF-16).
    PID 16000 / DTB `0x128c1e9000` match the manual walk.

---

## Measured physical memory map

The authoritative source is the per-read status (with window setup + readback verification).

| Range | Contents |
|---|---|
| `0x0 .. 0xA0000` | conventional RAM |
| `0xA0000 .. 0xBFFFF` | legacy VGA hole (status=4 / UR) |
| `0x100000 .. 0x48313000` | RAM below 4GB (conservative upper bound) |
| `0x100000000 .. 0x2090000000` | **RAM above 4GB is contiguous**. 129,280 points at 1MB steps, 0 holes. Upper edge `0x2090000000` |
| `0x2090000000` | UR (not RAM) |
| `0x60000000` / `0x70000000` / `0x80001000` / `0x90000000` / `0xC0000000` | UR (MMIO holes) |

- Size accounting: 126.25GiB above 4GB + ~1.13GiB below 4GB ~= `ullTotalPhys` 127.34GiB (on a 128GiB
  machine, memory remap pushes the below-4GB MMIO hole above 128GiB, so the physical ceiling exceeds 128GiB).
- The upper below-4GB region (`0x48313000..`, mixed with MMIO) and the ~15MB accounting gap are
  conservatively left out of the memmap.
- Holes smaller than 1MB are caught at runtime by the `f=FALSE` backstop, so the map is not refined to page granularity.

---

## Environment

| Item | Value |
|---|---|
| FPGA board | RK-XCKU5P-F V1.2 (Xilinx Kintex UltraScale+ `xcku5p-ffvb676-2-i`) |
| PCIe | x4 lanes, Gen3 8.0GT/s, XDMA IP (AXI Bridge mode). `VEN_10EE:DEV_9034`, class code `0C0320` |
| Ethernet | On-board RTL8211F PHY, RGMII 1000M strap, `eth_mac_1g_rgmii_fifo` |
| Clocks | 200MHz oscillator -> clk_wiz generates 125MHz and 125MHz@90deg. Fabric runs on XDMA `axi_aclk` 250MHz |
| Boot | QSPI flash (MX25U51245G, 512Mb) |
| Control PC | Windows 11 (10.0.26100), Npcap, Python 3.11+, MSYS bash or PowerShell |
| Target PC | Windows 11 (10.0.26100), 128GiB RAM (`ullTotalPhys=0x1FD82B0000`), **IOMMU/VT-d OFF**, no changes |
| **FPGA build** | **Vivado 2023.1.2 - pinned, use exactly this version** (see below; XDMA IP licence required) |
| Plugin build | MSVC x64 + Windows SDK 10.0.26100, `leechcore_device_ku5p\build.cmd` (`VCVARS` env var overrides the vcvars64.bat path) |
| Runtime deps | Npcap (`C:\Windows\System32\Npcap\wpcap.dll`, loaded at runtime), MemProcFS v5.19.7 (LeechCore ABI 2.23), Dokan v2.3.1 |
| Privileges | Normally non-admin. Elevation only for `pnputil /remove-device` / `/scan-devices` and for installing Dokan |

Control-PC tools are currently **Windows-only** (`packet_pc.py` depends on `wpcap.dll`). On Linux, replace
the transport with an AF_PACKET implementation of the same frames (protocol: `docs/protocol.md`).

### Vivado version pinning

**The bitstream in this work was built and verified only with Vivado 2023.1.2.** Treat the version as a
hard requirement when reproducing:

- `scripts/build_dma.tcl` creates the XDMA IP (`xdma_0`) with `CONFIG.*` options that are specific to the
  IP version shipped with 2023.1. These option names and defaults change between Vivado releases, and a
  different version can also change the XDMA default class code (`0C0320`, which the EHCI stub relies on).
- Do **not** let Vivado auto-upgrade the IP, and do not open the project in a newer version expecting an
  identical result. If you must use another version, re-verify: (a) the XDMA CONFIG block still applies,
  (b) the class code is still `0C0320`, (c) `AXIBAR2PCIBAR_0` stays at AXI-Lite `0x208/0x20C` with 1MB
  granularity, (d) timing closes at 250MHz `axi_aclk` and 125MHz.
- The reference resource numbers in the table below are from Vivado 2023.1.2 (`vivado/dma2`), and are
  the expected values for the reproduction.

### FPGA resource usage (build13, `vivado/dma2`, xcku5p-ffvb676-2-i, Vivado 2023.1.2)

| Item | Used | Available | Utilisation |
|---|---|---|---|
| CLB LUTs | 19,909 (Logic 18,554 / Memory 1,355) | 216,960 | 9.18% |
| CLB Registers (FF) | 35,863 | 433,920 | 8.26% |
| Block RAM Tile | 82 | 480 | 17.08% |
| DSP | 0 | 1,824 | 0% |
| CARRY8 | 230 | 27,120 | 0.85% |
| F7 / F8 Muxes | 2,311 / 1,084 | 108,480 / 54,240 | 2.13% / 2.00% |
| BUFGCE | 4 | 112 | 3.57% |
| MMCME4_ADV | 1 | - | - |
| Bonded IOB | 18 | 280 | 6.43% |

- Timing: WNS **+0.494 ns**, WHS **+0.009 ns**, TNS 0; all user constraints met (250MHz `axi_aclk` and 125MHz domains).
- Most of the resource usage is the XDMA IP and verilog-ethernet (FIFO/PHY side). The custom logic is
  small, so the design fits comfortably on other small FPGAs that have PCIe transceivers.

---

## Requirements to port this to another FPGA (PCIe)

The design only needs **one PCIe endpoint that can issue TLPs to host physical memory from the fabric**.
The XDMA-specific parts can be replaced as follows.

### Required

1. **PCIe endpoint (Bus Master capable)** - must be able to issue Memory Read / Memory Write TLPs itself
   and address 64-bit physical addresses (reading RAM above 4GB; in practice 39-bit or wider address space
   is needed). Link width x1 or better, Gen2 or faster recommended (this design: Gen3 x4).
2. **A way to translate fabric AXI4-MM into host physical addresses** - this design uses the XDMA
   **AXI Bridge slave (S_AXI_B)** and `AXIBAR2PCIBAR_0` (AXI BAR -> PCIe address translation, 1MB
   granularity, registers `0x208`/`0x20C`). Equivalents: Xilinx XDMA (AXI Bridge mode), Xilinx QDMA, or any
   AXI->PCIe DMA IP with a translation register. If the window is larger/smaller than 1MB, adjust
   `mem_pc.WIN` and the definitions in `ku5p_eth.h`. The plugin assumes it can reach window offsets via AXI
   address `0x76000000 + (phys & 0xFFFFF)`.
3. **Fabric-side access to the PCIe IP configuration registers (AXI-Lite)** - `axib_bridge` uses
   ctrl_op=2/3 to read/write the XDMA AXI-Lite registers. If another IP cannot set its window base over
   AXI, change the register access part of `axib_bridge.v` (or make the base a bridge-internal register).
4. **1GbE MAC/PHY (RGMII)** - must be able to send/receive arbitrary frames with EtherType `0xCAFE`.
   This design uses verilog-ethernet `eth_mac_1g_rgmii_fifo` + RTL8211F. For a different PHY only the
   RGMII pin constraints and MDIO change. 1GbE is not strictly required: 100M works too, just slower.
5. **The host must set Bus Master Enable (Command bit2)** - this design uses class code `0C0320` (EHCI) so
   that Windows inbox `usbehci.sys` is intended to bind and `pci.sys` writes Command (`axi_slave_sink.v`;
   on a cold boot BME may stay 0 until the device is re-enumerated - see Limitations). With another
   class, the design must make BME come up on the target OS without installing a driver, otherwise no DMA
   works at all. On Linux, `setpci -s <bdf> COMMAND=0x6` can set BME (this repo's own rule is "do not
   change the target PC").
6. **IOMMU/VT-d OFF on the target PC** - the DMA physical address must be usable directly as a TLP
   address. With IOMMU on, the device has to be pre-registered in the IOMMU tables, and this path does not
   work as-is.
7. **A clean physical address window** - a contiguous RAM region above 4GB is best. If firmware
   reservations or MMIO are mixed in, check for holes with `remap_pc.py --fine-1m` and update `g_ranges[]`
   in `leechcore_device_ku5p.c`.

### Optional (nice to have)

- QSPI boot (auto-configure at power-on). JTAG load also works for testing.
- The 125MHz/90deg clocks come from clk_wiz with a 200MHz input. With another source only the PLL settings change.
- Assumes 32-bit AXI address / 128-bit AXI data width (parameters of `cmd_engine_v2` and `axib_bridge`).

---

## Usage (reproduction on RK-XCKU5P-F)

```bash
# 1) Build the bitstream (Vivado 2023.1.2 exactly, XDMA IP licence required)
mkdir -p vivado/dma2 && cd vivado/dma2
vivado -mode batch -source ../../scripts/build_dma.tcl     # synth -> impl -> .bit
#    results: dma_poc.runs/impl_1/top_kusp_pcie_dma.bit, util_dma.rpt, timing_dma.rpt

# 2) Program QSPI (hw_server localhost:3121, JTAG)
vivado -mode batch -source ../../scripts/flash_dma.tcl

# 3) Build the plugin (MSVC x64)
cd leechcore_device_ku5p && build.cmd
#    -> build\leechcore_device_ku5p.dll, build\ku5p_selftest.exe

# 4) Self-test (no LeechCore needed, raw frames only)
build\ku5p_selftest.exe 0x2C0000000          # read 16B, print hex
build\ku5p_selftest.exe 0x2C0000000 64       # batch 64 pages + timing
build\ku5p_selftest.exe --mix                # mixed good/UR pipeline test -> PASS

# 5) Hook it into MemProcFS (Dokan v2 required)
copy build\leechcore_device_ku5p.dll <MemProcFS folder>\
memprocfs.exe -device ku5p                   # -> M:\ appears
```

Python side:

```bash
python scripts/remap_pc.py --list 0x2C0000000,0x160000000,0xA0000
python scripts/remap_pc.py --fine-1m         # hole search 4GB..top at 1MB steps (~45 s)
python scripts/selftest_pc.py                # 7 path cases
python scripts/demo_notepad_walk.py          # page-walk demo (start notepad first)
```

Build notes:

- `build_dma.tcl` / `flash_dma.tcl` assume they are run from `vivado/dma2/` and locate the repository root
  relatively (`../..`); `flash_dma.tcl` also accepts the `KU5P_ROOT` environment variable.
- `flash_dma.tcl` may need to switch to the cfgmem bitstream first (a Vivado labtools restriction).
- Check that the XDMA class code is `0C0320` (Vivado's default for XDMA in AXI Bridge mode).

### Machine-specific settings (not stored in the repo)

The NIC wired to the board differs per control PC, so the Npcap device name and the interface MAC are
placeholders in the sources. Set them with environment variables (or edit the constants):

| Variable | Used by | Value |
|---|---|---|
| `KU5P_NPF_DEV` | plugin (`leechcore_device_ku5p/ku5p_eth.c`) | `\Device\NPF_{GUID}` of the NIC wired to the board |
| `KU5P_NPF_GUID` | Python (`scripts/packet_pc.py`) | the same `{GUID}` without the `\Device\NPF_` prefix |
| `KU5P_IF_MAC` | Python (`scripts/packet_pc.py`, `dma_pc.py`) | that NIC's MAC as 12 hex digits, e.g. `020000000001` |
| `KU5P_NT_PDB` | page-walk scripts (`scripts/epoc.py`) | path to `ntkrnlmp.pdb` from the Microsoft symbol server (not in the repo) |

List the candidate NICs with `python scripts/packet_pc.py --list` (it prints `Get-NetAdapter -Physical`
with interface GUID, MAC, link speed and status).

Mount procedure and troubleshooting: [`docs/memprocfs_mount.md`](docs/memprocfs_mount.md).

---

## Performance

| Item | Measured | Condition |
|---|---|---|
| Per-command latency | **~64 us** (flat from 16B to 1024B) | Bottleneck is the response turnaround, not the length |
| Read throughput | **~15.5 MB/s** (ceiling ~16 MB/s) | 1024B chunks x depth 8; 64 pages (256 chunks) in 16.1 ms |
| 1MB-step probing | **~2,900 points/s** | `remap_pc.py --fine-1m`: 129,280 points in 45 s (window readback verify included) |
| Page-walk demo | **~1 ms / 5 reads** | low stub -> CR3 -> EPROCESS -> PDT -> VA->PA -> data |
| MemProcFS init | **~34 s** | VMM/VAD queries are slow (e.g. 3.1 s per call); process enumeration itself is immediate |
| MemProcFS operation | 294-311 processes, `M:\` readable | post-init enumeration and `memory.vmem` reads |

Note: 1GbE link speed (125MB/s) is not the bottleneck. The 64 us command turnaround and depth 8 set the
ceiling. Large dumps are slow (15MB/s) but adequate for MemProcFS analysis.

---

## Limitations and known open issues

- **Read-only plugin.** `pfnWriteScatter` is intentionally absent (only ReadScatter is needed). Python
  scripts that use the write path must stay within `SAFE_RANGES` (write-verified ranges) and follow the
  "save -> write -> readback -> restore -> confirm" rule.
- **BME=0 right after a cold boot** (Code 43 / `0x004=0x00100400`). Admin `pnputil /remove-device` ->
  `/scan-devices` restores `0x004=0x00100006`. The plugin refuses to open when BME!=1.
- **Wedge**: if the host crashes mid-DMA, `cmd_engine_v2` sticks in `S_WPUSH` and Ethernet responses stop.
  Recover by re-flashing over JTAG (no RTL wedge mitigation implemented yet).
- **Conservative below 4GB**: anything above `0x48313000` is mixed with MMIO windows, so it is excluded
  from the memmap (accounting gap ~15MB).
- Known open issues: some striped holes below 4GB, mid-burst partial completion, and the cause of a host
  PC freeze (suspected MMIO write).
- DMA reachability depends on boot configuration (IOMMU/VT-d state, firmware reservations). Re-check with
  `remap_pc.py` after any boot config change.

---

## License

**The original parts of this repository (the custom files in `rtl/dma/`, `scripts/`, `leechcore_device_ku5p/`,
`docs/`, and this README) are released under the GNU General Public License v3.0 (GPLv3). The canonical text
is the [`LICENSE`](LICENSE) file at the repository root (English, verbatim from gnu.org).**
`leechcore_device_ku5p/` is a plugin dlopen'ed by GPLv3 LeechCore, and can be regarded as a derivative work,
hence GPLv3. If SPDX headers are added to source files, the default identifier is `GPL-3.0-or-later`
(not yet applied).

Third-party components (their own licences take precedence):

| Component | Licence | Handling |
|---|---|---|
| verilog-ethernet / verilog-axis (Alex Forencich) | MIT | Vendored in `rtl/dma/ve_eth/` and `rtl/dma/ve_axis/` (MIT header retained in each file). Text: [`THIRD_PARTY_LICENSES/verilog-ethernet-COPYING`](THIRD_PARTY_LICENSES/verilog-ethernet-COPYING) |
| LeechCore / MemProcFS | GPLv3 | Not bundled; download separately |
| Xilinx XDMA IP / clk_wiz / ila | Encrypted IP under the Vivado licence | Not included; generated by Vivado (`vivado/` is in `.gitignore`). Bitstreams may not be redistributed |
| Npcap | Free proprietary licence | Not bundled; install separately (`wpcap.dll` is loaded at runtime) |
| Dokan v2 | LGPLv3 | Install separately (only needed for the `M:\` mount) |

---

## Repository layout

| Path | Contents |
|---|---|
| `rtl/dma/` | DMA control plane (top, cmd_engine_v2, axib_bridge, axi_slave_sink) plus vendored MAC/AXIS (ve_eth, ve_axis) |
| `constraints/dma_poc.xdc` | Pin and clock constraints (RK-XCKU5P-F V1.2) |
| `scripts/build_dma.tcl`, `flash_dma.tcl` | Vivado build and QSPI programming |
| `scripts/*.py` | Control-PC tools (transport, physical memory, walk, demo) |
| `leechcore_device_ku5p/` | LeechCore device plugin (C) and self-test |
| `docs/protocol.md` | Frame format, registers, status codes, memory map |
| `docs/memprocfs_mount.md` | MemProcFS mount procedure and troubleshooting |
| `THIRD_PARTY_LICENSES/` | Third-party licence texts |

## Not included

- Raw measurement logs and evidence (ILA captures, raw zips, CSVs, ...)
- Board-vendor manuals and schematic PDFs (get them from your RK-XCKU5P-F supplier)
- Vivado project working directories (`vivado/`), build artefacts (`.obj`, `build/`), memory dumps, pcap files

## References

- LeechCore / MemProcFS: https://github.com/ufrisk/MemProcFS (GPLv3)
- verilog-ethernet / verilog-axis: https://github.com/alexforencich/verilog-ethernet (MIT)
- Dokan: https://github.com/dokan-dev/dokany (LGPLv3)
