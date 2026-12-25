unit LibFLZMA2;

{*
  Fast-LZMA2 for Delphi -- native version.

  This is a drop-in replacement for the original LibFLZMA2.pas. The public
  surface is unchanged:

      TFLZMA2CompressParams
      TFLZMACompressStream / TFLZMADecompressStream
      FLZMA2CompStream / Fastlzma2Compress
      FLZMA2Decompress / FLZMA2CompBuffer

  What changed:

  * All the $L link directives for the .obj/.o files, and every `external`
    declaration, are gone. The codec is now the pure Delphi FLZMA2.* units.
  * The libc dependency is gone with them -- it existed only to satisfy the
    C objects' runtime references.
  * The Win32 branch is gone. The native port targets Win64 only.
  * The C-runtime glue at the bottom of the old unit (__chkstk_noalloc,
    __inlineInterlockedAdd, __beginthreadex, UTIL_countPhysicalCores,
    RMF_recurseListChunk) has no purpose now and is removed.

  ---------------------------------------------------------------------------
  THREE BUGS FIXED FROM THE ORIGINAL -- read these before comparing files

  1. `Res < 0` never fired. The C API returns an UNSIGNED size_t in which an
     error is a very large value, so a signed "< 0" test can never be true and
     every compression error was silently swallowed. Now tested with
     FL2_isError().

  2. TFLZMADecompressStream.Destroy called FL2_freeDCtx on a handle created by
     FL2_createDStream. FL2_DCtx and FL2_DStream are DIFFERENT structures --
     that call read a DStream's fields as if they were a DCtx's and freed
     whatever it found there. That is why the original had to wrap it in a
     bare `try..except`. It now calls FL2_freeDStream, and the except block is
     no longer needed. (TFLZMACompressStream had the mirror-image issue:
     FL2_freeCCtx on a CStream. That one was harmless because the C typedefs
     both to the same struct, but it is now correctly paired too.)

  3. The overlapFraction parameter was set a second time AFTER
     FL2_initCStream, unguarded, with FOverlap possibly -1. Post-init the
     stream rejects parameter changes (FL2_error_stage_wrong) and -1 widens to
     a huge size_t, so the call was a silent no-op either way. Removed.

  ---------------------------------------------------------------------------
  A NOTE ON RETURN VALUES

  FL2_compressStream / FL2_endStream / FL2_decompressStream return NON-ZERO to
  mean "output is still pending, call me again". That is not an error. Only
  FL2_isError() indicates failure. Getting this backwards is what produced bug
  1 above.

  ---------------------------------------------------------------------------
  MULTITHREADED DECOMPRESSION

  The multithreaded STREAMING decoder is not part of the native port, so
  FL2_createDStreamMt behaves as single-threaded (correct output, one thread).
  The thread-selection loop in TFLZMADecompressStream is retained so the
  memory-limit behaviour and the on-disk format are unchanged, but expect
  single-threaded decode speed from the stream classes.

  Multithreaded WHOLE-BUFFER decompression does work -- see FL2_decompressMt
  in FLZMA2.Decompress.
*}

interface

{$IFNDEF WIN64}
  {$MESSAGE ERROR 'LibFLZMA2 (native) targets Win64 only.'}
{$ENDIF}

uses
  Utils, Windows, System.SysUtils, System.Classes,
  FLZMA2.Common,
  FLZMA2.Compress,
  FLZMA2.Decompress,
  FLZMA2.CStream,
  FLZMA2.DStream,
  FLZMA2.XXH32;      { self-installing hash provider -- required for the
                       checksum FL2 writes into the stream }

type
  TFLZMA2CompressParams = packed record
    l: Cardinal;              // level
    d: Cardinal;              // dictionary size
    t: Cardinal;              // threads
    HighCompress: Boolean;
  end;

const
  FL2_DEC_MEM = Int64(1) shl 31;

type
  { Re-exported from FLZMA2.Common / FLZMA2.Compress so existing callers that
    reference LibFLZMA2.FL2_inBuffer, FL2_cParameter etc. keep compiling
    without change. These are aliases, not copies -- the layouts are the ones
    the codec actually uses. }
  size_t        = FLZMA2.Common.size_t;
  FL2_inBuffer  = FLZMA2.Common.FL2_inBuffer;
  PFL2_inBuffer = FLZMA2.Common.PFL2_inBuffer;
  FL2_outBuffer = FLZMA2.Common.FL2_outBuffer;
  PFL2_outBuffer= FLZMA2.Common.PFL2_outBuffer;
  FL2_cParameter = FLZMA2.Compress.FL2_cParameter;

const
  { Dictionary bounds, re-exported for callers that referenced them here.
    The parameter ENUMERATORS are not re-exported as constants -- that would
    shadow the real ones. The FL2_cParameter type alias above is enough for
    the qualified form your code already uses
    (FL2_cParameter.FL2_p_dictionarySize). If you want the unqualified names,
    add FLZMA2.Compress to that unit's uses clause. }
  FL2_DICTLOG_MIN  = FLZMA2.Compress.FL2_DICTLOG_MIN;
  FL2_DICTLOG_MAX  = FLZMA2.Compress.FL2_DICTLOG_MAX;
  FL2_DICTSIZE_MIN = FLZMA2.Compress.FL2_DICTSIZE_MIN;
  FL2_DICTSIZE_MAX = FLZMA2.Compress.FL2_DICTSIZE_MAX;

  FL2_BLOCK_OVERLAP_MIN = 0;
  FL2_BLOCK_OVERLAP_MAX = 14;

type
  TFLZMACompressStream = class(TStream)
  private const
    FBufferSize = 65536;
  private
    FCtx: PFL2_CStream;
    FThreads, FLevel, FDictionary, FOverlap: Integer;
    FHighCompress: Boolean;
    FOutput: TStream;
    FBuffer: array [0 .. FBufferSize - 1] of Byte;
    FInSize, FOutSize: Int64;
    FInitialized: Boolean;
    procedure EnsureInitialized;
    procedure DrainOutput(var Oup: FL2_outBuffer);
  public
    constructor Create(AOutput: TStream); overload;
    constructor Create(AOutput: TStream; Params: TFLZMA2CompressParams); overload;
    destructor Destroy; override;
    function Write(const Buffer; Count: LongInt): LongInt; override;
    procedure Flush;
    property Threads: Integer read FThreads write FThreads;
    property Level: Integer read FLevel write FLevel;
    property Dictionary: Integer read FDictionary write FDictionary;
    property HighCompress: Boolean read FHighCompress write FHighCompress;
    property Overlap: Integer read FOverlap write FOverlap;
    property InSize: Int64 read FInSize;
    property OutSize: Int64 read FOutSize;
  end;

  TFLZMADecompressStream = class(TStream)
  private const
    FBufferSize = 65536;
  private
    FCtx: PFL2_DStream;
    FThreads, FDictionary: Integer;
    FDecMem: Int64;
    FInp: FL2_inBuffer;
    FInput: TStream;
    FBuffer: array [0 .. FBufferSize - 1] of Byte;
    FInSize, FOutSize: Int64;
    FInitialized: Boolean;
    procedure EnsureInitialized;
  public
    constructor Create(AInput: TStream);
    destructor Destroy; override;
    function Read(var Buffer; Count: Integer): Integer; override;
    property Threads: Integer read FThreads write FThreads;
    property DecodeMemory: Int64 read FDecMem write FDecMem;
    property InSize: Int64 read FInSize;
    property OutSize: Int64 read FOutSize;
  end;

procedure FLZMA2CompStream(input, output: TStream; sSize: Int64;
  threads, lvl, dict: Cardinal);
procedure Fastlzma2Compress(AInput, AOutput: TStream; InSize: Int64;
  lz: TFLZMA2CompressParams);
procedure FLZMA2Decompress(const InputBuffer: TBytes;
  InputSize, OriginalSize: Int64; out OutputBuffer: TBytes);
function FLZMA2CompBuffer(InputBuffer: Pointer; InputSize: Int64;
  out OutputBuffer: Pointer; lvl: Cardinal): Int64;

implementation

{ ---------------------------------------------------------------------------
    Small helpers carried over unchanged
  --------------------------------------------------------------------------- }

procedure ClearConsoleLine;
var
  ConsoleHandle: THandle;
  ConsoleInfo: CONSOLE_SCREEN_BUFFER_INFO;
  Written: DWORD;
  LineLength: Integer;
  CursorPosition: COORD;
begin
  ConsoleHandle := GetStdHandle(STD_OUTPUT_HANDLE);

  if GetConsoleScreenBufferInfo(ConsoleHandle, ConsoleInfo) then
  begin
    LineLength := ConsoleInfo.dwSize.X;
    CursorPosition := ConsoleInfo.dwCursorPosition;

    CursorPosition.X := 0;
    SetConsoleCursorPosition(ConsoleHandle, CursorPosition);

    FillConsoleOutputCharacter(ConsoleHandle, ' ', LineLength,
      CursorPosition, Written);
    FillConsoleOutputAttribute(ConsoleHandle, ConsoleInfo.wAttributes,
      LineLength, CursorPosition, Written);

    SetConsoleCursorPosition(ConsoleHandle, CursorPosition);
  end;
end;

procedure UpdateProgress(sSize, TotalBytesProcessed, TotalCompressedSize: Double);
var
  Progress: Double;
  CompressionRatio: Double;
begin
  if sSize > 0 then
  begin
    Progress := (TotalBytesProcessed / sSize) * 100;
    ClearConsoleLine;
    System.Write(Format('Progress: %.2f%%', [Progress]));
    CompressionRatio := 0;
    if TotalBytesProcessed > 0 then
      CompressionRatio := (TotalCompressedSize / TotalBytesProcessed);
    CompressionRatio := CompressionRatio * 100;
    System.Write(Format(' | Compression Ratio: %.2f', [CompressionRatio]));
  end;
end;

function ReadBuffer2(AStream: TStream; var Buffer; Count: NativeInt): NativeInt;
var
  LReadCount: NativeInt;
begin
  Result := AStream.Read(Buffer, Count);
  if Result < 0 then
    Exit;

  while Result < Count do
  begin
    LReadCount := AStream.Read(PByte(PByte(@Buffer) + Result)^,
      (Count - Result));
    if LReadCount <= 0 then
      Exit
    else
      Inc(Result, LReadCount);
  end;
end;

{ Raise with the codec's own message rather than a bare number. }
procedure CheckFL2(res: size_t; const Context: string);
begin
  if FL2_isError(res) then
    raise Exception.CreateFmt('FLZMA2 %s: %s', [Context, FL2_getErrorName(res)]);
end;

{ ---------------------------------------------------------------------------
    Buffer helpers
  --------------------------------------------------------------------------- }

procedure FLZMA2Decompress(const InputBuffer: TBytes;
  InputSize, OriginalSize: Int64; out OutputBuffer: TBytes);
var
  Ctx: PFL2_DStream;
  Inp: FL2_inBuffer;
  Oup: FL2_outBuffer;
  Res: size_t;
begin
  if (InputSize <= 0) or (Length(InputBuffer) = 0) then
    raise Exception.Create('Invalid input for decompression.');

  if OriginalSize <= 0 then
    raise Exception.Create
      ('Original size must be known for FLZMA2 decompression.');

  Ctx := FL2_createDStream;
  if Ctx = nil then
    raise Exception.Create('Failed to create FLZMA2 decompression context.');
  try
    CheckFL2(FL2_initDStream(Ctx), 'init');

    SetLength(OutputBuffer, OriginalSize);

    Inp.src := @InputBuffer[0];
    Inp.size := InputSize;
    Inp.pos := 0;

    Oup.dst := @OutputBuffer[0];
    Oup.size := OriginalSize;
    Oup.pos := 0;

    while Inp.pos < Inp.size do
    begin
      Res := FL2_decompressStream(Ctx, @Oup, @Inp);
      CheckFL2(Res, 'decompression error');
      { Zero means the end marker was reached and the stream is complete. }
      if Res = 0 then
        Break;
    end;
  finally
    FL2_freeDStream(Ctx);
  end;
end;

function FLZMA2CompBuffer(InputBuffer: Pointer; InputSize: Int64;
  out OutputBuffer: Pointer; lvl: Cardinal): Int64;
var
  Ctx: PFL2_CStream;
  MaxCompressedSize: NativeUInt;
  Inp: FL2_inBuffer;
  Oup: FL2_outBuffer;
  Res: size_t;
begin
  if (InputBuffer = nil) or (InputSize <= 0) then
    raise Exception.Create('Invalid input buffer or size.');

  Ctx := FL2_createCStream;
  if Ctx = nil then
    raise Exception.Create('Failed to create FLZMA2 compression context');

  OutputBuffer := nil;
  try
    FL2_CStream_setParameter(Ctx, FL2_p_highCompression, size_t(1));
    FL2_CStream_setParameter(Ctx, FL2_p_compressionLevel, lvl);
    FL2_CStream_setParameter(Ctx, FL2_p_dictionarySize, size_t(InputSize));

    CheckFL2(FL2_initCStream(Ctx, Integer(lvl)), 'init');

    { FL2_compressBound accounts for chunk headers, the property byte, the
      end marker and the trailing checksum. The old +1/16+64 estimate could
      be too small for incompressible input. }
    MaxCompressedSize := FL2_compressBound(size_t(InputSize));
    GetMem(OutputBuffer, MaxCompressedSize);

    Inp.src := InputBuffer;
    Inp.size := InputSize;
    Inp.pos := 0;

    Oup.dst := OutputBuffer;
    Oup.size := MaxCompressedSize;
    Oup.pos := 0;

    while Inp.pos < Inp.size do
    begin
      Res := FL2_compressStream(Ctx, @Oup, @Inp);
      if FL2_isError(Res) then
      begin
        FreeMem(OutputBuffer);
        OutputBuffer := nil;
        raise Exception.CreateFmt('FLZMA2 compression error: %s',
          [FL2_getErrorName(Res)]);
      end;
    end;

    repeat
      Res := FL2_endStream(Ctx, @Oup);
      if FL2_isError(Res) then
      begin
        FreeMem(OutputBuffer);
        OutputBuffer := nil;
        raise Exception.CreateFmt('FLZMA2 end-stream error: %s',
          [FL2_getErrorName(Res)]);
      end;
    until Res = 0;

    Result := Oup.pos;
  finally
    FL2_freeCStream(Ctx);
  end;
end;

procedure FLZMA2CompStream(input, output: TStream; sSize: Int64;
  threads, lvl, dict: Cardinal);
var
  Buffer: Pointer;
  BufferSize: NativeUInt;
  Ctx: PFL2_CStream;
  Inp: FL2_inBuffer;
  Oup: FL2_outBuffer;
  Res: size_t;
  TotalBytesProcessed: Int64;
  TotalCompressedSize: Int64;
  LDict: Integer;

  procedure DoWrite;
  begin
    if Oup.pos > 0 then
    begin
      output.WriteBuffer(Oup.dst^, Oup.pos);
      Inc(TotalCompressedSize, Oup.pos);
      Oup.dst := Buffer;
      Oup.size := BufferSize;
      Oup.pos := 0;
      if sSize > 0 then
        UpdateProgress(sSize, TotalBytesProcessed, TotalCompressedSize);
    end;
  end;

begin
  BufferSize := 64 * 1024;
  TotalBytesProcessed := 0;
  TotalCompressedSize := 0;
  GetMem(Buffer, BufferSize);
  try
    if threads > 1 then
      Ctx := FL2_createCStreamMt(threads, 0)
    else
      Ctx := FL2_createCStream;
    if Ctx = nil then
      raise Exception.Create('Failed to create FLZMA2 compression context.');
    try
      FL2_CStream_setParameter(Ctx, FL2_p_highCompression, size_t(1));
      FL2_CStream_setParameter(Ctx, FL2_p_compressionLevel, lvl);
      FL2_CStream_setParameter(Ctx, FL2_p_dictionarySize, dict);

      CheckFL2(FL2_initCStream(Ctx, Integer(lvl)), 'init');

      LDict := Integer(FL2_CStream_getParameter(Ctx, FL2_p_dictionarySize));
      output.WriteBuffer(LDict, SizeOf(LDict));

      Oup.dst := Buffer;
      Oup.size := BufferSize;
      Oup.pos := 0;

      GetMem(Inp.src, BufferSize);
      try
        while True do
        begin
          Inp.size := ReadBuffer2(input, Inp.src^, BufferSize);
          if Inp.size = 0 then
            Break;
          Inp.pos := 0;
          Inc(TotalBytesProcessed, Inp.size);
          while Inp.pos < Inp.size do
          begin
            Res := FL2_compressStream(Ctx, @Oup, @Inp);
            CheckFL2(Res, 'compression error');
            DoWrite;
          end;
        end;
      finally
        FreeMem(Inp.src);
      end;

      repeat
        Res := FL2_endStream(Ctx, @Oup);
        CheckFL2(Res, 'end-stream error');
        DoWrite;
      until Res = 0;
    finally
      FL2_freeCStream(Ctx);
    end;
  finally
    FreeMem(Buffer);
  end;
end;

procedure Fastlzma2Compress(AInput, AOutput: TStream; InSize: Int64;
  lz: TFLZMA2CompressParams);
var
  CompStream: TFLZMACompressStream;
begin
  CompStream := TFLZMACompressStream.Create(AOutput, lz);
  try
    if IsConsole then
      CopystreamPR(AInput, CompStream, InSize, showprogress)
    else
      Copystream(AInput, CompStream);
  finally
    CompStream.Free;
  end;
end;

{ ---------------------------------------------------------------------------
    TFLZMACompressStream
  --------------------------------------------------------------------------- }

constructor TFLZMACompressStream.Create(AOutput: TStream;
  Params: TFLZMA2CompressParams);
begin
  inherited Create;
  FThreads := Params.t;
  FLevel := Params.l;
  FDictionary := Params.d;
  FHighCompress := Params.HighCompress;
  FOverlap := -1;
  FOutput := AOutput;
  FInSize := 0;
  FOutSize := 0;
  FInitialized := False;
end;

constructor TFLZMACompressStream.Create(AOutput: TStream);
begin
  inherited Create;
  FThreads := ConvertToThreads('90p');
  FLevel := 4;
  FDictionary := 32 * 1024 * 1024;
  FHighCompress := True;
  FOverlap := -1;
  FOutput := AOutput;
  FInSize := 0;
  FOutSize := 0;
  FInitialized := False;
end;

destructor TFLZMACompressStream.Destroy;
begin
  Flush;
  if FInitialized then
  begin
    { Paired with FL2_createCStream / FL2_createCStreamMt. }
    FL2_freeCStream(FCtx);
    FCtx := nil;
    FInitialized := False;
  end;
  inherited Destroy;
end;

procedure TFLZMACompressStream.EnsureInitialized;
var
  LDict: Integer;
begin
  if FInitialized then
    Exit;

  if FThreads > 1 then
    FCtx := FL2_createCStreamMt(FThreads, 0)
  else
    FCtx := FL2_createCStream;

  if FCtx = nil then
    raise Exception.Create('Failed to create FLZMA2 compression context.');

  FL2_CStream_setParameter(FCtx, FL2_p_highCompression,
    size_t(Ord(FHighCompress)));
  FL2_CStream_setParameter(FCtx, FL2_p_compressionLevel, size_t(FLevel));
  if FDictionary > 0 then
    FL2_CStream_setParameter(FCtx, FL2_p_dictionarySize, size_t(FDictionary));
  if FOverlap >= 0 then
    FL2_CStream_setParameter(FCtx, FL2_p_overlapFraction, size_t(FOverlap));

  { Level 0 means "keep the parameters already set". }
  CheckFL2(FL2_initCStream(FCtx, 0), 'init');

  { The dictionary size is stored ahead of the stream; the decompressor reads
    it back to size its own context. Bounded by FL2_DICTSIZE_MAX (1 shl 30),
    so it fits an Integer. }
  LDict := Integer(FL2_CStream_getParameter(FCtx, FL2_p_dictionarySize));
  FOutput.WriteBuffer(LDict, SizeOf(LDict));

  FInitialized := True;
end;

procedure TFLZMACompressStream.DrainOutput(var Oup: FL2_outBuffer);
begin
  if Oup.pos > 0 then
  begin
    FOutput.WriteBuffer(FBuffer[0], Oup.pos);
    Inc(FOutSize, Oup.pos);
    Oup.pos := 0;
  end;
end;

function TFLZMACompressStream.Write(const Buffer; Count: LongInt): LongInt;
var
  Inp: FL2_inBuffer;
  Oup: FL2_outBuffer;
  Res: size_t;
begin
  Result := 0;
  if Count <= 0 then
    Exit;

  EnsureInitialized;

  Inp.src := PByte(@Buffer);
  Inp.size := Count;
  Inp.pos := 0;

  Oup.dst := @FBuffer[0];
  Oup.size := FBufferSize;
  Oup.pos := 0;

  while Inp.pos < Inp.size do
  begin
    Res := FL2_compressStream(FCtx, @Oup, @Inp);
    { Non-zero is "output pending", not an error -- only FL2_isError counts. }
    CheckFL2(Res, 'compression error');
    DrainOutput(Oup);
  end;

  { The call above may leave output buffered even after all input is consumed.
    Push it now so FOutSize stays accurate and the buffer starts empty. }
  DrainOutput(Oup);

  Result := Inp.pos;
  Inc(FInSize, Result);
end;

procedure TFLZMACompressStream.Flush;
var
  Oup: FL2_outBuffer;
  Res: size_t;
begin
  if not FInitialized then
    Exit;

  Oup.dst := @FBuffer[0];
  Oup.size := FBufferSize;
  Oup.pos := 0;
  repeat
    Res := FL2_endStream(FCtx, @Oup);
    CheckFL2(Res, 'end-stream error');
    DrainOutput(Oup);
  until Res = 0;
end;

{ ---------------------------------------------------------------------------
    TFLZMADecompressStream
  --------------------------------------------------------------------------- }

constructor TFLZMADecompressStream.Create(AInput: TStream);
begin
  inherited Create;
  FThreads := 1;
  AInput.ReadBuffer(FDictionary, SizeOf(Integer));
  FDecMem := FL2_DEC_MEM;
  FInput := AInput;
  FInSize := 0;
  FOutSize := 0;
  FInitialized := False;
  FillChar(FInp, SizeOf(FL2_inBuffer), 0);
end;

destructor TFLZMADecompressStream.Destroy;
begin
  if FInitialized then
  begin
    { Paired with FL2_createDStream / FL2_createDStreamMt. The original called
      FL2_freeDCtx here, which is a different structure entirely. }
    FL2_freeDStream(FCtx);
    FCtx := nil;
    FInitialized := False;
  end;
  inherited Destroy;
end;

procedure TFLZMADecompressStream.EnsureInitialized;
var
  I: Integer;
begin
  if FInitialized then
    Exit;

  for I := FThreads downto 1 do
    if FL2_estimateDStreamSize(size_t(FDictionary), I) <= size_t(FDecMem) then
    begin
      FThreads := I;
      Break;
    end;

  if FThreads > 1 then
  begin
    FCtx := FL2_createDStreamMt(FThreads);
    FL2_setDStreamMemoryLimitMt(FCtx, size_t(NativeInt.MaxValue));
  end
  else
    FCtx := FL2_createDStream;

  if FCtx = nil then
    raise Exception.Create('Failed to create FLZMA2 decompression context.');

  CheckFL2(FL2_initDStream(FCtx), 'init');

  FillChar(FInp, SizeOf(FL2_inBuffer), 0);
  FInitialized := True;
end;

function TFLZMADecompressStream.Read(var Buffer; Count: Integer): Integer;
var
  Oup: FL2_outBuffer;
  Res: size_t;
begin
  Result := 0;
  if Count <= 0 then
    Exit;

  EnsureInitialized;

  if FInp.pos = FInp.size then
  begin
    FInp.src := @FBuffer[0];
    FInp.size := FInput.Read(FBuffer[0], FBufferSize);
    FInp.pos := 0;
    Inc(FInSize, FInp.size);
    if FInp.size = 0 then
      Exit;
  end;

  Oup.dst := PByte(@Buffer);
  Oup.size := Count;
  Oup.pos := 0;

  while Oup.pos < Oup.size do
  begin
    Res := FL2_decompressStream(FCtx, @Oup, @FInp);
    CheckFL2(Res, 'decompression error');

    { Zero means the end marker was reached; nothing more will ever come. }
    if Res = 0 then
      Break;

    if FInp.pos = FInp.size then
    begin
      FInp.src := @FBuffer[0];
      FInp.size := FInput.Read(FBuffer[0], FBufferSize);
      FInp.pos := 0;
      Inc(FInSize, FInp.size);
      if FInp.size = 0 then
        Break;
    end;
  end;

  Result := Oup.pos;
  Inc(FOutSize, Result);
end;

end.
