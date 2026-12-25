/* Reference harness for fl2_pool.c.

   The pool is nondeterministic in WHICH thread runs WHICH index, so we cannot
   compare a trace. What we can compare are the invariants the encoder relies
   on:
     - every index in [first,end) is executed exactly once per batch
     - no index outside the range is ever executed
     - after waitAll(0), the batch is fully complete
     - numThreadsBusy returns to 0
   The harness prints a digest of those facts. */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fl2_pool.h"

#define MAXN 4096

static int  hits[MAXN];
static long long accum;

static void job(void *opaque, ptrdiff_t n)
{
    int *h = (int *)opaque;
    /* touch the slot; a little arithmetic so the work is not optimised out */
    long long v = 0;
    ptrdiff_t i;
    for (i = 0; i < 50; i++)
        v += (n * 2654435761u + i) & 0xFFFF;
    h[n] += 1;
    (void)v;
}

int main(void)
{
    unsigned nt, trial;
    unsigned long long rng = 0xA5A5A5A5DEADBEEFULL;

    for (nt = 1; nt <= 8; nt++) {
        FL2POOL_ctx *ctx = FL2POOL_create(nt);
        unsigned long long ok = 0, bad = 0, total = 0;

        if (!ctx) { printf("threads %u CREATE FAILED\n", nt); continue; }

        for (trial = 0; trial < 200; trial++) {
            ptrdiff_t first, end, i;
            rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27;
            first = (ptrdiff_t)((rng * 0x2545F4914F6CDD1DULL) % 64);
            rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27;
            end = first + (ptrdiff_t)((rng * 0x2545F4914F6CDD1DULL) % 40);

            memset(hits, 0, sizeof(hits));

            FL2POOL_addRange(ctx, job, hits, first, end);
            FL2POOL_waitAll(ctx, 0);

            for (i = 0; i < MAXN; i++) {
                int expect = (i >= first && i < end) ? 1 : 0;
                if (hits[i] == expect) ok++; else bad++;
            }
            total += (unsigned long long)(end - first);

            if (FL2POOL_threadsBusy(ctx) != 0) bad++;
        }

        printf("threads %u ok=%llu bad=%llu jobs=%llu\n", nt, ok, bad, total);
        FL2POOL_free(ctx);
    }

    /* single-job path via FL2POOL_add */
    {
        FL2POOL_ctx *ctx = FL2POOL_create(4);
        unsigned long long bad = 0;
        int k;
        for (k = 0; k < 500; k++) {
            memset(hits, 0, sizeof(hits));
            FL2POOL_add(ctx, job, hits, k % 100);
            FL2POOL_waitAll(ctx, 0);
            if (hits[k % 100] != 1) bad++;
        }
        printf("single-add bad=%llu\n", bad);
        FL2POOL_free(ctx);
    }

    /* create/free churn, and nil tolerance */
    {
        int k;
        for (k = 0; k < 50; k++) {
            FL2POOL_ctx *c = FL2POOL_create((k % 6) + 1);
            FL2POOL_addRange(c, job, hits, 0, 3);
            FL2POOL_waitAll(c, 0);
            FL2POOL_free(c);
        }
        printf("churn done\n");
        printf("sizeof(NULL)=%llu\n", (unsigned long long)FL2POOL_sizeof(NULL));
        printf("waitAll(NULL)=%d\n", FL2POOL_waitAll(NULL, 0));
        FL2POOL_free(NULL);
        printf("free(NULL) ok\n");
    }

    printf("create(0)=%s\n", FL2POOL_create(0) == NULL ? "NULL" : "nonnull");
    (void)accum;
    return 0;
}
