## The stand-in's route handles (SDK-2a, I181; `stepSDK-2a-plan.md` §3 rows 1,
## 5, 7, 11 and 12, §5, §6) [IMPL]: the `logos_route_vtable_t` a
## `materialize_route` gives.
##
## - Every operation checks the witness first (W2 to W4, W8, W9, W11, W12),
##   counts itself on the handle while it runs, and under `endWithin` runs a
##   pending end report before its own work (l.1467).
## - [row 11] `release` suppresses subscription-end reports, deactivates the
##   handle's subscriptions, waits for their running handlers, suppresses an
##   end report not yet begun and waits for a running one (l.1484).
## - [plan §6] The forced windows: a scripted end in the `observe_end` window
##   (l.1450), and a delivery in the `subscribe` window (l.1398). The
##   registering thread waits for the peer's callback to have begun, never for
##   it to return, at most `WindowBoundMs`.

{.push raises: [], gcsafe.}

import std/os
import results
import ../fakeprovider
import ./[calls, contracts, core, ends, events, witness]

proc enter(h: int, op: HandleOp, selfUnsub = false) =
  locked:
    checkHandle(h, op, selfUnsub)
    if not selfUnsub:
      let r = addr stage.handles[h]
      inc r.ops
      r.opThread = here()
  takeWithin(h)

proc leave(h: int, selfUnsub = false) =
  if selfUnsub:
    return
  locked:
    let r = addr stage.handles[h]
    dec r.ops
    if r.ops == 0:
      r.opThread = 0
    changed()

proc giveBuffer(c, h: int, p: pointer) =
  ## Under the lock: a response buffer the consumer now holds (W11).
  if stage.nBufs >= MaxBufs:
    fault("its response buffer table is full")
  let b = addr stage.bufs[stage.nBufs]
  inc stage.nBufs
  b.used = true
  b.consumer = c
  b.handle = h
  b.p = p
  if h >= 0:
    inc stage.handles[h].buffers

proc takeBuffer*(c, h: int, p: pointer) =
  ## Under the lock: the consumer gives back `p` (W11).
  var i = stage.nBufs - 1
  while i >= 0:
    let b = addr stage.bufs[i]
    if b.p == p and b.consumer == c and b.handle == h:
      if b.released:
        finding("a response buffer released twice", "l.3927")
      b.released = true
      if h >= 0:
        dec stage.handles[h].buffers
      return
    dec i
  finding("a response buffer released that the stage never gave", "l.3927")

proc give*(
    c, h: int,
    bytes: seq[byte],
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult =
  result = cstatus.give(bytes, outBuf, outLen)
  if result.code == CErrorCode(0):
    locked:
      giveBuffer(c, h, outBuf[])

proc waitBegun(cond: proc(): bool {.nimcall, gcsafe, raises: [].}) =
  ## Polls `cond` under the lock, at most `WindowBoundMs`.
  let until = getMonoTime() + initDuration(milliseconds = WindowBoundMs)
  while getMonoTime() < until:
    var done: bool
    locked:
      done = cond()
    if done:
      return
    sleep(1)

var windowSub {.threadvar.}: int
var windowHandle {.threadvar.}: int

proc subBegun(): bool =
  stage.subs[windowSub].ran > 0 or not stage.subs[windowSub].active

proc endBegun(): bool =
  stage.handles[windowHandle].endState in {esRunning, esDone, esSuppressed}

# The vtable -------------------------------------------------------------------------------

proc routeCallOp(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [row 1] `_MODULE_dispatch` on the calling thread, always.
  bindingEnter()
  let h = handleIndex(route)
  if outBuf.isNil or outLen.isNil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method`.isNil or params.isNil or paramsLen == 0:
    return status(ecInvalidParams, "a null method or an empty request")
  enter(h, hoCall)
  defer:
    leave(h)
  let bare = $`method`
  let bytes = view(params, paramsLen)
  let refusedBy = admit(h, bare, bytes)
  if refusedBy.isSome:
    return status(refusedBy.get)
  var fi: ptr FakeInvocation
  var c, p, slot: int
  locked:
    let again = admitLocked(h)
    if again.isSome:
      return status(again.get)
    c = stage.handles[h].consumer
    p = stage.handles[h].provider
    inc stage.providers[p].inFlight
    slot = claimSlot(suProvider, -2 - h)
    fi = prepareFake(slot, bare, bytes, callerId(c))
    discard takeScripted(epWhileAdmitted, stage.handles[h].route)
  var r = runDispatch(h, fi, bare, bytes)
  fi.released.store(true)
  locked:
    dec stage.providers[p].inFlight
    freeSlot(slot)
    let e = stage.handles[h].endCode
    if e == CErrorCode(ord(ecNotAuthorised)) or
        (e != CErrorCode(0) and r.isErr and r.error.code == ecCancelled):
      r = Result[seq[byte], InvocationFailure].err(routeEnded())
    changed()
  if r.isErr:
    return status(r.error)
  give(c, h, r.get, outBuf, outLen)

proc routeReleaseResponseOp(
    route: ptr LogosRouteHandle, response: ptr UncheckedArray[uint8], len: csize_t
) {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let h = handleIndex(route)
  enter(h, hoReleaseResponse)
  locked:
    takeBuffer(stage.handles[h].consumer, h, response)
  releaseGiven(response)
  leave(h)

proc routeSubscribeOp(
    route: ptr LogosRouteHandle,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let h = handleIndex(route)
  if outId.isNil or eventName.isNil or handler.isNil:
    return status(ecInvalidParams, "a null event, handler or subscription output")
  enter(h, hoSubscribe)
  defer:
    leave(h)
  var code: CErrorCode
  locked:
    code = stage.handles[h].endCode
  if code != CErrorCode(0):
    return status(ErrorCode(code), "the route has ended")
  if not handleValidator(h).knowsEvent($eventName):
    return status(ecInvalidParams, "unknown event " & $eventName)
  var s: int
  var window = false
  locked:
    s = newSub(stage.handles[h].consumer, h, eventName, handler, userData)
    outId[] = stage.subs[s].id
    if stage.script.subscribeWindow:
      stage.script.subscribeWindow = false
      window = true
      let d = cast[ptr Delivery](allocShared0(sizeof(Delivery)))
      d.name = toName(eventName)
      d.data = copyBuf(stage.script.windowData.bytes)
      postLife(Job(kind: jkWindow, a: s, b: d))
  if window:
    windowSub = s
    waitBegun(subBegun)
  LogosResult()

proc routeUnsubscribeOp(
    route: ptr LogosRouteHandle, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let h = handleIndex(route)
  var s: int
  locked:
    s = subOf(stage.handles[h].consumer, h, id)
  let selfUnsub = s >= 0 and inFrame(fkHandler, s)
  enter(h, hoUnsubscribe, selfUnsub)
  defer:
    leave(h, selfUnsub)
  if s < 0:
    return status(ecInvalidParams, "unknown subscription")
  unsubscribe(s)

proc routeReleaseOp(route: ptr LogosRouteHandle) {.cdecl, gcsafe, raises: [].} =
  ## [row 11]
  bindingEnter()
  let h = handleIndex(route)
  let me = here()
  locked:
    checkHandle(h, hoRelease, false)
    let r = addr stage.handles[h]
    if r.buffers > 0:
      finding(
        "a response buffer still held when its route handle is released", "l.3927"
      )
    inc r.ops
    r.opThread = me
    for s in 0 ..< stage.nSubs:
      let x = addr stage.subs[s]
      if x.handle != h:
        continue
      if x.endState == esScheduled:
        x.endState = esSuppressed
      if x.active:
        deactivate(s)
    if r.endState == esScheduled:
      r.endState = esSuppressed
    r.within = false
    while true:
      var busy = r.endState == esRunning and r.endThread != me
      for s in 0 ..< stage.nSubs:
        let x = addr stage.subs[s]
        if x.handle == h and ((x.gate != 0 and x.gate != me) or x.endState == esRunning):
          busy = true
      if not busy:
        break
      waitStage()
    r.released = true
    dec r.ops
    r.opThread = 0
    free(r.schema)
    changed()

proc routePrepareCallOp(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let h = handleIndex(route)
  enter(h, hoPrepare)
  defer:
    leave(h)
  var c: int
  locked:
    c = stage.handles[h].consumer
  prepare(c, h, `method`, params, paramsLen, options, callbacks, outCall)

proc routeObserveEndOp(
    route: ptr LogosRouteHandle, handler: LogosRouteEndHandler, userData: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE l.1446-1459] One registration; on a handle that has
  ## already ended it returns the termination code.
  bindingEnter()
  let h = handleIndex(route)
  if handler.isNil:
    return status(ecInvalidParams, "a null end handler")
  enter(h, hoObserveEnd)
  defer:
    leave(h)
  var code: CErrorCode
  var window = false
  locked:
    let r = addr stage.handles[h]
    if not r.endHandler.isNil:
      return status(ecInvalidParams, "a second end registration")
    discard takeScripted(epBeforeRegistration, r.route)
    code = r.endCode
    if code == CErrorCode(0):
      r.endHandler = handler
      r.endUser = userData
      if stage.script.endAt == epObserveWindow:
        stage.script.endAt = epNone
        window = true
        postLife(
          Job(
            kind: jkEndRoute,
            a: r.route,
            code: stage.script.endReason,
            b: cast[pointer](1),
          )
        )
  if code != CErrorCode(0):
    return status(ErrorCode(code), "the route has ended")
  if window:
    windowHandle = h
    waitBegun(endBegun)
  LogosResult()

proc routeObserveSubscriptionEndOp(
    route: ptr LogosRouteHandle, handler: LogosSubscriptionEndHandler, userData: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let h = handleIndex(route)
  if handler.isNil:
    return status(ecInvalidParams, "a null subscription-end handler")
  enter(h, hoObserveSubscriptionEnd)
  defer:
    leave(h)
  var code: CErrorCode
  locked:
    let r = addr stage.handles[h]
    if not r.subEnd.isNil:
      return status(ecInvalidParams, "a second subscription-end registration")
    code = r.endCode
    if code == CErrorCode(0):
      r.subEnd = handler
      r.subEndUser = userData
  if code != CErrorCode(0):
    return status(ErrorCode(code), "the route has ended")
  LogosResult()

var routeVtable* = LogosRouteVtable(
  abiVersion: RouteVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRouteVtable)),
  call: routeCallOp,
  releaseResponse: routeReleaseResponseOp,
  subscribe: routeSubscribeOp,
  unsubscribe: routeUnsubscribeOp,
  release: routeReleaseOp,
  prepareCall: routePrepareCallOp,
  observeEnd: routeObserveEndOp,
  observeSubscriptionEnd: routeObserveSubscriptionEndOp,
)

# The forced subscribe window's delivery, and a window's end on a worker ---------------

proc runWindow(j: Job) =
  ## The `subscribe` window's delivery, on a lifecycle worker, through the gate
  ## as a publication would come.
  let d = cast[ptr Delivery](j.b)
  var n = d.name
  deliver(j.a, cstr(addr n), ptrOf(d.data), d.data.len)
  var b = d.data
  free(b)
  deallocShared(d)

runners[jkWindow] = runWindow

proc runEndRouteHere(j: Job) =
  ## `jkEndRoute`: a scripted end on a worker. For a forced window (`b` set) a
  ## report the order leaves to an operation runs here instead.
  var mine: seq[int]
  locked:
    endRouteLocked(j.a, j.code)
    if not j.b.isNil:
      for h in 0 ..< stage.nHandles:
        let r = addr stage.handles[h]
        if r.route == j.a and r.within and r.endState == esScheduled:
          r.within = false
          mine.add(h)
  for h in mine:
    runEnd(h)

runners[jkEndRoute] = runEndRouteHere

{.pop.}
