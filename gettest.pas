program gettest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}
uses SysUtils, FLZMA2.Common, FLZMA2.RangeEnc, FLZMA2.RadixTypes, FLZMA2.RadixCore,
     FLZMA2.RadixBitpack, FLZMA2.RadixStruct, FLZMA2.RadixMF,
     FLZMA2.Lzma2Types, FLZMA2.RadixGet;
var
  i, t: Cardinal;
  h, hg, hn, rng, v: UInt64;
  N, pos: NativeUInt;
  data: PByte;
  p: RMF_parameters; tbl: PFL2_matchTable; blk: FL2_dataBlock;
  max_depth, m: Cardinal;
  g, nx: RMF_match;
begin
  h := UInt64(1469598103934665603);
  for i := 0 to (1 shl kFastDistBits) - 1 do
  begin
    h := h xor distance_table[i]; h := h * UInt64(1099511628211);
  end;
  WriteLn('fastpos hash=', IntToHex(h, 16));
  i := 0;
  while i < (1 shl kFastDistBits) do
  begin
    WriteLn('fp ', i, ' ', distance_table[i]);
    Inc(i, 337);
  end;

  N := 1 shl 16;
  data := PByte(FL2_calloc(N + 4096, 1));
  rng := UInt64($1357924680ABCDEF);
  for i := 0 to N - 1 do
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

  for t := 0 to 5 do
  begin
    FillChar(p, SizeOf(p), 0);
    p.dictionary_size := N; p.match_buffer_resize := 2; p.overlap_fraction := 2;
    p.divide_and_conquer := t mod 2; p.depth := 6 + (t * 17) mod 50;
    tbl := RMF_createMatchTable(@p, N, 1);
    RMF_initTable(tbl, data, N);
    blk.data := data; blk.start := 0; blk.&end := N;
    RMF_buildTable(tbl, 0, 0, blk);
    RMF_limitLengths(tbl, N);
    max_depth := MIN(p.depth, Cardinal(STRUCTURED_MAX_LENGTH)) and not Cardinal(1);
    hg := UInt64(1469598103934665603); hn := UInt64(1469598103934665603);
    for pos := 1 to N - 2 do
    begin
      g := RMF_getMatch(blk, tbl, max_depth, tbl^.is_struct, pos);
      nx := RMF_getNextMatch(blk, tbl, max_depth, tbl^.is_struct, pos);
      { dist is only defined when length <> 0 -- see getref.c }
      hg := hg xor g.length; hg := hg * UInt64(1099511628211);
      if g.length <> 0 then begin hg := hg xor g.dist; hg := hg * UInt64(1099511628211); end;
      hn := hn xor nx.length; hn := hn * UInt64(1099511628211);
      if nx.length <> 0 then begin hn := hn xor nx.dist; hn := hn * UInt64(1099511628211); end;
    end;
    WriteLn('get t=', t, ' depth=', p.depth, ' md=', max_depth, ' struct=', tbl^.is_struct,
            ' gm=', IntToHex(hg, 16), ' nm=', IntToHex(hn, 16));
    RMF_freeMatchTable(tbl);
  end;
  FL2_free(data);
end.
