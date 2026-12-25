unit FLZMA2.Pool;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 2b of 7: Thread pool.

  Translated from:
    fl2_pool.h / fl2_pool.c  (Yann Collet / Facebook, modified for FL2 by
                              Conor McCarthy)

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  This is not a general work queue. Every thread in the pool runs the SAME
  function against the SAME opaque object for a given batch; the "queue" is
  just an integer range [queueIndex, queueEnd), and each thread pops one index
  and calls function(opaque, index). The encoder uses it to fan a block out
  across threads. Callers are required to wait for a batch to finish before
  submitting the next one.

  Layout note: the C struct ended in `FL2_pthread_t threads[1]` and was
  over-allocated to hold numThreads entries -- a C flexible-array idiom. The
  context is opaque outside fl2_pool.c, so nothing depends on that layout and
  it is expressed here as an ordinary dynamic array instead of emulating the
  over-allocation with pointer arithmetic. FL2POOL_sizeof still reports the
  same figure the original did.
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
  FLZMA2.Common, FLZMA2.Threading;

type
  { C: typedef void(*FL2POOL_function)(void *, ptrdiff_t); }
  FL2POOL_function = procedure(opaque: Pointer; n: NativeInt);

  PFL2POOL_ctx = ^FL2POOL_ctx;
  FL2POOL_ctx = record
    { Keep track of the threads }
    numThreads: size_t;

    { All threads work on the same function and object during a job }
    func: FL2POOL_function;
    opaque: Pointer;

    { The number of threads working on jobs }
    numThreadsBusy: size_t;
    { Indicates the number of threads requested and the values to pass }
    queueIndex: NativeInt;
    queueEnd: NativeInt;

    { The mutex protects the queue }
    queueMutex: FL2_pthread_mutex_t;
    { Condition variable for pushers to wait on when the queue is full }
    busyCond: FL2_pthread_cond_t;
    { Condition variable for poppers to wait on when the queue is empty }
    newJobsCond: FL2_pthread_cond_t;
    { Indicates if the queue is shutting down }
    shutdown: Integer;

    { The threads }
    threads: array of FL2_pthread_t;
  end;

{ Create a thread pool with at most numThreads threads. numThreads must be at
  least 1. Returns nil on failure. }
function FL2POOL_create(numThreads: size_t): PFL2POOL_ctx;

{ Free a pool returned by FL2POOL_create. }
procedure FL2POOL_free(ctx: PFL2POOL_ctx);

{ Memory usage of a pool returned by FL2POOL_create. Supports nil. }
function FL2POOL_sizeof(ctx: PFL2POOL_ctx): size_t;

{ Queue function(opaque, i) for i in [first, end). The jobs may run
  asynchronously, so `opaque` must outlive them. }
procedure FL2POOL_addRange(ctxVoid: Pointer; func: FL2POOL_function;
  opaque: Pointer; first, last: NativeInt);

{ Queue the single job function(opaque, n). }
procedure FL2POOL_add(ctxVoid: Pointer; func: FL2POOL_function;
  opaque: Pointer; n: NativeInt);

{ Wait for the current batch. timeout = 0 waits indefinitely; otherwise waits
  up to `timeout` ms. Returns non-zero if threads are still busy. }
function FL2POOL_waitAll(ctxVoid: Pointer; timeout: Cardinal): Integer;

function FL2POOL_threadsBusy(ctxVoid: Pointer): size_t;

implementation

{ FL2POOL_thread() :
    Work thread for the thread pool. Waits for jobs and executes them.
    Returns nil on failure, else non-nil. }
function FL2POOL_thread(opaque: Pointer): Pointer;
var
  ctx: PFL2POOL_ctx;
  n: size_t;
begin
  ctx := PFL2POOL_ctx(opaque);
  if ctx = nil then
    Exit(nil);

  FL2_pthread_mutex_lock(ctx^.queueMutex);
  while True do
  begin
    { While the mutex is locked, wait for a non-empty queue or until shutdown }
    while (ctx^.queueIndex >= ctx^.queueEnd) and (ctx^.shutdown = 0) do
      FL2_pthread_cond_wait(ctx^.newJobsCond, ctx^.queueMutex);

    { empty => shutting down: so stop }
    if ctx^.shutdown <> 0 then
    begin
      FL2_pthread_mutex_unlock(ctx^.queueMutex);
      Exit(opaque);
    end;

    { Pop a job off the queue }
    n := size_t(ctx^.queueIndex);
    Inc(ctx^.queueIndex);
    Inc(ctx^.numThreadsBusy);

    { Unlock the mutex and run the job }
    FL2_pthread_mutex_unlock(ctx^.queueMutex);

    ctx^.func(ctx^.opaque, NativeInt(n));

    FL2_pthread_mutex_lock(ctx^.queueMutex);
    Dec(ctx^.numThreadsBusy);
    { Signal the master thread waiting for jobs to complete }
    FL2_pthread_cond_signal(ctx^.busyCond);
  end;
  { Unreachable }
end;

{ Shutdown the queue, wake any sleeping threads, and join all of the threads. }
procedure FL2POOL_join(ctx: PFL2POOL_ctx);
var
  i: size_t;
begin
  { Shut down the queue }
  FL2_pthread_mutex_lock(ctx^.queueMutex);
  ctx^.shutdown := 1;
  { Wake up sleeping threads }
  FL2_pthread_cond_broadcast(ctx^.newJobsCond);
  FL2_pthread_mutex_unlock(ctx^.queueMutex);

  { Join all of the threads }
  if ctx^.numThreads > 0 then
    for i := 0 to ctx^.numThreads - 1 do
      FL2_pthread_join(ctx^.threads[i], nil);
end;

function FL2POOL_create(numThreads: size_t): PFL2POOL_ctx;
var
  ctx: PFL2POOL_ctx;
  i: size_t;
begin
  { Check the parameters }
  if numThreads = 0 then
    Exit(nil);

  { Allocate the context and zero initialize.
    New() rather than calloc so the managed `threads` dynamic array field is
    initialised properly; the record is then zeroed to match the C calloc. }
  New(ctx);
  if ctx = nil then
    Exit(nil);
  FillChar(ctx^, SizeOf(FL2POOL_ctx), 0);
  Pointer(ctx^.threads) := nil;
  SetLength(ctx^.threads, numThreads);

  { Initialize the busy count and jobs range }
  ctx^.numThreadsBusy := 0;
  ctx^.queueIndex := 0;
  ctx^.queueEnd := 0;
  FL2_pthread_mutex_init(ctx^.queueMutex);
  FL2_pthread_cond_init(ctx^.busyCond);
  FL2_pthread_cond_init(ctx^.newJobsCond);
  ctx^.shutdown := 0;
  ctx^.numThreads := 0;

  { Initialize the threads }
  i := 0;
  while i < numThreads do
  begin
    if FL2_pthread_create(ctx^.threads[i], FL2POOL_thread, ctx) <> 0 then
    begin
      { numThreads is set to i so join only waits on the threads that did
        start; the partially built pool is then torn down. }
      ctx^.numThreads := i;
      FL2POOL_free(ctx);
      Exit(nil);
    end;
    Inc(i);
  end;
  ctx^.numThreads := numThreads;

  Result := ctx;
end;

procedure FL2POOL_free(ctx: PFL2POOL_ctx);
begin
  if ctx = nil then
    Exit;
  FL2POOL_join(ctx);
  FL2_pthread_mutex_destroy(ctx^.queueMutex);
  FL2_pthread_cond_destroy(ctx^.busyCond);
  FL2_pthread_cond_destroy(ctx^.newJobsCond);
  SetLength(ctx^.threads, 0);
  Dispose(ctx);
end;

function FL2POOL_sizeof(ctx: PFL2POOL_ctx): size_t;
begin
  if ctx = nil then
    Exit(0);   { supports sizeof nil }
  Result := SizeOf(FL2POOL_ctx) + ctx^.numThreads * SizeOf(FL2_pthread_t);
end;

procedure FL2POOL_addRange(ctxVoid: Pointer; func: FL2POOL_function;
  opaque: Pointer; first, last: NativeInt);
var
  ctx: PFL2POOL_ctx;
begin
  ctx := PFL2POOL_ctx(ctxVoid);
  if ctx = nil then
    Exit;

  { Callers always wait for jobs to complete before adding a new set }
  Assert(ctx^.numThreadsBusy = 0);

  FL2_pthread_mutex_lock(ctx^.queueMutex);
  ctx^.func := func;
  ctx^.opaque := opaque;
  ctx^.queueIndex := first;
  ctx^.queueEnd := last;
  FL2_pthread_cond_broadcast(ctx^.newJobsCond);
  FL2_pthread_mutex_unlock(ctx^.queueMutex);
end;

procedure FL2POOL_add(ctxVoid: Pointer; func: FL2POOL_function;
  opaque: Pointer; n: NativeInt);
begin
  FL2POOL_addRange(ctxVoid, func, opaque, n, n + 1);
end;

function FL2POOL_waitAll(ctxVoid: Pointer; timeout: Cardinal): Integer;
var
  ctx: PFL2POOL_ctx;
begin
  ctx := PFL2POOL_ctx(ctxVoid);
  if (ctx = nil) or
     ((ctx^.numThreadsBusy = 0) and (ctx^.queueIndex >= ctx^.queueEnd)) or
     (ctx^.shutdown <> 0) then
    Exit(0);

  FL2_pthread_mutex_lock(ctx^.queueMutex);
  { Need to test for queueIndex < queueEnd in case not all jobs have started }
  if timeout <> 0 then
  begin
    if ((ctx^.numThreadsBusy <> 0) or (ctx^.queueIndex < ctx^.queueEnd)) and
       (ctx^.shutdown = 0) then
      FL2_pthread_cond_timedwait(ctx^.busyCond, ctx^.queueMutex, timeout);
  end
  else
  begin
    while ((ctx^.numThreadsBusy <> 0) or (ctx^.queueIndex < ctx^.queueEnd)) and
          (ctx^.shutdown = 0) do
      FL2_pthread_cond_wait(ctx^.busyCond, ctx^.queueMutex);
  end;
  FL2_pthread_mutex_unlock(ctx^.queueMutex);

  { C: return ctx->numThreadsBusy && !ctx->shutdown;  -- read after unlocking,
    exactly as in the original. }
  if (ctx^.numThreadsBusy <> 0) and (ctx^.shutdown = 0) then
    Result := 1
  else
    Result := 0;
end;

function FL2POOL_threadsBusy(ctxVoid: Pointer): size_t;
begin
  Result := PFL2POOL_ctx(ctxVoid)^.numThreadsBusy;
end;

end.
