program strtest;
{$MODE DELPHI}
{$POINTERMATH ON}{$RANGECHECKS OFF}{$OVERFLOWCHECKS OFF}{$B-}
uses cthreads, SysUtils, FLZMA2.Common, FLZMA2.Threading, FLZMA2.Pool,
     FLZMA2.DictBuffer, FLZMA2.RangeEnc, FLZMA2.RadixTypes, FLZMA2.RadixCore,
     FLZMA2.RadixBitpack, FLZMA2.RadixStruct, FLZMA2.RadixMF, FLZMA2.Lzma2Types,
     FLZMA2.RadixGet, FLZMA2.Lzma2EncCore, FLZMA2.Lzma2Opt, FLZMA2.Lzma2Enc,
     FLZMA2.Lzma2Dec, FLZMA2.Compress, FLZMA2.Decompress,
     FLZMA2.CStream, FLZMA2.DStream, FLZMA2.XXH32;
var rng: UInt64;
function nx: UInt64;
begin
  rng := rng xor (rng shr 12); rng := rng xor (rng shl 25); rng := rng xor (rng shr 27);
  Result := rng * UInt64($2545F4914F6CDD1D);
end;
var
  N, cap, total, r, dr, c, ci, co: NativeUInt;
  data, outb, dec_: PByte;
  t, i, m, k: Cardinal; h, v: UInt64;
  cs: PFL2_CStream; ds: PFL2_DStream;
  inb: FL2_inBuffer; ob: FL2_outBuffer;
  chunk, c2, din: FL2_inBuffer; o2, dob: FL2_outBuffer;
  insz, outsz: array[0..3] of NativeUInt;
  ok: Integer;
begin
  N := 1 shl 20;
  data := PByte(FL2_malloc(N));
  cap := FL2_compressBound(N) + 4096;
  outb := PByte(FL2_malloc(cap));
  dec_ := PByte(FL2_malloc(N + 4096));
  insz[0] := 1; insz[1] := 97; insz[2] := 8192; insz[3] := 1 shl 17;
  outsz[0] := 1; outsz[1] := 131; outsz[2] := 4096; outsz[3] := 1 shl 16;

  for t := 0 to 1 do
  begin
    rng := UInt64($57DEA0000012ABCD) + t;
    for i := 0 to N - 1 do
    begin
      v := nx; m := Cardinal(v mod 16);
      if m < 3 then data[i] := Byte(v)
      else if m < 6 then data[i] := Byte(v mod 4)
      else if m < 9 then begin if (i and 1) <> 0 then data[i] := $5A else data[i] := $A5; end
      else if m < 12 then data[i] := $EE
      else data[i] := Byte(i mod 97);
    end;
    for k := 0 to 3 do
    begin
      cs := FL2_createCStream;
      FL2_initCStream(cs, 6);
      inb.src := data; inb.size := N; inb.pos := 0;
      ob.dst := outb; ob.size := cap; ob.pos := 0;
      while inb.pos < inb.size do
      begin
        c := inb.size - inb.pos; if c > insz[k] then c := insz[k];
        chunk.src := data + inb.pos; chunk.size := c; chunk.pos := 0;
        r := FL2_compressStream(cs, @ob, @chunk);
        if FL2_isError(r) then
        begin WriteLn('s t=', t, ' k=', k, ' CERR ', FL2_getErrorName(r)); Break; end;
        inb.pos := inb.pos + chunk.pos;
      end;
      repeat r := FL2_endStream(cs, @ob) until FL2_isError(r) or (r = 0);
      if FL2_isError(r) then
      begin
        WriteLn('s t=', t, ' k=', k, ' EERR ', FL2_getErrorName(r));
        FL2_freeCStream(cs); Continue;
      end;
      total := ob.pos;
      h := UInt64(1469598103934665603);
      for i := 0 to total - 1 do begin h := h xor outb[i]; h := h * UInt64(1099511628211); end;
      WriteLn('s t=', t, ' k=', k, ' cs=', total, ' h=', IntToHex(h, 16));
      FL2_freeCStream(cs);

      ds := FL2_createDStream;
      FillChar(dec_^, N, 0);
      FL2_initDStream(ds);
      din.src := outb; din.size := total; din.pos := 0;
      dob.dst := dec_; dob.size := N + 4096; dob.pos := 0;
      while True do
      begin
        ci := din.size - din.pos; if ci > outsz[k] then ci := outsz[k];
        co := dob.size - dob.pos; if co > insz[k] then co := insz[k];
        if (ci = 0) and (co = 0) then Break;
        c2.src := outb + din.pos; c2.size := ci; c2.pos := 0;
        o2.dst := dec_ + dob.pos; o2.size := co; o2.pos := 0;
        dr := FL2_decompressStream(ds, @o2, @c2);
        din.pos := din.pos + c2.pos; dob.pos := dob.pos + o2.pos;
        if FL2_isError(dr) then
        begin WriteLn('s t=', t, ' k=', k, ' DERR ', FL2_getErrorName(dr)); Break; end;
        if dr = 0 then Break;
        if (c2.pos = 0) and (o2.pos = 0) then Break;
      end;
      if (dob.pos = N) and CompareMem(dec_, data, N) then ok := 1 else ok := 0;
      WriteLn('s t=', t, ' k=', k, ' ds=', dob.pos, ' match=', ok);
      FL2_freeDStream(ds);
    end;
  end;
  FL2_free(data); FL2_free(outb); FL2_free(dec_);
end.
