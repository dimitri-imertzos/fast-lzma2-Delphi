program rctest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}

uses
  SysUtils, FLZMA2.Common, FLZMA2.RangeEnc;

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
  OUTSZ  = 1 shl 22;
  NPROBS = 1024;

var
  outbuf: array[0..OUTSZ - 1] of Byte;
  probs: array[0..NPROBS - 1] of LZMA2_prob;
  rc: RC_encoder;

procedure dumpState(const tag: string);
begin
  WriteLn(tag, ' idx=', rc.out_index,
          ' low=', IntToHex(rc.low, 16),
          ' range=', IntToHex(rc.range, 8),
          ' cache=', IntToHex(rc.cache, 2),
          ' csize=', rc.cache_size);
end;

procedure dumpBytes;
var
  i: NativeUInt;
  s: string;
begin
  WriteLn('bytes ', rc.out_index, ':');
  s := '';
  i := 0;
  while i < rc.out_index do
  begin
    if (i and 31) = 0 then
    begin
      if i > 0 then WriteLn(s);
      s := '  ';
    end;
    s := s + IntToHex(rc.out_buffer[i], 2);
    Inc(i);
  end;
  if s <> '' then WriteLn(s);
end;

var
  pass, i: Cardinal;
  bc, sym, nops, op, pi_, val: Cardinal;
  symST: NativeUInt;
  h: UInt64;
  p: LZMA2_prob;
  tag: string;

begin
  { ---- 1. price table contents ---- }
  for i := 0 to kPriceTableSize - 1 do
    WriteLn('pt ', i, ' ', price_table[0, i], ' ', price_table[1, i]);

  { ---- 2. tree price functions ---- }
  rngSeed(UInt64($1111222233334444));
  for i := 0 to NPROBS - 1 do
    probs[i] := LZMA2_prob(rngNext mod kBitModelTotal);
  for i := 0 to 2999 do
  begin
    bc := 1 + Cardinal(rngNext mod 8);
    symST := NativeUInt(rngNext mod (UInt64(1) shl bc));
    WriteLn('tp ', bc, ' ', symST, ' ',
            RC_getTreePrice(@probs[0], bc, symST), ' ',
            RC_getReverseTreePrice(@probs[0], bc, symST));
  end;

  { ---- 3. randomized encode sequences ---- }
  for pass := 0 to 5 do
  begin
    rngSeed(UInt64($AAAA0000BBBB0000) + pass);

    for i := 0 to NPROBS - 1 do
      probs[i] := kProbInitValue;
    FillChar(outbuf, SizeOf(outbuf), 0);
    RC_reset(@rc);
    RC_setOutputBuffer(@rc, @outbuf[0]);

    nops := 20000 + pass * 5000;
    for i := 0 to nops - 1 do
    begin
      op := Cardinal(rngNext mod 100);
      pi_ := Cardinal(rngNext mod (NPROBS - 512));   { a 9-bit tree spans 512 probs }

      if pass = 1 then op := 0
      else if pass = 2 then op := 25
      else if pass = 3 then op := 90;

      if op < 20 then
        RC_encodeBit0(@rc, @probs[pi_])
      else if op < 40 then
        RC_encodeBit1(@rc, @probs[pi_])
      else if op < 60 then
        RC_encodeBit(@rc, @probs[pi_], Cardinal(rngNext and 1))
      else if op < 75 then
      begin
        bc := 2 + Cardinal(rngNext mod 8);
        sym := Cardinal(rngNext mod (UInt64(1) shl bc));
        RC_encodeBitTree(@rc, @probs[pi_], bc, sym);
      end
      else if op < 88 then
      begin
        bc := 1 + Cardinal(rngNext mod 8);
        sym := Cardinal(rngNext mod (UInt64(1) shl bc));
        RC_encodeBitTreeReverse(@rc, @probs[pi_], bc, sym);
      end
      else
      begin
        bc := 1 + Cardinal(rngNext mod 26);
        val := Cardinal(rngNext mod (UInt64(1) shl bc));
        RC_encodeDirect(@rc, val, bc);
      end;

      if (i mod 97) = 0 then
      begin
        tag := 'st p' + IntToStr(pass) + ' i' + IntToStr(i);
        dumpState(tag);
      end;
    end;
    RC_flush(@rc);
    Write('pass ', pass, ' final ');
    dumpState('');
    dumpBytes;

    h := UInt64(1469598103934665603);
    for i := 0 to NPROBS - 1 do
    begin
      h := h xor probs[i];
      h := h * UInt64(1099511628211);
    end;
    WriteLn('pass ', pass, ' probhash ', IntToHex(h, 16));
  end;

  { ---- 4. cache_size stress ---- }
  for i := 0 to NPROBS - 1 do
    probs[i] := kProbInitValue;
  RC_reset(@rc);
  RC_setOutputBuffer(@rc, @outbuf[0]);
  for i := 0 to 99999 do
  begin
    p := kBitModelTotal - 32;
    RC_encodeBit1(@rc, @p);
  end;
  RC_flush(@rc);
  Write('carry ');
  dumpState('');
  dumpBytes;
end.
