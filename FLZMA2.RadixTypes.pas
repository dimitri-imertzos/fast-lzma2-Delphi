unit FLZMA2.RadixTypes;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4a of 7 (part i): Radix match finder -- shared types and constants.

  Translated from:
    radix_internal.h  (Conor McCarthy)
    radix_mf.h        (Conor McCarthy)

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  ---------------------------------------------------------------------------
  WHY THIS IS A SEPARATE UNIT

  The C has genuine mutual recursion across translation units:
  radix_mf.c defines RMF_recurseListChunk, which the engine in
  radix_engine.h calls; and radix_mf.c's RMF_buildTable dispatches into
  RMF_bitpackBuildTable / RMF_structuredBuildTable, which the engine defines.
  C resolves that at link time via the shared header.

  Pascal only tolerates circular unit references through implementation-
  section uses clauses, so the shape is:

      FLZMA2.RadixTypes    -- types only, no dependencies (this unit)
      FLZMA2.RadixCore     -- radix_mf.c; uses the engine units in its
                              IMPLEMENTATION section
      FLZMA2.RadixBitpack  -- engine instantiated for the packed table
      FLZMA2.RadixStruct   -- engine instantiated for the structured table
                              (both use RadixCore in their IMPLEMENTATION)

  ---------------------------------------------------------------------------
  THE TWO TABLE FORMATS

  A match table entry needs a link (distance) and a match length. When the
  dictionary is small enough that a link fits in 26 bits, both are packed into
  one U32: low RADIX_LINK_BITS bits are the link, the top 6 bits the length
  (hence BITPACK_MAX_LENGTH = 63). Past that the table switches to RMF_unit
  records holding four full U32 links plus four separate length bytes, which
  raises the maximum length to 255 at the cost of 25% more memory.

  RMF_isStruct() picks between them, and everything downstream -- max length,
  memory usage, the entire engine -- follows from that one decision.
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

const
  { --- radix_internal.h --- }
  DICTIONARY_LOG_MIN     = 12;
  DICTIONARY_LOG_MAX_64  = 30;
  DICTIONARY_LOG_MAX_32  = 27;
  DICTIONARY_SIZE_MIN    = size_t(1) shl DICTIONARY_LOG_MIN;
  DICTIONARY_SIZE_MAX_64 = size_t(1) shl DICTIONARY_LOG_MAX_64;
  DICTIONARY_SIZE_MAX_32 = size_t(1) shl DICTIONARY_LOG_MAX_32;

  MAX_REPEAT                = 24;
  RADIX16_TABLE_SIZE        = size_t(1) shl 16;
  RADIX8_TABLE_SIZE         = size_t(1) shl 8;
  STACK_SIZE                = RADIX16_TABLE_SIZE * 3;
  MAX_BRUTE_FORCE_LIST_SIZE = 5;
  BUFFER_LINK_MASK          = $FFFFFF;
  MATCH_BUFFER_OVERLAP      = 6;
  BITPACK_MAX_LENGTH        = 63;
  STRUCTURED_MAX_LENGTH     = 255;

  RADIX_LINK_BITS = 26;
  RADIX_LINK_MASK = (U32(1) shl RADIX_LINK_BITS) - 1;
  RADIX_NULL_LINK = U32($FFFFFFFF);

  UNIT_BITS = 2;
  UNIT_MASK = (U32(1) shl UNIT_BITS) - 1;

  { Sentinel added to st_index to signal a cancelled build. Chosen to be
    larger than any legitimate list index. }
  RADIX_CANCEL_INDEX = Integer(RADIX16_TABLE_SIZE + FL2_MAXTHREADS + 2);

  { --- radix_mf.c --- }
  MATCH_BUFFER_SHIFT       = 8;
  MATCH_BUFFER_ELBOW_BITS  = 17;
  MATCH_BUFFER_ELBOW       = size_t(1) shl MATCH_BUFFER_ELBOW_BITS;
  { min buffer size at least FL2_SEARCH_DEPTH_MAX + 2 for bounded build }
  MIN_MATCH_BUFFER_SIZE    = 256;
  { max buffer size constrained by 24-bit link values }
  MAX_MATCH_BUFFER_SIZE    = size_t(1) shl 24;

  { --- radix_mf.h --- }
  RMF_MIN_BYTES_PER_THREAD = 1024;

  { --- fast-lzma2.h, the bounds RMF_clampParams uses --- }
  FL2_BLOCK_OVERLAP_MIN = 0;
  FL2_BLOCK_OVERLAP_MAX = 14;
  FL2_BUFFER_RESIZE_MIN = 0;
  FL2_BUFFER_RESIZE_MAX = 4;
  FL2_SEARCH_DEPTH_MIN  = 6;
  FL2_SEARCH_DEPTH_MAX  = 254;

  { radix_engine.h }
  MAX_READ_BEYOND_DEPTH = 2;

type
  PRMF_tableHead = ^RMF_tableHead;
  RMF_tableHead = record
    head: U32;
    count: U32;
  end;

  { Translation of the C union src_data_u, which overlaid a 4-byte char array
    with a U32. A 4-byte cache of upcoming input characters, read once every
    fourth recursion pass and consumed by the next four. A variant record
    gives the same aliasing the union did. }
  Psrc_data_u = ^src_data_u;
  src_data_u = record
    case Integer of
      0: (chars: array[0..3] of Byte);
      1: (u32: U32);
  end;

  PRMF_buildMatch = ^RMF_buildMatch;
  RMF_buildMatch = record
    from: U32;
    src: src_data_u;
    next: U32;      { low 24 bits = link, top 8 bits = match length }
  end;

  PRMF_listTail = ^RMF_listTail;
  RMF_listTail = record
    prev_index: U32;
    list_count: U32;
  end;

  { Structured table entry: four links and four length bytes. }
  PRMF_unit = ^RMF_unit;
  RMF_unit = record
    links: array[0..(1 shl UNIT_BITS) - 1] of U32;
    lengths: array[0..(1 shl UNIT_BITS) - 1] of Byte;
  end;

  PU32Array = ^TU32Array;
  TU32Array = array[0..(MaxInt div SizeOf(U32)) - 1] of U32;

  PRMF_unitArray = ^TRMF_unitArray;
  TRMF_unitArray = array[0..(MaxInt div SizeOf(RMF_unit)) - 1] of RMF_unit;

  PPRMF_builder = ^PRMF_builder;
  PRMF_builder = ^RMF_builder;

  { C ended this struct with `RMF_buildMatch match_buffer[1]` and
    over-allocated it. Unlike the thread pool, the over-allocation here is
    load-bearing for cache behaviour and the engine indexes match_buffer
    heavily, so it is preserved: the record is allocated with
    RMF_builderAllocSize() bytes and match_buffer is indexed past its
    declared bound. Range checking must stay off in this unit and in the
    engine. }
  RMF_builder = record
    max_len: Cardinal;
    table: PU32Array;
    match_buffer_size: size_t;
    match_buffer_limit: size_t;
    tails_8: array[0..RADIX8_TABLE_SIZE - 1] of RMF_listTail;
    stack: array[0..STACK_SIZE - 1] of RMF_tableHead;
    tails_16: array[0..RADIX16_TABLE_SIZE - 1] of RMF_listTail;
    match_buffer: array[0..0] of RMF_buildMatch;
  end;

  PRMF_parameters = ^RMF_parameters;
  RMF_parameters = record
    dictionary_size: size_t;
    match_buffer_resize: Cardinal;
    overlap_fraction: Cardinal;
    divide_and_conquer: Cardinal;
    depth: Cardinal;
  end;

  PFL2_matchTable = ^FL2_matchTable;
  FL2_matchTable = record
    st_index: FL2_atomic;
    end_index: Integer;      { C: long }
    is_struct: Integer;
    alloc_struct: Integer;
    thread_count: Cardinal;
    unreduced_dict_size: size_t;
    progress: size_t;
    params: RMF_parameters;
    builders: PPRMF_builder;
    stack: array[0..RADIX16_TABLE_SIZE - 1] of U32;
    list_heads: array[0..RADIX16_TABLE_SIZE - 1] of RMF_tableHead;
    { Same flexible-array idiom: allocated with table_bytes of storage. }
    table: array[0..0] of U32;
  end;

{ C: OVERLAP_FROM_DICT_SIZE(d, o) -> (((d) >> 4) * (o)) }
function OVERLAP_FROM_DICT_SIZE(d: size_t; o: size_t): size_t; inline;

{ Byte size to allocate for an RMF_builder holding match_buffer_size entries.
  C: sizeof(RMF_builder) + (match_buffer_size - 1) * sizeof(RMF_buildMatch) }
function RMF_builderAllocSize(match_buffer_size: size_t): size_t; inline;

{ Access match_buffer past its declared bound. }
function MatchBuf(builder: PRMF_builder): PRMF_buildMatch; inline;

{ View a match table's table[] as a flat U32 array or as RMF_unit records. }
function TableU32(tbl: PFL2_matchTable): PU32Array; inline;
function TableUnits(tbl: PFL2_matchTable): PRMF_unitArray; inline;

implementation

function OVERLAP_FROM_DICT_SIZE(d: size_t; o: size_t): size_t;
begin
  Result := (d shr 4) * o;
end;

function RMF_builderAllocSize(match_buffer_size: size_t): size_t;
begin
  Result := SizeOf(RMF_builder) +
            (match_buffer_size - 1) * SizeOf(RMF_buildMatch);
end;

function MatchBuf(builder: PRMF_builder): PRMF_buildMatch;
begin
  Result := @builder^.match_buffer[0];
end;

function TableU32(tbl: PFL2_matchTable): PU32Array;
begin
  Result := PU32Array(@tbl^.table[0]);
end;

function TableUnits(tbl: PFL2_matchTable): PRMF_unitArray;
begin
  Result := PRMF_unitArray(@tbl^.table[0]);
end;

end.
