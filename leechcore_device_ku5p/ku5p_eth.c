// ku5p_eth.c -- KU5P raw-Ethernet DMA read transport (Npcap / wpcap.dll).
#include "ku5p_eth.h"
#include <stdio.h>

#include <stdlib.h>

// Npcap device name of the NIC wired to the KU5P board. The real value is machine-specific,
// so the default is a placeholder: set the KU5P_NPF_DEV environment variable to
// \Device\NPF_{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX} (or edit this line). To list the
// devices, run scripts/packet_pc.py --list.
#define KU5P_GUID_DEV_DEFAULT "\\Device\\NPF_{00000000-0000-0000-0000-000000000000}"

typedef struct {
    LONG  sec;
    LONG  usec;
    DWORD caplen;
    DWORD len;
} KU5P_PCAPHDR;

typedef void* (*PFN_open_live)(const char*, int, int, int, char*);
typedef int   (*PFN_sendpacket)(void*, const unsigned char*, int);
typedef int   (*PFN_next_ex)(void*, KU5P_PCAPHDR**, unsigned char**);
typedef int   (*PFN_setnonblock)(void*, int, char*);
typedef void  (*PFN_close)(void*);
typedef char* (*PFN_geterr)(void*);

struct tdKU5P_DEV {
    HINSTANCE hwpcap;
    PFN_open_live     pfn_open_live;
    PFN_sendpacket    pfn_sendpacket;
    PFN_next_ex       pfn_next_ex;
    PFN_setnonblock   pfn_setnonblock;
    PFN_close         pfn_close;
    PFN_geterr        pfn_geterr;
    void*    h;
    QWORD    qwWin;       // window currently programmed ((QWORD)-1 = unknown)
    INT      iLastStatus;
};

static DWORD Ku5p_Rva(INT* piStatus, const BYTE* raw, DWORD cbRaw, BYTE wantOp, QWORD* pqwAddr)
{
    if(cbRaw < 14) { return 0; }
    if(raw[0] != 0xca || raw[1] != 0xfe) { return 0; }
    if(raw[2] != wantOp) { return 0; }
    if(piStatus) { *piStatus = raw[3]; }
    if(pqwAddr) {
        QWORD a = 0;
        for(int i = 0; i < 8; i++) { a = (a << 8) | raw[4 + i]; }
        *pqwAddr = a;
    }
    return ((DWORD)raw[12] << 8) | raw[13];
}

/*
 * Send one command frame and wait for the matching response.
 * (used for register access only; data reads are pipelined by Ku5pReadBatch)
 */
static BOOL Ku5p_Cmd(KU5P_DEV* d, BYTE op, QWORD addr, WORD len, const BYTE* wdata, DWORD cbw,
                     DWORD dwTimeoutMs, PDWORD pdwStatus, PBYTE pbOut, DWORD cbOut, PDWORD pcbOut)
{
    BYTE fr[64];
    static const BYTE dst[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    static const BYTE src[6] = { 0x34, 0x5a, 0x60, 0xf6, 0x2f, 0xf3 };
    BYTE want = (op == 0x01) ? 0x11 : (op == 0x02) ? 0x12 : (op == 0x03) ? 0x13 : 0x14;
    LARGE_INTEGER liFreq, liStart, liNow;
    memset(fr, 0, sizeof(fr));
    memcpy(fr, dst, 6); memcpy(fr + 6, src, 6);
    fr[12] = 0xca; fr[13] = 0xfe;
    fr[14] = 0xca; fr[15] = 0xfe; fr[16] = op; fr[17] = 0x00;
    for(int i = 0; i < 8; i++) { fr[18 + i] = (BYTE)(addr >> (56 - 8 * i)); }
    fr[26] = (BYTE)(len >> 8); fr[27] = (BYTE)len;
    if(cbw) { memcpy(fr + 28, wdata, cbw); }
    if(!d->pfn_sendpacket(d->h, fr, 60)) { /* returns 0 on success in libpcap API */ }
    QueryPerformanceFrequency(&liFreq);
    QueryPerformanceCounter(&liStart);
    for(;;) {
        KU5P_PCAPHDR* hdr = NULL;
        unsigned char* data = NULL;
        while(d->pfn_next_ex(d->h, &hdr, &data) > 0) {
            const BYTE* raw = data + 14;
            DWORD cbRaw = hdr->caplen > 14 ? hdr->caplen - 14 : 0;
            if(cbRaw >= 26 && raw[0] == 0xca && raw[1] == 0xfe && raw[2] == want) {
                QWORD a;
                DWORD l = Ku5p_Rva(pdwStatus, raw, cbRaw, want, &a);
                if(a == addr) {
                    if(pbOut && pcbOut) {
                        DWORD cp = (DWORD)(cbRaw - 14);
                        if(cp > l) { cp = l; }
                        if(cp > cbOut) { cp = cbOut; }
                        memcpy(pbOut, raw + 14, cp);
                        *pcbOut = cp;
                    }
                    return TRUE;
                }
            }
        }
        QueryPerformanceCounter(&liNow);
        if((liNow.QuadPart - liStart.QuadPart) * 1000 / liFreq.QuadPart > dwTimeoutMs) {
            return FALSE;
        }
        Sleep(0);
    }
}

KU5P_DEV* Ku5pOpen(CHAR* szErr, DWORD cchErr)
{
    KU5P_DEV* d = (KU5P_DEV*)LocalAlloc(LMEM_ZEROINIT, sizeof(KU5P_DEV));
    CHAR szPath[256];
    if(!d) { return NULL; }
    d->qwWin = (QWORD)-1;
    SetDllDirectoryA("C:\\Windows\\System32\\Npcap");
    d->hwpcap = LoadLibraryA("wpcap.dll");
    if(!d->hwpcap) {
        SetDllDirectoryA("C:\\Windows\\System32");
        d->hwpcap = LoadLibraryA("wpcap.dll");
    }
    if(!d->hwpcap) {
        snprintf(szErr, cchErr, "KU5P: cannot load wpcap.dll (Npcap not installed?)");
        LocalFree(d);
        return NULL;
    }
    d->pfn_open_live   = (PFN_open_live)GetProcAddress(d->hwpcap, "pcap_open_live");
    d->pfn_sendpacket  = (PFN_sendpacket)GetProcAddress(d->hwpcap, "pcap_sendpacket");
    d->pfn_next_ex     = (PFN_next_ex)GetProcAddress(d->hwpcap, "pcap_next_ex");
    d->pfn_setnonblock = (PFN_setnonblock)GetProcAddress(d->hwpcap, "pcap_setnonblock");
    d->pfn_close       = (PFN_close)GetProcAddress(d->hwpcap, "pcap_close");
    d->pfn_geterr      = (PFN_geterr)GetProcAddress(d->hwpcap, "pcap_geterr");
    if(!d->pfn_open_live || !d->pfn_sendpacket || !d->pfn_next_ex) {
        snprintf(szErr, cchErr, "KU5P: wpcap.dll missing required exports");
        LocalFree(d);
        return NULL;
    }
    const char* szDev = getenv("KU5P_NPF_DEV");
    if(!szDev || !szDev[0]) szDev = KU5P_GUID_DEV_DEFAULT;
    memset(szPath, 0, sizeof(szPath));
    d->h = d->pfn_open_live(szDev, 2048, 0, 1, szPath);
    if(!d->h) {
        snprintf(szErr, cchErr, "KU5P: pcap_open_live failed: %.180s", szPath);
        LocalFree(d);
        return NULL;
    }
    d->pfn_setnonblock(d->h, 1, szPath);
    timeBeginPeriod(1);
    return d;
}

VOID Ku5pClose(KU5P_DEV* d)
{
    if(!d) { return; }
    if(d->h) { d->pfn_close(d->h); }
    if(d->hwpcap) { FreeLibrary(d->hwpcap); }
    LocalFree(d);
}

INT Ku5pLastStatus(KU5P_DEV* d) { return d ? d->iLastStatus : -1; }

BOOL Ku5pRegWrite(KU5P_DEV* d, DWORD dwReg, DWORD dwValue)
{
    DWORD st = 0xff;
    BYTE le[4] = { (BYTE)dwValue, (BYTE)(dwValue >> 8), (BYTE)(dwValue >> 16), (BYTE)(dwValue >> 24) };
    if(!Ku5p_Cmd(d, 0x03, dwReg, 16, le, 4, 600, &st, NULL, 0, NULL)) { return FALSE; }
    d->iLastStatus = (INT)st;
    return st == 0;
}

BOOL Ku5pRegRead(KU5P_DEV* d, DWORD dwReg, PDWORD pdwValue)
{
    DWORD st = 0xff, cb = 0;
    BYTE out[16];
    if(!Ku5p_Cmd(d, 0x04, dwReg, 16, NULL, 0, 600, &st, out, 16, &cb)) { return FALSE; }
    d->iLastStatus = (INT)st;
    if(cb < 4) { return FALSE; }
    *pdwValue = (DWORD)out[0] | ((DWORD)out[1] << 8) | ((DWORD)out[2] << 16) | ((DWORD)out[3] << 24);
    return st == 0;
}

static BOOL Ku5p_SetWin(KU5P_DEV* d, QWORD qwWindowBase)
{
    qwWindowBase &= ~(KU5P_WIN - 1);
    if(d->qwWin == qwWindowBase) { return TRUE; }
    d->qwWin = (QWORD)-1;
    if(!Ku5pRegWrite(d, KU5P_REG_HI, (DWORD)(qwWindowBase >> 32))) { return FALSE; }
    if(!Ku5pRegWrite(d, KU5P_REG_LO, (DWORD)(qwWindowBase & 0xffffffff))) { return FALSE; }
    d->qwWin = qwWindowBase;
    return TRUE;
}

typedef struct {
    QWORD qwChunk;     // 1024-aligned physical chunk address
    PBYTE pbDst;       // destination inside the RD pb
    WORD  oDst;        // offset of our slice inside the chunk (0..1023)
    WORD  cb;          // bytes to copy for this chunk
    DWORD iRd;         // index into pRd
    BOOL  fIssued;
    BOOL  fDone;
    BOOL  fOk;
} KU5P_CH;

#define KU5P_MAX_CH 4096

BOOL Ku5pReadBatch(KU5P_DEV* d, KU5P_RD* pRd, DWORD cRd)
{
    static KU5P_CH chs[KU5P_MAX_CH];
    DWORD cCh = 0;
    LARGE_INTEGER liFreq, liStart, liNow;
    DWORD iNext, iDone;
    WORD  uTimeout = KU5P_RSP_TIMEOUT_MS;

    if(!cRd || cRd > 512) { return FALSE; }
    for(DWORD i = 0; i < cRd; i++) { pRd[i].f = FALSE; }
    // build chunk list
    for(DWORD i = 0; i < cRd; i++) {
        QWORD a0 = pRd[i].a & ~0x3ffULL;
        QWORD aEnd = pRd[i].a + pRd[i].cb;
        while(a0 < aEnd) {
            if(cCh >= KU5P_MAX_CH) { return FALSE; }
            KU5P_CH* c = &chs[cCh++];
            QWORD lo = (pRd[i].a > a0) ? pRd[i].a : a0;
            QWORD hi = (aEnd < a0 + 0x400) ? aEnd : (a0 + 0x400);
            c->qwChunk = a0;
            c->oDst = (WORD)(lo - a0);
            c->cb = (WORD)(hi - lo);
            c->pbDst = pRd[i].pb + (lo - pRd[i].a);
            c->iRd = i;
            c->fIssued = FALSE;
            c->fDone = FALSE;
            c->fOk = FALSE;
            a0 += 0x400;
        }
    }
    if(!cCh) { return TRUE; }
    // window: all chunks must be in the same window (caller contract)
    if((chs[0].qwChunk & ~(KU5P_WIN - 1)) != (chs[cCh - 1].qwChunk & ~(KU5P_WIN - 1))) { return FALSE; }
    if(!Ku5p_SetWin(d, chs[0].qwChunk)) { return FALSE; }

    static const BYTE dstm[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    static const BYTE srcm[6] = { 0x34, 0x5a, 0x60, 0xf6, 0x2f, 0xf3 };
    BYTE fr[64];
    memset(fr, 0, sizeof(fr));
    memcpy(fr, dstm, 6); memcpy(fr + 6, srcm, 6);
    fr[12] = 0xca; fr[13] = 0xfe;
    fr[14] = 0xca; fr[15] = 0xfe; fr[16] = 0x01; fr[17] = 0x00;
    fr[26] = (BYTE)(KU5P_MAX_LEN >> 8); fr[27] = (BYTE)(KU5P_MAX_LEN & 0xff);

    iNext = 0; iDone = 0;
    while(iDone < cCh) {
        while(iNext < cCh && (iNext - iDone) < KU5P_DEPTH) {
            KU5P_CH* c = &chs[iNext];
            QWORD a = KU5P_AXI_BASE + (c->qwChunk & (KU5P_WIN - 1));
            for(int k = 0; k < 8; k++) { fr[18 + k] = (BYTE)(a >> (56 - 8 * k)); }
            if(d->pfn_sendpacket(d->h, fr, 60) != 0) { return FALSE; }
            c->fIssued = TRUE;
            iNext++;
        }
        QueryPerformanceFrequency(&liFreq);
        QueryPerformanceCounter(&liStart);
        for(;;) {
            KU5P_PCAPHDR* hdr = NULL;
            unsigned char* data = NULL;
            int rc = d->pfn_next_ex(d->h, &hdr, &data);
            if(rc > 0) {
                const BYTE* raw = data + 14;
                DWORD cbRaw = hdr->caplen > 14 ? hdr->caplen - 14 : 0;
                if(cbRaw >= 26 && raw[0] == 0xca && raw[1] == 0xfe && raw[2] == 0x11) {
                    QWORD a = 0;
                    DWORD l = Ku5p_Rva(NULL, raw, cbRaw, 0x11, &a);
                    DWORD st = raw[3];
                    for(DWORD j = iDone; j < iNext; j++) {
                        KU5P_CH* c = &chs[j];
                        if(!c->fDone && (KU5P_AXI_BASE + (c->qwChunk & (KU5P_WIN - 1))) == a) {
                            c->fDone = TRUE;
                            if(st == 0 && l >= (DWORD)(c->oDst + c->cb) && cbRaw >= 14 + c->oDst + c->cb) {
                                memcpy(c->pbDst, raw + 14 + c->oDst, c->cb);
                                c->fOk = TRUE;
                            }
                            d->iLastStatus = (INT)st;
                            break;
                        }
                    }
                    while(iDone < cCh && chs[iDone].fDone) { iDone++; }
                    break;  // re-enter outer loop to refill the pipeline
                }
            }
            QueryPerformanceCounter(&liNow);
            if((liNow.QuadPart - liStart.QuadPart) * 1000 / liFreq.QuadPart > uTimeout) {
                // give up on outstanding chunks: mark failed
                for(DWORD j = iDone; j < iNext; j++) { chs[j].fDone = TRUE; chs[j].fOk = FALSE; }
                iDone = iNext;
                break;
            }
            if(rc < 0) { for(DWORD j = iDone; j < iNext; j++) { chs[j].fDone = TRUE; chs[j].fOk = FALSE; } iDone = iNext; break; }
            Sleep(0);
        }
    }
    // aggregate: a request succeeds only if all of its chunks succeeded
    for(DWORD i = 0; i < cRd; i++) { pRd[i].f = TRUE; }
    for(DWORD j = 0; j < cCh; j++) { if(!chs[j].fOk) { pRd[chs[j].iRd].f = FALSE; } }
    return TRUE;
}

BOOL Ku5pReadPhys(KU5P_DEV* d, QWORD pa, DWORD cb, PBYTE pb)
{
    BYTE tmp[1024];
    while(cb) {
        DWORD take = cb > sizeof(tmp) ? (DWORD)sizeof(tmp) : cb;
        KU5P_RD rd;
        memset(&rd, 0, sizeof(rd));
        rd.a = pa; rd.cb = take; rd.pb = pb;
        if(!Ku5pReadBatch(d, &rd, 1) || !rd.f) { return FALSE; }
        pa += take; cb -= take; pb += take;
    }
    return TRUE;
}
