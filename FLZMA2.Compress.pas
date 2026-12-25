unit FLZMA2.Compress;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 7a of 7: Compression context and buffer API.

  Translated from:
    fl2_compress.c            (Conor McCarthy) -- context, parameters,
                              block compression, FL2_compress family
    fl2_compress_internal.h   (Conor McCarthy)
    fast-lzma2.h              -- public parameter surface

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  The streaming API (FL2_CStream) and the whole decompression side follow in
  FLZMA2.Decompress / FLZMA2.Stream.

  ---------------------------------------------------------------------------
  HOW A BLOCK IS COMPRESSED

  1. The dictionary buffer hands over one block (curBlock).
  2. The radix match table is built over it -- thread 0 on the calling thread,
     the rest on the pool.
  3. The block is sliced across encoder jobs; each LZMA2_encode writes its
     output INTO the match table (see the note in FLZMA2.Lzma2Enc) at the
     offset of its own slice, so the slices never collide.
  4. The caller copies each job's output out in job order.

  Two consequences worth remembering: the match table doubles as the output
  buffer, so it must not be freed or rebuilt between encoding and copying;
  and job order, not completion order, defines the output order.
  ---------------------------------------------------------------------------
*}

{$IFDEF FPC}
  {$MODE DELPHI}
{$ENDIF}

interface

{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}

uses
  FLZMA2.Common, FLZMA2.Threading, FLZMA2.Pool, FLZMA2.DictBuffer,
  FLZMA2.RadixTypes, FLZMA2.RadixCore, FLZMA2.RadixMF,
  FLZMA2.Lzma2Types, FLZMA2.Lzma2EncCore, FLZMA2.Lzma2Enc;

const
  FL2_CLEVEL_DEFAULT   = 6;
  FL2_MAX_CLEVEL       = 10;
  FL2_MAX_HIGH_CLEVEL  = 10;

  FL2_DICTLOG_MIN      = 20;
  FL2_DICTLOG_MAX      = 30;          { 64-bit target }
  FL2_DICTSIZE_MAX     = size_t(1) shl FL2_DICTLOG_MAX;
  FL2_DICTSIZE_MIN     = size_t(1) shl FL2_DICTLOG_MIN;

  FL2_RESET_INTERVAL_MIN = 1;
  FL2_RESET_INTERVAL_MAX = 16;

  FL2_BUFFER_RESIZE_DEFAULT = 2;
  FL2_CHAINLOG_MIN     = 4;
  FL2_CHAINLOG_MAX     = 14;
  FL2_HYBRIDCYCLES_MIN = 1;
  FL2_HYBRIDCYCLES_MAX = 64;
  FL2_FASTLENGTH_MIN   = 6;
  FL2_FASTLENGTH_MAX   = 273;
  FL2_LC_MIN = 0; FL2_LC_MAX = 4;
  FL2_LP_MIN = 0; FL2_LP_MAX = 4;
  FL2_PB_MIN = 0; FL2_PB_MAX = 4;

type
  FL2_cParameter = (
    FL2_p_compressionLevel,
    FL2_p_highCompression,
    FL2_p_dictionaryLog,
    FL2_p_dictionarySize,
    FL2_p_overlapFraction,
    FL2_p_resetInterval,
    FL2_p_bufferResize,
    FL2_p_hybridChainLog,
    FL2_p_hybridCycles,
    FL2_p_searchDepth,
    FL2_p_fastLength,
    FL2_p_divideAndConquer,
    FL2_p_strategy,
    FL2_p_literalCtxBits,
    FL2_p_literalPosBits,
    FL2_p_posBits,
    FL2_p_omitProperties,
    FL2_p_doXXHash,
    FL2_p_bufferLog
  );

  PFL2_compressionParameters = ^FL2_compressionParameters;
  FL2_compressionParameters = record
    dictionarySize: size_t;
    overlapFraction: Cardinal;
    chainLog: Cardinal;
    cyclesLog: Cardinal;
    searchDepth: Cardinal;
    fastLength: Cardinal;
    divideAndConquer: Cardinal;
    strategy: FL2_strategy;
  end;

  PFL2_CCtx_params = ^FL2_CCtx_params;
  FL2_CCtx_params = record
    cParams: FL2_lzma2Parameters;
    rParams: RMF_parameters;
    compressionLevel: Cardinal;
    highCompression: Byte;
    doXXH: Byte;
    omitProp: Byte;
  end;

  PFL2_CCtx = ^FL2_CCtx;

  PFL2_job = ^FL2_job;
  FL2_job = record
    cctx: PFL2_CCtx;
    enc: PLZMA2_ECtx;
    block: FL2_dataBlock;
    cSize: size_t;
  end;

  { The C ended this struct with `FL2_job jobs[1]` and over-allocated it.
    Nothing outside fl2_compress.c depends on the layout, so a dynamic array
    is used here -- same reasoning as FL2POOL_ctx in module 2. }
  FL2_CCtx = record
    buf: DICT_buffer;
    params: FL2_CCtx_params;
    factory: PFL2POOL_ctx;
    compressThread: PFL2POOL_ctx;
    curBlock: FL2_dataBlock;
    asyncRes: size_t;
    threadCount: size_t;
    outThread: size_t;
    outPos: size_t;
    dictMax: size_t;
    streamTotal: U64;
    streamCsize: U64;
    matchTable: PFL2_matchTable;
    timeout: U32;
    rmfWeight: U32;
    encWeight: U32;
    progressIn: FL2_atomic;
    progressOut: FL2_atomic;
    canceled: Integer;
    wroteProp: Byte;
    endMarked: Byte;
    loopCount: Byte;
    lockParams: Byte;
    jobCount: Cardinal;
    jobs: array of FL2_job;
  end;

function FL2_maxCLevel: Integer;
function FL2_maxHighCLevel: Integer;

function  FL2_createCCtx: PFL2_CCtx;
function  FL2_createCCtxMt(nbThreads: Cardinal): PFL2_CCtx;
procedure FL2_freeCCtx(cctx: PFL2_CCtx);
function  FL2_getCCtxThreadCount(const cctx: PFL2_CCtx): Cardinal;

function FL2_CCtx_setParameter(cctx: PFL2_CCtx; param: FL2_cParameter;
  value: size_t): size_t;
function FL2_CCtx_getParameter(cctx: PFL2_CCtx; param: FL2_cParameter): size_t;

function FL2_compressCCtx(cctx: PFL2_CCtx; dst: Pointer; dstCapacity: size_t;
  const src: Pointer; srcSize: size_t; compressionLevel: Integer): size_t;
function FL2_compressMt(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  srcSize: size_t; compressionLevel: Integer; nbThreads: Cardinal): size_t;
function FL2_compress(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  srcSize: size_t; compressionLevel: Integer): size_t;

function FL2_compressBound(srcSize: size_t): size_t;
function FL2_getCCtxDictProp(cctx: PFL2_CCtx): Byte;

{ Internal, shared with the streaming unit (FLZMA2.CStream). }
function  FL2_createCCtx_internal_pub(nbThreads: Cardinal; dualBuffer: Integer): PFL2_CCtx;
function  FL2_defaultCParametersTable(level: Integer): FL2_compressionParameters;
function  FL2_highCParametersTable(level: Integer): FL2_compressionParameters;
function  FL2_beginFrame(cctx: PFL2_CCtx; dictReduce: size_t): size_t;
procedure FL2_preBeginFrame(cctx: PFL2_CCtx; dictReduce: size_t);
procedure FL2_endFrame(cctx: PFL2_CCtx);
function  FL2_compressCurBlock(cctx: PFL2_CCtx; streamProp: Integer): size_t;
function  FL2_getProp(cctx: PFL2_CCtx; dictionarySize: size_t): Byte;
function  FL2_initEncoders(cctx: PFL2_CCtx): Integer;
procedure FL2_initProgress(cctx: PFL2_CCtx);

implementation

const
  MB = 1024 * 1024;

  { Default level table -- neither FL2_XZ_BUILD nor FL2_7ZIP_BUILD. }
  FL2_defaultCParameters: array[0..FL2_MAX_CLEVEL] of FL2_compressionParameters = (
    (dictionarySize: 0;         overlapFraction: 0; chainLog: 0;  cyclesLog: 0; searchDepth: 0;   fastLength: 0;   divideAndConquer: 0; strategy: FL2_fast),
    (dictionarySize: 1 * MB;    overlapFraction: 1; chainLog: 7;  cyclesLog: 0; searchDepth: 6;   fastLength: 32;  divideAndConquer: 1; strategy: FL2_fast),
    (dictionarySize: 2 * MB;    overlapFraction: 2; chainLog: 7;  cyclesLog: 0; searchDepth: 10;  fastLength: 32;  divideAndConquer: 1; strategy: FL2_fast),
    (dictionarySize: 2 * MB;    overlapFraction: 2; chainLog: 7;  cyclesLog: 0; searchDepth: 10;  fastLength: 32;  divideAndConquer: 1; strategy: FL2_opt),
    (dictionarySize: 4 * MB;    overlapFraction: 2; chainLog: 7;  cyclesLog: 0; searchDepth: 26;  fastLength: 40;  divideAndConquer: 1; strategy: FL2_opt),
    (dictionarySize: 8 * MB;    overlapFraction: 2; chainLog: 8;  cyclesLog: 0; searchDepth: 42;  fastLength: 48;  divideAndConquer: 1; strategy: FL2_opt),
    (dictionarySize: 16 * MB;   overlapFraction: 2; chainLog: 9;  cyclesLog: 0; searchDepth: 42;  fastLength: 48;  divideAndConquer: 1; strategy: FL2_ultra),
    (dictionarySize: 32 * MB;   overlapFraction: 2; chainLog: 10; cyclesLog: 0; searchDepth: 50;  fastLength: 64;  divideAndConquer: 1; strategy: FL2_ultra),
    (dictionarySize: 64 * MB;   overlapFraction: 2; chainLog: 11; cyclesLog: 1; searchDepth: 62;  fastLength: 96;  divideAndConquer: 1; strategy: FL2_ultra),
    (dictionarySize: 64 * MB;   overlapFraction: 4; chainLog: 12; cyclesLog: 2; searchDepth: 90;  fastLength: 273; divideAndConquer: 1; strategy: FL2_ultra),
    (dictionarySize: 128 * MB;  overlapFraction: 2; chainLog: 14; cyclesLog: 3; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra)
  );

  FL2_highCParameters: array[0..FL2_MAX_HIGH_CLEVEL] of FL2_compressionParameters = (
    (dictionarySize: 0;        overlapFraction: 0; chainLog: 0;  cyclesLog: 0; searchDepth: 0;   fastLength: 0;   divideAndConquer: 0; strategy: FL2_fast),
    (dictionarySize: 1 * MB;   overlapFraction: 4; chainLog: 9;  cyclesLog: 2; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 2 * MB;   overlapFraction: 4; chainLog: 10; cyclesLog: 2; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 4 * MB;   overlapFraction: 4; chainLog: 11; cyclesLog: 2; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 8 * MB;   overlapFraction: 4; chainLog: 12; cyclesLog: 2; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 16 * MB;  overlapFraction: 4; chainLog: 13; cyclesLog: 3; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 32 * MB;  overlapFraction: 4; chainLog: 14; cyclesLog: 3; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 64 * MB;  overlapFraction: 4; chainLog: 14; cyclesLog: 4; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 128 * MB; overlapFraction: 4; chainLog: 14; cyclesLog: 4; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 256 * MB; overlapFraction: 4; chainLog: 14; cyclesLog: 5; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra),
    (dictionarySize: 512 * MB; overlapFraction: 4; chainLog: 14; cyclesLog: 5; searchDepth: 254; fastLength: 273; divideAndConquer: 0; strategy: FL2_ultra)
  );

function FL2_maxCLevel: Integer;
begin
  Result := FL2_MAX_CLEVEL;
end;

function FL2_maxHighCLevel: Integer;
begin
  Result := FL2_MAX_HIGH_CLEVEL;
end;

procedure FL2_fillParameters(cctx: PFL2_CCtx;
  const params: PFL2_compressionParameters);
begin
  cctx^.params.cParams.lc := 3;
  cctx^.params.cParams.lp := 0;
  cctx^.params.cParams.pb := 2;
  cctx^.params.cParams.fast_length := params^.fastLength;
  cctx^.params.cParams.match_cycles := Cardinal(1) shl params^.cyclesLog;
  cctx^.params.cParams.strategy := params^.strategy;
  cctx^.params.cParams.second_dict_bits := params^.chainLog;

  { allows for reduced dict in the 32-bit version }
  cctx^.params.rParams.dictionary_size := MIN(params^.dictionarySize,
                                              size_t(FL2_DICTSIZE_MAX));
  cctx^.params.rParams.match_buffer_resize := FL2_BUFFER_RESIZE_DEFAULT;
  cctx^.params.rParams.overlap_fraction := params^.overlapFraction;
  cctx^.params.rParams.divide_and_conquer := params^.divideAndConquer;
  cctx^.params.rParams.depth := params^.searchDepth;
end;

function FL2_createCCtx_internal(nbThreads: Cardinal;
  dualBuffer: Integer): PFL2_CCtx;
var
  cctx: PFL2_CCtx;
  u: Cardinal;
begin
  nbThreads := FL2_checkNbThreads(nbThreads);

  New(cctx);
  if cctx = nil then
    Exit(nil);
  FillChar(cctx^, SizeOf(FL2_CCtx), 0);
  Pointer(cctx^.jobs) := nil;
  Pointer(cctx^.buf.data[0]) := nil;
  SetLength(cctx^.jobs, nbThreads);

  cctx^.jobCount := nbThreads;
  for u := 0 to nbThreads - 1 do
    cctx^.jobs[u].enc := nil;

  cctx^.params.doXXH := 1;
  cctx^.matchTable := nil;

  cctx^.compressThread := nil;
  cctx^.factory := FL2POOL_create(nbThreads - 1);
  if (nbThreads > 1) and (cctx^.factory = nil) then
  begin
    FL2_freeCCtx(cctx);
    Exit(nil);
  end;
  if dualBuffer <> 0 then
  begin
    cctx^.compressThread := FL2POOL_create(1);
    if cctx^.compressThread = nil then
    begin
      FL2_freeCCtx(cctx);
      Exit(nil);
    end;
  end;

  for u := 0 to nbThreads - 1 do
  begin
    cctx^.jobs[u].enc := LZMA2_createECtx;
    if cctx^.jobs[u].enc = nil then
    begin
      FL2_freeCCtx(cctx);
      Exit(nil);
    end;
    cctx^.jobs[u].cctx := cctx;
  end;

  DICT_construct(@cctx^.buf, dualBuffer);

  FL2_CCtx_setParameter(cctx, FL2_p_compressionLevel, FL2_CLEVEL_DEFAULT);
  cctx^.params.cParams.reset_interval := 4;

  Result := cctx;
end;

function FL2_createCCtx_internal_pub(nbThreads: Cardinal;
  dualBuffer: Integer): PFL2_CCtx;
begin
  Result := FL2_createCCtx_internal(nbThreads, dualBuffer);
end;

function FL2_defaultCParametersTable(level: Integer): FL2_compressionParameters;
begin
  Result := FL2_defaultCParameters[level];
end;

function FL2_highCParametersTable(level: Integer): FL2_compressionParameters;
begin
  Result := FL2_highCParameters[level];
end;

function FL2_createCCtx: PFL2_CCtx;
begin
  Result := FL2_createCCtx_internal(1, 0);
end;

function FL2_createCCtxMt(nbThreads: Cardinal): PFL2_CCtx;
begin
  Result := FL2_createCCtx_internal(nbThreads, 0);
end;

procedure FL2_freeCCtx(cctx: PFL2_CCtx);
var
  u: Cardinal;
begin
  if cctx = nil then
    Exit;

  DICT_destruct(@cctx^.buf);

  if cctx^.jobCount > 0 then
    for u := 0 to cctx^.jobCount - 1 do
      LZMA2_freeECtx(cctx^.jobs[u].enc);

  FL2POOL_free(cctx^.factory);
  FL2POOL_free(cctx^.compressThread);

  RMF_freeMatchTable(cctx^.matchTable);
  SetLength(cctx^.jobs, 0);
  Dispose(cctx);
end;

function FL2_getCCtxThreadCount(const cctx: PFL2_CCtx): Cardinal;
begin
  Result := cctx^.jobCount;
end;

{ FL2POOL_function type }
procedure FL2_buildRadixTable(jobDescription: Pointer; n: NativeInt);
var
  cctx: PFL2_CCtx;
begin
  cctx := PFL2_CCtx(jobDescription);
  RMF_buildTable(cctx^.matchTable, n, 1, cctx^.curBlock);
end;

{ FL2POOL_function type }
procedure FL2_compressRadixChunk(jobDescription: Pointer; n: NativeInt);
var
  cctx: PFL2_CCtx;
begin
  cctx := PFL2_CCtx(jobDescription);
  cctx^.jobs[n].cSize := LZMA2_encode(cctx^.jobs[n].enc, cctx^.matchTable,
    cctx^.jobs[n].block, @cctx^.params.cParams, -1,
    @cctx^.progressIn, @cctx^.progressOut, @cctx^.canceled);
end;

function FL2_initEncoders(cctx: PFL2_CCtx): Integer;
var
  u: Cardinal;
begin
  for u := 0 to cctx^.jobCount - 1 do
    if LZMA2_hashAlloc(cctx^.jobs[u].enc, @cctx^.params.cParams) <> 0 then
      Exit(1);
  Result := 0;
end;

procedure FL2_initProgress(cctx: PFL2_CCtx);
begin
  RMF_initProgress(cctx^.matchTable);
  cctx^.progressIn := 0;
  cctx^.streamCsize := cctx^.streamCsize + U64(Cardinal(cctx^.progressOut));
  cctx^.progressOut := 0;
  cctx^.canceled := 0;
end;

{ Compress cctx^.curBlock and wait until complete.
  Write streamProp as the first byte if >= 0. }
function FL2_compressCurBlock_blocking(cctx: PFL2_CCtx;
  streamProp: Integer): size_t;
var
  encodeSize: size_t;
  mfThreads, nbThreads: size_t;
  sliceStart, sliceSize: size_t;
  u: size_t;
  err: Integer;
begin
  encodeSize := cctx^.curBlock.&end - cctx^.curBlock.start;
  mfThreads := cctx^.curBlock.&end div RMF_MIN_BYTES_PER_THREAD;
  nbThreads := MIN(cctx^.jobCount, encodeSize div ENC_MIN_BYTES_PER_THREAD);
  { C: nbThreads += !nbThreads }
  if nbThreads = 0 then
    nbThreads := 1;

  sliceStart := cctx^.curBlock.start;
  sliceSize := encodeSize div nbThreads;
  cctx^.jobs[0].block.data := cctx^.curBlock.data;
  cctx^.jobs[0].block.start := sliceStart;
  cctx^.jobs[0].block.&end := sliceStart + sliceSize;

  u := 1;
  while u < nbThreads do
  begin
    sliceStart := sliceStart + sliceSize;
    cctx^.jobs[u].block.data := cctx^.curBlock.data;
    cctx^.jobs[u].block.start := sliceStart;
    cctx^.jobs[u].block.&end := sliceStart + sliceSize;
    Inc(u);
  end;
  cctx^.jobs[nbThreads - 1].block.&end := cctx^.curBlock.&end;

  { initialize to length 2 }
  RMF_initTable(cctx^.matchTable, cctx^.curBlock.data, cctx^.curBlock.&end);

  if cctx^.canceled <> 0 then
  begin
    RMF_resetIncompleteBuild(cctx^.matchTable);
    Exit(FL2_ERROR(FL2_error_canceled));
  end;

  mfThreads := MIN(RMF_threadCount(cctx^.matchTable), mfThreads);
  FL2POOL_addRange(cctx^.factory, FL2_buildRadixTable, cctx, 1,
                   NativeInt(mfThreads));

  err := RMF_buildTable(cctx^.matchTable, 0, Ord(mfThreads > 1),
                        cctx^.curBlock);

  FL2POOL_waitAll(cctx^.factory, 0);

  if err <> 0 then
    Exit(FL2_ERROR(FL2_error_canceled));

  FL2POOL_addRange(cctx^.factory, FL2_compressRadixChunk, cctx, 1,
                   NativeInt(nbThreads));

  cctx^.jobs[0].cSize := LZMA2_encode(cctx^.jobs[0].enc, cctx^.matchTable,
    cctx^.jobs[0].block, @cctx^.params.cParams, streamProp,
    @cctx^.progressIn, @cctx^.progressOut, @cctx^.canceled);

  FL2POOL_waitAll(cctx^.factory, 0);

  for u := 0 to nbThreads - 1 do
    if FL2_isError(cctx^.jobs[u].cSize) then
      Exit(cctx^.jobs[u].cSize);

  cctx^.threadCount := nbThreads;

  Result := size_t(Ord(FL2_error_no_error));
end;

{ FL2POOL_function type }
procedure FL2_compressCurBlock_async(jobDescription: Pointer; n: NativeInt);
var
  cctx: PFL2_CCtx;
begin
  cctx := PFL2_CCtx(jobDescription);
  cctx^.asyncRes := FL2_compressCurBlock_blocking(cctx, Integer(n));
end;

function FL2_compressCurBlock(cctx: PFL2_CCtx; streamProp: Integer): size_t;
var
  rmfWeight, depthWeight, encWeight: U32;
begin
  FL2_initProgress(cctx);

  if cctx^.curBlock.start = cctx^.curBlock.&end then
    Exit(size_t(Ord(FL2_error_no_error)));

  { update largest dict size used }
  cctx^.dictMax := MAX(cctx^.dictMax, cctx^.curBlock.&end);

  cctx^.outThread := 0;
  cctx^.threadCount := 0;
  cctx^.outPos := 0;

  rmfWeight := ZSTD_highbit32(U32(cctx^.curBlock.&end));
  depthWeight := 2 + Ord(cctx^.params.rParams.depth >= 12) +
                     Ord(cctx^.params.rParams.depth >= 28);

  if rmfWeight >= 20 then
  begin
    rmfWeight := depthWeight * (rmfWeight - 10) + (rmfWeight - 19) * 12;
    if cctx^.params.cParams.strategy = FL2_fast then
      encWeight := 20
    else if cctx^.params.cParams.strategy = FL2_opt then
      encWeight := 50
    else
      encWeight := 60 + cctx^.params.cParams.second_dict_bits +
                   ZSTD_highbit32(cctx^.params.cParams.fast_length) * 3;
    rmfWeight := (rmfWeight shl 4) div (rmfWeight + encWeight);
    encWeight := 16 - rmfWeight;
  end
  else
  begin
    rmfWeight := 8;
    encWeight := 8;
  end;

  cctx^.rmfWeight := rmfWeight;
  cctx^.encWeight := encWeight;

  if cctx^.compressThread <> nil then
    FL2POOL_add(cctx^.compressThread, FL2_compressCurBlock_async, cctx,
                streamProp)
  else
    cctx^.asyncRes := FL2_compressCurBlock_blocking(cctx, streamProp);

  Result := cctx^.asyncRes;
end;

{ Get the LZMA2 dictionary size property byte. If xxhash is enabled, includes
  the xxhash flag bit. }
function FL2_getProp(cctx: PFL2_CCtx; dictionarySize: size_t): Byte;
begin
  Result := LZMA2_getDictSizeProp(dictionarySize) or
            (Byte(Ord(cctx^.params.doXXH <> 0)) shl FL2_PROP_HASH_BIT);
end;

procedure FL2_preBeginFrame(cctx: PFL2_CCtx; dictReduce: size_t);
begin
  { Free unsuitable match table before reallocating anything else }
  if (cctx^.matchTable <> nil) and
     (RMF_compatibleParameters(cctx^.matchTable, @cctx^.params.rParams,
                               dictReduce) = 0) then
  begin
    RMF_freeMatchTable(cctx^.matchTable);
    cctx^.matchTable := nil;
  end;
end;

function FL2_beginFrame(cctx: PFL2_CCtx; dictReduce: size_t): size_t;
begin
  { Create hash objects together, leaving the (large) match table last }
  if FL2_initEncoders(cctx) <> 0 then
    Exit(FL2_ERROR(FL2_error_memory_allocation));

  if cctx^.matchTable = nil then
  begin
    cctx^.matchTable := RMF_createMatchTable(@cctx^.params.rParams, dictReduce,
                                             cctx^.jobCount);
    if cctx^.matchTable = nil then
      Exit(FL2_ERROR(FL2_error_memory_allocation));
  end
  else
    RMF_applyParameters(cctx^.matchTable, @cctx^.params.rParams, dictReduce);

  cctx^.dictMax := 0;
  cctx^.streamTotal := 0;
  cctx^.streamCsize := 0;
  cctx^.progressIn := 0;
  cctx^.progressOut := 0;
  RMF_initProgress(cctx^.matchTable);
  cctx^.asyncRes := 0;
  cctx^.outThread := 0;
  cctx^.threadCount := 0;
  cctx^.outPos := 0;
  cctx^.curBlock.start := 0;
  cctx^.curBlock.&end := 0;
  cctx^.lockParams := 1;

  Result := size_t(Ord(FL2_error_no_error));
end;

procedure FL2_endFrame(cctx: PFL2_CCtx);
begin
  cctx^.dictMax := 0;
  cctx^.asyncRes := 0;
  cctx^.lockParams := 0;
end;

{ Compress a memory buffer which may be larger than the dictionary. The
  property byte is written first unless the omit flag is set. }
function FL2_compressBuffer(cctx: PFL2_CCtx; const src: Pointer;
  srcSize: size_t; dst: Pointer; dstCapacity: size_t): size_t;
var
  dstBuf: PByte;
  dictionarySize: size_t;
  blockOverlap: size_t;
  streamProp: Integer;
  blockTotal: size_t;
  res: size_t;
  u: size_t;
  outBuf: PByte;
begin
  if srcSize = 0 then
    Exit(0);

  dstBuf := PByte(dst);
  dictionarySize := cctx^.params.rParams.dictionary_size;
  blockOverlap := OVERLAP_FROM_DICT_SIZE(dictionarySize,
                                         cctx^.params.rParams.overlap_fraction);
  if cctx^.params.omitProp <> 0 then
    streamProp := -1
  else
    streamProp := FL2_getProp(cctx, MIN(srcSize, dictionarySize));

  cctx^.curBlock.data := PByte(src);
  cctx^.curBlock.start := 0;

  blockTotal := 0;

  repeat
    cctx^.curBlock.&end := cctx^.curBlock.start +
      MIN(srcSize, dictionarySize - cctx^.curBlock.start);
    blockTotal := blockTotal + (cctx^.curBlock.&end - cctx^.curBlock.start);

    res := FL2_compressCurBlock(cctx, streamProp);
    if FL2_isError(res) then
      Exit(res);

    streamProp := -1;

    u := 0;
    while u < cctx^.threadCount do
    begin
      if dstCapacity < cctx^.jobs[u].cSize then
        Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));

      outBuf := RMF_getTableAsOutputBuffer(cctx^.matchTable,
                                           cctx^.jobs[u].block.start);
      Move(outBuf^, dstBuf^, cctx^.jobs[u].cSize);

      dstBuf := dstBuf + cctx^.jobs[u].cSize;
      dstCapacity := dstCapacity - cctx^.jobs[u].cSize;
      Inc(u);
    end;
    srcSize := srcSize - (cctx^.curBlock.&end - cctx^.curBlock.start);
    if (cctx^.params.cParams.reset_interval <> 0) and
       (blockTotal + MIN(dictionarySize - blockOverlap, srcSize) >
        dictionarySize * cctx^.params.cParams.reset_interval) then
    begin
      { periodically reset the dictionary for mt decompression }
      cctx^.curBlock.start := 0;
      blockTotal := 0;
    end
    else
      cctx^.curBlock.start := blockOverlap;
    cctx^.curBlock.data := cctx^.curBlock.data +
      (cctx^.curBlock.&end - cctx^.curBlock.start);
  until srcSize = 0;
  Result := size_t(dstBuf - PByte(dst));
end;

function FL2_compressCCtx(cctx: PFL2_CCtx; dst: Pointer; dstCapacity: size_t;
  const src: Pointer; srcSize: size_t; compressionLevel: Integer): size_t;
var
  cSize: size_t;
  dstBuf, endp: PByte;
  res: size_t;
  hash: U32;
begin
  { an empty LZMA2 stream is the two-byte sequence 0, 0 }
  if dstCapacity < size_t(2 - cctx^.params.omitProp) then
    Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));

  if compressionLevel > 0 then
    FL2_CCtx_setParameter(cctx, FL2_p_compressionLevel, size_t(compressionLevel));

  { No async compression for the in-memory function }
  FL2POOL_free(cctx^.compressThread);
  cctx^.compressThread := nil;
  cctx^.timeout := 0;

  FL2_preBeginFrame(cctx, srcSize);
  res := FL2_beginFrame(cctx, srcSize);
  if FL2_isError(res) then
    Exit(res);

  cSize := FL2_compressBuffer(cctx, src, srcSize, dst, dstCapacity);

  if FL2_isError(cSize) then
    Exit(cSize);

  dstBuf := PByte(dst);
  endp := dstBuf + dstCapacity;

  dstBuf := dstBuf + cSize;
  if NativeUInt(dstBuf) >= NativeUInt(endp) then
    Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));

  if cSize = 0 then
  begin
    dstBuf^ := FL2_getProp(cctx, 0);
    Inc(dstBuf);
  end;

  dstBuf^ := LZMA2_END_MARKER;
  Inc(dstBuf);

  if (cctx^.params.doXXH <> 0) and (cctx^.params.omitProp = 0) then
  begin
    if not Assigned(DICT_hashProvider.OneShot) then
      { The stream would advertise a checksum that was never computed.
        Wire FLZMA2.XXHash (add it to your uses clause) before enabling
        doXXH. }
      Exit(FL2_ERROR(FL2_error_parameter_unsupported));
    if NativeUInt(endp - dstBuf) < XXHASH_SIZEOF then
      Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));
    hash := DICT_hashProvider.OneShot(src, srcSize, 0);
    MEM_writeBE32(dstBuf, hash);
    dstBuf := dstBuf + XXHASH_SIZEOF;
  end;

  FL2_endFrame(cctx);

  Result := size_t(dstBuf - PByte(dst));
end;

function FL2_compressMt(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  srcSize: size_t; compressionLevel: Integer; nbThreads: Cardinal): size_t;
var
  cctx: PFL2_CCtx;
  cSize: size_t;
begin
  cctx := FL2_createCCtxMt(nbThreads);
  if cctx = nil then
    Exit(FL2_ERROR(FL2_error_memory_allocation));

  cSize := FL2_compressCCtx(cctx, dst, dstCapacity, src, srcSize,
                            compressionLevel);

  FL2_freeCCtx(cctx);
  Result := cSize;
end;

function FL2_compress(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  srcSize: size_t; compressionLevel: Integer): size_t;
begin
  Result := FL2_compressMt(dst, dstCapacity, src, srcSize, compressionLevel, 1);
end;

function FL2_compressBound(srcSize: size_t): size_t;
begin
  { Two extra bytes cover the property byte and end marker; XXHASH_SIZEOF the
    optional trailing checksum. }
  Result := LZMA2_compressBound(srcSize) + 2 + XXHASH_SIZEOF;
end;

function FL2_getCCtxDictProp(cctx: PFL2_CCtx): Byte;
begin
  if cctx^.dictMax <> 0 then
    Result := LZMA2_getDictSizeProp(cctx^.dictMax)
  else
    Result := LZMA2_getDictSizeProp(cctx^.params.rParams.dictionary_size);
end;

{ ---------------------------------------------------------------------------
    Parameters
  --------------------------------------------------------------------------- }

function FL2_CCtx_setParameter(cctx: PFL2_CCtx; param: FL2_cParameter;
  value: size_t): size_t;

  function MAXCHECK(v, mx: size_t): Boolean; inline;
  begin
    Result := v > mx;
  end;

  function CLAMPCHECK(v, mn, mx: size_t): Boolean; inline;
  begin
    Result := (v < mn) or (v > mx);
  end;

begin
  if (cctx^.lockParams <> 0) and
     (param <> FL2_p_literalCtxBits) and (param <> FL2_p_literalPosBits) and
     (param <> FL2_p_posBits) then
    Exit(FL2_ERROR(FL2_error_stage_wrong));

  case param of
    FL2_p_compressionLevel:
      begin
        if cctx^.params.highCompression <> 0 then
        begin
          if CLAMPCHECK(value, 1, FL2_MAX_HIGH_CLEVEL) then
            Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
          FL2_fillParameters(cctx, @FL2_highCParameters[value]);
        end
        else
        begin
          if CLAMPCHECK(value, 1, FL2_MAX_CLEVEL) then
            Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
          FL2_fillParameters(cctx, @FL2_defaultCParameters[value]);
        end;
        cctx^.params.compressionLevel := Cardinal(value);
      end;

    FL2_p_highCompression:
      begin
        cctx^.params.highCompression := Ord(value <> 0);
        FL2_CCtx_setParameter(cctx, FL2_p_compressionLevel,
                              cctx^.params.compressionLevel);
      end;

    FL2_p_dictionaryLog:
      begin
        if CLAMPCHECK(value, FL2_DICTLOG_MIN, FL2_DICTLOG_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.rParams.dictionary_size := size_t(1) shl value;
      end;

    FL2_p_dictionarySize:
      begin
        if CLAMPCHECK(value, FL2_DICTSIZE_MIN, FL2_DICTSIZE_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.rParams.dictionary_size := value;
      end;

    FL2_p_overlapFraction:
      begin
        if MAXCHECK(value, FL2_BLOCK_OVERLAP_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.rParams.overlap_fraction := Cardinal(value);
      end;

    FL2_p_resetInterval:
      begin
        if value <> 0 then
          if CLAMPCHECK(value, FL2_RESET_INTERVAL_MIN, FL2_RESET_INTERVAL_MAX) then
            Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.reset_interval := Cardinal(value);
      end;

    FL2_p_bufferResize:
      begin
        if MAXCHECK(value, FL2_BUFFER_RESIZE_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.rParams.match_buffer_resize := Cardinal(value);
      end;

    FL2_p_hybridChainLog:
      begin
        if CLAMPCHECK(value, FL2_CHAINLOG_MIN, FL2_CHAINLOG_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.second_dict_bits := Cardinal(value);
      end;

    FL2_p_hybridCycles:
      begin
        if CLAMPCHECK(value, FL2_HYBRIDCYCLES_MIN, FL2_HYBRIDCYCLES_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.match_cycles := Cardinal(value);
      end;

    FL2_p_searchDepth:
      begin
        if CLAMPCHECK(value, FL2_SEARCH_DEPTH_MIN, FL2_SEARCH_DEPTH_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.rParams.depth := Cardinal(value);
      end;

    FL2_p_fastLength:
      begin
        if CLAMPCHECK(value, FL2_FASTLENGTH_MIN, FL2_FASTLENGTH_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.fast_length := Cardinal(value);
      end;

    FL2_p_divideAndConquer:
      cctx^.params.rParams.divide_and_conquer := Ord(value <> 0);

    FL2_p_strategy:
      begin
        if MAXCHECK(value, size_t(Ord(FL2_ultra))) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.strategy := FL2_strategy(value);
      end;

    { lc, lp, pb can be changed between encoder chunks. A condition where
      lc+lp > 4 is permitted to allow sequential setting, but returns an error
      code to alert the caller. If lc+lp is still > 4 when encoding begins, lc
      will be reduced. }
    FL2_p_literalCtxBits:
      begin
        if MAXCHECK(value, FL2_LC_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.lc := Cardinal(value);
        if value + cctx^.params.cParams.lp > 4 then
          Exit(FL2_ERROR(FL2_error_lclpMax_exceeded));
      end;

    FL2_p_literalPosBits:
      begin
        if MAXCHECK(value, FL2_LP_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.lp := Cardinal(value);
        if value + cctx^.params.cParams.lc > 4 then
          Exit(FL2_ERROR(FL2_error_lclpMax_exceeded));
      end;

    FL2_p_posBits:
      begin
        if MAXCHECK(value, FL2_PB_MAX) then
          Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
        cctx^.params.cParams.pb := Cardinal(value);
      end;

    FL2_p_omitProperties:
      cctx^.params.omitProp := Ord(value <> 0);

    FL2_p_doXXHash:
      cctx^.params.doXXH := Ord(value <> 0);

    FL2_p_bufferLog:
      { Present for API compatibility; the C ignores it in this build. }
      ;
  else
    Exit(FL2_ERROR(FL2_error_parameter_unsupported));
  end;
  Result := 0;
end;

function FL2_CCtx_getParameter(cctx: PFL2_CCtx; param: FL2_cParameter): size_t;
begin
  case param of
    FL2_p_compressionLevel: Result := cctx^.params.compressionLevel;
    FL2_p_highCompression:  Result := cctx^.params.highCompression;
    FL2_p_dictionaryLog:    Result := ZSTD_highbit32(U32(cctx^.params.rParams.dictionary_size));
    FL2_p_dictionarySize:   Result := cctx^.params.rParams.dictionary_size;
    FL2_p_overlapFraction:  Result := cctx^.params.rParams.overlap_fraction;
    FL2_p_resetInterval:    Result := cctx^.params.cParams.reset_interval;
    FL2_p_bufferResize:     Result := cctx^.params.rParams.match_buffer_resize;
    FL2_p_hybridChainLog:   Result := cctx^.params.cParams.second_dict_bits;
    FL2_p_hybridCycles:     Result := cctx^.params.cParams.match_cycles;
    FL2_p_searchDepth:      Result := cctx^.params.rParams.depth;
    FL2_p_fastLength:       Result := cctx^.params.cParams.fast_length;
    FL2_p_divideAndConquer: Result := cctx^.params.rParams.divide_and_conquer;
    FL2_p_strategy:         Result := size_t(Ord(cctx^.params.cParams.strategy));
    FL2_p_literalCtxBits:   Result := cctx^.params.cParams.lc;
    FL2_p_literalPosBits:   Result := cctx^.params.cParams.lp;
    FL2_p_posBits:          Result := cctx^.params.cParams.pb;
    FL2_p_omitProperties:   Result := cctx^.params.omitProp;
    FL2_p_doXXHash:         Result := cctx^.params.doXXH;
  else
    Result := FL2_ERROR(FL2_error_parameter_unsupported);
  end;
end;

end.
