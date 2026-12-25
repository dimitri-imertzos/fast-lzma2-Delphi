{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 4b of 7 (part i): Radix match finder engine.

  Translated from radix_engine.h (Conor McCarthy), dual-licensed BSD-style /
  GPLv2. This translation carries the same licensing.

  ---------------------------------------------------------------------------
  THIS IS AN INCLUDE FILE, NOT A UNIT.

  In C, radix_engine.h is a template: radix_bitpack.c and radix_struct.c each
  define a set of table-accessor macros and then #include it, producing two
  specialised copies of the whole engine. That is reproduced here literally --
  FLZMA2.RadixBitpack.pas and FLZMA2.RadixStruct.pas each define inline
  accessor functions and then include this file. Same structure, same two
  specialisations, same inlining.

  Each including unit must provide, before the include:
    RADIX_MAX_LENGTH               constant
    RMF_BITPACK                    conditional, defined only by the bitpack unit
    InitMatchLink, GetMatchLink, GetInitialMatchLink, GetMatchLength,
    SetMatchLink, SetMatchLength, SetMatchLinkAndLength, SetNull, IsNull

  Note the accessors are NOT interchangeable between the two formats, and the
  difference is easy to miss: in the packed table a single U32 holds both link
  and length, so SetMatchLink and SetMatchLength each rewrite the whole word
  (link included). In the structured table they touch separate fields, so
  SetMatchLength writes only the length byte and leaves the link alone. The C
  macros encode exactly this, and RMF_recurseLists16 depends on it.
  ---------------------------------------------------------------------------
*}

{ If a repeating byte is found, fill that section of the table with matches of
  distance 1 }
function RMF_handleRepeat(tbl: PRMF_builder; const data_block: PByte;
  start: size_t; i: NativeInt; depth: U32): size_t;
var
  last_2: NativeInt;
  u: U32;
  rpt_index: NativeInt;
  len: U32;
  tab: PU32Array;
begin
  tab := tbl^.table;
  { Normally the last 2 bytes, but may be 4 if depth == 4 }
  last_2 := i + MAX_REPEAT div 2 - 1;

  { Find the start }
  i := i + ((4 - (i and 3)) and 3);
  u := PU32(data_block + i)^;
  while (i <> 0) and (PU32(data_block + i - 4)^ = u) do
    Dec(i, 4);
  while (i <> 0) and (data_block[i - 1] = Byte(u)) do
    Dec(i);

  rpt_index := i;
  { No point if it's in the overlap region }
  if last_2 >= NativeInt(start) then
  begin
    len := depth;
    { Set matches at distance 1 and available length }
    i := last_2;
    while (i > rpt_index) and (len <= RADIX_MAX_LENGTH) do
    begin
      SetMatchLinkAndLength(tab, i, U32(i - 1), len);
      Inc(len);
      Dec(i);
    end;
    { Set matches at distance 1 and max length }
    while i > rpt_index do
    begin
      SetMatchLinkAndLength(tab, i, U32(i - 1), RADIX_MAX_LENGTH);
      Dec(i);
    end;
  end;
  Result := size_t(rpt_index);
end;

{ If a 2-byte repeat is found, fill that section of the table with matches of
  distance 2 }
function RMF_handleRepeat2(tbl: PRMF_builder; const data_block: PByte;
  start: size_t; i: NativeInt; depth: U32): size_t;
var
  last_2: NativeInt;
  realign: NativeInt;
  u: U32;
  rpt_index: NativeInt;
  len: U32;
  tab: PU32Array;
begin
  tab := tbl^.table;
  { Normally the last 2 bytes, but may be 4 if depth == 4 }
  last_2 := i + MAX_REPEAT * 2 - 4;

  { Find the start }
  realign := i and 1;
  i := i + ((4 - (i and 3)) and 3);
  u := PU32(data_block + i)^;
  while (i <> 0) and (PU32(data_block + i - 4)^ = u) do
    Dec(i, 4);
  while (i <> 0) and (data_block[i - 1] = data_block[i + 1]) do
    Dec(i);
  i := i + ((i and 1) xor realign);

  rpt_index := i;
  { No point if it's in the overlap region }
  if i >= NativeInt(start) then
  begin
    { C: depth + (data_block[last_2 + depth] == data_block[last_2])
      -- the comparison contributes 1 or 0. }
    len := depth;
    if data_block[last_2 + NativeInt(depth)] = data_block[last_2] then
      Inc(len);

    { Set matches at distance 2 and available length }
    i := last_2;
    while (i > rpt_index) and (len <= RADIX_MAX_LENGTH) do
    begin
      SetMatchLinkAndLength(tab, i, U32(i - 2), len);
      Inc(len, 2);
      Dec(i, 2);
    end;
    { Set matches at distance 2 and max length }
    while i > rpt_index do
    begin
      SetMatchLinkAndLength(tab, i, U32(i - 2), RADIX_MAX_LENGTH);
      Dec(i, 2);
    end;
  end;
  Result := size_t(rpt_index);
end;

{ Build the initial 2-byte radix lists over the whole block. }
procedure RMF_Init(tbl: PFL2_matchTable; const data: Pointer; &end: size_t);
var
  data_block: PByte;
  st_index: size_t;
  radix_16: size_t;
  next_radix: size_t;
  i: NativeInt;
  block_size: NativeInt;
  prev: U32;
  tab: PU32Array;
begin
  tab := TableU32(tbl);

  if &end <= 2 then
  begin
    i := 0;
    while size_t(i) < &end do
    begin
      SetNull(tab, size_t(i));
      Inc(i);
    end;
    tbl^.end_index := 0;
    Exit;
  end;

  SetNull(tab, 0);

  data_block := PByte(data);
  st_index := 0;
  { Initial 2-byte radix value }
  radix_16 := (size_t(data_block[0]) shl 8) or data_block[1];
  tbl^.stack[st_index] := U32(radix_16);
  Inc(st_index);
  tbl^.list_heads[radix_16].head := 0;
  tbl^.list_heads[radix_16].count := 1;

  radix_16 := (size_t(Byte(radix_16)) shl 8) or data_block[2];

  i := 1;
  block_size := NativeInt(&end) - 2;
  while i < block_size do
  begin
    { Pre-load the next value for a speed increase on some hardware:
      execution can continue while the memory read is pending. }
    next_radix := (size_t(Byte(radix_16)) shl 8) or data_block[i + 2];

    prev := tbl^.list_heads[radix_16].head;
    if prev <> RADIX_NULL_LINK then
    begin
      { Link this position to the previous occurrence }
      InitMatchLink(tab, size_t(i), prev);
      { Set the previous to this position }
      tbl^.list_heads[radix_16].head := U32(i);
      Inc(tbl^.list_heads[radix_16].count);
      radix_16 := next_radix;
    end
    else
    begin
      SetNull(tab, size_t(i));
      tbl^.list_heads[radix_16].head := U32(i);
      tbl^.list_heads[radix_16].count := 1;
      tbl^.stack[st_index] := U32(radix_16);
      Inc(st_index);
      radix_16 := next_radix;
    end;
    Inc(i);
  end;

  { Handle the last value }
  if tbl^.list_heads[radix_16].head <> RADIX_NULL_LINK then
    SetMatchLinkAndLength(tab, size_t(block_size),
                          tbl^.list_heads[radix_16].head, 2)
  else
    SetNull(tab, size_t(block_size));

  { Never a match at the last byte }
  SetNull(tab, &end - 1);

  tbl^.end_index := Integer(st_index);
end;

{ Copy the list into a buffer and recurse it there. This decreases cache
  misses and allows data characters to be loaded every fourth pass and stored
  for use in the next 4 passes. }
procedure RMF_recurseListsBuffered(tbl: PRMF_builder; const data_block: PByte;
  block_start: size_t; link: size_t; depth: U32; max_depth: U32;
  orig_list_count: U32; stack_base: size_t);
var
  data_src: PByte;
  start: size_t;
  list_count: U32;
  count: size_t;
  prev_link: size_t;
  rpt: size_t;
  rpt_tail: size_t;
  next_link: size_t;
  dist: size_t;
  overlap: U32;
  pos: size_t;
  from: size_t;
  length: U32;
  next: size_t;
  dest, src: size_t;
  mb: PRMF_buildMatch;
  tab: PU32Array;
begin
  if (orig_list_count < 2) or (tbl^.match_buffer_limit < 2) then
    Exit;

  mb := MatchBuf(tbl);
  tab := tbl^.table;

  { Create an offset data buffer pointer for reading the next bytes }
  data_src := data_block + depth;
  start := 0;

  repeat
    list_count := U32(start + orig_list_count);
    if list_count > tbl^.match_buffer_limit then
      list_count := U32(tbl^.match_buffer_limit);

    count := start;
    { C: (size_t)-1. Written as High(size_t) rather than 0-1 because Delphi
      folds the subtraction at compile time and rejects the negative result
      even with overflow checks off. Same value, no arithmetic. }
    prev_link := High(size_t);    { so the first dist is huge }
    rpt := 0;
    rpt_tail := link;
    while count < list_count do
    begin
      { Pre-load next link }
      next_link := GetMatchLink(tab, link);
      dist := prev_link - link;
      if dist > 2 then
      begin
        { Get 4 data characters for later. Doesn't block on a cache miss. }
        mb[count].src.u32 := MEM_read32(data_src + link);
        { Record the actual location of this suffix }
        mb[count].from := U32(link);
        { Initialize the next link }
        mb[count].next := U32(count + 1) or (depth shl 24);
        rpt := 0;
        prev_link := link;
        rpt_tail := link;
        link := next_link;
      end
      else
      begin
        rpt := rpt + (3 - dist);
        { Do the usual if the repeat is too short }
        if rpt < MAX_REPEAT - 2 then
        begin
          mb[count].src.u32 := MEM_read32(data_src + link);
          mb[count].from := U32(link);
          mb[count].next := U32(count + 1) or (depth shl 24);
          prev_link := link;
          link := next_link;
        end
        else
        begin
          { Eliminate the repeat from the linked list to save time }
          if dist = 1 then
          begin
            link := RMF_handleRepeat(tbl, data_block, block_start,
                                     NativeInt(link), depth);
            count := count - (MAX_REPEAT div 2);
            orig_list_count := orig_list_count - U32(rpt_tail - link);
          end
          else
          begin
            link := RMF_handleRepeat2(tbl, data_block, block_start,
                                      NativeInt(link), depth);
            count := count - (MAX_REPEAT - 1);
            orig_list_count := orig_list_count - (U32(rpt_tail - link) shr 1);
          end;
          rpt := 0;
          list_count := U32(start + orig_list_count);
          if list_count > tbl^.match_buffer_limit then
            list_count := U32(tbl^.match_buffer_limit);
        end;
      end;
      Inc(count);
    end;

    count := list_count;
    { Make the last element circular so pre-loading doesn't read past the end }
    mb[count - 1].next := U32(count - 1) or (depth shl 24);

    overlap := 0;
    if list_count < U32(start + orig_list_count) then
    begin
      overlap := list_count shr MATCH_BUFFER_OVERLAP;
      { C: overlap += !overlap; -- bump 0 to 1 }
      if overlap = 0 then
        overlap := 1;
    end;

    RMF_recurseListChunk(tbl, data_block, block_start, depth, max_depth,
                         list_count, stack_base);

    orig_list_count := orig_list_count - U32(list_count - start);

    { Copy everything back, except the last link which never changes, and any
      extra overlap }
    if overlap = 0 then
      count := count - 1
    else
      count := count - overlap;

{$IFDEF RMF_BITPACK}
    { The packed table caps lengths at 63, so when max_depth exceeds that the
      stored length must be clamped. The structured table has no such limit
      and the C omitted this loop entirely for it. }
    if max_depth > RADIX_MAX_LENGTH then
    begin
      pos := 0;
      while pos < count do
      begin
        from := mb[pos].from;
        if from < block_start then
          Exit;
        length := mb[pos].next shr 24;
        if length > RADIX_MAX_LENGTH then
          length := RADIX_MAX_LENGTH;
        next := mb[pos].next and BUFFER_LINK_MASK;
        SetMatchLinkAndLength(tab, from, mb[next].from, length);
        Inc(pos);
      end;
    end
    else
{$ENDIF}
    begin
      pos := 0;
      while pos < count do
      begin
        from := mb[pos].from;
        if from < block_start then
          Exit;
        length := mb[pos].next shr 24;
        next := mb[pos].next and BUFFER_LINK_MASK;
        SetMatchLinkAndLength(tab, from, mb[next].from, length);
        Inc(pos);
      end;
    end;

    start := 0;
    if overlap <> 0 then
    begin
      dest := 0;
      src := list_count - overlap;
      while src < list_count do
      begin
        mb[dest].from := mb[src].from;
        mb[dest].src.u32 := MEM_read32(data_src + mb[src].from);
        mb[dest].next := U32(dest + 1) or (depth shl 24);
        Inc(dest);
        Inc(src);
      end;
      start := dest;
    end;
  until orig_list_count = 0;
end;

{ Parse the list with an upper bound check on data reads. Stop at the point
  where bound checks are not required. Buffering is used so that parsing can
  continue below the bound to find a few matches without altering the main
  table. }
procedure RMF_recurseListsBound(tbl: PRMF_builder; const data_block: PByte;
  block_size: NativeInt; list_head: PRMF_tableHead; max_depth: U32);
var
  list_count: U32;
  link: NativeInt;
  bounded_size: NativeInt;
  bounded_start: NativeInt;
  count: size_t;
  extra_count: size_t;
  next_link: NativeInt;
  limit: NativeInt;
  data_src: PByte;
  depth: U32;
  pos: size_t;
  st_index: size_t;
  radix_8: size_t;
  prev: U32;
  j: size_t;
  prev_st_index: size_t;
  from: NativeInt;
  length: U32;
  next: size_t;
  mb: PRMF_buildMatch;
  tab: PU32Array;
begin
  list_count := list_head^.count;
  if list_count < 2 then
    Exit;

  mb := MatchBuf(tbl);
  tab := tbl^.table;

  link := NativeInt(list_head^.head);
  bounded_size := NativeInt(max_depth) + MAX_READ_BEYOND_DEPTH;
  bounded_start := block_size - MIN(block_size, bounded_size);
  count := 0;
  extra_count := (max_depth shr 4) + 4;

  list_count := MIN(U32(bounded_size), list_count);
  list_count := MIN(list_count, U32(tbl^.match_buffer_size));
  while (count < list_count) and (extra_count <> 0) do
  begin
    next_link := NativeInt(GetMatchLink(tab, size_t(link)));
    if link >= bounded_start then
    begin
      Dec(list_head^.count);
      if next_link < bounded_start then
        list_head^.head := U32(next_link);
    end
    else
      Dec(extra_count);

    { Record the actual location of this suffix }
    mb[count].from := U32(link);
    { Initialize the next link }
    mb[count].next := U32(count + 1) or (U32(2) shl 24);
    link := next_link;
    Inc(count);
  end;

  list_count := U32(count);
  limit := block_size - 2;
  { Create an offset data buffer pointer for reading the next bytes }
  data_src := data_block + 2;
  depth := 3;
  pos := 0;
  st_index := 0;

  repeat
    link := NativeInt(mb[pos].from);
    if link < limit then
    begin
      radix_8 := data_src[link];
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
    end;
    Inc(pos);
  until pos >= list_count;

  { Convert radix values on the stack to counts and reset any used tail slots }
  j := 0;
  while j < st_index do
  begin
    tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
    tbl^.stack[j].count := tbl^.tails_8[tbl^.stack[j].count].list_count;
    Inc(j);
  end;

  while st_index > 0 do
  begin
    { Pop an item off the stack }
    Dec(st_index);
    list_count := tbl^.stack[st_index].count;
    if list_count < 2 then   { Nothing to match with }
      Continue;

    pos := tbl^.stack[st_index].head;
    depth := mb[pos].next shr 24;
    if depth >= max_depth then
      Continue;
    link := NativeInt(mb[pos].from);
    if link < bounded_start then
      { Chain starts before the bounded region }
      Continue;

    data_src := data_block + depth;
    limit := block_size - NativeInt(depth);
    Inc(depth);
    prev_st_index := st_index;
    repeat
      link := NativeInt(mb[pos].from);
      if link < limit then
      begin
        radix_8 := data_src[link];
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
      end;
      pos := mb[pos].next and BUFFER_LINK_MASK;
      Dec(list_count);
    until list_count = 0;

    j := prev_st_index;
    while j < st_index do
    begin
      tbl^.tails_8[tbl^.stack[j].count].prev_index := RADIX_NULL_LINK;
      tbl^.stack[j].count := tbl^.tails_8[tbl^.stack[j].count].list_count;
      Inc(j);
    end;
  end;

  { Copy everything back above the bound }
  Dec(count);
  pos := 0;
  while pos < count do
  begin
    from := NativeInt(mb[pos].from);
    if from < bounded_start then
      Break;

    length := mb[pos].next shr 24;
    length := MIN(length, U32(block_size - from));
    length := MIN(length, U32(RADIX_MAX_LENGTH));

    next := mb[pos].next and BUFFER_LINK_MASK;
    SetMatchLinkAndLength(tab, size_t(from), mb[next].from, length);
    Inc(pos);
  end;
end;

{ Compare each string with all others to find the best match }
procedure RMF_bruteForce(tbl: PRMF_builder; const data_block: PByte;
  block_start: size_t; link: size_t; list_count: size_t; depth: U32;
  max_depth: U32);
var
  data_src: PByte;
  buffer: array[0..MAX_BRUTE_FORCE_LIST_SIZE] of size_t;
  limit: size_t;
  i, j: size_t;
  longest, longest_index, len_test: size_t;
  data, data_2: PByte;
  tab: PU32Array;
begin
  tab := tbl^.table;
  data_src := data_block + depth;
  limit := max_depth - depth;

  buffer[0] := link;
  { Pre-load all locations }
  i := 1;
  repeat
    link := GetMatchLink(tab, link);
    buffer[i] := link;
    Inc(i);
  until i >= list_count;

  i := 0;
  repeat
    longest := 0;
    j := i + 1;
    longest_index := j;
    data := data_src + buffer[i];
    repeat
      data_2 := data_src + buffer[j];
      len_test := 0;
      while (data[len_test] = data_2[len_test]) and (len_test < limit) do
        Inc(len_test);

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
      SetMatchLinkAndLength(tab, buffer[i], U32(buffer[longest_index]),
                            depth + U32(longest));

    Inc(i);
    { Test with block_start to avoid wasting time matching strings in the
      overlap region with each other }
  until not ((i < list_count - 1) and (buffer[i] >= block_start));
end;

{ Match strings at depth 2 using a 16-bit radix to lengthen to depth 4 }
procedure RMF_recurseLists16(tbl: PRMF_builder; const data_block: PByte;
  block_start: size_t; link: size_t; count: U32; max_depth: U32);
var
  table_max_depth: U32;
  data_src: PByte;
  next_radix_8: size_t;
  next_radix_16: size_t;
  reset_list: array[0..RADIX8_TABLE_SIZE - 1] of size_t;
  reset_count: size_t;
  st_index: size_t;
  next_link: size_t;
  radix_8, radix_16: size_t;
  prev: U32;
  i: size_t;
  list_count: U32;
  depth: U32;
  tab: PU32Array;
begin
  tab := tbl^.table;
  table_max_depth := MIN(max_depth, U32(RADIX_MAX_LENGTH));
  { Offset data pointer. This function is only called at depth 2 }
  data_src := data_block + 2;
  { Load radix values from the data chars }
  next_radix_8 := data_src[link];
  next_radix_16 := next_radix_8 + (size_t(data_src[link + 1]) shl 8);
  reset_count := 0;
  st_index := 0;

  { Last one is done separately }
  Dec(count);
  repeat
    { Pre-load the next link }
    next_link := GetInitialMatchLink(tab, link);
    radix_8 := next_radix_8;
    radix_16 := next_radix_16;
    { Initialization doesn't set lengths to 2 because it's a waste of time if
      buffering is used }
    SetMatchLength(tab, link, U32(next_link), 2);

    next_radix_8 := data_src[next_link];
    next_radix_16 := next_radix_8 + (size_t(data_src[next_link + 1]) shl 8);

    prev := tbl^.tails_8[radix_8].prev_index;
    tbl^.tails_8[radix_8].prev_index := U32(link);
    if prev <> RADIX_NULL_LINK then
      { Link the previous occurrence to this one at length 3.
        This will be overwritten if a 4 is found. }
      SetMatchLinkAndLength(tab, prev, U32(link), 3)
    else
    begin
      reset_list[reset_count] := radix_8;
      Inc(reset_count);
    end;

    prev := tbl^.tails_16[radix_16].prev_index;
    tbl^.tails_16[radix_16].prev_index := U32(link);
    if prev <> RADIX_NULL_LINK then
    begin
      Inc(tbl^.tails_16[radix_16].list_count);
      { Link at length 4, overwriting the 3 }
      SetMatchLinkAndLength(tab, prev, U32(link), 4);
    end
    else
    begin
      tbl^.tails_16[radix_16].list_count := 1;
      tbl^.stack[st_index].head := U32(link);
      { Store a reference to this table location to retrieve the count later }
      tbl^.stack[st_index].count := U32(radix_16);
      Inc(st_index);
    end;
    link := next_link;
    Dec(count);
  until count = 0;

  { Do the last location }
  prev := tbl^.tails_8[next_radix_8].prev_index;
  if prev <> RADIX_NULL_LINK then
    SetMatchLinkAndLength(tab, prev, U32(link), 3);

  prev := tbl^.tails_16[next_radix_16].prev_index;
  if prev <> RADIX_NULL_LINK then
  begin
    Inc(tbl^.tails_16[next_radix_16].list_count);
    SetMatchLinkAndLength(tab, prev, U32(link), 4);
  end;

  i := 0;
  while i < reset_count do
  begin
    tbl^.tails_8[reset_list[i]].prev_index := RADIX_NULL_LINK;
    Inc(i);
  end;

  i := 0;
  while i < st_index do
  begin
    tbl^.tails_16[tbl^.stack[i].count].prev_index := RADIX_NULL_LINK;
    tbl^.stack[i].count := tbl^.tails_16[tbl^.stack[i].count].list_count;
    Inc(i);
  end;

  while st_index > 0 do
  begin
    Dec(st_index);
    list_count := tbl^.stack[st_index].count;
    if list_count < 2 then
      { Nothing to do }
      Continue;

    link := tbl^.stack[st_index].head;
    if link < block_start then
      Continue;
    if (st_index > STACK_SIZE - RADIX16_TABLE_SIZE) and
       (st_index > STACK_SIZE - list_count) then
      { Potential stack overflow. Rare. }
      Continue;

    { The current depth }
    depth := GetMatchLength(tab, link);
    if list_count <= MAX_BRUTE_FORCE_LIST_SIZE then
    begin
      { Quicker to use brute force, each string compared with all previous }
      RMF_bruteForce(tbl, data_block, block_start, link, list_count, depth,
                     table_max_depth);
      Continue;
    end;
    { Send to the buffer at depth 4.
      Note the C narrowed both depths to BYTE here. }
    RMF_recurseListsBuffered(tbl, data_block, block_start, link,
                             U32(Byte(depth)), U32(Byte(max_depth)),
                             list_count, st_index);
  end;
end;

{ Atomically take a list from the head table }
function RMF_getNextList_mt(tbl: PFL2_matchTable): NativeInt;
var
  pos: Integer;
begin
  if tbl^.st_index < tbl^.end_index then
  begin
    { Windows semantics: returns the NEW value, and st_index starts at -1,
      so the first caller gets 0. }
    pos := FL2_atomic_increment(tbl^.st_index);
    if pos < tbl^.end_index then
      Exit(pos);
  end;
  Result := -1;
end;

{ Non-atomically take a list from the head table }
function RMF_getNextList_st(tbl: PFL2_matchTable): NativeInt;
var
  pos: Integer;
begin
  if tbl^.st_index < tbl^.end_index then
  begin
    pos := FL2_nonAtomic_increment(tbl^.st_index);
    if pos < tbl^.end_index then
      Exit(pos);
  end;
  Result := -1;
end;

{ Iterate the head table concurrently with other threads, and recurse each
  list until max_depth is reached }
procedure RMF_BuildTable(tbl: PFL2_matchTable; job: size_t;
  multi_thread: Cardinal; block: FL2_dataBlock);
var
  best: Cardinal;
  max_depth: Cardinal;
  bounded_start: size_t;
  next_progress: NativeInt;
  getNextList: function(tbl: PFL2_matchTable): NativeInt;
  pos: NativeInt;
  list_head: RMF_tableHead;
  builder: PRMF_builder;
begin
  if block.&end = 0 then
    Exit;

  { C: !tbl->params.divide_and_conquer }
  if tbl^.params.divide_and_conquer = 0 then
    best := 1
  else
    best := 0;

  { Depth is forced even: the engine advances two bytes at a time. }
  max_depth := MIN(tbl^.params.depth, Cardinal(STRUCTURED_MAX_LENGTH)) and
               not Cardinal(1);

  bounded_start := max_depth + MAX_READ_BEYOND_DEPTH;
  bounded_start := block.&end - MIN(block.&end, bounded_start);

  { The initial value ensures only thread 0 accumulates progress. }
  if job = 0 then
    next_progress := 0
  else
    next_progress := NativeInt(RADIX16_TABLE_SIZE);

  if multi_thread <> 0 then
    getNextList := RMF_getNextList_mt
  else
    getNextList := RMF_getNextList_st;

  builder := PRMF_builder(PPointer(tbl^.builders)[job]);

  while True do
  begin
    { Get the next to process }
    pos := getNextList(tbl);
    if pos < 0 then
      Break;

    while next_progress < pos do
    begin
      tbl^.progress := tbl^.progress +
                       tbl^.list_heads[tbl^.stack[next_progress]].count;
      Inc(next_progress);
    end;

    pos := NativeInt(tbl^.stack[pos]);
    list_head := tbl^.list_heads[pos];
    tbl^.list_heads[pos].head := RADIX_NULL_LINK;
    if (list_head.count < 2) or (list_head.head < block.start) then
      Continue;

    if list_head.head >= bounded_start then
    begin
      RMF_recurseListsBound(builder, block.data, NativeInt(block.&end),
                            @list_head, max_depth);
      if (list_head.count < 2) or (list_head.head < block.start) then
        Continue;
    end;

    if (best <> 0) and (list_head.count > builder^.match_buffer_limit) then
      { Not worth buffering or too long }
      RMF_recurseLists16(builder, block.data, block.start, list_head.head,
                         list_head.count, max_depth)
    else
      RMF_recurseListsBuffered(builder, block.data, block.start,
                               list_head.head, 2, U32(Byte(max_depth)),
                               list_head.count, 0);
  end;
end;

{ Debug helper. Reports forward links, lengths that overstate the actual
  match, and matches shortened by chain splitting. Returns 1 on error. }
function RMF_IntegrityCheck(tbl: PFL2_matchTable; const data: PByte;
  pos: size_t; &end: size_t; max_depth: Cardinal): Integer;
var
  err: Integer;
  link: U32;
  length: U32;
  len_test: U32;
  limit: U32;
  tab: PU32Array;
begin
  tab := TableU32(tbl);
  max_depth := max_depth and not Cardinal(1);
  err := 0;

  { C: for (pos += !pos; ...) -- start at 1 if pos was 0 }
  if pos = 0 then
    pos := 1;

  while pos < &end do
  begin
    if IsNull(tab, pos) then
    begin
      Inc(pos);
      Continue;
    end;
    link := GetMatchLink(tab, pos);
    if link >= pos then
    begin
      Write('Forward link at ', IntToHex(U32(pos), 1), ' to ', link, #13#10);
      err := 1;
      Inc(pos);
      Continue;
    end;
    length := GetMatchLength(tab, pos);
    if (pos <> 0) and (length < RADIX_MAX_LENGTH) and
       (link - 1 = GetMatchLink(tab, pos - 1)) and
       (length + 1 = GetMatchLength(tab, pos - 1)) then
    begin
      Inc(pos);
      Continue;
    end;
    len_test := 0;
    limit := MIN(U32(&end - pos), U32(RADIX_MAX_LENGTH));
    while (len_test < limit) and
          (data[link + len_test] = data[pos + len_test]) do
      Inc(len_test);

    if len_test < length then
    begin
      Write('Failed integrity check: pos ', IntToHex(U32(pos), 1),
            ', length ', length, ', actual ', len_test, #13#10);
      err := 1;
    end;
    if (length < max_depth) and (len_test > length) then
      { These occur occasionally due to splitting of chains in the buffer
        when long repeats are present }
      Write('Shortened match at ', IntToHex(U32(pos), 1), ': ', length,
            ' of ', len_test, #13#10);
    Inc(pos);
  end;
  Result := err;
end;
