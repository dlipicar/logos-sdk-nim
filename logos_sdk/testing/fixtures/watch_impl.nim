## A plain-kit consumer of `meter_module` (`watch_module.cddl`), written with
## the kit's routes and lcn-gen's typed meter helpers, as a module author
## writes one. It is the stand-in's plain-kit proof (SDK-2a, I181;
## `stepSDK-2a-plan.md` §7.1): `tests/test_testing_standin.nim` builds it
## by path and runs it against the meter (`meter_impl.nim`) on the stage, and
## core's `tests/test_standin_runtime.nim` on the Runtime. It sits beside the
## meter and `ledger`, in the SDK package, so core builds it from there.
##
## `initModule` reads `<state_dir>/watch.cmd`: the meter's contract root and
## construction input in hex, one per line, then optional words: `noopen`
## leaves the routes to op 1, `all` asks for `all-runtime-visible`. It makes a
## `RouteSet` over its Runtime Control binding (`kit/routes`) and opens its
## routes to the meter (`openRoute`), each with its end callback.
## `destroyModule` closes the set, which releases what it still holds, then
## writes `<state_dir>/watch.counts`: op 13's note, then the last value heard,
## so a test reads what arrived up to the end of destroy.
##
## `probe` by `op` (`route` and `slot` index what watch holds; `code` is the
## kit's outcome, `ord(ErrorCode)`):
## - 1 opens the routes (`openRoute`): `value` routes, `note` their ids, then
##   `partial` when the response said so;
## - 2 reads `meter.read` of `channel` with the typed `invoke` (repeated `value`
##   times when nonzero): `value` the last reading, `note` its label;
## - 3 prepares and submits `meter.read` of `channel` (`prepareInvoke`), with
##   the deadline `value` ms when nonzero: `value` its slot; 16 does the same
##   but cancels it before `submit`;
## - 4 cancels slot `slot`; 5 releases it through the set;
## - 6 subscribes to `meter.changed_event` on `route`: `value` its slot; 7
##   unsubscribes slot `slot`;
## - 8 holds every handler on a gate; 9 lets them go;
## - 10 closes `route` (`closeRoute`); 11 renews it (`renewRoute`); 15
##   releases its handle through the set;
## - 12 reports a failure (`prepareRc` of `report_failure`) with the reason
##   `watch-<value>`, and waits for its completion: `value` its code;
## - 13 counts: `note` is `done <code>:<n>… | heard <n> | holding <n> | ends
##   <code>:<n>… | subends <code>:<n>…`, and `value` the last value heard;
## - 14 reads slot `slot`: `value` its code, or 255 while it has not
##   completed, and `note` its label.
##
## Handlers, end callbacks and completions record in shared C memory, with no
## GC'd value: they run on whatever thread the binding uses (refc).

{.used.} # imported by the tests for the C symbols it exports
import std/[atomics, locks, os, strutils]
import ../generated/[meter_module_calls, watch_module_kit]
import ../../kit/routes

const
  MaxRoutes = 4
  MaxCalls = 256
  MaxSubs = 64
  Pending = 255

type
  CallSlot = object
    owner: ptr Shared ## the completion's `user` is its slot
    call: PreparedCall
    code: Atomic[int]
    value: Atomic[uint64]
    label: array[65, char]

  Shared = object ## Plain data in shared memory: callbacks run on any thread.
    lock: Lock
    set: RouteSet
    root: ContractRoot
    schema: ptr UncheckedArray[uint8]
    schemaLen: int
    all: bool
    routes: array[MaxRoutes, RouteHandle]
    routeIds: array[MaxRoutes, array[129, char]]
    nRoutes: int
    calls: array[MaxCalls, CallSlot]
    nCalls: int
    subs: array[MaxSubs, Subscription]
    nSubs: int
    held: Atomic[bool]
    holding: Atomic[int]
    heard: Atomic[int]
    last: Atomic[uint64]
    done: array[16, Atomic[int]]
    ends: array[16, Atomic[int]]
    subEnds: array[16, Atomic[int]]
    reported: Atomic[int]
    dir: array[1025, char] ## the state directory

  Watch* = ref object
    shared: ptr Shared

proc codeOf(f: InvocationFailure): int =
  ord(f.code)

proc codeOf[T](r: Result[T, InvocationFailure]): int =
  if r.isOk:
    0
  else:
    ord(r.error.code)

proc bump(a: var array[16, Atomic[int]], code: int) =
  a[min(max(code, 0), 15)] += 1

proc summary(a: var array[16, Atomic[int]]): string =
  for i in 0 ..< a.len:
    let n = a[i].load
    if n > 0:
      result.add(" " & $i & ":" & $n)

proc text(a: openArray[char]): string =
  for c in a:
    if c == '\0':
      break
    result.add(c)

proc put(dst: var openArray[char], s: string) =
  let n = min(s.len, dst.len - 1)
  for i in 0 ..< n:
    dst[i] = s[i]
  dst[n] = '\0'

# Callbacks ----------------------------------------------------------------------------

proc countsNote(s: ptr Shared): string =
  "done" & summary(s.done) & " | heard " & $s.heard.load & " | holding " &
    $s.holding.load & " | ends" & summary(s.ends) & " | subends" & summary(s.subEnds)

proc onEnd(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).ends.bump(ord(code))

proc onSubEnd(
    sub: Subscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).subEnds.bump(ord(reason))

proc onHeard(ev: MeterChangedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  s.heard += 1
  s.last.store(ev.value)
  s.holding += 1
  while s.held.load:
    sleep(1)
  s.holding -= 1

proc onRead(
    outcome: Result[MeterReadResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let c = cast[ptr CallSlot](user)
  let s = c.owner
  if outcome.isOk:
    c.value.store(outcome.get.reading.value)
    c.label.put(outcome.get.label)
  s.done.bump(codeOf(outcome))
  c.code.store(codeOf(outcome), moRelease)

proc onReport(
    outcome: Result[LogosNSRuntimeControlReportFailureResponse, InvocationFailure],
    user: pointer,
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  s.reported.store(codeOf(outcome) + 1)

# The module ---------------------------------------------------------------------------

proc unhex(s: string): Result[seq[byte], string] =
  try:
    let raw = parseHexStr(s.strip)
    ok(@(raw.toOpenArrayByte(0, raw.high)))
  except ValueError as e:
    err(e.msg)

proc open(s: ptr Shared): Result[OpenedRoutes, InvocationFailure] =
  let card = (if s.all: Cardinality.All_runtime_visible else: Cardinality.Single)
  let opened = ?s.set.openRoute(
    s.root,
    s.schema.toOpenArray(0, s.schemaLen - 1),
    cardinality = card,
    onRouteEnd = onEnd,
    user = s,
  )
  for o in opened.routes:
    if o.handle.isOk and s.nRoutes < MaxRoutes:
      s.routes[s.nRoutes] = o.handle.get
      s.routeIds[s.nRoutes].put(o.record.route)
      inc s.nRoutes
  ok(opened)

proc initModule(_: type Watch, init: ModuleInit): Result[Watch, InvocationFailure] =
  let dir = init.stateDir.valueOr:
    return err(failure(ecInvalidParams, "no state directory"))
  let words =
    try:
      readFile(dir / "watch.cmd").splitLines()
    except IOError as e:
      return err(failure(ecInvalidParams, "watch.cmd: " & e.msg))
  if words.len < 2:
    return err(failure(ecInvalidParams, "watch.cmd: a root and a schema"))
  let rootBytes = unhex(words[0]).valueOr:
    return err(failure(ecInvalidParams, "the root: " & error))
  let schema = unhex(words[1]).valueOr:
    return err(failure(ecInvalidParams, "the schema: " & error))
  if rootBytes.len != 32 or schema.len == 0:
    return err(failure(ecInvalidParams, "watch.cmd: a 32-byte root and a schema"))
  let s = cast[ptr Shared](allocShared0(sizeof(Shared)))
  initLock(s.lock)
  copyMem(addr s.root[0], unsafeAddr rootBytes[0], 32)
  s.schema = cast[ptr UncheckedArray[uint8]](allocShared0(schema.len))
  copyMem(s.schema, unsafeAddr schema[0], schema.len)
  s.schemaLen = schema.len
  s.dir.put(dir)
  s.all = "all" in words[2 .. ^1]
  s.set = newRouteSet(init.services).valueOr:
    deallocShared(s.schema)
    deallocShared(s)
    return err(error)
  if "noopen" notin words[2 .. ^1]:
    let r = s.open()
    if r.isErr:
      discard s.set.close(initFailed = true)
      deallocShared(s.schema)
      deallocShared(s)
      return err(r.error)
  ok(Watch(shared: s))

proc destroyModule(m: Watch) =
  let s = m.shared
  discard s.set.close()
  try:
    writeFile(text(s.dir) / "watch.counts", countsNote(s) & "\n" & $s.last.load & "\n")
  except IOError:
    discard # the test then finds no file
  deallocShared(s.schema)
  deallocShared(s)

proc answer(code: int, value = 0'u64, note = ""): WatchProbeResponse =
  WatchProbeResponse(code: uint32(code), value: value, note: note)

proc routeAt(s: ptr Shared, i: uint32): Result[RouteHandle, InvocationFailure] =
  if int(i) >= s.nRoutes or s.routes[i].isNil:
    return err(failure(ecInvalidParams, "no route " & $i))
  ok(s.routes[i])

proc prepared(
    s: ptr Shared, request: WatchProbeRequest, cancelFirst: bool
): Result[WatchProbeResponse, InvocationFailure] =
  ## Ops 3 and 16: a prepared `meter.read` in a slot of its own, submitted.
  let h = ?s.routeAt(request.route)
  var slot: int
  withLock s.lock:
    if s.nCalls >= MaxCalls:
      return err(failure(ecModule, "no call slot"))
    slot = s.nCalls
    s.calls[slot].owner = s
    s.calls[slot].code.store(Pending, moRelease)
    inc s.nCalls
  let user = cast[pointer](addr s.calls[slot])
  let c = h.prepareInvoke(
    MeterReadRequest(channel: request.channel), onRead, user, request.value
  )
  if c.isErr:
    s.calls[slot].code.store(codeOf(c))
    return ok(answer(codeOf(c), uint64(slot)))
  s.calls[slot].call = c.get
  s.set.adopt(c.get)
  if cancelFirst:
    c.get.cancel()
  c.get.submit()
  ok(answer(0, uint64(slot)))

proc probe(
    m: Watch, request: WatchProbeRequest
): Result[WatchProbeResponse, InvocationFailure] =
  let s = m.shared
  case request.op
  of 1:
    let r = s.open()
    if r.isErr:
      return ok(answer(codeOf(r.error), 0, r.error.message.get("")))
    var ids: seq[string]
    for o in r.get.routes:
      ids.add(o.record.route & (if o.handle.isOk: ""
        else: "!" & $codeOf(o.handle)))
    if r.get.partial:
      ids.add("partial")
    ok(answer(0, uint64(r.get.routes.len), ids.join(" ")))
  of 2:
    let h = ?s.routeAt(request.route)
    let count = (if request.value > 0: request.value else: 1'u64)
    var last: MeterReadResponse
    for _ in 0'u64 ..< count:
      let r = h.invoke(MeterReadRequest(channel: request.channel))
      if r.isErr:
        return ok(answer(codeOf(r), 0, r.error.message.get("")))
      last = r.get
    ok(answer(0, last.reading.value, last.label))
  of 3:
    s.prepared(request, cancelFirst = false)
  of 4:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    s.calls[request.slot].call.cancel()
    ok(answer(0))
  of 5:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    let r = s.set.release(s.calls[request.slot].call)
    ok(answer(codeOf(r)))
  of 6:
    let h = ?s.routeAt(request.route)
    let sub = h.subscribe(MeterChangedEvent, onHeard, onSubEnd, nil, s)
    if sub.isErr:
      return ok(answer(codeOf(sub)))
    var slot: int
    withLock s.lock:
      slot = s.nSubs
      s.subs[slot] = sub.get
      inc s.nSubs
    ok(answer(0, uint64(slot)))
  of 7:
    var n: int
    withLock s.lock:
      n = s.nSubs
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no subscription"))
    ok(answer(codeOf(s.subs[request.slot].unsubscribe())))
  of 8:
    s.held.store(true)
    ok(answer(0))
  of 9:
    s.held.store(false)
    ok(answer(0))
  of 10:
    if int(request.route) >= s.nRoutes:
      return err(failure(ecInvalidParams, "no route"))
    let r = s.set.closeRoute(text(s.routeIds[request.route]))
    ok(answer(codeOf(r)))
  of 11:
    if int(request.route) >= s.nRoutes:
      return err(failure(ecInvalidParams, "no route"))
    let r = s.set.renewRoute(text(s.routeIds[request.route]))
    ok(answer(codeOf(r), 0, (if r.isOk: r.get.route else: "")))
  of 12:
    s.reported.store(0)
    let c = s.set.prepareRc(
      "report_failure",
      LogosNSRuntimeControlReportFailureRequest(
        reason: Opt.some("watch-" & $request.value)
      ),
      LogosNSRuntimeControlReportFailureResponse,
      onReport,
      s,
    )
    if c.isErr:
      return ok(answer(codeOf(c)))
    c.get.submit()
    while s.reported.load == 0:
      sleep(1)
    let code = s.reported.load - 1
    discard s.set.release(c.get)
    ok(answer(code))
  of 13:
    ok(answer(0, s.last.load, countsNote(s)))
  of 14:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    let c = addr s.calls[request.slot]
    let code = c.code.load(moAcquire)
    if code == Pending:
      return ok(answer(Pending))
    ok(answer(code, c.value.load, text(c.label)))
  of 15:
    let h = ?s.routeAt(request.route)
    s.routes[request.route] = nil
    ok(answer(codeOf(s.set.release(h))))
  of 16:
    s.prepared(request, cancelFirst = true)
  else:
    err(failure(ecInvalidParams, "no op " & $request.op))

exportWatchModule(Watch)
