unit FLZMA2.RangeEnc;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 3a of 7: Bitwise range encoder.

  Translated from:
    range_enc.h / range_enc.c   (Igor Pavlov, modified by Conor McCarthy)
  Public domain, as the originals are.

  This is the module where arithmetic mistakes become archive corruption
  rather than a performance regression: every value written here lands
  directly in the compressed stream. Nothing is "cleaned up" -- the integer
  widths, truncations and wraparounds below are deliberate and match the C
  operand-by-operand.

  Two in particular:

  * RC_shiftLow assigns (U32)(low << 8) into a U64 field, so the shift result
    is truncated to 32 bits before being stored. Dropping the truncation
    would corrupt the stream.

  * Its branch condition, low + 0xFFFFFFFF01000000 > 0xFFFFFF, relies on
    unsigned 64-bit wraparound. It is the single-branch form the C author
    noted VC15 produces for 'low < 0xFF000000 || low > 0xFFFFFFFF'; it is
    kept verbatim rather than rewritten into the readable version.

  The C had a 32-bit variant of RC_shiftLow selected by __64BIT__. On x64
  that macro is always defined, so the 64-bit variant is the one ported.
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
  { LZMA_ENC_PROB32 is not defined in this build, so probabilities are 16-bit. }
  LZMA2_prob = U16;
  PLZMA2_prob = ^LZMA2_prob;

const
  kNumTopBits           = 24;
  kTopValue             = U32(1) shl kNumTopBits;
  kNumBitModelTotalBits = 11;
  kBitModelTotal        = 1 shl kNumBitModelTotalBits;
  kNumMoveBits          = 5;
  kProbInitValue        = kBitModelTotal shr 1;
  kNumMoveReducingBits  = 4;
  kNumBitPriceShiftBits = 5;
  kPriceTableSize       = kBitModelTotal shr kNumMoveReducingBits;   // 128

  kMinLitPrice          = 8;

type
  TPriceTable = array[0..1, 0..kPriceTableSize - 1] of Byte;

var
  { The first and last elements of these tables are never used. }
  price_table: TPriceTable;

type
  PRC_encoder = ^RC_encoder;
  RC_encoder = record
    out_buffer: PByte;
    out_index: size_t;
    cache_size: U64;
    low: U64;
    range: U32;
    cache: Byte;
  end;

procedure RC_reset(rc: PRC_encoder);
procedure RC_setOutputBuffer(rc: PRC_encoder; out_buffer: PByte);

{ FORCE_NOINLINE in the C -- kept out of line here too. }
procedure RC_shiftLow(rc: PRC_encoder);

procedure RC_encodeBit0(rc: PRC_encoder; rprob: PLZMA2_prob); inline;
procedure RC_encodeBit1(rc: PRC_encoder; rprob: PLZMA2_prob); inline;
procedure RC_encodeBit(rc: PRC_encoder; rprob: PLZMA2_prob; bit: Cardinal); inline;

procedure RC_encodeBitTree(rc: PRC_encoder; probs: PLZMA2_prob;
  bit_count: Cardinal; symbol: Cardinal);
procedure RC_encodeBitTreeReverse(rc: PRC_encoder; probs: PLZMA2_prob;
  bit_count: Cardinal; symbol: Cardinal);
procedure RC_encodeDirect(rc: PRC_encoder; value: Cardinal; bit_count: Cardinal);

procedure RC_flush(rc: PRC_encoder);

{ GET_PRICE(prob, symbol) -> price_table[symbol][prob shr kNumMoveReducingBits] }
function GET_PRICE(prob: Cardinal; symbol: NativeUInt): Cardinal; inline;
function GET_PRICE_0(prob: Cardinal): Cardinal; inline;
function GET_PRICE_1(prob: Cardinal): Cardinal; inline;

function RC_getTreePrice(prob_table: PLZMA2_prob; bit_count: Cardinal;
  symbol: NativeUInt): Cardinal;
function RC_getReverseTreePrice(prob_table: PLZMA2_prob; bit_count: Cardinal;
  symbol: NativeUInt): Cardinal;

implementation

{ ---------------------------------------------------------------------------
    Price table -- transcribed from range_enc.c.

    These are empirical bit-price values; the generator that produced them is
    the #if 0 block RC_printPriceTable in the C file. They must be copied
    exactly: they steer the optimal parser, so any deviation changes which
    matches get chosen and therefore changes the output stream.
  --------------------------------------------------------------------------- }

const
  c_price_table: TPriceTable = (
    (
        0, 193, 182, 166, 154, 145, 137, 131,
      125, 120, 115, 111, 107, 103, 100,  97,
       94,  91,  89,  86,  84,  82,  80,  78,
       76,  74,  72,  71,  69,  67,  66,  64,
       63,  61,  60,  59,  57,  56,  55,  54,
       53,  52,  50,  49,  48,  47,  46,  45,
       44,  43,  42,  42,  41,  40,  39,  38,
       37,  36,  36,  35,  34,  33,  33,  32,
       31,  30,  30,  29,  28,  28,  27,  26,
       26,  25,  25,  24,  23,  23,  22,  21,
       21,  20,  20,  19,  19,  18,  18,  17,
       17,  16,  16,  15,  15,  14,  14,  13,
       13,  12,  12,  11,  11,  10,  10,   9,
        9,   8,   8,   8,   7,   7,   6,   6,
        5,   5,   5,   4,   4,   3,   3,   3,
        2,   2,   2,   1,   1,   0,   0,   0
    ),
    (
        0,   0,   0,   1,   1,   2,   2,   2,
        3,   3,   3,   4,   4,   5,   5,   5,
        6,   6,   7,   7,   8,   8,   8,   9,
        9,  10,  10,  11,  11,  12,  12,  13,
       13,  13,  14,  14,  15,  15,  16,  17,
       17,  18,  18,  19,  19,  20,  20,  21,
       21,  22,  23,  23,  24,  24,  25,  26,
       26,  27,  28,  28,  29,  30,  30,  31,
       32,  33,  33,  34,  35,  36,  36,  37,
       38,  39,  40,  41,  41,  42,  43,  44,
       45,  46,  47,  48,  49,  50,  51,  53,
       54,  55,  56,  57,  59,  60,  61,  63,
       64,  66,  67,  69,  70,  72,  74,  76,
       78,  80,  82,  84,  86,  89,  91,  94,
       97, 100, 103, 107, 111, 115, 119, 125,
      130, 137, 145, 154, 165, 181, 192,   0
    )
  );

{ ---------------------------------------------------------------------------
    Setup
  --------------------------------------------------------------------------- }

procedure RC_setOutputBuffer(rc: PRC_encoder; out_buffer: PByte);
begin
  rc^.out_buffer := out_buffer;
  rc^.out_index := 0;
end;

procedure RC_reset(rc: PRC_encoder);
begin
  rc^.low := 0;
  rc^.range := U32($FFFFFFFF);   { C: (U32)-1 }
  rc^.cache_size := 0;
  rc^.cache := 0;
end;

{ ---------------------------------------------------------------------------
    RC_shiftLow -- the 64-bit variant, see the header comment.
  --------------------------------------------------------------------------- }

procedure RC_shiftLow(rc: PRC_encoder);
var
  low: U64;
  high: Byte;
begin
  low := rc^.low;
  { C: rc->low = (U32)(low << 8);  -- truncate to 32 bits, then widen }
  rc^.low := U64(U32(low shl 8));

  if low + U64($FFFFFFFF01000000) > U64($FFFFFF) then
  begin
    high := Byte(low shr 32);
    rc^.out_buffer[rc^.out_index] := Byte(rc^.cache + high);
    Inc(rc^.out_index);
    rc^.cache := Byte(low shr 24);
    if rc^.cache_size <> 0 then
    begin
      high := Byte(high + $FF);
      repeat
        rc^.out_buffer[rc^.out_index] := high;
        Inc(rc^.out_index);
        Dec(rc^.cache_size);
      until rc^.cache_size = 0;
    end;
  end
  else
    Inc(rc^.cache_size);
end;

{ ---------------------------------------------------------------------------
    Bit encoding
  --------------------------------------------------------------------------- }

procedure RC_encodeBit0(rc: PRC_encoder; rprob: PLZMA2_prob);
var
  prob: Cardinal;
begin
  prob := rprob^;
  rc^.range := (rc^.range shr kNumBitModelTotalBits) * prob;
  prob := prob + ((kBitModelTotal - prob) shr kNumMoveBits);
  rprob^ := LZMA2_prob(prob);
  if rc^.range < kTopValue then
  begin
    rc^.range := rc^.range shl 8;
    RC_shiftLow(rc);
  end;
end;

procedure RC_encodeBit1(rc: PRC_encoder; rprob: PLZMA2_prob);
var
  prob: Cardinal;
  new_bound: U32;
begin
  prob := rprob^;
  new_bound := (rc^.range shr kNumBitModelTotalBits) * prob;
  rc^.low := rc^.low + new_bound;
  rc^.range := rc^.range - new_bound;
  prob := prob - (prob shr kNumMoveBits);
  rprob^ := LZMA2_prob(prob);
  if rc^.range < kTopValue then
  begin
    rc^.range := rc^.range shl 8;
    RC_shiftLow(rc);
  end;
end;

procedure RC_encodeBit(rc: PRC_encoder; rprob: PLZMA2_prob; bit: Cardinal);
var
  prob: Cardinal;
  new_bound: U32;
begin
  prob := rprob^;
  if bit <> 0 then
  begin
    new_bound := (rc^.range shr kNumBitModelTotalBits) * prob;
    rc^.low := rc^.low + new_bound;
    rc^.range := rc^.range - new_bound;
    prob := prob - (prob shr kNumMoveBits);
  end
  else
  begin
    rc^.range := (rc^.range shr kNumBitModelTotalBits) * prob;
    prob := prob + ((kBitModelTotal - prob) shr kNumMoveBits);
  end;
  rprob^ := LZMA2_prob(prob);
  if rc^.range < kTopValue then
  begin
    rc^.range := rc^.range shl 8;
    RC_shiftLow(rc);
  end;
end;

procedure RC_encodeBitTree(rc: PRC_encoder; probs: PLZMA2_prob;
  bit_count: Cardinal; symbol: Cardinal);
var
  bit: Cardinal;
  tree_index: NativeUInt;
begin
  Assert(bit_count > 1);
  Dec(bit_count);
  bit := symbol shr bit_count;
  RC_encodeBit(rc, @probs[1], bit);
  tree_index := 1;
  repeat
    Dec(bit_count);
    tree_index := (tree_index shl 1) or bit;
    bit := (symbol shr bit_count) and 1;
    RC_encodeBit(rc, @probs[tree_index], bit);
  until bit_count = 0;
end;

procedure RC_encodeBitTreeReverse(rc: PRC_encoder; probs: PLZMA2_prob;
  bit_count: Cardinal; symbol: Cardinal);
var
  bit: Cardinal;
  tree_index: Cardinal;
begin
  Assert(bit_count <> 0);
  bit := symbol and 1;
  RC_encodeBit(rc, @probs[1], bit);
  tree_index := 1;
  Dec(bit_count);
  while bit_count <> 0 do
  begin
    tree_index := (tree_index shl 1) + bit;
    symbol := symbol shr 1;
    bit := symbol and 1;
    RC_encodeBit(rc, @probs[tree_index], bit);
    Dec(bit_count);
  end;
end;

procedure RC_encodeDirect(rc: PRC_encoder; value: Cardinal; bit_count: Cardinal);
var
  mask: U32;
begin
  Assert(bit_count > 0);
  repeat
    rc^.range := rc^.range shr 1;
    Dec(bit_count);
    { C: rc->low += rc->range & -((int)(value >> bit_count) & 1);
      The negation turns the extracted bit into an all-ones or all-zeros
      mask; written here without a signed intermediate. }
    mask := U32(0) - (U32(value shr bit_count) and 1);
    rc^.low := rc^.low + (rc^.range and mask);
    if rc^.range < kTopValue then
    begin
      rc^.range := rc^.range shl 8;
      RC_shiftLow(rc);
    end;
  until bit_count = 0;
end;

procedure RC_flush(rc: PRC_encoder);
var
  i: Integer;
begin
  for i := 0 to 4 do
    RC_shiftLow(rc);
end;

{ ---------------------------------------------------------------------------
    Prices
  --------------------------------------------------------------------------- }

function GET_PRICE(prob: Cardinal; symbol: NativeUInt): Cardinal;
begin
  Result := price_table[symbol, prob shr kNumMoveReducingBits];
end;

function GET_PRICE_0(prob: Cardinal): Cardinal;
begin
  Result := price_table[0, prob shr kNumMoveReducingBits];
end;

function GET_PRICE_1(prob: Cardinal): Cardinal;
begin
  Result := price_table[1, prob shr kNumMoveReducingBits];
end;

function RC_getTreePrice(prob_table: PLZMA2_prob; bit_count: Cardinal;
  symbol: NativeUInt): Cardinal;
var
  price: Cardinal;
  next_symbol: NativeUInt;
  prob: Cardinal;
  bit: NativeUInt;
begin
  price := 0;
  symbol := symbol or (NativeUInt(1) shl bit_count);
  repeat
    next_symbol := symbol shr 1;
    prob := prob_table[next_symbol];
    bit := symbol and 1;
    price := price + GET_PRICE(prob, bit);
    symbol := next_symbol;
  until symbol = 1;
  Result := price;
end;

function RC_getReverseTreePrice(prob_table: PLZMA2_prob; bit_count: Cardinal;
  symbol: NativeUInt): Cardinal;
var
  prob: Cardinal;
  bit: NativeUInt;
  price: Cardinal;
  m: NativeUInt;
begin
  prob := prob_table[1];
  bit := symbol and 1;
  price := GET_PRICE(prob, bit);
  m := 1;
  Dec(bit_count);
  while bit_count <> 0 do
  begin
    m := (m shl 1) or bit;
    symbol := symbol shr 1;
    prob := prob_table[m];
    bit := symbol and 1;
    price := price + GET_PRICE(prob, bit);
    Dec(bit_count);
  end;
  Result := price;
end;

initialization
  price_table := c_price_table;

end.
