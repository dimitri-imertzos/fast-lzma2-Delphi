unit FLZMA2.Lzma2Enc;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 5d of 7: LZMA2 chunk framing.

  Translated from lzma2_enc.c (Igor Pavlov / Conor McCarthy, public domain):
  LZMA2_isqrt, LZMA2_isChunkIncompressible, LZMA2_encodeChunk and
  LZMA2_encode. This is the top of the encoder -- it drives the chunk loop,
  writes LZMA2 chunk headers, and falls back to stored chunks when
  compression does not pay.

  Two mechanics here are worth understanding before touching anything:

  * OUTPUT LANDS IN THE MATCH TABLE. The first chunk is written to a small
    temporary buffer; after kTempMinOutput bytes the encoder switches to
    writing directly over the match table it is still reading from, because
    by then the compressed output can never catch up with the read position.
    That is why the return value is measured against
    RMF_getTableAsOutputBuffer, and why the internal-error checks around it
    matter.

  * CHUNK HEADERS ARE WRITTEN AFTER THE PAYLOAD. Space is reserved up front
    (header_size), the body is encoded, and only then are the header bytes
    filled in -- because the compressed size is not known until the end. If
    the result did not shrink, the encoder rewinds the probability state to
    the saved copy and emits a stored chunk instead.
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
  FLZMA2.Common, FLZMA2.RangeEnc, FLZMA2.RadixTypes, FLZMA2.RadixMF,
  FLZMA2.Lzma2Types, FLZMA2.RadixGet, FLZMA2.Lzma2EncCore, FLZMA2.Lzma2Opt;

function LZMA2_isqrt(op: U32): U32;

function LZMA2_isChunkIncompressible(const tbl: PFL2_matchTable;
  block: FL2_dataBlock; start: size_t; strategy: Cardinal): Byte;

function LZMA2_encodeChunk(enc: PLZMA2_ECtx; tbl: PFL2_matchTable;
  block: FL2_dataBlock; pos, uncompressed_end: size_t): size_t;

{ stream_prop: >= 0 writes that byte ahead of the first chunk header, then is
  consumed. Pass -1 for none.
  Returns the number of bytes written, or an FL2_ERROR code. }
function LZMA2_encode(enc: PLZMA2_ECtx; tbl: PFL2_matchTable;
  block: FL2_dataBlock; const options: PFL2_lzma2Parameters;
  stream_prop: Integer; progress_in, progress_out: PFL2_atomic;
  canceled: PInteger): size_t;

implementation

{ Integer square root, from https://stackoverflow.com/a/1101217 }
function LZMA2_isqrt(op: U32): U32;
var
  res: U32;
  one: U32;
begin
  res := 0;
  { "one" starts at the highest power of four <= the argument. }
  one := U32(1) shl (ZSTD_highbit32(op) and not U32(1));

  while one <> 0 do
  begin
    if op >= res + one then
    begin
      op := op - (res + one);
      res := res + 2 * one;
    end;
    res := res shr 1;
    one := one shr 2;
  end;
  Result := res;
end;

const
  { Indexed [strategy][length]: fast, opt, ultra }
  incomp_max_dist_table: array[0..2, 0..4] of size_t = (
    (0, 0, 0,       1 shl 6,  1 shl 14),   { fast }
    (0, 0, 1 shl 6, 1 shl 14, 1 shl 22),   { opt }
    (0, 0, 1 shl 6, 1 shl 14, 1 shl 22));  { ultra }
  margin_divisor: array[0..2] of size_t = (60, 45, 120);
  dev_table: array[0..2] of U32 = (24, 24, 20);

function LZMA2_isChunkIncompressible(const tbl: PFL2_matchTable;
  block: FL2_dataBlock; start: size_t; strategy: Cardinal): Byte;
var
  &end: size_t;
  chunk_size: size_t;
  count: size_t;
  margin: size_t;
  terminator: size_t;
  prev_dist: size_t;
  pos: size_t;
  link: U32;
  length: size_t;
  dist: size_t;
  char_count: array[0..255] of U32;
  char_total: U32;
  avg: U32;
  i: size_t;
  delta: S32;
  sqrt_chunk: U32;
  tab: PU32Array;
  units: PRMF_unitArray;
begin
  if block.&end - start >= kMinTestChunkSize then
  begin
    tab := TableU32(tbl);
    units := PRMF_unitArray(tab);

    &end := MIN(start + kChunkSize, block.&end);
    chunk_size := &end - start;
    count := 0;
    margin := chunk_size div margin_divisor[strategy];
    terminator := start + margin;

    if tbl^.is_struct <> 0 then
    begin
      prev_dist := 0;
      pos := start;
      while pos < &end do
      begin
        link := units^[pos shr UNIT_BITS].links[pos and UNIT_MASK];
        if link = RADIX_NULL_LINK then
        begin
          Inc(pos);
          Inc(count);
          prev_dist := 0;
        end
        else
        begin
          length := units^[pos shr UNIT_BITS].lengths[pos and UNIT_MASK];
          dist := pos - link;
          if length > 4 then
          begin
            { Increase the cost if it's not the same match }
            if dist <> prev_dist then
              Inc(count);
          end
          else
          begin
            { Increment the cost for a short match. The cost is the entire
              length if it's too far }
            if dist < incomp_max_dist_table[strategy][length] then
              Inc(count)
            else
              count := count + length;
          end;
          pos := pos + length;
          prev_dist := dist;
        end;
        if count + terminator <= pos then
          Exit(0);
      end;
    end
    else
    begin
      prev_dist := 0;
      pos := start;
      while pos < &end do
      begin
        link := tab^[pos];
        if link = RADIX_NULL_LINK then
        begin
          Inc(pos);
          Inc(count);
          prev_dist := 0;
        end
        else
        begin
          length := link shr RADIX_LINK_BITS;
          dist := pos - (link and RADIX_LINK_MASK);
          if length > 4 then
          begin
            if dist <> prev_dist then
              Inc(count);
          end
          else
          begin
            if dist < incomp_max_dist_table[strategy][length] then
              Inc(count)
            else
              count := count + length;
          end;
          pos := pos + length;
          prev_dist := dist;
        end;
        if count + terminator <= pos then
          Exit(0);
      end;
    end;

    char_total := 0;
    { Expected normal character count * 4 }
    avg := U32(chunk_size div 64);

    FillChar(char_count, SizeOf(char_count), 0);
    for pos := start to &end - 1 do
      Inc(char_count[block.data[pos]], 4);
    { Sum the deviations. delta is signed; the square is accumulated into an
      unsigned total, as in the C. }
    for i := 0 to 255 do
    begin
      delta := S32(char_count[i] - avg);
      char_total := char_total + U32(delta * delta);
    end;
    if chunk_size = kChunkSize then
      sqrt_chunk := kSqrtChunkSize
    else
      sqrt_chunk := LZMA2_isqrt(U32(chunk_size));
    { Result based on character count std dev }
    if (LZMA2_isqrt(char_total) div sqrt_chunk) <= dev_table[strategy] then
      Exit(1)
    else
      Exit(0);
  end;
  Result := 0;
end;

function LZMA2_encodeChunk(enc: PLZMA2_ECtx; tbl: PFL2_matchTable;
  block: FL2_dataBlock; pos, uncompressed_end: size_t): size_t;
begin
  { The C used inline templates to specialise on strategy and table format. }
  if enc^.strategy = FL2_fast then
  begin
    if tbl^.is_struct <> 0 then
      Result := LZMA_encodeChunkFast(enc, block, tbl, 1, pos, uncompressed_end)
    else
      Result := LZMA_encodeChunkFast(enc, block, tbl, 0, pos, uncompressed_end);
  end
  else
  begin
    if tbl^.is_struct <> 0 then
      Result := LZMA_encodeChunkBest(enc, block, tbl, 1, pos, uncompressed_end)
    else
      Result := LZMA_encodeChunkBest(enc, block, tbl, 0, pos, uncompressed_end);
  end;
end;

function LZMA2_encode(enc: PLZMA2_ECtx; tbl: PFL2_matchTable;
  block: FL2_dataBlock; const options: PFL2_lzma2Parameters;
  stream_prop: Integer; progress_in, progress_out: PFL2_atomic;
  canceled: PInteger): size_t;
var
  start: size_t;
  out_dest: PByte;
  encode_properties: Byte;
  incompressible: Byte;
  pos: size_t;
  header_size: size_t;
  saved_states: PLZMA2_encStates;
  next_index: size_t;
  cur: size_t;
  &end: size_t;
  compressed_size: size_t;
  uncompressed_size: size_t;
  header: PByte;
  store_chunk: Boolean;
begin
  start := block.start;

  { Output starts in the temp buffer }
  out_dest := @enc^.out_buf[0];
  enc^.chunk_size := kTempMinOutput;
  enc^.chunk_limit := kTempBufferSize - kMaxMatchEncodeSize * 2;

  { Each encoder writes a properties byte because the upstream encoder(s)
    could write only uncompressed chunks with no properties. }
  encode_properties := 1;
  incompressible := 0;

  if block.&end <= block.start then
    Exit(0);

  enc^.lc := options^.lc;
  enc^.lp := MIN(options^.lp, Cardinal(kNumLiteralPosBitsMax));

  if enc^.lc + enc^.lp > kLcLpMax then
    enc^.lc := kLcLpMax - enc^.lp;

  enc^.pb := MIN(options^.pb, Cardinal(kNumPositionBitsMax));
  enc^.strategy := options^.strategy;
  enc^.fast_length := MIN(options^.fast_length, Cardinal(kMatchLenMax));
  enc^.match_cycles := MIN(options^.match_cycles, Cardinal(kMatchesMax - 1));

  LZMA2_reset(enc, block.&end);

  if enc^.strategy = FL2_ultra then
  begin
    { Create a hash chain to put the encoder into hybrid mode }
    if enc^.hash_alloc_3 < (NativeInt(1) shl options^.second_dict_bits) then
    begin
      if LZMA_hashCreate(enc, options^.second_dict_bits) <> 0 then
        Exit(FL2_ERROR(FL2_error_memory_allocation));
    end
    else
      LZMA_hashReset(enc, options^.second_dict_bits);

    if start >= size_t(enc^.hash_dict_3) then
      enc^.hash_prev_index := NativeInt(start - size_t(enc^.hash_dict_3))
    else
      enc^.hash_prev_index := -1;
  end;
  enc^.len_end_max := kOptimizerBufferSize - 1;

  { Limit the matches near the end of this slice to not exceed block.end }
  RMF_limitLengths(tbl, block.&end);

  { The C declared saved_states as a local; it is ~66 KB, so it is heap
    allocated here rather than placed on the stack. }
  saved_states := PLZMA2_encStates(FL2_malloc(SizeOf(LZMA2_encStates)));
  if saved_states = nil then
    Exit(FL2_ERROR(FL2_error_memory_allocation));
  try
    pos := start;
    while pos < block.&end do
    begin
      header_size := Ord(stream_prop >= 0);
      if encode_properties <> 0 then
        header_size := header_size + kChunkHeaderSize + 1
      else
        header_size := header_size + kChunkHeaderSize;

      RC_reset(@enc^.rc);
      RC_setOutputBuffer(@enc^.rc, out_dest + header_size);

      if incompressible = 0 then
      begin
        cur := pos;
        if enc^.strategy = FL2_fast then
          &end := MIN(block.&end,
                      pos + kMaxChunkUncompressedSize - kMatchLenMax + 1)
        else
          { last byte of opt_buf unused }
          &end := MIN(block.&end,
                      pos + kMaxChunkUncompressedSize - kOptimizerBufferSize + 2);

        { Copy states in case chunk is incompressible }
        saved_states^ := enc^.states;

        if pos = 0 then
        begin
          { First byte of the dictionary }
          LZMA_encodeLiteral(enc, 0, block.data[0], 0);
          Inc(cur);
        end;
        if pos = start then
        begin
          { After kTempMinOutput bytes we can write data to the match table
            because the compressed data will never catch up with the table
            position being read. }
          cur := LZMA2_encodeChunk(enc, tbl, block, cur, &end);

          if header_size + enc^.rc.out_index > kTempBufferSize then
            Exit(FL2_ERROR(FL2_error_internal));

          { Switch to the match table as output buffer }
          out_dest := RMF_getTableAsOutputBuffer(tbl, start);
          Move(enc^.out_buf[0], out_dest^, header_size + enc^.rc.out_index);
          enc^.rc.out_buffer := out_dest + header_size;

          { Now encode up to the full chunk size }
          enc^.chunk_size := kChunkSize;
          enc^.chunk_limit := kMaxChunkCompressedSize - kMaxMatchEncodeSize * 2;
        end;
        next_index := LZMA2_encodeChunk(enc, tbl, block, cur, &end);
        RC_flush(@enc^.rc);
      end
      else
        next_index := MIN(pos + kChunkSize, block.&end);

      compressed_size := enc^.rc.out_index;
      uncompressed_size := next_index - pos;

      if (compressed_size > kMaxChunkCompressedSize) or
         (uncompressed_size > kMaxChunkUncompressedSize) then
        Exit(FL2_ERROR(FL2_error_internal));

      header := out_dest;

      if stream_prop >= 0 then
      begin
        header^ := Byte(stream_prop);
        Inc(header);
        stream_prop := -1;
      end;

      header[1] := Byte((uncompressed_size - 1) shr 8);
      header[2] := Byte(uncompressed_size - 1);

      { Output an uncompressed chunk if necessary }
      store_chunk := (incompressible <> 0) or
                     (uncompressed_size + 3 <= compressed_size + header_size);
      if store_chunk then
      begin
        if pos = 0 then
          header[0] := kChunkUncompressedDictReset
        else
          header[0] := kChunkUncompressed;

        { Copy uncompressed data into the output }
        Move((block.data + pos)^, (header + 3)^, uncompressed_size);

        compressed_size := uncompressed_size;
        header_size := 3 + size_t(header - out_dest);

        { Restore states if compression was attempted }
        if incompressible = 0 then
          enc^.states := saved_states^;
      end
      else
      begin
        if pos = 0 then
          header[0] := kChunkCompressedFlag or kChunkAllReset
        else if encode_properties <> 0 then
          header[0] := kChunkCompressedFlag or kChunkStatePropertiesReset
        else
          header[0] := kChunkCompressedFlag or kChunkNothingReset;

        header[0] := header[0] or Byte((uncompressed_size - 1) shr 16);
        header[3] := Byte((compressed_size - 1) shr 8);
        header[4] := Byte(compressed_size - 1);
        if encode_properties <> 0 then
        begin
          header[5] := LZMA_getLcLpPbCode(enc);
          encode_properties := 0;
        end;
      end;

      if (incompressible <> 0) or
         (uncompressed_size + 3 <= compressed_size +
            (compressed_size shr kRandomFilterMarginBits) + header_size) then
        { Test the next chunk for compressibility }
        incompressible := LZMA2_isChunkIncompressible(tbl, block, next_index,
                                                      Cardinal(Ord(enc^.strategy)));

      out_dest := out_dest + compressed_size + header_size;

      { Update progress concurrently with other encoder threads }
      FL2_atomic_add(progress_in^, FL2_atomic(next_index - pos));
      FL2_atomic_add(progress_out^, FL2_atomic(compressed_size + header_size));

      pos := next_index;

      if canceled^ <> 0 then
        Exit(FL2_ERROR(FL2_error_canceled));
    end;
    Result := size_t(out_dest - RMF_getTableAsOutputBuffer(tbl, start));
  finally
    FL2_free(saved_states);
  end;
end;

end.
