program mftest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}
uses SysUtils, FLZMA2.Common, FLZMA2.RadixTypes, FLZMA2.RadixCore,
     FLZMA2.RadixBitpack, FLZMA2.RadixStruct, FLZMA2.RadixMF;
var
  t: Cardinal;
  rng: UInt64;
  blockN, n, i, tbytes: NativeUInt;
  data: PByte;
  p: RMF_parameters;
  tbl: PFL2_matchTable;
  blk: FL2_dataBlock;
  h, v: UInt64;
  m: Cardinal;
  isS: Integer;
begin
  rng := UInt64($9E3779B97F4A7C15);
  blockN := 1 shl 17;
  data := PByte(FL2_calloc(blockN + 4096, 1));  { engine pre-reads past block end }

  for t := 0 to 23 do
  begin
    n := blockN;
    rng := rng xor (UInt64(t) * UInt64($100000001B3));
    for i := 0 to blockN - 1 do
    begin
      rng := rng xor (rng shr 12); rng := rng xor (rng shl 25); rng := rng xor (rng shr 27);
      v := rng * UInt64($2545F4914F6CDD1D);
      m := Cardinal(v mod 12);
      if m < 4 then data[i] := Byte(v)
      else if m < 6 then data[i] := Byte(v mod 4)
      else if m < 8 then begin if (i and 1) <> 0 then data[i] := $5A else data[i] := $A5; end
      else if m < 10 then data[i] := $EE
      else data[i] := Byte(i mod 97);
    end;

    FillChar(p, SizeOf(p), 0);
    if (t mod 2) <> 0 then p.dictionary_size := 1 shl 20 else p.dictionary_size := 1 shl 16;
    p.match_buffer_resize := t mod 5;
    p.overlap_fraction := t mod 3;
    p.divide_and_conquer := (t div 2) mod 2;
    p.depth := 6 + (t * 13) mod 60;

    if p.dictionary_size < n then n := p.dictionary_size;
    tbl := RMF_createMatchTable(@p, n, 1);
    if tbl = nil then begin WriteLn('t=', t, ' create failed'); Continue; end;
    isS := tbl^.is_struct;

    RMF_initTable(tbl, data, n);
    blk.data := data; blk.start := 0; blk.&end := n;
    RMF_buildTable(tbl, 0, 0, blk);
    RMF_limitLengths(tbl, n);

    if isS <> 0 then tbytes := ((tbl^.params.dictionary_size + 3) div 4) * SizeOf(RMF_unit)
    else tbytes := tbl^.params.dictionary_size * SizeOf(U32);
    if tbytes > n * SizeOf(RMF_unit) then tbytes := n * SizeOf(RMF_unit);

    h := UInt64(1469598103934665603);
    for i := 0 to tbytes - 1 do
    begin
      h := h xor PByte(TableU32(tbl))[i];
      h := h * UInt64(1099511628211);
    end;
    WriteLn('t=', t, ' n=', n, ' struct=', isS, ' dict=', tbl^.params.dictionary_size,
      ' depth=', p.depth, ' dac=', p.divide_and_conquer, ' res=', p.match_buffer_resize,
      ' end_index=', tbl^.end_index, ' prog=', tbl^.progress, ' hash=', IntToHex(h, 16));
    RMF_freeMatchTable(tbl);
  end;
  FL2_free(data);
end.
