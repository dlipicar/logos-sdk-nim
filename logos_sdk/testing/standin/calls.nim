## The stand-in's calls (SDK-2a, I181; `stepSDK-2a-plan.md` §2.3, §3 rows 1 to
## 4 and 10) [IMPL]: admission, the provider's entry, prepared calls and their
## vtable, the call workers, deadlines and `request_cancel`.
##
## - [row 1] A synchronous route call runs `_MODULE_dispatch` on the calling
##   thread (`route.nim`). A prepared call's provider runs on a call worker:
##   the deferred surface's `submit` when the provider has a valid descriptor,
##   `_MODULE_dispatch` otherwise. Under `inline` a dispatch provider runs on
##   the submitting thread instead (l.2011).
## - [admission, `invoke.nim` header] The method resolves under the route's
##   selected contract (METHOD_NOT_FOUND); a revoked route is NOT_AUTHORISED;
##   the request is validated (INVALID_PARAMS, with its detail); then the
##   route and the provider must be ready (NOT_READY).
## - [row 3] Deadlines count from `submit` on the monotonic clock; a timeout
##   ends the call TIMEOUT, marks the invocation cancelled and asks a deferred
##   provider to cancel. Zero expires at `submit`, with no dispatch.
## - [row 4] Release of a submitted, undecided call decides CANCELLED ("the
##   call was released") and waits for its completion callback.
## - Provider invocations are built in `fakeprovider`'s slots, which the stage
##   owns for its child: it never calls `bypath.call` or `submit`.

{.push raises: [], gcsafe.}

import results
import ../fakeprovider
from ../kitruntime import activeContext
import ./[contracts, core, decide, ends, witness]

# Slots ------------------------------------------------------------------------------------

proc claimSlot*(use: SlotUse, who: int): int =
  ## Under the lock: a `fakes` slot no invocation uses any more.
  for n in 0 ..< stage.slots.len:
    let i = (stage.nextSlot + n) mod stage.slots.len
    if stage.slots[i] != suFree:
      continue
    let fi = fakeOf(i)
    if not fi.methodName.isNil and not fi.quiet:
      continue
    stage.nextSlot = (i + 1) mod stage.slots.len
    stage.slots[i] = use
    stage.slotCall[i] = who
    return i
  fault("every fake invocation slot is in flight")

proc freeSlot*(i: int) =
  ## Under the lock.
  let k = stage.slotCall[i]
  if k >= 0 and stage.calls[k].slot == i:
    stage.calls[k].slot = -1
  stage.slots[i] = suFree
  stage.slotCall[i] = -1

proc slotOf*(fi: ptr FakeInvocation): int =
  let base = cast[uint](fakeOf(0))
  int((cast[uint](fi) - base) div uint(sizeof(FakeInvocation)))

proc callerId*(c: int): string =
  ## Under the lock: what the invocation context names as its caller.
  $stage.consumers[c].id

# Admission and the provider's entry -----------------------------------------------------

proc admitLocked*(h: int): Opt[InvocationFailure] =
  ## Under the lock: the route and provider state checks of admission.
  let r = addr stage.handles[h]
  if r.endCode == CErrorCode(ord(ecNotAuthorised)):
    return Opt.some(revoked())
  if r.released or r.endCode != CErrorCode(0):
    return Opt.some(failure(ecNotReady, "the route is not ready"))
  let p = addr stage.providers[r.provider]
  if not p.started or p.stopping or p.destroyed:
    return Opt.some(failure(ecNotReady, "the provider is not ready"))
  Opt.none(InvocationFailure)

proc admit*(h: int, bare: string, params: openArray[byte]): Opt[InvocationFailure] =
  ## [admission] In the Runtime's order: the method, revocation, the request,
  ## then readiness.
  var revokedNow: bool
  locked:
    revokedNow = stage.handles[h].endCode == CErrorCode(ord(ecNotAuthorised))
  let v = handleValidator(h)
  if not v.knowsMethod(bare):
    return Opt.some(failure(ecMethodNotFound, "unknown method " & bare))
  if revokedNow:
    return Opt.some(revoked())
  let f = v.requestFailure(bare, params)
  if f.isSome:
    return f
  locked:
    result = admitLocked(h)

proc runDispatch*(
    h: int, fi: ptr FakeInvocation, bare: string, params: openArray[byte]
): Result[seq[byte], InvocationFailure] =
  ## [row 1, row 10] `_MODULE_dispatch` on this thread with the invocation
  ## current; the result and outputs checked together, the provider's buffer
  ## released at once with its `_MODULE_free`, and the response validated.
  var lib: Library
  var ctx: ptr LogosModuleContext
  locked:
    let p = addr stage.providers[stage.handles[h].provider]
    lib = p.lib
    ctx = p.context
  var outBuf: ptr UncheckedArray[uint8] = nil
  var outLen: csize_t = 0
  let saved = activeContext
  activeContext = addr fi.context
  let r = lib.dispatch(
    ctx,
    cstring(bare),
    (
      if params.len == 0: nil
      else: cast[ptr UncheckedArray[uint8]](unsafeAddr params[0])
    ),
    csize_t(params.len),
    addr outBuf,
    addr outLen,
  )
  activeContext = saved
  # [SPEC INTERFACE l.3306-3311] a provider's own status
  var checked =
    checkOutcome(r, bufferShape(outBuf, outLen)).providerChecked(fi.cancelled.load)
  if checked.isErr:
    if transfersBuffer(r, outBuf):
      lib.free(ctx, outBuf)
    return err(takeFailure(checked))
  let bytes = view(outBuf, outLen)
  lib.free(ctx, outBuf)
  let f = handleValidator(h).responseFailure(bare, bytes)
  if f.isSome:
    return err(f.get)
  ok(bytes)

proc offerLocked*(k: int, r: Result[seq[byte], InvocationFailure]) =
  ## Under the lock: a provider's answer for call `k`, committed after the
  ## route's end cause is read (`invoke.endedByRoute`). A late one is dropped.
  let c = addr stage.calls[k]
  if c.phase != cpSubmitted:
    inc stage.diagnostics
    return
  let e = stage.handles[c.handle].endCode
  if e == CErrorCode(ord(ecNotAuthorised)) or
      (e != CErrorCode(0) and r.isErr and r.error.code == ecCancelled):
    discard decideLocked(k, routeEnded())
  else:
    discard decideLocked(k, r)

# Runtime Control calls are served by `rc.nim`.

type RcServe* = proc(
  c: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] {.nimcall, gcsafe, raises: [].}

var rcServe*: RcServe

# The call worker --------------------------------------------------------------------------

proc runRouteCall(k: int) =
  var h: int
  var bare: string
  var params: seq[byte]
  locked:
    let c = addr stage.calls[k]
    if c.phase != cpSubmitted:
      return
    c.started = true
    h = c.handle
    bare = $c.meth
    params = c.params.bytes
  let refused = admit(h, bare, params)
  if refused.isSome:
    locked:
      discard decideLocked(k, refused.get)
    return
  var fi: ptr FakeInvocation
  var deferred: bool
  var p: int
  locked:
    let c = addr stage.calls[k]
    if c.phase != cpSubmitted:
      return # decided while it was admitted: nothing is dispatched
    let again = admitLocked(h)
    if again.isSome:
      discard decideLocked(k, again.get)
      return
    p = stage.handles[h].provider
    c.admitted = true
    inc stage.providers[p].inFlight
    let slot = claimSlot(suProvider, k)
    c.slot = slot
    fi = prepareFake(slot, bare, params, callerId(c.consumer))
    deferred = not stage.providers[p].api.isNil
    stage.entryThread = here()
    stage.entryDeferred = deferred
    discard takeScripted(epWhileAdmitted, stage.handles[h].route)
    if c.phase != cpSubmitted:
      # The end it met decided it: its provider is never run.
      c.dispatched = true
      fi.released.store(true)
      dec stage.providers[p].inFlight
      freeSlot(slot)
      return
  if not deferred:
    let r = runDispatch(h, fi, bare, params)
    fi.released.store(true) # the invocation ended: a later context use is late
    locked:
      let c = addr stage.calls[k]
      c.dispatched = true
      dec stage.providers[p].inFlight
      if c.slot >= 0:
        freeSlot(c.slot)
      offerLocked(k, r)
  else:
    var api: ptr LogosAsyncProviderApi
    var ctx: ptr LogosModuleContext
    locked:
      api = stage.providers[p].api
      ctx = stage.providers[p].context
    let saved = activeContext
    activeContext = addr fi.context
    api.submit(ctx, addr fi.inv)
    activeContext = saved
    locked:
      stage.calls[k].dispatched = true
      changed()

proc runRcCall(k: int) =
  var c: int
  var bare: string
  var params: seq[byte]
  locked:
    let x = addr stage.calls[k]
    if x.phase != cpSubmitted:
      return
    x.started = true
    c = x.consumer
    bare = $x.meth
    params = x.params.bytes
    if not stage.consumers[c].rcValid:
      discard decideLocked(k, failure(ecNotReady, "the module is stopping"))
      return
  let r = rcServe(c, bare, params)
  locked:
    let x = addr stage.calls[k]
    x.dispatched = true
    discard decideLocked(k, r)

proc runCall*(k: int) =
  var rc: bool
  locked:
    rc = stage.calls[k].handle < 0
  if rc:
    runRcCall(k)
  else:
    runRouteCall(k)

proc runCallJob(j: Job) =
  runCall(j.a)

runners[jkCall] = runCallJob

proc runCancel(j: Job) =
  ## A call worker: a deferred provider's one `request_cancel`, after its
  ## `submit` returned, with the invocation current (l.2109).
  let k = j.a
  var fi: ptr FakeInvocation
  var api: ptr LogosAsyncProviderApi
  var ctx: ptr LogosModuleContext
  locked:
    let c = addr stage.calls[k]
    while not c.dispatched and c.slot >= 0:
      waitStage()
    if c.slot < 0:
      return
    fi = fakeOf(c.slot)
    if fi.released.load:
      return
    let p = addr stage.providers[stage.handles[c.handle].provider]
    api = p.api
    ctx = p.context
  let saved = activeContext
  activeContext = addr fi.context
  api.requestCancel(ctx, addr fi.inv)
  activeContext = saved

runners[jkCancel] = runCancel

# A deferred provider's completion (`fakeprovider.onComplete`) ---------------------------

proc onProviderComplete(fi: ptr FakeInvocation) {.nimcall, gcsafe, raises: [].} =
  ## On the completing thread, inside the provider's `complete`: the stage's
  ## terminal decision (plan §2.3), checked as the ordinary boundary checks a
  ## result, its owner released once the response is copied.
  let slot = slotOf(fi)
  var k = -1
  var h = -1
  locked:
    if stage.slots[slot] == suProvider and stage.slotCall[slot] >= 0:
      k = stage.slotCall[slot]
      h = stage.calls[k].handle
  if k < 0:
    return
  if fi.completes.load > 1:
    # [row 3] A second `complete` is ignored, its owner released.
    clearFake(fi)
    locked:
      inc stage.diagnostics
    return
  # [SPEC INTERFACE l.3306-3311] a provider's own completion status
  var checked = checkOutcome(
      fi.result, completionShape(fi.response, csize_t(fi.responseLen), fi.owner)
    )
    .providerChecked(fi.cancelled.load)
  var r: Result[seq[byte], InvocationFailure]
  if checked.isErr:
    r.err(takeFailure(checked))
    if ownerValid(fi.owner):
      clearFake(fi)
  else:
    let bytes = fi.responseOf
    clearFake(fi)
    let bare = methodOf(fi)
    let f = handleValidator(h).responseFailure(bare, bytes)
    if f.isSome:
      r.err(f.get)
    else:
      r.ok(bytes)
  locked:
    offerLocked(k, r)

proc slotTicker() =
  ## A deferred invocation leaves its provider's in-flight count once it was
  ## released and no callback of it runs (l.2155-2158).
  locked:
    for i in 0 ..< stage.slots.len:
      if stage.slots[i] != suProvider:
        continue
      let k = stage.slotCall[i]
      if k < 0:
        continue
      let c = addr stage.calls[k]
      if not c.dispatched:
        continue
      let fi = fakeOf(i)
      if fi.quiet:
        dec stage.providers[stage.handles[c.handle].provider].inFlight
        freeSlot(i)
        changed()

proc deadlineTicker() =
  ## [row 3] Each submitted call past its deadline ends TIMEOUT.
  locked:
    let now = getMonoTime()
    for k in 0 ..< stage.nCalls:
      let c = addr stage.calls[k]
      if c.phase == cpSubmitted and c.hasTimeout and c.timeoutMs > 0 and
          now >= c.deadline:
        markCancelled(k)
        discard decideLocked(k, failure(ecTimeout, "the call timed out"))

tickers[1] = slotTicker
tickers[2] = deadlineTicker

proc installHook*() =
  {.cast(gcsafe).}:
    onComplete = onProviderComplete

# Prepared calls ---------------------------------------------------------------------------

proc submitOp(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE l.2050-2063] Once; no result channel.
  bindingEnter()
  let k = callIndex(call)
  var runNow = false
  locked:
    checkCall(k, coSubmit)
    let c = addr stage.calls[k]
    if c.phase != cpPrepared:
      finding("a second submit of a prepared call", "l.2007")
    c.phase = cpSubmitted
    inc c.ops
    c.submitThread = here()
    if c.cancelledEarly:
      discard decideLocked(k, failure(ecCancelled, "the call was cancelled"))
    elif c.hasTimeout and c.timeoutMs == 0:
      # [SPEC INTERFACE l.2061] Expires at once, without dispatch.
      discard decideLocked(k, failure(ecTimeout, "the call timed out"))
    else:
      if c.hasTimeout:
        c.deadline =
          getMonoTime() +
          initDuration(milliseconds = int64(min(c.timeoutMs, 1_000_000_000'u64)))
      let dispatchSurface =
        c.handle < 0 or stage.providers[stage.handles[c.handle].provider].api.isNil
      if stage.order == inline and dispatchSurface:
        runNow = true
      else:
        postCall(Job(kind: jkCall, a: k))
  if runNow:
    runCall(k)
  var completeHere = false
  locked:
    let c = addr stage.calls[k]
    completeHere = c.inlinePending
    c.inlinePending = false
    c.submitThread = 0
  if completeHere:
    runCompletion(k)
  locked:
    dec stage.calls[k].ops
    changed()

proc cancelOp(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE l.2065-2071] CANCELLED unless a terminal outcome exists;
  ## before submission it is recorded.
  bindingEnter()
  let k = callIndex(call)
  locked:
    checkCall(k, coCancel)
    let c = addr stage.calls[k]
    inc c.ops
    case c.phase
    of cpPrepared:
      c.cancelledEarly = true
    of cpSubmitted:
      markCancelled(k)
      discard decideLocked(k, failure(ecCancelled, "the call was cancelled"))
    else:
      discard
    dec c.ops
    changed()

proc releaseOp(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE l.2079-2087] An unsubmitted call is discarded; a
  ## submitted one is cancelled if it has no terminal outcome, and its
  ## completion callback is waited for, never the provider.
  bindingEnter()
  let k = callIndex(call)
  locked:
    checkCall(k, coRelease)
    let c = addr stage.calls[k]
    c.releasing = true
    case c.phase
    of cpPrepared:
      c.phase = cpDiscarded
    of cpSubmitted:
      markCancelled(k)
      discard decideLocked(k, failure(ecCancelled, "the call was released"))
    else:
      discard
    while c.phase in {cpDecided, cpCompleting}:
      waitStage()
    c.released = true
    c.releasing = false
    free(c.params)
    changed()

var asyncVtable = LogosAsyncCallVtable(
  abiVersion: AsyncCallAbiVersion,
  structSize: csize_t(sizeof(LogosAsyncCallVtable)),
  submit: submitOp,
  cancel: cancelOp,
  release: releaseOp,
)

proc prepare*(
    c, h: int,
    methodName: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult =
  ## [SPEC INTERFACE §2.9.1 l.2035-2048, §5.2] Copies what the call keeps; runs
  ## no provider code and no callback; admission runs at submission. `h` -1:
  ## a Runtime Control call. A failure leaves the outputs null.
  if outCall.isNil:
    return status(ecInvalidParams, "a null call output")
  outCall[] = LogosAsyncCall()
  if methodName.isNil:
    return status(ecInvalidParams, "a null method")
  if h < 0:
    if params.isNil and paramsLen != 0:
      return status(ecInvalidParams, "a null request")
  elif params.isNil or paramsLen == 0:
    return status(ecInvalidParams, "a null or empty request")
  checkAsyncOptions(options).isOkOr:
    return status(error)
  checkAsyncCallbacks(callbacks).isOkOr:
    return status(error)
  locked:
    if stage.nCalls >= MaxCalls:
      fault("its call table is full")
    let k = stage.nCalls
    inc stage.nCalls
    let x = addr stage.calls[k]
    x.used = true
    x.consumer = c
    x.handle = h
    x.meth = toName(methodName)
    x.params = copyBuf(params, int(paramsLen))
    x.complete = callbacks.complete
    x.user = callbacks.userData
    x.hasTimeout = options.hasTimeout
    x.timeoutMs = options.timeoutMs
    x.slot = -1
    outCall.vtable = addr asyncVtable
    outCall.state = x
  LogosResult()

{.pop.}
