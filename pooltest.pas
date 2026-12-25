program pooltest;
{$MODE DELPHI}
{$POINTERMATH ON}
{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$B-}

uses
  cthreads, SysUtils, FLZMA2.Common, FLZMA2.Threading, FLZMA2.Pool;

const
  MAXN = 4096;

type
  THitArray = array[0..MAXN - 1] of Integer;
  PHitArray = ^THitArray;

var
  hits: THitArray;

procedure job(opaque: Pointer; n: NativeInt);
var
  h: PHitArray;
  v: Int64;
  i: NativeInt;
begin
  h := PHitArray(opaque);
  v := 0;
  for i := 0 to 49 do
    v := v + ((n * NativeInt(UInt32(2654435761)) + i) and $FFFF);
  h^[n] := h^[n] + 1;
  if v = -1 then WriteLn('never');   // keep the loop alive
end;

var
  nt, trial, k: Cardinal;
  rng: UInt64;
  ctx: PFL2POOL_ctx;
  ok, bad, total: UInt64;
  first, last, i: NativeInt;
  expect: Integer;
  c: PFL2POOL_ctx;

begin
  rng := UInt64($A5A5A5A5DEADBEEF);

  for nt := 1 to 8 do
  begin
    ctx := FL2POOL_create(nt);
    ok := 0; bad := 0; total := 0;

    if ctx = nil then
    begin
      WriteLn('threads ', nt, ' CREATE FAILED');
      Continue;
    end;

    for trial := 0 to 199 do
    begin
      rng := rng xor (rng shr 12);
      rng := rng xor (rng shl 25);
      rng := rng xor (rng shr 27);
      first := NativeInt((rng * UInt64($2545F4914F6CDD1D)) mod 64);
      rng := rng xor (rng shr 12);
      rng := rng xor (rng shl 25);
      rng := rng xor (rng shr 27);
      last := first + NativeInt((rng * UInt64($2545F4914F6CDD1D)) mod 40);

      FillChar(hits, SizeOf(hits), 0);

      FL2POOL_addRange(ctx, job, @hits, first, last);
      FL2POOL_waitAll(ctx, 0);

      for i := 0 to MAXN - 1 do
      begin
        if (i >= first) and (i < last) then expect := 1 else expect := 0;
        if hits[i] = expect then Inc(ok) else Inc(bad);
      end;
      total := total + UInt64(last - first);

      if FL2POOL_threadsBusy(ctx) <> 0 then Inc(bad);
    end;

    WriteLn('threads ', nt, ' ok=', ok, ' bad=', bad, ' jobs=', total);
    FL2POOL_free(ctx);
  end;

  { single-job path via FL2POOL_add }
  ctx := FL2POOL_create(4);
  bad := 0;
  for k := 0 to 499 do
  begin
    FillChar(hits, SizeOf(hits), 0);
    FL2POOL_add(ctx, job, @hits, NativeInt(k mod 100));
    FL2POOL_waitAll(ctx, 0);
    if hits[k mod 100] <> 1 then Inc(bad);
  end;
  WriteLn('single-add bad=', bad);
  FL2POOL_free(ctx);

  { create/free churn, and nil tolerance }
  for k := 0 to 49 do
  begin
    c := FL2POOL_create((k mod 6) + 1);
    FL2POOL_addRange(c, job, @hits, 0, 3);
    FL2POOL_waitAll(c, 0);
    FL2POOL_free(c);
  end;
  WriteLn('churn done');
  WriteLn('sizeof(NULL)=', FL2POOL_sizeof(nil));
  WriteLn('waitAll(NULL)=', FL2POOL_waitAll(nil, 0));
  FL2POOL_free(nil);
  WriteLn('free(NULL) ok');

  if FL2POOL_create(0) = nil then
    WriteLn('create(0)=NULL')
  else
    WriteLn('create(0)=nonnull');
end.
