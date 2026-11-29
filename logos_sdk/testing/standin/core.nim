## The consumer stand-in's shared core (SDK-2a, I181; `stepSDK-2a-plan.md` §2)
## [IMPL]: its records, its one lock, its workers, its timer and the
## witness's frames. One stage per child process (`bypath.childCase`).
##
## - Shared state lives in C memory only: one `Stage` from `createShared`
##   with fixed record arrays, and byte copies in `allocShared` buffers. GC'd
##   values stay on the thread that made them, so refc holds as orc does.
## - Records are never reused: a released handle, call or buffer stays as its
##   tombstone until the child ends, so a second release or a use after release
##   is seen and is not itself undefined (plan §4).
## - The lock is never held across a call into a library, and every change
##   under it wakes the waiters (`changed`).
## - Every operation a library calls starts with `bindingEnter`; the stage's
##   own threads are this image's.

{.push raises: [], gcsafe.}

import std/[locks, monotimes, os, times]
import ../../abi/[checks, cstatus, types]
import ../../iface/outcome
import ../bypath

export locks, monotimes, times, checks, cstatus, types, outcome, bypath

const
  MaxConsumers* = 8
  MaxProviders* = 8
  MaxRoutes* = 64
  MaxHandles* = 64
  MaxSubs* = 256
  MaxCalls* = 1024
  MaxBufs* = 8192
  NameBytes* = 160
  RuntimeEventQueue* = 1024 ## [G176] `EngineLimits.eventQueue`'s default
  RuntimeEventQueueBytes* = 16 * 1024 * 1024 ## [G176] `eventQueueBytes`'s default
  RuntimeRcQueue* = 256 ## [G178] `EngineLimits.rcQueue`'s default
  WithinFallbackMs* = 100 ## [plan §6] `endWithin`: a report no operation took
  WindowBoundMs* = 2000 ## [plan §6] a forced window's wait for its callback to begin

type
  Order* = enum
    ## [plan §6] How end reports and completions are scheduled. `runtime` is the
    ## Runtime's; the others are orders the spec allows and the Runtime never
    ## takes.
    runtime ## posted to workers in decision order
    endFirst ## [SPEC INTERFACE l.1465-1466] an end report before what was admitted
    endLast
      ## [SPEC INTERFACE l.1465-1466] an end report after it; at a consumer's
      ## stop, none: destroy's release suppresses it (l.1461)
    endWithin ## [SPEC INTERFACE l.1467] on the thread of the next operation
    inline ## [SPEC INTERFACE l.2011] a completion before `submit` returns

  Limits* = object ## The bounds the stage copies (plan §3, rows 6 and 8).
    eventQueue*, eventQueueBytes*, rcQueue*: int

  Name* = object ## a short text in shared memory
    len*: int
    data*: array[NameBytes, char]

  Buf* = object ## bytes in shared memory; `p` nil for none
    p*: ptr UncheckedArray[uint8]
    len*: int

  EndState* = enum
    esNone ## no end report
    esScheduled ## decided, its report not begun
    esRunning
    esDone
    esSuppressed ## a release took it before it began

  EndPoint* = enum
    ## [plan §5] Where a scripted route end happens.
    epNone
    epBeforeRegistration ## before `observe_end` installs: it returns the code
    epObserveWindow ## after installation, before `observe_end` returns
    epWhileAdmitted ## once a call on the route is admitted, before its provider runs
    epWhileHandler ## while a handler of the route runs

  RouteKind* = enum
    rkReady
    rkClosed
    rkFailed
    rkRevoked

  ProviderRec* = object
    used*: bool
    module*: Name
    id*: Name ## its provider id, and its module instance id
    lib*: Library
    context*: ptr LogosModuleContext
    api*: ptr LogosAsyncProviderApi ## the deferred surface, or nil
    surface*: Buf ## `_MODULE_call_surface`'s bytes
    schema*: Buf ## its primary contract's `logos.schema_response`
    root*: ContractRoot
    events*: bool ## its surface declares an event
    stateDir*: Name
    config*: Buf
    started*, stopping*, destroyed*: bool
    inFlight*: int ## admitted calls not yet returned (row 13)

  ConsumerRec* = object
    used*: bool
    module*: Name
    id*: Name ## its module instance id
    lib*: Library
    context*: ptr LogosModuleContext
    api*: ptr LogosAsyncProviderApi
    binding*: LogosRuntimeControlBinding
    surface*: Buf
    events*: bool
    stateDir*: Name
    config*: Buf
    rcValid*: bool ## false once its stop is committed: NOT_READY (row 13)
    started*, stopping*, destroying*, destroyed*: bool
    subEnd*: LogosSubscriptionEndHandler ## the binding's registration
    subEndUser*: pointer
    reports*: int ## `report_failure` calls served
    lastReport*: Name
    lastReportSome*: bool
    published*: int ## its own publications the stage took

  RouteRec* = object ## a route `establish_route` made
    used*: bool
    id*: Name
    consumer*, provider*: int
    kind*: RouteKind
    endCode*: CErrorCode ## 0 while ready

  HandleRec* = object ## one materialized handle of a route
    used*, released*: bool
    route*, consumer*, provider*: int
    schema*: Buf ## materialize's construction input
    root*: ContractRoot
    endCode*: CErrorCode ## 0 while live: the first terminal code
    endState*: EndState
    endHandler*: LogosRouteEndHandler
    endUser*: pointer
    subEnd*: LogosSubscriptionEndHandler
    subEndUser*: pointer
    ops*: int ## operations in flight on it (W9)
    opThread*: int ## the thread of the one in flight
    within*: bool ## [endWithin] its end report waits for the next operation
    withinSince*: MonoTime
    endThread*: int ## the thread running its end report
    buffers*: int ## response buffers it gave and that were not released (W11)

  Delivery* = object ## one queued event, in shared memory
    next*: ptr Delivery
    seq*: int
    name*: Name
    data*: Buf

  SubRec* = object
    used*, active*, ended*: bool
    released*: bool ## unsubscribed by the module (W6 for the binding's)
    consumer*, handle*: int ## handle -1: the Runtime Control binding
    id*: LogosSubscriptionId
    event*: Name
    handler*: LogosEventHandler
    user*: pointer
    gate*: int ## the thread in its handler, 0 when free
    head*, tail*: ptr Delivery
    qLen*, qBytes*: int
    nextSeq*: int
    pending*: int ## Runtime Control deliveries posted and not begun (G178)
    ran*: int ## handler invocations that began
    endState*: EndState ## its subscription-end report

  CallPhase* = enum
    cpPrepared
    cpSubmitted
    cpDecided ## a terminal outcome, its completion not begun
    cpCompleting
    cpCompleted
    cpSuppressed ## decided, never to complete: the consumer ended
    cpDiscarded ## released before submission

  CallRec* = object
    used*, released*, releasing*: bool
    consumer*, handle*: int ## handle -1: a Runtime Control call
    meth*: Name
    params*: Buf
    complete*: LogosAsyncCompleteFn
    user*: pointer
    hasTimeout*: bool
    timeoutMs*: uint64
    phase*: CallPhase
    cancelledEarly*, admitted*, started*: bool
    dispatched*: bool ## its provider's `submit` returned, or it never will
    inlinePending*: bool ## [inline] decided inside `submit`, which completes it
    ops*: int ## `submit` and `cancel` in flight (W5)
    submitThread*: int ## the thread in `submit`, while it runs
    deadline*: MonoTime
    code*: CErrorCode ## the decision
    message*, detail*, response*: Buf
    slot*: int ## its provider invocation's `fakes` slot, -1 when none
    completeThread*: int
    completions*: int

  BufRec* = object ## a response buffer the stage gave a consumer
    used*, released*: bool
    consumer*, handle*: int ## handle -1: the Runtime Control binding
    p*: pointer

  JobKind* = enum
    jkNone
    jkComplete ## a: call
    jkRouteEnd ## a: handle
    jkSubEnd ## a: sub, code: reason
    jkRcEvent ## a: sub, b: the delivery
    jkCall ## a: call, run on a call worker
    jkCancel ## a: call: a deferred provider's `request_cancel`
    jkEndRoute ## a: route, code: reason (a scripted end, on another thread)
    jkWindow ## a: sub, b: the delivery: the `subscribe` window's (plan §6)

  Job* = object
    kind*: JobKind
    a*: int
    b*: pointer
    code*: CErrorCode

  JobQueue* = object
    jobs*: array[4096, Job]
    head*, len*: int

  SlotUse* = enum
    suFree
    suProvider ## a route call's provider invocation: `slotCall` names it
    suConsumer ## the test's call of a consumer method

  Script* = object
    ## [plan §5] The outcomes a test sets, before `start` or under `locked`.
    establishFail*: CErrorCode ## nonzero: `establish_route` fails with it
    establishRoutes*: int ## -1: the Runtime's choice; else this many routes
    establishPartial*: bool
    establishState*: RouteKind ## a state other than ready (the kit refuses it)
    establishContinuation*: bool
    materializeFail*: CErrorCode ## nonzero: `materialize_route` fails with it
    materializeRoute*: Name ## for this route only; empty: every route
    endAt*: EndPoint ## the next route operation this applies to takes it
    endReason*: CErrorCode
    subscribeWindow*: bool ## [l.1398] a delivery begins before `subscribe` returns
    windowData*: Buf ## that delivery's payload

  Stage* = object
    order*: Order
    limits*: Limits
    script*: Script
    consumers*: array[MaxConsumers, ConsumerRec]
    providers*: array[MaxProviders, ProviderRec]
    routes*: array[MaxRoutes, RouteRec]
    handles*: array[MaxHandles, HandleRec]
    subs*: array[MaxSubs, SubRec]
    calls*: array[MaxCalls, CallRec]
    bufs*: array[MaxBufs, BufRec]
    nConsumers*, nProviders*, nRoutes*, nHandles*, nSubs*, nCalls*, nBufs*: int
    slots*: array[72, SlotUse]
    slotCall*: array[72, int]
    nextSlot*: int
    lifeQ*, callQ*, rcQ*: JobQueue
    lateCallbacks*: int ## callbacks begun after their release returned
    dropped*: int ## events a subscriber's contract refused (row 10)
    diagnostics*: int ## second submits and completions the stage ignored
    entryThread*: int ## [row 1] the thread a prepared call last entered provider code on
    entryDeferred*: bool ## through the deferred `submit`, else `_MODULE_dispatch`
    caseDeadline*: MonoTime
    workers*: int ## workers running a job now

var
  stageLock*: Lock
  stageCond*: Cond ## any record changed: waiters look again
  lifeCond*, callCond*, rcCond*: Cond
  stage*: ptr Stage
  lifeWorkers: array[4, Thread[int]]
  callWorkers: array[4, Thread[int]]
  rcWorker: Thread[int]
  timer: Thread[int]

func runtimeLimits*(): Limits =
  ## The Runtime's defaults (plan §3, row 9): the core suite compares them
  ## with `effective(EngineLimits())`.
  Limits(
    eventQueue: RuntimeEventQueue,
    eventQueueBytes: RuntimeEventQueueBytes,
    rcQueue: RuntimeRcQueue,
  )

# Names and buffers ----------------------------------------------------------------------

proc toName*(s: string): Name =
  let n = min(s.len, NameBytes - 1)
  result.len = n
  for i in 0 ..< n:
    result.data[i] = s[i]

proc toName*(s: cstring): Name =
  if s.isNil:
    return
  var n = 0
  while n < NameBytes - 1 and s[n] != '\0':
    result.data[n] = s[n]
    inc n
  result.len = n

proc `$`*(n: Name): string =
  result = newString(n.len)
  for i in 0 ..< n.len:
    result[i] = n.data[i]

proc `==`*(a, b: Name): bool =
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if a.data[i] != b.data[i]:
      return false
  true

proc cstr*(n: ptr Name): cstring =
  ## NUL-terminated in place: `data` always has a byte past `len`.
  n.data[n.len] = '\0'
  cast[cstring](addr n.data[0])

proc copyBuf*(p: ptr UncheckedArray[uint8], len: int): Buf =
  ## A copy in shared memory; at least one byte is allocated.
  result.len = len
  result.p = cast[ptr UncheckedArray[uint8]](allocShared0(max(len, 1)))
  if len > 0 and not p.isNil:
    copyMem(result.p, p, len)

proc copyBuf*(bytes: openArray[byte]): Buf =
  if bytes.len == 0:
    copyBuf(nil, 0)
  else:
    copyBuf(cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0]), bytes.len)

proc copyText*(s: string): Buf =
  ## `s` with a NUL after it.
  result.len = s.len
  result.p = cast[ptr UncheckedArray[uint8]](allocShared0(s.len + 1))
  for i, c in s:
    result.p[i] = uint8(c)

proc free*(b: var Buf) =
  if not b.p.isNil:
    deallocShared(b.p)
  b = Buf()

proc bytes*(b: Buf): seq[byte] =
  result = newSeq[byte](b.len)
  for i in 0 ..< b.len:
    result[i] = b.p[i]

proc text*(b: Buf): string =
  result = newString(b.len)
  for i in 0 ..< b.len:
    result[i] = char(b.p[i])

proc ptrOf*(b: Buf): ptr UncheckedArray[uint8] =
  ## nil for an empty buffer, as a C caller passes none.
  if b.len == 0: nil else: b.p

# Output and findings ----------------------------------------------------------------------

proc cAbort*() {.importc: "abort", header: "<stdlib.h>", noreturn.}

proc say*(line: string) =
  try:
    stderr.writeLine(line)
    stderr.flushFile()
  except IOError:
    discard

proc finding*(what, spec: string) {.noreturn.} =
  ## [plan §4] A misuse the witness saw: the case fails at once, on this
  ## thread, before any wait the misuse would deadlock.
  failCase("stand-in witness: " & what & " [SPEC INTERFACE " & spec & "]")

proc refused*(what: string) {.noreturn.} =
  ## [plan §3] Something the stage does not serve: named on stderr, then
  ## `abort`, as `kitruntime` refuses.
  say("standin: the library called " & what & ", which this stand-in does not serve")
  cAbort()

proc fault*(what: string) {.noreturn.} =
  ## The stage's own fault (W7, a full table): the case fails.
  failCase("stand-in: " & what)

# The witness's frames (plan §4) ---------------------------------------------------------

type
  FrameKind* = enum
    fkCompletion ## id: call
    fkHandler ## id: sub
    fkRouteEnd ## id: handle
    fkSubEnd ## id: handle, or -1 - consumer for the binding's

  Frame* = object
    kind*: FrameKind
    id*: int

var
  frames* {.threadvar.}: array[32, Frame]
  nFrames* {.threadvar.}: int

proc push*(kind: FrameKind, id: int) =
  if nFrames < frames.len:
    frames[nFrames] = Frame(kind: kind, id: id)
  inc nFrames

proc pop*() =
  dec nFrames

proc inFrame*(kind: FrameKind, id: int): bool =
  for i in 0 ..< min(nFrames, frames.len):
    if frames[i].kind == kind and frames[i].id == id:
      return true

proc here*(): int =
  getThreadId()

# The lock ---------------------------------------------------------------------------------

template locked*(body: untyped) =
  acquire(stageLock)
  {.cast(gcsafe).}:
    try:
      body
    finally:
      release(stageLock)

proc changed*() =
  ## Under `stageLock`: waiters look again.
  broadcast(stageCond)

proc waitStage*() =
  ## Under `stageLock`: until a change. Every change broadcasts under the
  ## lock, and the timer ends a case that waits past its deadline.
  wait(stageCond, stageLock)

# Workers and the timer --------------------------------------------------------------------

type Runner* = proc(j: Job) {.nimcall, gcsafe, raises: [].}

var
  runners*: array[JobKind, Runner]
  tickers*: array[4, proc() {.nimcall, gcsafe, raises: [].}]
    ## the timer's work each millisecond, outside the lock

proc post*(q: var JobQueue, cond: var Cond, j: Job, front = false) =
  ## Under `stageLock`.
  if q.len >= q.jobs.len:
    fault("its job queue is full")
  if front:
    q.head = (q.head + q.jobs.len - 1) mod q.jobs.len
    q.jobs[q.head] = j
  else:
    q.jobs[(q.head + q.len) mod q.jobs.len] = j
  inc q.len
  signal(cond)

proc postLife*(j: Job, front = false) =
  post(stage.lifeQ, lifeCond, j, front)

proc postCall*(j: Job) =
  post(stage.callQ, callCond, j)

proc postRc*(j: Job) =
  post(stage.rcQ, rcCond, j)

proc take(q: var JobQueue, cond: var Cond): Job =
  while q.len == 0:
    wait(cond, stageLock)
  result = q.jobs[q.head]
  q.head = (q.head + 1) mod q.jobs.len
  dec q.len

proc worker(which: int) {.thread.} =
  ## `which` 0: a lifecycle worker; 1: a call worker; 2: the Runtime Control
  ## event worker, one, so a subscription's deliveries keep their order.
  while true:
    var j: Job
    var r: Runner
    acquire(stageLock)
    {.cast(gcsafe).}:
      case which
      of 0:
        j = take(stage.lifeQ, lifeCond)
      of 1:
        j = take(stage.callQ, callCond)
      else:
        j = take(stage.rcQ, rcCond)
      inc stage.workers
      r = runners[j.kind]
    release(stageLock)
    if not r.isNil:
      r(j)
    acquire(stageLock)
    {.cast(gcsafe).}:
      dec stage.workers
      changed()
    release(stageLock)

proc report() =
  ## Under `stageLock`: what each record waits for, at a case's deadline.
  say("standin: the case passed its deadline under order " & $stage.order & ":")
  for i in 0 ..< stage.nCalls:
    let c = addr stage.calls[i]
    if c.phase in {cpSubmitted, cpDecided, cpCompleting} or c.releasing:
      say(
        "  call " & $i & " " & $c.meth & ": " & $c.phase &
          (if c.releasing: ", its release waits" else: "")
      )
  for i in 0 ..< stage.nSubs:
    let s = addr stage.subs[i]
    if s.gate != 0:
      say(
        "  subscription " & $i & " " & $s.event & ": thread " & $s.gate &
          " in its handler"
      )
  for i in 0 ..< stage.nHandles:
    let h = addr stage.handles[i]
    if h.endState in {esScheduled, esRunning}:
      say("  handle " & $i & ": its end report is " & $h.endState)
    if h.ops > 0:
      say("  handle " & $i & ": an operation on thread " & $h.opThread)
  say(
    "  queued jobs: lifecycle " & $stage.lifeQ.len & ", call " & $stage.callQ.len &
      ", Runtime Control events " & $stage.rcQ.len & "; workers busy " & $stage.workers
  )

proc tick(unused: int) {.thread.} =
  while true:
    sleep(1)
    for t in tickers:
      if not t.isNil:
        t()
    acquire(stageLock)
    {.cast(gcsafe).}:
      if getMonoTime() > stage.caseDeadline:
        report()
        leave(ExpiredStatus)
    release(stageLock)

proc open*(order: Order, limits: Limits, caseMs: int) =
  ## The stage, its workers and its timer. Once per child.
  if not stage.isNil:
    fault("one stage per child")
  initLock(stageLock)
  initCond(stageCond)
  initCond(lifeCond)
  initCond(callCond)
  initCond(rcCond)
  stage = createShared(Stage)
  stage.order = order
  stage.limits = limits
  stage.script.establishRoutes = -1
  stage.caseDeadline = getMonoTime() + initDuration(milliseconds = caseMs)
  for i in 0 ..< stage.slotCall.len:
    stage.slotCall[i] = -1
  try:
    for i in 0 ..< lifeWorkers.len:
      createThread(lifeWorkers[i], worker, 0)
    for i in 0 ..< callWorkers.len:
      createThread(callWorkers[i], worker, 1)
    createThread(rcWorker, worker, 2)
    createThread(timer, tick, 0)
  except ResourceExhaustedError:
    fault("its threads could not start")

{.pop.}
