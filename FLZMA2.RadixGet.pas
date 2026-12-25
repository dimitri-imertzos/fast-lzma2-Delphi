unit FLZMA2.RadixGet;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 5a of 7 (part ii): Match retrieval from the radix table.

  Translated from radix_get.h (Conor McCarthy), dual-licensed BSD-style /
  GPLv2. This translation carries the same licensing.

  This is the encoder's read side of the match table. The build side (module
  4) stores a link and a length per position; these functions turn that back
  into an RMF_match.

  The length stored in the table is capped by the table format
  (BITPACK_MAX_LENGTH = 63 or STRUCTURED_MAX_LENGTH = 255) and by the search
  depth. When a stored length hits either cap, the real match may be longer,
  so ExtendMatch walks forward -- first by hopping along table entries that
  share the same distance, then byte by byte -- up to kMatchLenMax.

  The C used FORCE_INLINE_TEMPLATE with a `structTbl` flag so the compiler
  produced two specialised copies. Here the two branches are separate
  functions (RMF_getMatchBitpack / RMF_getMatchStruct) with dispatchers over
  them, which is the same code without relying on constant propagation.

  ONE DELIBERATE DIVERGENCE FROM THE C
  On a null link the C returns a match with only .length assigned, leaving
  .dist holding whatever was on the stack. This port sets .dist to 0 as well,
  which is deterministic rather than undefined.

  This is safe: every caller in lzma2_enc.c guards on length before reading
  dist (checked at the five call sites, and inside LZMA_optimalParse, where
  match.dist is read only under `if (match.length >= start_len ...)`). The
  verification harness therefore compares dist only when length is non-zero,
  since hashing the C's value would be comparing stack garbage.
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
  FLZMA2.Common, FLZMA2.RadixTypes, FLZMA2.Lzma2Types;

function RMF_bitpackExtendMatch(const data: PByte; const table: PU32Array;
  start_index: NativeInt; limit: NativeInt; link: U32; length: size_t): size_t;

function RMF_structuredExtendMatch(const data: PByte; const table: PU32Array;
  start_index: NativeInt; limit: NativeInt; link: U32; length: size_t): size_t;

{ structTbl selects the table format, exactly as the C flag did. }
function RMF_getMatch(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; structTbl: Integer; pos: size_t): RMF_match;

function RMF_getNextMatch(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; structTbl: Integer; pos: size_t): RMF_match;

implementation

{ ---------------------------------------------------------------------------
    Packed table
  --------------------------------------------------------------------------- }

function RMF_bitpackExtendMatch(const data: PByte; const table: PU32Array;
  start_index: NativeInt; limit: NativeInt; link: U32; length: size_t): size_t;
var
  end_index: NativeInt;
  dist: NativeInt;
begin
  end_index := start_index + NativeInt(length);
  dist := start_index - NativeInt(link);

  if limit > start_index + NativeInt(kMatchLenMax) then
    limit := start_index + kMatchLenMax;

  { Hop forward over table entries that record the same distance -- each hop
    covers a whole stored match length, which is far cheaper than comparing
    bytes. }
  while (end_index < limit) and
        (end_index - NativeInt(table^[end_index] and RADIX_LINK_MASK) = dist) do
    end_index := end_index + NativeInt(table^[end_index] shr RADIX_LINK_BITS);

  if end_index >= limit then
    Exit(size_t(limit - start_index));

  { Finish byte by byte. }
  while (end_index < limit) and (data[end_index - dist] = data[end_index]) do
    Inc(end_index);

  Result := size_t(end_index - start_index);
end;

{ ---------------------------------------------------------------------------
    Structured table

    radix_get.h redefines GetMatchLink / GetMatchLength as macros over
    RMF_unit; those are the two helpers below.
  --------------------------------------------------------------------------- }

function GetMatchLinkS(const table: PU32Array; pos: size_t): U32; inline;
begin
  Result := PRMF_unitArray(table)^[pos shr UNIT_BITS].links[pos and UNIT_MASK];
end;

function GetMatchLengthS(const table: PU32Array; pos: size_t): U32; inline;
begin
  Result := PRMF_unitArray(table)^[pos shr UNIT_BITS].lengths[pos and UNIT_MASK];
end;

function RMF_structuredExtendMatch(const data: PByte; const table: PU32Array;
  start_index: NativeInt; limit: NativeInt; link: U32; length: size_t): size_t;
var
  end_index: NativeInt;
  dist: NativeInt;
begin
  end_index := start_index + NativeInt(length);
  dist := start_index - NativeInt(link);

  if limit > start_index + NativeInt(kMatchLenMax) then
    limit := start_index + kMatchLenMax;

  while (end_index < limit) and
        (end_index - NativeInt(GetMatchLinkS(table, end_index)) = dist) do
    end_index := end_index + NativeInt(GetMatchLengthS(table, end_index));

  if end_index >= limit then
    Exit(size_t(limit - start_index));

  while (end_index < limit) and (data[end_index - dist] = data[end_index]) do
    Inc(end_index);

  Result := size_t(end_index - start_index);
end;

{ ---------------------------------------------------------------------------
    Match retrieval
  --------------------------------------------------------------------------- }

function RMF_getMatchStruct(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; pos: size_t): RMF_match;
var
  link: U32;
  length: size_t;
  dist: size_t;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  Result.length := 0;
  Result.dist := 0;

  link := GetMatchLinkS(tab, pos);
  if link = RADIX_NULL_LINK then
    Exit;

  length := GetMatchLengthS(tab, pos);
  dist := pos - link - 1;

  { A stored length at either cap may understate the real match. The second
    test catches lengths written by RMF_handleRepeat. }
  if (length = max_depth) or (length = STRUCTURED_MAX_LENGTH) then
    Result.length := U32(RMF_structuredExtendMatch(block.data, tab,
      NativeInt(pos), NativeInt(block.&end), link, length))
  else
    Result.length := U32(length);

  Result.dist := U32(dist);
end;

function RMF_getMatchBitpack(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; pos: size_t): RMF_match;
var
  link: U32;
  length: size_t;
  dist: size_t;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  Result.length := 0;
  Result.dist := 0;

  link := tab^[pos];
  if link = RADIX_NULL_LINK then
    Exit;

  length := link shr RADIX_LINK_BITS;
  link := link and RADIX_LINK_MASK;
  dist := pos - link - 1;

  if (length = max_depth) or (length = BITPACK_MAX_LENGTH) then
    Result.length := U32(RMF_bitpackExtendMatch(block.data, tab,
      NativeInt(pos), NativeInt(block.&end), link, length))
  else
    Result.length := U32(length);

  Result.dist := U32(dist);
end;

function RMF_getMatch(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; structTbl: Integer; pos: size_t): RMF_match;
begin
  if structTbl <> 0 then
    Result := RMF_getMatchStruct(block, tbl, max_depth, pos)
  else
    Result := RMF_getMatchBitpack(block, tbl, max_depth, pos);
end;

function RMF_getNextMatchStruct(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; pos: size_t): RMF_match;
var
  link: U32;
  length: size_t;
  dist: size_t;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  Result.length := 0;
  Result.dist := 0;

  link := GetMatchLinkS(tab, pos);
  if link = RADIX_NULL_LINK then
    Exit;

  length := GetMatchLengthS(tab, pos);
  dist := pos - link - 1;

  { Same distance as the previous position, one byte shorter -- the caller
    already has this match, so report nothing. }
  if link - 1 = GetMatchLinkS(tab, pos - 1) then
    Exit;

  if (length = max_depth) or (length = STRUCTURED_MAX_LENGTH) then
    Result.length := U32(RMF_structuredExtendMatch(block.data, tab,
      NativeInt(pos), NativeInt(block.&end), link, length))
  else
    Result.length := U32(length);

  Result.dist := U32(dist);
end;

function RMF_getNextMatchBitpack(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; pos: size_t): RMF_match;
var
  link: U32;
  length: size_t;
  dist: size_t;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  Result.length := 0;
  Result.dist := 0;

  link := tab^[pos];
  if link = RADIX_NULL_LINK then
    Exit;

  length := link shr RADIX_LINK_BITS;
  link := link and RADIX_LINK_MASK;
  dist := pos - link - 1;

  { Same distance, one byte shorter }
  if link - 1 = (tab^[pos - 1] and RADIX_LINK_MASK) then
    Exit;

  if (length = max_depth) or (length = BITPACK_MAX_LENGTH) then
    Result.length := U32(RMF_bitpackExtendMatch(block.data, tab,
      NativeInt(pos), NativeInt(block.&end), link, length))
  else
    Result.length := U32(length);

  Result.dist := U32(dist);
end;

function RMF_getNextMatch(block: FL2_dataBlock; tbl: PFL2_matchTable;
  max_depth: Cardinal; structTbl: Integer; pos: size_t): RMF_match;
begin
  if structTbl <> 0 then
    Result := RMF_getNextMatchStruct(block, tbl, max_depth, pos)
  else
    Result := RMF_getNextMatchBitpack(block, tbl, max_depth, pos);
end;

end.
