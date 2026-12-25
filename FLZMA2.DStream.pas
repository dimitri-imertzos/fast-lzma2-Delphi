unit FLZMA2.DStream;

{*
  Fast-LZMA2 -- pure Delphi port.

  Streaming decompression API (FL2_DStream), translated from the streaming
  half of fl2_decompress.c (Conor McCarthy). Dual-licensed BSD-style / GPLv2.

  ---------------------------------------------------------------------------
  SCOPE

  This is the single-threaded streaming decoder, which is the path
  FL2_createDStream() selects and the one an archiver stream class needs.
  The multithreaded streaming decoder (FL2_decMt, its input-buffer node chain
  and block scheduler -- roughly 550 lines of fl2_decompress.c) is NOT ported.
  FL2_createDStreamMt therefore behaves like FL2_createDStream: correct
  output, single-threaded speed. It is flagged at that function rather than
  hidden.

  Whole-buffer MT decompression IS available -- FL2_decompressMt in
  FLZMA2.Decompress does split at dictionary resets across threads.

  ---------------------------------------------------------------------------
  THE OVERLAP BUFFER

  LZMA2_decodeToBuf needs at least LZMA_REQUIRED_INPUT_MAX bytes available to
  make progress in LZMA_FINISH_ANY mode. A caller feeding a few bytes at a
  time would otherwise stall forever. So when the decoder is mid-stream and
  fewer than that many bytes remain, the tail is copied into fds.overlap and
  prepended to the next call. This is why input->pos can advance while
  output->pos does not.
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
  LZMA_OVERLAP_SIZE = LZMA_REQUIRED_INPUT_MAX * 2;

type
  FL2_decStage = (
    FL2DEC_STAGE_INIT,
    FL2DEC_STAGE_DECOMP,
    FL2DEC_STAGE_HASH,
    FL2DEC_STAGE_FINISHED
  );

  PFL2_DStream = ^FL2_DStream;
  FL2_DStream = record
    decompressThread: PFL2POOL_ctx;
    dec: LZMA2_DCtx;
    asyncOutput: PFL2_outBuffer;
    asyncInput: PFL2_inBuffer;
    asyncRes: size_t;
    streamTotal: U64;
    overlapSize: size_t;
    progress: FL2_atomic;
    timeout: Cardinal;
    xxh: Pointer;                                { hash state, or nil }
    xxhIn: array[0..XXHASH_SIZEOF - 1] of Byte;  { canonical digest read in }
    xxhPos: size_t;
    stage: FL2_decStage;
    doHash: Byte;
    loopCount: Byte;
    wait: Byte;
    overlap: array[0..LZMA_OVERLAP_SIZE - 1] of Byte;
  end;

function  FL2_createDStream: PFL2_DStream;
function  FL2_createDStreamMt(nbThreads: Cardinal): PFL2_DStream;
function  FL2_freeDStream(fds: PFL2_DStream): size_t;

function FL2_initDStream(fds: PFL2_DStream): size_t;
function FL2_initDStream_withProp(fds: PFL2_DStream; prop: Byte): size_t;
function FL2_setDStreamTimeout(fds: PFL2_DStream; timeout: Cardinal): size_t;
procedure FL2_setDStreamMemoryLimitMt(fds: PFL2_DStream; limit: size_t);

function FL2_decompressStream(fds: PFL2_DStream; output: PFL2_outBuffer;
  input: PFL2_inBuffer): size_t;

function  FL2_waitDStream(fds: PFL2_DStream): size_t;
procedure FL2_cancelDStream(fds: PFL2_DStream);
function  FL2_getDStreamProgress(const fds: PFL2_DStream): U64;

function FL2_estimateDStreamSize(dictSize: size_t; nbThreads: Cardinal): size_t;

implementation

procedure FL2_resetDStream(fds: PFL2_DStream);
begin
  fds^.stage := FL2DEC_STAGE_INIT;
  fds^.asyncRes := 0;
  fds^.streamTotal := 0;
  fds^.overlapSize := 0;
  fds^.progress := 0;
  fds^.xxhPos := 0;
  fds^.loopCount := 0;
  fds^.wait := 0;
end;

function FL2_createDStreamMt(nbThreads: Cardinal): PFL2_DStream;
var
  fds: PFL2_DStream;
begin
  { The MT streaming decoder is not ported; see the note at the top of this
    unit. nbThreads is validated and otherwise ignored, so this behaves as a
    correct single-threaded stream. }
  FL2_checkNbThreads(nbThreads);

  fds := PFL2_DStream(FL2_malloc(SizeOf(FL2_DStream)));
  if fds = nil then
    Exit(nil);

  FillChar(fds^, SizeOf(FL2_DStream), 0);
  LZMA_constructDCtx(@fds^.dec);

  FL2_resetDStream(fds);
  fds^.timeout := 0;
  fds^.decompressThread := nil;
  fds^.xxh := nil;
  fds^.doHash := 0;

  Result := fds;
end;

function FL2_createDStream: PFL2_DStream;
begin
  Result := FL2_createDStreamMt(1);
end;

function FL2_freeDStream(fds: PFL2_DStream): size_t;
begin
  if fds <> nil then
  begin
    LZMA_destructDCtx(@fds^.dec);
    FL2POOL_free(fds^.decompressThread);
    if (fds^.xxh <> nil) and Assigned(DICT_hashProvider.FreeState) then
      DICT_hashProvider.FreeState(fds^.xxh);
    FL2_free(fds);
  end;
  Result := 0;
end;

procedure FL2_setDStreamMemoryLimitMt(fds: PFL2_DStream; limit: size_t);
begin
  { Only meaningful for the MT streaming decoder, which is not ported.
    Accepted and ignored so callers need no conditional code. }
end;

function FL2_initDStream(fds: PFL2_DStream): size_t;
begin
  if fds^.wait <> 0 then
    Exit(FL2_ERROR(FL2_error_stage_wrong));

  FL2_resetDStream(fds);
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_setDStreamTimeout(fds: PFL2_DStream; timeout: Cardinal): size_t;
begin
  { decompressThread is only used if a timeout is specified }
  if timeout <> 0 then
  begin
    if fds^.decompressThread = nil then
    begin
      fds^.decompressThread := FL2POOL_create(1);
      if fds^.decompressThread = nil then
        Exit(FL2_ERROR(FL2_error_memory_allocation));
    end;
  end
  else if fds^.wait = 0 then
  begin
    { Only free the thread if decompression is not underway }
    FL2POOL_free(fds^.decompressThread);
    fds^.decompressThread := nil;
  end;
  fds^.timeout := timeout;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_waitDStream(fds: PFL2_DStream): size_t;
begin
  if FL2POOL_waitAll(fds^.decompressThread, fds^.timeout) <> 0 then
    Exit(FL2_ERROR(FL2_error_timedOut));
  { decompressThread writes the result into asyncRes before sleeping }
  Result := fds^.asyncRes;
end;

procedure FL2_cancelDStream(fds: PFL2_DStream);
begin
  { With no MT decoder there is no in-flight state to unwind; the async
    wrapper thread is simply drained. }
  if fds^.decompressThread <> nil then
    FL2POOL_waitAll(fds^.decompressThread, 0);
end;

function FL2_getDStreamProgress(const fds: PFL2_DStream): U64;
begin
  Result := fds^.streamTotal + U64(Cardinal(fds^.progress));
end;

function FL2_initDStream_prop(fds: PFL2_DStream; prop: Byte): size_t;
var
  res: size_t;
begin
  fds^.doHash := prop shr FL2_PROP_HASH_BIT;
  prop := prop and FL2_LZMA_PROP_MASK;

  res := LZMA2_initDecoder(@fds^.dec, prop, nil, 0);
  if FL2_isError(res) then
    Exit(res);

  if fds^.doHash <> 0 then
  begin
    if not Assigned(DICT_hashProvider.CreateState) then
      { Stream advertises a checksum but no provider is wired. Add
        FLZMA2.XXH32 to the uses clause. Failing loudly beats accepting
        unverified data. }
      Exit(FL2_ERROR(FL2_error_parameter_unsupported));
    if fds^.xxh = nil then
    begin
      fds^.xxh := DICT_hashProvider.CreateState();
      if fds^.xxh = nil then
        Exit(FL2_ERROR(FL2_error_memory_allocation));
    end;
    DICT_hashProvider.Reset(fds^.xxh, 0);
  end;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_initDStream_withProp(fds: PFL2_DStream; prop: Byte): size_t;
var
  res: size_t;
begin
  res := FL2_initDStream(fds);
  if FL2_isError(res) then
    Exit(res);
  res := FL2_initDStream_prop(fds, prop);
  if FL2_isError(res) then
    Exit(res);
  fds^.stage := FL2DEC_STAGE_DECOMP;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_decompressInput(fds: PFL2_DStream; output: PFL2_outBuffer;
  input: PFL2_inBuffer): size_t;
var
  destSize, srcSize: size_t;
  res: size_t;
begin
  if fds^.stage = FL2DEC_STAGE_DECOMP then
  begin
    destSize := output^.size - output^.pos;
    srcSize := input^.size - input^.pos;
    res := LZMA2_decodeToBuf(@fds^.dec, PByte(output^.dst) + output^.pos,
             @destSize, PByte(input^.src) + input^.pos, @srcSize,
             LZMA_FINISH_ANY);

    if fds^.doHash <> 0 then
      DICT_hashProvider.Update(fds^.xxh, PByte(output^.dst) + output^.pos,
                               destSize);

    FL2_atomic_add(fds^.progress, FL2_atomic(destSize));

    output^.pos := output^.pos + destSize;
    input^.pos := input^.pos + srcSize;

    if FL2_isError(res) then
      Exit(res);
    if res = size_t(Ord(LZMA_STATUS_FINISHED)) then
    begin
      if fds^.doHash <> 0 then
        fds^.stage := FL2DEC_STAGE_HASH
      else
        fds^.stage := FL2DEC_STAGE_FINISHED;
    end;
  end;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_decompressOverlappedInput(fds: PFL2_DStream;
  output: PFL2_outBuffer; input: PFL2_inBuffer): size_t;
var
  toRead: size_t;
  temp: FL2_inBuffer;
  res: size_t;
begin
  if fds^.overlapSize <> 0 then
  begin
    toRead := MIN(input^.size - input^.pos,
                  size_t(LZMA_OVERLAP_SIZE) - fds^.overlapSize);
    Move((PByte(input^.src) + input^.pos)^,
         (PByte(@fds^.overlap[0]) + fds^.overlapSize)^, toRead);
    temp.src := @fds^.overlap[0];
    temp.size := fds^.overlapSize + toRead;
    temp.pos := 0;
    res := FL2_decompressInput(fds, output, @temp);
    if FL2_isError(res) then
      Exit(res);
    if temp.pos >= fds^.overlapSize then
    begin
      input^.pos := input^.pos + (temp.pos - fds^.overlapSize);
      fds^.overlapSize := 0;
    end
    else
    begin
      fds^.overlapSize := fds^.overlapSize - temp.pos;
      Move((PByte(@fds^.overlap[0]) + temp.pos)^, fds^.overlap[0],
           fds^.overlapSize);
    end;
  end;
  if input^.pos = input^.size then
    Exit(size_t(Ord(FL2_error_no_error)));

  if fds^.overlapSize = 0 then
  begin
    res := FL2_decompressInput(fds, output, input);
    if FL2_isError(res) then
      Exit(res);
  end;

  toRead := input^.size - input^.pos;
  { More input needed if not finished, output not full and input is below the
    minimum. Safe to take all input because the stream will be beyond the
    decomp stage if the terminator is present. }
  if (fds^.stage = FL2DEC_STAGE_DECOMP) and (output^.pos < output^.size) and
     (toRead <= LZMA_REQUIRED_INPUT_MAX) then
  begin
    toRead := MIN(toRead, size_t(LZMA_OVERLAP_SIZE) - fds^.overlapSize);
    Move((PByte(input^.src) + input^.pos)^,
         (PByte(@fds^.overlap[0]) + fds^.overlapSize)^, toRead);
    input^.pos := input^.pos + toRead;
    fds^.overlapSize := fds^.overlapSize + toRead;
  end;
  Result := size_t(Ord(FL2_error_no_error));
end;

function FL2_decompressStream_blocking(fds: PFL2_DStream;
  output: PFL2_outBuffer; input: PFL2_inBuffer): size_t;
var
  prevOut, prevIn: size_t;
  prop: Byte;
  res: size_t;
  toRead: size_t;
  hash: U32;
begin
  prevOut := output^.pos;
  prevIn := input^.pos;

  if input^.pos < input^.size then
  begin
    if fds^.stage = FL2DEC_STAGE_INIT then
    begin
      prop := PByte(input^.src)[input^.pos];
      Inc(input^.pos);
      res := FL2_initDStream_prop(fds, prop);
      if FL2_isError(res) then
        Exit(res);
      fds^.stage := FL2DEC_STAGE_DECOMP;
    end;

    res := FL2_decompressOverlappedInput(fds, output, input);
    if FL2_isError(res) then
      Exit(res);

    if fds^.stage = FL2DEC_STAGE_HASH then
    begin
      if fds^.overlapSize <> 0 then
      begin
        { Must copy buffered data before using input }
        toRead := MIN(size_t(XXHASH_SIZEOF) - fds^.xxhPos, fds^.overlapSize);
        Move(fds^.overlap[0], (PByte(@fds^.xxhIn[0]) + fds^.xxhPos)^, toRead);
        fds^.xxhPos := fds^.xxhPos + toRead;
        fds^.overlapSize := 0;
      end;
      toRead := MIN(size_t(XXHASH_SIZEOF) - fds^.xxhPos,
                    input^.size - input^.pos);
      Move((PByte(input^.src) + input^.pos)^,
           (PByte(@fds^.xxhIn[0]) + fds^.xxhPos)^, toRead);
      input^.pos := input^.pos + toRead;
      fds^.xxhPos := fds^.xxhPos + toRead;
      if fds^.xxhPos = XXHASH_SIZEOF then
      begin
        hash := MEM_readBE32(@fds^.xxhIn[0]);
        if hash <> DICT_hashProvider.Digest(fds^.xxh) then
          Exit(FL2_ERROR(FL2_error_checksum_wrong));
        fds^.stage := FL2DEC_STAGE_FINISHED;
      end;
    end;
  end;

  if (fds^.stage <> FL2DEC_STAGE_FINISHED) and (prevOut = output^.pos) and
     (prevIn = input^.pos) then
  begin
    { No progress was made }
    Inc(fds^.loopCount);
    if fds^.loopCount > 2 then
    begin
      FL2_cancelDStream(fds);
      Exit(FL2_ERROR(FL2_error_buffer));
    end;
  end
  else
    fds^.loopCount := 0;

  if fds^.stage = FL2DEC_STAGE_FINISHED then
    Result := 0
  else
    Result := 1;
end;

{ FL2POOL_function type }
procedure FL2_decompressStream_async(jobDescription: Pointer; n: NativeInt);
var
  fds: PFL2_DStream;
begin
  fds := PFL2_DStream(jobDescription);
  fds^.asyncRes := FL2_decompressStream_blocking(fds, fds^.asyncOutput,
                                                 fds^.asyncInput);
  fds^.wait := 0;
end;

function FL2_decompressStream(fds: PFL2_DStream; output: PFL2_outBuffer;
  input: PFL2_inBuffer): size_t;
var
  res: size_t;
begin
  fds^.streamTotal := fds^.streamTotal + U64(Cardinal(fds^.progress));
  fds^.progress := 0;

  if fds^.decompressThread <> nil then
  begin
    { Calling FL2_decompressStream() while waiting for decompressThread to
      fall idle is not allowed }
    if fds^.wait <> 0 then
      Exit(FL2_ERROR(FL2_error_stage_wrong));

    fds^.asyncOutput := output;
    fds^.asyncInput := input;
    { FL2_decompressStream_async resets fds^.wait upon completion }
    fds^.wait := 1;

    FL2POOL_add(fds^.decompressThread, FL2_decompressStream_async, fds, 0);

    { Wait for completion or a timeout }
    res := FL2_waitDStream(fds);
    if FL2_isError(res) then
      Exit(res);

    Result := fds^.asyncRes;
  end
  else
    Result := FL2_decompressStream_blocking(fds, output, input);
end;

function FL2_estimateDStreamSize(dictSize: size_t;
  nbThreads: Cardinal): size_t;
begin
  FL2_checkNbThreads(nbThreads);
  Result := LZMA2_decMemoryUsage(dictSize);
end;

end.
