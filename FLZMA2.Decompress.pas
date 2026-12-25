unit FLZMA2.Decompress;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 7b of 7: Decompression context and buffer API.

  Translated from fl2_decompress.c (Conor McCarthy), the non-streaming half:
  FL2_DCtx, FL2_decompressDCtx and the multithreaded block splitter.
  Dual-licensed BSD-style / GPLv2, as the original.

  ---------------------------------------------------------------------------
  HOW MULTITHREADED DECOMPRESSION WORKS

  LZMA2 chunks are independent only across a dictionary reset, so the splitter
  walks the chunk headers with LZMA2_parseInput and cuts a new block at every
  CHUNK_DICT_RESET. Each block gets its own LZMA2_DCtx writing straight into
  its slice of the output buffer, so no copying is needed afterwards.

  This is why the encoder's FL2_p_resetInterval matters: a stream compressed
  with resetInterval = 0 has no resets after the first, so it decodes on one
  thread no matter how many you ask for. That is a property of the stream,
  not a bug in the decoder.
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
  FLZMA2.Lzma2Dec;

const
  LZMA2_PROP_UNINITIALIZED = $FF;

type
  PFL2_blockDecMt = ^FL2_blockDecMt;
  FL2_blockDecMt = record
    dec: PLZMA2_DCtx;
    src: PByte;
    packPos: size_t;
    packSize: size_t;
    unpackPos: size_t;
    unpackSize: size_t;
    res: size_t;
    finish: LZMA2_finishMode;
  end;

  PFL2_DCtx = ^FL2_DCtx;
  FL2_DCtx = record
    dec: LZMA2_DCtx;
    blocks: PFL2_blockDecMt;
    factory: PFL2POOL_ctx;
    nbThreads: size_t;
    lzma2prop: Byte;
  end;

function FL2_findDecompressedSize(const src: Pointer; srcSize: size_t): U64;
function FL2_getDictSizeFromProp(prop: Byte): size_t;

function  FL2_createDCtx: PFL2_DCtx;
function  FL2_createDCtxMt(nbThreads: Cardinal): PFL2_DCtx;
function  FL2_freeDCtx(dctx: PFL2_DCtx): size_t;
function  FL2_getDCtxThreadCount(const dctx: PFL2_DCtx): Cardinal;

function FL2_initDCtx(dctx: PFL2_DCtx; prop: Byte): size_t;
function FL2_decompressDCtx(dctx: PFL2_DCtx; dst: Pointer; dstCapacity: size_t;
  const src: Pointer; srcSize: size_t): size_t;

function FL2_decompressMt(dst: Pointer; dstCapacity: size_t;
  const src: Pointer; compressedSize: size_t; nbThreads: Cardinal): size_t;
function FL2_decompress(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  compressedSize: size_t): size_t;

function FL2_estimateDCtxSize(nbThreads: Cardinal): size_t;

implementation

function FL2_findDecompressedSize(const src: Pointer; srcSize: size_t): U64;
begin
  Result := LZMA2_getUnpackSize(PByte(src), srcSize);
end;

function FL2_getDictSizeFromProp(prop: Byte): size_t;
begin
  Result := LZMA2_getDictSizeFromProp(prop);
end;

function FL2_createDCtxMt(nbThreads: Cardinal): PFL2_DCtx;
var
  dctx: PFL2_DCtx;
begin
  dctx := PFL2_DCtx(FL2_malloc(SizeOf(FL2_DCtx)));
  if dctx = nil then
    Exit(nil);

  LZMA_constructDCtx(@dctx^.dec);

  dctx^.lzma2prop := LZMA2_PROP_UNINITIALIZED;

  nbThreads := FL2_checkNbThreads(nbThreads);

  dctx^.nbThreads := 1;
  dctx^.blocks := nil;
  dctx^.factory := nil;

  if nbThreads > 1 then
  begin
    dctx^.blocks := PFL2_blockDecMt(FL2_malloc(nbThreads *
                                               SizeOf(FL2_blockDecMt)));
    dctx^.factory := FL2POOL_create(nbThreads - 1);

    if (dctx^.blocks = nil) or (dctx^.factory = nil) then
    begin
      FL2_freeDCtx(dctx);
      Exit(nil);
    end;
    dctx^.blocks[0].dec := @dctx^.dec;

    while dctx^.nbThreads < nbThreads do
    begin
      dctx^.blocks[dctx^.nbThreads].dec :=
        PLZMA2_DCtx(FL2_malloc(SizeOf(LZMA2_DCtx)));

      if dctx^.blocks[dctx^.nbThreads].dec = nil then
      begin
        FL2_freeDCtx(dctx);
        Exit(nil);
      end;
      LZMA_constructDCtx(dctx^.blocks[dctx^.nbThreads].dec);
      Inc(dctx^.nbThreads);
    end;
  end;

  Result := dctx;
end;

function FL2_createDCtx: PFL2_DCtx;
begin
  Result := FL2_createDCtxMt(1);
end;

function FL2_freeDCtx(dctx: PFL2_DCtx): size_t;
var
  thread: Cardinal;
begin
  if dctx = nil then
    Exit(size_t(Ord(FL2_error_no_error)));

  LZMA_destructDCtx(@dctx^.dec);

  if dctx^.blocks <> nil then
  begin
    thread := 1;
    while thread < dctx^.nbThreads do
    begin
      LZMA_destructDCtx(dctx^.blocks[thread].dec);
      FL2_free(dctx^.blocks[thread].dec);
      Inc(thread);
    end;
    FL2_free(dctx^.blocks);
  end;
  FL2POOL_free(dctx^.factory);
  FL2_free(dctx);

  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_getDCtxThreadCount(const dctx: PFL2_DCtx): Cardinal;
begin
  Result := Cardinal(dctx^.nbThreads);
end;

{ FL2POOL_function type }
procedure FL2_decompressCtxBlock(jobDescription: Pointer; n: NativeInt);
var
  blocks: PFL2_blockDecMt;
  srcLen: size_t;
begin
  blocks := PFL2_blockDecMt(jobDescription);
  srcLen := blocks[n].packSize;

  blocks[n].res := LZMA2_decodeToDic(blocks[n].dec, blocks[n].unpackSize,
                                     blocks[n].src, @srcLen, blocks[n].finish);

  { If no error occurred, store into res the dic_pos value, which is the end
    of the decompressed data in the buffer }
  if not FL2_isError(blocks[n].res) then
    blocks[n].res := blocks[n].dec^.dic_pos;
end;

function FL2_decompressCtxBlocksMt(dctx: PFL2_DCtx; const src: PByte;
  dst: PByte; dstCapacity: size_t; nbThreads: size_t): size_t;
var
  blocks: PFL2_blockDecMt;
  prop: Byte;
  thread: size_t;
  dSize: size_t;
  res: size_t;
begin
  blocks := dctx^.blocks;

  { Initial check for block 0. The others are uncalculated }
  if dstCapacity < blocks[0].unpackSize then
    Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));

  blocks[0].packPos := 0;
  blocks[0].unpackPos := 0;
  blocks[0].src := src;

  prop := dctx^.lzma2prop and FL2_LZMA_PROP_MASK;

  thread := 1;
  while thread < nbThreads do
  begin
    blocks[thread].packPos := blocks[thread - 1].packPos +
                              blocks[thread - 1].packSize;
    blocks[thread].unpackPos := blocks[thread - 1].unpackPos +
                                blocks[thread - 1].unpackSize;
    blocks[thread].src := src + blocks[thread].packPos;
    res := LZMA2_initDecoder(blocks[thread].dec, prop,
                             dst + blocks[thread].unpackPos,
                             blocks[thread].unpackSize);
    if FL2_isError(res) then
      Exit(res);
    Inc(thread);
  end;
  if dstCapacity < blocks[nbThreads - 1].unpackPos +
                   blocks[nbThreads - 1].unpackSize then
    Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));

  { Decompress threads 1..n }
  FL2POOL_addRange(dctx^.factory, FL2_decompressCtxBlock, blocks, 1,
                   NativeInt(nbThreads));

  { Decompress thread 0 on this thread }
  res := LZMA2_initDecoder(blocks[0].dec, prop, dst + blocks[0].unpackPos,
                           blocks[0].unpackSize);
  if FL2_isError(res) then
  begin
    FL2POOL_waitAll(dctx^.factory, 0);
    Exit(res);
  end;
  FL2_decompressCtxBlock(blocks, 0);

  FL2POOL_waitAll(dctx^.factory, 0);

  dSize := 0;
  for thread := 0 to nbThreads - 1 do
  begin
    if FL2_isError(blocks[thread].res) then
      Exit(blocks[thread].res);
    dSize := dSize + blocks[thread].res;
  end;
  Result := dSize;
end;

procedure FL2_resetMtBlocks(dctx: PFL2_DCtx);
var
  thread: size_t;
begin
  for thread := 0 to dctx^.nbThreads - 1 do
  begin
    dctx^.blocks[thread].finish := LZMA_FINISH_ANY;
    dctx^.blocks[thread].packSize := 0;
    dctx^.blocks[thread].unpackSize := 0;
  end;
end;

{ Decompress an entire stream stored in memory }
function FL2_decompressDCtxMt(dctx: PFL2_DCtx; dst: Pointer;
  dstCapacity: size_t; const src: Pointer; srcLen: Psize_t): size_t;
var
  srcSize: size_t;
  unpackSize: size_t;
  blocks: PFL2_blockDecMt;
  thread: size_t;
  pos: size_t;
  inf: LZMA2_chunk;
  chunkType: LZMA2_parseRes;
  res: size_t;
  srcp, dstp: PByte;
begin
  srcSize := srcLen^;
  srcLen^ := 0;
  srcp := PByte(src);
  dstp := PByte(dst);

  FL2_resetMtBlocks(dctx);

  unpackSize := 0;
  blocks := dctx^.blocks;
  thread := 0;
  pos := 0;
  while pos < srcSize do
  begin
    chunkType := LZMA2_parseInput(srcp, pos, NativeInt(srcSize - pos), @inf);

    { All src data must be in memory so CHUNK_MORE_DATA is an error }
    if (chunkType = CHUNK_ERROR) or (chunkType = CHUNK_MORE_DATA) then
      Exit(FL2_ERROR(FL2_error_corruption_detected));

    { CHUNK_DICT_RESET signals block completion except at pos 0 }
    if (pos = 0) and (chunkType = CHUNK_DICT_RESET) then
      chunkType := CHUNK_CONTINUE;

    if (chunkType = CHUNK_DICT_RESET) or (chunkType = CHUNK_FINAL) then
    begin
      if chunkType = CHUNK_FINAL then
      begin
        { The finish value will be passed to the decoder }
        blocks[thread].finish := LZMA_FINISH_END;
        { CHUNK_FINAL means a single 0 byte }
        Inc(blocks[thread].packSize);
      end;
      { Move to the next thread. Decoding begins if all threads are used. }
      Inc(thread);
    end;
    if (chunkType = CHUNK_FINAL) or
       ((chunkType = CHUNK_DICT_RESET) and (thread = dctx^.nbThreads)) then
    begin
      res := FL2_decompressCtxBlocksMt(dctx, srcp, dstp, dstCapacity, thread);
      if FL2_isError(res) then
        Exit(res);

      unpackSize := unpackSize + res;
      { Store the unpack size in decoder 0 where it would be in single thread }
      dctx^.dec.dic_pos := unpackSize;
      { Input used is the end of data consumed by the last thread }
      srcLen^ := srcLen^ + blocks[thread - 1].packPos +
                 blocks[thread - 1].packSize;

      if chunkType = CHUNK_FINAL then
        Exit(size_t(Ord(LZMA_STATUS_FINISHED)));

      { Only executed at a dict reset. pos is the location of the reset. }
      srcp := srcp + pos;
      srcSize := srcSize - pos;
      dstp := dstp + res;
      dstCapacity := dstCapacity - res;
      pos := 0;
      thread := 0;

      FL2_resetMtBlocks(dctx);
    end
    else
    begin
      { Not the end or a dict reset, so add it to the current block }
      blocks[thread].packSize := blocks[thread].packSize + inf.pack_size;
      blocks[thread].unpackSize := blocks[thread].unpackSize + inf.unpack_size;
      pos := pos + inf.pack_size;
    end;
  end;
  Result := FL2_ERROR(FL2_error_srcSize_wrong);
end;

function FL2_initDCtx(dctx: PFL2_DCtx; prop: Byte): size_t;
begin
  if (prop and FL2_LZMA_PROP_MASK) > 40 then
    Exit(FL2_ERROR(FL2_error_corruption_detected));

  dctx^.lzma2prop := prop;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_decompressDCtx(dctx: PFL2_DCtx; dst: Pointer; dstCapacity: size_t;
  const src: Pointer; srcSize: size_t): size_t;
var
  prop: Byte;
  srcBuf: PByte;
  doHash: Byte;
  srcPos: size_t;
  dicPos: size_t;
  res: size_t;
  hash: U32;
begin
  prop := dctx^.lzma2prop;
  srcBuf := PByte(src);

  if prop = LZMA2_PROP_UNINITIALIZED then
  begin
    prop := PByte(src)^;
    Inc(srcBuf);
    Dec(srcSize);
  end;

  doHash := prop shr FL2_PROP_HASH_BIT;
  prop := prop and FL2_LZMA_PROP_MASK;

  srcPos := srcSize;
  dicPos := 0;

  if dctx^.blocks <> nil then
  begin
    dctx^.lzma2prop := prop;
    res := FL2_decompressDCtxMt(dctx, dst, dstCapacity, srcBuf, @srcPos);
  end
  else
  begin
    res := LZMA2_initDecoder(@dctx^.dec, prop, PByte(dst), dstCapacity);
    if FL2_isError(res) then
      Exit(res);

    dicPos := dctx^.dec.dic_pos;

    res := LZMA2_decodeToDic(@dctx^.dec, dstCapacity, srcBuf, @srcPos,
                             LZMA_FINISH_END);
  end;

  dctx^.lzma2prop := LZMA2_PROP_UNINITIALIZED;

  if FL2_isError(res) then
    Exit(res);
  { All src data must be in memory }
  if res = size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)) then
    Exit(FL2_ERROR(FL2_error_srcSize_wrong));

  dicPos := dctx^.dec.dic_pos - dicPos;

  if doHash <> 0 then
  begin
    if not Assigned(DICT_hashProvider.OneShot) then
      { The stream advertises a checksum but no hash provider is wired. Add
        FLZMA2.XXHash to the uses clause. Failing here is deliberate: silently
        skipping the check would accept corrupt data. }
      Exit(FL2_ERROR(FL2_error_parameter_unsupported));

    if srcSize - srcPos < XXHASH_SIZEOF then
      Exit(FL2_ERROR(FL2_error_srcSize_wrong));

    hash := MEM_readBE32(srcBuf + srcPos);
    if hash <> DICT_hashProvider.OneShot(dst, dicPos, 0) then
      Exit(FL2_ERROR(FL2_error_checksum_wrong));
  end;
  Result := dicPos;
end;

function FL2_decompressMt(dst: Pointer; dstCapacity: size_t;
  const src: Pointer; compressedSize: size_t; nbThreads: Cardinal): size_t;
var
  dctx: PFL2_DCtx;
  dSize: size_t;
begin
  dctx := FL2_createDCtxMt(nbThreads);
  if dctx = nil then
    Exit(FL2_ERROR(FL2_error_memory_allocation));

  dSize := FL2_decompressDCtx(dctx, dst, dstCapacity, src, compressedSize);

  FL2_freeDCtx(dctx);
  Result := dSize;
end;

function FL2_decompress(dst: Pointer; dstCapacity: size_t; const src: Pointer;
  compressedSize: size_t): size_t;
begin
  Result := FL2_decompressMt(dst, dstCapacity, src, compressedSize, 1);
end;

function FL2_estimateDCtxSize(nbThreads: Cardinal): size_t;
begin
  nbThreads := FL2_checkNbThreads(nbThreads);
  Result := SizeOf(FL2_DCtx) +
            size_t(nbThreads - 1) * (SizeOf(LZMA2_DCtx) + SizeOf(FL2_blockDecMt));
end;

end.
