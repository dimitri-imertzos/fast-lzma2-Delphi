program coretest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}
uses SysUtils, FLZMA2.Common, FLZMA2.RadixTypes, FLZMA2.RadixCore;

var rngState: UInt64;
procedure rngSeed(s: UInt64); begin rngState := s; end;
function rngNext: UInt64;
var x: UInt64;
begin
  x := rngState;
  x := x xor (x shr 12); x := x xor (x shl 25); x := x xor (x shr 27);
  rngState := x;
  Result := x * UInt64($2545F4914F6CDD1D);
end;

const DBSZ = 1 shl 18;
var
  data_block: array[0..DBSZ-1] of Byte;
  t: Cardinal;
  d: NativeUInt; r, th: Cardinal;
  b: PRMF_builder;
  bufsz, i, bstart, from: NativeUInt;
  lc, depth, maxd: U32;
  h: UInt64;
  m: Cardinal;
  mb: PRMF_buildMatch;
begin
  { --- memory usage / buffer sizing --- }
  d := 1 shl 12;
  while d <= NativeUInt(1) shl 30 do
  begin
    for r := 0 to 4 do
    begin
      th := 1;
      while th <= 4 do
      begin
        WriteLn('mem ', d, ' ', r, ' ', th, ' -> ', RMF_memoryUsage(d, r, th));
        Inc(th, 3);
      end;
    end;
    d := d shl 1;
  end;

  { --- recursion hot loop --- }
  for t := 0 to 39 do
  begin
    bufsz := 600 + (NativeUInt(t) * 37) mod 1200;
    rngSeed(UInt64($5150000000000000) + t);
    for i := 0 to DBSZ - 1 do
    begin
      m := Cardinal(rngNext mod 10);
      if m < 5 then data_block[i] := Byte(rngNext)
      else if m < 8 then begin if (i and 1) <> 0 then data_block[i] := $AB else data_block[i] := $CD; end
      else data_block[i] := $77;
    end;

    b := PRMF_builder(FL2_malloc(RMF_builderAllocSize(bufsz)));
    FillChar(b^, RMF_builderAllocSize(bufsz), 0);
    b^.match_buffer_size := bufsz;
    b^.match_buffer_limit := bufsz;
    if (t and 1) <> 0 then b^.max_len := BITPACK_MAX_LENGTH else b^.max_len := STRUCTURED_MAX_LENGTH;
    for i := 0 to RADIX8_TABLE_SIZE - 1 do b^.tails_8[i].prev_index := RADIX_NULL_LINK;
    for i := 0 to RADIX16_TABLE_SIZE - 1 do b^.tails_16[i].prev_index := RADIX_NULL_LINK;

    lc := U32(200 + (NativeUInt(t) * 53) mod 380);
    if lc > bufsz then lc := U32(bufsz);

    mb := MatchBuf(b);
    for i := 0 to bufsz - 1 do
    begin
      from := (i * 7 + NativeUInt(t) * 13) mod (DBSZ - 300);
      mb[i].from := U32(from);
      mb[i].src.u32 := PU32(@data_block[from])^;
      mb[i].next := U32((i + 1) mod lc) or (U32(2) shl 24);
    end;
    depth := 2;
    if (t mod 3) = 0 then maxd := 6 else maxd := 6 + (t * 11) mod 40;
    if (t mod 4) = 0 then bstart := 0 else bstart := (NativeUInt(t) * 17) mod 50;

    RMF_recurseListChunk(b, @data_block[0], bstart, depth, maxd, lc, 0);

    h := UInt64(1469598103934665603);
    for i := 0 to bufsz - 1 do
    begin
      h := h xor mb[i].from;      h := h * UInt64(1099511628211);
      h := h xor mb[i].next;      h := h * UInt64(1099511628211);
      h := h xor mb[i].src.u32;   h := h * UInt64(1099511628211);
    end;
    WriteLn('rec t=', t, ' bufsz=', bufsz, ' lc=', lc, ' depth=', depth,
            ' maxd=', maxd, ' bstart=', bstart, ' hash=', IntToHex(h, 16));
    FL2_free(b);
  end;
end.
