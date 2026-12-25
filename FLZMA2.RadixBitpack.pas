unit FLZMA2.RadixBitpack;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4b of 7 (part ii): Radix engine, packed-table instantiation.

  Translated from radix_bitpack.c (Conor McCarthy), which defines the packed
  accessor macros and then includes radix_engine.h. This unit does the same
  with FLZMA2.RadixEngine.inc.

  Packed format: one U32 per position. The low RADIX_LINK_BITS (26) bits hold
  the link, the top 6 bits the match length -- hence a maximum length of 63.
  Used when the dictionary fits in 26 bits of addressing.

  Because link and length share a word, SetMatchLink, SetMatchLength and
  SetMatchLinkAndLength are all the same operation here: each rewrites the
  whole word. That is what the C macros did, and RMF_recurseLists16 relies on
  it.

  Original code is dual-licensed BSD-style / GPLv2.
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
  SysUtils, FLZMA2.Common, FLZMA2.RadixTypes, FLZMA2.RadixCore;

procedure RMF_bitpackInit(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
procedure RMF_bitpackBuildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock);
function  RMF_bitpackIntegrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
procedure RMF_bitpackLimitLengths(tbl: PFL2_matchTable; pos: size_t);
function  RMF_bitpackAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;

implementation

{$DEFINE RMF_BITPACK}

const
  RADIX_MAX_LENGTH = BITPACK_MAX_LENGTH;

{ --- packed table accessors (radix_bitpack.c macros) --- }

procedure InitMatchLink(tab: PU32Array; pos: size_t; link: U32); inline;
begin
  tab^[pos] := link;
end;

function GetMatchLink(tab: PU32Array; link: size_t): U32; inline;
begin
  Result := tab^[link] and RADIX_LINK_MASK;
end;

function GetInitialMatchLink(tab: PU32Array; pos: size_t): U32; inline;
begin
  Result := tab^[pos];
end;

function GetMatchLength(tab: PU32Array; pos: size_t): U32; inline;
begin
  Result := tab^[pos] shr RADIX_LINK_BITS;
end;

procedure SetMatchLink(tab: PU32Array; pos: size_t; link, length: U32); inline;
begin
  tab^[pos] := link or (length shl RADIX_LINK_BITS);
end;

procedure SetMatchLength(tab: PU32Array; pos: size_t; link, length: U32); inline;
begin
  { Not a typo: the packed word carries both, so the link is rewritten too. }
  tab^[pos] := link or (length shl RADIX_LINK_BITS);
end;

procedure SetMatchLinkAndLength(tab: PU32Array; pos: size_t; link, length: U32); inline;
begin
  tab^[pos] := link or (length shl RADIX_LINK_BITS);
end;

procedure SetNull(tab: PU32Array; pos: size_t); inline;
begin
  tab^[pos] := RADIX_NULL_LINK;
end;

function IsNull(tab: PU32Array; pos: size_t): Boolean; inline;
begin
  Result := tab^[pos] = RADIX_NULL_LINK;
end;

{$I FLZMA2.RadixEngine.inc}

{ --- exported wrappers --- }

procedure RMF_bitpackInit(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
begin
  RMF_Init(tbl, data, &end);
end;

procedure RMF_bitpackBuildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock);
begin
  RMF_BuildTable(tbl, job, multi_thread, block);
end;

function RMF_bitpackIntegrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
begin
  Result := RMF_IntegrityCheck(tbl, data, pos, &end, max_depth);
end;

function RMF_bitpackAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;
begin
  Result := PByte(@TableU32(tbl)^[pos]);
end;

{ Restrict the match lengths so that they don't reach beyond pos }
procedure RMF_bitpackLimitLengths(tbl: PFL2_matchTable; pos: size_t);
var
  length: U32;
  link: U32;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  SetNull(tab, pos - 1);
  length := 2;
  while (length < RADIX_MAX_LENGTH) and (length <= pos) do
  begin
    link := tab^[pos - length];
    if link <> RADIX_NULL_LINK then
      tab^[pos - length] := (MIN(length, link shr RADIX_LINK_BITS) shl RADIX_LINK_BITS)
                            or (link and RADIX_LINK_MASK);
    Inc(length);
  end;
end;

end.
