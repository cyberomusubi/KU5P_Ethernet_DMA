# Protocol, registers and memory map

Reference implementation: `rtl/dma/cmd_engine_v2.v`, `rtl/dma/axib_bridge.v`, `leechcore_device_ku5p/ku5p_eth.h`,
`scripts/dma_pc.py` and `scripts/mem_pc.py`.

## 1. Address path

```
Ethernet frame (0xCAFE)
  -> cmd_engine_v2         : parses the frame and issues AXI4-MM transactions (125MHz domain)
  -> axib_bridge           : 125MHz <-> 250MHz async bridge; splits at 4KB boundaries; also carries
                             the XDMA AXI-Lite configuration path
  -> XDMA S_AXI_B          : AXI Bridge slave (AXI4 address -> PCIe address translation)
  -> PCIe Memory TLP       : to the physical address on the target PC
```

- Fabric AXI address = `AXI_BASE (0x76000000) + (phys & 0xFFFFF)` (1MB window)
- Host physical address = `AXIBAR2PCIBAR_0` (window base) + `phys & 0xFFFFF`
- The window granularity is 1MB. Reads/writes crossing a 1MB boundary re-program the window and split
  (`mem_pc.py` / `dmasearch_pc.Fast` do this).

## 2. Ethernet frame

- EtherType: **0xCAFE** (custom). Destination MAC is broadcast (`ff:ff:ff:ff:ff:ff`) or similar.
  The RTL **records the request source MAC and uses it as the response destination** (unicast reply).
- The payload follows the 14B Ethernet header; the frame is zero-padded to the 60B minimum.

### Request

| Offset | Size | Content |
|---|---|---|
| 0 | 1 | `0xCA` |
| 1 | 1 | `0xFE` |
| 2 | 1 | op: `0x01` READ / `0x02` WRITE / `0x03` REG_WRITE / `0x04` REG_READ |
| 3 | 1 | flags (`0x00`) |
| 4 | 8 | addr (64-bit big-endian) — AXI4 address; for REG ops, the AXI-Lite register offset |
| 12 | 2 | len (16-bit big-endian) — READ/WRITE: 16..1024, multiple of 16 (0 is treated as 16) |
| 14 | len | write data (WRITE only, raw bytes) |

### Response

| Offset | Size | Content |
|---|---|---|
| 0 | 1 | `0xCA` |
| 1 | 1 | `0xFE` |
| 2 | 1 | op: `0x11` READ / `0x12` WRITE / `0x13` REG_WRITE / `0x14` REG_READ |
| 3 | 1 | status (below) |
| 4 | 8 | addr (echo, 64-bit big-endian) |
| 12 | 2 | len (echo, 16-bit big-endian) |
| 14 | len | read data (READ: byte string; REG_READ: 4B little-endian; otherwise empty) |

### status

| Value | Meaning |
|---|---|
| 0 | OK |
| 1 | AXI timeout (no BRESP/RRESP; ~67ms timeout in `axib_bridge`) |
| 2 | link/reset (no ack, or in reset; detected by the caller's response timeout) |
| 3 | bad length (not a multiple of 16, or >1024) |
| 4 | BRESP/RRESP error (unmapped physical address -> XDMA returns DECERR -> propagated here) |
| 5 | protocol abort (channel bookkeeping could not close; separated out since build11) |

**The per-read status is authoritative.** On the read path, data from non-RAM ranges may be undefined even
when status=0, so only trust a value after "status=0 and the window register readback matches"
(`mem_pc.set_window` does this).

## 3. Window registers (XDMA AXI-Lite)

| Register | Content |
|---|---|
| `0x208` | `AXIBAR2PCIBAR_0[63:32]` (upper 32 bits) |
| `0x20C` | `AXIBAR2PCIBAR_0[31:0]` (lower 32 bits, **1MB granularity**: the low 20 bits are ignored) |

Procedure (`mem_pc.set_window`):

1. `base = phys & ~0xFFFFF`
2. `hi = base >> 32`, `lo = base & 0xFFFFFFF0`
3. `REGW(0x208, hi)` -> `REGW(0x20C, lo)`
4. Read back `REGR(0x208)` / `REGR(0x20C)` and verify `got_hi == hi` and `got_lo & ~0xFFFFF == lo`
   (raise otherwise)

Note: `0xEE4/0xEE0` is a **typo** (the readback did not match in practice; `0x208/0x20C` is correct).
When porting to another PCIe IP, these two registers and the 1MB granularity are the first interface
points to review.

## 4. Command behaviour (measured)

- A **READ is rounded down to a 16B boundary** (the low 4 bits of addr are ignored).
  -> always read from a 1024B-aligned base and slice out what you need.
- Max length per command is **1024B** (`MAX_LEN`); length must be a multiple of 16; 0 is treated as 16.
- A command costs **~64 us** and hardly depends on length -> the fastest path is 1024B chunks, 8 in flight
  (measured 15.5MB/s, ceiling ~16MB/s).
- Drain in-flight commands before re-programming the window (collect all responses before `REGW`).
- A WRITE with status=0 does not guarantee the data landed (undefined on unmapped ranges). **Always verify
  by reading back.**

## 5. Memory map (measured, 128GiB host)

| Range | Contents |
|---|---|
| `0x0 .. 0xA0000` | conventional RAM |
| `0xA0000 .. 0xBFFFF` | legacy VGA hole (status=4) |
| `0x100000 .. 0x48313000` | RAM below 4GB (conservative bound below the MMIO mix) |
| `0x100000000 .. 0x2090000000` | RAM above 4GB is contiguous (129,280 points at 1MB steps, 0 holes with status=4) |
| `0x2090000000` and above | Not RAM (status=4) |
| `0x60000000` / `0x70000000` / `0x80001000` / `0x90000000` / `0xC0000000` | Known UR (MMIO) holes |

- To re-check: `python scripts/remap_pc.py --fine-1m` (above 4GB at 1MB steps, ~45 s).
- Always re-check after changing the boot configuration (IOMMU/VT-d state, firmware reservations).
- `mem_pc.SAFE_RANGES` is the **write-verified** whitelist (separate from the read map): reads are allowed
  anywhere in the confirmed-RAM ranges, writes only inside `SAFE_RANGES`.
- The plugin (LeechCore) registers three memmap ranges:
  `0x0..0xA0000` / `0x100000..0x48313000` / `0x100000000..0x2090000000`.
  Holes smaller than 1MB are returned with `f=FALSE` by the per-chunk status backstop at runtime.

## 6. Safety rules (summary)

- Do not add drivers, applications, or configuration changes to the target PC.
- Treat the DMA path as read-only first (the LeechCore plugin has `pfnWriteScatter=NULL`); writes belong to
  separate verification tools. Writes follow "save -> write -> readback -> restore -> confirm".
- Write only inside `SAFE_RANGES`. Test pattern: `P = deadbeefcafef00d0123456789abcdef`.
- Below 4GB includes real-device MMIO holes, so even read-only access must avoid writing there.
