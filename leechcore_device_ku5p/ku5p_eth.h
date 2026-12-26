// ku5p_eth.h -- KU5P (Ethernet raw-frame, EtherType 0xCAFE) DMA read transport.
//
// Wire protocol (see scripts/dma_pc.py / dmasearch_pc.py, the reference impl):
//   request  frame: dst=ff:ff:ff:ff:ff:ff src=<control-PC NIC MAC> type=0xCAFE
//            payload: CA FE <op> 00 <addr 8B big-endian> <len 2B big-endian> [wdata] pad-to-46
//            0x01 READ : addr = AXI_BASE + (phys & 0xFFFFF), len 16..1024 (multiple of 16)
//            0x03 REGW : addr = REG_HI(0x208)/REG_LO(0x20C), 4B little-endian window base
//            0x04 REGR : addr, returns 4B little-endian register value
//   response payload: CA FE <0x11|..|0x14> <status> <addr 8B BE> <len 2B BE> [read data]
//   status 0 = OK, 1 = AXI timeout, 2 = link/reset, 3 = bad length,
//          4 = RRESP/BRESP error (UR -> DECERR), 5 = protocol abort
//
// Engine quirks (see docs/protocol.md):
//   * a READ is rounded DOWN to a 16B boundary by the DMA engine -> always read
//     from a 1024-aligned base and slice.
//   * 1024B max per command; a command costs ~64us regardless of length, so read
//     1024B chunks and keep DEPTH commands in flight.
//   * the window register is 1MB granular (0x208/0x20C); commands only cover
//     AXI_BASE + (phys & 0xFFFFF).
//
#pragma once
#include <windows.h>

// The Windows SDK defines DWORD/WORD/BYTE but NOT QWORD (it is a LeechCore/
// pcileech convention). leechcore.h defines it itself; mirror that here.
#ifndef __LEECHCORE_H__
typedef unsigned __int64 QWORD;
#endif

#define KU5P_WIN        0x100000ULL
#define KU5P_AXI_BASE   0x76000000ULL
#define KU5P_MAX_LEN    1024
#define KU5P_REG_HI     0x208
#define KU5P_REG_LO     0x20C
#define KU5P_DEPTH      8
#define KU5P_RSP_TIMEOUT_MS 500

typedef struct tdKU5P_DEV KU5P_DEV;

// One physical read request: addr may be any 4B-aligned address, cb 8..4096,
// must not cross a 4KB page boundary (LeechCore guarantees this).
typedef struct tdKU5P_RD {
    QWORD a;
    DWORD cb;
    PBYTE pb;
    BOOL  f;        // out: TRUE = success
} KU5P_RD;

KU5P_DEV* Ku5pOpen(CHAR* szErr, DWORD cchErr);
VOID      Ku5pClose(KU5P_DEV* d);

// Register access (status==0 and 4B payload required).
BOOL Ku5pRegRead(KU5P_DEV* d, DWORD dwReg, PDWORD pdwValue);
BOOL Ku5pRegWrite(KU5P_DEV* d, DWORD dwReg, DWORD dwValue);

// Read a batch of requests. All requests MUST lie in the same 1MB window
// (caller groups by window). Pipelined: up to KU5P_DEPTH commands in flight.
BOOL Ku5pReadBatch(KU5P_DEV* d, KU5P_RD* pRd, DWORD cRd);

// Read an arbitrary physical range (handles window switching internally).
// cb <= 0x10000 recommended; used by the self-test.
BOOL Ku5pReadPhys(KU5P_DEV* d, QWORD pa, DWORD cb, PBYTE pb);

INT  Ku5pLastStatus(KU5P_DEV* d);
