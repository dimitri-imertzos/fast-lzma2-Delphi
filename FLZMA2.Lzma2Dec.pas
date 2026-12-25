unit FLZMA2.Lzma2Dec;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 6 of 7: LZMA2 decoder.

  Translated from:
    lzma2_dec.h / lzma2_dec.c
    (based on LzmaDec.c, Igor Pavlov, public domain; modified for FL2 by
     Conor McCarthy)

  This is the module that has to be right for reading existing archives.

  ---------------------------------------------------------------------------
  THREE THINGS TO KNOW BEFORE EDITING

  1. THE PROBABILITY ARRAY IS INDEXED FROM THE MIDDLE.
     The C sets probs_1664 = probs + 1664 and then uses offsets that are
     NEGATIVE (SpecPos = -1664) as well as positive. That is not a bug; it
     keeps the hottest offsets small enough for compact addressing. The same
     scheme is used here, so the offset constants below are signed and
     probs_1664 must always point 1664 elements into probs.

  2. THE DECODER'S PROBABILITY TYPE IS 32-BIT, THE ENCODER'S IS 16-BIT.
     lzma2_dec.h defines LZMA2_prob as U32 (LZMA_DEC_PROB16 is off) while
     range_enc.h defines it as U16. They are different types with the same
     name in C because they never share a translation unit. Here the decoder's
     is called LZMA2_probDec to keep both usable in one program.

  3. THE LOOP FORM, NOT THE UNROLLED FORM, IS TRANSLATED.
     lzma2_dec.c carries two variants of the literal, length and pos-slot
     decoders, selected by LZMA_SIZE_OPT: one hand-unrolled, one looped. They
     are functionally identical -- the unrolling is purely a speed
     optimisation. The looped form is translated here because it is far
     easier to verify; if profiling later shows the decoder is a bottleneck,
     the loops can be unrolled without changing behaviour.

     Likewise the USE_CMOV branch (branchless updates for x64) is not used;
     it computes the same values as the plain branch. Note the original guards
     it with `#if defined __x86_64__s` -- a typo -- so gcc builds take the
     plain branch too, which is what the verification compares against.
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
  FLZMA2.Common;

type
  { U32 here -- see note 2 above. }
  LZMA2_probDec = U32;
  PLZMA2_probDec = ^LZMA2_probDec;

const
  kNumTopBitsDec        = 24;
  kTopValueDec          = U32(1) shl kNumTopBitsDec;
  kNumBitModelTotalBitsDec = 11;
  kBitModelTotalDec     = 1 shl kNumBitModelTotalBitsDec;
  kNumMoveBitsDec       = 5;
  RC_INIT_SIZE          = 5;

  LZMA_REQUIRED_INPUT_MAX = 20;

  kNumPosBitsMax        = 4;
  kNumPosStatesMax      = 1 shl kNumPosBitsMax;

  kLenNumLowBitsD       = 3;
  kLenNumLowSymbolsD    = 1 shl kLenNumLowBitsD;
  kLenNumHighBitsD      = 8;
  kLenNumHighSymbolsD   = 1 shl kLenNumHighBitsD;

  LenLow                = 0;
  LenHigh               = LenLow + 2 * (kNumPosStatesMax shl kLenNumLowBitsD);
  kNumLenProbs          = LenHigh + kLenNumHighSymbolsD;
  LenChoice             = LenLow;
  LenChoice2            = LenLow + (1 shl kLenNumLowBitsD);

  kNumStatesD           = 12;
  kNumStates2           = 16;
  kNumLitStates         = 7;

  kStartPosModelIndexD  = 4;
  kEndPosModelIndexD    = 14;
  kNumFullDistancesD    = 1 shl (kEndPosModelIndexD shr 1);

  kNumPosSlotBitsD      = 6;
  kNumLenToPosStatesD   = 4;

  kNumAlignBitsD        = 4;
  kAlignTableSizeD      = 1 shl kNumAlignBitsD;

  kMatchMinLen          = 2;
  kMatchSpecLenStart    = kMatchMinLen + kLenNumLowSymbolsD * 2 + kLenNumHighSymbolsD;

  { Offsets into probs_1664. Signed on purpose -- see note 1. }
  kStartOffset : Integer = 1664;
  SpecPos      = -1664;
  IsRep0Long   = SpecPos + kNumFullDistancesD;
  RepLenCoder  = IsRep0Long + (kNumStates2 shl kNumPosBitsMax);
  LenCoder     = RepLenCoder + kNumLenProbs;
  IsMatch      = LenCoder + kNumLenProbs;
  Align_       = IsMatch + (kNumStates2 shl kNumPosBitsMax);
  IsRep        = Align_ + kAlignTableSizeD;
  IsRepG0      = IsRep + kNumStatesD;
  IsRepG1      = IsRepG0 + kNumStatesD;
  IsRepG2      = IsRepG1 + kNumStatesD;
  PosSlot      = IsRepG2 + kNumStatesD;
  Literal      = PosSlot + (kNumLenToPosStatesD shl kNumPosSlotBitsD);
  NUM_BASE_PROBS = Literal + 1664;

  kLzmaLitSize          = $300;
  kLzma2LcLpMax         = 4;
  LZMA_DIC_MIN          = 1 shl 12;

  LZMA2_CONTROL_LZMA           = 1 shl 7;
  LZMA2_CONTROL_COPY_NO_RESET  = 2;
  LZMA2_CONTROL_COPY_RESET_DIC = 1;
  LZMA2_CONTROL_EOF            = 0;

  LZMA2_CONTENTSIZE_ERROR = size_t($FFFFFFFFFFFFFFFF);

  LZMA2_MT_INPUT_SIZE = $40000;

   kRange0     = U32($FFFFFFFF);
 // kBound0     = (kRange0 shr kNumBitModelTotalBitsDec) shl (kNumBitModelTotalBitsDec - 1);
  //kBadRepCode = kBound0 + (((kRange0 - kBound0) shr kNumBitModelTotalBitsDec) shl (kNumBitModelTotalBitsDec - 1));
   kBound0     = U32($7FFFFC00);  { = (kRange0 shr 11) shl 10 }
   kBadRepCode = U32($BFFFFC00);
  { = kBound0 + (((kRange0 - kBound0) shr kNumBitModelTotalBitsDec)
      shl (kNumBitModelTotalBitsDec - 1));
    Written as a literal because Delphi's constant folder mis-detects
    overflow once the true U32 result exceeds High(Integer) -- this
    happens even with  , since that switch only
    affects runtime codegen, not compile-time constant evaluation. }


type
  LZMA2_finishMode = (LZMA_FINISH_ANY, LZMA_FINISH_END);

  LZMA2_status = (
    LZMA_STATUS_NOT_SPECIFIED,     { use main error code instead }
    LZMA_STATUS_FINISHED,          { stream was finished }
    LZMA_STATUS_NOT_FINISHED,      { stream was not finished }
    LZMA_STATUS_NEEDS_MORE_INPUT,  { you must provide more input bytes }
    LZMA_STATUS_OUTPUT_FULL        { not finished; output buffer is full }
  );

  LZMA2_state = (
    LZMA2_STATE_CONTROL,
    LZMA2_STATE_DATA,
    LZMA2_STATE_FINISHED,
    LZMA2_STATE_ERROR
  );

  LZMA2_parseRes = (
    CHUNK_MORE_DATA,
    CHUNK_CONTINUE,
    CHUNK_DICT_RESET,
    CHUNK_FINAL,
    CHUNK_ERROR
  );

  PLZMA2_props = ^LZMA2_props;
  LZMA2_props = record
    lc: Byte;
    lp: Byte;
    pb: Byte;
    pad_: Byte;
    dic_size: U32;
  end;

  PLZMA2_chunk = ^LZMA2_chunk;
  LZMA2_chunk = record
    pack_size: size_t;
    unpack_size: size_t;
  end;

  PLZMA2_DCtx = ^LZMA2_DCtx;
  LZMA2_DCtx = record
    prop: LZMA2_props;
    dic: PByte;
    dic_pos: size_t;
    dic_buf_size: size_t;
    buf: PByte;
    probs_1664: PLZMA2_probDec;
    range: U32;
    code: U32;
    processed_pos: U32;
    check_dic_size: U32;
    reps: array[0..3] of U32;
    state: Cardinal;
    state2: Cardinal;
    remain_len: Cardinal;
    pack_size: size_t;
    unpack_size: size_t;
    control: Byte;
    need_init_dic: Byte;
    need_init_state: Byte;
    need_init_state2: Byte;
    need_init_prop: Byte;
    need_flush: Byte;
    ext_dic: Byte;
    pad_: Byte;
    probs: array[0..NUM_BASE_PROBS + (kLzmaLitSize shl kLzma2LcLpMax) - 1] of LZMA2_probDec;
  end;

procedure LZMA_constructDCtx(p: PLZMA2_DCtx);
procedure LZMA_destructDCtx(p: PLZMA2_DCtx);

function LZMA2_getDictSizeFromProp(dict_prop: Byte): size_t;
function LZMA2_decMemoryUsage(dict_size: size_t): size_t;
function LZMA2_getUnpackSize(const src: PByte; src_len: size_t): U64;

function LZMA2_initDecoder(p: PLZMA2_DCtx; dict_prop: Byte; dic: PByte;
  dic_buf_size: size_t): size_t;

function LZMA2_decodeToDic(p: PLZMA2_DCtx; dic_limit: size_t;
  const src: PByte; src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;

function LZMA2_decodeToBuf(p: PLZMA2_DCtx; dest: PByte; dest_len: Psize_t;
  src: PByte; src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;

function LZMA2_parseInput(const in_buf: PByte; pos: size_t; len: NativeInt;
  inf: PLZMA2_chunk): LZMA2_parseRes;

implementation

function LZMA2_IS_UNCOMPRESSED_STATE(control: Byte): Boolean; inline;
begin
  Result := (control and LZMA2_CONTROL_LZMA) = 0;
end;

function LZMA2_GET_LZMA_MODE(control: Byte): Cardinal; inline;
begin
  Result := (control shr 5) and 3;
end;

function LZMA2_IS_THERE_PROP(mode: Cardinal): Boolean; inline;
begin
  Result := mode >= 2;
end;

function LzmaProps_GetNumProbs(const p: PLZMA2_props): size_t; inline;
begin
  Result := NUM_BASE_PROBS + (size_t(kLzmaLitSize) shl (p^.lc + p^.lp));
end;

{ C: CALC_POS_STATE(processed_pos, pb_mask) -> ((processed_pos & pb_mask) << 4) }
function CALC_POS_STATE(processed_pos: U32; pb_mask: Cardinal): Cardinal; inline;
begin
  Result := (processed_pos and pb_mask) shl 4;
end;

{ ---------------------------------------------------------------------------
    LZMA_tryDummy

    Runs the decoder speculatively over the remaining input WITHOUT modifying
    any probability state, to decide whether a complete symbol is available.
    Returns 0 if more input is needed. The *_CHECK macro variants in the C do
    exactly this: they update the local range/code but never write back to
    the probability array.
  --------------------------------------------------------------------------- }

function LZMA_tryDummy(const p: PLZMA2_DCtx): Byte;
var
  probs: PLZMA2_probDec;
  state: Cardinal;
  range, code: U32;
  prob, prob_lit, prob_len: PLZMA2_probDec;
  bound: U32;
  ttt: Cardinal;
  pos_state: Cardinal;
  symbol: Cardinal;
  match_byte: Cardinal;
  offs, bit: Cardinal;
  len: Cardinal;
  limit, offset: Cardinal;
  pos_slot: Cardinal;
  num_direct_bits: Cardinal;
  i, m: Cardinal;

  { NORMALIZE_CHECK: bail out instead of consuming a byte }
  function NormalizeCheckFailed: Boolean; //inline;
  begin
    Result := range < kTopValueDec;
  end;

begin
  probs := p^.probs_1664;
  state := p^.state;
  range := p^.range;
  code := p^.code;
  pos_state := CALC_POS_STATE(p^.processed_pos, (1 shl p^.prop.pb) - 1);

  prob := probs + IsMatch + (pos_state + state);
  ttt := prob^;
  if NormalizeCheckFailed then Exit(0);
  bound := (range shr kNumBitModelTotalBitsDec) * ttt;
  if code < bound then
  begin
    range := bound;

    prob := probs + Literal;
    if (p^.check_dic_size <> 0) or (p^.processed_pos <> 0) then
    begin
      if p^.dic_pos = 0 then
        prob := prob + (U32(kLzmaLitSize) *
          (((p^.processed_pos and ((1 shl p^.prop.lp) - 1)) shl p^.prop.lc) +
           (p^.dic[p^.dic_buf_size - 1] shr (8 - p^.prop.lc))))
      else
        prob := prob + (U32(kLzmaLitSize) *
          (((p^.processed_pos and ((1 shl p^.prop.lp) - 1)) shl p^.prop.lc) +
           (p^.dic[p^.dic_pos - 1] shr (8 - p^.prop.lc))));
    end;

    if state < kNumLitStates then
    begin
      symbol := 1;
      repeat
        ttt := (prob + symbol)^;
        if NormalizeCheckFailed then Exit(0);
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          symbol := symbol + symbol;
        end
        else
        begin
          range := range - bound;
          code := code - bound;
          symbol := symbol + symbol + 1;
        end;
      until symbol >= $100;
    end
    else
    begin
      if p^.dic_pos < p^.reps[0] then
        match_byte := p^.dic[p^.dic_pos - p^.reps[0] + p^.dic_buf_size]
      else
        match_byte := p^.dic[p^.dic_pos - p^.reps[0]];
      offs := $100;
      symbol := 1;
      repeat
        match_byte := match_byte + match_byte;
        bit := offs;
        offs := offs and match_byte;
        prob_lit := prob + (offs + bit + symbol);
        ttt := prob_lit^;
        if NormalizeCheckFailed then Exit(0);
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          symbol := symbol + symbol;
          offs := offs xor bit;
        end
        else
        begin
          range := range - bound;
          code := code - bound;
          symbol := symbol + symbol + 1;
        end;
      until symbol >= $100;
    end;
  end
  else
  begin
    range := range - bound;
    code := code - bound;

    prob := probs + IsRep + state;
    ttt := prob^;
    if NormalizeCheckFailed then Exit(0);
    bound := (range shr kNumBitModelTotalBitsDec) * ttt;
    if code < bound then
    begin
      range := bound;
      state := 0;
      prob := probs + LenCoder;
    end
    else
    begin
      range := range - bound;
      code := code - bound;
      prob := probs + IsRepG0 + state;
      ttt := prob^;
      if NormalizeCheckFailed then Exit(0);
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        prob := probs + IsRep0Long + (pos_state + state);
        ttt := prob^;
        if NormalizeCheckFailed then Exit(0);
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          if NormalizeCheckFailed then Exit(0);
          Exit(1);
        end
        else
        begin
          range := range - bound;
          code := code - bound;
        end;
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        prob := probs + IsRepG1 + state;
        ttt := prob^;
        if NormalizeCheckFailed then Exit(0);
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
          range := bound
        else
        begin
          range := range - bound;
          code := code - bound;
          prob := probs + IsRepG2 + state;
          ttt := prob^;
          if NormalizeCheckFailed then Exit(0);
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
            range := bound
          else
          begin
            range := range - bound;
            code := code - bound;
          end;
        end;
      end;
      state := kNumStatesD;
      prob := probs + RepLenCoder;
    end;

    { length }
    prob_len := prob + LenChoice;
    ttt := prob_len^;
    if NormalizeCheckFailed then Exit(0);
    bound := (range shr kNumBitModelTotalBitsDec) * ttt;
    if code < bound then
    begin
      range := bound;
      prob_len := prob + LenLow + pos_state;
      offset := 0;
      limit := 1 shl kLenNumLowBitsD;
    end
    else
    begin
      range := range - bound;
      code := code - bound;
      prob_len := prob + LenChoice2;
      ttt := prob_len^;
      if NormalizeCheckFailed then Exit(0);
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        prob_len := prob + LenLow + pos_state + (1 shl kLenNumLowBitsD);
        offset := kLenNumLowSymbolsD;
        limit := 1 shl kLenNumLowBitsD;
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        prob_len := prob + LenHigh;
        offset := kLenNumLowSymbolsD * 2;
        limit := 1 shl kLenNumHighBitsD;
      end;
    end;
    { TREE_DECODE_CHECK }
    len := 1;
    repeat
      ttt := (prob_len + len)^;
      if NormalizeCheckFailed then Exit(0);
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        len := len + len;
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        len := len + len + 1;
      end;
    until len >= limit;
    len := len - limit;
    len := len + offset;

    if state < 4 then
    begin
      if len < kNumLenToPosStatesD - 1 then
        prob := probs + PosSlot + (len shl kNumPosSlotBitsD)
      else
        prob := probs + PosSlot + ((kNumLenToPosStatesD - 1) shl kNumPosSlotBitsD);
      { TREE_DECODE_CHECK }
      pos_slot := 1;
      repeat
        ttt := (prob + pos_slot)^;
        if NormalizeCheckFailed then Exit(0);
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          pos_slot := pos_slot + pos_slot;
        end
        else
        begin
          range := range - bound;
          code := code - bound;
          pos_slot := pos_slot + pos_slot + 1;
        end;
      until pos_slot >= (1 shl kNumPosSlotBitsD);
      pos_slot := pos_slot - (1 shl kNumPosSlotBitsD);

      if pos_slot >= kStartPosModelIndexD then
      begin
        num_direct_bits := (pos_slot shr 1) - 1;

        if pos_slot < kEndPosModelIndexD then
          prob := probs + SpecPos + ((2 or (pos_slot and 1)) shl num_direct_bits)
        else
        begin
          num_direct_bits := num_direct_bits - kNumAlignBitsD;
          repeat
            if NormalizeCheckFailed then Exit(0);
            range := range shr 1;
            { C: code -= range & (((code - range) >> 31) - 1);
              i.e. subtract range when code >= range. }
            code := code - (range and ((U32(code - range) shr 31) - 1));
            Dec(num_direct_bits);
          until num_direct_bits = 0;
          prob := probs + Align_;
          num_direct_bits := kNumAlignBitsD;
        end;
        i := 1;
        m := 1;
        repeat
          { REV_BIT_CHECK }
          ttt := (prob + i)^;
          if NormalizeCheckFailed then Exit(0);
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
          begin
            range := bound;
            i := i + m;
            m := m + m;
          end
          else
          begin
            range := range - bound;
            code := code - bound;
            m := m + m;
            i := i + m;
          end;
          Dec(num_direct_bits);
        until num_direct_bits = 0;
      end;
    end;
  end;
  if NormalizeCheckFailed then Exit(0);
  Result := 1;
end;

{ ---------------------------------------------------------------------------
    LZMA_decodeReal_3 -- the main decode loop.

    Returns 0 on success, 1 on error. Decodes the first symbol unconditionally
    and then continues while buf < buf_limit.
  --------------------------------------------------------------------------- }

function LZMA_decodeReal_3(p: PLZMA2_DCtx; limit: size_t;
  buf_limit: PByte): Integer;
var
  probs: PLZMA2_probDec;
  state: Cardinal;
  rep0, rep1, rep2, rep3: U32;
  pb_mask: Cardinal;
  lc: Cardinal;
  lp_mask: Cardinal;
  dic: PByte;
  dic_buf_size: size_t;
  dic_pos: size_t;
  processed_pos: U32;
  check_dic_size: U32;
  len: Cardinal;
  buf: PByte;
  range, code: U32;
  prob, prob_lit, prob_len: PLZMA2_probDec;
  bound: U32;
  ttt: Cardinal;
  pos_state: Cardinal;
  symbol: Cardinal;
  match_byte: Cardinal;
  offs, bit: Cardinal;
  distance: U32;
  pos_slot: Cardinal;
  num_direct_bits: Cardinal;
  m, i: U32;
  t: U32;
  lim, offset: Cardinal;
  rem: size_t;
  cur_len: Cardinal;
  pos: size_t;
  dest, srcEnd: PByte;
  srcOff: NativeInt;

  procedure Normalize; //inline;
  begin
    if range < kTopValueDec then
    begin
      range := range shl 8;
      code := (code shl 8) or buf^;
      Inc(buf);
    end;
  end;

begin
  probs := p^.probs_1664;
  state := p^.state;
  rep0 := p^.reps[0]; rep1 := p^.reps[1];
  rep2 := p^.reps[2]; rep3 := p^.reps[3];
  pb_mask := (Cardinal(1) shl p^.prop.pb) - 1;
  lc := p^.prop.lc;
  lp_mask := (Cardinal($100) shl p^.prop.lp) - (Cardinal($100) shr lc);

  dic := p^.dic;
  dic_buf_size := p^.dic_buf_size;
  dic_pos := p^.dic_pos;

  processed_pos := p^.processed_pos;
  check_dic_size := p^.check_dic_size;
  len := 0;

  buf := p^.buf;
  range := p^.range;
  code := p^.code;

  repeat
    pos_state := CALC_POS_STATE(processed_pos, pb_mask);

    prob := probs + IsMatch + (pos_state + state);
    ttt := prob^;
    Normalize;
    bound := (range shr kNumBitModelTotalBitsDec) * ttt;
    if code < bound then
    begin
      { --- literal --- }
      range := bound;
      prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
      prob := probs + Literal;
      if (processed_pos <> 0) or (check_dic_size <> 0) then
      begin
        if dic_pos = 0 then
          prob := prob + (U32(3) * ((((processed_pos shl 8) +
            dic[dic_buf_size - 1]) and lp_mask) shl lc))
        else
          prob := prob + (U32(3) * ((((processed_pos shl 8) +
            dic[dic_pos - 1]) and lp_mask) shl lc));
      end;
      Inc(processed_pos);

      if state < kNumLitStates then
      begin
        if state < 4 then
          state := 0
        else
          state := state - 3;
        symbol := 1;
        repeat
          { NORMAL_LITER_DEC / TREE_GET_BIT }
          prob_lit := prob + symbol;
          ttt := prob_lit^;
          Normalize;
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
          begin
            range := bound;
            prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
            symbol := symbol + symbol;
          end
          else
          begin
            range := range - bound;
            code := code - bound;
            prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
            symbol := symbol + symbol + 1;
          end;
        until symbol >= $100;
      end
      else
      begin
        if dic_pos < rep0 then
          match_byte := dic[dic_pos - rep0 + dic_buf_size]
        else
          match_byte := dic[dic_pos - rep0];
        offs := $100;
        if state < 10 then
          state := state - 3
        else
          state := state - 6;
        symbol := 1;
        repeat
          { MATCHED_LITER_DEC }
          match_byte := match_byte + match_byte;
          bit := offs;
          offs := offs and match_byte;
          prob_lit := prob + (offs + bit + symbol);
          ttt := prob_lit^;
          Normalize;
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
          begin
            range := bound;
            prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
            symbol := symbol + symbol;
            offs := offs xor bit;
          end
          else
          begin
            range := range - bound;
            code := code - bound;
            prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
            symbol := symbol + symbol + 1;
          end;
        until symbol >= $100;
      end;

      dic[dic_pos] := Byte(symbol);
      Inc(dic_pos);
      Continue;
    end;

    { --- match or rep --- }
    range := range - bound;
    code := code - bound;
    prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));

    prob := probs + IsRep + state;
    ttt := prob^;
    Normalize;
    bound := (range shr kNumBitModelTotalBitsDec) * ttt;
    if code < bound then
    begin
      range := bound;
      prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
      state := state + kNumStatesD;
      prob := probs + LenCoder;
    end
    else
    begin
      range := range - bound;
      code := code - bound;
      prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));

      prob := probs + IsRepG0 + state;
      ttt := prob^;
      Normalize;
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
        prob := probs + IsRep0Long + (pos_state + state);
        ttt := prob^;
        Normalize;
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
          if dic_pos < rep0 then
            dic[dic_pos] := dic[dic_pos - rep0 + dic_buf_size]
          else
            dic[dic_pos] := dic[dic_pos - rep0];
          Inc(dic_pos);
          Inc(processed_pos);
          if state < kNumLitStates then state := 9 else state := 11;
          Continue;
        end;
        range := range - bound;
        code := code - bound;
        prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));

        prob := probs + IsRepG1 + state;
        ttt := prob^;
        Normalize;
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
          distance := rep1;
        end
        else
        begin
          range := range - bound;
          code := code - bound;
          prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));

          prob := probs + IsRepG2 + state;
          ttt := prob^;
          Normalize;
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
          begin
            range := bound;
            prob^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
            distance := rep2;
          end
          else
          begin
            range := range - bound;
            code := code - bound;
            prob^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
            distance := rep3;
            rep3 := rep2;
          end;
          rep2 := rep1;
        end;
        rep1 := rep0;
        rep0 := distance;
      end;
      if state < kNumLitStates then state := 8 else state := 11;
      prob := probs + RepLenCoder;
    end;

    { --- length (LZMA_SIZE_OPT form) --- }
    prob_len := prob + LenChoice;
    ttt := prob_len^;
    Normalize;
    bound := (range shr kNumBitModelTotalBitsDec) * ttt;
    if code < bound then
    begin
      range := bound;
      prob_len^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
      prob_len := prob + LenLow + pos_state;
      offset := 0;
      lim := 1 shl kLenNumLowBitsD;
    end
    else
    begin
      range := range - bound;
      code := code - bound;
      prob_len^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
      prob_len := prob + LenChoice2;
      ttt := prob_len^;
      Normalize;
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        prob_len^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
        prob_len := prob + LenLow + pos_state + (1 shl kLenNumLowBitsD);
        offset := kLenNumLowSymbolsD;
        lim := 1 shl kLenNumLowBitsD;
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        prob_len^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
        prob_len := prob + LenHigh;
        offset := kLenNumLowSymbolsD * 2;
        lim := 1 shl kLenNumHighBitsD;
      end;
    end;
    { TREE_DECODE }
    len := 1;
    repeat
      prob_lit := prob_len + len;
      ttt := prob_lit^;
      Normalize;
      bound := (range shr kNumBitModelTotalBitsDec) * ttt;
      if code < bound then
      begin
        range := bound;
        prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
        len := len + len;
      end
      else
      begin
        range := range - bound;
        code := code - bound;
        prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
        len := len + len + 1;
      end;
    until len >= lim;
    len := len - lim;
    len := len + offset;

    if state >= kNumStatesD then
    begin
      if len < kNumLenToPosStatesD then
        prob := probs + PosSlot + (len shl kNumPosSlotBitsD)
      else
        prob := probs + PosSlot + ((kNumLenToPosStatesD - 1) shl kNumPosSlotBitsD);
      { TREE_6_DECODE }
      distance := 1;
      repeat
        prob_lit := prob + distance;
        ttt := prob_lit^;
        Normalize;
        bound := (range shr kNumBitModelTotalBitsDec) * ttt;
        if code < bound then
        begin
          range := bound;
          prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
          distance := distance + distance;
        end
        else
        begin
          range := range - bound;
          code := code - bound;
          prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
          distance := distance + distance + 1;
        end;
      until distance >= (1 shl kNumPosSlotBitsD);
      distance := distance - (1 shl kNumPosSlotBitsD);

      if distance >= kStartPosModelIndexD then
      begin
        pos_slot := Cardinal(distance);
        num_direct_bits := Cardinal((distance shr 1) - 1);
        distance := 2 or (distance and 1);
        if pos_slot < kEndPosModelIndexD then
        begin
          distance := distance shl num_direct_bits;
          prob := probs + SpecPos;
          m := 1;
          Inc(distance);
          repeat
            { REV_BIT_VAR }
            prob_lit := prob + distance;
            ttt := prob_lit^;
            Normalize;
            bound := (range shr kNumBitModelTotalBitsDec) * ttt;
            if code < bound then
            begin
              range := bound;
              prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
              distance := distance + m;
              m := m + m;
            end
            else
            begin
              range := range - bound;
              code := code - bound;
              prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
              m := m + m;
              distance := distance + m;
            end;
            Dec(num_direct_bits);
          until num_direct_bits = 0;
          distance := distance - m;
        end
        else
        begin
          num_direct_bits := num_direct_bits - kNumAlignBitsD;
          repeat
            Normalize;
            range := range shr 1;
            { Branchless conditional subtract, as in the C. }
            code := code - range;
            t := U32(0) - (code shr 31);
            distance := (distance shl 1) + (t + 1);
            code := code + (range and t);
            Dec(num_direct_bits);
          until num_direct_bits = 0;
          prob := probs + Align_;
          distance := distance shl kNumAlignBitsD;
          i := 1;
          { REV_BIT_CONST(1), (2), (4) then REV_BIT_LAST(8) }
          m := 1;
          while m <= 4 do
          begin
            prob_lit := prob + i;
            ttt := prob_lit^;
            Normalize;
            bound := (range shr kNumBitModelTotalBitsDec) * ttt;
            if code < bound then
            begin
              range := bound;
              prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
              i := i + m;
            end
            else
            begin
              range := range - bound;
              code := code - bound;
              prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
              i := i + m * 2;
            end;
            m := m + m;
          end;
          { REV_BIT_LAST(prob, i, 8): subtract on the 0 branch, nothing on 1 }
          prob_lit := prob + i;
          ttt := prob_lit^;
          Normalize;
          bound := (range shr kNumBitModelTotalBitsDec) * ttt;
          if code < bound then
          begin
            range := bound;
            prob_lit^ := LZMA2_probDec(ttt + ((kBitModelTotalDec - ttt) shr kNumMoveBitsDec));
            i := i - 8;
          end
          else
          begin
            range := range - bound;
            code := code - bound;
            prob_lit^ := LZMA2_probDec(ttt - (ttt shr kNumMoveBitsDec));
          end;
          distance := distance or i;
        end;
      end;

      rep3 := rep2;
      rep2 := rep1;
      rep1 := rep0;
      rep0 := distance + 1;
      if check_dic_size = 0 then
      begin
        if distance >= processed_pos then
        begin
          p^.dic_pos := dic_pos;
          Exit(1);
        end;
      end
      else if distance >= check_dic_size then
      begin
        p^.dic_pos := dic_pos;
        Exit(1);
      end;
      if state < kNumStatesD + kNumLitStates then
        state := kNumLitStates
      else
        state := kNumLitStates + 3;
    end;

    len := len + kMatchMinLen;

    rem := limit - dic_pos;
    if rem = 0 then
    begin
      p^.dic_pos := dic_pos;
      Exit(1);
    end;

    if rem < len then
      cur_len := Cardinal(rem)
    else
      cur_len := len;

    if dic_pos < rep0 then
      pos := dic_pos - rep0 + dic_buf_size
    else
      pos := dic_pos - rep0;

    processed_pos := processed_pos + cur_len;

    len := len - cur_len;
    if cur_len <= dic_buf_size - pos then
    begin
      dest := dic + dic_pos;
      srcOff := NativeInt(pos) - NativeInt(dic_pos);
      srcEnd := dest + cur_len;
      dic_pos := dic_pos + cur_len;
      repeat
        dest^ := (dest + srcOff)^;
        Inc(dest);
      until dest = srcEnd;
    end
    else
    begin
      repeat
        dic[dic_pos] := dic[pos];
        Inc(dic_pos);
        Inc(pos);
        if pos = dic_buf_size then
          pos := 0;
        Dec(cur_len);
      until cur_len = 0;
    end;
  until not ((dic_pos < limit) and (NativeUInt(buf) < NativeUInt(buf_limit)));

  Normalize;

  p^.buf := buf;
  p^.range := range;
  p^.code := code;
  p^.remain_len := len;
  p^.dic_pos := dic_pos;
  p^.processed_pos := processed_pos;
  p^.reps[0] := rep0;
  p^.reps[1] := rep1;
  p^.reps[2] := rep2;
  p^.reps[3] := rep3;
  p^.state := state;

  Result := 0;
end;

procedure LZMA_writeRem(p: PLZMA2_DCtx; limit: size_t);
var
  dic: PByte;
  dic_pos: size_t;
  dic_buf_size: size_t;
  len: Cardinal;
  rep0: size_t;
  rem: size_t;
begin
  if (p^.remain_len <> 0) and (p^.remain_len < kMatchSpecLenStart) then
  begin
    dic := p^.dic;
    dic_pos := p^.dic_pos;
    dic_buf_size := p^.dic_buf_size;
    len := p^.remain_len;
    rep0 := p^.reps[0];
    rem := limit - dic_pos;
    if rem < len then
      len := Cardinal(rem);

    if (p^.check_dic_size = 0) and (p^.prop.dic_size - p^.processed_pos <= len) then
      p^.check_dic_size := p^.prop.dic_size;

    p^.processed_pos := p^.processed_pos + len;
    p^.remain_len := p^.remain_len - len;
    while len <> 0 do
    begin
      Dec(len);
      if dic_pos < rep0 then
        dic[dic_pos] := dic[dic_pos - rep0 + dic_buf_size]
      else
        dic[dic_pos] := dic[dic_pos - rep0];
      Inc(dic_pos);
    end;
    p^.dic_pos := dic_pos;
  end;
end;

function LZMA_decodeReal2(p: PLZMA2_DCtx; limit: size_t;
  buf_limit: PByte): size_t;
var
  limit2: size_t;
  rem: U32;
begin
  if (p^.buf = buf_limit) and (LZMA_tryDummy(p) = 0) then
    Exit(FL2_ERROR(FL2_error_corruption_detected));
  repeat
    limit2 := limit;
    if p^.check_dic_size = 0 then
    begin
      rem := p^.prop.dic_size - p^.processed_pos;
      if limit - p^.dic_pos > rem then
        limit2 := p^.dic_pos + rem;
      if p^.processed_pos = 0 then
        if p^.code >= kBadRepCode then
          Exit(FL2_ERROR(FL2_error_corruption_detected));
    end;

    repeat
      if LZMA_decodeReal_3(p, limit2, buf_limit) <> 0 then
        Exit(FL2_ERROR(FL2_error_corruption_detected));
    until not ((p^.dic_pos < limit2) and (p^.buf = buf_limit) and
               (LZMA_tryDummy(p) <> 0));

    if (p^.check_dic_size = 0) and (p^.processed_pos >= p^.prop.dic_size) then
      p^.check_dic_size := p^.prop.dic_size;

    LZMA_writeRem(p, limit);
  until not ((p^.dic_pos < limit) and (NativeUInt(p^.buf) < NativeUInt(buf_limit)) and
             (p^.remain_len < kMatchSpecLenStart));

  if p^.remain_len > kMatchSpecLenStart then
    p^.remain_len := kMatchSpecLenStart;

  Result := size_t(Ord(FL2_error_no_error));
end;

procedure LZMA_initDicAndState(p: PLZMA2_DCtx; init_dic, init_state: Byte);
begin
  p^.need_flush := 1;
  p^.remain_len := 0;

  if init_dic <> 0 then
  begin
    p^.processed_pos := 0;
    p^.check_dic_size := 0;
    p^.need_init_state := 1;
  end;
  if init_state <> 0 then
    p^.need_init_state := 1;
end;

procedure LZMA_init(p: PLZMA2_DCtx);
begin
  p^.dic_pos := 0;
  LZMA_initDicAndState(p, 1, 1);
end;

procedure LZMA_initStateReal(p: PLZMA2_DCtx);
var
  num_probs: size_t;
  i: size_t;
begin
  num_probs := LzmaProps_GetNumProbs(@p^.prop);
  for i := 0 to num_probs - 1 do
    p^.probs[i] := kBitModelTotalDec shr 1;
  p^.reps[0] := 1; p^.reps[1] := 1; p^.reps[2] := 1; p^.reps[3] := 1;
  p^.state := 0;
  p^.need_init_state := 0;
end;

function LZMA_decodeToDic(p: PLZMA2_DCtx; dic_limit: size_t; src: PByte;
  src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;
var
  in_size: size_t;
  buf_limit: PByte;
  res: size_t;
  processed: size_t;
begin
  in_size := src_len^;
  src_len^ := 0;
  LZMA_writeRem(p, dic_limit);

  if p^.need_flush <> 0 then
  begin
    if in_size < RC_INIT_SIZE then
      Exit(size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)));
    if src[0] <> 0 then
      Exit(FL2_ERROR(FL2_error_corruption_detected));
    p^.code := (U32(src[1]) shl 24) or (U32(src[2]) shl 16) or
               (U32(src[3]) shl 8) or U32(src[4]);
    src := src + RC_INIT_SIZE;
    src_len^ := src_len^ + RC_INIT_SIZE;
    in_size := in_size - RC_INIT_SIZE;
    p^.range := $FFFFFFFF;
    p^.need_flush := 0;
  end;

  while True do
  begin
    if p^.dic_pos >= dic_limit then
    begin
      if (p^.remain_len = 0) and (p^.code = 0) then
        Exit(size_t(Ord(LZMA_STATUS_FINISHED)));
      Exit(size_t(Ord(LZMA_STATUS_NOT_FINISHED)));
    end;

    if p^.need_init_state <> 0 then
      LZMA_initStateReal(p);

    if finish_mode = LZMA_FINISH_END then
      buf_limit := src + in_size
    else
    begin
      if in_size <= LZMA_REQUIRED_INPUT_MAX then
        Exit(size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)));
      buf_limit := src + in_size - LZMA_REQUIRED_INPUT_MAX;
    end;
    p^.buf := src;

    res := LZMA_decodeReal2(p, dic_limit, buf_limit);
    if FL2_isError(res) then
      Exit(res);

    processed := size_t(p^.buf - src);
    src_len^ := src_len^ + processed;
    src := src + processed;
    in_size := in_size - processed;
  end;
end;

procedure LZMA_constructDCtx(p: PLZMA2_DCtx);
begin
  p^.dic := nil;
  p^.ext_dic := 1;
  p^.state2 := Cardinal(Ord(LZMA2_STATE_FINISHED));
  p^.probs_1664 := PLZMA2_probDec(@p^.probs[0]) + 1664;
end;

procedure LZMA_freeDict(p: PLZMA2_DCtx);
begin
  if p^.ext_dic = 0 then
    FL2_free(p^.dic);
  p^.dic := nil;
end;

procedure LZMA_destructDCtx(p: PLZMA2_DCtx);
begin
  LZMA_freeDict(p);
end;

function LZMA2_getDictSizeFromProp(dict_prop: Byte): size_t;
begin
  if dict_prop > 40 then
    Exit(FL2_ERROR(FL2_error_corruption_detected));

  if dict_prop = 40 then
    Result := High(size_t)   { C: (size_t)-1 }
  else
    Result := (size_t(2) or (dict_prop and 1)) shl (dict_prop div 2 + 11);
end;

function LZMA2_dictBufSize(dict_size: size_t): size_t;
var
  mask: size_t;
  dic_buf_size: size_t;
begin
  mask := (size_t(1) shl 12) - 1;
  if dict_size >= (size_t(1) shl 30) then
    mask := (size_t(1) shl 22) - 1
  else if dict_size >= (size_t(1) shl 22) then
    mask := (size_t(1) shl 20) - 1;

  dic_buf_size := (dict_size + mask) and not mask;
  if dic_buf_size < dict_size then
    dic_buf_size := dict_size;

  Result := dic_buf_size;
end;

function LZMA2_decMemoryUsage(dict_size: size_t): size_t;
begin
  Result := SizeOf(LZMA2_DCtx) + LZMA2_dictBufSize(dict_size);
end;

function LZMA2_initDecoder(p: PLZMA2_DCtx; dict_prop: Byte; dic: PByte;
  dic_buf_size: size_t): size_t;
var
  dict_size: size_t;
begin
  dict_size := LZMA2_getDictSizeFromProp(dict_prop);
  if FL2_isError(dict_size) then
    Exit(dict_size);

  if dic = nil then
  begin
    dic_buf_size := LZMA2_dictBufSize(dict_size);

    if (p^.dic = nil) or (dic_buf_size <> p^.dic_buf_size) then
    begin
      LZMA_freeDict(p);
      p^.dic := PByte(FL2_malloc(dic_buf_size));
      if p^.dic = nil then
        Exit(FL2_ERROR(FL2_error_memory_allocation));
      p^.ext_dic := 0;
    end;
  end
  else
  begin
    LZMA_freeDict(p);
    p^.dic := dic;
    p^.ext_dic := 1;
  end;
  p^.dic_buf_size := dic_buf_size;
  { Reproduced verbatim from the C, including the apparent typo on the third
    line -- it assigns lc again where it almost certainly meant pb. It is
    harmless: the first LZMA chunk always carries a properties byte (the
    decoder rejects a first chunk that does not reset state and dictionary),
    so lc/lp/pb are overwritten before they are ever read. Changing it here
    would be a silent divergence from every existing build. }
  p^.prop.lc := 3;
  p^.prop.lp := 0;
  p^.prop.lc := 2;
  p^.prop.dic_size := U32(dict_size);

  p^.state2 := Cardinal(Ord(LZMA2_STATE_CONTROL));
  p^.need_init_dic := 1;
  p^.need_init_state2 := 1;
  p^.need_init_prop := 1;
  LZMA_init(p);
  Result := size_t(Ord(FL2_error_no_error));
end;

procedure LZMA_updateWithUncompressed(p: PLZMA2_DCtx; const src: PByte;
  size: size_t);
begin
  Move(src^, (p^.dic + p^.dic_pos)^, size);
  p^.dic_pos := p^.dic_pos + size;
  if (p^.check_dic_size = 0) and (p^.prop.dic_size - p^.processed_pos <= size) then
    p^.check_dic_size := p^.prop.dic_size;
  p^.processed_pos := p^.processed_pos + U32(size);
end;

function LZMA2_nextChunkInfo(control: PByte; unpack_size, pack_size: Psize_t;
  prop: PLZMA2_props; const src: PByte; src_len: PNativeInt): Cardinal;
var
  len: NativeInt;
  has_prop: Integer;
  b: Byte;
  lcv, lpv: Byte;
begin
  len := src_len^;
  src_len^ := 0;
  if len <= 0 then
    Exit(Cardinal(Ord(LZMA2_STATE_CONTROL)));
  control^ := src^;
  if control^ = 0 then
  begin
    src_len^ := 1;
    Exit(Cardinal(Ord(LZMA2_STATE_FINISHED)));
  end;
  if len < 3 then
    Exit(Cardinal(Ord(LZMA2_STATE_CONTROL)));
  if LZMA2_IS_UNCOMPRESSED_STATE(control^) then
  begin
    if control^ > 2 then
      Exit(Cardinal(Ord(LZMA2_STATE_ERROR)));
    src_len^ := 3;
    unpack_size^ := ((size_t(src[1]) shl 8) or src[2]) + 1;
  end
  else
  begin
    has_prop := Ord(LZMA2_IS_THERE_PROP(LZMA2_GET_LZMA_MODE(control^)));
    if len < 5 + has_prop then
      Exit(Cardinal(Ord(LZMA2_STATE_CONTROL)));
    src_len^ := 5 + has_prop;
    unpack_size^ := (size_t(control^ and $1F) shl 16) +
                    (size_t(src[1]) shl 8) + src[2] + 1;
    pack_size^ := (size_t(src[3]) shl 8) + src[4] + 1;
    if has_prop <> 0 then
    begin
      b := src[5];
      if b >= (9 * 5 * 5) then
        Exit(Cardinal(Ord(LZMA2_STATE_ERROR)));
      lcv := b mod 9;
      b := b div 9;
      prop^.pb := b div 5;
      lpv := b mod 5;
      if lcv + lpv > kLzma2LcLpMax then
        Exit(Cardinal(Ord(LZMA2_STATE_ERROR)));
      prop^.lc := lcv;
      prop^.lp := lpv;
    end;
  end;
  Result := Cardinal(Ord(LZMA2_STATE_DATA));
end;

function LZMA2_decodeChunkToDic(p: PLZMA2_DCtx; dic_limit: size_t;
  src: PByte; src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;
var
  in_size: size_t;
  len: NativeInt;
  init_dic, init_state: Byte;
  mode: Cardinal;
  in_cur: size_t;
  dic_pos: size_t;
  out_cur: size_t;
  cur_finish_mode: LZMA2_finishMode;
  res: size_t;
begin
  if p^.state2 = Cardinal(Ord(LZMA2_STATE_FINISHED)) then
    Exit(size_t(Ord(LZMA_STATUS_FINISHED)));

  in_size := src_len^;
  src_len^ := 0;

  if p^.state2 = Cardinal(Ord(LZMA2_STATE_CONTROL)) then
  begin
    len := NativeInt(in_size - src_len^);
    p^.state2 := LZMA2_nextChunkInfo(@p^.control, @p^.unpack_size,
                                     @p^.pack_size, @p^.prop, src, @len);

    src_len^ := src_len^ + size_t(len);
    src := src + len;

    if p^.state2 = Cardinal(Ord(LZMA2_STATE_ERROR)) then
      Exit(FL2_ERROR(FL2_error_corruption_detected))
    else if p^.state2 = Cardinal(Ord(LZMA2_STATE_CONTROL)) then
      Exit(size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)))
    else if p^.state2 = Cardinal(Ord(LZMA2_STATE_FINISHED)) then
      Exit(size_t(Ord(LZMA_STATUS_FINISHED)));

    if LZMA2_IS_UNCOMPRESSED_STATE(p^.control) then
    begin
      init_dic := Ord(p^.control = LZMA2_CONTROL_COPY_RESET_DIC);
      if init_dic <> 0 then
      begin
        p^.need_init_prop := 1;
        p^.need_init_state2 := 1;
      end
      else if p^.need_init_dic <> 0 then
        Exit(FL2_ERROR(FL2_error_corruption_detected));
      p^.need_init_dic := 0;
      LZMA_initDicAndState(p, init_dic, 0);
    end
    else
    begin
      mode := LZMA2_GET_LZMA_MODE(p^.control);
      init_dic := Ord(mode = 3);
      init_state := Ord(mode <> 0);
      if ((init_dic = 0) and (p^.need_init_dic <> 0)) or
         ((init_state = 0) and (p^.need_init_state2 <> 0)) then
        Exit(FL2_ERROR(FL2_error_corruption_detected));

      LZMA_initDicAndState(p, init_dic, init_state);
      p^.need_init_dic := 0;
      p^.need_init_state2 := 0;
    end;
  end;

  if p^.state2 = Cardinal(Ord(LZMA2_STATE_DATA)) then
  begin
    in_cur := in_size - src_len^;
    dic_pos := p^.dic_pos;
    out_cur := dic_limit - dic_pos;

    if out_cur = 0 then
    begin
      if finish_mode = LZMA_FINISH_ANY then
        Exit(size_t(Ord(LZMA_STATUS_OUTPUT_FULL)))
      else
        Exit(FL2_ERROR(FL2_error_dstSize_tooSmall));
    end;

    if out_cur > p^.unpack_size then
      out_cur := p^.unpack_size;

    if LZMA2_IS_UNCOMPRESSED_STATE(p^.control) then
    begin
      if in_cur = 0 then
        Exit(size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)));

      if in_cur > out_cur then
        in_cur := out_cur;

      LZMA_updateWithUncompressed(p, src, in_cur);

      src := src + in_cur;
      src_len^ := src_len^ + in_cur;
      p^.unpack_size := p^.unpack_size - in_cur;
    end
    else
    begin
      cur_finish_mode := LZMA_FINISH_END;
      if in_cur < p^.pack_size then
      begin
        if in_cur < LZMA_REQUIRED_INPUT_MAX then
          Exit(size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)));
        cur_finish_mode := LZMA_FINISH_ANY;
      end
      else
        in_cur := p^.pack_size;

      res := LZMA_decodeToDic(p, dic_pos + out_cur, src, @in_cur,
                              cur_finish_mode);

      src := src + in_cur;
      src_len^ := src_len^ + in_cur;
      p^.pack_size := p^.pack_size - in_cur;
      p^.unpack_size := p^.unpack_size - (p^.dic_pos - dic_pos);

      if FL2_isError(res) then
        Exit(res);

      { error if decoder not finished but chunk output is complete }
      if (res <> size_t(Ord(LZMA_STATUS_FINISHED))) and (p^.unpack_size = 0) then
        Exit(FL2_ERROR(FL2_error_corruption_detected));

      { Error conditions:
        1. need input but chunk is finished
        2. have output space, input not needed, but nothing was written }
      if res = size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT)) then
      begin
        if p^.pack_size = 0 then
          Exit(FL2_ERROR(FL2_error_corruption_detected))
        else
          Exit(res);
      end
      else if (in_cur = 0) and (p^.dic_pos = dic_pos) then
        Exit(FL2_ERROR(FL2_error_corruption_detected));
    end;

    if p^.unpack_size = 0 then
      p^.state2 := Cardinal(Ord(LZMA2_STATE_CONTROL));
  end;
  Result := size_t(Ord(LZMA_STATUS_NOT_FINISHED));
end;

function LZMA2_decodeToDic(p: PLZMA2_DCtx; dic_limit: size_t;
  const src: PByte; src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;
var
  in_size: size_t;
  in_pos: size_t;
  res: size_t;
  len: size_t;
begin
  if p^.state2 = Cardinal(Ord(LZMA2_STATE_ERROR)) then
    Exit(FL2_ERROR(FL2_error_corruption_detected));

  in_size := src_len^;
  in_pos := 0;

  repeat
    len := in_size - in_pos;
    res := LZMA2_decodeChunkToDic(p, dic_limit, src + in_pos, @len, finish_mode);
    in_pos := in_pos + len;
    if FL2_isError(res) then
    begin
      p^.state2 := Cardinal(Ord(LZMA2_STATE_ERROR));
      Break;
    end;
  until (res = size_t(Ord(LZMA_STATUS_FINISHED))) or
        (res = size_t(Ord(LZMA_STATUS_NEEDS_MORE_INPUT))) or
        (res = size_t(Ord(LZMA_STATUS_OUTPUT_FULL)));

  src_len^ := in_pos;
  Result := res;
end;

function LZMA2_decodeToBuf(p: PLZMA2_DCtx; dest: PByte; dest_len: Psize_t;
  src: PByte; src_len: Psize_t; finish_mode: LZMA2_finishMode): size_t;
var
  out_size, in_size: size_t;
  dic_pos: size_t;
  cur_finish_mode: LZMA2_finishMode;
  out_cur: size_t;
  in_cur: size_t;
  res: size_t;
begin
  out_size := dest_len^;
  in_size := src_len^;
  src_len^ := 0;
  dest_len^ := 0;

  while True do
  begin
    if p^.dic_pos = p^.dic_buf_size then
      p^.dic_pos := 0;

    dic_pos := p^.dic_pos;
    cur_finish_mode := LZMA_FINISH_ANY;
    out_cur := p^.dic_buf_size - dic_pos;

    if out_cur >= out_size then
    begin
      out_cur := out_size;
      cur_finish_mode := finish_mode;
    end;

    in_cur := in_size;
    res := LZMA2_decodeToDic(p, dic_pos + out_cur, src, @in_cur, cur_finish_mode);

    src := src + in_cur;
    in_size := in_size - in_cur;
    src_len^ := src_len^ + in_cur;
    out_cur := p^.dic_pos - dic_pos;
    Move((p^.dic + dic_pos)^, dest^, out_cur);
    dest := dest + out_cur;
    out_size := out_size - out_cur;
    dest_len^ := dest_len^ + out_cur;
    if FL2_isError(res) or (res = size_t(Ord(LZMA_STATUS_FINISHED))) then
      Exit(res);
    if (out_cur = 0) or (out_size = 0) then
      Exit(size_t(Ord(FL2_error_no_error)));
  end;
end;

function LZMA2_parseInput(const in_buf: PByte; pos: size_t; len: NativeInt;
  inf: PLZMA2_chunk): LZMA2_parseRes;
var
  control: Byte;
  has_prop: Integer;
begin
  inf^.pack_size := 0;
  inf^.unpack_size := 0;

  if len <= 0 then
    Exit(CHUNK_ERROR);

  control := in_buf[pos];
  if control = 0 then
  begin
    inf^.pack_size := 1;
    Exit(CHUNK_FINAL);
  end;
  if len < 3 then
    Exit(CHUNK_MORE_DATA);
  if LZMA2_IS_UNCOMPRESSED_STATE(control) then
  begin
    if control > 2 then
      Exit(CHUNK_ERROR);
    inf^.unpack_size := ((U32(in_buf[pos + 1]) shl 8) or in_buf[pos + 2]) + 1;
    inf^.pack_size := 3 + inf^.unpack_size;
  end
  else
  begin
    has_prop := Ord(LZMA2_IS_THERE_PROP(LZMA2_GET_LZMA_MODE(control)));
    if len < 5 + has_prop then
      Exit(CHUNK_MORE_DATA);
    inf^.unpack_size := (U32(control and $1F) shl 16) +
                        (U32(in_buf[pos + 1]) shl 8) + in_buf[pos + 2] + 1;
    inf^.pack_size := 5 + size_t(has_prop) +
                      (U32(in_buf[pos + 3]) shl 8) + in_buf[pos + 4] + 1;
    if LZMA2_GET_LZMA_MODE(control) = 3 then
      Exit(CHUNK_DICT_RESET);
  end;
  Result := CHUNK_CONTINUE;
end;

function LZMA2_getUnpackSize(const src: PByte; src_len: size_t): U64;
var
  unpack_total: U64;
  pos: size_t;
  inf: LZMA2_chunk;
  chunkType: LZMA2_parseRes;
begin
  unpack_total := 0;
  pos := 1;
  while pos < src_len do
  begin
    chunkType := LZMA2_parseInput(src, pos, NativeInt(src_len - pos), @inf);
    if chunkType = CHUNK_FINAL then
      Exit(unpack_total);
    pos := pos + inf.pack_size;
    if (chunkType = CHUNK_ERROR) or (chunkType = CHUNK_MORE_DATA) then
      Break;
    unpack_total := unpack_total + inf.unpack_size;
  end;
  Result := LZMA2_CONTENTSIZE_ERROR;
end;

end.
