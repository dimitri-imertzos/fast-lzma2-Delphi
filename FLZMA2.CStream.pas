unit FLZMA2.CStream;

{*
  Fast-LZMA2 -- pure Delphi port.

  Streaming compression API (FL2_CStream), translated from the streaming half
  of fl2_compress.c (Conor McCarthy). Dual-licensed BSD-style / GPLv2.

  ---------------------------------------------------------------------------
  HOW THE STREAM WORKS

  FL2_CStream is the same object as FL2_CCtx -- the C typedefs them to the
  same struct, and so does this port. What differs is the flow:

    * Input accumulates in DICT_buffer until it is full.
    * When full, the whole dictionary is compressed as one block, producing
      one output slice per encoder thread inside the match table.
    * Those slices are copied out to the caller's buffer in job order by
      FL2_copyCStreamOutput. Until every slice is drained no new compression
      can start, which is why most entry points here return
      "outThread < threadCount" -- non-zero means "output still pending,
      call me again".

  Two things follow from that, and both surprise people:

    1. FL2_compressStream can consume input without producing any output for
       a long time (a whole dictionary's worth), then produce a lot at once.
    2. The return value is NOT an error unless FL2_isError says so. Non-zero
       normally just means more output is waiting.

  The loop counter exists because a caller that keeps calling with a full
  output buffer and no input would otherwise spin forever; after FL2_MAX_LOOPS
  calls that change nothing, the stream cancels itself and returns
  FL2_error_buffer.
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
  FLZMA2.Common, FLZMA2.Pool, FLZMA2.DictBuffer, FLZMA2.RadixTypes,
  FLZMA2.RadixCore, FLZMA2.RadixMF, FLZMA2.Lzma2Types, FLZMA2.Lzma2EncCore,
  FLZMA2.Compress;

const
  FL2_MAX_LOOPS = 10;

type
  { The C typedefs FL2_CStream to the same struct as FL2_CCtx. }
  FL2_CStream = FL2_CCtx;
  PFL2_CStream = PFL2_CCtx;

  PFL2_dictBuffer = ^FL2_dictBuffer;
  FL2_dictBuffer = record
    dst: Pointer;
    size: size_t;
  end;

  PFL2_cBuffer = ^FL2_cBuffer;
  FL2_cBuffer = record
    src: Pointer;
    size: size_t;
  end;

function  FL2_createCStream: PFL2_CStream;
function  FL2_createCStreamMt(nbThreads: Cardinal; dualBuffer: Integer): PFL2_CStream;
procedure FL2_freeCStream(fcs: PFL2_CStream);

function FL2_initCStream(fcs: PFL2_CStream; compressionLevel: Integer): size_t;
function FL2_setCStreamTimeout(fcs: PFL2_CStream; timeout: Cardinal): size_t;

function FL2_CStream_setParameter(fcs: PFL2_CStream; param: FL2_cParameter;
  value: size_t): size_t;
function FL2_CStream_getParameter(fcs: PFL2_CStream;
  param: FL2_cParameter): size_t;

function FL2_compressStream(fcs: PFL2_CStream; output: PFL2_outBuffer;
  input: PFL2_inBuffer): size_t;
function FL2_flushStream(fcs: PFL2_CStream; output: PFL2_outBuffer): size_t;
function FL2_endStream(fcs: PFL2_CStream; output: PFL2_outBuffer): size_t;

function  FL2_copyCStreamOutput(fcs: PFL2_CStream; output: PFL2_outBuffer): size_t;
function  FL2_waitCStream(fcs: PFL2_CStream): size_t;
procedure FL2_cancelCStream(fcs: PFL2_CStream);
function  FL2_remainingOutputSize(const fcs: PFL2_CStream): size_t;
function  FL2_getCStreamProgress(const fcs: PFL2_CStream;
  outputSize: PUInt64): U64;

{ Zero-copy input path: hand the caller the dictionary buffer directly. }
function FL2_getDictionaryBuffer(fcs: PFL2_CStream; dict: PFL2_dictBuffer): size_t;
function FL2_updateDictionary(fcs: PFL2_CStream; addedSize: size_t): size_t;
function FL2_getNextCompressedBuffer(fcs: PFL2_CStream; cbuf: PFL2_cBuffer): size_t;

function FL2_getLevelParameters(compressionLevel: Integer; high: Integer;
  params: PFL2_compressionParameters): size_t;

implementation

function FL2_createCStream: PFL2_CStream;
begin
  Result := FL2_createCCtx_internal_pub(1, 0);
end;

function FL2_createCStreamMt(nbThreads: Cardinal;
  dualBuffer: Integer): PFL2_CStream;
begin
  Result := FL2_createCCtx_internal_pub(nbThreads, dualBuffer);
end;

procedure FL2_freeCStream(fcs: PFL2_CStream);
begin
  FL2_freeCCtx(fcs);
end;

function FL2_CStream_setParameter(fcs: PFL2_CStream; param: FL2_cParameter;
  value: size_t): size_t;
begin
  Result := FL2_CCtx_setParameter(fcs, param, value);
end;

function FL2_CStream_getParameter(fcs: PFL2_CStream;
  param: FL2_cParameter): size_t;
begin
  Result := FL2_CCtx_getParameter(fcs, param);
end;

function FL2_initCStream(fcs: PFL2_CStream; compressionLevel: Integer): size_t;
var
  buf: PDICT_buffer;
  dictSize: size_t;
  doHash: Integer;
  dictOverlap: size_t;
  res: size_t;
begin
  fcs^.endMarked := 0;
  fcs^.wroteProp := 0;
  fcs^.loopCount := 0;

  if compressionLevel > 0 then
  begin
    res := FL2_CCtx_setParameter(fcs, FL2_p_compressionLevel,
                                 size_t(compressionLevel));
    if FL2_isError(res) then
      Exit(res);
  end;

  buf := @fcs^.buf;
  dictSize := fcs^.params.rParams.dictionary_size;

  { Free unsuitable objects before reallocating anything new }
  if DICT_size(buf) < dictSize then
    DICT_destruct(buf);

  FL2_preBeginFrame(fcs, 0);

  doHash := Ord((fcs^.params.doXXH <> 0) and (fcs^.params.omitProp = 0));

  dictOverlap := OVERLAP_FROM_DICT_SIZE(fcs^.params.rParams.dictionary_size,
                                        fcs^.params.rParams.overlap_fraction);
  if DICT_init(buf, dictSize, dictOverlap,
               fcs^.params.cParams.reset_interval, doHash) <> 0 then
    Exit(FL2_ERROR(FL2_error_memory_allocation));

  res := FL2_beginFrame(fcs, 0);
  if FL2_isError(res) then
    Exit(res);

  Result := 0;
end;

function FL2_setCStreamTimeout(fcs: PFL2_CStream; timeout: Cardinal): size_t;
begin
  if timeout <> 0 then
  begin
    if fcs^.compressThread = nil then
    begin
      fcs^.compressThread := FL2POOL_create(1);
      if fcs^.compressThread = nil then
        Exit(FL2_ERROR(FL2_error_memory_allocation));
    end;
  end
  else if (DICT_async(@fcs^.buf) = 0) and (fcs^.dictMax = 0) then
  begin
    { Only free the thread if not dual buffering and compression not underway }
    FL2POOL_free(fcs^.compressThread);
    fcs^.compressThread := nil;
  end;
  fcs^.timeout := timeout;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_waitCStream(fcs: PFL2_CStream): size_t;
begin
  if FL2POOL_waitAll(fcs^.compressThread, fcs^.timeout) <> 0 then
    Exit(FL2_ERROR(FL2_error_timedOut));
  if FL2_isError(fcs^.asyncRes) then
    Exit(fcs^.asyncRes);
  Result := size_t(Ord(fcs^.outThread < fcs^.threadCount));
end;

procedure FL2_cancelCStream(fcs: PFL2_CStream);
begin
  if fcs^.compressThread <> nil then
  begin
    fcs^.canceled := 1;

    RMF_cancelBuild(fcs^.matchTable);
    FL2POOL_waitAll(fcs^.compressThread, 0);

    fcs^.canceled := 0;
  end;
  FL2_endFrame(fcs);
end;

function FL2_remainingOutputSize(const fcs: PFL2_CStream): size_t;
var
  cSize: size_t;
  u: size_t;
begin
  if FL2_isError(fcs^.asyncRes) then
    Exit(fcs^.asyncRes);

  cSize := 0;
  u := fcs^.outThread;
  while u < fcs^.threadCount do
  begin
    cSize := cSize + fcs^.jobs[u].cSize;
    Inc(u);
  end;
  Result := cSize;
end;

function FL2_compressStream_internal(fcs: PFL2_CStream;
  ending: Integer): size_t;
var
  buf: PDICT_buffer;
  streamProp: Integer;
  dictionarySize: size_t;
  res: size_t;
begin
  res := FL2_waitCStream(fcs);
  if FL2_isError(res) then
    Exit(res);

  buf := @fcs^.buf;

  { no compression can occur while compressed output exists }
  if (fcs^.outThread = fcs^.threadCount) and (DICT_hasUnprocessed(buf) <> 0) then
  begin
    fcs^.streamTotal := fcs^.streamTotal +
                        (fcs^.curBlock.&end - fcs^.curBlock.start);

    DICT_getBlock(buf, @fcs^.curBlock);

    streamProp := -1;

    if (fcs^.wroteProp = 0) and (fcs^.params.omitProp = 0) then
    begin
      { If the LZMA2 property byte is required and not already written, pass
        it to the compression function }
      if ending <> 0 then
        dictionarySize := MAX(fcs^.dictMax, fcs^.curBlock.&end)
      else
        dictionarySize := fcs^.params.rParams.dictionary_size;
      streamProp := FL2_getProp(fcs, dictionarySize);
      fcs^.wroteProp := 1;
    end;

    res := FL2_compressCurBlock(fcs, streamProp);
    if FL2_isError(res) then
      Exit(res);
  end;
  Result := size_t(Ord(FL2_error_no_error));
end;

{ Copy the compressed output stored in the match table buffer. One slice
  exists per thread. }
function FL2_copyCStreamOutput(fcs: PFL2_CStream;
  output: PFL2_outBuffer): size_t;
var
  outBuf, dstBuf: PByte;
  dstCapacity: size_t;
  toWrite: size_t;
begin
  while fcs^.outThread < fcs^.threadCount do
  begin
    outBuf := RMF_getTableAsOutputBuffer(fcs^.matchTable,
                fcs^.jobs[fcs^.outThread].block.start) + fcs^.outPos;
    dstBuf := PByte(output^.dst) + output^.pos;
    dstCapacity := output^.size - output^.pos;
    toWrite := fcs^.jobs[fcs^.outThread].cSize;

    toWrite := MIN(toWrite - fcs^.outPos, dstCapacity);

    Move(outBuf^, dstBuf^, toWrite);
    fcs^.outPos := fcs^.outPos + toWrite;
    output^.pos := output^.pos + toWrite;

    { If the slice is not flushed, the output is full }
    if fcs^.outPos < fcs^.jobs[fcs^.outThread].cSize then
      Exit(1);

    fcs^.outPos := 0;
    Inc(fcs^.outThread);
  end;
  Result := 0;
end;

function FL2_compressStream_input(fcs: PFL2_CStream;
  input: PFL2_inBuffer): size_t;
var
  buf: PDICT_buffer;
  res: size_t;
begin
  if FL2_isError(fcs^.asyncRes) then
    Exit(fcs^.asyncRes);

  buf := @fcs^.buf;

  while input^.pos < input^.size do
  begin
    { read input until the buffer(s) are full }
    if DICT_needShift(buf) <> 0 then
    begin
      { cannot shift single dict during compression }
      if DICT_async(buf) = 0 then
      begin
        res := FL2_waitCStream(fcs);
        if FL2_isError(res) then
          Exit(res);
      end;
      DICT_shift(buf);
    end;

    if FL2_isError(fcs^.asyncRes) then
      Exit(fcs^.asyncRes);

    DICT_put(buf, input);

    if DICT_availSpace(buf) = 0 then
    begin
      { break if the compressor is not available }
      if fcs^.outThread < fcs^.threadCount then
        Break;

      res := FL2_compressStream_internal(fcs, 0);
      if FL2_isError(res) then
        Exit(res);
    end;

    if FL2_isError(fcs^.asyncRes) then
      Exit(fcs^.asyncRes);
  end;

  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_loopCheck(fcs: PFL2_CStream; unchanged: Boolean): size_t;
begin
  if unchanged then
  begin
    Inc(fcs^.loopCount);
    if fcs^.loopCount > FL2_MAX_LOOPS then
    begin
      FL2_cancelCStream(fcs);
      Exit(FL2_ERROR(FL2_error_buffer));
    end;
  end
  else
    fcs^.loopCount := 0;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_compressStream(fcs: PFL2_CStream; output: PFL2_outBuffer;
  input: PFL2_inBuffer): size_t;
var
  prevIn, prevOut: size_t;
  res: size_t;
begin
  if fcs^.lockParams = 0 then
    Exit(FL2_ERROR(FL2_error_init_missing));

  prevIn := input^.pos;
  if output <> nil then
    prevOut := output^.pos
  else
    prevOut := 0;

  if (output <> nil) and (fcs^.outThread < fcs^.threadCount) then
    FL2_copyCStreamOutput(fcs, output);

  res := FL2_compressStream_input(fcs, input);
  if FL2_isError(res) then
    Exit(res);

  if (output <> nil) and (fcs^.outThread < fcs^.threadCount) then
    FL2_copyCStreamOutput(fcs, output);

  res := FL2_loopCheck(fcs, (prevIn = input^.pos) and
                            ((output = nil) or (prevOut = output^.pos)));
  if FL2_isError(res) then
    Exit(res);

  Result := size_t(Ord(fcs^.outThread < fcs^.threadCount));
end;

function FL2_getDictionaryBuffer(fcs: PFL2_CStream;
  dict: PFL2_dictBuffer): size_t;
var
  buf: PDICT_buffer;
  res: size_t;
begin
  if fcs^.lockParams = 0 then
    Exit(FL2_ERROR(FL2_error_init_missing));

  if FL2_isError(fcs^.asyncRes) then
    Exit(fcs^.asyncRes);

  buf := @fcs^.buf;

  if (DICT_availSpace(buf) = 0) and (DICT_hasUnprocessed(buf) <> 0) then
  begin
    res := FL2_compressStream_internal(fcs, 0);
    if FL2_isError(res) then
      Exit(res);
  end;

  if (DICT_needShift(buf) <> 0) and (DICT_async(buf) = 0) then
  begin
    res := FL2_waitCStream(fcs);
    if FL2_isError(res) then
      Exit(res);
  end;

  dict^.size := DICT_get(buf, dict^.dst);

  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_updateDictionary(fcs: PFL2_CStream; addedSize: size_t): size_t;
var
  res: size_t;
begin
  if DICT_update(@fcs^.buf, addedSize) <> 0 then
  begin
    res := FL2_compressStream_internal(fcs, 0);
    if FL2_isError(res) then
      Exit(res);
  end;

  Result := size_t(Ord(fcs^.outThread < fcs^.threadCount));
end;

function FL2_getNextCompressedBuffer(fcs: PFL2_CStream;
  cbuf: PFL2_cBuffer): size_t;
var
  res: size_t;
begin
  cbuf^.src := nil;
  cbuf^.size := 0;

  res := FL2_waitCStream(fcs);
  if FL2_isError(res) then
    Exit(res);

  if fcs^.outThread < fcs^.threadCount then
  begin
    cbuf^.src := RMF_getTableAsOutputBuffer(fcs^.matchTable,
                   fcs^.jobs[fcs^.outThread].block.start) + fcs^.outPos;
    cbuf^.size := fcs^.jobs[fcs^.outThread].cSize - fcs^.outPos;
    Inc(fcs^.outThread);
    fcs^.outPos := 0;
  end;
  Result := cbuf^.size;
end;

function FL2_getCStreamProgress(const fcs: PFL2_CStream;
  outputSize: PUInt64): U64;
var
  encodeSize: U64;
begin
  if outputSize <> nil then
    outputSize^ := fcs^.streamCsize + U64(Cardinal(fcs^.progressOut));

  encodeSize := fcs^.curBlock.&end - fcs^.curBlock.start;

  if (fcs^.progressIn = 0) and (fcs^.curBlock.&end <> 0) then
    Result := fcs^.streamTotal +
      ((U64(fcs^.matchTable^.progress) * encodeSize div fcs^.curBlock.&end *
        fcs^.rmfWeight) shr 4)
  else
    Result := fcs^.streamTotal + ((U64(fcs^.rmfWeight) * encodeSize) shr 4) +
      ((U64(Cardinal(fcs^.progressIn)) * fcs^.encWeight) shr 4);
end;

{ Write the properties byte (if required), the end marker and the hash into
  the output buffer. }
procedure FL2_writeEnd(fcs: PFL2_CStream);
var
  thread: size_t;
  dst: PByte;
  pos: size_t;
begin
  thread := fcs^.threadCount - 1;
  if fcs^.outThread = fcs^.threadCount then
  begin
    fcs^.outThread := 0;
    fcs^.threadCount := 1;
    fcs^.jobs[0].cSize := 0;
    thread := 0;
  end;
  dst := RMF_getTableAsOutputBuffer(fcs^.matchTable,
           fcs^.jobs[thread].block.start) + fcs^.jobs[thread].cSize;

  pos := 0;

  if (fcs^.wroteProp = 0) and (fcs^.params.omitProp = 0) then
  begin
    { no compression occurred }
    dst[pos] := FL2_getProp(fcs, 0);
    Inc(pos);
    fcs^.wroteProp := 1;
  end;

  dst[pos] := LZMA2_END_MARKER;
  Inc(pos);

  if (fcs^.params.doXXH <> 0) and (fcs^.params.omitProp = 0) then
  begin
    MEM_writeBE32(dst + pos, DICT_getDigest(@fcs^.buf));
    pos := pos + XXHASH_SIZEOF;
  end;

  fcs^.jobs[thread].cSize := fcs^.jobs[thread].cSize + pos;
  fcs^.endMarked := 1;

  FL2_endFrame(fcs);
end;

function FL2_flushStream_internal(fcs: PFL2_CStream; ending: Integer): size_t;
var
  res: size_t;
begin
  if FL2_isError(fcs^.asyncRes) then
    Exit(fcs^.asyncRes);

  res := FL2_compressStream_internal(fcs, ending);
  if FL2_isError(res) then
    Exit(res);

  Result := size_t(Ord(fcs^.outThread < fcs^.threadCount));
end;

function FL2_flushStream(fcs: PFL2_CStream; output: PFL2_outBuffer): size_t;
var
  prevOut: size_t;
  res, lc: size_t;
begin
  if fcs^.lockParams = 0 then
    Exit(FL2_ERROR(FL2_error_init_missing));

  if output <> nil then
    prevOut := output^.pos
  else
    prevOut := 0;

  if (output <> nil) and (fcs^.outThread < fcs^.threadCount) then
    FL2_copyCStreamOutput(fcs, output);

  res := FL2_flushStream_internal(fcs, 0);
  if FL2_isError(res) then
    Exit(res);

  if (output <> nil) and (res <> 0) then
  begin
    FL2_copyCStreamOutput(fcs, output);
    res := size_t(Ord(fcs^.outThread < fcs^.threadCount));
  end;

  lc := FL2_loopCheck(fcs, (output <> nil) and (prevOut = output^.pos));
  if FL2_isError(lc) then
    Exit(lc);

  Result := res;
end;

function FL2_endStream(fcs: PFL2_CStream; output: PFL2_outBuffer): size_t;
var
  prevOut: size_t;
  res, lc: size_t;
begin
  if (fcs^.endMarked = 0) and (fcs^.lockParams = 0) then
    Exit(FL2_ERROR(FL2_error_init_missing));

  if output <> nil then
    prevOut := output^.pos
  else
    prevOut := 0;

  if (output <> nil) and (fcs^.outThread < fcs^.threadCount) then
    FL2_copyCStreamOutput(fcs, output);

  res := FL2_flushStream_internal(fcs, 1);
  if FL2_isError(res) then
    Exit(res);

  res := FL2_waitCStream(fcs);
  if FL2_isError(res) then
    Exit(res);

  if (fcs^.endMarked = 0) and (DICT_hasUnprocessed(@fcs^.buf) = 0) then
  begin
    FL2_writeEnd(fcs);
    res := 1;
  end;

  if (output <> nil) and (res <> 0) then
  begin
    FL2_copyCStreamOutput(fcs, output);
    if (fcs^.outThread < fcs^.threadCount) or
       (DICT_hasUnprocessed(@fcs^.buf) <> 0) then
      res := 1
    else
      res := 0;
  end;

  lc := FL2_loopCheck(fcs, (output <> nil) and (prevOut = output^.pos));
  if FL2_isError(lc) then
    Exit(lc);

  Result := res;
end;

function FL2_getLevelParameters(compressionLevel: Integer; high: Integer;
  params: PFL2_compressionParameters): size_t;
begin
  if high <> 0 then
  begin
    if (compressionLevel < 0) or (compressionLevel > FL2_MAX_HIGH_CLEVEL) then
      Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
    params^ := FL2_highCParametersTable(compressionLevel);
  end
  else
  begin
    if (compressionLevel < 0) or (compressionLevel > FL2_MAX_CLEVEL) then
      Exit(FL2_ERROR(FL2_error_parameter_outOfBound));
    params^ := FL2_defaultCParametersTable(compressionLevel);
  end;
  Result := size_t(Ord(FL2_error_no_error));
end;

end.
