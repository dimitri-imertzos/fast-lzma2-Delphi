unit FLZMA2.XXHash;

{*
  Fast-LZMA2 -- pure Delphi port.

  XXHash adapter.

  xxhash.c was deliberately NOT translated: you already have XXHASHLIB.pas.
  This unit is the thin shim between that library and the hash provider hook
  in FLZMA2.DictBuffer, replacing the #ifndef NO_XXHASH blocks in
  dict_buffer.c.

  Call FLZMA2_InstallXXHash once at startup (or just add this unit to your
  uses clause -- the initialization section does it for you). Until it runs,
  DICT_init deliberately FAILS when hashing is requested, rather than emitting
  a stream whose property byte advertises a checksum that was never computed.

  The C used XXH32 (not XXH3 or XXH64) with seed 0, and appends the 4-byte
  big-endian canonical form to the stream. Anything else here would produce
  archives your existing FLZMA2 build cannot verify.
*}

{$IFDEF FPC}
  {$MODE DELPHI}
{$ENDIF}

interface

uses
  FLZMA2.Common, FLZMA2.DictBuffer, XXHASHLIB;

{ Installs the XXH32 streaming functions into DICT_hashProvider.
  Idempotent; called automatically from this unit's initialization. }
procedure FLZMA2_InstallXXHash;

{ Convenience: XXH32 canonical (big-endian) encoding of a digest, which is the
  form written to and read from the stream. Mirrors XXH32_canonicalFromHash. }
procedure FLZMA2_XXH32ToCanonical(hash: U32; dst: PByte);
function  FLZMA2_XXH32FromCanonical(src: PByte): U32;

implementation

function Adapter_CreateState: Pointer;
begin
  Result := XXHASHLIB.XXH32_createState;
end;

procedure Adapter_FreeState(state: Pointer);
begin
  if state <> nil then
    XXHASHLIB.XXH32_freeState(PXXH32_state_t(state));
end;

procedure Adapter_Reset(state: Pointer; seed: U32);
begin
  XXHASHLIB.XXH32_reset(PXXH32_state_t(state)^, XXH32_hash_t(seed));
end;

procedure Adapter_Update(state: Pointer; input: Pointer; len: size_t);
begin
  XXHASHLIB.XXH32_update(PXXH32_state_t(state)^, input, NativeInt(len));
end;

function Adapter_Digest(state: Pointer): U32;
begin
  Result := U32(XXHASHLIB.XXH32_digest(PXXH32_state_t(state)^));
end;

procedure FLZMA2_InstallXXHash;
begin
  DICT_hashProvider.CreateState := Adapter_CreateState;
  DICT_hashProvider.FreeState   := Adapter_FreeState;
  DICT_hashProvider.Reset       := Adapter_Reset;
  DICT_hashProvider.Update      := Adapter_Update;
  DICT_hashProvider.Digest      := Adapter_Digest;
end;

{ XXH32_canonical_t is big-endian, so this is a byte swap on x86-64. }
procedure FLZMA2_XXH32ToCanonical(hash: U32; dst: PByte);
begin
  MEM_writeBE32(dst, hash);
end;

function FLZMA2_XXH32FromCanonical(src: PByte): U32;
begin
  Result := MEM_readBE32(src);
end;

initialization
  FLZMA2_InstallXXHash;

end.
