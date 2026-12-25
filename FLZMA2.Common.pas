unit FLZMA2.Common;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 1 of 7: Foundation layer.

  Translated from:
    mem.h          (Yann Collet / Facebook)
    compiler.h     (Yann Collet, modified for FL2 by Conor McCarthy)
    fl2_errors.h   (Yann Collet, modified for FL2 by Conor McCarthy)
    fl2_internal.h (Yann Collet, modified for FL2 by Conor McCarthy)
    count.h        (Yann Collet / Facebook)
    atomic.h       (Conor McCarthy)
    fl2_common.c   (error-management portion)

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  TARGET: Win64. The original supported big-endian and 32-bit builds; those
  paths are collapsed away here because x86-64 is always little-endian with an
  8-byte size_t. Wherever a code path was selected by MEM_isLittleEndian() or
  MEM_64bits(), the little-endian 64-bit branch is the one that was kept.

  Define FLZMA2_PUREPASCAL to build without inline assembler. The pure Pascal
  bit-scan routines are the DeBruijn software fallbacks from the C original,
  so both paths come from the same source and must produce identical results.
*}

{$IFDEF FPC}
  {$MODE DELPHI}
  {$DEFINE FLZMA2_PUREPASCAL}   // FPC is used only to validate the translation
{$ENDIF}

interface

{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}   // short-circuit boolean evaluation, matching C

{ ============================================================================
    Basic types

    C typedef     Delphi
    ---------     ------
    BYTE          Byte
    U16 / S16     UInt16 / Int16
    U32 / S32     UInt32 / Int32
    U64 / S64     UInt64 / Int64
    size_t        NativeUInt   (8 bytes on Win64)
    ptrdiff_t     NativeInt
  ============================================================================ }

type
  U16    = System.UInt16;
  S16    = System.Int16;
  U32    = System.UInt32;
  S32    = System.Int32;
  U64    = System.UInt64;
  S64    = System.Int64;
  size_t = System.NativeUInt;

  PU16 = ^U16;
  PU32 = ^U32;
  PU64 = ^U64;
  PS32 = ^S32;
  Psize_t = ^size_t;

const
  { compiler.h }
  CACHELINE_SIZE = 64;

  { fl2_internal.h -- stream properties }
  FL2_PROP_HASH_BIT  = 7;
  FL2_LZMA_PROP_MASK = $3F;

  { fast-lzma2.h -- version }
  FL2_VERSION_MAJOR   = 1;
  FL2_VERSION_MINOR   = 0;
  FL2_VERSION_RELEASE = 1;
  FL2_VERSION_NUMBER  = FL2_VERSION_MAJOR * 100 * 100 +
                        FL2_VERSION_MINOR * 100 +
                        FL2_VERSION_RELEASE;
  FL2_VERSION_STRING  = '1.0.1';

  FL2_MAXTHREADS = 200;

  { Size of the XXH32 canonical checksum appended to a stream when hashing is
    enabled. Declared here so the codec modules need not reference an xxhash
    unit; your existing XXHashLib gets wired in at the final module. }
  XXHASH_SIZEOF = 4;

{ ============================================================================
    Public buffer structs  (fast-lzma2.h) and FL2_dataBlock (data_block.h)

    These are shared by the dictionary buffer and both codecs, so they live
    here rather than being duplicated. Layout matches the C structs exactly:
    three pointer-sized fields, no padding.
  ============================================================================ }

type
  PFL2_inBuffer = ^FL2_inBuffer;
  FL2_inBuffer = record
    src: Pointer;    { start of input buffer }
    size: size_t;    { size of input buffer }
    pos: size_t;     { position where reading stopped; will be updated }
  end;

  PFL2_outBuffer = ^FL2_outBuffer;
  FL2_outBuffer = record
    dst: Pointer;    { start of output buffer }
    size: size_t;    { size of output buffer }
    pos: size_t;     { position where writing stopped; will be updated }
  end;

  PFL2_dataBlock = ^FL2_dataBlock;
  FL2_dataBlock = record
    data: PByte;
    start: size_t;
    &end: size_t;    { `end` is a Pascal keyword, hence the & escape }
  end;

{ ============================================================================
    Error codes  (fl2_errors.h)

    The C API returns errors as a size_t holding the two's-complement negation
    of the error code, i.e. (size_t)-FL2_error_xxx. A "huge" return value is
    therefore an error. FL2_ERROR() builds one; FL2_isError() tests for one.
  ============================================================================ }

type
  FL2_ErrorCode = (
    FL2_error_no_error              = 0,
    FL2_error_GENERIC               = 1,
    FL2_error_internal              = 2,
    FL2_error_corruption_detected   = 3,
    FL2_error_checksum_wrong        = 4,
    FL2_error_parameter_unsupported = 5,
    FL2_error_parameter_outOfBound  = 6,
    FL2_error_lclpMax_exceeded      = 7,
    FL2_error_stage_wrong           = 8,
    FL2_error_init_missing          = 9,
    FL2_error_memory_allocation     = 10,
    FL2_error_dstSize_tooSmall      = 11,
    FL2_error_srcSize_wrong         = 12,
    FL2_error_canceled              = 13,
    FL2_error_buffer                = 14,
    FL2_error_timedOut              = 15,
    { never use this value directly -- use FL2_isError() }
    FL2_error_maxCode               = 20
  );

{ FL2_ERROR(name) -> ((size_t)-PREFIX(name))
  Deliberately NOT inline: if it is inlined, a call with a literal enum
  becomes a compile-time constant negation, which Delphi rejects regardless
  of the overflow-check state. }
function FL2_ERROR(code: FL2_ErrorCode): size_t;

{ True when the size_t result carries an error code. }
function FL2_isError(code: size_t): Boolean; inline;

{ True when the result is specifically the timeout code. }
function FL2_isTimedOut(code: size_t): Boolean; inline;

function FL2_getErrorCode(code: size_t): FL2_ErrorCode;
function FL2_getErrorString(code: FL2_ErrorCode): string;
function FL2_getErrorName(code: size_t): string;

function FL2_versionNumber: Cardinal; inline;
function FL2_versionString: string; inline;

{ ============================================================================
    Memory I/O  (mem.h)

    On x86-64 unaligned loads and stores are legal and fast, so the memcpy
    dance in the C original collapses to a direct typed dereference -- which is
    what MEM_FORCE_MEMORY_ACCESS==2 does, and what the C compiler emits for the
    memcpy version anyway.
  ============================================================================ }

function MEM_read16(memPtr: Pointer): U16; inline;
function MEM_read32(memPtr: Pointer): U32; inline;
function MEM_read64(memPtr: Pointer): U64; inline;
function MEM_readST(memPtr: Pointer): size_t; inline;

procedure MEM_write16(memPtr: Pointer; value: U16); inline;
procedure MEM_write32(memPtr: Pointer; value: U32); inline;
procedure MEM_write64(memPtr: Pointer; value: U64); inline;

function MEM_swap32(inVal: U32): U32; inline;
function MEM_swap64(inVal: U64): U64; inline;
function MEM_swapST(inVal: size_t): size_t; inline;

{ Little-endian accessors -- identity on x86-64. }
function  MEM_readLE16(memPtr: Pointer): U16; inline;
procedure MEM_writeLE16(memPtr: Pointer; val: U16); inline;
function  MEM_readLE24(memPtr: Pointer): U32; inline;
procedure MEM_writeLE24(memPtr: Pointer; val: U32); inline;
function  MEM_readLE32(memPtr: Pointer): U32; inline;
procedure MEM_writeLE32(memPtr: Pointer; val32: U32); inline;
function  MEM_readLE64(memPtr: Pointer): U64; inline;
procedure MEM_writeLE64(memPtr: Pointer; val64: U64); inline;
function  MEM_readLEST(memPtr: Pointer): size_t; inline;
procedure MEM_writeLEST(memPtr: Pointer; val: size_t); inline;

{ Big-endian accessors -- byte-swapped on x86-64. }
function  MEM_readBE32(memPtr: Pointer): U32; inline;
procedure MEM_writeBE32(memPtr: Pointer; val32: U32); inline;
function  MEM_readBE64(memPtr: Pointer): U64; inline;
procedure MEM_writeBE64(memPtr: Pointer; val64: U64); inline;
function  MEM_readBEST(memPtr: Pointer): size_t; inline;
procedure MEM_writeBEST(memPtr: Pointer; val: size_t); inline;

{ ============================================================================
    Bit scanning  (fl2_internal.h, count.h)
  ============================================================================ }

{ ZSTD_highbit32: index of the most significant set bit. val must be <> 0.
  C used _BitScanReverse. }
function ZSTD_highbit32(val: U32): U32;

{ ZSTD_NbCommonBytes: number of low-order zero BYTES in val. val must be <> 0.
  Little-endian 64-bit path in the C original: _BitScanForward64(val) shr 3. }
function ZSTD_NbCommonBytes(val: size_t): Cardinal;

{ ZSTD_count: length of the common prefix of pIn and pMatch, never letting pIn
  advance past pInLimit. }
function ZSTD_count(pIn, pMatch, pInLimit: PByte): size_t;

{ ============================================================================
    Shared macros  (fl2_internal.h)

    Note: on Win64 size_t = NativeUInt = UInt64, so a separate U64 overload
    would be a duplicate signature. The size_t overload covers both.
  ============================================================================ }

function MIN(a, b: size_t): size_t; overload; inline;
function MAX(a, b: size_t): size_t; overload; inline;
function MIN(a, b: U32): U32; overload; inline;
function MAX(a, b: U32): U32; overload; inline;
function MIN(a, b: S32): S32; overload; inline;
function MAX(a, b: S32): S32; overload; inline;
function MIN(a, b: S64): S64; overload; inline;
function MAX(a, b: S64): S64; overload; inline;

{ ============================================================================
    Atomics  (atomic.h, _WIN32 branch)

    The _WIN32 branch of atomic.h is the one that applies:

        typedef LONG volatile FL2_atomic;
        #define ATOMIC_INITIAL_VALUE -1
        #define FL2_atomic_increment(n) InterlockedIncrement(&n)
        #define FL2_atomic_add(n, a)    InterlockedAdd(&n, a)
        #define FL2_nonAtomic_increment(n) (++n)

    Its semantics differ from the GCC branch in two ways that matter:
      * the initial value is -1, not 0;
      * increment/add return the NEW value, not the old one.
    Delphi's AtomicIncrement matches both exactly. Getting this wrong silently
    corrupts work-unit indexing in the thread pool, so it is worth restating.
  ============================================================================ }

type
  FL2_atomic = Integer;   // LONG
  PFL2_atomic = ^FL2_atomic;

const
  ATOMIC_INITIAL_VALUE = -1;

function FL2_atomic_increment(var n: FL2_atomic): FL2_atomic; inline;
function FL2_atomic_add(var n: FL2_atomic; a: FL2_atomic): FL2_atomic; inline;
function FL2_nonAtomic_increment(var n: FL2_atomic): FL2_atomic; inline;

{ ============================================================================
    Allocation helpers

    The C code uses malloc/calloc/free throughout. Routing them through one
    place keeps the later modules reading like the original, and lets the
    allocator be swapped in exactly one spot if the radix match finder turns
    out to want aligned or large-page memory.

    FL2_malloc returns nil on failure like malloc -- it does not raise, so the
    C null-checks port across directly.
  ============================================================================ }

function  FL2_malloc(size: size_t): Pointer;
function  FL2_calloc(count, size: size_t): Pointer;
procedure FL2_free(ptr: Pointer);

implementation

{ ---------------------------------------------------------------------------
    Error codes
  --------------------------------------------------------------------------- }

function FL2_ERROR(code: FL2_ErrorCode): size_t;
var
  v: size_t;
begin
  { Via a variable so the negation happens at run time, not in the folder. }
  v := size_t(Ord(code));
  Result := size_t(0) - v;
end;

function FL2_isError(code: size_t): Boolean;
begin
  { C: return (code > FL2_ERROR(maxCode)); }
  Result := code > FL2_ERROR(FL2_error_maxCode);
end;

function FL2_isTimedOut(code: size_t): Boolean;
begin
  { C: return (code == FL2_ERROR(timedOut)); }
  Result := code = FL2_ERROR(FL2_error_timedOut);
end;

function FL2_getErrorCode(code: size_t): FL2_ErrorCode;
begin
  if not FL2_isError(code) then
    Exit(FL2_error_no_error);
  { C: return (FL2_ErrorCode)(0 - code); }
  Result := FL2_ErrorCode(size_t(0) - code);
end;

function FL2_getErrorString(code: FL2_ErrorCode): string;
begin
  case code of
    FL2_error_no_error:              Result := 'No error detected';
    FL2_error_GENERIC:               Result := 'Error (generic)';
    FL2_error_internal:              Result := 'Internal error (bug)';
    FL2_error_corruption_detected:   Result := 'Corrupted block detected';
    FL2_error_checksum_wrong:        Result := 'Restored data doesn''t match checksum';
    FL2_error_parameter_unsupported: Result := 'Unsupported parameter';
    FL2_error_parameter_outOfBound:  Result := 'Parameter is out of bound';
    FL2_error_lclpMax_exceeded:      Result := 'Parameters lc+lp > 4';
    FL2_error_stage_wrong:           Result := 'Not possible at this stage of encoding';
    FL2_error_init_missing:          Result := 'Context should be init first';
    FL2_error_memory_allocation:     Result := 'Allocation error : not enough memory';
    FL2_error_dstSize_tooSmall:      Result := 'Destination buffer is too small';
    FL2_error_srcSize_wrong:         Result := 'Src size is incorrect';
    FL2_error_canceled:              Result := 'Processing was canceled by a call to FL2_cancelCStream() or FL2_cancelDStream()';
    FL2_error_buffer:                Result := 'Streaming progress halted due to buffer(s) full/empty';
    FL2_error_timedOut:              Result := 'Wait timed out. Timeouts should be handled before errors using FL2_isTimedOut()';
  else
    Result := 'Unspecified error code';
  end;
end;

function FL2_getErrorName(code: size_t): string;
begin
  Result := FL2_getErrorString(FL2_getErrorCode(code));
end;

function FL2_versionNumber: Cardinal;
begin
  Result := FL2_VERSION_NUMBER;
end;

function FL2_versionString: string;
begin
  Result := FL2_VERSION_STRING;
end;

{ ---------------------------------------------------------------------------
    Memory I/O
  --------------------------------------------------------------------------- }

function MEM_read16(memPtr: Pointer): U16;
begin
  Result := PU16(memPtr)^;
end;

function MEM_read32(memPtr: Pointer): U32;
begin
  Result := PU32(memPtr)^;
end;

function MEM_read64(memPtr: Pointer): U64;
begin
  Result := PU64(memPtr)^;
end;

function MEM_readST(memPtr: Pointer): size_t;
begin
  Result := Psize_t(memPtr)^;
end;

procedure MEM_write16(memPtr: Pointer; value: U16);
begin
  PU16(memPtr)^ := value;
end;

procedure MEM_write32(memPtr: Pointer; value: U32);
begin
  PU32(memPtr)^ := value;
end;

procedure MEM_write64(memPtr: Pointer; value: U64);
begin
  PU64(memPtr)^ := value;
end;

function MEM_swap32(inVal: U32): U32;
begin
  Result := ((inVal shl 24) and $FF000000) or
            ((inVal shl  8) and $00FF0000) or
            ((inVal shr  8) and $0000FF00) or
            ((inVal shr 24) and $000000FF);
end;

function MEM_swap64(inVal: U64): U64;
begin
  Result := ((inVal shl 56) and U64($FF00000000000000)) or
            ((inVal shl 40) and U64($00FF000000000000)) or
            ((inVal shl 24) and U64($0000FF0000000000)) or
            ((inVal shl  8) and U64($000000FF00000000)) or
            ((inVal shr  8) and U64($00000000FF000000)) or
            ((inVal shr 24) and U64($0000000000FF0000)) or
            ((inVal shr 40) and U64($000000000000FF00)) or
            ((inVal shr 56) and U64($00000000000000FF));
end;

function MEM_swapST(inVal: size_t): size_t;
begin
  Result := size_t(MEM_swap64(U64(inVal)));
end;

{ --- little endian: native on x86-64 --- }

function MEM_readLE16(memPtr: Pointer): U16;
begin
  Result := MEM_read16(memPtr);
end;

procedure MEM_writeLE16(memPtr: Pointer; val: U16);
begin
  MEM_write16(memPtr, val);
end;

function MEM_readLE24(memPtr: Pointer): U32;
begin
  Result := U32(MEM_readLE16(memPtr)) + (U32(PByte(memPtr)[2]) shl 16);
end;

procedure MEM_writeLE24(memPtr: Pointer; val: U32);
begin
  MEM_writeLE16(memPtr, U16(val));
  PByte(memPtr)[2] := Byte(val shr 16);
end;

function MEM_readLE32(memPtr: Pointer): U32;
begin
  Result := MEM_read32(memPtr);
end;

procedure MEM_writeLE32(memPtr: Pointer; val32: U32);
begin
  MEM_write32(memPtr, val32);
end;

function MEM_readLE64(memPtr: Pointer): U64;
begin
  Result := MEM_read64(memPtr);
end;

procedure MEM_writeLE64(memPtr: Pointer; val64: U64);
begin
  MEM_write64(memPtr, val64);
end;

function MEM_readLEST(memPtr: Pointer): size_t;
begin
  Result := size_t(MEM_readLE64(memPtr));
end;

procedure MEM_writeLEST(memPtr: Pointer; val: size_t);
begin
  MEM_writeLE64(memPtr, U64(val));
end;

{ --- big endian: byte-swapped on x86-64 --- }

function MEM_readBE32(memPtr: Pointer): U32;
begin
  Result := MEM_swap32(MEM_read32(memPtr));
end;

procedure MEM_writeBE32(memPtr: Pointer; val32: U32);
begin
  MEM_write32(memPtr, MEM_swap32(val32));
end;

function MEM_readBE64(memPtr: Pointer): U64;
begin
  Result := MEM_swap64(MEM_read64(memPtr));
end;

procedure MEM_writeBE64(memPtr: Pointer; val64: U64);
begin
  MEM_write64(memPtr, MEM_swap64(val64));
end;

function MEM_readBEST(memPtr: Pointer): size_t;
begin
  Result := size_t(MEM_readBE64(memPtr));
end;

procedure MEM_writeBEST(memPtr: Pointer; val: size_t);
begin
  MEM_writeBE64(memPtr, U64(val));
end;

{ ---------------------------------------------------------------------------
    Bit scanning

    Two implementations, both taken from the C original:
      * assembler, mirroring the _BitScanReverse / _BitScanForward64 intrinsics
        MSVC used. Win64 ABI: first integer argument in RCX, integer result in
        EAX/RAX.
      * pure Pascal DeBruijn, mirroring the software fallback in the same C
        files, used when FLZMA2_PUREPASCAL is defined.

    They are kept in step deliberately: the DeBruijn path is what gets machine-
    verified against the C code, and the assembler path is small enough to
    audit by eye against it.
  --------------------------------------------------------------------------- }

{$IFDEF FLZMA2_PUREPASCAL}

const
  { fl2_internal.h software fallback for ZSTD_highbit32 }
  DeBruijnClz: array[0..31] of Byte = (
     0,  9,  1, 10, 13, 21,  2, 29, 11, 14, 16, 18, 22, 25,  3, 30,
     8, 12, 20, 28, 15, 17, 24,  7, 19, 27, 23,  6, 26,  5,  4, 31);

  { count.h software fallback for ZSTD_NbCommonBytes, 64-bit LE variant }
  DeBruijnBytePos: array[0..63] of Byte = (
    0, 0, 0, 0, 0, 1, 1, 2,
    0, 3, 1, 3, 1, 4, 2, 7,
    0, 2, 3, 6, 1, 5, 3, 5,
    1, 3, 4, 4, 2, 5, 6, 7,
    7, 0, 1, 2, 3, 3, 4, 6,
    2, 6, 5, 5, 3, 4, 5, 6,
    7, 1, 2, 4, 6, 4, 4, 5,
    7, 2, 6, 5, 7, 6, 7, 7);

function ZSTD_highbit32(val: U32): U32;
var
  v: U32;
begin
  v := val;
  v := v or (v shr 1);
  v := v or (v shr 2);
  v := v or (v shr 4);
  v := v or (v shr 8);
  v := v or (v shr 16);
  Result := DeBruijnClz[U32(v * U32($07C4ACDD)) shr 27];
end;

function ZSTD_NbCommonBytes(val: size_t): Cardinal;
var
  v: U64;
begin
  { C: DeBruijnBytePos[((U64)((val & -(long long)val) * 0x0218A392CDABBD3FULL)) >> 58]
    "val & -val" isolates the lowest set bit. }
  v := U64(val) and (U64(0) - U64(val));
  Result := DeBruijnBytePos[U64(v * U64($0218A392CDABBD3F)) shr 58];
end;

{$ELSE}

function ZSTD_highbit32(val: U32): U32;
asm
  // BSR EAX, ECX -> index of highest set bit of val.
  // Undefined for val = 0; the C original asserts val <> 0 likewise.
  BSR   EAX, ECX
end;

function ZSTD_NbCommonBytes(val: size_t): Cardinal;
asm
  // _BitScanForward64(&r, val); return (unsigned)(r >> 3);
  // BSF result is 0..63, so the SHR on EAX is safe.
  BSF   RAX, RCX
  SHR   EAX, 3
end;

{$ENDIF}

function ZSTD_count(pIn, pMatch, pInLimit: PByte): size_t;
var
  pStart: PByte;
  pInLoopLimit: PByte;
  diff: size_t;
begin
  pStart := pIn;
  pInLoopLimit := pInLimit - (SizeOf(size_t) - 1);

  if NativeUInt(pIn) < NativeUInt(pInLoopLimit) then
  begin
    diff := MEM_readST(pMatch) xor MEM_readST(pIn);
    if diff <> 0 then
      Exit(ZSTD_NbCommonBytes(diff));

    Inc(pIn, SizeOf(size_t));
    Inc(pMatch, SizeOf(size_t));

    while NativeUInt(pIn) < NativeUInt(pInLoopLimit) do
    begin
      diff := MEM_readST(pMatch) xor MEM_readST(pIn);
      if diff = 0 then
      begin
        Inc(pIn, SizeOf(size_t));
        Inc(pMatch, SizeOf(size_t));
        Continue;
      end;
      Inc(pIn, ZSTD_NbCommonBytes(diff));
      Exit(size_t(pIn - pStart));
    end;
  end;

  { MEM_64bits() is constant-true here, so the 4-byte step always applies. }
  if (NativeUInt(pIn) < NativeUInt(pInLimit - 3)) and
     (MEM_read32(pMatch) = MEM_read32(pIn)) then
  begin
    Inc(pIn, 4);
    Inc(pMatch, 4);
  end;

  if (NativeUInt(pIn) < NativeUInt(pInLimit - 1)) and
     (MEM_read16(pMatch) = MEM_read16(pIn)) then
  begin
    Inc(pIn, 2);
    Inc(pMatch, 2);
  end;

  if (NativeUInt(pIn) < NativeUInt(pInLimit)) and (pMatch^ = pIn^) then
    Inc(pIn);

  Result := size_t(pIn - pStart);
end;

{ ---------------------------------------------------------------------------
    MIN / MAX
  --------------------------------------------------------------------------- }

function MIN(a, b: size_t): size_t;
begin
  if a < b then Result := a else Result := b;
end;

function MAX(a, b: size_t): size_t;
begin
  if a > b then Result := a else Result := b;
end;

function MIN(a, b: U32): U32;
begin
  if a < b then Result := a else Result := b;
end;

function MAX(a, b: U32): U32;
begin
  if a > b then Result := a else Result := b;
end;

function MIN(a, b: S32): S32;
begin
  if a < b then Result := a else Result := b;
end;

function MAX(a, b: S32): S32;
begin
  if a > b then Result := a else Result := b;
end;

function MIN(a, b: S64): S64;
begin
  if a < b then Result := a else Result := b;
end;

function MAX(a, b: S64): S64;
begin
  if a > b then Result := a else Result := b;
end;

{ ---------------------------------------------------------------------------
    Atomics
  --------------------------------------------------------------------------- }

function FL2_atomic_increment(var n: FL2_atomic): FL2_atomic;
begin
  { InterlockedIncrement returns the NEW value. }
{$IFDEF FPC}
  Result := System.InterLockedIncrement(n);
{$ELSE}
  Result := AtomicIncrement(n);
{$ENDIF}
end;

function FL2_atomic_add(var n: FL2_atomic; a: FL2_atomic): FL2_atomic;
begin
  { InterlockedAdd returns the NEW value. }
{$IFDEF FPC}
  { FPC's InterLockedExchangeAdd returns the OLD value, so add a back on. }
  Result := System.InterLockedExchangeAdd(n, a) + a;
{$ELSE}
  Result := AtomicIncrement(n, a);
{$ENDIF}
end;

function FL2_nonAtomic_increment(var n: FL2_atomic): FL2_atomic;
begin
  { C: (++n) -- pre-increment, yields the new value. }
  Inc(n);
  Result := n;
end;

{ ---------------------------------------------------------------------------
    Allocation
  --------------------------------------------------------------------------- }

function FL2_malloc(size: size_t): Pointer;
begin
  if size = 0 then
    Exit(nil);
  Result := System.GetMemory(NativeInt(size));
end;

function FL2_calloc(count, size: size_t): Pointer;
var
  total: size_t;
begin
  total := count * size;
  if total = 0 then
    Exit(nil);
  Result := System.GetMemory(NativeInt(total));
  if Result <> nil then
    FillChar(Result^, NativeInt(total), 0);
end;

procedure FL2_free(ptr: Pointer);
begin
  if ptr <> nil then
    System.FreeMemory(ptr);
end;

end.
