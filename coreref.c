/* Reference harness for radix_mf.c: parameter math plus the recursion hot
   loop driven over synthetic match buffers. */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include "radix_internal.h"

extern void RMF_recurseListChunk(RMF_builder*,const BYTE*,size_t,U32,U32,U32,size_t);
size_t RMF_calBufSizeX(size_t,unsigned);
size_t RMF_memoryUsage(size_t,unsigned,unsigned);

static unsigned long long rngState;
static void rngSeed(unsigned long long s){rngState=s;}
static unsigned long long rngNext(void){
  unsigned long long x=rngState; x^=x>>12; x^=x<<25; x^=x>>27; rngState=x;
  return x*0x2545F4914F6CDD1DULL;
}

#define DBSZ (1<<18)
static BYTE data_block[DBSZ];

int main(void){
  unsigned t;
  /* --- memory usage / buffer sizing across the parameter space --- */
  { size_t d; unsigned r,th;
    for(d=1u<<12; d<=(size_t)1<<30; d<<=1)
      for(r=0;r<=4;r++)
        for(th=1;th<=4;th+=3)
          printf("mem %llu %u %u -> %llu\n",(unsigned long long)d,r,th,
                 (unsigned long long)RMF_memoryUsage(d,r,th));
  }

  /* --- recursion hot loop --- */
  for(t=0;t<40;t++){
    RMF_builder*b; size_t bufsz=600+ (t*37)%1200; size_t i;
    U32 lc, depth, maxd; size_t bstart;
    unsigned long long h=1469598103934665603ULL;

    rngSeed(0x5150000000000000ULL + t);
    for(i=0;i<DBSZ;i++){
      /* mix of random, runs, and 2-byte repeats to hit every branch */
      unsigned m=(unsigned)(rngNext()%10);
      if(m<5) data_block[i]=(BYTE)rngNext();
      else if(m<8) data_block[i]=(BYTE)(i&1?0xAB:0xCD);
      else data_block[i]=0x77;
    }

    b=malloc(sizeof(RMF_builder)+(bufsz-1)*sizeof(RMF_buildMatch));
    memset(b,0,sizeof(RMF_builder)+(bufsz-1)*sizeof(RMF_buildMatch));
    b->match_buffer_size=bufsz; b->match_buffer_limit=bufsz;
    b->max_len = (t&1)?BITPACK_MAX_LENGTH:STRUCTURED_MAX_LENGTH;
    for(i=0;i<RADIX8_TABLE_SIZE;i++) b->tails_8[i].prev_index=RADIX_NULL_LINK;
    for(i=0;i<RADIX16_TABLE_SIZE;i++) b->tails_16[i].prev_index=RADIX_NULL_LINK;

    lc = (U32)(200 + (t*53)%380);
    if(lc>bufsz) lc=(U32)bufsz;
    /* build a plausible chain: ascending 'from', circular 'next' */
    for(i=0;i<bufsz;i++){
      size_t from = (i*7 + t*13) % (DBSZ - 300);
      b->match_buffer[i].from=(U32)from;
      b->match_buffer[i].src.u32=*(U32*)(data_block+from);
      b->match_buffer[i].next=(U32)((i+1)%lc) | (2u<<24);
    }
    depth = 2; maxd = (t%3==0)?6:(6 + (t*11)%40);
    bstart = (t%4==0)?0:(size_t)((t*17)%50);

    RMF_recurseListChunk(b,data_block,bstart,depth,maxd,lc,0);

    for(i=0;i<bufsz;i++){
      h^=b->match_buffer[i].from; h*=1099511628211ULL;
      h^=b->match_buffer[i].next; h*=1099511628211ULL;
      h^=b->match_buffer[i].src.u32; h*=1099511628211ULL;
    }
    printf("rec t=%u bufsz=%llu lc=%u depth=%u maxd=%u bstart=%llu hash=%016llX\n",
      t,(unsigned long long)bufsz,lc,depth,maxd,(unsigned long long)bstart,h);
    free(b);
  }
  return 0;
}
