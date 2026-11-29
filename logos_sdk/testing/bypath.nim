## A module library loaded by path, as a Runtime maps it, and driven as a Module
## Host drives it [IMPL; N-5d T1, from the harness ruling and Fable's review of
## T1]. For a module repository's contract suites: the library under test is
## the file its own build made, called only through its exported C symbols,
## against `kitruntime`'s Runtime stand-in and `fakeprovider`'s invocations.
##
## - `load` maps with `dlopen(path, RTLD_NOW or RTLD_LOCAL)` on POSIX, as the
##   Runtime's `mapLibrary` (`runtime/artifact.nim`, `MapFlags`; core's
##   `tests/test_bypath_flags.nim` compares the two), and with Nim's `loadLib`
##   elsewhere. Everything else here is POSIX only.
## - The surface is the host's (`host/endpoint.nim`): the deferred one when
##   `_MODULE_async_api` gives a valid descriptor; an invalid one fails the case
##   and is never used; no export, or null, means `_MODULE_dispatch` (INTERFACE
##   §2.9.2).
## - `start`, `call`, `submit`, `cancel`, `settle` and `stop` run each library
##   entry on a fresh thread (`freshthread`): a thread the library never saw.
##   The invocation is current (`kitruntime.activeContext`) around `dispatch`,
##   `submit` and `request_cancel`, as the host pushes its frame. Each entry has
##   a deadline: past it the process writes what it waited for and leaves with
##   `ExpiredStatus`, without destroy.
## - `stop` reaches `_MODULE_destroy` as the host does (`host/main.nim`): no new
##   call, then every invocation submitted completed and released and no
##   callback of it still running, within a bound, or the case fails first.
## - Every case runs in a child (`childCase`, `runChild`). A failed check, an
##   exception and the case's end leave by `_exit`; a fault or an abort ends it
##   by its signal, as a Module Host ends. The parent reads the output while it
##   waits and kills a child past its deadline.
## - Stricter than a host: `start` runs init on a thread that then ends, where
##   the host keeps one lifecycle thread for init and destroy. A library that
##   needs its init thread alive fails here and would not under a host.

{.push raises: [], gcsafe.}

import std/[dynlib, os]
import results
import ../abi/[checks, types]
import ./kitruntime

export dynlib

type
  NameFn* = ModuleNameFn
  InitFn* = ModuleInitFn
  DestroyFn* = ModuleDestroyFn
  CallSurfaceFn* = ModuleCallSurfaceFn
  AsyncApiFn* = ModuleAsyncApiFn

  Library* = object
    ## One module library's exported symbols, as `dlsym` finds them. No GC'd
    ## memory: suites share one across threads.
    handle*: LibHandle
    name*: NameFn
    init*: InitFn
    destroy*: DestroyFn
    callSurface*: CallSurfaceFn
    free*: FreeFn
    dispatch*: DispatchFn
    asyncApi*: AsyncApiFn ## nil when the library does not export it

  Surface* = enum
    viaDispatch ## `_MODULE_dispatch` and `_MODULE_free`
    viaDeferred ## the async API descriptor's `submit` (INTERFACE §2.9.2)

when defined(posix):
  import std/posix

  let LoadFlags* = RTLD_NOW or RTLD_LOCAL
    ## What `load` passes to `dlopen`: the Runtime's `MapFlags`.

proc load*(path, module: string): Library =
  ## The library at `path`, mapped as the Runtime maps it, with its symbols for
  ## `module`. A required symbol missing is a failed assertion.
  when defined(posix):
    let handle = cast[LibHandle](dlopen(cstring(path), LoadFlags))
    doAssert handle != nil, "dlopen failed: " & path & ": " & $dlerror()
  else:
    let handle = loadLib(path)
    doAssert handle != nil, "loadLib failed: " & path
  template symbol(T: typedesc, suffix: string, required = true): untyped =
    let p = handle.symAddr(cstring("logos_" & module & "_MODULE_" & suffix))
    doAssert p != nil or not required, "missing symbol " & module & " " & suffix
    cast[T](p)

  Library(
    handle: handle,
    name: symbol(NameFn, "name"),
    init: symbol(InitFn, "init"),
    destroy: symbol(DestroyFn, "destroy"),
    callSurface: symbol(CallSurfaceFn, "call_surface"),
    free: symbol(FreeFn, "free"),
    dispatch: symbol(DispatchFn, "dispatch"),
    asyncApi: symbol(AsyncApiFn, "async_api", required = false),
  )

proc pick*(lib: Library): Result[ptr LogosAsyncProviderApi, string] =
  ## The surface the Module Host would use: the descriptor for the deferred
  ## one, nil for dispatch. An invalid descriptor is an error, never a fallback
  ## to dispatch (INTERFACE §2.9.2: "it MUST NOT be invoked").
  if lib.asyncApi.isNil:
    return ok(nil)
  let api = lib.asyncApi()
  if api.isNil:
    return ok(nil)
  let c = checkAsyncProviderApi(api)
  if c.isErr:
    return
      err("the async API descriptor is invalid (INTERFACE §2.9.2): " & c.error.reason)
  ok(api)

when defined(posix):
  import std/[monotimes, times]
  import ../abi/cstatus
  import ./[fakeprovider, freshthread]

  export fakeprovider

  {.compile: "bypath.c".}

  proc lcnArm(
    label: cstring, ms: clong, status: cint
  ): cint {.importc: "lcn_bypath_arm", cdecl.}

  proc lcnDisarm(): cint {.importc: "lcn_bypath_disarm", cdecl.}

  const
    FailedStatus* = 1 ## a child case's failed check or exception
    ExpiredStatus* = 3 ## a child case's entry past its deadline
    CaseVar* = "LCN_BYPATH_CASE" ## names the case a child runs

  # The child's side ---------------------------------------------------------------------

  proc leave*(status: int) {.noreturn.} =
    ## Out of a child case: the output flushed, then `_exit`, as a Module Host
    ## leaves: no exit procedures, the library's threads not asked.
    flushFile(stdout)
    flushFile(stderr)
    exitnow(cint(status))

  proc say(line: string) =
    try:
      stderr.writeLine(line)
    except IOError:
      discard

  proc failCase*(why: string) {.noreturn.} =
    ## The case failed: one line on stderr, then `_exit(FailedStatus)`.
    say("bypath: the case failed: " & why)
    leave(FailedStatus)

  proc expire(what: string) {.noreturn.} =
    say("bypath: past its deadline: " & what)
    leave(ExpiredStatus)

  template need*(cond: bool, why = "") =
    ## A check in a child case: a false one fails the case.
    if not cond:
      failCase(astToStr(cond) & (if why.len > 0: ": " & why else: ""))

  proc caseName*(): string =
    ## The case this program runs as a child, or "".
    getEnv(CaseVar)

  template childCase*(id: string, body: untyped) =
    ## The case `id`, when this program runs as its child: signals at their
    ## default actions (`freshthread.defaultSignals`), then `body`, then
    ## `_exit(0)`. An exception fails the case.
    if caseName() == id:
      defaultSignals()
      try:
        body
      except CatchableError as e:
        failCase("raised " & $e.name & ": " & e.msg)
      except Defect as e:
        failCase("raised " & $e.name & ": " & e.msg)
      leave(0)

  # The parent's side --------------------------------------------------------------------

  type ChildEnd* = object ## How a child case ended.
    exited*: bool ## by `_exit` or exit, with `status`
    status*: int
    signal*: int ## by this signal, else 0
    timedOut*: bool ## killed at the parent's deadline
    output*: string ## its stdout and stderr, as written

  proc describe*(c: ChildEnd): string =
    let how =
      if c.timedOut:
        "killed at the parent's deadline"
      elif c.signal != 0:
        "ended by signal " & $c.signal
      elif c.exited:
        "exited with status " & $c.status
      else:
        "ended in an unknown way"
    how & "\n" & c.output

  proc passed*(c: ChildEnd): bool =
    ## The case ran to its end: status 0.
    c.exited and c.status == 0 and not c.timedOut

  proc runChild*(
      name: string, env: openArray[(string, string)] = [], deadlineMs = 120_000
  ): ChildEnd =
    ## This program run again as the child of case `name` (`childCase`), with
    ## `env` added to the environment. Its output is read while it runs; past
    ## `deadlineMs` it is killed.
    let self = getAppFilename()
    var envs: seq[string]
    for k, v in envPairs():
      if k != CaseVar:
        envs.add(k & "=" & v)
    envs.add(CaseVar & "=" & name)
    for (k, v) in env:
      envs.add(k & "=" & v)
    let argv = allocCStringArray([self])
    let envp = allocCStringArray(envs)
    defer:
      deallocCStringArray(argv)
      deallocCStringArray(envp)
    var fds: array[2, cint]
    doAssert pipe(fds) == 0, "bypath: pipe"
    flushFile(stdout)
    flushFile(stderr)
    let pid = fork()
    doAssert pid >= 0, "bypath: fork"
    if pid == 0:
      discard dup2(fds[1], 1)
      discard dup2(fds[1], 2)
      discard close(fds[0])
      discard close(fds[1])
      discard execve(argv[0], argv, envp)
      exitnow(127)
    discard close(fds[1])
    let began = getMonoTime()
    var
      status: cint
      reaped, eof: bool
      buf: array[4096, char]
      pfd = TPollfd(fd: fds[0], events: POLLIN)
    while not (reaped and eof):
      if not reaped and waitpid(pid, status, WNOHANG) == pid:
        reaped = true
      if not reaped and (getMonoTime() - began).inMilliseconds >= deadlineMs:
        discard kill(pid, SIGKILL)
        discard waitpid(pid, status, 0)
        reaped = true
        result.timedOut = true
      if eof:
        if not reaped:
          sleep(5)
        continue
      let n = poll(addr pfd, Tnfds(1), (if reaped: 0 else: 50))
      if n > 0:
        let r = read(fds[0], addr buf[0], buf.len)
        if r > 0:
          let at = result.output.len
          result.output.setLen(at + r)
          copyMem(addr result.output[at], addr buf[0], r)
        elif r == 0 or errno != EINTR:
          eof = true
      elif n == 0 and reaped:
        eof = true # a process the child started still holds the pipe
    discard close(fds[0])
    if WIFEXITED(status):
      result.exited = true
      result.status = int(WEXITSTATUS(status))
    elif WIFSIGNALED(status):
      result.signal = int(WTERMSIG(status))

  # Entries on fresh threads -------------------------------------------------------------

  type
    Kept = object
      ## A status copied on the thread that got it: its message and detail live
      ## in that thread's storage (INTERFACE §5.1), which ends with the thread.
      code: CErrorCode
      messageNil, detailNil: bool
      message: array[MaxMessageBytes + 2, char] ## one byte past the bound shows it
      detailLen: int
      detail: array[MaxDetailBytes + 1, uint8]

    InitArgs = object
      lib: ptr Library
      input: ptr LogosModuleInitInput
      context: ptr LogosModuleContext
      kept: Kept
      thread: int

    DispatchArgs = object
      lib: ptr Library
      context: ptr LogosModuleContext
      fi: ptr FakeInvocation
      kept: Kept
      responseNil: bool
      response: ptr UncheckedArray[uint8] ## C memory, a copy
      responseLen: int
      thread: int

    ProviderArgs = object ## `submit` or `request_cancel`
      op: ProviderOp
      context: ptr LogosModuleContext
      fi: ptr FakeInvocation
      thread: int

    DestroyArgs = object
      lib: ptr Library
      context: ptr LogosModuleContext
      thread: int

  proc keep(k: var Kept, r: LogosResult) =
    ## No Nim heap: called on a fresh thread.
    k.code = r.code
    k.messageNil = r.message.isNil
    if not k.messageNil:
      var n = 0
      while n <= MaxMessageBytes and r.message[n] != '\0':
        k.message[n] = r.message[n]
        inc n
      k.message[n] = '\0'
    k.detailNil = r.detail.isNil
    k.detailLen = min(int(r.detailLen), MaxDetailBytes + 1)
    if not k.detailNil:
      for i in 0 ..< k.detailLen:
        k.detail[i] = r.detail[i]

  proc restored(k: var Kept): LogosResult =
    LogosResult(
      code: k.code,
      message: (if k.messageNil: nil else: cast[cstring](addr k.message[0])),
      detail:
        (if k.detailNil: nil
        else: cast[ptr UncheckedArray[uint8]](addr k.detail[0])),
      detailLen: csize_t(k.detailLen),
    )

  proc runInit(arg: pointer) {.cdecl, lcnNoNimHeap: "unpacks its arguments, copies".} =
    let a = cast[ptr InitArgs](arg)
    a.thread = getThreadId()
    var ctx: ptr LogosModuleContext = nil
    let r = a.lib.init(a.input, addr ctx)
    a.context = ctx
    a.kept.keep(r)

  proc runDispatch(
      arg: pointer
  ) {.cdecl, lcnNoNimHeap: "unpacks its arguments, copies into C memory".} =
    let a = cast[ptr DispatchArgs](arg)
    a.thread = getThreadId()
    var outBuf: ptr UncheckedArray[uint8] = nil
    var outLen: csize_t = 0
    activeContext = addr a.fi.context
    let r = a.lib.dispatch(
      a.context,
      a.fi.inv.`method`,
      a.fi.inv.paramsCbor,
      a.fi.inv.paramsCborLen,
      addr outBuf,
      addr outLen,
    )
    activeContext = nil
    a.kept.keep(r)
    a.responseNil = outBuf.isNil
    a.responseLen = int(outLen)
    if not outBuf.isNil:
      a.response =
        cast[ptr UncheckedArray[uint8]](cMalloc(csize_t(max(int(outLen), 1))))
      if not a.response.isNil and outLen > 0:
        copyMem(a.response, outBuf, int(outLen))
      if r.code == CErrorCode(0):
        a.lib.free(a.context, outBuf) # as an ABI caller: the same instance's free

  proc runProvider(arg: pointer) {.cdecl, lcnNoNimHeap: "unpacks its arguments".} =
    let a = cast[ptr ProviderArgs](arg)
    a.thread = getThreadId()
    activeContext = addr a.fi.context
    a.op(a.context, addr a.fi.inv)
    activeContext = nil

  proc runDestroy(arg: pointer) {.cdecl, lcnNoNimHeap: "unpacks its arguments".} =
    let a = cast[ptr DestroyArgs](arg)
    a.thread = getThreadId()
    a.lib.destroy(a.context)

  proc armFor(what: string, ms: int) =
    doAssert lcnArm(cstring(what), clong(ms), cint(ExpiredStatus)) == 0,
      "bypath: the deadline could not be armed"

  proc disarm() =
    doAssert lcnDisarm() == 0, "bypath: the deadline could not be disarmed"

  # The instance -------------------------------------------------------------------------

  type
    Instance* = object ## One module instance, driven as a Module Host drives it.
      lib*: Library
      context*: ptr LogosModuleContext
      api*: ptr LogosAsyncProviderApi ## the deferred surface's descriptor, or nil
      deadlineMs*: int ## each entry's deadline
      threads*: seq[int] ## the threads init, each entry and destroy ran on, in order
      used: seq[int] ## the `fakes` slots it prepared

    Outcome* = object ## One call, as the host reads it.
      surface*: Surface
      status*: AbiCheck ## the result and outputs checked: code, message, detail
      response*: seq[byte] ## the response, on success
      invocation*: ptr FakeInvocation
        ## its fake: the context's uses, those after its end included

  var nextSlot: int ## the suite's thread only

  proc surface*(inst: Instance): Surface =
    if inst.api.isNil: viaDispatch else: viaDeferred

  proc code*(o: Outcome): ErrorCode =
    if o.status.isOk: ecOk else: o.status.error.code

  proc message*(o: Outcome): string =
    if o.status.isOk:
      ""
    else:
      o.status.error.message.get("")

  proc detail*(o: Outcome): seq[byte] =
    if o.status.isOk:
      @[]
    else:
      o.status.error.detail.get(@[])

  proc start*(
      lib: Library, input: LogosModuleInitInput, deadlineMs = 30_000
  ): Result[Instance, AbiFailure] =
    ## The surface picked (an invalid descriptor fails the case), then
    ## `_MODULE_init` on a fresh thread. Its failure, as the host checks it.
    let picked = lib.pick()
    if picked.isErr:
      failCase(picked.error)
    var
      l = lib
      inp = input
      a = InitArgs(lib: addr l, input: addr inp)
    armFor("_MODULE_init", deadlineMs)
    discard onFreshThread(runInit, addr a)
    disarm()
    let st = checkOutcome(a.kept.restored, contextShape(a.context))
    if st.isErr:
      return err(st.error)
    ok(
      Instance(
        lib: lib,
        context: a.context,
        api: picked.get,
        deadlineMs: deadlineMs,
        threads: @[a.thread],
      )
    )

  proc prepare(
      inst: var Instance, bare: string, params: openArray[byte]
  ): ptr FakeInvocation =
    ## The next `fakes` slot, once whatever it held was released.
    {.cast(gcsafe).}:
      let slot = nextSlot
      nextSlot = (nextSlot + 1) mod fakes.len
      let old = addr fakes[slot]
    if not old.methodName.isNil and not old.quiet:
      failCase("every fake invocation slot is in flight")
    if slot notin inst.used:
      inst.used.add(slot)
    prepareFake(slot, bare, params)

  proc releaseResponse(inst: Instance, fi: ptr FakeInvocation) =
    ## The completion's response owner, released on a fresh thread.
    let o = fi.owner
    fi.owner = LogosResponseOwner()
    if not o.release.isNil:
      armFor("the response release of " & fi.methodOf, inst.deadlineMs)
      discard freshRelease(o)
      disarm()

  proc submit*(
      inst: var Instance, bare: string, params: openArray[byte]
  ): ptr FakeInvocation =
    ## `bare` submitted on the deferred surface; `settle` waits for it.
    doAssert not inst.api.isNil, "bypath: the dispatch surface has no submit"
    let fi = inst.prepare(bare, params)
    var a = ProviderArgs(op: inst.api.submit, context: inst.context, fi: fi)
    armFor("submit of " & bare, inst.deadlineMs)
    discard onFreshThread(runProvider, addr a)
    disarm()
    inst.threads.add(a.thread)
    fi

  proc cancel*(inst: var Instance, fi: ptr FakeInvocation): bool =
    ## As the host cancels (INTERFACE l.2102-2103): the context says so first, then
    ## `request_cancel` on a fresh thread with the invocation current. False when
    ## the descriptor's hook is null (l.2068): the flag alone is set.
    fi.cancelled.store(true)
    if inst.api.isNil or inst.api.requestCancel.isNil:
      return false
    var a = ProviderArgs(op: inst.api.requestCancel, context: inst.context, fi: fi)
    armFor("request_cancel of " & fi.methodOf, inst.deadlineMs)
    discard onFreshThread(runProvider, addr a)
    disarm()
    inst.threads.add(a.thread)
    true

  proc settle*(inst: Instance, fi: ptr FakeInvocation, deadlineMs = -1): Outcome =
    ## The completion of a submitted invocation once it was released, within the
    ## deadline (else the process leaves with `ExpiredStatus`); its response
    ## owner is then released.
    let ms = (if deadlineMs < 0: inst.deadlineMs else: deadlineMs)
    let began = getMonoTime()
    while not fi.released.load:
      if (getMonoTime() - began).inMilliseconds >= ms:
        expire("the completion and release of " & fi.methodOf)
      sleep(1)
    result.surface = viaDeferred
    result.invocation = fi
    result.status = fi.status
    if result.status.isOk:
      result.response = fi.responseOf
    inst.releaseResponse(fi)

  proc call*(inst: var Instance, bare: string, params: openArray[byte]): Outcome =
    ## One call of `bare` on the instance's surface, to its end.
    if not inst.api.isNil:
      return inst.settle(inst.submit(bare, params))
    let fi = inst.prepare(bare, params)
    var a = DispatchArgs(lib: addr inst.lib, context: inst.context, fi: fi)
    armFor("_MODULE_dispatch of " & bare, inst.deadlineMs)
    discard onFreshThread(runDispatch, addr a)
    disarm()
    fi.released.store(true) # the invocation ended: a later context use is late
    inst.threads.add(a.thread)
    result.surface = viaDispatch
    result.invocation = fi
    let p = (if a.responseNil: nil else: pointer(a.response))
    result.status =
      checkOutcome(a.kept.restored, bufferShape(p, csize_t(a.responseLen)))
    if result.status.isOk and not a.response.isNil:
      result.response = newSeq[byte](a.responseLen)
      if a.responseLen > 0:
        copyMem(addr result.response[0], a.response, a.responseLen)
    if not a.response.isNil:
      cFree(a.response)

  proc stop*(inst: var Instance, boundMs = 10_000) =
    ## `_MODULE_destroy`, reached as the host reaches it: no new call, then
    ## every invocation submitted released and no callback of it still running,
    ## within `boundMs`, else the case fails before destroy; responses not yet
    ## released are released. Then destroy on a fresh thread, under the deadline.
    let began = getMonoTime()
    for slot in inst.used:
      {.cast(gcsafe).}:
        let fi = addr fakes[slot]
      while not fi.quiet:
        if (getMonoTime() - began).inMilliseconds >= boundMs:
          failCase(
            "an invocation of " & fi.methodOf & " was still in flight " & $boundMs &
              " ms after the calls stopped: destroy would have run over it"
          )
        sleep(1)
      inst.releaseResponse(fi)
    var a = DestroyArgs(lib: addr inst.lib, context: inst.context)
    armFor("_MODULE_destroy", inst.deadlineMs)
    discard onFreshThread(runDestroy, addr a)
    disarm()
    inst.threads.add(a.thread)
    inst.context = nil

{.pop.}
