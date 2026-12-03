## The typed subscriptions of `codegen/consumert` against a binding that does what
## a conforming one seldom or never does:
##
## - **it delivers an event that does not decode** (DECISIONS G339; INTERFACE
##   l.1472, l.1479; l.1412 and l.3087 forbid it): with `onInvalid` it is told
##   there, and without it the subscription ends with MODULE_ERROR, once, and no
##   later handler begins;
## - **it refuses an unsubscription** (G339; INTERFACE l.1422, l.1428): the
##   subscription goes on as if none had been asked for.
##
## The route handle and the Runtime Control binding are fakes that hand the test
## the handler the kit registered, and the confined cases' module thread is a
## queue the test runs by hand.

import unittest2
import logos_sdk/testing/generated/meter_module_calls
import logos_sdk/codegen/consumert

const Changed = "meter.changed_event"

# The fake binding ------------------------------------------------------------------------

var
  handler: LogosEventHandler
  handlerUser: pointer
  subEnd: LogosSubscriptionEndHandler
  subEndUser: pointer
  unsubscribes: int ## at the binding
  refusals: int ## of the next unsubscriptions at the binding
  during: proc() {.nimcall, gcsafe, raises: [].} ## runs inside one of them, once
  state: int

proc keep(
    h: LogosEventHandler, user: pointer, outId: ptr LogosSubscriptionId
): LogosResult =
  {.cast(gcsafe).}:
    handler = h
    handlerUser = user
  outId[] = 7
  LogosResult()

proc keepEnd(h: LogosSubscriptionEndHandler, user: pointer): LogosResult =
  {.cast(gcsafe).}:
    subEnd = h
    subEndUser = user
  LogosResult()

proc countUnsubscribe(): LogosResult =
  {.cast(gcsafe).}:
    inc unsubscribes
    if during != nil:
      let run = during
      during = nil
      run()
    if refusals > 0:
      dec refusals
      return LogosResult(code: CErrorCode(ord(ecNotReady)))
  LogosResult()

proc rCall(
    route: ptr LogosRouteHandle,
    m: cstring,
    p: ptr UncheckedArray[uint8],
    l: csize_t,
    o: ptr ptr UncheckedArray[uint8],
    ol: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult(code: CErrorCode(ord(ecModule)))

proc rReleaseResponse(
    route: ptr LogosRouteHandle, r: ptr UncheckedArray[uint8], l: csize_t
) {.cdecl, gcsafe, raises: [].} =
  discard

proc rSubscribe(
    route: ptr LogosRouteHandle,
    name: cstring,
    h: LogosEventHandler,
    user: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  keep(h, user, outId)

proc rUnsubscribe(
    route: ptr LogosRouteHandle, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  countUnsubscribe()

proc rRelease(route: ptr LogosRouteHandle) {.cdecl, gcsafe, raises: [].} =
  discard

proc rPrepare(
    route: ptr LogosRouteHandle,
    m: cstring,
    p: ptr UncheckedArray[uint8],
    l: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult(code: CErrorCode(ord(ecModule)))

proc rObserveEnd(
    route: ptr LogosRouteHandle, h: LogosRouteEndHandler, user: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult()

proc rObserveSubEnd(
    route: ptr LogosRouteHandle, h: LogosSubscriptionEndHandler, user: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  keepEnd(h, user)

proc bSubscribe(
    b: ptr LogosRuntimeControlBinding,
    name: cstring,
    h: LogosEventHandler,
    user: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  keep(h, user, outId)

proc bUnsubscribe(
    b: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  countUnsubscribe()

proc bObserveSubEnd(
    b: ptr LogosRuntimeControlBinding, h: LogosSubscriptionEndHandler, user: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  keepEnd(h, user)

var
  routeVtable = LogosRouteVtable(
    abiVersion: RouteVtableAbiVersion,
    structSize: csize_t(sizeof(LogosRouteVtable)),
    call: rCall,
    releaseResponse: rReleaseResponse,
    subscribe: rSubscribe,
    unsubscribe: rUnsubscribe,
    release: rRelease,
    prepareCall: rPrepare,
    observeEnd: rObserveEnd,
    observeSubscriptionEnd: rObserveSubEnd,
  )
  controlVtable = LogosRuntimeControlVtable(
    abiVersion: RuntimeControlVtableAbiVersion,
    structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
    subscribe: bSubscribe,
    unsubscribe: bUnsubscribe,
    observeSubscriptionEnd: bObserveSubEnd,
  ) # the kit's typed subscriptions use only these
  control = LogosRuntimeControlBinding(vtable: addr controlVtable, state: addr state)

proc deliver(bytes: openArray[byte]) =
  handler(
    cstring(Changed),
    cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0]),
    csize_t(bytes.len),
    handlerUser,
  )

const
  Good = [0xA1'u8, 0x65, byte('v'), byte('a'), byte('l'), byte('u'), byte('e'), 9]
  Bad = [
    0xA1'u8,
    0x65,
    byte('v'),
    byte('a'),
    byte('l'),
    byte('u'),
    byte('e'),
    0x61,
    byte('x'),
  ] ## a text where the event has a number

# The confined cases' module thread ----------------------------------------------------------

var
  tasks: seq[ptr TaskNode]
  full: bool ## no room for another event

proc post(context: pointer, task: ptr TaskNode): bool {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if full and task.counted:
      return false
    tasks.add task
  true

proc runTasks() =
  ## Also runs what a task queues.
  var i = 0
  while i < tasks.len:
    let t = tasks[i]
    inc i
    t.run(t, false)
  tasks.setLen(0)

# What the author sees -----------------------------------------------------------------------

type Got = object
  events, ends, invalid: int
  reason: ErrorCode
  unsubInEnd: int ## its own unsubscription from the end report: the code, or -1

var got: Got

proc onChanged(ev: MeterChangedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    inc got.events

proc onEnd(
    sub: Subscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    inc got.ends
    got.reason = reason
    let r = sub.unsubscribe()
    got.unsubInEnd =
      if r.isOk:
        0
      else:
        ord(r.error.code)

proc onInvalid(
    sub: Subscription, reason: string, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    inc got.invalid

proc reset() =
  got = Got(unsubInEnd: -1)
  unsubscribes = 0
  refusals = 0
  during = nil
  full = false
  tasks.setLen(0)

proc route(d = Dispatcher()): RouteHandle =
  wrapRoute(
    LogosRouteHandle(vtable: addr routeVtable, state: addr state), dispatcher = d
  ).tryGet

suite "a delivery that does not decode":
  setup:
    reset()

  test "[IMPL-DECISION G339] with no onInvalid it ends a route's subscription: MODULE_ERROR once, no later handler, one unsubscription":
    let h = route()
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Good)
    check got.events == 1
    deliver(Bad)
    check got.ends == 1
    check got.reason == ecModule
    check got.unsubInEnd == ord(ecNotReady) # as in any end report (l.1480)
    deliver(Good)
    deliver(Bad)
    check got.events == 1
    check got.ends == 1
    # An end the binding reports now is not a second one.
    subEnd(7, CErrorCode(ord(ecModule)), subEndUser)
    check got.ends == 1
    check sub.unsubscribe().isOk
    check unsubscribes == 1
    check h.release().isOk

  test "[IMPL-DECISION G339] the same for a Runtime Control event":
    let b = newBindingEvents(addr control)
    let sub = b.subscribeTyped(Changed, MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Bad)
    check got.ends == 1
    check got.reason == ecModule
    check got.unsubInEnd == ord(ecNotReady) # as in any end report (l.1480)
    deliver(Good)
    check got.events == 0
    subEnd(7, CErrorCode(ord(ecModule)), subEndUser)
    check got.ends == 1
    check sub.unsubscribe().isOk
    check unsubscribes == 1
    check b.close().isOk

  test "[IMPL-DECISION G339] with neither callback the subscription still ends":
    let h = route()
    let sub = h.subscribe(MeterChangedEvent, onChanged).tryGet
    deliver(Bad)
    deliver(Good)
    check got.events == 0
    check sub.unsubscribe().isOk
    check unsubscribes == 1
    check h.release().isOk

  test "[IMPL-DECISION G339] with onInvalid it is told there, and the subscription goes on":
    let h = route()
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd, onInvalid).tryGet
    deliver(Bad)
    deliver(Good)
    check got.invalid == 1
    check got.events == 1
    check got.ends == 0
    check unsubscribes == 0
    check sub.unsubscribe().isOk
    check h.release().isOk

  test "[IMPL-DECISION G339] a confined kit: what waits behind it is dropped, and the binding is unsubscribed at once":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Good)
    deliver(Bad)
    deliver(Good)
    check got.events == 0
    runTasks()
    check got.events == 1
    check got.ends == 1
    check got.reason == ecModule
    check unsubscribes == 1
    deliver(Good)
    check tasks.len == 0
    check sub.unsubscribe().isOk
    check unsubscribes == 1
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: an end the binding reported first is the one the author gets":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Bad)
    deliver(Good)
    subEnd(7, CErrorCode(ord(ecNotAuthorised)), subEndUser)
    runTasks()
    check got.events == 0
    check got.ends == 1
    check got.reason == ecNotAuthorised
    check sub.unsubscribe().isOk
    check h.release().isOk
    runTasks()

# An unsubscription the binding refuses ---------------------------------------------------

proc deliverGood() {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    try:
      deliver(Good)
    except Exception:
      discard

proc deliverToFull() {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    full = true
    deliverGood()
    full = false

var theSub: Subscription

proc unsubscribeNow() {.nimcall, gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    got.unsubInEnd = if theSub.unsubscribe().isOk: 0 else: 1

suite "an unsubscription the binding refuses":
  setup:
    reset()

  test "[IMPL-DECISION G339] the subscription goes on, and the next one asks the binding again":
    let h = route()
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    refusals = 1
    check sub.unsubscribe().error.code == ecNotReady
    deliver(Good)
    check got.events == 1
    check sub.unsubscribe().isOk
    check unsubscribes == 2
    check got.ends == 0
    check h.release().isOk

  test "[IMPL-DECISION G339] a confined kit: what arrived during it runs, in order":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Good)
    refusals = 1
    during = deliverGood
    check sub.unsubscribe().error.code == ecNotReady
    deliver(Good)
    check got.events == 0
    runTasks()
    check got.events == 3
    check got.ends == 0
    check sub.unsubscribe().isOk
    check unsubscribes == 2
    check h.release().isOk
    runTasks()
    check got.events == 3

  test "[IMPL-DECISION G339] a confined kit: the same for a Runtime Control event":
    let b = newBindingEvents(addr control, Dispatcher(post: post))
    let sub = b.subscribeTyped(Changed, MeterChangedEvent, onChanged, onEnd).tryGet
    refusals = 1
    during = deliverGood
    check sub.unsubscribe().error.code == ecNotReady
    runTasks()
    check got.events == 1
    check sub.unsubscribe().isOk
    check unsubscribes == 2
    check b.close().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: what arrived during one that succeeds is dropped":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Good)
    during = deliverGood
    check sub.unsubscribe().isOk
    runTasks()
    check got.events == 0
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: the queue filled during it, so the subscription ends after what was queued":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    deliver(Good)
    refusals = 1
    during = deliverToFull
    check sub.unsubscribe().error.code == ecNotReady
    check unsubscribes == 2 # the second is the helper's
    deliver(Good) # after the one that was lost
    runTasks()
    check got.events == 1
    check got.ends == 1
    check got.reason == ecModule
    check got.unsubInEnd == ord(ecNotReady)
    check sub.unsubscribe().isOk
    check unsubscribes == 2
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: the queue filled during one that succeeds, and nothing is reported":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    during = deliverToFull
    check sub.unsubscribe().isOk
    check unsubscribes == 1
    runTasks()
    check got.ends == 0
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: one refused at the full queue is asked for again by the caller's":
    let h = route(Dispatcher(post: post))
    let sub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    refusals = 1
    deliverToFull()
    check unsubscribes == 1
    runTasks()
    check got.ends == 1
    refusals = 1
    check sub.unsubscribe().error.code == ecNotReady
    deliver(Good) # the binding still has it; no handler begins
    runTasks()
    check got.events == 0
    check sub.unsubscribe().isOk
    check unsubscribes == 3
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] a confined kit: refused at the full queue after the caller's was OK, the state stays for the binding":
    let h = route(Dispatcher(post: post))
    theSub = h.subscribe(MeterChangedEvent, onChanged, onEnd).tryGet
    refusals = 1
    during = unsubscribeNow # as the module thread does while the helper asks
    deliverToFull()
    check got.unsubInEnd == 0
    check unsubscribes == 1
    runTasks()
    deliver(Good) # a sanitizer run sees a freed state here
    runTasks()
    check got.events == 0
    check got.ends == 0
    check h.release().isOk
    runTasks()

  test "[IMPL-DECISION G339] the close of a Runtime Control binding's subscriptions keeps the state of one it refused":
    let b = newBindingEvents(addr control)
    discard b.subscribeTyped(Changed, MeterChangedEvent, onChanged, onEnd).tryGet
    refusals = 1
    check b.close().error.code == ecNotReady
    deliver(Good) # a sanitizer run sees a freed state here
    check got.events == 0
