/* Reference harness for range_enc.c.

   Byte-exactness is the whole point here, so this dumps the actual encoded
   output stream plus the encoder's internal state after every operation. Any
   divergence in the Pascal port shows up immediately and precisely. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "range_enc.h"

static unsigned long long rngState;
static void rngSeed(unsigned long long s) { rngState = s; }
static unsigned long long rngNext(void)
{
    unsigned long long x = rngState;
    x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
    rngState = x;
    return x * 0x2545F4914F6CDD1DULL;
}

#define OUTSZ (1 << 22)
static BYTE out[OUTSZ];

#define NPROBS 1024
static LZMA2_prob probs[NPROBS];

static void dumpState(const char *tag, RC_encoder *rc)
{
    printf("%s idx=%llu low=%016llX range=%08X cache=%02X csize=%llu\n",
           tag,
           (unsigned long long)rc->out_index,
           (unsigned long long)rc->low,
           rc->range,
           rc->cache,
           (unsigned long long)rc->cache_size);
}

static void dumpBytes(RC_encoder *rc)
{
    size_t i;
    printf("bytes %llu:", (unsigned long long)rc->out_index);
    for (i = 0; i < rc->out_index; i++) {
        if ((i & 31) == 0) printf("\n  ");
        printf("%02X", rc->out_buffer[i]);
    }
    printf("\n");
}

int main(void)
{
    unsigned pass, i;
    RC_encoder rc;

    /* ---- 1. price table contents ---- */
    for (i = 0; i < kPriceTableSize; i++)
        printf("pt %u %u %u\n", i, price_table[0][i], price_table[1][i]);

    /* ---- 2. tree price functions ---- */
    rngSeed(0x1111222233334444ULL);
    for (i = 0; i < NPROBS; i++) probs[i] = (LZMA2_prob)(rngNext() % kBitModelTotal);
    for (i = 0; i < 3000; i++) {
        unsigned bc = 1 + (unsigned)(rngNext() % 8);
        size_t sym = (size_t)(rngNext() % (1u << bc));
        printf("tp %u %llu %u %u\n", bc, (unsigned long long)sym,
               RC_getTreePrice(probs, bc, sym),
               RC_getReverseTreePrice(probs, bc, sym));
    }

    /* ---- 3. randomized encode sequences ----
       Several passes with different op mixes, each dumping full state and
       the resulting byte stream. */
    for (pass = 0; pass < 6; pass++) {
        unsigned nops;
        rngSeed(0xAAAA0000BBBB0000ULL + pass);

        for (i = 0; i < NPROBS; i++) probs[i] = kProbInitValue;
        memset(out, 0, sizeof(out));
        RC_reset(&rc);
        RC_setOutputBuffer(&rc, out);

        nops = 20000 + pass * 5000;
        for (i = 0; i < nops; i++) {
            unsigned op = (unsigned)(rngNext() % 100);
            unsigned pi = (unsigned)(rngNext() % (NPROBS - 512)); /* a 9-bit tree spans 512 probs */

            if (pass == 1) op = 0;            /* all bit0 */
            else if (pass == 2) op = 25;      /* all bit1 */
            else if (pass == 3) op = 90;      /* all direct */

            if (op < 20) {
                RC_encodeBit0(&rc, &probs[pi]);
            } else if (op < 40) {
                RC_encodeBit1(&rc, &probs[pi]);
            } else if (op < 60) {
                RC_encodeBit(&rc, &probs[pi], (unsigned)(rngNext() & 1));
            } else if (op < 75) {
                unsigned bc = 2 + (unsigned)(rngNext() % 8);
                unsigned sym = (unsigned)(rngNext() % (1u << bc));
                RC_encodeBitTree(&rc, &probs[pi], bc, sym);
            } else if (op < 88) {
                unsigned bc = 1 + (unsigned)(rngNext() % 8);
                unsigned sym = (unsigned)(rngNext() % (1u << bc));
                RC_encodeBitTreeReverse(&rc, &probs[pi], bc, sym);
            } else {
                unsigned bc = 1 + (unsigned)(rngNext() % 26);
                unsigned val = (unsigned)(rngNext() % (1u << bc));
                RC_encodeDirect(&rc, val, bc);
            }

            /* State trace on a sample of steps -- full trace would be huge */
            if ((i % 97) == 0) {
                char tag[32];
                sprintf(tag, "st p%u i%u", pass, i);
                dumpState(tag, &rc);
            }
        }
        RC_flush(&rc);
        printf("pass %u final ", pass);
        dumpState("", &rc);
        dumpBytes(&rc);

        /* probs must have evolved identically too */
        {
            unsigned long long h = 1469598103934665603ULL;
            for (i = 0; i < NPROBS; i++) {
                h ^= probs[i];
                h *= 1099511628211ULL;
            }
            printf("pass %u probhash %016llX\n", pass, h);
        }
    }

    /* ---- 4. cache_size stress: force long runs of 0xFF carries ---- */
    {
        for (i = 0; i < NPROBS; i++) probs[i] = kProbInitValue;
        RC_reset(&rc);
        RC_setOutputBuffer(&rc, out);
        /* encoding many 1-bits with a high probability drives low toward the
           0xFF... boundary that exercises the cache_size run loop */
        for (i = 0; i < 100000; i++) {
            LZMA2_prob p = kBitModelTotal - 32;
            RC_encodeBit1(&rc, &p);
        }
        RC_flush(&rc);
        printf("carry ");
        dumpState("", &rc);
        dumpBytes(&rc);
    }

    return 0;
}
