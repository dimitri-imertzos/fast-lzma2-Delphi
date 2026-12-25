unit FLZMA2.Lzma2EncCore;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 5b of 7 (part i): LZMA2 encoding primitives.

  Translated from lzma2_enc.c (Igor Pavlov / Conor McCarthy, public domain),
  covering the symbol encoders, price helpers, the fast-mode chunk encoder and
  the HC3 hash chain. The optimal parser and chunk framing follow in
  FLZMA2.Lzma2Enc.

  Everything here writes into the range coder, so arithmetic fidelity matters
  exactly as much as it did in module 3: a wrong price changes which match the
  parser picks, and a wrong symbol encoding corrupts the stream outright.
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
  FLZMA2.Lzma2Types, FLZMA2.RadixGet;

{ --- context lifecycle --- }
function  LZMA2_createECtx: PLZMA2_ECtx;
procedure LZMA2_freeECtx(enc: PLZMA2_ECtx);

{ --- literal probability slice, C macro LITERAL_PROBS --- }
function LITERAL_PROBS(enc: PLZMA2_ECtx; pos: size_t;
  prev_symbol: Cardinal): PLZMA2_prob; inline;
function LEN_TO_DIST_STATE(len: Cardinal): Cardinal; inline;
function IS_LIT_STATE(state: size_t): Boolean; inline;

{ --- price helpers --- }
function LZMA_getRepLen1Price(enc: PLZMA2_ECtx; state, pos_state: size_t): Cardinal;
function LZMA_getRepPrice(enc: PLZMA2_ECtx; rep_index, state, pos_state: size_t): Cardinal;
function LZMA_getRepMatch0Price(enc: PLZMA2_ECtx; len, state, pos_state: size_t): Cardinal;
function LZMA_getLiteralPriceMatched(const prob_table: PLZMA2_prob;
  symbol: U32; match_byte: Cardinal): Cardinal;
function LZMA_getLiteralPrice(enc: PLZMA2_ECtx; pos, state: size_t;
  prev_symbol: Cardinal; symbol: U32; match_byte: Cardinal): Cardinal;

{ --- symbol encoders --- }
procedure LZMA_encodeLiteral(enc: PLZMA2_ECtx; pos: size_t; symbol: U32;
  prev_symbol: Cardinal);
procedure LZMA_encodeLiteralMatched(enc: PLZMA2_ECtx; const data_block: PByte;
  pos: size_t; symbol: U32);
procedure LZMA_encodeLiteralBuf(enc: PLZMA2_ECtx; const data_block: PByte;
  pos: size_t);
procedure LZMA_encodeLength(enc: PLZMA2_ECtx; len_prob_table: PLZMA2_lenStates;
  len: Cardinal; pos_state: size_t);
procedure LZMA_encodeRepMatchShort(enc: PLZMA2_ECtx; pos_state: size_t);
procedure LZMA_encodeRepMatchLong(enc: PLZMA2_ECtx; len, rep: Cardinal;
  pos_state: size_t);
procedure LZMA_encodeNormalMatch(enc: PLZMA2_ECtx; len: Cardinal; dist: U32;
  pos_state: size_t);

{ --- length price tables --- }
procedure LZMA_lengthStates_SetPrices(const probs: PLZMA2_prob;
  start_price: U32; prices: PCardinal);
procedure LZMA_lengthStates_updatePrices(enc: PLZMA2_ECtx;
  ls: PLZMA2_lenStates);

{ --- distance slots (fastpos.h from XZ) --- }
function LZMA_fastDistShift(n: Cardinal): Cardinal; inline;
function LZMA_fastDistResult(dist: U32; n: Cardinal): Cardinal; inline;
function LZMA_getDistSlot(distance: U32): size_t;

{ --- fast mode --- }
function LZMA_encodeChunkFast(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl: Integer; pos: size_t;
  uncompressed_end: size_t): size_t;

{ --- optimal-parse chain reversal --- }
procedure LZMA_reverseOptimalChain(opt_buf: PLZMA2_node; cur: size_t);

{ --- state reset --- }
procedure LZMA_lengthStates_Reset(ls: PLZMA2_lenStates; fast_length: Cardinal);
procedure LZMA_encoderStates_Reset(es: PLZMA2_encStates; lc, lp: Cardinal;
  fast_length: Cardinal);
procedure LZMA2_reset(enc: PLZMA2_ECtx; max_distance: size_t);
function  LZMA_getLcLpPbCode(enc: PLZMA2_ECtx): Byte;
function  LZMA2_getDictSizeProp(dictionary_size: size_t): Byte;
function  LZMA2_compressBound(src_size: size_t): size_t;
function  LZMA2_encMemoryUsage(chain_log: Cardinal; strategy: FL2_strategy;
  thread_count: Cardinal): size_t;

{ --- HC3 hash chain (hybrid/ultra mode) --- }
procedure LZMA_hashReset(enc: PLZMA2_ECtx; dictionary_bits_3: Cardinal);
function  LZMA_hashCreate(enc: PLZMA2_ECtx; dictionary_bits_3: Cardinal): Integer;
function  LZMA2_hashAlloc(enc: PLZMA2_ECtx;
  const options: PFL2_lzma2Parameters): Integer;
function  LZMA_hashGetMatches(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  pos: NativeInt; length_limit: size_t; match: RMF_match): size_t;

implementation

{ ---------------------------------------------------------------------------
    Context lifecycle
  --------------------------------------------------------------------------- }

function LZMA2_createECtx: PLZMA2_ECtx;
var
  enc: PLZMA2_ECtx;
begin
  enc := PLZMA2_ECtx(FL2_malloc(SizeOf(LZMA2_ECtx)));
  if enc = nil then
    Exit(nil);

  enc^.lc := 3;
  enc^.lp := 0;
  enc^.pb := 2;
  enc^.fast_length := 48;
  enc^.len_end_max := kOptimizerBufferSize - 1;
  enc^.lit_pos_mask := (size_t(1) shl enc^.lp) - 1;
  enc^.pos_mask := (size_t(1) shl enc^.pb) - 1;
  enc^.match_cycles := 1;
  enc^.strategy := FL2_ultra;
  enc^.match_price_count := 0;
  enc^.rep_len_price_count := 0;
  enc^.dist_price_table_size := kDistTableSizeMax;
  enc^.hash_buf := nil;
  enc^.hash_dict_3 := 0;
  enc^.chain_mask_3 := 0;
  enc^.hash_alloc_3 := 0;
  Result := enc;
end;

procedure LZMA2_freeECtx(enc: PLZMA2_ECtx);
begin
  if enc = nil then
    Exit;
  FL2_free(enc^.hash_buf);
  FL2_free(enc);
end;

{ ---------------------------------------------------------------------------
    Small macros
  --------------------------------------------------------------------------- }

{ C: enc->states.literal_probs
      + ((((pos) & enc->lit_pos_mask) << enc->lc)
         + ((prev_symbol) >> (8 - enc->lc))) * kNumLiterals * kNumLitTables }
function LITERAL_PROBS(enc: PLZMA2_ECtx; pos: size_t;
  prev_symbol: Cardinal): PLZMA2_prob;
begin
  Result := PLZMA2_prob(@enc^.states.literal_probs[0]) +
    ((((pos and enc^.lit_pos_mask) shl enc^.lc) +
      (prev_symbol shr (8 - enc^.lc))) * kNumLiterals * kNumLitTables);
end;

function LEN_TO_DIST_STATE(len: Cardinal): Cardinal;
begin
  if len < kNumLenToPosStates + 1 then
    Result := len - 2
  else
    Result := kNumLenToPosStates - 1;
end;

function IS_LIT_STATE(state: size_t): Boolean;
begin
  Result := state < 7;
end;

{ ---------------------------------------------------------------------------
    Prices
  --------------------------------------------------------------------------- }

function LZMA_getRepLen1Price(enc: PLZMA2_ECtx; state, pos_state: size_t): Cardinal;
var
  rep_G0_prob, rep0_long_prob: Cardinal;
begin
  rep_G0_prob := enc^.states.is_rep_G0[state];
  rep0_long_prob := enc^.states.is_rep0_long[state][pos_state];
  Result := GET_PRICE_0(rep_G0_prob) + GET_PRICE_0(rep0_long_prob);
end;

function LZMA_getRepPrice(enc: PLZMA2_ECtx; rep_index, state, pos_state: size_t): Cardinal;
var
  price: Cardinal;
  rep_G0_prob, rep0_long_prob, rep_G1_prob, rep_G2_prob: Cardinal;
begin
  rep_G0_prob := enc^.states.is_rep_G0[state];
  if rep_index = 0 then
  begin
    rep0_long_prob := enc^.states.is_rep0_long[state][pos_state];
    price := GET_PRICE_0(rep_G0_prob);
    price := price + GET_PRICE_1(rep0_long_prob);
  end
  else
  begin
    rep_G1_prob := enc^.states.is_rep_G1[state];
    price := GET_PRICE_1(rep_G0_prob);
    if rep_index = 1 then
      price := price + GET_PRICE_0(rep_G1_prob)
    else
    begin
      rep_G2_prob := enc^.states.is_rep_G2[state];
      price := price + GET_PRICE_1(rep_G1_prob);
      price := price + GET_PRICE(rep_G2_prob, rep_index - 2);
    end;
  end;
  Result := price;
end;

function LZMA_getRepMatch0Price(enc: PLZMA2_ECtx; len, state, pos_state: size_t): Cardinal;
var
  rep_G0_prob, rep0_long_prob: Cardinal;
begin
  rep_G0_prob := enc^.states.is_rep_G0[state];
  rep0_long_prob := enc^.states.is_rep0_long[state][pos_state];
  Result := enc^.states.rep_len_states.prices[pos_state][len - kMatchLenMin] +
            GET_PRICE_0(rep_G0_prob) +
            GET_PRICE_1(rep0_long_prob);
end;

function LZMA_getLiteralPriceMatched(const prob_table: PLZMA2_prob;
  symbol: U32; match_byte: Cardinal): Cardinal;
var
  price: Cardinal;
  offs: Cardinal;
begin
  price := 0;
  offs := $100;
  symbol := symbol or $100;
  repeat
    match_byte := match_byte shl 1;
    price := price + GET_PRICE(prob_table[offs + (match_byte and offs) +
                                          (symbol shr 8)], (symbol shr 7) and 1);
    symbol := symbol shl 1;
    offs := offs and not (match_byte xor symbol);
  until symbol >= $10000;
  Result := price;
end;

function LZMA_getLiteralPrice(enc: PLZMA2_ECtx; pos, state: size_t;
  prev_symbol: Cardinal; symbol: U32; match_byte: Cardinal): Cardinal;
var
  prob_table: PLZMA2_prob;
  price: Cardinal;
begin
  prob_table := LITERAL_PROBS(enc, pos, prev_symbol);
  if IS_LIT_STATE(state) then
  begin
    price := 0;
    symbol := symbol or $100;
    repeat
      price := price + GET_PRICE(prob_table[symbol shr 8], (symbol shr 7) and 1);
      symbol := symbol shl 1;
    until symbol >= $10000;
    Exit(price);
  end;
  Result := LZMA_getLiteralPriceMatched(prob_table, symbol, match_byte);
end;

{ ---------------------------------------------------------------------------
    Symbol encoders
  --------------------------------------------------------------------------- }

procedure LZMA_encodeLiteral(enc: PLZMA2_ECtx; pos: size_t; symbol: U32;
  prev_symbol: Cardinal);
var
  prob_table: PLZMA2_prob;
begin
  RC_encodeBit0(@enc^.rc,
    @enc^.states.is_match[enc^.states.state][pos and enc^.pos_mask]);
  enc^.states.state := kLiteralNextStates[enc^.states.state];

  prob_table := LITERAL_PROBS(enc, pos, prev_symbol);
  symbol := symbol or $100;
  repeat
    RC_encodeBit(@enc^.rc, prob_table + (symbol shr 8), symbol and (1 shl 7));
    symbol := symbol shl 1;
  until symbol >= $10000;
end;

procedure LZMA_encodeLiteralMatched(enc: PLZMA2_ECtx; const data_block: PByte;
  pos: size_t; symbol: U32);
var
  match_symbol: Cardinal;
  prob_table: PLZMA2_prob;
  offset: Cardinal;
  prob_index: size_t;
begin
  RC_encodeBit0(@enc^.rc,
    @enc^.states.is_match[enc^.states.state][pos and enc^.pos_mask]);
  enc^.states.state := kLiteralNextStates[enc^.states.state];

  match_symbol := data_block[pos - enc^.states.reps[0] - 1];
  prob_table := LITERAL_PROBS(enc, pos, data_block[pos - 1]);
  offset := $100;
  symbol := symbol or $100;
  repeat
    match_symbol := match_symbol shl 1;
    prob_index := offset + (match_symbol and offset) + (symbol shr 8);
    RC_encodeBit(@enc^.rc, prob_table + prob_index, symbol and (1 shl 7));
    symbol := symbol shl 1;
    offset := offset and not (match_symbol xor symbol);
  until symbol >= $10000;
end;

procedure LZMA_encodeLiteralBuf(enc: PLZMA2_ECtx; const data_block: PByte;
  pos: size_t);
var
  symbol: U32;
  prev_symbol: Cardinal;
begin
  symbol := data_block[pos];
  if IS_LIT_STATE(enc^.states.state) then
  begin
    prev_symbol := data_block[pos - 1];
    LZMA_encodeLiteral(enc, pos, symbol, prev_symbol);
  end
  else
    LZMA_encodeLiteralMatched(enc, data_block, pos, symbol);
end;

procedure LZMA_lengthStates_SetPrices(const probs: PLZMA2_prob;
  start_price: U32; prices: PCardinal);
var
  i: size_t;
  prob: U32;
  price: U32;
begin
  i := 0;
  while i < 8 do
  begin
    prob := probs[4 + (i shr 1)];
    price := start_price + GET_PRICE(probs[1], i shr 2) +
             GET_PRICE(probs[2 + (i shr 2)], (i shr 1) and 1);
    prices[i] := price + GET_PRICE_0(prob);
    prices[i + 1] := price + GET_PRICE_1(prob);
    Inc(i, 2);
  end;
end;

procedure LZMA_lengthStates_updatePrices(enc: PLZMA2_ECtx;
  ls: PLZMA2_lenStates);
var
  b, a, c: U32;
  pos_state: size_t;
  prices: PCardinal;
  probs: PLZMA2_prob;
  i: size_t;
  sym: size_t;
  price: U32;
  bit: size_t;
  prob: Cardinal;
  size: size_t;
begin
  prob := ls^.choice;
  b := GET_PRICE_1(prob);
  a := GET_PRICE_0(prob);
  c := b + GET_PRICE_0(ls^.low[0]);
  for pos_state := 0 to enc^.pos_mask do
  begin
    prices := @ls^.prices[pos_state][0];
    probs := PLZMA2_prob(@ls^.low[0]) + (pos_state shl (1 + kLenNumLowBits));
    LZMA_lengthStates_SetPrices(probs, a, prices);
    LZMA_lengthStates_SetPrices(probs + kLenNumLowSymbols, c,
                                prices + kLenNumLowSymbols);
  end;

  i := ls^.table_size;

  if i > kLenNumLowSymbols * 2 then
  begin
    probs := @ls^.high[0];
    prices := PCardinal(@ls^.prices[0][0]) + kLenNumLowSymbols * 2;
    i := (i - (kLenNumLowSymbols * 2 - 1)) shr 1;
    b := b + GET_PRICE_1(ls^.low[0]);
    repeat
      Dec(i);
      sym := i + (1 shl (kLenNumHighBits - 1));
      price := b;
      repeat
        bit := sym and 1;
        sym := sym shr 1;
        price := price + GET_PRICE(probs[sym], bit);
      until sym < 2;

      prob := probs[i + (1 shl (kLenNumHighBits - 1))];
      prices[i * 2] := price + GET_PRICE_0(prob);
      prices[i * 2 + 1] := price + GET_PRICE_1(prob);
    until i = 0;

    size := (ls^.table_size - kLenNumLowSymbols * 2) * SizeOf(Cardinal);
    for pos_state := 1 to enc^.pos_mask do
      Move((PCardinal(@ls^.prices[0][0]) + kLenNumLowSymbols * 2)^,
           (PCardinal(@ls^.prices[pos_state][0]) + kLenNumLowSymbols * 2)^,
           size);
  end;
end;

{ Rare enough that not inlining is faster overall }
procedure LZMA_encodeLength_MidHigh(enc: PLZMA2_ECtx;
  len_prob_table: PLZMA2_lenStates; len: Cardinal; pos_state: size_t);
begin
  RC_encodeBit1(@enc^.rc, @len_prob_table^.choice);
  if len < kLenNumLowSymbols * 2 then
  begin
    RC_encodeBit0(@enc^.rc, @len_prob_table^.low[0]);
    RC_encodeBitTree(@enc^.rc,
      PLZMA2_prob(@len_prob_table^.low[0]) + kLenNumLowSymbols +
        (pos_state shl (1 + kLenNumLowBits)),
      kLenNumLowBits, len - kLenNumLowSymbols);
  end
  else
  begin
    RC_encodeBit1(@enc^.rc, @len_prob_table^.low[0]);
    RC_encodeBitTree(@enc^.rc, @len_prob_table^.high[0], kLenNumHighBits,
                     len - kLenNumLowSymbols * 2);
  end;
end;

procedure LZMA_encodeLength(enc: PLZMA2_ECtx; len_prob_table: PLZMA2_lenStates;
  len: Cardinal; pos_state: size_t);
begin
  len := len - kMatchLenMin;
  if len < kLenNumLowSymbols then
  begin
    RC_encodeBit0(@enc^.rc, @len_prob_table^.choice);
    RC_encodeBitTree(@enc^.rc,
      PLZMA2_prob(@len_prob_table^.low[0]) + (pos_state shl (1 + kLenNumLowBits)),
      kLenNumLowBits, len);
  end
  else
    LZMA_encodeLength_MidHigh(enc, len_prob_table, len, pos_state);
end;

procedure LZMA_encodeRepMatchShort(enc: PLZMA2_ECtx; pos_state: size_t);
begin
  RC_encodeBit1(@enc^.rc, @enc^.states.is_match[enc^.states.state][pos_state]);
  RC_encodeBit1(@enc^.rc, @enc^.states.is_rep[enc^.states.state]);
  RC_encodeBit0(@enc^.rc, @enc^.states.is_rep_G0[enc^.states.state]);
  RC_encodeBit0(@enc^.rc, @enc^.states.is_rep0_long[enc^.states.state][pos_state]);
  enc^.states.state := kShortRepNextStates[enc^.states.state];
end;

procedure LZMA_encodeRepMatchLong(enc: PLZMA2_ECtx; len, rep: Cardinal;
  pos_state: size_t);
var
  distance: U32;
begin
  RC_encodeBit1(@enc^.rc, @enc^.states.is_match[enc^.states.state][pos_state]);
  RC_encodeBit1(@enc^.rc, @enc^.states.is_rep[enc^.states.state]);
  if rep = 0 then
  begin
    RC_encodeBit0(@enc^.rc, @enc^.states.is_rep_G0[enc^.states.state]);
    RC_encodeBit1(@enc^.rc, @enc^.states.is_rep0_long[enc^.states.state][pos_state]);
  end
  else
  begin
    distance := enc^.states.reps[rep];
    RC_encodeBit1(@enc^.rc, @enc^.states.is_rep_G0[enc^.states.state]);
    if rep = 1 then
      RC_encodeBit0(@enc^.rc, @enc^.states.is_rep_G1[enc^.states.state])
    else
    begin
      RC_encodeBit1(@enc^.rc, @enc^.states.is_rep_G1[enc^.states.state]);
      RC_encodeBit(@enc^.rc, @enc^.states.is_rep_G2[enc^.states.state], rep - 2);
      if rep = 3 then
        enc^.states.reps[3] := enc^.states.reps[2];
      enc^.states.reps[2] := enc^.states.reps[1];
    end;
    enc^.states.reps[1] := enc^.states.reps[0];
    enc^.states.reps[0] := distance;
  end;
  LZMA_encodeLength(enc, @enc^.states.rep_len_states, len, pos_state);
  enc^.states.state := kRepNextStates[enc^.states.state];
  Inc(enc^.rep_len_price_count);
end;

{ ---------------------------------------------------------------------------
    Distance slots -- based on fastpos.h from XZ
  --------------------------------------------------------------------------- }

function LZMA_fastDistShift(n: Cardinal): Cardinal;
begin
  Result := n * (kFastDistBits - 1);
end;

function LZMA_fastDistResult(dist: U32; n: Cardinal): Cardinal;
begin
  Result := distance_table[dist shr LZMA_fastDistShift(n)] +
            2 * LZMA_fastDistShift(n);
end;

function LZMA_getDistSlot(distance: U32): size_t;
var
  limit: U32;
begin
  limit := U32(1) shl kFastDistBits;
  { Small enough to read straight out of the precalculated table }
  if distance < limit then
    Exit(distance_table[distance]);
  limit := limit shl LZMA_fastDistShift(1);
  if distance < limit then
    Exit(LZMA_fastDistResult(distance, 1));
  Result := LZMA_fastDistResult(distance, 2);
end;

procedure LZMA_encodeNormalMatch(enc: PLZMA2_ECtx; len: Cardinal; dist: U32;
  pos_state: size_t);
var
  dist_slot: size_t;
  footer_bits: Cardinal;
  base: size_t;
  dist_reduced: Cardinal;
begin
  RC_encodeBit1(@enc^.rc, @enc^.states.is_match[enc^.states.state][pos_state]);
  RC_encodeBit0(@enc^.rc, @enc^.states.is_rep[enc^.states.state]);
  enc^.states.state := kMatchNextStates[enc^.states.state];

  LZMA_encodeLength(enc, @enc^.states.len_states, len, pos_state);

  dist_slot := LZMA_getDistSlot(dist);
  RC_encodeBitTree(@enc^.rc,
    @enc^.states.dist_slot_encoders[LEN_TO_DIST_STATE(len)][0],
    kNumPosSlotBits, Cardinal(dist_slot));
  if dist_slot >= kStartPosModelIndex then
  begin
    footer_bits := Cardinal(dist_slot shr 1) - 1;
    base := (2 or (dist_slot and 1)) shl footer_bits;
    dist_reduced := Cardinal(dist - base);
    if dist_slot < kEndPosModelIndex then
      { Note the negative offset: dist_encoders is indexed from base minus the
        slot, exactly as in the C. }
      RC_encodeBitTreeReverse(@enc^.rc,
        PLZMA2_prob(@enc^.states.dist_encoders[0]) + base - dist_slot - 1,
        footer_bits, dist_reduced)
    else
    begin
      RC_encodeDirect(@enc^.rc, dist_reduced shr kNumAlignBits,
                      footer_bits - kNumAlignBits);
      RC_encodeBitTreeReverse(@enc^.rc,
        @enc^.states.dist_align_encoders[0], kNumAlignBits,
        dist_reduced and kAlignMask);
    end;
  end;
  enc^.states.reps[3] := enc^.states.reps[2];
  enc^.states.reps[2] := enc^.states.reps[1];
  enc^.states.reps[1] := enc^.states.reps[0];
  enc^.states.reps[0] := dist;

  Inc(enc^.match_price_count);
end;

{ ---------------------------------------------------------------------------
    Fast mode chunk encoder

    A lazy matcher borrowed from ZSTD: take the RMF match, compare against the
    four rep distances, then look one and two positions ahead to see whether a
    later match is worth more than the bytes it would cost to emit literals
    first. The gain formulas are approximations, not true prices.
  --------------------------------------------------------------------------- }

const
  { Table of distance restrictions for short matches }
  max_dist_table: array[0..4] of U32 = (0, 0, 0, 1 shl 6, 1 shl 14);

function LZMA_encodeChunkFast(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl: Integer; pos: size_t;
  uncompressed_end: size_t): size_t;
label
  _encode;
var
  pos_mask: size_t;
  prev: size_t;
  search_depth: Cardinal;
  max_len: size_t;
  data, data_2: PByte;
  best_match, best_rep, rep_match, next_match: RMF_match;
  next: size_t;
  gain1, gain2: Integer;
begin
  pos_mask := enc^.pos_mask;
  prev := pos;
  search_depth := tbl^.params.depth;

  while (pos < uncompressed_end) and (enc^.rc.out_index < enc^.chunk_size) do
  begin
    { Get a match from the table, extended to its full length }
    best_match := RMF_getMatch(block, tbl, search_depth, struct_tbl, pos);
    if best_match.length < kMatchLenMin then
    begin
      Inc(pos);
      Continue;
    end;
    { Use if near enough }
    if (best_match.length >= 5) or
       (best_match.dist < max_dist_table[best_match.length]) then
      best_match.dist := best_match.dist + kNumReps
    else
      best_match.length := 0;

    max_len := MIN(size_t(kMatchLenMax), block.&end - pos);
    data := block.data + pos;

    best_rep.length := 0;
    best_rep.dist := 0;
    { Search all of the rep distances }
    rep_match.dist := 0;
    while rep_match.dist < kNumReps do
    begin
      data_2 := data - enc^.states.reps[rep_match.dist] - 1;
      if MEM_read16(data) = MEM_read16(data_2) then
      begin
        rep_match.length := U32(ZSTD_count(data + 2, data_2 + 2,
                                           data + max_len) + 2);
        if rep_match.length >= max_len then
        begin
          best_match := rep_match;
          goto _encode;
        end;
        if rep_match.length > best_rep.length then
          best_rep := rep_match;
      end;
      Inc(rep_match.dist);
    end;

    { Encode if it is kMatchLenMax or completes the block }
    if best_match.length >= max_len then
      goto _encode;

    if best_rep.length >= 2 then
    begin
      if best_rep.length > best_match.length then
        best_match := best_rep
      else
      begin
        { Modified ZSTD scheme for estimating cost }
        gain2 := Integer(best_rep.length * 3 - best_rep.dist);
        gain1 := Integer(best_match.length * 3 -
                         ZSTD_highbit32(best_match.dist + 1) + 1);
        if gain2 > gain1 then
          best_match := best_rep;
      end;
    end;

    if best_match.length < kMatchLenMin then
    begin
      Inc(pos);
      Continue;
    end;

    next := pos + 1;
    while (best_match.length < kMatchLenMax) and (next < uncompressed_end) do
    begin
      { lazy matching scheme from ZSTD }
      next_match := RMF_getNextMatch(block, tbl, search_depth, struct_tbl, next);
      if next_match.length >= kMatchLenMin then
      begin
        best_rep.length := 0;
        data := block.data + next;
        max_len := MIN(size_t(kMatchLenMax), block.&end - next);
        rep_match.dist := 0;
        while rep_match.dist < kNumReps do
        begin
          data_2 := data - enc^.states.reps[rep_match.dist] - 1;
          if MEM_read16(data) = MEM_read16(data_2) then
          begin
            rep_match.length := U32(ZSTD_count(data + 2, data_2 + 2,
                                               data + max_len) + 2);
            if rep_match.length > best_rep.length then
              best_rep := rep_match;
          end;
          Inc(rep_match.dist);
        end;
        if best_rep.length >= 3 then
        begin
          gain2 := Integer(best_rep.length * 3 - best_rep.dist);
          gain1 := Integer(best_match.length * 3 -
                           ZSTD_highbit32(U32(best_match.dist) + 1) + 1);
          if gain2 > gain1 then
          begin
            best_match := best_rep;
            pos := next;
          end;
        end;
        if (next_match.length >= 3) and (next_match.dist <> best_match.dist) then
        begin
          { raw approx }
          gain2 := Integer(next_match.length * 4 -
                           ZSTD_highbit32(U32(next_match.dist) + 1));
          gain1 := Integer(best_match.length * 4 -
                           ZSTD_highbit32(U32(best_match.dist) + 1) + 4);
          if gain2 > gain1 then
          begin
            best_match := next_match;
            best_match.dist := best_match.dist + kNumReps;
            pos := next;
            Inc(next);
            Continue;
          end;
        end;
      end;
      Inc(next);
      { Recheck next < uncompressed_end. uncompressed_end could be block.end
        so decrementing the max chunk size won't obviate the need. }
      if next >= uncompressed_end then
        Break;

      next_match := RMF_getNextMatch(block, tbl, search_depth, struct_tbl, next);
      if next_match.length < 4 then
        Break;

      data := block.data + next;
      max_len := MIN(size_t(kMatchLenMax), block.&end - next);
      best_rep.length := 0;

      rep_match.dist := 0;
      while rep_match.dist < kNumReps do
      begin
        data_2 := data - enc^.states.reps[rep_match.dist] - 1;
        if MEM_read16(data) = MEM_read16(data_2) then
        begin
          rep_match.length := U32(ZSTD_count(data + 2, data_2 + 2,
                                             data + max_len) + 2);
          if rep_match.length > best_rep.length then
            best_rep := rep_match;
        end;
        Inc(rep_match.dist);
      end;
      if best_rep.length >= 4 then
      begin
        gain2 := Integer(best_rep.length * 4 - (best_rep.dist shr 1));
        gain1 := Integer(best_match.length * 4 -
                         ZSTD_highbit32(U32(best_match.dist) + 1) + 1);
        if gain2 > gain1 then
        begin
          best_match := best_rep;
          pos := next;
        end;
      end;
      if next_match.dist <> best_match.dist then
      begin
        gain2 := Integer(next_match.length * 4 -
                         ZSTD_highbit32(U32(next_match.dist) + 1));
        gain1 := Integer(best_match.length * 4 -
                         ZSTD_highbit32(U32(best_match.dist) + 1) + 7);
        if gain2 > gain1 then
        begin
          best_match := next_match;
          best_match.dist := best_match.dist + kNumReps;
          pos := next;
          Inc(next);
          Continue;
        end;
      end;

      Break;
    end;

_encode:
    Assert(pos + best_match.length <= block.&end);

    while prev < pos do
    begin
      if enc^.rc.out_index >= enc^.chunk_limit then
        Exit(prev);

      if block.data[prev] <> block.data[prev - enc^.states.reps[0] - 1] then
      begin
        LZMA_encodeLiteralBuf(enc, block.data, prev);
        Inc(prev);
      end
      else
      begin
        LZMA_encodeRepMatchShort(enc, prev and pos_mask);
        Inc(prev);
      end;
    end;

    if best_match.length >= kMatchLenMin then
    begin
      if best_match.dist >= kNumReps then
      begin
        LZMA_encodeNormalMatch(enc, best_match.length,
                               best_match.dist - kNumReps, pos and pos_mask);
        pos := pos + best_match.length;
        prev := pos;
      end
      else
      begin
        LZMA_encodeRepMatchLong(enc, best_match.length, best_match.dist,
                                pos and pos_mask);
        pos := pos + best_match.length;
        prev := pos;
      end;
    end;
  end;

  while (prev < pos) and (enc^.rc.out_index < enc^.chunk_limit) do
  begin
    if block.data[prev] <> block.data[prev - enc^.states.reps[0] - 1] then
      LZMA_encodeLiteralBuf(enc, block.data, prev)
    else
      LZMA_encodeRepMatchShort(enc, prev and pos_mask);
    Inc(prev);
  end;
  Result := prev;
end;

{ ---------------------------------------------------------------------------
    Reverse the direction of the linked list generated by the optimal parser
  --------------------------------------------------------------------------- }

procedure LZMA_reverseOptimalChain(opt_buf: PLZMA2_node; cur: size_t);
var
  len: Cardinal;
  dist: U32;
  extra: Cardinal;
  next_len: Cardinal;
  next_dist: U32;
begin
  len := Cardinal(opt_buf[cur].len);
  dist := opt_buf[cur].dist;

  while True do
  begin
    extra := Cardinal(opt_buf[cur].extra);
    cur := cur - len;

    if extra <> 0 then
    begin
      opt_buf[cur].len := len;
      len := extra;
      if extra = 1 then
      begin
        opt_buf[cur].dist := dist;
        dist := kNullDist;
        Dec(cur);
      end
      else
      begin
        opt_buf[cur].dist := 0;
        Dec(cur);
        Dec(len);
        opt_buf[cur].dist := kNullDist;
        opt_buf[cur].len := 1;
        cur := cur - len;
      end;
    end;

    next_len := opt_buf[cur].len;
    next_dist := opt_buf[cur].dist;

    opt_buf[cur].dist := dist;
    opt_buf[cur].len := len;

    if cur = 0 then
      Break;

    len := next_len;
    dist := next_dist;
  end;
end;

{ ---------------------------------------------------------------------------
    State reset
  --------------------------------------------------------------------------- }

procedure LZMA_lengthStates_Reset(ls: PLZMA2_lenStates; fast_length: Cardinal);
var
  i: size_t;
begin
  ls^.choice := kProbInitValue;

  for i := 0 to (kNumPositionStatesMax shl (kLenNumLowBits + 1)) - 1 do
    ls^.low[i] := kProbInitValue;

  for i := 0 to kLenNumHighSymbols - 1 do
    ls^.high[i] := kProbInitValue;

  ls^.table_size := fast_length + 1 - kMatchLenMin;
end;

procedure LZMA_encoderStates_Reset(es: PLZMA2_encStates; lc, lp: Cardinal;
  fast_length: Cardinal);
var
  i, j, num: size_t;
begin
  es^.state := 0;

  for i := 0 to kNumReps - 1 do
    es^.reps[i] := 0;

  for i := 0 to kNumStates - 1 do
  begin
    for j := 0 to kNumPositionStatesMax - 1 do
    begin
      es^.is_match[i][j] := kProbInitValue;
      es^.is_rep0_long[i][j] := kProbInitValue;
    end;
    es^.is_rep[i] := kProbInitValue;
    es^.is_rep_G0[i] := kProbInitValue;
    es^.is_rep_G1[i] := kProbInitValue;
    es^.is_rep_G2[i] := kProbInitValue;
  end;

  { Only the slice actually addressable with this lc/lp is initialised, as in
    the C -- the rest of literal_probs is never read. }
  num := size_t(kNumLiterals * kNumLitTables) shl (lp + lc);
  for i := 0 to num - 1 do
    es^.literal_probs[i] := kProbInitValue;

  for i := 0 to kNumLenToPosStates - 1 do
    for j := 0 to (1 shl kNumPosSlotBits) - 1 do
      es^.dist_slot_encoders[i][j] := kProbInitValue;

  for i := 0 to (kNumFullDistances - kEndPosModelIndex) - 1 do
    es^.dist_encoders[i] := kProbInitValue;

  LZMA_lengthStates_Reset(@es^.len_states, fast_length);
  LZMA_lengthStates_Reset(@es^.rep_len_states, fast_length);

  for i := 0 to (1 shl kNumAlignBits) - 1 do
    es^.dist_align_encoders[i] := kProbInitValue;
end;

procedure LZMA2_reset(enc: PLZMA2_ECtx; max_distance: size_t);
var
  i: U32;
begin
  RC_reset(@enc^.rc);
  LZMA_encoderStates_Reset(@enc^.states, enc^.lc, enc^.lp, enc^.fast_length);
  enc^.pos_mask := (size_t(1) shl enc^.pb) - 1;
  enc^.lit_pos_mask := (size_t(1) shl enc^.lp) - 1;
  i := 0;
  while max_distance > (size_t(1) shl i) do
    Inc(i);
  enc^.dist_price_table_size := i * 2;
  enc^.rep_len_price_count := 0;
  enc^.match_price_count := 0;
end;

function LZMA_getLcLpPbCode(enc: PLZMA2_ECtx): Byte;
begin
  Result := Byte((enc^.pb * 5 + enc^.lp) * 9 + enc^.lc);
end;

function LZMA2_getDictSizeProp(dictionary_size: size_t): Byte;
var
  dict_size_prop: Byte;
  bit: Byte;
begin
  dict_size_prop := 0;
  for bit := 11 to 31 do
  begin
    if (size_t(2) shl bit) >= dictionary_size then
    begin
      dict_size_prop := (bit - 11) shl 1;
      Break;
    end;
    if (size_t(3) shl bit) >= dictionary_size then
    begin
      dict_size_prop := ((bit - 11) shl 1) or 1;
      Break;
    end;
  end;
  Result := dict_size_prop;
end;

function LZMA2_compressBound(src_size: size_t): size_t;
const
  { Minimum average uncompressed size. An average of half kChunkSize should be
    assumed to account for thread_count incomplete end chunks per block. LZMA
    expansion is < 2% so 1/16 is a safe overestimate. }
  chunk_min_avg = (kChunkSize - (kChunkSize div 16)) div 2;
begin
  Result := src_size + ((src_size + chunk_min_avg - 1) div chunk_min_avg) * 3 + 6;
end;

function LZMA2_encMemoryUsage(chain_log: Cardinal; strategy: FL2_strategy;
  thread_count: Cardinal): size_t;
var
  size: size_t;
begin
  size := SizeOf(LZMA2_ECtx);
  if strategy = FL2_ultra then
    size := size + SizeOf(LZMA2_hc3) + (size_t(SizeOf(U32)) shl chain_log) -
            SizeOf(U32);
  Result := size * thread_count;
end;

{ ---------------------------------------------------------------------------
    HC3 hash chain -- hybrid (ultra) mode only
  --------------------------------------------------------------------------- }

{ Reset the hash object for encoding a new slice of a block }
procedure LZMA_hashReset(enc: PLZMA2_ECtx; dictionary_bits_3: Cardinal);
begin
  enc^.hash_dict_3 := NativeInt(1) shl dictionary_bits_3;
  enc^.chain_mask_3 := enc^.hash_dict_3 - 1;
  FillChar(enc^.hash_buf^.table_3[0], SizeOf(enc^.hash_buf^.table_3), $FF);
end;

{ Create hash table and chain with dict size dictionary_bits_3.
  Frees any existing object. }
function LZMA_hashCreate(enc: PLZMA2_ECtx; dictionary_bits_3: Cardinal): Integer;
begin
  if enc^.hash_buf <> nil then
    FL2_free(enc^.hash_buf);

  enc^.hash_alloc_3 := NativeInt(1) shl dictionary_bits_3;
  enc^.hash_buf := PLZMA2_hc3(FL2_malloc(
    LZMA2_hc3AllocSize(size_t(enc^.hash_alloc_3))));

  if enc^.hash_buf = nil then
    Exit(1);

  LZMA_hashReset(enc, dictionary_bits_3);
  Result := 0;
end;

{ Create a hash chain for hybrid mode if options require one. Used for
  allocating before compression begins. Any existing table is reused if it is
  at least as large as required. }
function LZMA2_hashAlloc(enc: PLZMA2_ECtx;
  const options: PFL2_lzma2Parameters): Integer;
begin
  if (enc^.strategy = FL2_ultra) and
     (enc^.hash_alloc_3 < (NativeInt(1) shl options^.second_dict_bits)) then
    Exit(LZMA_hashCreate(enc, options^.second_dict_bits));
  Result := 0;
end;

{ C: ((((MEM_readLE32(data)) << 8) * 506832829U) >> (32 - kHash3Bits))

  The inner U32() cast around the product is essential and not decorative: in
  C the multiply is U32 * U32 and wraps at 32 bits, but Pascal widens the
  product to 64 bits, so without the cast the shift would yield a value far
  past the end of table_3. This is the general hazard when porting 32-bit
  hashes -- wherever C relies on unsigned wraparound BEFORE a shift or an
  index, the truncation must be written out. }
function GET_HASH_3(const data: PByte): size_t; inline;
begin
  Result := size_t(U32(U32(MEM_readLE32(data) shl 8) * U32(506832829)) shr
                   (32 - kHash3Bits));
end;

{ Find matches nearer than the match from the RMF. If none is at least as long
  as the RMF match (most likely), insert that match at the end of the list. }
function LZMA_hashGetMatches(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  pos: NativeInt; length_limit: size_t; match: RMF_match): size_t;
var
  hash_dict_3: NativeInt;
  data: PByte;
  tbl: PLZMA2_hc3;
  chain_mask_3: NativeInt;
  hash: size_t;
  first_3: NativeInt;
  max_len: size_t;
  cycles: Integer;
  end_index: NativeInt;
  match_3: NativeInt;
  data_2: PByte;
  len_test: size_t;
begin
  hash_dict_3 := enc^.hash_dict_3;
  data := block.data;
  tbl := enc^.hash_buf;
  chain_mask_3 := enc^.chain_mask_3;

  enc^.match_count := 0;
  enc^.hash_prev_index := MAX(enc^.hash_prev_index, pos - hash_dict_3);
  { Update hash tables and chains for any positions that were skipped }
  Inc(enc^.hash_prev_index);
  while enc^.hash_prev_index < pos do
  begin
    hash := GET_HASH_3(data + enc^.hash_prev_index);
    tbl^.hash_chain_3[enc^.hash_prev_index and chain_mask_3] := tbl^.table_3[hash];
    tbl^.table_3[hash] := S32(enc^.hash_prev_index);
    Inc(enc^.hash_prev_index);
  end;
  data := data + pos;

  hash := GET_HASH_3(data);
  first_3 := tbl^.table_3[hash];
  tbl^.table_3[hash] := S32(pos);

  max_len := 2;

  if first_3 >= 0 then
  begin
    cycles := Integer(enc^.match_cycles);
    if NativeInt(match.dist) < hash_dict_3 then
      end_index := pos - NativeInt(match.dist)
    else
      end_index := pos - hash_dict_3;
    match_3 := first_3;
    if match_3 >= end_index then
    begin
      repeat
        Dec(cycles);
        data_2 := block.data + match_3;
        len_test := ZSTD_count(data + 1, data_2 + 1, data + length_limit) + 1;
        if len_test > max_len then
        begin
          enc^.matches[enc^.match_count].length := U32(len_test);
          enc^.matches[enc^.match_count].dist := U32(pos - match_3 - 1);
          Inc(enc^.match_count);
          max_len := len_test;
          if len_test >= length_limit then
            Break;
        end;
        if cycles <= 0 then
          Break;
        match_3 := tbl^.hash_chain_3[match_3 and chain_mask_3];
      until not (match_3 >= end_index);
    end;
  end;
  tbl^.hash_chain_3[pos and chain_mask_3] := S32(first_3);
  if Cardinal(max_len) < match.length then
  begin
    { Insert the match from the RMF }
    enc^.matches[enc^.match_count] := match;
    Inc(enc^.match_count);
    Exit(match.length);
  end;
  Result := max_len;
end;

end.
