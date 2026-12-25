unit FLZMA2.RadixMF;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4b of 7 (part iv): Radix match finder public dispatchers.

  These five functions are the part of radix_mf.c that chooses between the
  packed and structured engines at run time. In C they lived in radix_mf.c and
  were resolved against the engine at link time; here they sit in a unit above
  both engine instantiations, which removes the cross-unit cycle entirely.

  Everything else from radix_mf.c is in FLZMA2.RadixCore and is re-exported
  here so callers need only this unit.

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
  FLZMA2.Common, FLZMA2.RadixTypes, FLZMA2.RadixCore,
  FLZMA2.RadixBitpack, FLZMA2.RadixStruct;

procedure RMF_initTable(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
function  RMF_buildTable(tbl: PFL2_matchTable; job: size_t;
            multi_thread: Cardinal; block: FL2_dataBlock): Integer;
function  RMF_integrityCheck(tbl: PFL2_matchTable; const data: PByte;
            pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
procedure RMF_limitLengths(tbl: PFL2_matchTable; pos: size_t);
function  RMF_getTableAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;

implementation

procedure RMF_initTable(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
begin
  tbl^.st_index := ATOMIC_INITIAL_VALUE;

  if tbl^.is_struct <> 0 then
    RMF_structuredInit(tbl, data, &end)
  else
    RMF_bitpackInit(tbl, data, &end);
end;

{ Iterate the head table concurrently with other threads, and recurse each
  list until max_depth is reached. Returns 1 if the build was cancelled. }
function RMF_buildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock): Integer;
begin
  if tbl^.is_struct <> 0 then
    RMF_structuredBuildTable(tbl, job, multi_thread, block)
  else
    RMF_bitpackBuildTable(tbl, job, multi_thread, block);

  if (job = 0) and (tbl^.st_index >= RADIX_CANCEL_INDEX) then
  begin
    RMF_initListHeads(tbl);
    Exit(1);
  end;
  Result := 0;
end;

function RMF_integrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
begin
  if tbl^.is_struct <> 0 then
    Result := RMF_structuredIntegrityCheck(tbl, data, pos, &end, max_depth)
  else
    Result := RMF_bitpackIntegrityCheck(tbl, data, pos, &end, max_depth);
end;

procedure RMF_limitLengths(tbl: PFL2_matchTable; pos: size_t);
begin
  if tbl^.is_struct <> 0 then
    RMF_structuredLimitLengths(tbl, pos)
  else
    RMF_bitpackLimitLengths(tbl, pos);
end;

function RMF_getTableAsOutputBuffer(tbl: PFL2_matchTable; pos: size_t): PByte;
begin
  if tbl^.is_struct <> 0 then
    Result := RMF_structuredAsOutputBuffer(tbl, pos)
  else
    Result := RMF_bitpackAsOutputBuffer(tbl, pos);
end;

end.
