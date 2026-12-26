// leechcore_device_ku5p.c -- LeechCore device plugin backed by the KU5P FPGA
// (Xilinx XDMA PCIe endpoint mock, VEN_10EE:DEV_9034) over its raw-Ethernet
// control path (EtherType 0xCAFE, Npcap).
//
// Usage:
//   memprocfs.exe -device ku5p
//   pcileech.exe ... -device ku5p            (read-only; WriteScatter not provided)
//   LeechCore resolves Device "ku5p" to leechcore_device_ku5p.dll (same folder).
//
// Design notes (see docs/protocol.md):
//   * Read-only: only pfnReadScatter is provided. pfnWriteScatter stays NULL so
//     LeechCore treats the device as read-only (LcWrite* fails cleanly).
//   * Page granularity: every MEM_SCATTER entry is <= 4096B and within one page,
//     so the engine's 16B read-alignment quirk and 1MB window are handled
//     entirely inside ku5p_eth.c (1024B aligned chunks, 4 chunks / 4KB page).
//   * UR/DECERR: hardware returns status=4 (RRESP/BRESP error) -> pMEM->f = FALSE.
//     MemProcFS then treats those pages as not-present (hole handling).
//   * Memory map: the ranges confirmed writable/readable by the probe work
//     (report §23/§24/§34) are registered with LcMemMap_AddRange(), so blank
//     address space / UR holes are never touched (no DECERR churn, no wedge risk).
//   * BME precheck: PCI command register 0x004 bit2 (bus master enable) must be
//     set. If not, we refuse to open instead of silently returning garbage.
//
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include "leechcore_device.h"
#include "ku5p_eth.h"

#define KU5P_PAMAX        0x2090000000ULL      /* top of RAM (verified per-read status=0) */
#define KU5P_SCATTER_MAX  128

static KU5P_DEV* g_dev = NULL;

// LcMemMap_AddRange lives in leechcore.dll: resolve it dynamically so the plugin
// needs no import library (and works whether leechcore is linked or loaded).
typedef BOOL (*PFN_LcMemMap_AddRange)(PLC_CONTEXT ctxLC, QWORD pa, QWORD cb, QWORD paRemap);
static PFN_LcMemMap_AddRange g_pfnLcMemMap_AddRange = NULL;

static BOOL Ku5p_ResolveLeechCore(VOID)
{
    HMODULE h = GetModuleHandleA("leechcore.dll");
    if(!h) { h = GetModuleHandleA(NULL); }
    if(!h) { return FALSE; }
    g_pfnLcMemMap_AddRange = (PFN_LcMemMap_AddRange)GetProcAddress(h, "LcMemMap_AddRange");
    return g_pfnLcMemMap_AddRange != NULL;
}

/* RAM ranges verified by per-read status (scripts/remap_pc.py, 2026-12-26).
 * Above 4GB is one continuous range: 64MB-step scan (1975 pts) + 1MB-step scan
 * found no UR hole; top = 0x2090000000 (last page 0x208FFFF000 reads OK,
 * 0x2090000000 is UR). Sub-4GB stays conservative (MMIO/UR holes at 0xA0000,
 * and above 0x48313000 per SAFE_RANGES). */
static const struct { QWORD pa; QWORD cb; } g_ranges[] = {
    { 0x00000000ULL, 0x000A0000ULL },                          /* conventional */
    { 0x00100000ULL, 0x48313000ULL - 0x00100000ULL },           /* <4GB RAM (conservative) */
    { 0x100000000ULL, 0x2090000000ULL - 0x100000000ULL },       /* 4GB..top, continuous */
};

static VOID Ku5p_Close(PLC_CONTEXT ctxLC)
{
    if(g_dev) { Ku5pClose(g_dev); g_dev = NULL; }
}

static BOOL Ku5p_Command(PLC_CONTEXT ctxLC, QWORD fOption, DWORD cbDataIn, PBYTE pbDataIn,
                         PBYTE* ppbDataOut, PDWORD pcbDataOut)
{
    return FALSE;
}

static VOID Ku5p_ReadScatter(PLC_CONTEXT ctxLC, DWORD cpMEMs, PPMEM_SCATTER ppMEMs)
{
    KU5P_RD rds[KU5P_SCATTER_MAX];
    DWORD i = 0;
    if(!g_dev) { return; }
    for(DWORD k = 0; k < cpMEMs; k++) { ppMEMs[k]->f = FALSE; }
    while(i < cpMEMs) {
        QWORD qwWin;
        DWORD n = 0, j;
        if(!MEM_SCATTER_ADDR_ISVALID(ppMEMs[i]) || !ppMEMs[i]->cb) { i++; continue; }
        qwWin = ppMEMs[i]->qwA >> 20;
        for(j = i; j < cpMEMs && n < KU5P_SCATTER_MAX; j++) {
            if(!MEM_SCATTER_ADDR_ISVALID(ppMEMs[j]) || !ppMEMs[j]->cb) { break; }
            if((ppMEMs[j]->qwA >> 20) != qwWin) { break; }
            if(ppMEMs[j]->cb > 0x1000) { break; }
            rds[n].a = ppMEMs[j]->qwA;
            rds[n].cb = ppMEMs[j]->cb;
            rds[n].pb = ppMEMs[j]->pb;
            rds[n].f = FALSE;
            n++;
        }
        if(n && Ku5pReadBatch(g_dev, rds, n)) {
            for(DWORD k = 0; k < n; k++) { ppMEMs[i + k]->f = rds[k].f; }
        }
        i = (n ? (i + n) : (i + 1));
    }
}

EXPORTED_FUNCTION BOOL LcPluginCreate(PLC_CONTEXT ctxLC, PPLC_CONFIG_ERRORINFO ppErr)
{
    CHAR szErr[256];
    DWORD dwCmd = 0, cRange;
    if(!ctxLC) { return FALSE; }
    if(ctxLC->version != LC_CONTEXT_VERSION) {
        printf("KU5P: LC_CONTEXT version mismatch (0x%08x != 0x%08x)\n", ctxLC->version, LC_CONTEXT_VERSION);
        return FALSE;
    }
    if(g_dev) { Ku5pClose(g_dev); g_dev = NULL; }
    szErr[0] = 0;
    g_dev = Ku5pOpen(szErr, sizeof(szErr));
    if(!g_dev) {
        printf("KU5P: open failed: %s\n", szErr);
        return FALSE;
    }
    /* BME precondition: PCI command register bit2 (bus master enable) */
    if(!Ku5pRegRead(g_dev, 0x004, &dwCmd)) {
        printf("KU5P: cannot read PCI command register (status=%d)\n", Ku5pLastStatus(g_dev));
        Ku5pClose(g_dev);
        g_dev = NULL;
        return FALSE;
    }
    if(!(dwCmd & 0x4)) {
        printf("KU5P: PCI command 0x004=%08x -> bus-master enable (BME) is 0; "
               "run the cold-boot -> remove/scan -> BME=1 sequence first.\n", dwCmd);
        Ku5pClose(g_dev);
        g_dev = NULL;
        return FALSE;
    }
    printf("KU5P: opened (PCI command 0x004=%08x, BME=1)\n", dwCmd);
    /* device config */
    ctxLC->Config.fVolatile = TRUE;
    ctxLC->Config.paMax = KU5P_PAMAX;
    strncpy_s(ctxLC->Config.szDeviceName, sizeof(ctxLC->Config.szDeviceName), "ku5p", _TRUNCATE);
    /* callbacks: read-only, no WriteScatter */
    ctxLC->pfnReadScatter = Ku5p_ReadScatter;
    ctxLC->pfnWriteScatter = NULL;
    ctxLC->pfnClose = Ku5p_Close;
    ctxLC->pfnCommand = Ku5p_Command;
    ctxLC->fMultiThread = FALSE;
    /* memory map: only confirmed-RAM ranges (UR holes excluded) */
    if(!Ku5p_ResolveLeechCore()) {
        printf("KU5P: warning: LcMemMap_AddRange not found in leechcore.dll; "
               "falling back to default map (UR holes will just fail status=4)\n");
    }
    for(cRange = 0; cRange < sizeof(g_ranges) / sizeof(g_ranges[0]); cRange++) {
        if(g_pfnLcMemMap_AddRange &&
           !g_pfnLcMemMap_AddRange(ctxLC, g_ranges[cRange].pa, g_ranges[cRange].cb, 0)) {
            printf("KU5P: LcMemMap_AddRange failed @0x%llx\n", g_ranges[cRange].pa);
            Ku5pClose(g_dev);
            g_dev = NULL;
            return FALSE;
        }
    }
    return TRUE;
}
