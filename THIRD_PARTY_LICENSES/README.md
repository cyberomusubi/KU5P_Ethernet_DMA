# Third-party licenses

| Component | Files | License | Text |
|---|---|---|---|
| verilog-ethernet (Alex Forencich) | `rtl/dma/ve_eth/` | MIT | `verilog-ethernet-COPYING` (upstream COPYING, verbatim) |
| verilog-axis (Alex Forencich) | `rtl/dma/ve_axis/` | MIT | same MIT text as above; SPDX/author headers are kept in each file |

Each vendored RTL file retains its original MIT header (author + license). The
MIT license is compatible with the GPLv3 license of this repository.

Not bundled here (install separately): LeechCore / MemProcFS (GPLv3),
Npcap (proprietary freeware), Dokan v2 (LGPLv3), Vivado / XDMA IP (Xilinx
license; the encrypted IP and the bitstream are not redistributed).
