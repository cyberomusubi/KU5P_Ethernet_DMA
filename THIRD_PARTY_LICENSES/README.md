# Third-party licenses

| Component | Files | License | Text |
|---|---|---|---|
| verilog-ethernet (Alex Forencich) | `rtl/dma/ve_eth/` | MIT | `verilog-ethernet-COPYING` (upstream COPYING, verbatim) |
| verilog-axis (Alex Forencich) | `rtl/dma/ve_axis/` | MIT | same MIT text as above; SPDX/author headers are kept in each file |
| LeechCore headers (Ulf Frisk) | `leechcore_device_ku5p/include/leechcore.h`, `leechcore_device.h` | GPLv3 | verbatim upstream headers (LeechCore ABI 2.23); the GPLv3 text is the root `LICENSE` |

Each vendored RTL file retains its original MIT header (author + license). The
MIT license is compatible with the GPLv3 license of this repository.

Not bundled here (install separately): the LeechCore `leechcore.dll` and MemProcFS
binaries (GPLv3; only the two headers above are included), Npcap (proprietary
freeware), Dokan v2 (LGPLv3), Vivado / XDMA IP (Xilinx license; the encrypted IP
and the bitstream are not redistributed).
