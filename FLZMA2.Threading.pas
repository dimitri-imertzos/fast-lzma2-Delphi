unit FLZMA2.Threading;

{*
  Fast-LZMA2 -- pure Delphi port.

  MODULE 2a of 7: Threading primitives.

  Translated from:
    fl2_threading.h / fl2_threading.c  (Tino Reichardt, zstdmt)
    util.c  -- UTIL_countPhysicalCores, Windows branch  (Yann Collet)

  Original code is dual-licensed BSD-style / GPLv2. This translation carries
  the same licensing.

  The C header wrapped Win32 CRITICAL_SECTION / CONDITION_VARIABLE and POSIX
  pthreads behind one set of FL2_pthread_* macros. Both branches are ported
  here for the same reason the original carried both: MYTHREAD_VISTA is the
  production path on Win64, and the POSIX path lets the pool logic in module
  2b be stress-tested under Free Pascal before it is trusted on Windows.

  IMPORTANT (Delphi): threads are started through System.BeginThread rather
  than raw CreateThread. BeginThread sets IsMultiThread, without which the
  Delphi memory manager does not serialise its heap -- and the encoder
  allocates from worker threads. Using CreateThread here would produce rare,
  data-dependent heap corruption that looks exactly like a codec bug.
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
{$IFDEF MSWINDOWS}
  Winapi.Windows,
{$ENDIF}
  FLZMA2.Common;

{ ============================================================================
    Mutex  (FL2_pthread_mutex_*)
  ============================================================================ }

type
{$IFDEF MSWINDOWS}
  FL2_pthread_mutex_t = TRTLCriticalSection;
{$ELSE}
  { pthread_mutex_t is 40 bytes on x86-64 Linux. Held opaquely; only the
    pthread entry points ever look inside it. }
  FL2_pthread_mutex_t = record
    opaque: array[0..39] of Byte;
  end;
{$ENDIF}
  PFL2_pthread_mutex_t = ^FL2_pthread_mutex_t;

function  FL2_pthread_mutex_init(var m: FL2_pthread_mutex_t): Integer;
procedure FL2_pthread_mutex_destroy(var m: FL2_pthread_mutex_t);
procedure FL2_pthread_mutex_lock(var m: FL2_pthread_mutex_t);
procedure FL2_pthread_mutex_unlock(var m: FL2_pthread_mutex_t);

{ ============================================================================
    Condition variable  (FL2_pthread_cond_*)
  ============================================================================ }

type
{$IFDEF MSWINDOWS}
  { RTL_CONDITION_VARIABLE is a single pointer-sized opaque field. Declared
    locally rather than relying on Winapi.Windows, which only gained
    TRTLConditionVariable in later Delphi versions. }
  FL2_pthread_cond_t = record
    Ptr: Pointer;
  end;
{$ELSE}
  { pthread_cond_t is 48 bytes on x86-64 Linux. }
  FL2_pthread_cond_t = record
    opaque: array[0..47] of Byte;
  end;
{$ENDIF}
  PFL2_pthread_cond_t = ^FL2_pthread_cond_t;

function  FL2_pthread_cond_init(var c: FL2_pthread_cond_t): Integer;
procedure FL2_pthread_cond_destroy(var c: FL2_pthread_cond_t);
procedure FL2_pthread_cond_wait(var c: FL2_pthread_cond_t;
                                var m: FL2_pthread_mutex_t);
procedure FL2_pthread_cond_timedwait(var c: FL2_pthread_cond_t;
                                     var m: FL2_pthread_mutex_t;
                                     timeout_ms: U32);
procedure FL2_pthread_cond_signal(var c: FL2_pthread_cond_t);
procedure FL2_pthread_cond_broadcast(var c: FL2_pthread_cond_t);

{ ============================================================================
    Threads  (FL2_pthread_create / FL2_pthread_join)

    The C wrapper stores the start routine and its argument inside the thread
    record and reuses the `arg` field to carry the routine's return value back
    to whoever joins. That is preserved here.
  ============================================================================ }

type
  FL2_start_routine = function(arg: Pointer): Pointer;

  { The handle width differs by platform: a Windows kernel HANDLE is
    pointer-sized, while on POSIX what BeginThread hands back is a pthread_t.
    THandle is only 32 bits on some targets, which would silently truncate the
    latter to zero, so the correct type is selected explicitly. }
{$IFDEF FPC}
  TFL2ThreadHandle = TThreadID;
{$ELSE}
  TFL2ThreadHandle = THandle;
{$ENDIF}

  FL2_pthread_t = record
    handle: TFL2ThreadHandle;
    start_routine: FL2_start_routine;
    arg: Pointer;
  end;
  PFL2_pthread_t = ^FL2_pthread_t;

function FL2_pthread_create(var thread: FL2_pthread_t;
                            start_routine: FL2_start_routine;
                            arg: Pointer): Integer;

{ Note: the C signature took the thread record BY VALUE, which meant it could
  not clear the handle it had just waited on -- and it never called
  CloseHandle, so every pooled thread leaked a kernel handle for the life of
  the process. Taking it by var here lets the handle be closed exactly once.
  This is a leak fix only; it has no effect on the compressed stream. }
function FL2_pthread_join(var thread: FL2_pthread_t;
                          value_ptr: PPointer): Integer;

{ ============================================================================
    Thread-count helpers
  ============================================================================ }

{ util.c -- number of physical (not logical) cores. Result is cached, as in
  the original's function-static. }
function UTIL_countPhysicalCores: Integer;

{ fl2_threading.c -- 0 means "use all cores"; clamp to FL2_MAXTHREADS. }
function FL2_checkNbThreads(nbThreads: Cardinal): Cardinal;

implementation

{$IFNDEF MSWINDOWS}
uses
  BaseUnix, UnixType;
{$ENDIF}

{ ============================================================================
    Windows backend
  ============================================================================ }

{$IFDEF MSWINDOWS}

const
  kernel32 = 'kernel32.dll';

{ Declared locally with explicit external names so this unit does not depend
  on which Delphi version first exposed the condition-variable API. }
procedure Win_InitializeConditionVariable(var CV: FL2_pthread_cond_t); stdcall;
  external kernel32 name 'InitializeConditionVariable';
function Win_SleepConditionVariableCS(var CV: FL2_pthread_cond_t;
  var CS: FL2_pthread_mutex_t; dwMilliseconds: DWORD): BOOL; stdcall;
  external kernel32 name 'SleepConditionVariableCS';
procedure Win_WakeConditionVariable(var CV: FL2_pthread_cond_t); stdcall;
  external kernel32 name 'WakeConditionVariable';
procedure Win_WakeAllConditionVariable(var CV: FL2_pthread_cond_t); stdcall;
  external kernel32 name 'WakeAllConditionVariable';

{ --- mutex --- }

function FL2_pthread_mutex_init(var m: FL2_pthread_mutex_t): Integer;
begin
  { C: (InitializeCriticalSection((a)), 0) }
  InitializeCriticalSection(m);
  Result := 0;
end;

procedure FL2_pthread_mutex_destroy(var m: FL2_pthread_mutex_t);
begin
  DeleteCriticalSection(m);
end;

procedure FL2_pthread_mutex_lock(var m: FL2_pthread_mutex_t);
begin
  EnterCriticalSection(m);
end;

procedure FL2_pthread_mutex_unlock(var m: FL2_pthread_mutex_t);
begin
  LeaveCriticalSection(m);
end;

{ --- condition variable --- }

function FL2_pthread_cond_init(var c: FL2_pthread_cond_t): Integer;
begin
  { C: (InitializeConditionVariable((a)), 0) }
  Win_InitializeConditionVariable(c);
  Result := 0;
end;

procedure FL2_pthread_cond_destroy(var c: FL2_pthread_cond_t);
begin
  { C: no delete -- condition variables need no teardown on Windows. }
end;

procedure FL2_pthread_cond_wait(var c: FL2_pthread_cond_t;
                                var m: FL2_pthread_mutex_t);
begin
  Win_SleepConditionVariableCS(c, m, INFINITE);
end;

procedure FL2_pthread_cond_timedwait(var c: FL2_pthread_cond_t;
                                     var m: FL2_pthread_mutex_t;
                                     timeout_ms: U32);
begin
  Win_SleepConditionVariableCS(c, m, DWORD(timeout_ms));
end;

procedure FL2_pthread_cond_signal(var c: FL2_pthread_cond_t);
begin
  Win_WakeConditionVariable(c);
end;

procedure FL2_pthread_cond_broadcast(var c: FL2_pthread_cond_t);
begin
  Win_WakeAllConditionVariable(c);
end;

{$ELSE}

{ ============================================================================
    POSIX backend -- validation builds only
  ============================================================================ }

const
  libpthread = 'c';   // glibc 2.34+ folds libpthread into libc

function pthread_mutex_init(var m: FL2_pthread_mutex_t; attr: Pointer): Integer; cdecl; external libpthread;
function pthread_mutex_destroy(var m: FL2_pthread_mutex_t): Integer; cdecl; external libpthread;
function pthread_mutex_lock(var m: FL2_pthread_mutex_t): Integer; cdecl; external libpthread;
function pthread_mutex_unlock(var m: FL2_pthread_mutex_t): Integer; cdecl; external libpthread;

function pthread_cond_init(var c: FL2_pthread_cond_t; attr: Pointer): Integer; cdecl; external libpthread;
function pthread_cond_destroy(var c: FL2_pthread_cond_t): Integer; cdecl; external libpthread;
function pthread_cond_wait(var c: FL2_pthread_cond_t; var m: FL2_pthread_mutex_t): Integer; cdecl; external libpthread;
function pthread_cond_timedwait(var c: FL2_pthread_cond_t; var m: FL2_pthread_mutex_t;
  const abstime: timespec): Integer; cdecl; external libpthread;
function pthread_cond_signal(var c: FL2_pthread_cond_t): Integer; cdecl; external libpthread;
function pthread_cond_broadcast(var c: FL2_pthread_cond_t): Integer; cdecl; external libpthread;

function FL2_pthread_mutex_init(var m: FL2_pthread_mutex_t): Integer;
begin
  Result := pthread_mutex_init(m, nil);
end;

procedure FL2_pthread_mutex_destroy(var m: FL2_pthread_mutex_t);
begin
  pthread_mutex_destroy(m);
end;

procedure FL2_pthread_mutex_lock(var m: FL2_pthread_mutex_t);
begin
  pthread_mutex_lock(m);
end;

procedure FL2_pthread_mutex_unlock(var m: FL2_pthread_mutex_t);
begin
  pthread_mutex_unlock(m);
end;

function FL2_pthread_cond_init(var c: FL2_pthread_cond_t): Integer;
begin
  Result := pthread_cond_init(c, nil);
end;

procedure FL2_pthread_cond_destroy(var c: FL2_pthread_cond_t);
begin
  pthread_cond_destroy(c);
end;

procedure FL2_pthread_cond_wait(var c: FL2_pthread_cond_t;
                                var m: FL2_pthread_mutex_t);
begin
  pthread_cond_wait(c, m);
end;

function gettimeofday(var tv: timeval; tz: Pointer): Integer; cdecl;
  external libpthread name 'gettimeofday';

{ mythread_condtime_set from fl2_threading.h (originally from XZ, Lasse Collin) }
procedure mythread_condtime_set(out condtime: timespec; timeout_ms: U32);
var
  now: timeval;
begin
  condtime.tv_sec  := timeout_ms div 1000;
  condtime.tv_nsec := (timeout_ms mod 1000) * 1000000;

  gettimeofday(now, nil);

  condtime.tv_sec  := condtime.tv_sec + now.tv_sec;
  condtime.tv_nsec := condtime.tv_nsec + now.tv_usec * 1000;

  { tv_nsec must stay in [0, 999_999_999] }
  if condtime.tv_nsec >= 1000000000 then
  begin
    condtime.tv_nsec := condtime.tv_nsec - 1000000000;
    Inc(condtime.tv_sec);
  end;
end;

procedure FL2_pthread_cond_timedwait(var c: FL2_pthread_cond_t;
                                     var m: FL2_pthread_mutex_t;
                                     timeout_ms: U32);
var
  condtime: timespec;
begin
  mythread_condtime_set(condtime, timeout_ms);
  pthread_cond_timedwait(c, m, condtime);
end;

procedure FL2_pthread_cond_signal(var c: FL2_pthread_cond_t);
begin
  pthread_cond_signal(c);
end;

procedure FL2_pthread_cond_broadcast(var c: FL2_pthread_cond_t);
begin
  pthread_cond_broadcast(c);
end;

{$ENDIF}

{ ============================================================================
    Thread creation / join  (common to both backends)
  ============================================================================ }

{ Translation of the C `worker` routine in fl2_threading.c.
  It casts its argument to a thread record, calls the stored start routine,
  and stashes that routine's return value back into the record's arg field so
  whoever joins the thread can pick it up.

  The result type follows each compiler's TThreadFunc: Integer on Delphi,
  PtrInt on FPC. }
{$IFDEF FPC}
function FL2POOL_worker(Parameter: Pointer): PtrInt;
{$ELSE}
function FL2POOL_worker(Parameter: Pointer): Integer;
{$ENDIF}
var
  thread: PFL2_pthread_t;
begin
  thread := PFL2_pthread_t(Parameter);
  thread^.arg := thread^.start_routine(thread^.arg);
  Result := 0;
end;

function FL2_pthread_create(var thread: FL2_pthread_t;
                            start_routine: FL2_start_routine;
                            arg: Pointer): Integer;
var
  threadId: TThreadID;
begin
  thread.arg := arg;
  thread.start_routine := start_routine;
  { BeginThread stands in for _beginthreadex and, crucially, sets
    IsMultiThread so the RTL heap becomes thread-safe. }
{$IFDEF FPC}
  { FPC's six-argument form passes stacksize straight through and fails on 0,
    where Delphi reads 0 as "use the default"; the short form is equivalent. }
  thread.handle := BeginThread(FL2POOL_worker, @thread, threadId);
{$ELSE}
  { Delphi's System.BeginThread declares its result as Integer even though the
    value is a kernel HANDLE; the cast is deliberate. }
  thread.handle := TFL2ThreadHandle(BeginThread(nil, 0, FL2POOL_worker,
                                                @thread, 0, threadId));
{$ENDIF}

  if thread.handle = 0 then
    Result := -1     // C returned errno; only the zero/non-zero test is used
  else
    Result := 0;
end;

function FL2_pthread_join(var thread: FL2_pthread_t;
                          value_ptr: PPointer): Integer;
{$IFDEF MSWINDOWS}
var
  waitResult: DWORD;
begin
  if thread.handle = 0 then
    Exit(0);

  waitResult := WaitForSingleObject(thread.handle, INFINITE);

  { Not in the original -- see the note on the interface declaration. }
  CloseHandle(thread.handle);
  thread.handle := 0;

  case waitResult of
    WAIT_OBJECT_0:
      begin
        if value_ptr <> nil then
          value_ptr^ := thread.arg;
        Result := 0;
      end;
    WAIT_ABANDONED:
      Result := 22;                  // EINVAL
  else
    Result := Integer(GetLastError);
  end;
end;
{$ELSE}
begin
  if thread.handle = 0 then
    Exit(0);
  WaitForThreadTerminate(thread.handle, 0);
  CloseThread(thread.handle);
  thread.handle := 0;
  if value_ptr <> nil then
    value_ptr^ := thread.arg;
  Result := 0;
end;
{$ENDIF}

{ ============================================================================
    Thread-count helpers
  ============================================================================ }

{$IFDEF MSWINDOWS}

const
  RelationProcessorCore = 0;

type
  { SYSTEM_LOGICAL_PROCESSOR_INFORMATION, x64 layout:
      ULONG_PTR ProcessorMask   8 bytes
      DWORD     Relationship    4 bytes (+4 padding)
      union     ...            16 bytes
    = 32 bytes. The padding is spelled out so the size cannot drift with
    record alignment settings. }
  TSysLogicalProcInfo = packed record
    ProcessorMask: NativeUInt;
    Relationship: DWORD;
    Padding: DWORD;
    Reserved: array[0..1] of UInt64;
  end;
  PSysLogicalProcInfo = ^TSysLogicalProcInfo;

  TGetLogicalProcessorInformation = function(Buffer: PSysLogicalProcInfo;
    var ReturnLength: DWORD): BOOL; stdcall;

var
  g_numPhysicalCores: Integer = 0;   // the C function-static cache

function UTIL_countPhysicalCores: Integer;
var
  glpi: TGetLogicalProcessorInformation;
  done: Boolean;
  buffer, ptr: PSysLogicalProcInfo;
  returnLength: DWORD;
  byteOffset: size_t;
  rc: BOOL;
  sysinfo: TSystemInfo;
  count: Integer;
begin
  if g_numPhysicalCores <> 0 then
    Exit(g_numPhysicalCores);

  count := 0;
  buffer := nil;

  glpi := TGetLogicalProcessorInformation(
    GetProcAddress(GetModuleHandle('kernel32'),
                   'GetLogicalProcessorInformation'));

  if Assigned(glpi) then
  begin
    done := False;
    returnLength := 0;
    while not done do
    begin
      rc := glpi(buffer, returnLength);
      if not rc then
      begin
        if GetLastError = ERROR_INSUFFICIENT_BUFFER then
        begin
          if buffer <> nil then
            FL2_free(buffer);
          buffer := PSysLogicalProcInfo(FL2_malloc(returnLength));
          if buffer = nil then
            Break;   { C called exit(1) here; failing over to GetSystemInfo
                       is a far better answer inside a library. }
        end
        else
          Break;     // some other error -> fall through to GetSystemInfo
      end
      else
        done := True;
    end;

    if done and (buffer <> nil) then
    begin
      ptr := buffer;
      byteOffset := 0;
      while byteOffset + SizeOf(TSysLogicalProcInfo) <= returnLength do
      begin
        if ptr^.Relationship = RelationProcessorCore then
          Inc(count);
        Inc(ptr);
        Inc(byteOffset, SizeOf(TSysLogicalProcInfo));
      end;
      FL2_free(buffer);
      g_numPhysicalCores := count;
      Exit(count);
    end;

    if buffer <> nil then
      FL2_free(buffer);
  end;

  { failed: fall back on GetSystemInfo }
  GetSystemInfo(sysinfo);
  count := Integer(sysinfo.dwNumberOfProcessors);
  if count = 0 then
    count := 1;   // just in case
  g_numPhysicalCores := count;
  Result := count;
end;

{$ELSE}

var
  g_numPhysicalCores: Integer = 0;

function UTIL_countPhysicalCores: Integer;
begin
  if g_numPhysicalCores = 0 then
    g_numPhysicalCores := GetCPUCount;
  Result := g_numPhysicalCores;
end;

{$ENDIF}

function FL2_checkNbThreads(nbThreads: Cardinal): Cardinal;
begin
  Result := nbThreads;
  if Result = 0 then
  begin
    Result := Cardinal(UTIL_countPhysicalCores);
    { C: nbThreads += !nbThreads;  -- i.e. bump 0 to 1 }
    if Result = 0 then
      Result := 1;
  end;
  if Result > FL2_MAXTHREADS then
    Result := FL2_MAXTHREADS;
end;

end.
