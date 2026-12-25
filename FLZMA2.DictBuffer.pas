unit FLZMA2.DictBuffer;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 3b of 7: Dictionary buffer.

  Translated from:
    dict_buffer.h / dict_buffer.c   (Conor McCarthy)
    data_block.h                    (FL2_dataBlock now lives in FLZMA2.Common)

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  Maintains one or two dictionary buffers. In the dual-dict (async)
  configuration, when the current buffer fills, the overlap region is copied
  to the other buffer, which then receives input while the first is being
  compressed. That is useful when I/O is much slower than compression.

  ---------------------------------------------------------------------------
  XXHASH WIRING

  The C guarded its hashing with #ifndef NO_XXHASH and called XXH32 directly.
  Since you already have XXHashLib for Delphi, this unit does not translate
  xxhash; it calls through the DICT_hashProvider record below. Assign its five
  fields once at startup (see the comment there) and hashing works exactly as
  the C did.

  Until it is assigned, DICT_init deliberately FAILS when hashing is
  requested rather than quietly producing a stream whose property byte claims
  a checksum that was never computed. Hashing off (do_hash = 0) needs no
  provider and is the configuration verified against the C build compiled
  with -DNO_XXHASH.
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
  FLZMA2.Common;

const
  ALIGNMENT_SIZE = 16;
  ALIGNMENT_MASK = not size_t(ALIGNMENT_SIZE - 1);

type
  { Adapter onto your XXHashLib. Signatures mirror the xxhash streaming API
    the C used: XXH32_createState / freeState / reset / update / digest.

    Example wiring (names will differ to match your library):

      DICT_hashProvider.CreateState := @MyXXH32_CreateState;
      DICT_hashProvider.FreeState   := @MyXXH32_FreeState;
      DICT_hashProvider.Reset       := @MyXXH32_Reset;
      DICT_hashProvider.Update      := @MyXXH32_Update;
      DICT_hashProvider.Digest      := @MyXXH32_Digest;
      DICT_hashProvider.OneShot     := @MyXXH32;

    The seed passed to Reset is always 0, as in the C. }
  TDictHashProvider = record
    CreateState: function: Pointer;
    FreeState: procedure(state: Pointer);
    Reset: procedure(state: Pointer; seed: U32);
    Update: procedure(state: Pointer; input: Pointer; len: size_t);
    Digest: function(state: Pointer): U32;
    { One-shot hash of a whole buffer, seed 0. FL2_compressCCtx needs this to
      hash the source in a single call rather than streaming it. }
    OneShot: function(input: Pointer; len: size_t; seed: U32): U32;
  end;

var
  DICT_hashProvider: TDictHashProvider;

type
  PDICT_buffer = ^DICT_buffer;
  DICT_buffer = record
    data: array[0..1] of PByte;
    index: size_t;
    async: size_t;
    overlap: size_t;
    start: size_t;          { start = 0 (first block) or overlap }
    &end: size_t;           { never < overlap }
    size: size_t;           { allocation size }
    total: size_t;          { total size compressed after last dict reset }
    reset_interval: size_t;
    xxh: Pointer;           { opaque hash state from DICT_hashProvider }
  end;

function  DICT_construct(buf: PDICT_buffer; async: Integer): Integer;
function  DICT_init(buf: PDICT_buffer; dict_size, overlap: size_t;
                    reset_multiplier: Cardinal; do_hash: Integer): Integer;
procedure DICT_destruct(buf: PDICT_buffer);

function  DICT_size(buf: PDICT_buffer): size_t;
function  DICT_get(buf: PDICT_buffer; var dict: Pointer): size_t;
function  DICT_update(buf: PDICT_buffer; added_size: size_t): Integer;
procedure DICT_put(buf: PDICT_buffer; input: PFL2_inBuffer);
function  DICT_availSpace(buf: PDICT_buffer): size_t;
function  DICT_hasUnprocessed(buf: PDICT_buffer): Integer;
procedure DICT_getBlock(buf: PDICT_buffer; block: PFL2_dataBlock);
function  DICT_needShift(buf: PDICT_buffer): Integer;
function  DICT_async(buf: PDICT_buffer): Integer;
procedure DICT_shift(buf: PDICT_buffer);
function  DICT_getDigest(buf: PDICT_buffer): U32;
function  DICT_memUsage(buf: PDICT_buffer): size_t;

implementation

function DICT_construct(buf: PDICT_buffer; async: Integer): Integer;
begin
  buf^.data[0] := nil;
  buf^.data[1] := nil;
  buf^.size := 0;

  if async <> 0 then
    buf^.async := 1
  else
    buf^.async := 0;

  buf^.xxh := nil;

  Result := 0;
end;

function DICT_init(buf: PDICT_buffer; dict_size, overlap: size_t;
  reset_multiplier: Cardinal; do_hash: Integer): Integer;
begin
  { Allocate if not yet allocated or existing dict too small }
  if (buf^.data[0] = nil) or (dict_size > buf^.size) then
  begin
    { Free any existing buffers }
    DICT_destruct(buf);

    buf^.data[0] := PByte(FL2_malloc(dict_size));

    buf^.data[1] := nil;
    if buf^.async <> 0 then
      buf^.data[1] := PByte(FL2_malloc(dict_size));

    if (buf^.data[0] = nil) or ((buf^.async <> 0) and (buf^.data[1] = nil)) then
    begin
      DICT_destruct(buf);
      Exit(1);
    end;
  end;

  buf^.index := 0;
  buf^.overlap := overlap;
  buf^.start := 0;
  buf^.&end := 0;
  buf^.size := dict_size;
  buf^.total := 0;
  if reset_multiplier <> 0 then
    buf^.reset_interval := dict_size * reset_multiplier
  else
    buf^.reset_interval := size_t(1) shl 31;

  if do_hash <> 0 then
  begin
    { See the XXHASH WIRING note at the top of this unit. }
    if not Assigned(DICT_hashProvider.CreateState) then
    begin
      DICT_destruct(buf);
      Exit(1);
    end;
    if buf^.xxh = nil then
    begin
      buf^.xxh := DICT_hashProvider.CreateState();
      if buf^.xxh = nil then
      begin
        DICT_destruct(buf);
        Exit(1);
      end;
    end;
    DICT_hashProvider.Reset(buf^.xxh, 0);
  end
  else
  begin
    if (buf^.xxh <> nil) and Assigned(DICT_hashProvider.FreeState) then
      DICT_hashProvider.FreeState(buf^.xxh);
    buf^.xxh := nil;
  end;

  Result := 0;
end;

procedure DICT_destruct(buf: PDICT_buffer);
begin
  FL2_free(buf^.data[0]);
  FL2_free(buf^.data[1]);
  buf^.data[0] := nil;
  buf^.data[1] := nil;
  buf^.size := 0;
  if (buf^.xxh <> nil) and Assigned(DICT_hashProvider.FreeState) then
    DICT_hashProvider.FreeState(buf^.xxh);
  buf^.xxh := nil;
end;

function DICT_size(buf: PDICT_buffer): size_t;
begin
  Result := buf^.size;
end;

{ Get the dictionary buffer for adding input }
function DICT_get(buf: PDICT_buffer; var dict: Pointer): size_t;
begin
  DICT_shift(buf);
  dict := buf^.data[buf^.index] + buf^.&end;
  Result := buf^.size - buf^.&end;
end;

{ Update with the amount added }
function DICT_update(buf: PDICT_buffer; added_size: size_t): Integer;
begin
  buf^.&end := buf^.&end + added_size;
  Assert(buf^.&end <= buf^.size);
  { C: return !DICT_availSpace(buf); }
  if DICT_availSpace(buf) = 0 then
    Result := 1
  else
    Result := 0;
end;

{ Read from input and write to the dict }
procedure DICT_put(buf: PDICT_buffer; input: PFL2_inBuffer);
var
  to_read: size_t;
begin
  to_read := MIN(buf^.size - buf^.&end, input^.size - input^.pos);

  if to_read <> 0 then
    Move((PByte(input^.src) + input^.pos)^,
         (buf^.data[buf^.index] + buf^.&end)^,
         to_read);

  input^.pos := input^.pos + to_read;
  buf^.&end := buf^.&end + to_read;
end;

function DICT_availSpace(buf: PDICT_buffer): size_t;
begin
  Result := buf^.size - buf^.&end;
end;

{ Is there uncompressed data? start is set to end after compression }
function DICT_hasUnprocessed(buf: PDICT_buffer): Integer;
begin
  if buf^.start < buf^.&end then
    Result := 1
  else
    Result := 0;
end;

{ Get the buffer, overlap and end for compression }
procedure DICT_getBlock(buf: PDICT_buffer; block: PFL2_dataBlock);
begin
  block^.data := buf^.data[buf^.index];
  block^.start := buf^.start;
  block^.&end := buf^.&end;

  if buf^.xxh <> nil then
    DICT_hashProvider.Update(buf^.xxh,
      buf^.data[buf^.index] + buf^.start,
      buf^.&end - buf^.start);

  buf^.total := buf^.total + (buf^.&end - buf^.start);
  buf^.start := buf^.&end;
end;

{ Shift occurs when all is processed and end is beyond the overlap size }
function DICT_needShift(buf: PDICT_buffer): Integer;
var
  overlap: size_t;
begin
  if buf^.start < buf^.&end then
    Exit(0);

  { Reset the dict if the next compression cycle would exceed the reset
    interval }
  if buf^.total + buf^.size - buf^.overlap > buf^.reset_interval then
    overlap := 0
  else
    overlap := buf^.overlap;

  if (buf^.start = buf^.&end) and
     ((overlap = 0) or (buf^.&end >= overlap + ALIGNMENT_SIZE)) then
    Result := 1
  else
    Result := 0;
end;

function DICT_async(buf: PDICT_buffer): Integer;
begin
  Result := Integer(buf^.async);
end;

{ Shift the overlap amount to the start of either the only dict buffer or the
  alternate one if it exists }
procedure DICT_shift(buf: PDICT_buffer);
var
  overlap: size_t;
  from: size_t;
  src, dst: PByte;
begin
  if buf^.start < buf^.&end then
    Exit;

  overlap := buf^.overlap;
  { Reset the dict if the next compression cycle would exceed the reset
    interval }
  if buf^.total + buf^.size - buf^.overlap > buf^.reset_interval then
    overlap := 0;

  if overlap = 0 then
  begin
    { No overlap means a simple buffer switch }
    buf^.start := 0;
    buf^.&end := 0;
    buf^.index := buf^.index xor buf^.async;
    buf^.total := 0;
  end
  else if buf^.&end >= overlap + ALIGNMENT_SIZE then
  begin
    from := (buf^.&end - overlap) and ALIGNMENT_MASK;
    src := buf^.data[buf^.index];
    { Copy to the alternate if one exists }
    dst := buf^.data[buf^.index xor buf^.async];

    overlap := buf^.&end - from;

    { The C distinguished memcpy from memmove here. Move handles overlap
      correctly in both cases, so the branch only preserves the original's
      structure; behaviour is identical. }
    if (overlap <= from) or (dst <> src) then
      Move((src + from)^, dst^, overlap)
    else if from <> 0 then
      Move((src + from)^, dst^, overlap);

    { New data will be written after the overlap }
    buf^.start := overlap;
    buf^.&end := overlap;
    { Switch buffers }
    buf^.index := buf^.index xor buf^.async;
  end;
end;

function DICT_getDigest(buf: PDICT_buffer): U32;
begin
  if (buf^.xxh <> nil) and Assigned(DICT_hashProvider.Digest) then
    Result := DICT_hashProvider.Digest(buf^.xxh)
  else
    Result := 0;
end;

function DICT_memUsage(buf: PDICT_buffer): size_t;
begin
  Result := (1 + buf^.async) * buf^.size;
end;

end.
