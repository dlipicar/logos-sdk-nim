## The consumer stand-in (SDK-2a, I181; `tier5-plans/stepSDK-2a-plan.md`)
## [IMPL]: a small Runtime for a module repository's suites. It loads a
## provider library and a consumer library by path (`bypath`), serves the
## consumer's Runtime Control binding and route handles, and joins the two
## through those handles, so a consumer's routes, calls and events are tested
## with no Runtime.
##
## - **It copies the Runtime's choices** (plan §3, thirteen rows, a consumer's
##   stop included) at `f01756e`. If a row is wrong, a suite passes here and
##   fails on the Runtime (SDK plan §13 R9): core's
##   `tests/test_standin_runtime.nim` holds the copied bounds and the parity
##   cases.
## - **It is stricter where the spec forbids a use** (plan §4, W1 to W12): the
##   witness fails the case at once, on the thread that saw the misuse, before
##   any wait it would deadlock (S15 item 1).
## - **A test sets outcomes** (`script`, plan §5) and runs each case under the
##   five orders (`Order`, plan §6). `runtime` is the default and the only one
##   described as the Runtime's; `endFirst`, `endLast`, `endWithin` and
##   `inline` are orders the spec allows and the Runtime never takes [SPEC
##   INTERFACE l.1465-1467, l.2011].
## - **Every case runs in a child** (`standinCase`, `runOrders`): a finding,
##   a failed check, a fault or the case's deadline ends only that child. A
##   case past its deadline names its order and what each record waited for.
## - **Entries.** Each library entry the stage makes runs on a fresh thread,
##   as `bypath` runs them: init, destroy, and the consumer's own methods
##   driven by `call`. Provider entries run where the Runtime runs them (row
##   1).
## - **Not served** (refused: one line on stderr, then `abort`, as
##   `kitruntime` refuses): `connect_remote`, every Runtime Control method
##   outside row 8, remote and transported routes. A provider's own Runtime
##   Control binding is `kitruntime`'s refusing one.
## - This is test support, with no shipped path: calls and events between the
##   two libraries pass through the stand-in only as they pass through the
##   Runtime's direct mode.
##
## POSIX only past `bypath.load`.

{.push raises: [], gcsafe.}

when not defined(posix):
  {.error: "logos_sdk/testing/standin needs POSIX".}

import std/os
import results
import ../cbor
import ../iface/[provider, surface]
import ./[bypath, fakeprovider, freshthread]
from ./kitruntime import activeContext, currentOp, accessState, rcBinding
import ./standin/[calls, contracts, core, decide, ends, events, rc, witness]

export bypath, results
export
  core.Order, core.Limits, core.runtimeLimits, core.EndPoint, core.RouteKind,
  core.Script, core.Stage, core.toName

type
  ProviderId* = distinct int
  ConsumerId* = distinct int

  Kept = object
    ## A status copied on the thread that got it: its message and detail live
    ## in that thread's storage (INTERFACE §5.1).
    code: CErrorCode
    messageNil, detailNil: bool
    message: array[MaxMessageBytes + 2, char]
    detailLen: int
    detail: array[MaxDetailBytes + 1, uint8]

  MethodArgs = object
    lib: ptr Library
    context: ptr LogosModuleContext
    api: ptr LogosAsyncProviderApi
    fi: ptr FakeInvocation
    kept: Kept
    responseNil: bool
    response: ptr UncheckedArray[uint8]
    responseLen: int

  Started = object ## an instance `start` made: the test's thread only
    consumer: bool
    index: int
    inst: Instance

var started: seq[Started]

const OrderVar* = "LCN_STANDIN_ORDER" ## names the order a child case runs under

proc `==`*(a, b: ProviderId): bool {.borrow.}
proc `==`*(a, b: ConsumerId): bool {.borrow.}

# The stage --------------------------------------------------------------------------------

proc newStage*(
    order = Order.runtime, limits = runtimeLimits(), caseMs = 60_000
): ptr Stage =
  ## The child's one stage, its workers and its timer. A case past `caseMs`
  ## leaves with `ExpiredStatus` and a report of what waited.
  core.open(order, limits, caseMs)
  installHook()
  {.cast(gcsafe).}:
    fakePublish = stageScopedPublishOp
  stage

proc orderFromEnv*(): Order =
  ## The order the parent named, or `runtime`.
  let v = getEnv(OrderVar)
  for o in Order:
    if $o == v:
      return o
  Order.runtime

template standinCase*(id: string, body: untyped) =
  ## The child case `id`: `order` is the order the parent named.
  childCase(id):
    let order {.inject, used.} = orderFromEnv()
    body

proc runOrders*(
    id: string,
    orders: set[Order] = {Order.low .. Order.high},
    env: openArray[(string, string)] = [],
    deadlineMs = 180_000,
): seq[(Order, ChildEnd)] =
  ## [plan §6] Case `id` once per order, each in its own child.
  for o in orders:
    var e = @env
    e.add((OrderVar, $o))
    result.add((o, runChild(id, e, deadlineMs)))

proc script*(s: ptr Stage): ptr Script =
  ## [plan §5] The outcomes a test sets: before `start`, or inside `withStage`.
  addr s.script

proc subscribeWindow*(s: ptr Stage, payload: openArray[byte]) =
  ## [plan §5, §6; INTERFACE l.1398] The next `subscribe` through a route: a
  ## delivery of `payload` begins on another thread before it returns.
  locked:
    stage.script.subscribeWindow = true
    stage.script.windowData = copyBuf(payload)

template withStage*(body: untyped) =
  ## `body` under the stage's lock: for a change to the script mid-case.
  locked:
    body

# Instances --------------------------------------------------------------------------------

proc surfaceOf(lib: Library): (seq[byte], string) =
  var n: csize_t = 0
  let p = lib.callSurface(addr n)
  if p.isNil:
    return (@[], $lib.name())
  (@(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1)), $lib.name())

proc accepted(bytes: seq[byte], module: string): Result[ModuleBinding, string] =
  {.cast(gcsafe).}:
    acceptCallSurfaceDescriptor(bytes, module)

proc provider*(
    s: ptr Stage, lib: Library, stateDir = "", configuration: seq[byte] = @[], id = ""
): ProviderId =
  ## A provider library, accepted as the Runtime accepts its call surface; its
  ## init runs at `start`.
  let (bytes, module) = surfaceOf(lib)
  let b = accepted(bytes, module).valueOr:
    fault("the provider's call surface is invalid: " & error)
  let root =
    if b.primary.isSome:
      b.primary.get.root
    elif b.interfaces.len > 0:
      b.interfaces[0].root
    else:
      fault("the provider exposes no contract")
  let response = schemaResponse(b, root).valueOr:
    fault("no schema response: " & error)
  var schema: seq[byte]
  {.cast(gcsafe).}:
    schema = encodeCbor(response)
  let events = b.callSurface.events.len > 0
  locked:
    if stage.nProviders >= MaxProviders:
      fault("its provider table is full")
    let i = stage.nProviders
    inc stage.nProviders
    let x = addr stage.providers[i]
    x.used = true
    x.module = toName(module)
    x.id = toName(
      if id.len > 0:
        id
      else:
        module & "-" & $i
    )
    x.lib = lib
    x.surface = copyBuf(bytes)
    x.schema = copyBuf(schema)
    x.root = root
    x.events = events
    x.stateDir = toName(stateDir)
    x.config = copyBuf(configuration)
    result = ProviderId(i)

proc consumer*(
    s: ptr Stage, lib: Library, stateDir = "", configuration: seq[byte] = @[], id = ""
): ConsumerId =
  ## A consumer library; its init runs at `start`, after every provider's. Its
  ## module instance id is under 24 bytes (`fakeprovider`'s caller).
  let (bytes, module) = surfaceOf(lib)
  var events = false
  if bytes.len > 0:
    let b = accepted(bytes, module)
    if b.isOk:
      events = b.get.callSurface.events.len > 0
  locked:
    if stage.nConsumers >= MaxConsumers:
      fault("its consumer table is full")
    let i = stage.nConsumers
    inc stage.nConsumers
    let x = addr stage.consumers[i]
    x.used = true
    x.module = toName(module)
    let name = (if id.len > 0: id else: "consumer-" & $i)
    if name.len >= 24:
      fault("a consumer id has under 24 bytes")
    x.id = toName(name)
    x.lib = lib
    x.surface = copyBuf(bytes)
    x.events = events
    x.stateDir = toName(stateDir)
    x.config = copyBuf(configuration)
    x.binding = LogosRuntimeControlBinding(vtable: addr stageRcVtable, state: x)
    x.rcValid = true
    result = ConsumerId(i)

proc contract*(s: ptr Stage, p: ProviderId): (ContractRoot, seq[byte]) =
  ## Provider `p`'s primary contract root and its construction input (the
  ## `logos.schema_response` a consumer gives `materialize_route`).
  locked:
    result = (stage.providers[int(p)].root, stage.providers[int(p)].schema.bytes)

proc initInput(
    rc: ptr LogosRuntimeControlBinding,
    userData: pointer,
    stateDir: ptr Name,
    config: Buf,
): LogosModuleInitInput =
  ## [plan §2.2] The members the Runtime fills (`realizer.nim:546-575`).
  LogosModuleInitInput(
    abiVersion: ModuleInitAbiVersion,
    structSize: csize_t(sizeof(LogosModuleInitInput)),
    runtimeControl: rc,
    publishUserData: userData,
    publish: stagePublishOp,
    stateDir: (if stateDir.len == 0: nil else: cstr(stateDir)),
    configurationCbor: (if config.len == 0: nil else: config.p),
    configurationCborLen: csize_t(config.len),
    invocationAccess: LogosInvocationAccess(state: addr accessState, current: currentOp),
  )

proc startOne(consumer: bool, i: int): Result[void, AbiFailure] =
  var lib: Library
  var input: LogosModuleInitInput
  var events: bool
  locked:
    if consumer:
      let x = addr stage.consumers[i]
      lib = x.lib
      events = x.events
      input = initInput(addr x.binding, x, addr x.stateDir, x.config)
    else:
      let x = addr stage.providers[i]
      lib = x.lib
      events = x.events
      {.cast(gcsafe).}:
        input = initInput(addr rcBinding, x, addr x.stateDir, x.config)
  # [plan §2.2] Checked before it is passed: a stand-in fault is the stand-in's.
  checkInitInput(addr input, events).isOkOr:
    fault("its own init input is invalid: " & error.reason)
  let inst = ?bypath.start(lib, input)
  locked:
    if consumer:
      stage.consumers[i].context = inst.context
      stage.consumers[i].api = inst.api
      stage.consumers[i].started = true
    else:
      stage.providers[i].context = inst.context
      stage.providers[i].api = inst.api
      stage.providers[i].started = true
    changed()
  {.cast(gcsafe).}:
    started.add(Started(consumer: consumer, index: i, inst: inst))
  ok()

proc start*(s: ptr Stage) =
  ## Every provider's init, then every consumer's, each on a fresh thread. A
  ## refused init fails the case; `startConsumer` returns it instead.
  var np, nc: int
  locked:
    np = stage.nProviders
    nc = stage.nConsumers
  for p in 0 ..< np:
    startOne(false, p).isOkOr:
      failCase(
        "provider " & $p & "'s init failed: " & $error.code & " " & error.message.get(
          ""
        )
      )
  for c in 0 ..< nc:
    startOne(true, c).isOkOr:
      failCase(
        "consumer " & $c & "'s init failed: " & $error.code & " " & error.message.get(
          ""
        )
      )

proc startProviders*(s: ptr Stage) =
  var np: int
  locked:
    np = stage.nProviders
  for p in 0 ..< np:
    startOne(false, p).isOkOr:
      failCase("provider " & $p & "'s init failed: " & $error.code)

proc startConsumer*(s: ptr Stage, c: ConsumerId): Result[void, AbiFailure] =
  ## One consumer's init, once the providers started: its failure, as the
  ## host checks it.
  startOne(true, int(c))

# The consumer's own methods ---------------------------------------------------------------

proc keep(k: var Kept, r: LogosResult) =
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

proc runMethod(
    arg: pointer
) {.cdecl, lcnNoNimHeap: "unpacks its arguments, copies into C memory".} =
  let a = cast[ptr MethodArgs](arg)
  activeContext = addr a.fi.context
  if a.api.isNil:
    var outBuf: ptr UncheckedArray[uint8] = nil
    var outLen: csize_t = 0
    let r = a.lib.dispatch(
      a.context,
      a.fi.inv.`method`,
      a.fi.inv.paramsCbor,
      a.fi.inv.paramsCborLen,
      addr outBuf,
      addr outLen,
    )
    a.kept.keep(r)
    a.responseNil = outBuf.isNil
    a.responseLen = int(outLen)
    if not outBuf.isNil:
      a.response =
        cast[ptr UncheckedArray[uint8]](cMalloc(csize_t(max(int(outLen), 1))))
      if not a.response.isNil and outLen > 0:
        copyMem(a.response, outBuf, int(outLen))
      if r.code == CErrorCode(0):
        a.lib.free(a.context, outBuf)
  else:
    a.api.submit(a.context, addr a.fi.inv)
  activeContext = nil

proc call*(
    s: ptr Stage, c: ConsumerId, bare: string, params: openArray[byte]
): bypath.Outcome =
  ## One call of the consumer's own method `bare`, on its own surface, from a
  ## fresh thread, to its end: as the host calls it (`bypath.call`), in a
  ## `fakes` slot the stage owns.
  var a: MethodArgs
  var slot: int
  var lib: Library
  locked:
    let x = addr stage.consumers[int(c)]
    slot = claimSlot(suConsumer, int(c))
    a.fi = prepareFake(slot, bare, params, "test-caller")
    lib = x.lib
    a.context = x.context
    a.api = x.api
  a.lib = addr lib
  discard onFreshThread(runMethod, addr a)
  let fi = a.fi
  if a.api.isNil:
    fi.released.store(true)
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
  else:
    while not fi.released.load:
      sleep(1) # the case's deadline ends a call that never completes
    result.surface = viaDeferred
    result.invocation = fi
    result.status = fi.status
    if result.status.isOk:
      result.response = fi.responseOf
    let o = fi.owner
    fi.owner = LogosResponseOwner()
    if not o.release.isNil:
      discard freshRelease(o)
  locked:
    freeSlot(slot)

# Ends, events and the stop ----------------------------------------------------------------

proc routeIds*(s: ptr Stage, c: ConsumerId): seq[string] =
  ## The routes `establish_route` made for consumer `c`, in order.
  locked:
    for r in 0 ..< stage.nRoutes:
      if stage.routes[r].consumer == int(c):
        result.add($stage.routes[r].id)

proc endRoute*(s: ptr Stage, route: string, reason: ErrorCode) =
  ## [plan §5] Route `route` ends now with `reason` (NOT_AUTHORISED, NOT_READY
  ## or TRANSPORT_ERROR), with row 7's effects.
  locked:
    let n = toName(route)
    for r in 0 ..< stage.nRoutes:
      if stage.routes[r].id == n:
        endRouteLocked(r, CErrorCode(ord(reason)))
        return
    fault("no route " & route)

proc publish*(
    s: ptr Stage, p: ProviderId, event: string, payload: openArray[byte]
): ErrorCode =
  ## [row 5, row 10] Event `event` as provider `p`'s own `publish` callback
  ## publishes it, on this thread: checked against its contract (INVALID_PARAMS
  ## to the publisher), then to every active subscription of its routes.
  var x: pointer
  locked:
    x = addr stage.providers[int(p)]
  let data =
    if payload.len == 0:
      nil
    else:
      cast[ptr UncheckedArray[uint8]](unsafeAddr payload[0])
  ErrorCode(stagePublishOp(x, cstring(event), data, csize_t(payload.len)))

proc publishRc*(s: ptr Stage, event: string, payload: openArray[byte]) =
  ## [row 8] A Runtime Control event to every active subscription to it, on
  ## the event worker.
  locked:
    publishRcLocked(event, payload)

proc instanceOf(consumer: bool, i: int): int =
  {.cast(gcsafe).}:
    for k, x in started:
      if x.consumer == consumer and x.index == i:
        return k
  -1

proc destroy(consumer: bool, i: int) =
  let k = instanceOf(consumer, i)
  if k < 0:
    return
  {.cast(gcsafe).}:
    var inst = started[k].inst
  bypath.stop(inst)

const StopEndBoundMs = 5_000
  ## [IMPL] How long a stop waits for an end report to begin before destroy.

proc endsBegun(i: int) =
  ## [row 13] The Runtime's commit dispatches each end report's job before the
  ## destroy job, to a pool of workers (`engine.nim:950-962`): dispatched
  ## first, not begun first. Nothing makes destroy wait for it, and a release
  ## in destroy suppresses one that has not begun (`bindings.nim:326-327`), so
  ## a stopped consumer nearly always gets its end report and sometimes none
  ## (INTERFACE l.1461 allows both). `runtime` takes the usual outcome: destroy
  ## begins once the reports have begun, and a release in destroy waits for a
  ## running one (row 11). `endLast` takes the other (`stopConsumer`). Under
  ## `endWithin` the stopping thread, which saw the end, runs them itself
  ## (l.1467).
  let until = getMonoTime() + initDuration(milliseconds = StopEndBoundMs)
  while true:
    var pending = -1
    var within = false
    locked:
      within = stage.order == endWithin
      for h in 0 ..< stage.nHandles:
        let r = addr stage.handles[h]
        if r.consumer == i and r.endState == esScheduled and not r.released:
          pending = h
          break
    if pending < 0:
      return
    if within:
      runEnd(pending)
    elif getMonoTime() > until:
      return
    else:
      sleep(1)

proc stopConsumer*(s: ptr Stage, c: ConsumerId) =
  ## [row 13] A consumer's stop, as the Runtime's: `stopping` committed first,
  ## which (a) closes its routes (end reports NOT_READY, subscriptions
  ## deactivated, admitted calls completing with their invocations cancelled),
  ## (b) invalidates its Runtime Control binding (NOT_READY), (c) deactivates
  ## its Runtime Control subscriptions with no end report (`engine.deactivateRc`
  ## reports none). Destroy begins once the end reports have begun
  ## (`endsBegun`), and runs with the attempt live: completions still run and
  ## releases still wait. Suppression starts once it returned; then the
  ## witness's W6. Under `endLast` destroy begins at once, and the end reports
  ## do not begin before it: its releases suppress them (l.1461), the outcome
  ## the Runtime's race sometimes gives.
  let i = int(c)
  locked:
    let x = addr stage.consumers[i]
    if x.destroyed or not x.started:
      return
    x.stopping = true
    x.rcValid = false
    for r in 0 ..< stage.nRoutes:
      if stage.routes[r].consumer == i and stage.routes[r].endCode == CErrorCode(0):
        endRouteLocked(r, CErrorCode(ord(ecNotReady)))
    for s in 0 ..< stage.nSubs:
      let x = addr stage.subs[s]
      if x.consumer == i and x.handle < 0 and x.active:
        deactivate(s)
        x.ended = true
  var last = false
  locked:
    last = stage.order == endLast
  if not last:
    endsBegun(i)
  locked:
    stage.consumers[i].destroying = true
  destroy(true, i)
  locked:
    stage.consumers[i].destroyed = true
    suppressAll(i)
    checkDestroyed(i)

proc stopRaw*(s: ptr Stage, c: ConsumerId) =
  ## `_MODULE_destroy` without row 13's commit: **not the Runtime's stop**,
  ## for a case that needs destroy to meet live routes.
  let i = int(c)
  locked:
    stage.consumers[i].destroying = true
  destroy(true, i)
  locked:
    stage.consumers[i].destroyed = true
    suppressAll(i)
    checkDestroyed(i)

proc stopProvider*(s: ptr Stage, p: ProviderId, boundMs = 10_000) =
  ## [row 13] A provider's stop: its routes fail first, with NOT_READY (a
  ## route's end code is NOT_AUTHORISED for authority, else NOT_READY:
  ## `routes.nim:330-337`), so its consumers get their end reports; it is
  ## destroyed once its calls in flight returned.
  let i = int(p)
  locked:
    let x = addr stage.providers[i]
    if x.destroyed or not x.started:
      return
    for r in 0 ..< stage.nRoutes:
      if stage.routes[r].provider == i and stage.routes[r].endCode == CErrorCode(0):
        endRouteLocked(r, CErrorCode(ord(ecNotReady)))
    x.stopping = true
  let until = getMonoTime() + initDuration(milliseconds = boundMs)
  while true:
    var busy: bool
    locked:
      busy = stage.providers[i].inFlight > 0
    if not busy:
      break
    if getMonoTime() > until:
      failCase(
        "provider " & $i & " still had calls in flight " & $boundMs &
          " ms after its stop"
      )
    sleep(1)
  destroy(false, i)
  locked:
    stage.providers[i].destroyed = true
    changed()

proc stop*(s: ptr Stage) =
  ## [row 13] The Runtime's stop: consumers first, the last started first,
  ## then providers.
  var np, nc: int
  locked:
    np = stage.nProviders
    nc = stage.nConsumers
  for c in countdown(nc - 1, 0):
    s.stopConsumer(ConsumerId(c))
  for p in countdown(np - 1, 0):
    s.stopProvider(ProviderId(p))

# What the stage saw -----------------------------------------------------------------------

type Notes* = object ## What a clean case leaves: no finding, since each fails at once.
  dropped*: int ## publications a subscriber's contract refused (row 10)
  diagnostics*: int ## late answers, second completions the stage ignored
  reports*: seq[int] ## `report_failure` calls per consumer
  lastReports*: seq[string] ## each consumer's last reason ("" for none)
  entryThread*: int ## [row 1] where a prepared call last entered provider code
  entryDeferred*: bool ## through the deferred `submit`
  endsBegun*: int
    ## route end reports that began: right after `observe_end` returns, one
    ## that began in its window (l.1450)

proc notes*(s: ptr Stage): Notes =
  locked:
    result.dropped = stage.dropped
    result.diagnostics = stage.diagnostics
    result.entryThread = stage.entryThread
    result.entryDeferred = stage.entryDeferred
    for h in 0 ..< stage.nHandles:
      if stage.handles[h].endState in {esRunning, esDone}:
        inc result.endsBegun
    for c in 0 ..< stage.nConsumers:
      result.reports.add(stage.consumers[c].reports)
      result.lastReports.add($stage.consumers[c].lastReport)

proc findings*(s: ptr Stage): seq[string] =
  ## What the witness saw: always empty in a running case, since a finding
  ## ends its child at once with its line on stderr (plan §2.1).
  @[]

proc handlerRuns*(s: ptr Stage, c: ConsumerId, event: string): int =
  ## Handler invocations that began, over consumer `c`'s route subscriptions
  ## to `event` (row 6's count).
  let n = toName(event)
  locked:
    for i in 0 ..< stage.nSubs:
      let x = addr stage.subs[i]
      if x.consumer == int(c) and x.event == n:
        result += x.ran

{.pop.}
