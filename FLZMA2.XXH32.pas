unit FLZMA2.XXH32;

{*
  Fast-LZMA2 -- pure Delphi port.

  XXH32, translated from xxhash.c (Yann Collet, BSD 2-clause).

  ---------------------------------------------------------------------------
  WHY THIS EXISTS

  The plan was to wire your existing XXHASHLIB.pas instead of translating any
  xxhash. On inspection XXHASHLIB.pas is not pure Pascal -- it is a binding
  that links C object files (an $L directive pulling in Win64\XXHASH.O), and
  XXHASH.pas is a wrapper
  over it. Using either would reintroduce exactly the .obj dependency this
  port exists to remove.

  XXH32 is about 120 lines, so it is translated here rather than linked. Only
  XXH32 is needed: FL2 streams use XXH32 with seed 0, never XXH64 or XXH3.

  If you would rather keep XXHASHLIB after all, delete this unit and use
  FLZMA2.XXHash.pas instead -- both fill the same DICT_hashProvider hook.

  ---------------------------------------------------------------------------
  ARITHMETIC NOTE

  Every multiply below is 32-bit and relies on wraparound. In C that is
  automatic for U32; in Pascal a product can widen to 64 bits. Each result is
  assigned straight into a U32 variable (which truncates) and never used
  inside a larger expression before truncation. Do not "simplify" these into
  compound expressions -- that is how the GET_HASH_3 bug in the encoder
  happened.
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
  FLZMA2.Common, FLZMA2.DictBuffer;

type
  PXXH32_state = ^TXXH32_state;
  TXXH32_state = record
    total_len_32: U32;
    large_len: U32;
    v: array[0..3] of U32;
    mem32: array[0..3] of U32;
    memsize: U32;
  end;

function XXH32_hash(const input: Pointer; len: size_t; seed: U32): U32;

procedure XXH32_reset_(state: PXXH32_state; seed: U32);
procedure XXH32_update_(state: PXXH32_state; const input: Pointer; len: size_t);
function  XXH32_digest_(state: PXXH32_state): U32;

{ Installs these routines into DICT_hashProvider. Called automatically from
  this unit's initialization -- just add the unit to your uses clause. }
procedure FLZMA2_InstallXXH32;

implementation

const
  PRIME32_1 = U32(2654435761);
  PRIME32_2 = U32(2246822519);
  PRIME32_3 = U32(3266489917);
  PRIME32_4 = U32(668265263);
  PRIME32_5 = U32(374761393);

function rotl32(x: U32; r: Integer): U32; inline;
begin
  Result := (x shl r) or (x shr (32 - r));
end;

function XXH32_round(acc, input: U32): U32; inline;
begin
  acc := acc + U32(input * PRIME32_2);
  acc := rotl32(acc, 13);
  acc := U32(acc * PRIME32_1);
  Result := acc;
end;

function XXH32_avalanche(h32: U32): U32; inline;
begin
  h32 := h32 xor (h32 shr 15);
  h32 := U32(h32 * PRIME32_2);
  h32 := h32 xor (h32 shr 13);
  h32 := U32(h32 * PRIME32_3);
  h32 := h32 xor (h32 shr 16);
  Result := h32;
end;

{ Consume the trailing bytes (fewer than 16) and finalise. }
function XXH32_finalize(h32: U32; p: PByte; len: size_t): U32;
begin
  len := len and 15;
  while len >= 4 do
  begin
    h32 := h32 + U32(MEM_readLE32(p) * PRIME32_3);
    Inc(p, 4);
    h32 := rotl32(h32, 17);
    h32 := U32(h32 * PRIME32_4);
    Dec(len, 4);
  end;
  while len > 0 do
  begin
    h32 := h32 + U32(U32(p^) * PRIME32_5);
    Inc(p);
    h32 := rotl32(h32, 11);
    h32 := U32(h32 * PRIME32_1);
    Dec(len);
  end;
  Result := XXH32_avalanche(h32);
end;

function XXH32_hash(const input: Pointer; len: size_t; seed: U32): U32;
var
  p, bEnd, limit: PByte;
  h32: U32;
  v1, v2, v3, v4: U32;
begin
  p := PByte(input);
  bEnd := p + len;

  if len >= 16 then
  begin
    limit := bEnd - 15;
    v1 := seed + PRIME32_1 + PRIME32_2;
    v2 := seed + PRIME32_2;
    v3 := seed + 0;
    v4 := seed - PRIME32_1;

    repeat
      v1 := XXH32_round(v1, MEM_readLE32(p)); Inc(p, 4);
      v2 := XXH32_round(v2, MEM_readLE32(p)); Inc(p, 4);
      v3 := XXH32_round(v3, MEM_readLE32(p)); Inc(p, 4);
      v4 := XXH32_round(v4, MEM_readLE32(p)); Inc(p, 4);
    until NativeUInt(p) >= NativeUInt(limit);

    h32 := rotl32(v1, 1) + rotl32(v2, 7) + rotl32(v3, 12) + rotl32(v4, 18);
  end
  else
    h32 := seed + PRIME32_5;

  h32 := h32 + U32(len);

  Result := XXH32_finalize(h32, p, len);
end;

{ ---------------------------------------------------------------------------
    Streaming
  --------------------------------------------------------------------------- }

procedure XXH32_reset_(state: PXXH32_state; seed: U32);
begin
  FillChar(state^, SizeOf(TXXH32_state), 0);
  state^.v[0] := seed + PRIME32_1 + PRIME32_2;
  state^.v[1] := seed + PRIME32_2;
  state^.v[2] := seed + 0;
  state^.v[3] := seed - PRIME32_1;
end;

procedure XXH32_update_(state: PXXH32_state; const input: Pointer; len: size_t);
var
  p, bEnd, limit, p32: PByte;
  i: Integer;
  v1, v2, v3, v4: U32;
begin
  if input = nil then
    Exit;

  p := PByte(input);
  bEnd := p + len;

  state^.total_len_32 := state^.total_len_32 + U32(len);
  if (state^.large_len = 0) and
     ((len >= 16) or (state^.total_len_32 >= 16)) then
    state^.large_len := 1;

  { Fill the internal buffer first if it is partly used. }
  if state^.memsize + len < 16 then
  begin
    Move(p^, (PByte(@state^.mem32[0]) + state^.memsize)^, len);
    state^.memsize := state^.memsize + U32(len);
    Exit;
  end;

  if state^.memsize <> 0 then
  begin
    Move(p^, (PByte(@state^.mem32[0]) + state^.memsize)^, 16 - state^.memsize);
    p32 := PByte(@state^.mem32[0]);
    for i := 0 to 3 do
    begin
      state^.v[i] := XXH32_round(state^.v[i], MEM_readLE32(p32));
      Inc(p32, 4);
    end;
    Inc(p, 16 - state^.memsize);
    state^.memsize := 0;
  end;

  if NativeUInt(p) <= NativeUInt(bEnd - 16) then
  begin
    limit := bEnd - 16;
    v1 := state^.v[0]; v2 := state^.v[1];
    v3 := state^.v[2]; v4 := state^.v[3];

    repeat
      v1 := XXH32_round(v1, MEM_readLE32(p)); Inc(p, 4);
      v2 := XXH32_round(v2, MEM_readLE32(p)); Inc(p, 4);
      v3 := XXH32_round(v3, MEM_readLE32(p)); Inc(p, 4);
      v4 := XXH32_round(v4, MEM_readLE32(p)); Inc(p, 4);
    until NativeUInt(p) > NativeUInt(limit);

    state^.v[0] := v1; state^.v[1] := v2;
    state^.v[2] := v3; state^.v[3] := v4;
  end;

  if NativeUInt(p) < NativeUInt(bEnd) then
  begin
    Move(p^, state^.mem32[0], size_t(bEnd - p));
    state^.memsize := U32(bEnd - p);
  end;
end;

function XXH32_digest_(state: PXXH32_state): U32;
var
  h32: U32;
begin
  if state^.large_len <> 0 then
    h32 := rotl32(state^.v[0], 1) + rotl32(state^.v[1], 7) +
           rotl32(state^.v[2], 12) + rotl32(state^.v[3], 18)
  else
    h32 := state^.v[2] + PRIME32_5;   { v3 holds seed + 0 }

  h32 := h32 + state^.total_len_32;

  Result := XXH32_finalize(h32, PByte(@state^.mem32[0]), state^.memsize);
end;

{ ---------------------------------------------------------------------------
    DICT_hashProvider wiring
  --------------------------------------------------------------------------- }

function Adapter_CreateState: Pointer;
begin
  Result := FL2_malloc(SizeOf(TXXH32_state));
end;

procedure Adapter_FreeState(state: Pointer);
begin
  FL2_free(state);
end;

procedure Adapter_Reset(state: Pointer; seed: U32);
begin
  XXH32_reset_(PXXH32_state(state), seed);
end;

procedure Adapter_Update(state: Pointer; input: Pointer; len: size_t);
begin
  XXH32_update_(PXXH32_state(state), input, len);
end;

function Adapter_Digest(state: Pointer): U32;
begin
  Result := XXH32_digest_(PXXH32_state(state));
end;

function Adapter_OneShot(input: Pointer; len: size_t; seed: U32): U32;
begin
  Result := XXH32_hash(input, len, seed);
end;

procedure FLZMA2_InstallXXH32;
begin
  DICT_hashProvider.CreateState := Adapter_CreateState;
  DICT_hashProvider.FreeState   := Adapter_FreeState;
  DICT_hashProvider.Reset       := Adapter_Reset;
  DICT_hashProvider.Update      := Adapter_Update;
  DICT_hashProvider.Digest      := Adapter_Digest;
  DICT_hashProvider.OneShot     := Adapter_OneShot;
end;

initialization
  FLZMA2_InstallXXH32;

end.
