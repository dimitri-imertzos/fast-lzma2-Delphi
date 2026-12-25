unit FLZMA2.Lzma2Opt;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 5c of 7: LZMA2 optimal parser.

  Translated from lzma2_enc.c (Igor Pavlov / Conor McCarthy, public domain),
  covering LZMA_optimalParse, the optimizer initialisation, the distance and
  align price tables, and LZMA_encodeChunkBest.

  LZMA_optimalParse is the densest function in the codebase. The C author's
  note is worth repeating: the sections share many variables, so breaking it
  into shorter functions is not feasible. For each position it prices a
  literal, a 1-byte rep0, every rep length, and every match length at every
  available distance -- plus the combined sequences literal+rep0, rep+lit+rep0
  and match+lit+rep0. It is left as one long function here for the same
  reason.

  Two things in here are easy to get wrong and produce no crash, only worse
  compression or a corrupt stream much later:

  * enc.matches[-1] is a real access. The C sets matches[start_match - 1]
    with start_match possibly 0, deliberately writing into the base_match
    field that sits immediately before the array. MatchesBase() below gives a
    pointer to base_match, so MatchesBase(enc)[i] means matches[i - 1].

  * The rep-reordering `table` constant at the top of optimalParse is a packed
    lookup that moves the chosen rep to the front. The C comment calls it
    "hideous but faster than branching"; it is reproduced digit for digit.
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
  FLZMA2.Lzma2Types, FLZMA2.RadixGet, FLZMA2.Lzma2EncCore;

function LZMA_optimalParse(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos, cur, len_end: size_t; is_hybrid: Integer;
  reps: PU32): size_t;

procedure LZMA_initMatchesPos0(enc: PLZMA2_ECtx; match: RMF_match;
  pos_state, len: size_t; normal_match_price: Cardinal);

function LZMA_initMatchesPos0Best(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos, start_len: size_t;
  normal_match_price: Cardinal): size_t;

function LZMA_initOptimizerPos0(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos: size_t; is_hybrid: Integer; reps: PU32): size_t;

function LZMA_encodeOptimumSequence(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl, is_hybrid: Integer; start_index: size_t;
  uncompressed_end: size_t; match: RMF_match): size_t;

procedure LZMA_fillAlignPrices(enc: PLZMA2_ECtx);
procedure LZMA_fillDistancesPrices(enc: PLZMA2_ECtx);

function LZMA_encodeChunkBest(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl: Integer; pos: size_t;
  uncompressed_end: size_t): size_t;

implementation

{ C macros MARK_LITERAL / MARK_SHORT_REP }
procedure MARK_LITERAL(var node: LZMA2_node); inline;
begin
  node.dist := kNullDist;
  node.extra := 0;
end;

procedure MARK_SHORT_REP(var node: LZMA2_node); inline;
begin
  node.dist := 0;
  node.extra := 0;
end;

{ ---------------------------------------------------------------------------
    LZMA_optimalParse
  --------------------------------------------------------------------------- }

function LZMA_optimalParse(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos, cur, len_end: size_t; is_hybrid: Integer;
  reps: PU32): size_t;
var
  cur_opt: PLZMA2_node;
  pos_mask: size_t;
  pos_state: size_t;
  data: PByte;
  fast_length: size_t;
  prev_index: size_t;
  state: size_t;
  bytes_avail: size_t;
  match_price, rep_match_price: U32;
  dist: size_t;
  prev_opt: PLZMA2_node;
  table: size_t;
  next_opt: PLZMA2_node;
  cur_price, next_price: U32;
  is_match_prob, is_rep_prob: LZMA2_prob;
  cur_byte, match_byte: Cardinal;
  cur_and_lit_price: U32;
  try_lit: Boolean;
  short_rep_price: U32;
  data_2: PByte;
  limit: size_t;
  len_test_2: size_t;
  state_2, pos_state_next: size_t;
  next_rep_match_price, cur_and_len_price: U32;
  offset: size_t;
  max_length: size_t;
  start_len: size_t;
  len_test, len: size_t;
  cur_rep_price: U32;
  rep_index: size_t;
  opt: PLZMA2_node;
  rep_lit_rep_total_price: U32;
  normal_match_price: U32;
  length: size_t;
  cur_dist: size_t;
  dist_slot: size_t;
  dist_state_of_len: size_t;   { renamed: Pascal is case-insensitive, so a
                                 local named len_to_dist_state would collide
                                 with the LEN_TO_DIST_STATE function }
  main_len: size_t;
  match_index: NativeInt;
  start_match: NativeInt;
  base_len: size_t;
  rep_0_pos: size_t;
  sub_len: Boolean;
  match_lit_rep_total_price: U32;
  mb: PRMF_match;
begin
  cur_opt := @enc^.opt_buf[cur];
  pos_mask := enc^.pos_mask;
  pos_state := pos and pos_mask;
  data := block.data + pos;
  fast_length := enc^.fast_length;
  prev_index := cur - cur_opt^.len;

  { Update the states according to how this location was reached }
  if cur_opt^.len = 1 then
  begin
    { Literal or 1-byte rep }
    if cur_opt^.dist = 0 then
      state := kShortRepNextStates[enc^.opt_buf[prev_index].state]
    else
      state := kLiteralNextStates[enc^.opt_buf[prev_index].state];
  end
  else
  begin
    { Match or rep match }
    dist := cur_opt^.dist;

    if cur_opt^.extra <> 0 then
    begin
      prev_index := prev_index - cur_opt^.extra;
      { C: kState_RepAfterLit - ((dist >= kNumReps) & (extra == 1)) }
      if (dist >= kNumReps) and (cur_opt^.extra = 1) then
        state := kState_RepAfterLit - 1
      else
        state := kState_RepAfterLit;
    end
    else
    begin
      state := enc^.opt_buf[prev_index].state;
      state := kMatchNextStates[state];
      if dist < kNumReps then
        Inc(state);
    end;
    prev_opt := @enc^.opt_buf[prev_index];
    if dist < kNumReps then
    begin
      { Move the chosen rep to the front. The C comment reads:
        "The table is hideous but faster than branching :D" }
      reps[0] := prev_opt^.reps[dist];
      table := 1 or (2 shl 2) or (3 shl 4)
            or (0 shl 8) or (2 shl 10) or (3 shl 12)
            or (0 shl 16) or (1 shl 18) or (3 shl 20)
            or (0 shl 24) or (1 shl 26) or (2 shl 28);
      table := table shr (dist shl 3);
      reps[1] := prev_opt^.reps[table and 3];
      table := table shr 2;
      reps[2] := prev_opt^.reps[table and 3];
      table := table shr 2;
      reps[3] := prev_opt^.reps[table and 3];
    end
    else
    begin
      reps[0] := U32(dist - kNumReps);
      reps[1] := prev_opt^.reps[0];
      reps[2] := prev_opt^.reps[1];
      reps[3] := prev_opt^.reps[2];
    end;
  end;
  cur_opt^.state := state;
  Move(reps^, cur_opt^.reps[0], SizeOf(cur_opt^.reps));
  is_rep_prob := enc^.states.is_rep[state];

  next_opt := @enc^.opt_buf[cur + 1];
  cur_price := cur_opt^.price;
  next_price := next_opt^.price;
  is_match_prob := enc^.states.is_match[state][pos_state];
  cur_byte := data^;
  match_byte := (data - reps[0] - 1)^;

  cur_and_lit_price := cur_price + GET_PRICE_0(is_match_prob);
  { A compromise to filter out cases where literal + rep0 is unlikely to be
    cheaper }
  try_lit := cur_and_lit_price + kMinLitPrice div 2 <= next_price;
  if try_lit then
  begin
    { cur_and_lit_price is used later for the literal + rep0 test }
    cur_and_lit_price := cur_and_lit_price +
      LZMA_getLiteralPrice(enc, pos, state, (data - 1)^, cur_byte, match_byte);
    { Try literal }
    if cur_and_lit_price < next_price then
    begin
      next_opt^.price := cur_and_lit_price;
      next_opt^.len := 1;
      MARK_LITERAL(next_opt^);
      if is_hybrid <> 0 then
        try_lit := False;
    end;
  end;
  match_price := cur_price + GET_PRICE_1(is_match_prob);
  rep_match_price := match_price + GET_PRICE_1(is_rep_prob);
  if match_byte = cur_byte then
  begin
    { Try 1-byte rep0 }
    short_rep_price := rep_match_price +
                       LZMA_getRepLen1Price(enc, state, pos_state);
    if short_rep_price <= next_opt^.price then
    begin
      next_opt^.price := short_rep_price;
      next_opt^.len := 1;
      MARK_SHORT_REP(next_opt^);
    end;
  end;
  bytes_avail := MIN(block.&end - pos, size_t(kOptimizerBufferSize) - 1 - cur);
  if bytes_avail < 2 then
    Exit(len_end);

  { If match_byte = cur_byte a rep0 begins at the current position }
  if (is_hybrid <> 0) and try_lit and (match_byte <> cur_byte) then
  begin
    { Try literal + rep0 }
    data_2 := data - reps[0];
    limit := MIN(bytes_avail - 1, fast_length);
    len_test_2 := ZSTD_count(data + 1, data_2, data + 1 + limit);
    if len_test_2 >= 2 then
    begin
      state_2 := kLiteralNextStates[state];
      pos_state_next := (pos + 1) and pos_mask;
      next_rep_match_price := cur_and_lit_price +
        GET_PRICE_1(enc^.states.is_match[state_2][pos_state_next]) +
        GET_PRICE_1(enc^.states.is_rep[state_2]);
      cur_and_len_price := next_rep_match_price +
        LZMA_getRepMatch0Price(enc, len_test_2, state_2, pos_state_next);
      offset := cur + 1 + len_test_2;
      if cur_and_len_price < enc^.opt_buf[offset].price then
      begin
        len_end := MAX(len_end, offset);
        enc^.opt_buf[offset].price := cur_and_len_price;
        enc^.opt_buf[offset].len := Cardinal(len_test_2);
        enc^.opt_buf[offset].dist := 0;
        enc^.opt_buf[offset].extra := 1;
      end;
    end;
  end;

  max_length := MIN(bytes_avail, fast_length);
  start_len := 2;

  if match.length > 0 then
  begin
    for rep_index := 0 to kNumReps - 1 do
    begin
      data_2 := data - reps[rep_index] - 1;
      if MEM_read16(data) <> MEM_read16(data_2) then
        Continue;
      { Test is limited to fast_length, but it is rare for the RMF to miss the
        longest match, so this is rarely called when a rep len > fast_length
        exists }
      len_test := ZSTD_count(data + 2, data_2 + 2, data + max_length) + 2;
      len_end := MAX(len_end, cur + len_test);
      cur_rep_price := rep_match_price +
                       LZMA_getRepPrice(enc, rep_index, state, pos_state);
      len := 2;
      { Try rep match }
      repeat
        cur_and_len_price := cur_rep_price +
          enc^.states.rep_len_states.prices[pos_state][len - kMatchLenMin];
        opt := @enc^.opt_buf[cur + len];
        if cur_and_len_price < opt^.price then
        begin
          opt^.price := cur_and_len_price;
          opt^.len := Cardinal(len);
          opt^.dist := U32(rep_index);
          opt^.extra := 0;
        end;
        Inc(len);
      until not (len <= len_test);

      if rep_index = 0 then
        { Save time by excluding normal matches not longer than the rep }
        start_len := len_test + 1;

      { rep + literal + rep0 is not common so this test is skipped for faster,
        non-hybrid encoding }
      if (is_hybrid <> 0) and (len_test + 3 <= bytes_avail) and
         (MEM_read16(data + len_test + 1) = MEM_read16(data_2 + len_test + 1)) then
      begin
        { Try rep + literal + rep0. The second rep may be > fast_length, but
          it is not worth the extra time to handle that case and the price
          table is not filled for it }
        len_test_2 := ZSTD_count(data + len_test + 3,
                                 data_2 + len_test + 3,
                                 data + MIN(len_test + 1 + fast_length,
                                            bytes_avail)) + 2;
        state_2 := kRepNextStates[state];
        pos_state_next := (pos + len_test) and pos_mask;
        rep_lit_rep_total_price :=
          cur_rep_price +
          enc^.states.rep_len_states.prices[pos_state][len_test - kMatchLenMin] +
          GET_PRICE_0(enc^.states.is_match[state_2][pos_state_next]) +
          LZMA_getLiteralPriceMatched(
            LITERAL_PROBS(enc, pos + len_test, (data + len_test - 1)^),
            (data + len_test)^, (data_2 + len_test)^);

        state_2 := kState_LitAfterRep;
        pos_state_next := (pos + len_test + 1) and pos_mask;
        rep_lit_rep_total_price := rep_lit_rep_total_price +
          GET_PRICE_1(enc^.states.is_match[state_2][pos_state_next]) +
          GET_PRICE_1(enc^.states.is_rep[state_2]);
        offset := cur + len_test + 1 + len_test_2;
        rep_lit_rep_total_price := rep_lit_rep_total_price +
          LZMA_getRepMatch0Price(enc, len_test_2, state_2, pos_state_next);
        if rep_lit_rep_total_price < enc^.opt_buf[offset].price then
        begin
          len_end := MAX(len_end, offset);
          enc^.opt_buf[offset].price := rep_lit_rep_total_price;
          enc^.opt_buf[offset].len := Cardinal(len_test_2);
          enc^.opt_buf[offset].dist := U32(rep_index);
          enc^.opt_buf[offset].extra := Cardinal(len_test + 1);
        end;
      end;
    end;
  end;

  if (match.length >= start_len) and (max_length >= start_len) then
  begin
    { Try normal match }
    normal_match_price := match_price + GET_PRICE_0(is_rep_prob);
    if is_hybrid = 0 then
    begin
      { Normal mode - single match }
      length := MIN(size_t(match.length), max_length);
      cur_dist := match.dist;
      dist_slot := LZMA_getDistSlot(match.dist);
      len_test := length;
      len_end := MAX(len_end, cur + length);
      while len_test >= start_len do
      begin
        cur_and_len_price := normal_match_price +
          enc^.states.len_states.prices[pos_state][len_test - kMatchLenMin];
        dist_state_of_len := LEN_TO_DIST_STATE(len_test);

        if cur_dist < kNumFullDistances then
          cur_and_len_price := cur_and_len_price +
            enc^.distance_prices[dist_state_of_len][cur_dist]
        else
          cur_and_len_price := cur_and_len_price +
            enc^.dist_slot_prices[dist_state_of_len][dist_slot] +
            enc^.align_prices[cur_dist and kAlignMask];

        opt := @enc^.opt_buf[cur + len_test];
        if cur_and_len_price < opt^.price then
        begin
          opt^.price := cur_and_len_price;
          opt^.len := Cardinal(len_test);
          opt^.dist := U32(cur_dist + kNumReps);
          opt^.extra := 0;
        end
        else
          Break;
        Dec(len_test);
      end;
    end
    else
    begin
      { Hybrid mode }
      mb := MatchesBase(enc);   { mb[i] is matches[i - 1] }

      match.length := MIN(match.length, U32(max_length));
      { Need to test max_length < 4 because the hash fn reads a U32 }
      if (match.length < 3) or (max_length < 4) then
      begin
        enc^.matches[0] := match;
        enc^.match_count := 1;
        main_len := match.length;
      end
      else
        main_len := LZMA_hashGetMatches(enc, block, NativeInt(pos),
                                        max_length, match);

      match_index := NativeInt(enc^.match_count) - 1;
      len_end := MAX(len_end, cur + main_len);

      { Start with a match longer than the best rep if one exists }
      start_match := 0;
      while start_len > enc^.matches[start_match].length do
        Inc(start_match);

      { Avoids an if..else branch in the loop. [-1] is ok -- it lands in
        base_match, which sits immediately before matches[]. }
      mb[start_match].length := U32(start_len) - 1;

      while match_index >= start_match do
      begin
        len_test := enc^.matches[match_index].length;
        cur_dist := enc^.matches[match_index].dist;
        data_2 := data - cur_dist - 1;
        rep_0_pos := len_test + 1;
        dist_slot := LZMA_getDistSlot(U32(cur_dist));
        { Test from the full length down to 1 more than the next shorter match }
        base_len := mb[match_index].length + 1;
        while len_test >= base_len do
        begin
          cur_and_len_price := normal_match_price +
            enc^.states.len_states.prices[pos_state][len_test - kMatchLenMin];
          dist_state_of_len := LEN_TO_DIST_STATE(len_test);
          if cur_dist < kNumFullDistances then
            cur_and_len_price := cur_and_len_price +
              enc^.distance_prices[dist_state_of_len][cur_dist]
          else
            cur_and_len_price := cur_and_len_price +
              enc^.dist_slot_prices[dist_state_of_len][dist_slot] +
              enc^.align_prices[cur_dist and kAlignMask];

          sub_len := len_test < enc^.matches[match_index].length;

          opt := @enc^.opt_buf[cur + len_test];
          if cur_and_len_price < opt^.price then
          begin
            opt^.price := cur_and_len_price;
            opt^.len := Cardinal(len_test);
            opt^.dist := U32(cur_dist + kNumReps);
            opt^.extra := 0;
          end
          else if sub_len then
            { End the tests if prices for shorter lengths are not lower than
              those already recorded }
            Break;

          if (not sub_len) and (rep_0_pos + 2 <= bytes_avail) and
             (MEM_read16(data + rep_0_pos) = MEM_read16(data_2 + rep_0_pos)) then
          begin
            { Try match + literal + rep0 }
            limit := MIN(rep_0_pos + fast_length, bytes_avail);
            len_test_2 := ZSTD_count(data + rep_0_pos + 2,
                                     data_2 + rep_0_pos + 2,
                                     data + limit) + 2;
            state_2 := kMatchNextStates[state];
            pos_state_next := (pos + len_test) and pos_mask;
            match_lit_rep_total_price := cur_and_len_price +
              GET_PRICE_0(enc^.states.is_match[state_2][pos_state_next]) +
              LZMA_getLiteralPriceMatched(
                LITERAL_PROBS(enc, pos + len_test, (data + len_test - 1)^),
                (data + len_test)^, (data_2 + len_test)^);

            state_2 := kState_LitAfterMatch;
            pos_state_next := (pos_state_next + 1) and pos_mask;
            match_lit_rep_total_price := match_lit_rep_total_price +
              GET_PRICE_1(enc^.states.is_match[state_2][pos_state_next]) +
              GET_PRICE_1(enc^.states.is_rep[state_2]);
            offset := cur + rep_0_pos + len_test_2;
            match_lit_rep_total_price := match_lit_rep_total_price +
              LZMA_getRepMatch0Price(enc, len_test_2, state_2, pos_state_next);
            if match_lit_rep_total_price < enc^.opt_buf[offset].price then
            begin
              len_end := MAX(len_end, offset);
              enc^.opt_buf[offset].price := match_lit_rep_total_price;
              enc^.opt_buf[offset].len := Cardinal(len_test_2);
              enc^.opt_buf[offset].extra := Cardinal(rep_0_pos);
              enc^.opt_buf[offset].dist := U32(cur_dist + kNumReps);
            end;
          end;
          Dec(len_test);
        end;
        Dec(match_index);
      end;
    end;
  end;
  Result := len_end;
end;

{ ---------------------------------------------------------------------------
    Optimizer initialisation at position 0
  --------------------------------------------------------------------------- }

procedure LZMA_initMatchesPos0(enc: PLZMA2_ECtx; match: RMF_match;
  pos_state, len: size_t; normal_match_price: Cardinal);
var
  distance: size_t;
  slot: size_t;
  cur_and_len_price: Cardinal;
  dist_state_of_len: size_t;   { renamed: Pascal is case-insensitive, so a
                                 local named len_to_dist_state would collide
                                 with the LEN_TO_DIST_STATE function }
begin
  if Cardinal(len) <= match.length then
  begin
    distance := match.dist;
    slot := LZMA_getDistSlot(match.dist);
    { Test every available length of the match }
    repeat
      cur_and_len_price := normal_match_price +
        enc^.states.len_states.prices[pos_state][len - kMatchLenMin];
      dist_state_of_len := LEN_TO_DIST_STATE(len);

      if distance < kNumFullDistances then
        cur_and_len_price := cur_and_len_price +
          enc^.distance_prices[dist_state_of_len][distance]
      else
        cur_and_len_price := cur_and_len_price +
          enc^.align_prices[distance and kAlignMask] +
          enc^.dist_slot_prices[dist_state_of_len][slot];

      if cur_and_len_price < enc^.opt_buf[len].price then
      begin
        enc^.opt_buf[len].price := cur_and_len_price;
        enc^.opt_buf[len].len := Cardinal(len);
        enc^.opt_buf[len].dist := U32(distance + kNumReps);
        enc^.opt_buf[len].extra := 0;
      end;
      Inc(len);
    until not (U32(len) <= match.length);
  end;
end;

function LZMA_initMatchesPos0Best(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos, start_len: size_t;
  normal_match_price: Cardinal): size_t;
var
  main_len: size_t;
  start_match: NativeInt;
  match_index: NativeInt;
  pos_state: size_t;
  len_test: size_t;
  distance: size_t;
  slot: size_t;
  base_len: size_t;
  cur_and_len_price: Cardinal;
  dist_state_of_len: size_t;   { renamed: Pascal is case-insensitive, so a
                                 local named len_to_dist_state would collide
                                 with the LEN_TO_DIST_STATE function }
  mb: PRMF_match;
begin
  if start_len <= match.length then
  begin
    mb := MatchesBase(enc);   { mb[i] is matches[i - 1] }

    if (match.length < 3) or (block.&end - pos < 4) then
    begin
      enc^.matches[0] := match;
      enc^.match_count := 1;
      main_len := match.length;
    end
    else
      main_len := LZMA_hashGetMatches(enc, block, NativeInt(pos),
        MIN(block.&end - pos, size_t(enc^.fast_length)), match);

    start_match := 0;
    while start_len > enc^.matches[start_match].length do
      Inc(start_match);

    { Avoids an if..else branch in the loop. [-1] is ok. }
    mb[start_match].length := U32(start_len) - 1;

    pos_state := pos and enc^.pos_mask;

    match_index := NativeInt(enc^.match_count) - 1;
    while match_index >= start_match do
    begin
      len_test := enc^.matches[match_index].length;
      distance := enc^.matches[match_index].dist;
      slot := LZMA_getDistSlot(U32(distance));
      base_len := mb[match_index].length + 1;
      { Test every available match length at the shortest distance. The buffer
        is sorted in order of increasing length, and therefore increasing
        distance too. }
      while len_test >= base_len do
      begin
        cur_and_len_price := normal_match_price +
          enc^.states.len_states.prices[pos_state][len_test - kMatchLenMin];
        dist_state_of_len := LEN_TO_DIST_STATE(len_test);

        if distance < kNumFullDistances then
          cur_and_len_price := cur_and_len_price +
            enc^.distance_prices[dist_state_of_len][distance]
        else
          cur_and_len_price := cur_and_len_price +
            enc^.align_prices[distance and kAlignMask] +
            enc^.dist_slot_prices[dist_state_of_len][slot];

        if cur_and_len_price < enc^.opt_buf[len_test].price then
        begin
          enc^.opt_buf[len_test].price := cur_and_len_price;
          enc^.opt_buf[len_test].len := Cardinal(len_test);
          enc^.opt_buf[len_test].dist := U32(distance + kNumReps);
          enc^.opt_buf[len_test].extra := 0;
        end
        else
          Break;
        Dec(len_test);
      end;
      Dec(match_index);
    end;
    Exit(main_len);
  end;
  Result := 0;
end;

{ Test all available options at position 0 of the optimizer buffer. The prices
  at this point are all initialized to kInfinityPrice. This function must not
  be called at a position where no match is available. }
function LZMA_initOptimizerPos0(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  match: RMF_match; pos: size_t; is_hybrid: Integer; reps: PU32): size_t;
var
  max_length: size_t;
  data, data_2: PByte;
  rep_max_index: size_t;
  rep_lens: array[0..kNumReps - 1] of size_t;
  i: size_t;
  cur_byte, match_byte: Cardinal;
  state, pos_state: size_t;
  is_match_prob, is_rep_prob: LZMA2_prob;
  match_price, rep_match_price, short_rep_price: Cardinal;
  rep_len: size_t;
  price, cur_and_len_price: Cardinal;
  normal_match_price: Cardinal;
  len: size_t;
  main_len: size_t;
begin
  max_length := MIN(block.&end - pos, size_t(kMatchLenMax));
  data := block.data + pos;
  rep_max_index := 0;

  { Find any rep matches }
  for i := 0 to kNumReps - 1 do
  begin
    reps[i] := enc^.states.reps[i];
    data_2 := data - reps[i] - 1;
    if MEM_read16(data) <> MEM_read16(data_2) then
    begin
      rep_lens[i] := 0;
      Continue;
    end;
    rep_lens[i] := ZSTD_count(data + 2, data_2 + 2, data + max_length) + 2;
    if rep_lens[i] > rep_lens[rep_max_index] then
      rep_max_index := i;
  end;
  if rep_lens[rep_max_index] >= enc^.fast_length then
  begin
    enc^.opt_buf[0].len := Cardinal(rep_lens[rep_max_index]);
    enc^.opt_buf[0].dist := U32(rep_max_index);
    Exit(0);
  end;
  if match.length >= enc^.fast_length then
  begin
    enc^.opt_buf[0].len := match.length;
    enc^.opt_buf[0].dist := match.dist + kNumReps;
    Exit(0);
  end;

  cur_byte := data^;
  match_byte := (data - reps[0] - 1)^;
  state := enc^.states.state;
  pos_state := pos and enc^.pos_mask;
  is_match_prob := enc^.states.is_match[state][pos_state];
  is_rep_prob := enc^.states.is_rep[state];

  enc^.opt_buf[0].state := state;
  { Set the price for literal }
  enc^.opt_buf[1].price := GET_PRICE_0(is_match_prob) +
    LZMA_getLiteralPrice(enc, pos, state, (data - 1)^, cur_byte, match_byte);
  MARK_LITERAL(enc^.opt_buf[1]);

  match_price := GET_PRICE_1(is_match_prob);
  rep_match_price := match_price + GET_PRICE_1(is_rep_prob);
  if match_byte = cur_byte then
  begin
    { Try 1-byte rep0 }
    short_rep_price := rep_match_price +
                       LZMA_getRepLen1Price(enc, state, pos_state);
    if short_rep_price < enc^.opt_buf[1].price then
    begin
      enc^.opt_buf[1].price := short_rep_price;
      MARK_SHORT_REP(enc^.opt_buf[1]);
    end;
  end;
  Move(reps^, enc^.opt_buf[0].reps[0], SizeOf(enc^.opt_buf[0].reps));
  enc^.opt_buf[1].len := 1;
  { Test the rep match prices }
  for i := 0 to kNumReps - 1 do
  begin
    rep_len := rep_lens[i];
    if rep_len < 2 then
      Continue;

    price := rep_match_price + LZMA_getRepPrice(enc, i, state, pos_state);
    { Test every available length of the rep }
    repeat
      cur_and_len_price := price +
        enc^.states.rep_len_states.prices[pos_state][rep_len - kMatchLenMin];
      if cur_and_len_price < enc^.opt_buf[rep_len].price then
      begin
        enc^.opt_buf[rep_len].price := cur_and_len_price;
        enc^.opt_buf[rep_len].len := Cardinal(rep_len);
        enc^.opt_buf[rep_len].dist := U32(i);
        enc^.opt_buf[rep_len].extra := 0;
      end;
      Dec(rep_len);
    until not (rep_len >= kMatchLenMin);
  end;
  normal_match_price := match_price + GET_PRICE_0(is_rep_prob);
  if rep_lens[0] >= 2 then
    len := rep_lens[0] + 1
  else
    len := 2;
  { Test the match prices }
  if is_hybrid = 0 then
  begin
    { Normal mode }
    LZMA_initMatchesPos0(enc, match, pos_state, len, normal_match_price);
    Exit(MAX(size_t(match.length), rep_lens[rep_max_index]));
  end
  else
  begin
    { Hybrid mode }
    main_len := LZMA_initMatchesPos0Best(enc, block, match, pos, len,
                                         normal_match_price);
    Exit(MAX(main_len, rep_lens[rep_max_index]));
  end;
end;

{ ---------------------------------------------------------------------------
    Optimum sequence encoding
  --------------------------------------------------------------------------- }

function LZMA_encodeOptimumSequence(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl, is_hybrid: Integer; start_index: size_t;
  uncompressed_end: size_t; match: RMF_match): size_t;
label
  reverse;
var
  len_end: size_t;
  search_depth: Cardinal;
  pos_mask: size_t;
  pos: size_t;
  reps: array[0..kNumReps - 1] of U32;
  cur: size_t;
  price, price2, delta: U32;
  j: size_t;
  endj: size_t;
  i: size_t;
  len: Cardinal;
  dist: U32;
  pos_state: size_t;
begin
  len_end := enc^.len_end_max;
  search_depth := tbl^.params.depth;
  repeat
    pos_mask := enc^.pos_mask;

    { Reset all prices that were set last time }
    while (len_end and 3) <> 0 do
    begin
      enc^.opt_buf[len_end].price := kInfinityPrice;
      Dec(len_end);
    end;
    while len_end >= 4 do
    begin
      enc^.opt_buf[len_end].price := kInfinityPrice;
      enc^.opt_buf[len_end - 1].price := kInfinityPrice;
      enc^.opt_buf[len_end - 2].price := kInfinityPrice;
      enc^.opt_buf[len_end - 3].price := kInfinityPrice;
      Dec(len_end, 4);
    end;

    { Set everything up at position 0 }
    pos := start_index;
    len_end := LZMA_initOptimizerPos0(enc, block, match, pos, is_hybrid,
                                      @reps[0]);
    match.length := 0;
    cur := 1;

    { len_end = 0 if a match of fast_length was found }
    if len_end > 0 then
    begin
      Inc(pos);
      while cur < len_end do
      begin
        { Terminate if the farthest calculated price is too near the buffer
          end }
        if len_end >= kOptimizerBufferSize - kOptimizerEndSize then
        begin
          price := enc^.opt_buf[cur].price;
          { A compromise to favor more distant end points even if the price is
            a bit higher }
          delta := price div U32(cur) div 2;
          j := cur + 1;
          while j <= len_end do
          begin
            price2 := enc^.opt_buf[j].price;
            if price >= price2 then
            begin
              price := price2;
              cur := j;
            end;
            price := price + delta;
            Inc(j);
          end;
          Break;
        end;

        { Skip ahead if a lower or equal price is available at greater
          distance }
        endj := MIN(cur + kOptimizerSkipSize, len_end);
        price := enc^.opt_buf[cur].price;
        j := cur + 1;
        while j <= endj do
        begin
          price2 := enc^.opt_buf[j].price;
          if price >= price2 then
          begin
            price := price2;
            pos := pos + (j - cur);
            cur := j;
            if cur = len_end then
              goto reverse;
          end;
          Inc(j);
        end;

        match := RMF_getMatch(block, tbl, search_depth, struct_tbl, pos);
        if match.length >= enc^.fast_length then
          Break;

        len_end := LZMA_optimalParse(enc, block, match, pos, cur, len_end,
                                     is_hybrid, @reps[0]);
        Inc(cur);
        Inc(pos);
      end;
reverse:
      LZMA_reverseOptimalChain(@enc^.opt_buf[0], cur);
    end;
    { Encode the selections in the buffer }
    i := 0;
    repeat
      len := enc^.opt_buf[i].len;

      if (len = 1) and (enc^.opt_buf[i].dist = kNullDist) then
      begin
        LZMA_encodeLiteralBuf(enc, block.data, start_index + i);
        Inc(i);
      end
      else
      begin
        pos_state := (start_index + i) and pos_mask;
        dist := enc^.opt_buf[i].dist;
        { Updating i separately for each case may allow a branch to be
          eliminated }
        if dist >= kNumReps then
        begin
          LZMA_encodeNormalMatch(enc, len, dist - kNumReps, pos_state);
          i := i + len;
        end
        else if len = 1 then
        begin
          LZMA_encodeRepMatchShort(enc, pos_state);
          Inc(i);
        end
        else
        begin
          LZMA_encodeRepMatchLong(enc, len, dist, pos_state);
          i := i + len;
        end;
      end;
    until i >= cur;
    start_index := start_index + i;
    { Do another round if there is a long match pending, because the reps must
      be checked and the match encoded. }
  until not ((match.length >= enc^.fast_length) and
             (start_index < uncompressed_end) and
             (enc^.rc.out_index < enc^.chunk_size));

  enc^.len_end_max := len_end;

  Result := start_index;
end;

{ ---------------------------------------------------------------------------
    Price tables
  --------------------------------------------------------------------------- }

procedure LZMA_fillAlignPrices(enc: PLZMA2_ECtx);
var
  i: Cardinal;
  probs: PLZMA2_prob;
  price: U32;
  sym, m, bit: Cardinal;
  prob: U32;
begin
  probs := @enc^.states.dist_align_encoders[0];
  for i := 0 to (kAlignTableSize div 2) - 1 do
  begin
    price := 0;
    sym := i;
    m := 1;
    bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[m], bit); m := (m shl 1) + bit;
    bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[m], bit); m := (m shl 1) + bit;
    bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[m], bit); m := (m shl 1) + bit;
    prob := probs[m];
    enc^.align_prices[i] := price + GET_PRICE_0(prob);
    enc^.align_prices[i + 8] := price + GET_PRICE_1(prob);
  end;
end;

procedure LZMA_fillDistancesPrices(enc: PLZMA2_ECtx);
var
  temp_prices: PCardinal;
  i: size_t;
  dist_slot: Cardinal;
  footer_bits: Cardinal;
  base: size_t;
  probs: PLZMA2_prob;
  price: U32;
  m, sym, offset, bit: Cardinal;
  prob: Cardinal;
  lps: Cardinal;
  slot: size_t;
  dist_table_size2: size_t;
  dist_slot_prices: PCardinal;
  delta: U32;
  dp: PCardinal;
begin
  temp_prices := @enc^.distance_prices[kNumLenToPosStates - 1][0];

  enc^.match_price_count := 0;

  for i := kStartPosModelIndex div 2 to (kNumFullDistances div 2) - 1 do
  begin
    dist_slot := distance_table[i];
    footer_bits := (dist_slot shr 1) - 1;
    base := (2 or (dist_slot and 1)) shl footer_bits;
    probs := PLZMA2_prob(@enc^.states.dist_encoders[0]) + base * 2;
    base := base + i;
    { Negative pointer offset, as in the C. }
    probs := probs - distance_table[base] - 1;
    price := 0;
    m := 1;
    sym := Cardinal(i);
    offset := Cardinal(1) shl footer_bits;

    while footer_bits <> 0 do
    begin
      bit := sym and 1;
      sym := sym shr 1;
      price := price + GET_PRICE(probs[m], bit);
      m := (m shl 1) + bit;
      Dec(footer_bits);
    end;

    prob := probs[m];
    temp_prices[base] := price + GET_PRICE_0(prob);
    temp_prices[base + offset] := price + GET_PRICE_1(prob);
  end;

  for lps := 0 to kNumLenToPosStates - 1 do
  begin
    dist_table_size2 := (enc^.dist_price_table_size + 1) shr 1;
    dist_slot_prices := @enc^.dist_slot_prices[lps][0];
    probs := @enc^.states.dist_slot_encoders[lps][0];

    for slot := 0 to dist_table_size2 - 1 do
    begin
      sym := Cardinal(slot) + (1 shl (kNumPosSlotBits - 1));
      bit := sym and 1; sym := sym shr 1; price := GET_PRICE(probs[sym], bit);
      bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[sym], bit);
      bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[sym], bit);
      bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[sym], bit);
      bit := sym and 1; sym := sym shr 1; price := price + GET_PRICE(probs[sym], bit);
      prob := probs[slot + (1 shl (kNumPosSlotBits - 1))];
      dist_slot_prices[slot * 2] := price + GET_PRICE_0(prob);
      dist_slot_prices[slot * 2 + 1] := price + GET_PRICE_1(prob);
    end;

    delta := U32((kEndPosModelIndex div 2 - 1) - kNumAlignBits) shl
             kNumBitPriceShiftBits;
    slot := kEndPosModelIndex div 2;
    while slot < dist_table_size2 do
    begin
      dist_slot_prices[slot * 2] := dist_slot_prices[slot * 2] + delta;
      dist_slot_prices[slot * 2 + 1] := dist_slot_prices[slot * 2 + 1] + delta;
      delta := delta + (U32(1) shl kNumBitPriceShiftBits);
      Inc(slot);
    end;

    dp := @enc^.distance_prices[lps][0];

    dp[0] := dist_slot_prices[0];
    dp[1] := dist_slot_prices[1];
    dp[2] := dist_slot_prices[2];
    dp[3] := dist_slot_prices[3];

    i := 4;
    while i < kNumFullDistances do
    begin
      price := dist_slot_prices[distance_table[i]];
      dp[i] := price + temp_prices[i];
      dp[i + 1] := price + temp_prices[i + 1];
      Inc(i, 2);
    end;
  end;
end;

{ ---------------------------------------------------------------------------
    Best-mode chunk encoder
  --------------------------------------------------------------------------- }

function LZMA_encodeChunkBest(enc: PLZMA2_ECtx; block: FL2_dataBlock;
  tbl: PFL2_matchTable; struct_tbl: Integer; pos: size_t;
  uncompressed_end: size_t): size_t;
var
  search_depth: Cardinal;
  match: RMF_match;
begin
  search_depth := tbl^.params.depth;
  LZMA_fillDistancesPrices(enc);
  LZMA_fillAlignPrices(enc);
  LZMA_lengthStates_updatePrices(enc, @enc^.states.len_states);
  LZMA_lengthStates_updatePrices(enc, @enc^.states.rep_len_states);

  while (pos < uncompressed_end) and (enc^.rc.out_index < enc^.chunk_size) do
  begin
    match := RMF_getMatch(block, tbl, search_depth, struct_tbl, pos);
    if match.length > 1 then
    begin
      { The C used an inline template to specialise on strategy. }
      if enc^.strategy = FL2_ultra then
        pos := LZMA_encodeOptimumSequence(enc, block, tbl, struct_tbl, 1, pos,
                                          uncompressed_end, match)
      else
        pos := LZMA_encodeOptimumSequence(enc, block, tbl, struct_tbl, 0, pos,
                                          uncompressed_end, match);

      if enc^.match_price_count >= kMatchRepriceFrequency then
      begin
        LZMA_fillAlignPrices(enc);
        LZMA_fillDistancesPrices(enc);
        LZMA_lengthStates_updatePrices(enc, @enc^.states.len_states);
      end;
      if enc^.rep_len_price_count >= kRepLenRepriceFrequency then
      begin
        enc^.rep_len_price_count := 0;
        LZMA_lengthStates_updatePrices(enc, @enc^.states.rep_len_states);
      end;
    end
    else
    begin
      if block.data[pos] <> block.data[pos - enc^.states.reps[0] - 1] then
      begin
        LZMA_encodeLiteralBuf(enc, block.data, pos);
        Inc(pos);
      end
      else
      begin
        LZMA_encodeRepMatchShort(enc, pos and enc^.pos_mask);
        Inc(pos);
      end;
    end;
  end;
  Result := pos;
end;

end.
