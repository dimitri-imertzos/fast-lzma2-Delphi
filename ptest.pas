program ptest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}

uses
  SysUtils, FLZMA2.Common;

var
  rngState: UInt64;

procedure rngSeed(s: UInt64);
begin
  rngState := s;
end;

function rngNext: UInt64;
var
  x: UInt64;
begin
  x := rngState;
  x := x xor (x shr 12);
  x := x xor (x shl 25);
  x := x xor (x shr 27);
  rngState := x;
  Result := x * UInt64($2545F4914F6CDD1D);
end;

const
  BUFSZ = 4096;

var
  bufA: array[0..BUFSZ - 1] of Byte;
  bufB: array[0..BUFSZ - 1] of Byte;

{ %08X / %016llX equivalents }
function HexU32(v: UInt32): string;
begin
  Result := IntToHex(v, 8);
end;

function HexU64(v: UInt64): string;
begin
  Result := IntToHex(v, 16);
end;

var
  i, t: Cardinal;
  v64: UInt64;
  v32: UInt32;
  tmp: array[0..15] of Byte;
  s: string;
  prefix, start, limit: Cardinal;
  r: NativeUInt;
  e: NativeUInt;
  isErr: Cardinal;
  code: Integer;

begin
  { ---- 1. byte swapping and LE/BE accessors ---- }
  rngSeed(UInt64($12345678ABCDEF01));
  for i := 0 to 255 do
  begin
    v64 := rngNext;
    WriteLn('swap32 ', HexU32(MEM_swap32(UInt32(v64))));
    WriteLn('swap64 ', HexU64(MEM_swap64(v64)));

    FillChar(tmp, SizeOf(tmp), 0);
    MEM_writeLE16(@tmp[0], UInt16(v64));
    MEM_writeLE24(@tmp[2], UInt32(v64) and $FFFFFF);
    MEM_writeLE32(@tmp[5], UInt32(v64));
    s := '';
    for t := 0 to 8 do
      s := s + IntToHex(tmp[t], 2);
    WriteLn('LEbytes ', s);
    WriteLn('readLE16 ', IntToHex(MEM_readLE16(@tmp[0]), 4),
            ' readLE24 ', IntToHex(MEM_readLE24(@tmp[2]), 6),
            ' readLE32 ', HexU32(MEM_readLE32(@tmp[5])));

    FillChar(tmp, SizeOf(tmp), 0);
    MEM_writeBE32(@tmp[0], UInt32(v64));
    MEM_writeBE64(@tmp[4], v64);
    s := '';
    for t := 0 to 11 do
      s := s + IntToHex(tmp[t], 2);
    WriteLn('BEbytes ', s);
    WriteLn('readBE32 ', HexU32(MEM_readBE32(@tmp[0])),
            ' readBE64 ', HexU64(MEM_readBE64(@tmp[4])));
  end;

  { ---- 2. ZSTD_highbit32 ---- }
  for i := 0 to 31 do
    WriteLn('hb ', i, ' ', ZSTD_highbit32(UInt32(1) shl i));
  rngSeed(UInt64($FEEDFACE00C0FFEE));
  for i := 0 to 1999 do
  begin
    v32 := UInt32(rngNext);
    if v32 = 0 then v32 := 1;
    WriteLn('hb r ', HexU32(v32), ' ', ZSTD_highbit32(v32));
  end;

  { ---- 3. ZSTD_NbCommonBytes ---- }
  for i := 0 to 63 do
    WriteLn('nb ', i, ' ', ZSTD_NbCommonBytes(NativeUInt(1) shl i));
  rngSeed(UInt64($0BADC0DE12345678));
  for i := 0 to 1999 do
  begin
    v64 := rngNext;
    if v64 = 0 then v64 := 1;
    WriteLn('nb r ', HexU64(v64), ' ', ZSTD_NbCommonBytes(NativeUInt(v64)));
  end;

  { ---- 4. ZSTD_count ---- }
  rngSeed(UInt64($C0FFEE0011223344));
  for t := 0 to 2999 do
  begin
    prefix := Cardinal(rngNext mod 40);
    start  := Cardinal(rngNext mod 64);

    for i := 0 to BUFSZ - 1 do
    begin
      bufA[i] := Byte(rngNext);
      bufB[i] := Byte(rngNext);
    end;
    if prefix > 0 then
      Move(bufA[start], bufB[start], prefix);
    if start + prefix < BUFSZ then
      bufB[start + prefix] := Byte(bufA[start + prefix] xor $FF);

    limit := start + Cardinal(rngNext mod 80);
    if limit > BUFSZ then limit := BUFSZ;
    if limit < start then limit := start;

    r := ZSTD_count(@bufA[start], @bufB[start], @bufA[0] + limit);
    WriteLn('cnt ', prefix, ' ', start, ' ', limit, ' ', r);
  end;

  { ---- 5. error code round-trip ---- }
  for i := 0 to 25 do
  begin
    e := NativeUInt(0) - NativeUInt(i);
    if FL2_isError(e) then isErr := 1 else isErr := 0;
    if isErr <> 0 then
      code := Integer(NativeUInt(0) - e)
    else
      code := 0;
    WriteLn('err ', i, ' isErr=', isErr, ' code=', code);
  end;
end.
