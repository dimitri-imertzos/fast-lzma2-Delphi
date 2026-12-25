unit FLZMA2.RadixCore;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4a of 7 (part ii): Radix match finder core.

  Translated from:
    radix_mf.c  (Conor McCarthy), everything except the five functions that
                dispatch into the engine (RMF_initTable, RMF_buildTable,
                RMF_integrityCheck, RMF_limitLengths,
                RMF_getTableAsOutputBuffer). Those live in FLZMA2.RadixMF,
                which sits above both engine instantiations -- that removes
                the C's cross-translation-unit mutual recursion instead of
                emulating it with implementation-section uses clauses.

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  RMF_recurseListChunk_generic below is where the match finder spends most of
  its time. It is a long function with four near-duplicate inner loops, and
  the duplication is deliberate in the original: each loop is specialised for
  one case (slot 3 needs a fresh 4-byte load, the repeat-detecting variant
  tracks run lengths, the final pass at max_depth skips bookkeeping it will
  never use). Merging them would be slower and would change behaviour, so the
  structure is preserved as-is.

  RANGE CHECKING MUST STAY OFF in this unit: match_buffer is declared with one
  element and indexed to match_buffer_size, mirroring the C flexible-array
  over-allocation.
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
  FLZMA2.Common, FLZMA2.RadixTypes;

{ --- builder table --- }
procedure RMF_freeBuilderTable(builders: PPRMF_builder; size: Cardinal);

{ --- parameters --- }
function  RMF_isStruct(dictionary_size: size_t): Integer;
function  RMF_clampParams(params: RMF_parameters): RMF_parameters;
function  RMF_calBufSize(dictionary_size: size_t; buffer_resize: Cardinal): size_t;
procedure RMF_reduceDict(params: PRMF_parameters; dict_reduce: size_t);

{ --- match table lifecycle --- }
function  RMF_createMatchTable(const p: PRMF_parameters; dict_reduce: size_t;
            thread_count: Cardinal): PFL2_matchTable;
procedure RMF_freeMatchTable(tbl: PFL2_matchTable);
function  RMF_compatibleParameters(tbl: PFL2_matchTable;
            const p: PRMF_parameters; dict_reduce: size_t): Byte;
function  RMF_applyParameters(tbl: PFL2_matchTable; const p: PRMF_parameters;
            dict_reduce: size_t): size_t;
function  RMF_threadCount(tbl: PFL2_matchTable): size_t;
procedure RMF_initProgress(tbl: PFL2_matchTable);
procedure RMF_initListHeads(tbl: PFL2_matchTable);
procedure RMF_cancelBuild(tbl: PFL2_matchTable);
procedure RMF_resetIncompleteBuild(tbl: PFL2_matchTable);
function  RMF_memoryUsage(dict_size: size_t; buffer_resize: Cardinal;
            thread_count: Cardinal): size_t;

{ --- the recursion hot path, called by both engine instantiations --- }
procedure RMF_recurseListChunk(tbl: PRMF_builder; const data_block: PByte;
            block_start: size_t; depth, max_depth, list_count: U32;
            stack_base: size_t);

implementation

{ ---------------------------------------------------------------------------
    Builders
  --------------------------------------------------------------------------- }

procedure RMF_initTailTable(tbl: PRMF_builder);
var
  i: size_t;
begin
  i := 0;
  while i < RADIX8_TABLE_SIZE do
  begin
    tbl^.tails_8[i].prev_index := RADIX_NULL_LINK;
    tbl^.tails_8[i + 1].prev_index := RADIX_NULL_LINK;
    Inc(i, 2);
  end;
  i := 0;
  while i < RADIX16_TABLE_SIZE do
  begin
    tbl^.tails_16[i].prev_index := RADIX_NULL_LINK;
    tbl^.tails_16[i + 1].prev_index := RADIX_NULL_LINK;
    Inc(i, 2);
  end;
end;

function RMF_createBuilder(match_buffer_size: size_t): PRMF_builder;
var
  builder: PRMF_builder;
begin
  match_buffer_size := MIN(match_buffer_size, size_t(MAX_MATCH_BUFFER_SIZE));
  match_buffer_size := MAX(match_buffer_size, size_t(MIN_MATCH_BUFFER_SIZE));

  builder := PRMF_builder(FL2_malloc(RMF_builderAllocSize(match_buffer_size)));
  if builder = nil then
    Exit(nil);

  builder^.match_buffer_size := match_buffer_size;
  builder^.match_buffer_limit := match_buffer_size;

  RMF_initTailTable(builder);

  Result := builder;
end;

procedure RMF_freeBuilderTable(builders: PPRMF_builder; size: Cardinal);
var
  i: Cardinal;
begin
  if builders = nil then
    Exit;

  if size > 0 then
    for i := 0 to size - 1 do
      FL2_free(PPointer(builders)[i]);

  FL2_free(builders);
end;

{ Create one match table builder object per thread.
  max_len : maximum match length supported by the table structure
  size    : number of threads }
function RMF_createBuilderTable(match_table: PU32Array;
  match_buffer_size: size_t; max_len: Cardinal; size: Cardinal): PPRMF_builder;
var
  builders: PPRMF_builder;
  i: Cardinal;
  b: PRMF_builder;
begin
  builders := PPRMF_builder(FL2_malloc(size * SizeOf(Pointer)));
  if builders = nil then
    Exit(nil);

  for i := 0 to size - 1 do
    PPointer(builders)[i] := nil;

  for i := 0 to size - 1 do
  begin
    b := RMF_createBuilder(match_buffer_size);
    PPointer(builders)[i] := b;
    if b = nil then
    begin
      RMF_freeBuilderTable(builders, i);
      Exit(nil);
    end;
    b^.table := match_table;
    b^.max_len := max_len;
  end;
  Result := builders;
end;

{ ---------------------------------------------------------------------------
    Parameters
  --------------------------------------------------------------------------- }

function RMF_isStruct(dictionary_size: size_t): Integer;
begin
  if dictionary_size > (size_t(1) shl RADIX_LINK_BITS) then
    Result := 1
  else
    Result := 0;
end;

{ Make param values fall within the valid range. }
function RMF_clampParams(params: RMF_parameters): RMF_parameters;
begin
  { MEM_64bits() is constant-true on this target, so the 64-bit maximum
    always applies. }
  if params.dictionary_size < DICTIONARY_SIZE_MIN then
    params.dictionary_size := DICTIONARY_SIZE_MIN
  else if params.dictionary_size > DICTIONARY_SIZE_MAX_64 then
    params.dictionary_size := DICTIONARY_SIZE_MAX_64;

  if params.match_buffer_resize > FL2_BUFFER_RESIZE_MAX then
    params.match_buffer_resize := FL2_BUFFER_RESIZE_MAX;

  if params.overlap_fraction > FL2_BLOCK_OVERLAP_MAX then
    params.overlap_fraction := FL2_BLOCK_OVERLAP_MAX;

  if params.depth < FL2_SEARCH_DEPTH_MIN then
    params.depth := FL2_SEARCH_DEPTH_MIN
  else if params.depth > FL2_SEARCH_DEPTH_MAX then
    params.depth := FL2_SEARCH_DEPTH_MAX;

  Result := params;
end;

function RMF_calBufSize(dictionary_size: size_t; buffer_resize: Cardinal): size_t;
var
  buffer_size: size_t;
  extra: size_t;
  n: Cardinal;
begin
  buffer_size := dictionary_size shr MATCH_BUFFER_SHIFT;
  if buffer_size > MATCH_BUFFER_ELBOW then
  begin
    extra := 0;
    n := MATCH_BUFFER_ELBOW_BITS - 1;
    while (size_t(4) shl n) <= buffer_size do
    begin
      extra := extra + (MATCH_BUFFER_ELBOW shr 4);
      Inc(n);
    end;
    if (size_t(3) shl n) <= buffer_size then
      extra := extra + (MATCH_BUFFER_ELBOW shr 5);
    buffer_size := MATCH_BUFFER_ELBOW + extra;
  end;
  if buffer_resize > 2 then
    buffer_size := buffer_size + (buffer_size shr (4 - buffer_resize))
  else if buffer_resize < 2 then
    buffer_size := buffer_size - (buffer_size shr (buffer_resize + 1));
  Result := buffer_size;
end;

{ Set parameters to those specified. Create a builder table if none exists,
  free an existing one if incompatible. Set match_buffer_limit and the max
  supported match length. Returns an error if the dictionary won't fit. }
function RMF_applyParameters_internal(tbl: PFL2_matchTable;
  const params: PRMF_parameters): size_t;
var
  is_struct: Integer;
  dictionary_size: size_t;
  match_buffer_size: size_t;
  max_len: Cardinal;
  i: Cardinal;
begin
  is_struct := RMF_isStruct(params^.dictionary_size);
  dictionary_size := tbl^.params.dictionary_size;

  { The dictionary is allocated with the struct and is immutable. }
  if (params^.dictionary_size > tbl^.params.dictionary_size) or
     ((params^.dictionary_size = tbl^.params.dictionary_size) and
      (is_struct > tbl^.alloc_struct)) then
    Exit(FL2_ERROR(FL2_error_parameter_unsupported));

  match_buffer_size := RMF_calBufSize(tbl^.unreduced_dict_size,
                                      params^.match_buffer_resize);
  tbl^.params := params^;
  tbl^.params.dictionary_size := dictionary_size;
  tbl^.is_struct := is_struct;

  if tbl^.is_struct <> 0 then
    max_len := STRUCTURED_MAX_LENGTH
  else
    max_len := BITPACK_MAX_LENGTH;

  if (tbl^.builders = nil) or
     (match_buffer_size > PRMF_builder(PPointer(tbl^.builders)[0])^.match_buffer_size) then
  begin
    RMF_freeBuilderTable(tbl^.builders, tbl^.thread_count);
    tbl^.builders := RMF_createBuilderTable(TableU32(tbl), match_buffer_size,
                                            max_len, tbl^.thread_count);
    if tbl^.builders = nil then
      Exit(FL2_ERROR(FL2_error_memory_allocation));
  end
  else
  begin
    for i := 0 to tbl^.thread_count - 1 do
    begin
      PRMF_builder(PPointer(tbl^.builders)[i])^.match_buffer_limit := match_buffer_size;
      PRMF_builder(PPointer(tbl^.builders)[i])^.max_len := max_len;
    end;
  end;
  Result := 0;
end;

{ Reduce dictionary and match buffer size if the total input size is known
  and smaller than dictionary_size. }
procedure RMF_reduceDict(params: PRMF_parameters; dict_reduce: size_t);
begin
  if dict_reduce <> 0 then
    params^.dictionary_size := MIN(params^.dictionary_size,
                                   MAX(dict_reduce, DICTIONARY_SIZE_MIN));
end;

procedure RMF_initListHeads(tbl: PFL2_matchTable);
var
  i: size_t;
begin
  i := 0;
  while i < RADIX16_TABLE_SIZE do
  begin
    tbl^.list_heads[i].head := RADIX_NULL_LINK;
    tbl^.list_heads[i].count := 0;
    tbl^.list_heads[i + 1].head := RADIX_NULL_LINK;
    tbl^.list_heads[i + 1].count := 0;
    Inc(i, 2);
  end;
end;

{ Create a match table. Reduce the dict size to input size if possible.
  A thread_count of 0 will be raised to 1. }
function RMF_createMatchTable(const p: PRMF_parameters; dict_reduce: size_t;
  thread_count: Cardinal): PFL2_matchTable;
var
  params: RMF_parameters;
  unreduced_dict_size: size_t;
  is_struct: Integer;
  dictionary_size: size_t;
  table_bytes: size_t;
  tbl: PFL2_matchTable;
begin
  params := RMF_clampParams(p^);
  unreduced_dict_size := params.dictionary_size;
  RMF_reduceDict(@params, dict_reduce);

  is_struct := RMF_isStruct(params.dictionary_size);
  dictionary_size := params.dictionary_size;

  if is_struct <> 0 then
    table_bytes := ((dictionary_size + 3) div 4) * SizeOf(RMF_unit)
  else
    table_bytes := dictionary_size * SizeOf(U32);

  tbl := PFL2_matchTable(FL2_malloc(SizeOf(FL2_matchTable) + table_bytes -
                                    SizeOf(U32)));
  if tbl = nil then
    Exit(nil);

  tbl^.is_struct := is_struct;
  tbl^.alloc_struct := is_struct;
  { C: thread_count + !thread_count -- raises 0 to 1 }
  if thread_count = 0 then
    tbl^.thread_count := 1
  else
    tbl^.thread_count := thread_count;
  tbl^.params := params;
  tbl^.unreduced_dict_size := unreduced_dict_size;
  tbl^.builders := nil;

  RMF_applyParameters_internal(tbl, @params);

  RMF_initListHeads(tbl);

  RMF_initProgress(tbl);

  Result := tbl;
end;

procedure RMF_freeMatchTable(tbl: PFL2_matchTable);
begin
  if tbl = nil then
    Exit;
  RMF_freeBuilderTable(tbl^.builders, tbl^.thread_count);
  FL2_free(tbl);
end;

function RMF_compatibleParameters(tbl: PFL2_matchTable;
  const p: PRMF_parameters; dict_reduce: size_t): Byte;
var
  params: RMF_parameters;
begin
  params := RMF_clampParams(p^);
  RMF_reduceDict(@params, dict_reduce);
  if (tbl^.params.dictionary_size > params.dictionary_size) or
     ((tbl^.params.dictionary_size = params.dictionary_size) and
      (tbl^.alloc_struct >= RMF_isStruct(params.dictionary_size))) then
    Result := 1
  else
    Result := 0;
end;

function RMF_applyParameters(tbl: PFL2_matchTable; const p: PRMF_parameters;
  dict_reduce: size_t): size_t;
var
  params: RMF_parameters;
begin
  params := RMF_clampParams(p^);
  RMF_reduceDict(@params, dict_reduce);
  Result := RMF_applyParameters_internal(tbl, @params);
end;

function RMF_threadCount(tbl: PFL2_matchTable): size_t;
begin
  Result := tbl^.thread_count;
end;

procedure RMF_initProgress(tbl: PFL2_matchTable);
begin
  if tbl <> nil then
    tbl^.progress := 0;
end;

procedure RMF_cancelBuild(tbl: PFL2_matchTable);
begin
  if tbl <> nil then
    FL2_atomic_add(tbl^.st_index, RADIX_CANCEL_INDEX - ATOMIC_INITIAL_VALUE);
end;

procedure RMF_resetIncompleteBuild(tbl: PFL2_matchTable);
begin
  RMF_initListHeads(tbl);
end;

function RMF_memoryUsage(dict_size: size_t; buffer_resize: Cardinal;
  thread_count: Cardinal): size_t;
var
  size: size_t;
  buf_size: size_t;
begin
  size := size_t(4 + RMF_isStruct(dict_size)) * dict_size;
  buf_size := RMF_calBufSize(dict_size, buffer_resize);
  size := size + ((buf_size - 1) * SizeOf(RMF_buildMatch) +
                  SizeOf(RMF_builder)) * thread_count;
  Result := size;
end;

{ ---------------------------------------------------------------------------
    Repeat handling and brute force

    Note: radix_engine.h also defines a static RMF_handleRepeat with a
    different signature. They were separate translation units in C; here the
    buffered one keeps a distinct name.
  --------------------------------------------------------------------------- }

procedure RMF_handleRepeatBuffered(match_buffer: PRMF_buildMatch;
  const data_block: PByte; next: size_t; count: U32; rpt_len: U32;
  depth: U32; max_len: U32);
var
  pos: size_t;
  length: U32;
  data, data_2: PByte;
  next_i: size_t;
begin
  pos := next;
  length := depth + rpt_len;

  data := data_block + match_buffer[pos].from;
  data_2 := data - rpt_len;

  while (data[length] = data_2[length]) and (length < max_len) do
    Inc(length);

  while (length <= max_len) and (count <> 0) do
  begin
    next_i := match_buffer[pos].next and $FFFFFF;
    match_buffer[pos].next := U32(next_i) or (length shl 24);
    length := length + rpt_len;
    pos := next_i;
    Dec(count);
  end;
  while count <> 0 do
  begin
    next_i := match_buffer[pos].next and $FFFFFF;
    match_buffer[pos].next := U32(next_i) or (max_len shl 24);
    pos := next_i;
    Dec(count);
  end;
end;

type
  BruteForceMatch = record
    pos: size_t;
    data_src: PByte;
    src: src_data_u;
  end;

procedure RMF_bruteForceBuffered(tbl: PRMF_builder; const data_block: PByte;
  block_start: size_t; pos: size_t; list_count: size_t; slot: size_t;
  depth: size_t; max_depth: size_t);
var
  buffer: array[0..MAX_BRUTE_FORCE_LIST_SIZE] of BruteForceMatch;
  data_src: PByte;
  limit: size_t;
  start: PByte;
  i, j: size_t;
  longest, longest_index, len_test: size_t;
  data, data_2: PByte;
  mb: PRMF_buildMatch;
begin
  mb := MatchBuf(tbl);
  data_src := data_block + depth;
  limit := max_depth - depth;
  start := data_src + block_start;

  { Load all locations from the match buffer }
  i := 0;
  while True do
  begin
    buffer[i].pos := pos;
    buffer[i].data_src := data_src + mb[pos].from;
    buffer[i].src.u32 := mb[pos].src.u32;

    Inc(i);
    if i >= list_count then
      Break;

    pos := mb[pos].next and $FFFFFF;
  end;

  i := 0;
  repeat
    longest := 0;
    j := i + 1;
    longest_index := j;
    data := buffer[i].data_src;
    repeat
      { Begin with the remaining chars pulled from the match buffer }
      len_test := slot;
      while (len_test < 4) and
            (buffer[i].src.chars[len_test] = buffer[j].src.chars[len_test]) and
            (len_test - slot < limit) do
        Inc(len_test);

      len_test := len_test - slot;
      if len_test <> 0 then
      begin
        { Complete the match length count in the raw input buffer }
        data_2 := buffer[j].data_src;
        while (data[len_test] = data_2[len_test]) and (len_test < limit) do
          Inc(len_test);
      end;
      if len_test > longest then
      begin
        longest_index := j;
        longest := len_test;
        if len_test >= limit then
          Break;
      end;
      Inc(j);
    until j >= list_count;

    if longest > 0 then
    begin
      { If the existing match was extended, store the new link and length
        info in the match buffer }
      pos := buffer[i].pos;
      mb[pos].next := U32(buffer[longest_index].pos or
                          ((depth + longest) shl 24));
    end;
    Inc(i);
  until not ((i < list_count - 1) and
             (NativeUInt(buffer[i].data_src) >= NativeUInt(start)));
end;

{ ---------------------------------------------------------------------------
    RMF_recurseListChunk_generic

    Lengthen and divide buffered chains into smaller chains, save them on a
    stack and process in turn. The match finder spends most of its time here.
  --------------------------------------------------------------------------- }

procedure RMF_recurseListChunk_generic(tbl: PRMF_builder;
  const data_block: PByte; block_start: size_t; depth: U32; max_depth: U32;
  list_count: U32; stack_base: size_t);
var
  base_depth: U32;
  st_index: size_t;
  pos: size_t;
  radix_8: size_t;
  prev: U32;
  j: size_t;
  link: size_t;
  slot: size_t;
  test: U32;
  data_src: PByte;
  prev_st_index: size_t;
  next_index: size_t;
  next_link: size_t;
  rpt: S32;
  rpt_head_next: size_t;
  rpt_dist: U32;
  rpt_depth: U32;
  dist: U32;
  mb: PRMF_buildMatch;
begin
  mb := MatchBuf(tbl);
  base_depth := depth;
  st_index := stack_base;
  pos := 0;
  Inc(depth);
  { The last element is done separately and won't be copied back at the end }
  Dec(list_count);

  repeat
    radix_8 := mb[pos].src.chars[0];
    { Seen this char before? }
    prev := tbl^.tails_8[radix_8].prev_index;
    tbl^.tails_8[radix_8].prev_index := U32(pos);
    if prev <> RADIX_NULL_LINK then
    begin
      Inc(tbl^.tails_8[radix_8].list_count);
      { Link the previous occurrence to this one and record the new length }
      mb[prev].next := U32(pos) or (depth shl 24);
    end
    else
    begin
      tbl^.tails_8[radix_8].list_count := 1;
      { Add the new sub list to the stack }
      tbl^.stack[st_index].head := U32(pos);
      { This will be converted to a count at the end }
      tbl^.stack[st_index].count := U32(radix_8);
      Inc(st_index);
    end;
    Inc(pos);
  until pos >= list_count;

  { Do the last element }
  radix_8 := mb[pos].src.chars[0];
  { Nothing to do if there was no previous }
  prev := tbl^.tails_8[radix_8].prev_index;
  if prev <> RADIX_NULL_LINK then
  begin
    Inc(tbl^.tails_8[radix_8].list_count);
    mb[prev].next := U32(pos) or (depth shl 24);
  end;

  { Convert radix values on the stack to counts and reset any used tail slots }
  j := stack_base;
  while j < st_index do
  begin
    tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
    tbl^.stack[j].count := U32(tbl^.tails_8[tbl^.stack[j].count].list_count);
    Inc(j);
  end;

  while st_index > stack_base do
  begin
    { Pop an item off the stack }
    Dec(st_index);
    list_count := tbl^.stack[st_index].count;
    if list_count < 2 then
      { Nothing to match with }
      Continue;

    pos := tbl^.stack[st_index].head;
    link := mb[pos].from;
    if link < block_start then
      { Chain starts in the overlap region which is already encoded }
      Continue;

    { Check stack space. The first comparison is unnecessary but it's a
      constant so should be faster. }
    if (st_index > STACK_SIZE - RADIX8_TABLE_SIZE) and
       (st_index > STACK_SIZE - list_count) then
      { Stack may not be able to fit all possible new items. Very rare. }
      Continue;

    depth := mb[pos].next shr 24;
    { Index into the 4-byte pre-loaded input char cache }
    slot := (depth - base_depth) and 3;

    if list_count <= MAX_BRUTE_FORCE_LIST_SIZE then
    begin
      { Quicker to use brute force: each string compared with all previous }
      RMF_bruteForceBuffered(tbl, data_block, block_start, pos, list_count,
                             slot, depth, max_depth);
      Continue;
    end;

    { Check for repeats at depth 4,8,16,32 etc unless depth is near max_depth }
    if (max_depth <> 6) and ((depth and 3) = 0) and
       ((depth and (depth - 1)) = 0) and
       (max_depth >= depth + (depth shr 1)) then
      test := 1
    else
      test := 0;

    Inc(depth);
    { Create an offset data buffer pointer for reading the next bytes }
    data_src := data_block + depth;

    { Last pass is done separately }
    if (test = 0) and (depth < max_depth) then
    begin
      prev_st_index := st_index;
      { Last element done separately }
      Dec(list_count);

      if (slot = 3) and (max_depth <> 6) then
      begin
        { slot 3 means the char cache is exhausted and must be reloaded }
        repeat
          radix_8 := mb[pos].src.chars[3];
          next_index := mb[pos].next and BUFFER_LINK_MASK;
          { Pre-load the next link and data bytes. On some hardware execution
            can continue ahead while the data is retrieved, if no operations
            except move are done on the data. }
          mb[pos].src.u32 := MEM_read32(data_src + link);
          next_link := mb[next_index].from;
          prev := tbl^.tails_8[radix_8].prev_index;
          tbl^.tails_8[radix_8].prev_index := U32(pos);
          if prev <> RADIX_NULL_LINK then
          begin
            { This char occurred before in the chain; link the previous
              (> pos) occurrence with this one }
            Inc(tbl^.tails_8[radix_8].list_count);
            mb[prev].next := U32(pos) or (depth shl 24);
          end
          else
          begin
            { First occurrence in the chain }
            tbl^.tails_8[radix_8].list_count := 1;
            tbl^.stack[st_index].head := U32(pos);
            { Save the char as a reference to load the count at the end }
            tbl^.stack[st_index].count := U32(radix_8);
            Inc(st_index);
          end;
          pos := next_index;
          link := next_link;
          Dec(list_count);
        until list_count = 0;
      end
      else
      begin
        repeat
          radix_8 := mb[pos].src.chars[slot];
          next_index := mb[pos].next and BUFFER_LINK_MASK;
          { Pre-load the next link to avoid waiting for RAM access }
          next_link := mb[next_index].from;
          prev := tbl^.tails_8[radix_8].prev_index;
          tbl^.tails_8[radix_8].prev_index := U32(pos);
          if prev <> RADIX_NULL_LINK then
          begin
            Inc(tbl^.tails_8[radix_8].list_count);
            mb[prev].next := U32(pos) or (depth shl 24);
          end
          else
          begin
            tbl^.tails_8[radix_8].list_count := 1;
            tbl^.stack[st_index].head := U32(pos);
            tbl^.stack[st_index].count := U32(radix_8);
            Inc(st_index);
          end;
          pos := next_index;
          link := next_link;
          Dec(list_count);
        until list_count = 0;
      end;

      radix_8 := mb[pos].src.chars[slot];
      prev := tbl^.tails_8[radix_8].prev_index;
      if prev <> RADIX_NULL_LINK then
      begin
        if slot = 3 then
          mb[pos].src.u32 := MEM_read32(data_src + link);

        Inc(tbl^.tails_8[radix_8].list_count);
        mb[prev].next := U32(pos) or (depth shl 24);
      end;
      j := prev_st_index;
      while j < st_index do
      begin
        tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
        tbl^.stack[j].count := U32(tbl^.tails_8[tbl^.stack[j].count].list_count);
        Inc(j);
      end;
    end
    else if test <> 0 then
    begin
      rpt := -1;
      rpt_head_next := 0;   { C left this uninitialised; only read when rpt > 0 }
      rpt_dist := 0;
      prev_st_index := st_index;
      rpt_depth := depth - 1;
      { Last element done separately }
      Dec(list_count);
      repeat
        radix_8 := mb[pos].src.chars[slot];
        next_index := mb[pos].next and BUFFER_LINK_MASK;
        next_link := mb[next_index].from;
        if (link - next_link) > rpt_depth then
        begin
          if rpt > 0 then
            RMF_handleRepeatBuffered(mb, data_block, rpt_head_next, rpt,
                                     rpt_dist, rpt_depth, tbl^.max_len);

          rpt := -1;
          prev := tbl^.tails_8[radix_8].prev_index;
          tbl^.tails_8[radix_8].prev_index := U32(pos);
          if prev <> RADIX_NULL_LINK then
          begin
            Inc(tbl^.tails_8[radix_8].list_count);
            mb[prev].next := U32(pos) or (depth shl 24);
          end
          else
          begin
            tbl^.tails_8[radix_8].list_count := 1;
            tbl^.stack[st_index].head := U32(pos);
            tbl^.stack[st_index].count := U32(radix_8);
            Inc(st_index);
          end;
          pos := next_index;
          link := next_link;
        end
        else
        begin
          dist := U32(link - next_link);
          if (rpt < 0) or (dist <> rpt_dist) then
          begin
            if rpt > 0 then
              RMF_handleRepeatBuffered(mb, data_block, rpt_head_next, rpt,
                                       rpt_dist, rpt_depth, tbl^.max_len);

            rpt := 0;
            rpt_head_next := next_index;
            rpt_dist := dist;
            prev := tbl^.tails_8[radix_8].prev_index;
            tbl^.tails_8[radix_8].prev_index := U32(pos);
            if prev <> RADIX_NULL_LINK then
            begin
              Inc(tbl^.tails_8[radix_8].list_count);
              mb[prev].next := U32(pos) or (depth shl 24);
            end
            else
            begin
              tbl^.tails_8[radix_8].list_count := 1;
              tbl^.stack[st_index].head := U32(pos);
              tbl^.stack[st_index].count := U32(radix_8);
              Inc(st_index);
            end;
          end
          else
            Inc(rpt);

          pos := next_index;
          link := next_link;
        end;
        Dec(list_count);
      until list_count = 0;

      if rpt > 0 then
        RMF_handleRepeatBuffered(mb, data_block, rpt_head_next, rpt, rpt_dist,
                                 rpt_depth, tbl^.max_len);

      radix_8 := mb[pos].src.chars[slot];
      prev := tbl^.tails_8[radix_8].prev_index;
      if prev <> RADIX_NULL_LINK then
      begin
        if slot = 3 then
          mb[pos].src.u32 := MEM_read32(data_src + link);
        Inc(tbl^.tails_8[radix_8].list_count);
        mb[prev].next := U32(pos) or (depth shl 24);
      end;
      j := prev_st_index;
      while j < st_index do
      begin
        tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
        tbl^.stack[j].count := U32(tbl^.tails_8[tbl^.stack[j].count].list_count);
        Inc(j);
      end;
    end
    else
    begin
      prev_st_index := st_index;
      { The last pass at max_depth }
      repeat
        radix_8 := mb[pos].src.chars[slot];
        next_index := mb[pos].next and BUFFER_LINK_MASK;
        { Pre-load the next link. The last element in match_buffer is
          circular so this is never an access violation. }
        next_link := mb[next_index].from;
        prev := tbl^.tails_8[radix_8].prev_index;
        tbl^.tails_8[radix_8].prev_index := U32(pos);
        if prev <> RADIX_NULL_LINK then
          mb[prev].next := U32(pos) or (depth shl 24)
        else
        begin
          tbl^.stack[st_index].count := U32(radix_8);
          Inc(st_index);
        end;
        pos := next_index;
        link := next_link;
        Dec(list_count);
      until list_count = 0;

      j := prev_st_index;
      while j < st_index do
      begin
        tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
        Inc(j);
      end;
      st_index := prev_st_index;
    end;
  end;
end;

procedure RMF_recurseListChunk(tbl: PRMF_builder; const data_block: PByte;
  block_start: size_t; depth, max_depth, list_count: U32; stack_base: size_t);
begin
  if list_count < 2 then
    Exit;
  { The C used FORCE_INLINE_TEMPLATE to get two specialisations of
    RMF_recurseListChunk_generic, one with max_depth constant-folded to 6.
    Pascal has no equivalent, so the same argument is passed at run time;
    behaviour is identical, only the constant folding is lost. }
  if list_count <= MAX_BRUTE_FORCE_LIST_SIZE then
    RMF_bruteForceBuffered(tbl, data_block, block_start, 0, list_count, 0,
                           depth, max_depth)
  else if max_depth > 6 then
    RMF_recurseListChunk_generic(tbl, data_block, block_start, depth,
                                 max_depth, list_count, stack_base)
  else
    RMF_recurseListChunk_generic(tbl, data_block, block_start, depth, 6,
                                 list_count, stack_base);
end;

end.
