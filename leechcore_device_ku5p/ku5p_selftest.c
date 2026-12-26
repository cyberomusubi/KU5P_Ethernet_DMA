// ku5p_selftest.c -- standalone check of the C transport (no LeechCore).
// build: see build.cmd (target ku5p_selftest.exe)
// usage: ku5p_selftest <phys> [n_pages]
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ku5p_eth.h"

// Mixed-pipeline test: interleave known-GOOD pages and known-UR pages in one
// scatter batch (all in window 0x0: 0x1000.. good, 0xA0000.. UR) and verify
// (a) f lands on the right entry, (b) good-page data is not corrupted by the
// error responses sharing the pipeline, (c) each good page equals a solo read.
static int TestMixed(KU5P_DEV* d)
{
    static const QWORD g_good[8] = { 0x1000, 0x2000, 0x3000, 0x4000, 0x5000, 0x6000, 0x7000, 0x8000 };
    static const QWORD g_bad[8]  = { 0xA0000, 0xA1000, 0xA2000, 0xA3000, 0xA4000, 0xA5000, 0xA6000, 0xA7000 };
    static KU5P_RD rd[16];
    static BYTE pg[16][4096];
    static BYTE ref[4096];
    int nFail = 0, nGood = 0, nBad = 0;
    /* scenario A: strict alternation good/UR, UR in the middle of the pipeline */
    for(int i = 0; i < 8; i++) {
        memset(pg[2 * i], 0, 4096); memset(pg[2 * i + 1], 0, 4096);
        rd[2 * i].a = g_good[i];     rd[2 * i].cb = 0x1000;     rd[2 * i].pb = pg[2 * i];     rd[2 * i].f = FALSE;
        rd[2 * i + 1].a = g_bad[i];  rd[2 * i + 1].cb = 0x1000; rd[2 * i + 1].pb = pg[2 * i + 1]; rd[2 * i + 1].f = FALSE;
    }
    if(!Ku5pReadBatch(d, rd, 16)) { printf("MIX A: batch returned FALSE\n"); return 1; }
    for(int i = 0; i < 16; i++) {
        BOOL fExp = ((i & 1) == 0);
        if(rd[i].f != fExp) {
            printf("MIX A: entry %d addr=%#llx f=%d EXPECTED %d  <-- MISMATCH\n", i, rd[i].a, rd[i].f, fExp);
            nFail++;
        }
        if(fExp) { nGood++; } else { nBad++; }
    }
    /* data integrity: each good page must equal a solo read */
    for(int i = 0; i < 8; i++) {
        memset(ref, 0, 4096);
        if(!Ku5pReadPhys(d, g_good[i], 0x1000, ref)) {
            printf("MIX A: solo read of %#llx failed\n", g_good[i]);
            nFail++;
            continue;
        }
        if(memcmp(ref, pg[2 * i], 4096) != 0) {
            printf("MIX A: data mismatch at good entry %d addr=%#llx\n", 2 * i, g_good[i]);
            nFail++;
        }
    }
    /* scenario B: consecutive UR pages first, then goods (error responses ahead of data) */
    for(int i = 0; i < 16; i++) {
        memset(pg[i], 0, 4096);
        rd[i].cb = 0x1000; rd[i].pb = pg[i]; rd[i].f = FALSE;
        rd[i].a = (i < 4) ? g_bad[i] : g_good[(i - 4) & 7];
    }
    if(!Ku5pReadBatch(d, rd, 16)) { printf("MIX B: batch returned FALSE\n"); return 1; }
    for(int i = 0; i < 16; i++) {
        BOOL fExp = (i >= 4);
        if(rd[i].f != fExp) {
            printf("MIX B: entry %d addr=%#llx f=%d EXPECTED %d  <-- MISMATCH\n", i, rd[i].a, rd[i].f, fExp);
            nFail++;
        }
    }
    for(int i = 4; i < 16; i++) {
        memset(ref, 0, 4096);
        if(Ku5pReadPhys(d, rd[i].a, 0x1000, ref) && memcmp(ref, pg[i], 4096) != 0) {
            printf("MIX B: data mismatch at entry %d addr=%#llx\n", i, rd[i].a);
            nFail++;
        }
    }
    printf("MIX: scenarioA good=%d ur=%d, failures=%d -> %s\n",
           nGood, nBad, nFail, nFail ? "FAIL" : "PASS");
    return nFail ? 1 : 0;
}

int main(int argc, char** argv)
{
    CHAR err[256];
    KU5P_DEV* d;
    DWORD cmd = 0;
    QWORD pa;
    BYTE buf[64];
    int nPages = (argc > 2) ? atoi(argv[2]) : 0;
    if(argc < 2) { printf("usage: %s <phys> [n_pages]\n", argv[0]); return 1; }
    d = Ku5pOpen(err, sizeof(err));
    if(!d) { printf("open failed: %s\n", err); return 2; }
    if(argc > 1 && !strcmp(argv[1], "--mix")) {
        int rc = TestMixed(d);
        Ku5pClose(d);
        return rc;
    }
    printf("reg 0x004 read=%d val=%08x status=%d\n",
           Ku5pRegRead(d, 0x004, &cmd), cmd, Ku5pLastStatus(d));
    pa = _strtoui64(argv[1], NULL, 0);
    memset(buf, 0, sizeof(buf));
    if(Ku5pReadPhys(d, pa, 16, buf)) {
        printf("read 16B @%#llx: ", pa);
        for(int i = 0; i < 16; i++) { printf("%02x", buf[i]); }
        printf("\n");
    } else {
        printf("read 16B @%#llx FAILED status=%d\n", pa, Ku5pLastStatus(d));
    }
    if(nPages > 0 && nPages <= 64) {
        static KU5P_RD rd[64];
        static BYTE pg[64][4096];
        QWORD base = pa & ~0xfffULL;
        LARGE_INTEGER f, t0, t1;
        memset(pg, 0, sizeof(pg));
        for(int i = 0; i < nPages; i++) {
            rd[i].a = base + (QWORD)i * 0x1000ULL;
            rd[i].cb = 0x1000;
            rd[i].pb = pg[i];
            rd[i].f = FALSE;
        }
        QueryPerformanceFrequency(&f);
        QueryPerformanceCounter(&t0);
        BOOL ok = Ku5pReadBatch(d, rd, (DWORD)nPages);
        QueryPerformanceCounter(&t1);
        int nOk = 0;
        for(int i = 0; i < nPages; i++) { if(rd[i].f) { nOk++; } }
        double sec = (double)(t1.QuadPart - t0.QuadPart) / (double)f.QuadPart;
        printf("batch %d pages: ok=%d/%d  %.3f ms  %.2f MB/s  (batch_ok=%d)\n",
               nPages, nOk, nPages, sec * 1000.0,
               (double)nPages * 4096.0 / (sec > 1e-9 ? sec : 1e-9) / 1048576.0, ok);
    }
    Ku5pClose(d);
    return 0;
}
