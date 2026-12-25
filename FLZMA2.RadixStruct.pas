unit FLZMA2.RadixStruct;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4b of 7 (part iii): Radix engine, structured-table instantiation.

  Translated from radix_struct.c (Conor McCarthy), which defines the
  structured accessor macros and then includes radix_engine.h. This unit does
  the same with FLZMA2.RadixEngine.inc.

  Structured format: RMF_unit records of four full U32 links plus four
  separate length bytes, so lengths reach 255 instead of 63. Used when the
  dictionary is too large for a 26-bit link. Costs 25% more memory (20 bytes
  per 4 positions rather than 16).

  Unlike the packed format, link and length live in different fields here, so
  SetMatchLink writes only the link and SetMatchLength writes only the length
  byte. Getting that wrong would silently clobber links.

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

procedure RMF_structuredInit(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
procedure RMF_structuredBuildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock);
function  RMF_structuredIntegrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
procedure RMF_structuredLimitLengths(tbl: PFL2_matchTable; pos: size_t);
function  RMF_structuredAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;

implementation

{ RMF_BITPACK deliberately NOT defined -- that switches off the length-clamping
  loop in RMF_recurseListsBuffered, which only the 63-length packed table
  needs. }

const
  RADIX_MAX_LENGTH = STRUCTURED_MAX_LENGTH;

{ --- structured table accessors (radix_struct.c macros) --- }

function Units(tab: PU32Array): PRMF_unitArray; inline;
begin
  Result := PRMF_unitArray(tab);
end;

procedure InitMatchLink(tab: PU32Array; pos: size_t; link: U32); inline;
begin
  Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK] := link;
end;

function GetMatchLink(tab: PU32Array; pos: size_t): U32; inline;
begin
  Result := Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK];
end;

function GetInitialMatchLink(tab: PU32Array; pos: size_t): U32; inline;
begin
  Result := Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK];
end;

function GetMatchLength(tab: PU32Array; pos: size_t): U32; inline;
begin
  Result := Units(tab)^[pos shr UNIT_BITS].lengths[pos and UNIT_MASK];
end;

procedure SetMatchLink(tab: PU32Array; pos: size_t; link, length: U32); inline;
begin
  { link only -- the length byte is a separate field }
  Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK] := link;
end;

procedure SetMatchLength(tab: PU32Array; pos: size_t; link, length: U32); inline;
begin
  { length only -- the link is left untouched }
  Units(tab)^[pos shr UNIT_BITS].lengths[pos and UNIT_MASK] := Byte(length);
end;

procedure SetMatchLinkAndLength(tab: PU32Array; pos: size_t; link, length: U32); inline;
var
  i_, u_: size_t;
begin
  i_ := pos shr UNIT_BITS;
  u_ := pos and UNIT_MASK;
  Units(tab)^[i_].links[u_] := link;
  Units(tab)^[i_].lengths[u_] := Byte(length);
end;

procedure SetNull(tab: PU32Array; pos: size_t); inline;
begin
  Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK] := RADIX_NULL_LINK;
end;

function IsNull(tab: PU32Array; pos: size_t): Boolean; inline;
begin
  Result := Units(tab)^[pos shr UNIT_BITS].links[pos and UNIT_MASK] = RADIX_NULL_LINK;
end;

{$I FLZMA2.RadixEngine.inc}

{ --- exported wrappers --- }

procedure RMF_structuredInit(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
begin
  RMF_Init(tbl, data, &end);
end;

procedure RMF_structuredBuildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock);
begin
  RMF_BuildTable(tbl, job, multi_thread, block);
end;

function RMF_structuredIntegrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
begin
  Result := RMF_IntegrityCheck(tbl, data, pos, &end, max_depth);
end;

function RMF_structuredAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;
begin
  { C: (BYTE*)((RMF_unit*)tbl->table + (pos >> UNIT_BITS) + ((pos & UNIT_MASK) != 0)) }
  Result := PByte(@Units(TableU32(tbl))^[(pos shr UNIT_BITS) +
                                         Ord((pos and UNIT_MASK) <> 0)]);
end;

{ Restrict the match lengths so that they don't reach beyond pos }
procedure RMF_structuredLimitLengths(tbl: PFL2_matchTable; pos: size_t);
var
  length: size_t;
  i, u: size_t;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  SetNull(tab, pos - 1);
  length := 2;
  while (length < RADIX_MAX_LENGTH) and (length <= pos) do
  begin
    i := (pos - length) shr UNIT_BITS;
    u := (pos - length) and UNIT_MASK;
    if Units(tab)^[i].links[u] <> RADIX_NULL_LINK then
      Units(tab)^[i].lengths[u] := MIN(Byte(length), Units(tab)^[i].lengths[u]);
    Inc(length);
  end;
end;

end.
