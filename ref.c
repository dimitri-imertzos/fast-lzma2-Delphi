/* Reference harness: exercises the ORIGINAL C routines and dumps results.
   The Pascal harness must produce a byte-identical dump. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "mem.h"
#include "count.h"
#include "fl2_internal.h"

/* Deterministic PRNG shared with the Pascal side (xorshift64*) */
static unsigned long long rngState;
static void rngSeed(unsigned long long s) { rngState = s; }
static unsigned long long rngNext(void)
{
    unsigned long long x = rngState;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rngState = x;
    return x * 0x2545F4914F6CDD1DULL;
}

#define BUFSZ 4096
static unsigned char bufA[BUFSZ];
static unsigned char bufB[BUFSZ];

int main(void)
{
    unsigned i, t;

    /* ---- 1. byte swapping and LE/BE accessors ---- */
    rngSeed(0x12345678ABCDEF01ULL);
    for (i = 0; i < 256; i++) {
        unsigned long long v = rngNext();
        unsigned char tmp[16];
        printf("swap32 %08X\n", MEM_swap32((U32)v));
        printf("swap64 %016llX\n", (unsigned long long)MEM_swap64(v));

        memset(tmp, 0, sizeof(tmp));
        MEM_writeLE16(tmp, (U16)v);
        MEM_writeLE24(tmp + 2, (U32)v & 0xFFFFFF);
        MEM_writeLE32(tmp + 5, (U32)v);
        printf("LEbytes ");
        for (t = 0; t < 9; t++) printf("%02X", tmp[t]);
        printf("\n");
        printf("readLE16 %04X readLE24 %06X readLE32 %08X\n",
               MEM_readLE16(tmp), MEM_readLE24(tmp + 2), MEM_readLE32(tmp + 5));

        memset(tmp, 0, sizeof(tmp));
        MEM_writeBE32(tmp, (U32)v);
        MEM_writeBE64(tmp + 4, v);
        printf("BEbytes ");
        for (t = 0; t < 12; t++) printf("%02X", tmp[t]);
        printf("\n");
        printf("readBE32 %08X readBE64 %016llX\n",
               MEM_readBE32(tmp), (unsigned long long)MEM_readBE64(tmp + 4));
    }

    /* ---- 2. ZSTD_highbit32 over every bit position plus random values ---- */
    for (i = 0; i < 32; i++)
        printf("hb %u %u\n", i, ZSTD_highbit32(1u << i));
    rngSeed(0xFEEDFACE00C0FFEEULL);
    for (i = 0; i < 2000; i++) {
        U32 v = (U32)rngNext();
        if (v == 0) v = 1;
        printf("hb r %08X %u\n", v, ZSTD_highbit32(v));
    }

    /* ---- 3. ZSTD_NbCommonBytes over every bit position plus random ---- */
    for (i = 0; i < 64; i++)
        printf("nb %u %u\n", i, ZSTD_NbCommonBytes((size_t)1 << i));
    rngSeed(0x0BADC0DE12345678ULL);
    for (i = 0; i < 2000; i++) {
        unsigned long long v = rngNext();
        if (v == 0) v = 1;
        printf("nb r %016llX %u\n", v, ZSTD_NbCommonBytes((size_t)v));
    }

    /* ---- 4. ZSTD_count: the important one.
       Build two buffers sharing a controlled-length prefix, then measure with
       a range of limits so every tail branch gets hit. ---- */
    rngSeed(0xC0FFEE0011223344ULL);
    for (t = 0; t < 3000; t++) {
        unsigned prefix = (unsigned)(rngNext() % 40);
        unsigned start  = (unsigned)(rngNext() % 64);
        unsigned limit;
        size_t r;

        for (i = 0; i < BUFSZ; i++) {
            bufA[i] = (unsigned char)rngNext();
            bufB[i] = (unsigned char)rngNext();
        }
        /* force a shared prefix of exactly `prefix` bytes at `start` */
        memcpy(bufB + start, bufA + start, prefix);
        if (start + prefix < BUFSZ)
            bufB[start + prefix] = (unsigned char)(bufA[start + prefix] ^ 0xFF);

        limit = start + (unsigned)(rngNext() % 80);
        if (limit > BUFSZ) limit = BUFSZ;
        if (limit < start) limit = start;

        r = ZSTD_count(bufA + start, bufB + start, bufA + limit);
        printf("cnt %u %u %u %llu\n", prefix, start, limit, (unsigned long long)r);
    }

    /* ---- 5. error code round-trip ----
       Logic lifted verbatim from fl2_common.c:
         IsError(code)        -> (code > FL2_ERROR(maxCode))
         FL2_getErrorCode(c)  -> !IsError(c) ? 0 : (FL2_ErrorCode)(0 - c)
       with FL2_error_maxCode == 20. */
    for (i = 0; i <= 25; i++) {
        size_t e = (size_t)(0 - (size_t)i);
        unsigned isErr = (e > (size_t)(0 - (size_t)20));
        int code = isErr ? (int)(size_t)(0 - e) : 0;
        printf("err %u isErr=%u code=%d\n", i, isErr, code);
    }

    return 0;
}
