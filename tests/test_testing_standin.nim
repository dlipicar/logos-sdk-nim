## `logos_sdk/testing/standin` (SDK-2a, I181; `tier5-plans/stepSDK-2a-plan.md`
## §8.1) [IMPL]: the consumer stand-in, every case in a child process
## (`standinCase`, `runOrders`) and, where the order matters, once per order.
##
## The libraries: the meter (`testing/fixtures/meter_impl.nim`, the provider),
## `watch` (`testing/fixtures/watch_impl.nim`, a plain-kit consumer of the
## meter) and `ledger` (`testing/fixtures/ledger_lib.nim`, the confined kit).
## The parent builds them; a child gets their paths in its environment.
##
## The groups (§8.1): a raw-ABI consumer written here, with no kit, for each
## row of §3 (item 1); one misbehaving raw consumer per witness finding, whose
## child must fail at once with the witness's line (item 2); `watch` against
## the meter (item 3); and `ledger` against the meter (item 4). The cases the
## order matters to run under every order.

when defined(posix):
  import std/[atomics, locks, os, strutils, tempfiles]
  import unittest2
  import results
  import logos_sdk_common/abi/types
  import logos_sdk_common/base/entry
  import logos_sdk_common/contracts/rc_types
  import logos_sdk/testing/kitbuild
  import logos_sdk_common/testing/standin
  import
    logos_sdk/testing/generated/
      [ledger_module_types, meter_module_types, watch_module_types]

  const
    meterVar = "LCN_STANDIN_METER"
    watchVar = "LCN_STANDIN_WATCH"
    ledgerVar = "LCN_STANDIN_LEDGER"
    stateVar = "LCN_STANDIN_STATE"
    changed = "meter.changed_event"

  proc meterLib(): Library =
    load(getEnv(meterVar), "meter_module")

  proc watchLib(): Library =
    load(getEnv(watchVar), "watch_module")

  proc ledgerLib(): Library =
    load(getEnv(ledgerVar), "ledger_module")

  func code(e: ErrorCode): uint32 =
    uint32(ord(e))

  func cerr(e: ErrorCode): CErrorCode =
    CErrorCode(ord(e))

  proc hex(b: openArray[byte]): string =
    for x in b:
      result.add toHex(x, 2)

  proc stateDirFor(name: string): string =
    ## A state directory of the child's own, 0700.
    result = getEnv(stateVar) / name
    createDir(result)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc waitUntil(what: string, cond: proc(): bool, boundMs = 10_000) =
    for _ in 0 ..< boundMs:
      if cond():
        return
      sleep(1)
    failCase("waited " & $boundMs & " ms for " & what)

  proc lines(path: string): int =
    try:
      readFile(path).countLines - 1
    except IOError:
      0

  # `watch` against the meter ----------------------------------------------------------------

  type Pair = object ## `watch` and the meter on one stage: no GC'd field
    s: ptr Stage
    meter: ProviderId
    watch: ConsumerId

  var watchDir, meterDir: string ## the child's thread only

  proc pair(order: Order, name: string, words = "", start = true): Pair =
    ## The meter, and `watch` with its `watch.cmd` (the meter's root and
    ## construction input, then `words`); both started unless `start` is false.
    let s = newStage(order)
    meterDir = stateDirFor(name & "-" & $order & "-m")
    let m = s.provider(meterLib(), stateDir = meterDir)
    let (root, schema) = s.contract(m)
    watchDir = stateDirFor(name & "-" & $order & "-w")
    writeFile(
      watchDir / "watch.cmd", hex(root) & "\n" & hex(schema) & "\n" & words & "\n"
    )
    let w = s.consumer(watchLib(), stateDir = watchDir)
    if start:
      s.start()
    Pair(s: s, meter: m, watch: w)

  proc request(
      op: uint32, route = 0'u32, slot = 0'u32, channel = 0'u32, value = 0'u64
  ): seq[byte] =
    encode(
      WatchProbeRequest(
        op: op, route: route, slot: slot, channel: channel, value: value
      )
    ).get

  proc probe(
      p: Pair, op: uint32, route = 0'u32, slot = 0'u32, channel = 0'u32, value = 0'u64
  ): WatchProbeResponse =
    let o = p.s.call(p.watch, "probe", request(op, route, slot, channel, value))
    need(
      o.status.isOk,
      "probe " & $op & ": " & (
        if o.status.isErr:
          $o.status.error.code & " " & o.status.error.message.get("")
        else:
          ""
      ),
    )
    WatchProbeResponse.decode(o.response).get

  type Bg = object ## a probe on a thread of its own, in shared memory
    t: Thread[ptr Bg]
    p: Pair
    op, route, slot, channel: uint32
    value: uint64
    code: int ## its response's code, or 1000 + the call's failure code
    got: uint64 ## its response's value
    done: Atomic[bool]

  proc bgRun(b: ptr Bg) {.thread.} =
    {.cast(gcsafe).}:
      let o = b.p.s.call(
        b.p.watch, "probe", request(b.op, b.route, b.slot, b.channel, b.value)
      )
      if o.status.isOk:
        let r = WatchProbeResponse.decode(o.response).get
        b.code = int(r.code)
        b.got = r.value
      else:
        b.code = 1000 + ord(o.status.error.code)
    b.done.store(true)

  proc background(
      p: Pair, op: uint32, route = 0'u32, slot = 0'u32, channel = 0'u32, value = 0'u64
  ): ptr Bg =
    ## Probe `op` on a thread of its own: under `inline` a dispatch provider runs
    ## inside `submit`, so a prepared call to a waiting channel holds its probe.
    result = createShared(Bg)
    result.p = p
    result.op = op
    result.route = route
    result.slot = slot
    result.channel = channel
    result.value = value
    createThread(result.t, bgRun, result)

  proc join(b: ptr Bg) =
    joinThread(b.t)

  proc counts(p: Pair): string =
    p.probe(13).note

  proc field(note, name: string): string =
    ## One part of `counts`' note, after its name: `done`, `heard`, `holding`,
    ## `ends` or `subends`.
    for part in note.split(" | "):
      if part == name or part.startsWith(name & " "):
        return part[name.len .. ^1].strip
    "?"

  proc waitCount(p: Pair, name, want: string, boundMs = 10_000) =
    ## Until `counts`' part `name` reads `want`.
    for _ in 0 ..< boundMs:
      if p.counts.field(name) == want:
        return
      sleep(1)
    failCase(name & " never read " & want & ": " & p.counts)

  proc settled(p: Pair, slot: uint32 | uint64, boundMs = 10_000): WatchProbeResponse =
    ## Slot `slot` once its completion ran.
    for _ in 0 ..< boundMs:
      result = p.probe(14, slot = uint32(slot))
      if result.code != 255:
        return
      sleep(1)
    failCase("slot " & $slot & " never completed")

  proc diagnosed(p: Pair, n: int) =
    ## Until the stage has ignored `n` late answers or second completions.
    waitUntil(
      $n & " diagnostics",
      proc(): bool =
        p.s.notes.diagnostics >= n,
    )

  # The cases, each run by a child, under every order ------------------------------------

  standinCase "watch reads":
    let p = pair(order, "reads")
    let r = p.probe(2, channel = 4)
    need(r.code == 0 and r.value == 40 and r.note == "ch4", $r)
    # [row 10] a failure, a response outside the schema, a failure that is
    # not a valid status, and the codes provider code may not return
    for ch in [13'u32, 14, 16, 9001, 9002, 9003, 9004, 9005]:
      let f = p.probe(2, channel = ch)
      need(f.code == code(ecModule), $ch & ": " & $f)
    let a = p.probe(3, channel = 5)
    need(a.code == 0, $a)
    let d = p.settled(a.value)
    need(d.code == 0 and d.value == 50 and d.note == "ch5", $d)
    need(p.counts.field("done") == "0:1", p.counts)
    p.s.stop()

  standinCase "watch events":
    let p = pair(order, "events")
    let sub = p.probe(6)
    need(sub.code == 0, $sub)
    # [row 5] the handler runs inside the publication: done when the call is
    need(p.probe(2, channel = 15).code == 0)
    need(p.counts.field("heard") == "1" and p.probe(13).value == 150, p.counts)
    need(p.probe(2, channel = 25).code == 0) # from a thread of the meter's own
    need(p.counts.field("heard") == "2" and p.probe(13).value == 250, p.counts)
    let bits = p.probe(2, channel = 26) # an unknown event, a bad payload, then 260
    need(bits.code == 0 and bits.value == 7, $bits)
    need(p.counts.field("heard") == "3" and p.probe(13).value == 260, p.counts)
    need(p.probe(7, slot = uint32(sub.value)).code == 0)
    need(p.probe(2, channel = 15).code == 0)
    need(p.counts.field("heard") == "3", p.counts)
    need(p.s.handlerRuns(p.watch, changed) == 3)
    need(p.s.notes.dropped == 0)
    p.s.stop()

  standinCase "watch deadline":
    # [row 3] TIMEOUT without waiting for the provider, the invocation
    # cancelled, and the late answer dropped
    let p = pair(order, "deadline")
    let b = p.background(3, channel = 23, value = 300)
    waitUntil(
      "the meter's cancelled file",
      proc(): bool =
        fileExists(meterDir / "cancelled"),
    )
    let d = p.settled(0'u32)
    need(d.code == code(ecTimeout), $d)
    writeFile(meterDir / "open", "")
    b.join()
    need(b.code == 0 and b.got == 0, $b.code)
    p.diagnosed(1)
    need(p.probe(14, slot = 0).code == code(ecTimeout))
    need(p.counts.field("done") == "6:1", p.counts)
    p.s.stop()

  standinCase "watch cancel":
    # [row 2] `cancel` decides CANCELLED first; the meter, asked to cancel,
    # answers later and its answer is dropped
    let p = pair(order, "cancel")
    let b = p.background(3, channel = 22)
    waitUntil(
      "the meter's held file",
      proc(): bool =
        lines(meterDir / "held") >= 1,
    )
    need(p.probe(4, slot = 0).code == 0)
    let d = p.settled(0'u32)
    need(d.code == code(ecCancelled), $d)
    b.join()
    need(b.code == 0, $b.code)
    p.diagnosed(1)
    # [row 3] a cancel before `submit`: CANCELLED at submit, never dispatched
    let reads = p.probe(2, channel = 20).value
    let early = p.probe(16, channel = 4)
    need(early.code == 0, $early)
    let e = p.settled(early.value)
    need(e.code == code(ecCancelled), $e)
    need(
      p.probe(2, channel = 20).value == reads + 1, "the cancelled call was dispatched"
    )
    need(p.counts.field("done") == "9:2", p.counts)
    p.s.stop()

  standinCase "watch release":
    # [row 4] release of a submitted call: decided CANCELLED, and release waits
    # for the completion
    let p = pair(order, "release")
    let b = p.background(3, channel = 22)
    waitUntil(
      "the meter's held file",
      proc(): bool =
        lines(meterDir / "held") >= 1,
    )
    need(p.probe(5, slot = 0).code == 0)
    let d = p.probe(14, slot = 0)
    need(d.code == code(ecCancelled), "release returned before its completion: " & $d)
    b.join()
    p.diagnosed(1)
    p.s.stop()

  standinCase "watch ends":
    # [row 7] three routes, each with a call admitted, end with each reason
    let p = pair(order, "ends", start = false)
    p.s.script.establishRoutes = 3
    p.s.start()
    let ids = p.s.routeIds(p.watch)
    need(ids.len == 3, $ids)
    var bs: seq[ptr Bg]
    for i in 0'u32 .. 2:
      bs.add p.background(3, route = i, channel = 22)
    waitUntil(
      "three held calls",
      proc(): bool =
        lines(meterDir / "held") >= 3,
    )
    p.s.endRoute(ids[0], ecNotAuthorised)
    p.s.endRoute(ids[1], ecNotReady)
    p.s.endRoute(ids[2], ecTransport)
    for b in bs:
      b.join()
      need(b.code == 0, $b.code)
    let revoked = p.settled(bs[0].got)
    need(revoked.code == code(ecTransport), "revoked: " & $revoked)
    for i in 1 .. 2:
      let r = p.settled(bs[i].got)
      need(r.code == 0 and r.value == 1, "ended " & $i & ": " & $r)
    p.waitCount("ends", "4:1 5:1 8:1")
    need(p.probe(2, route = 0, channel = 4).code == code(ecNotAuthorised))
    need(p.probe(2, route = 1, channel = 4).code == code(ecNotReady))
    need(p.probe(2, route = 2, channel = 4).code == code(ecNotReady))
    p.s.stop()

  standinCase "watch closure":
    # [row 7] a renewal, then a closure while a call is admitted: the meter,
    # asked to cancel, answers 1, and a closure lets the answer complete
    let p = pair(order, "close")
    let rn = p.probe(11)
    need(rn.code == 0, $rn)
    let b = p.background(3, channel = 22)
    waitUntil(
      "the meter's held file",
      proc(): bool =
        lines(meterDir / "held") >= 1,
    )
    let c = p.probe(10)
    need(c.code == 0, $c)
    b.join()
    let d = p.settled(b.got)
    need(d.code == 0 and d.value == 1, $d)
    p.waitCount("ends", "8:1")
    need(p.probe(2, channel = 4).code == code(ecNotReady))
    p.s.stop()

  standinCase "watch report":
    let p = pair(order, "report")
    let r = p.probe(12, value = 7)
    need(r.code == 0, $r)
    let n = p.s.notes
    need(n.reports[0] == 1 and n.lastReports[0] == "watch-7", $n)
    p.s.stop()

  standinCase "watch establish":
    # [plan §5] each establish_route and materialize_route outcome
    let p = pair(order, "establish", words = "noopen")
    for e in ErrorCode:
      if e == ecOk:
        continue
      withStage:
        p.s.script.establishFail = cerr(e)
      let r = p.probe(1)
      need(r.code == code(e), $e & ": " & $r)
    withStage:
      p.s.script.establishFail = CErrorCode(0)
      p.s.script.establishRoutes = 0
    let none = p.probe(1)
    need(none.code == 0 and none.value == 0, $none)
    withStage:
      p.s.script.establishRoutes = 2
      p.s.script.establishPartial = true
    let two = p.probe(1)
    need(two.code == 0 and two.value == 2 and two.note.endsWith(" partial"), $two)
    withStage:
      p.s.script.establishRoutes = 1
      p.s.script.establishPartial = false
      p.s.script.establishState = rkClosed
    need(p.probe(1).code == code(ecModule)) # the kit refuses a route not ready
    withStage:
      p.s.script.establishState = rkReady
      p.s.script.establishContinuation = true
    need(p.probe(1).code == code(ecModule)) # and a continuation
    withStage:
      p.s.script.establishContinuation = false
      p.s.script.materializeFail = cerr(ecNotAuthorised)
    let m = p.probe(1)
    need(m.code == 0 and m.value == 1 and m.note.endsWith("!4"), $m)
    p.s.stop()

  standinCase "watch burst":
    # [row 6; plan §7.1] watch subscribes on route A; a publication through
    # route B holds A's handler, and route C's publications queue behind it
    # (the plain kit serializes each handle's operations, so B is held too):
    # the 1024 queued are taken, the next ends the subscription MODULE_ERROR
    # and discards the queue, so none of them runs
    let p = pair(order, "burst", start = false)
    p.s.script.establishRoutes = 3
    p.s.start()
    need(p.probe(6, route = 0).code == 0)
    need(p.probe(8).code == 0)
    let first = p.background(2, route = 1, channel = 15)
    p.waitCount("holding", "1")
    # Repeat inside one probe so 1025 calls do not spawn 1025 fresh threads
    # (and 5125 per-thread CDDL parses) against the 60 s case deadline.
    need(p.probe(2, route = 2, channel = 15, value = 1025).code == 0)
    need(p.probe(9).code == 0)
    first.join()
    need(first.code == 0, $first.code)
    p.waitCount("subends", "3:1")
    need(p.counts.field("heard") == "1", p.counts)
    need(p.s.handlerRuns(p.watch, changed) == 1)
    p.s.stop()

  standinCase "watch subscribe window":
    # [plan §6; INTERFACE l.1398] a delivery begins before `subscribe` returns
    let p = pair(order, "window")
    p.s.subscribeWindow(encode(MeterChangedEvent(value: 77)).get)
    need(p.probe(6).code == 0)
    p.waitCount("heard", "1")
    need(p.probe(13).value == 77)
    p.s.stop()

  standinCase "watch end before registration":
    let p = pair(order, "before", words = "noopen")
    withStage:
      p.s.script.endAt = epBeforeRegistration
      p.s.script.endReason = cerr(ecNotReady)
    # observe_end returns the code and installs nothing (l.1459), so the kit's
    # wrap fails NOT_READY and no end report runs
    let r = p.probe(1)
    need(r.code == 0 and r.value == 1 and r.note == "route-0!8", $r)
    sleep(200)
    need(p.counts.field("ends") == "", p.counts)
    p.s.stop()

  standinCase "watch end in the observe window":
    # [INTERFACE l.1450] the end callback begins before `observe_end` returns;
    # the kit's `observe_subscription_end` then meets a terminal handle, which
    # returns its code (as the Runtime's, DECISIONS I105), so the kit's wrap
    # fails NOT_READY with the end reported (`kit/routes.materialize`)
    let p = pair(order, "owindow", words = "noopen")
    withStage:
      p.s.script.endAt = epObserveWindow
      p.s.script.endReason = cerr(ecNotReady)
    let r = p.probe(1)
    need(r.code == 0 and r.value == 1 and r.note == "route-0!8", $r)
    p.waitCount("ends", "8:1")
    p.s.stop()

  standinCase "watch end while admitted":
    let p = pair(order, "admitted", start = false)
    p.s.script.establishRoutes = 2
    p.s.start()
    withStage:
      p.s.script.endAt = epWhileAdmitted
      p.s.script.endReason = cerr(ecNotReady)
    let closed = p.probe(2, route = 0, channel = 4)
    need(closed.code == 0 and closed.value == 40, $closed)
    withStage:
      p.s.script.endAt = epWhileAdmitted
      p.s.script.endReason = cerr(ecNotAuthorised)
    let revoked = p.probe(2, route = 1, channel = 4)
    need(revoked.code == code(ecTransport), $revoked)
    p.waitCount("ends", "4:1 8:1")
    p.s.stop()

  standinCase "watch end while a handler runs":
    let p = pair(order, "handler")
    need(p.probe(6).code == 0)
    withStage:
      p.s.script.endAt = epWhileHandler
      p.s.script.endReason = cerr(ecNotReady)
    need(p.probe(2, channel = 15).code == 0)
    p.waitCount("ends", "8:1")
    need(p.counts.field("heard") == "1", p.counts)
    p.s.stop()

  standinCase "watch stop":
    # [row 13] the end report NOT_READY before destroy; the counts after it.
    # Under `endLast` none: destroy's release suppresses it (l.1461).
    let p = pair(order, "stop")
    need(p.probe(6).code == 0)
    p.s.stop()
    let after = readFile(watchDir / "watch.counts").splitLines
    need(
      after[0].field("ends") == (if order == Order.endLast: "" else: "8:1"), after[0]
    )
    need(after[0].field("subends") == "", after[0])

  standinCase "watch provider stop":
    # [row 13] the provider's routes end NOT_READY first
    let p = pair(order, "pstop")
    p.s.stopProvider(p.meter)
    p.waitCount("ends", "8:1")
    need(p.probe(2, channel = 4).code == code(ecNotReady))
    p.s.stop()

  # A raw-ABI consumer, written in the suite (§8.1 items 1 and 2) -------------------------
  #
  # Its library entries are this program's own procedures (`rawLib`). A case
  # drives its Runtime Control binding and route handles from the test's
  # threads, through the vtables, with no kit, so each row of §3 is seen as
  # the stage gives it.

  const
    MaxSeen = 4096
    inventory = "logos.runtime_control.inventory_changed_event"

  type
    RawCall = object ## a prepared call and what its completion saw
      call: LogosAsyncCall
      code, done, thread: Atomic[int]
      value: Atomic[uint64]
      hold, inside, inDestroy: Atomic[bool]
      action: Atomic[int] ## 1: releases its own call (W1); 2: cancels it

    Task = object ## a procedure on a thread of its own
      t: Thread[ptr Task]
      run: proc() {.nimcall, gcsafe, raises: [].}
      done: Atomic[bool]

    Raw = object
      s: ptr Stage
      meter: ProviderId
      c: ConsumerId

  var
    rcs: array[4, ptr LogosRuntimeControlBinding] ## by init order
    nRcs: Atomic[int]
    rawInput: LogosModuleInitInput
    rawInitThread: Atomic[int]
    rawRefuse: bool
    rawCell: int ## its context's storage
    rawDestroying: Atomic[bool]
    rawDestroyHook: proc() {.nimcall, gcsafe, raises: [].}
    rawRoot: ContractRoot
    rawSchema: seq[byte] ## the child's thread only
    ids: seq[string] ## the routes `routes` made: the child's thread only
    hA, hB, hC, hD: ptr LogosRouteHandle
    gCall: ptr RawCall
    seenLock: Lock
    seen: array[MaxSeen, uint64]
    seenThread: array[MaxSeen, int]
    nSeen: Atomic[int]
    hold: Atomic[bool]
    holding: Atomic[int]
    handlerAction: Atomic[int]
    ownSub: LogosSubscriptionId
    endCode, endCount, endThread, subEndCode, destroyCode: Atomic[int]
    endAction: Atomic[int]
    rcSeen, rcSeenThread, rcSubEnd: Atomic[int]

  initLock(seenLock)

  func cok(): CErrorCode =
    CErrorCode(0)

  # Its library entries

  proc rawName(): cstring {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "a literal".} =
    cstring("raw_module")

  proc rawInit(
      input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "copies into globals".} =
    {.cast(gcsafe).}:
      rawInput = input[]
      rcs[nRcs.fetchAdd(1)] = input.runtimeControl
      rawInitThread.store(getThreadId())
      if rawRefuse:
        return LogosResult(code: cerr(ecModule))
      outContext[] = cast[ptr LogosModuleContext](addr rawCell)
    LogosResult()

  proc rawDestroy(
      m: ptr LogosModuleContext
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    rawDestroying.store(true)
    {.cast(gcsafe).}:
      if not rawDestroyHook.isNil:
        rawDestroyHook()

  proc rawSurface(
      outLen: ptr csize_t
  ): ptr uint8 {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "no surface".} =
    outLen[] = 0
    nil

  proc rawFree(
      m: ptr LogosModuleContext, p: pointer
  ) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "frees nothing".} =
    discard

  proc rawDispatch(
      m: ptr LogosModuleContext,
      methodName: cstring,
      params: ptr UncheckedArray[uint8],
      len: csize_t,
      outResponse: ptr ptr UncheckedArray[uint8],
      outLen: ptr csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "no method".} =
    LogosResult(code: cerr(ecMethodNotFound))

  proc rawLib(): Library =
    Library(
      name: rawName,
      init: rawInit,
      destroy: rawDestroy,
      callSurface: rawSurface,
      free: rawFree,
      dispatch: rawDispatch,
    )

  proc raw(order: Order, name: string, n = 1, start = true): Raw =
    ## The meter and the raw consumer; `establish_route` answers `n` routes.
    let s = newStage(order)
    s.script.establishRoutes = n
    meterDir = stateDirFor(name & "-" & $order & "-m")
    let m = s.provider(meterLib(), stateDir = meterDir)
    let (root, schema) = s.contract(m)
    rawRoot = root
    rawSchema = schema
    let c = s.consumer(
      rawLib(),
      stateDir = stateDirFor(name & "-" & $order & "-r"),
      configuration = @[0xA0'u8],
    )
    if start:
      s.start()
    Raw(s: s, meter: m, c: c)

  # Its binding and handles, through the vtables

  proc bytesOf(b: openArray[byte]): ptr UncheckedArray[uint8] =
    if b.len == 0:
      nil
    else:
      cast[ptr UncheckedArray[uint8]](unsafeAddr b[0])

  proc rcCall(
      bare: string, params: openArray[byte], rc = rcs[0]
  ): (CErrorCode, seq[byte]) =
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    let r = rc.vtable.call(
      rc, cstring(bare), bytesOf(params), csize_t(params.len), addr outp, addr n
    )
    var resp: seq[byte]
    if r.code == cok() and not outp.isNil:
      resp = @(outp.toOpenArray(0, int(n) - 1))
      rc.vtable.releaseResponse(rc, outp, n)
    (r.code, resp)

  var keys: int

  proc establish(rc = rcs[0]): seq[string] =
    inc keys
    let req = LogosNSRuntimeControlEstablishRouteRequest(
      request_key: "raw-" & $keys,
      contract: SchemaCommitment(schema_root: @rawRoot),
      cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
        kind: LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
      ),
    )
    let (code, bytes) = rcCall("establish_route", encode(req).get, rc)
    need(code == cok(), "establish_route: " & $int(code))
    for rec in LogosNSRuntimeControlEstablishRouteResponse.decode(bytes).get.routes:
      result.add rec.route

  proc materialize(
      route: string, rc = rcs[0], root = rawRoot, schema = rawSchema
  ): (CErrorCode, ptr LogosRouteHandle) =
    var expected = root
    let h = createShared(LogosRouteHandle)
    let r = rc.vtable.materializeRoute(
      rc, cstring(route), addr expected, bytesOf(schema), csize_t(schema.len), h
    )
    (r.code, h)

  proc routes(n: int): seq[ptr LogosRouteHandle] =
    ## `n` routes to the meter (the script's `establishRoutes`), materialized;
    ## their ids in `ids`.
    ids = establish()
    for id in ids:
      let (code, h) = materialize(id)
      need(code == cok(), "materialize " & id & ": " & $int(code))
      result.add h
    need(result.len == n, $result.len & " routes")

  proc readParams(ch: uint32): seq[byte] =
    encode(MeterReadRequest(channel: ch)).get

  proc routeCall(
      h: ptr LogosRouteHandle, ch: uint32, bare = "read", params: seq[byte] = @[]
  ): (CErrorCode, uint64) =
    ## A synchronous route call; the response's reading, its buffer released.
    let p = (if params.len > 0: params else: readParams(ch))
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    let r =
      h.vtable.call(h, cstring(bare), bytesOf(p), csize_t(p.len), addr outp, addr n)
    var v = 0'u64
    if r.code == cok() and not outp.isNil:
      let d = MeterReadResponse.decode(outp.toOpenArray(0, int(n) - 1))
      if d.isOk:
        v = d.get.reading.value
      h.vtable.releaseResponse(h, outp, n)
    (r.code, v)

  proc rawComplete(
      user: pointer,
      status: LogosResult,
      response: ptr UncheckedArray[uint8],
      len: csize_t,
      owner: LogosResponseOwner,
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    let c = cast[ptr RawCall](user)
    c.inside.store(true)
    c.thread.store(getThreadId())
    c.inDestroy.store(rawDestroying.load)
    if status.code == cok() and not response.isNil and len > 0:
      let d = MeterReadResponse.decode(response.toOpenArray(0, int(len) - 1))
      if d.isOk:
        c.value.store(d.get.reading.value)
    if not owner.release.isNil:
      owner.release(owner.state)
    while c.hold.load:
      sleep(1)
    case c.action.load
    of 1:
      c.call.vtable.release(addr c.call)
    of 2:
      c.call.vtable.cancel(addr c.call)
    else:
      discard
    c.code.store(int(status.code))
    c.inside.store(false)
    c.done += 1

  proc prepare(
      h: ptr LogosRouteHandle,
      ch: uint32,
      timeoutMs = -1,
      bare = "read",
      params: seq[byte] = @[],
  ): ptr RawCall =
    result = createShared(RawCall)
    var opts = LogosAsyncOptions(
      abiVersion: AsyncCallAbiVersion,
      structSize: csize_t(sizeof(LogosAsyncOptions)),
      hasTimeout: timeoutMs >= 0,
      timeoutMs: uint64(max(timeoutMs, 0)),
    )
    var cbs = LogosAsyncCallbacks(
      abiVersion: AsyncCallAbiVersion,
      structSize: csize_t(sizeof(LogosAsyncCallbacks)),
      complete: rawComplete,
      userData: result,
    )
    let p = (if params.len > 0: params else: readParams(ch))
    let r = h.vtable.prepareCall(
      h,
      cstring(bare),
      bytesOf(p),
      csize_t(p.len),
      addr opts,
      addr cbs,
      addr result.call,
    )
    need(r.code == cok(), "prepare_call: " & $int(r.code))

  proc submit(c: ptr RawCall) =
    c.call.vtable.submit(addr c.call)

  proc cancel(c: ptr RawCall) =
    c.call.vtable.cancel(addr c.call)

  proc release(c: ptr RawCall) =
    c.call.vtable.release(addr c.call)

  proc settle(c: ptr RawCall): int =
    waitUntil(
      "a completion",
      proc(): bool =
        c.done.load > 0,
    )
    c.code.load

  proc rawHandler(
      eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    {.cast(gcsafe).}:
      var v = 0'u64
      if not data.isNil:
        let d = MeterChangedEvent.decode(data.toOpenArray(0, int(len) - 1))
        if d.isOk:
          v = d.get.value
      withLock seenLock:
        let i = nSeen.load(moRelaxed)
        if i < MaxSeen:
          seen[i] = v
          seenThread[i] = getThreadId()
        nSeen.store(i + 1, moRelease)
      holding += 1
      while hold.load:
        sleep(1)
      holding -= 1
      case handlerAction.exchange(0)
      of 1:
        discard routeCall(hA, 4) # W8
      of 2:
        hA.vtable.release(hA) # W2
      of 3:
        discard hA.vtable.unsubscribe(hA, ownSub) # allowed (l.1424-1427)
      of 4:
        discard routeCall(hD, 24) # a nested publication
      else:
        discard

  proc rawSubEnd(
      id: LogosSubscriptionId, reason: CErrorCode, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    subEndCode.store(int(reason) + 1)

  proc rawEnd(
      reason: CErrorCode, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    endThread.store(getThreadId())
    let h = cast[ptr LogosRouteHandle](user)
    {.cast(gcsafe).}:
      case endAction.exchange(0)
      of 1:
        discard routeCall(h, 4) # W3
      of 2:
        h.vtable.release(h) # W2, from its terminal callback
      else:
        discard
    endCode.store(int(reason) + 1)
    endCount += 1

  proc rcHandler(
      eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    rcSeenThread.store(getThreadId())
    rcSeen += 1
    holding += 1
    while hold.load:
      sleep(1)
    holding -= 1

  proc rcSubEndHandler(
      id: LogosSubscriptionId, reason: CErrorCode, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    rcSubEnd.store(int(reason) + 1)

  proc subscribe(h: ptr LogosRouteHandle): LogosSubscriptionId =
    let r = h.vtable.subscribe(h, cstring(changed), rawHandler, nil, addr result)
    need(r.code == cok(), "subscribe: " & $int(r.code))

  proc observe(h: ptr LogosRouteHandle): CErrorCode =
    h.vtable.observeEnd(h, rawEnd, h).code

  proc taskRun(t: ptr Task) {.thread.} =
    t.run()
    t.done.store(true)

  proc spawnTask(run: proc() {.nimcall, gcsafe, raises: [].}): ptr Task =
    result = createShared(Task)
    result.run = run
    createThread(result.t, taskRun, result)

  proc join(t: ptr Task) =
    joinThread(t.t)

  proc publishB() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      discard routeCall(hB, 15)

  proc releaseA() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      hA.vtable.release(hA)

  proc unsubscribeA() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      discard hA.vtable.unsubscribe(hA, ownSub)

  proc callA22() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      discard routeCall(hA, 22)

  proc releaseG() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      gCall.release()

  proc destroyGetSelf() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      destroyCode.store(int(rcCall("get_self", @[0xA0'u8])[0]))

  var openPath: string ## the meter's `open` file, for `destroyReleasing`

  proc destroyReleasing() {.gcsafe, raises: [].} =
    ## Inside destroy: the binding answers; the call (let go first when it
    ## waits on the meter's `open` file) completes; then it and the handle go.
    {.cast(gcsafe).}:
      destroyCode.store(int(rcCall("get_self", @[0xA0'u8])[0]))
      if openPath.len > 0:
        try:
          writeFile(openPath, "")
        except IOError:
          failCase("no open file")
      for _ in 0 ..< 10_000:
        if gCall.done.load > 0:
          break
        sleep(1)
      if gCall.done.load == 0:
        failCase("no completion in destroy")
      gCall.release()
      hA.vtable.release(hA)

  proc destroyHandleOnly() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      hA.vtable.release(hA)

  proc heldCalls(n: int) =
    waitUntil(
      $n & " held calls",
      proc(): bool =
        lines(meterDir / "held") >= n,
    )

  proc counted(what: string, a: ptr Atomic[int], n: int) =
    waitUntil(
      what & " reaching " & $n,
      proc(): bool =
        a[].load >= n,
    )

  # The raw cases --------------------------------------------------------------------------

  standinCase "raw init":
    # [plan §2.2] the members the Runtime fills, init on a thread of its own
    let r = raw(order, "init")
    need(rawInput.abiVersion == ModuleInitAbiVersion)
    need(int(rawInput.structSize) == sizeof(LogosModuleInitInput))
    need(
      not rcs[0].isNil and rcs[0].vtable.abiVersion == RuntimeControlVtableAbiVersion
    )
    need(not rawInput.publish.isNil and not rawInput.publishUserData.isNil)
    need(
      $rawInput.stateDir == getEnv(stateVar) / ("init-" & $order & "-r"),
      $rawInput.stateDir,
    )
    need(rawInput.configurationCborLen == 1 and rawInput.configurationCbor[0] == 0xA0)
    need(not rawInput.invocationAccess.current.isNil)
    need(rawInitThread.load != getThreadId())
    r.s.stop()

  standinCase "raw init refused":
    rawRefuse = true
    let r = raw(order, "refused", start = false)
    r.s.startProviders()
    let f = r.s.startConsumer(r.c)
    need(f.isErr and f.error.code == ecModule)
    r.s.stop()

  standinCase "raw threads":
    # [rows 1, 2, 5] a synchronous call's provider runs on the calling thread
    # (its publication's handler shows it); a prepared one's on a call
    # worker, its completion on a lifecycle worker; under `inline` the whole
    # call to a dispatch provider runs inside `submit`
    let r = raw(order, "threads", n = 2)
    let hs = routes(2)
    hA = hs[0]
    ownSub = subscribe(hA)
    let me = getThreadId()
    let (code, value) = routeCall(hs[1], 15)
    need(code == cok() and value == 15)
    need(nSeen.load == 1 and seenThread[0] == me)
    let c = prepare(hs[1], 15)
    c.submit()
    need(c.settle() == 0 and c.value.load == 15)
    need(nSeen.load == 2)
    if order == Order.inline:
      need(seenThread[1] == me and c.thread.load == me)
    else:
      need(seenThread[1] != me, "the provider ran on the submitting thread")
      need(c.thread.load != me and c.thread.load != seenThread[1])
    c.release()
    for h in hs:
      h.vtable.release(h)
    r.s.stop()

  standinCase "raw deferred provider":
    # [row 1] a prepared call to a deferred provider (the confined ledger,
    # `_MODULE_async_api`): its `submit` runs on a call worker
    let s = newStage(order)
    let l = s.provider(ledgerLib(), stateDir = stateDirFor("dprov-" & $order & "-l"))
    let (root, schema) = s.contract(l)
    rawRoot = root
    rawSchema = schema
    discard s.consumer(rawLib())
    s.start()
    let (code, h) = materialize(establish()[0])
    need(code == cok(), $int(code))
    let c = prepare(
      h, 0, bare = "probe", params = encode(LedgerProbeRequest(channel: 22)).get
    )
    c.submit()
    need(c.settle() == 0)
    let n = s.notes
    need(n.entryDeferred and n.entryThread != getThreadId(), $n)
    c.release()
    h.vtable.release(h)
    s.stop()

  standinCase "raw decisions":
    # [rows 2, 3, 4] outcomes known at submit never reach the provider (the
    # meter's channel 20 counts its reads); an unsubmitted release runs no
    # callback; a completion may cancel its own call
    let r = raw(order, "decide")
    let h = routes(1)[0]
    let before = routeCall(h, 20)[1]
    let early = prepare(h, 4)
    early.cancel()
    early.submit()
    need(early.settle() == ord(ecCancelled))
    let zero = prepare(h, 4, timeoutMs = 0)
    zero.submit()
    need(zero.settle() == ord(ecTimeout))
    need(routeCall(h, 20)[1] == before + 1, "a call decided at submit was dispatched")
    let unsent = prepare(h, 4)
    unsent.release()
    sleep(100)
    need(unsent.done.load == 0)
    let selfCancel = prepare(h, 4)
    selfCancel.action.store(2)
    selfCancel.submit()
    need(selfCancel.settle() == 0 and selfCancel.value.load == 40)
    for c in [early, zero, selfCancel]:
      c.release()
    h.vtable.release(h)
    r.s.stop()

  standinCase "raw validation":
    # [row 10] a request checked before provider code runs, with the detail;
    # an unknown method; Runtime Control requests checked first
    let r = raw(order, "valid")
    let h = routes(1)[0]
    let bad = @[0xA1'u8, 0x67, 0x63, 0x68, 0x61, 0x6E, 0x6E, 0x65, 0x6C, 0x61, 0x78]
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    let v = h.vtable.call(h, "read", bytesOf(bad), csize_t(bad.len), addr outp, addr n)
    need(v.code == cerr(ecInvalidParams) and not v.detail.isNil and v.detailLen > 0)
    need(routeCall(h, 0, bare = "write")[0] == cerr(ecMethodNotFound))
    need(rcCall("no_such_method", @[0xA0'u8])[0] == cerr(ecMethodNotFound))
    need(rcCall("establish_route", @[0xA0'u8])[0] == cerr(ecInvalidParams))
    h.vtable.release(h)
    r.s.stop()

  standinCase "raw materialize":
    # [row 8] materialize_route's refusal order: the shape, the schema bytes,
    # ownership, the route's end, and last the roots
    let r = raw(order, "mat", n = 3, start = false)
    discard r.s.consumer(rawLib(), id = "other")
    r.s.start()
    let all = establish()
    need(all.len == 3)
    need(materialize(repeat('r', 300))[0] == cerr(ecInvalidParams))
    need(materialize(all[0], schema = @[0xFF'u8])[0] == cerr(ecInvalidParams))
    need(materialize(all[0], rc = rcs[1])[0] == cerr(ecNotAuthorised))
    need(
      materialize(all[0], rc = rcs[1], root = default(ContractRoot))[0] ==
        cerr(ecNotAuthorised)
    )
    need(
      materialize(all[0], rc = rcs[1], schema = @[0xFF'u8])[0] == cerr(ecInvalidParams)
    )
    r.s.endRoute(all[1], ecNotReady)
    need(materialize(all[1])[0] == cerr(ecNotReady))
    need(
      materialize(all[2], root = default(ContractRoot))[0] == cerr(ecVersionMismatch)
    )
    let (code, h) = materialize(all[2])
    need(code == cok())
    h.vtable.release(h)
    r.s.stop()

  standinCase "raw runtime control":
    # [row 8, row 13 (b)] get_self, report_failure, a subscription on the
    # event worker and its queue of 256 (G178), and the binding invalidated
    # inside destroy
    let r = raw(order, "rc")
    let (code, bytes) =
      rcCall("get_self", encode(LogosNSRuntimeControlGetSelfRequest()).get)
    need(code == cok())
    let self = LogosNSRuntimeControlGetSelfResponse.decode(bytes).get
    need(
      self.consumer.module_instance_id == "consumer-0" and
        self.consumer.runtime_instance_id == "runtime-a",
      $self,
    )
    let report = LogosNSRuntimeControlReportFailureRequest(reason: Opt.some("raw"))
    need(rcCall("report_failure", encode(report).get)[0] == cok())
    let n = r.s.notes
    need(n.reports[0] == 1 and n.lastReports[0] == "raw", $n)
    let rc = rcs[0]
    need(rc.vtable.observeSubscriptionEnd(rc, rcSubEndHandler, nil).code == cok())
    var id: LogosSubscriptionId
    need(
      rc.vtable.subscribe(rc, cstring(inventory), rcHandler, nil, addr id).code == cok()
    )
    let ev = encode(
      LogosNSRuntimeControlInventoryChangedEvent(
        collection: LogosNSRuntimeControlInventoryCollection(
          kind: LogosNSRuntimeControlInventoryCollectionKind.Modules
        )
      )
    ).get
    r.s.publishRc(inventory, ev)
    counted("Runtime Control deliveries", addr rcSeen, 1)
    need(rcSeenThread.load != getThreadId())
    hold.store(true)
    r.s.publishRc(inventory, ev)
    counted("held handlers", addr holding, 1)
    for _ in 0 ..< 257:
      r.s.publishRc(inventory, ev)
    hold.store(false)
    counted("the subscription's end", addr rcSubEnd, ord(ecModule) + 1)
    need(rcSubEnd.load == ord(ecModule) + 1)
    need(rc.vtable.unsubscribe(rc, id).code == cok())
    rawDestroyHook = destroyGetSelf
    r.s.stop()
    need(destroyCode.load == ord(ecNotReady), $destroyCode.load)

  standinCase "raw release waits":
    # [row 11] a route release waits for a handler running on another thread;
    # after it, a publication reaches no handler
    let r = raw(order, "relwait", n = 2)
    let hs = routes(2)
    hA = hs[0]
    hB = hs[1]
    ownSub = subscribe(hA)
    hold.store(true)
    let pub = spawnTask(publishB)
    counted("held handlers", addr holding, 1)
    let rel = spawnTask(releaseA)
    sleep(200)
    need(not rel.done.load, "release returned while a handler ran")
    hold.store(false)
    rel.join()
    pub.join()
    need(holding.load == 0)
    need(routeCall(hB, 15)[0] == cok())
    need(nSeen.load == 1)
    hB.vtable.release(hB)
    r.s.stop()

  standinCase "raw unsubscribe":
    # [row 12] unsubscribe waits for a handler on another thread; from its own
    # handler it does not wait for its own frame
    let r = raw(order, "unsub", n = 2)
    let hs = routes(2)
    hA = hs[0]
    hB = hs[1]
    ownSub = subscribe(hA)
    hold.store(true)
    let pub = spawnTask(publishB)
    counted("held handlers", addr holding, 1)
    let un = spawnTask(unsubscribeA)
    sleep(200)
    need(not un.done.load, "unsubscribe returned while a handler ran")
    hold.store(false)
    un.join()
    pub.join()
    ownSub = subscribe(hA)
    handlerAction.store(3)
    need(routeCall(hB, 15)[0] == cok())
    need(routeCall(hB, 15)[0] == cok())
    need(nSeen.load == 2, $nSeen.load)
    for h in hs:
      h.vtable.release(h)
    r.s.stop()

  standinCase "raw stop":
    # [row 13] the end report NOT_READY before destroy; the binding NOT_READY
    # inside it; a call admitted at the stop completes (its invocation marked
    # cancelled, the meter answers 1), and destroy releases it once it has.
    # Under `inline` the call to the meter is decided inside `submit`, so the
    # stop meets none in flight. Under `endLast` no end report: destroy's
    # release suppresses it (l.1461).
    let r = raw(order, "stop")
    hA = routes(1)[0]
    need(observe(hA) == cok())
    gCall = prepare(hA, (if order == Order.inline: 4'u32 else: 22'u32))
    gCall.submit()
    if order != Order.inline:
      heldCalls(1)
    rawDestroyHook = destroyReleasing
    r.s.stop()
    need(
      endCode.load == (if order == Order.endLast: 0
      else: ord(ecNotReady) + 1),
      $endCode.load,
    )
    need(destroyCode.load == ord(ecNotReady), $destroyCode.load)
    need(gCall.done.load == 1 and gCall.code.load == 0)
    need(gCall.value.load == (if order == Order.inline: 40'u64 else: 1'u64))
    writeFile(meterDir / "open", "")
    sleep(100)
    need(gCall.done.load == 1, "a completion after the stop")

  standinCase "raw stop completion in destroy":
    # [row 13] during destroy the attempt is live: a call admitted at the stop
    # and held on channel 23 (which waits for `open` alone) completes inside
    # destroy once destroy lets it go, its invocation marked cancelled
    let r = raw(order, "stopd")
    hA = routes(1)[0]
    need(observe(hA) == cok())
    gCall = prepare(hA, 23)
    gCall.submit()
    heldCalls(1)
    openPath = meterDir / "open"
    rawDestroyHook = destroyReleasing
    r.s.stop()
    need(endCode.load == ord(ecNotReady) + 1, $endCode.load)
    need(gCall.done.load == 1 and gCall.code.load == 0 and gCall.value.load == 1)
    need(gCall.inDestroy.load, "the completion ran before destroy")

  standinCase "raw gate and nested":
    # [row 5] the gate holder runs the queue in publication order; a nested
    # publication joins the queue behind the delivery already waiting
    let r = raw(order, "gate", n = 4)
    let hs = routes(4)
    hA = hs[0]
    hB = hs[1]
    hC = hs[2]
    hD = hs[3]
    ownSub = subscribe(hA)
    hold.store(true)
    handlerAction.store(4)
    let pub = spawnTask(publishB)
    counted("held handlers", addr holding, 1)
    need(routeCall(hC, 21) == (cok(), 21'u64))
    hold.store(false)
    pub.join()
    need(nSeen.load == 3, $nSeen.load)
    need(
      seen[0] == 150 and seen[1] == 210 and seen[2] == 0x6C636E32'u64,
      $seen[0] & " " & $seen[1] & " " & $seen[2],
    )
    need(seenThread[1] == seenThread[0] and seenThread[2] == seenThread[0])
    need(r.s.handlerRuns(r.c, changed) == 3)
    for h in hs:
      h.vtable.release(h)
    r.s.stop()

  standinCase "raw bound":
    # [row 6] the delivery in the handler and 1024 queued; the next ends the
    # subscription MODULE_ERROR and discards the queue: one handler ran
    let r = raw(order, "bound", n = 3)
    let hs = routes(3)
    hA = hs[0]
    hB = hs[1]
    ownSub = subscribe(hA)
    need(hA.vtable.observeSubscriptionEnd(hA, rawSubEnd, nil).code == cok())
    hold.store(true)
    let pub = spawnTask(publishB)
    counted("held handlers", addr holding, 1)
    for _ in 0 ..< 1025:
      need(routeCall(hs[2], 15)[0] == cok())
    hold.store(false)
    pub.join()
    counted("the subscription's end", addr subEndCode, ord(ecModule) + 1)
    need(subEndCode.load == ord(ecModule) + 1)
    need(nSeen.load == 1 and r.s.handlerRuns(r.c, changed) == 1, $nSeen.load)
    for h in hs:
      h.vtable.release(h)
    r.s.stop()

  standinCase "raw windows":
    # [row 7; plan §5, §6] the observe_end window, an end before the
    # registration, the subscribe window, and calls not yet admitted on ended
    # routes (the admission order)
    let r = raw(order, "windows", n = 4)
    let hs = routes(4)
    withStage:
      r.s.script.endAt = epObserveWindow
      r.s.script.endReason = cerr(ecNotReady)
    need(observe(hs[0]) == cok())
    # The stage's own count: the end report had begun when observe_end
    # returned. (A flag the callback reads would race its thread's
    # registration.)
    need(r.s.notes.endsBegun == 1, "observe_end returned before its end report began")
    counted("end reports", addr endCount, 1)
    need(endCode.load == ord(ecNotReady) + 1, $endCode.load)
    withStage:
      r.s.script.endAt = epBeforeRegistration
      r.s.script.endReason = cerr(ecNotAuthorised)
    need(observe(hs[1]) == cerr(ecNotAuthorised))
    r.s.subscribeWindow(encode(MeterChangedEvent(value: 77)).get)
    discard subscribe(hs[2])
    # The stage's own count: the handler had begun when subscribe returned.
    # (A flag the handler reads would race its thread's registration.)
    need(
      r.s.handlerRuns(r.c, changed) == 1, "subscribe returned before its delivery began"
    )
    counted("deliveries", addr nSeen, 1)
    need(seen[0] == 77, $seen[0])
    let revoked = prepare(hs[1], 4)
    revoked.submit()
    need(revoked.settle() == ord(ecNotAuthorised))
    r.s.endRoute(ids[3], ecNotReady)
    let closed = prepare(hs[3], 4)
    closed.submit()
    need(closed.settle() == ord(ecNotReady))
    for c in [revoked, closed]:
      c.release()
    for h in hs:
      h.vtable.release(h)
    r.s.stop()

  # The witness: one misbehaving raw consumer per finding (§8.1 item 2) -------------------

  standinCase "W1":
    let r = raw(order, "w1")
    let c = prepare(routes(1)[0], 4)
    c.action.store(1)
    c.submit()
    discard c.settle()

  standinCase "W2":
    let r = raw(order, "w2", n = 2)
    let hs = routes(2)
    hA = hs[0]
    ownSub = subscribe(hA)
    handlerAction.store(2)
    discard routeCall(hs[1], 15)

  standinCase "W2 terminal":
    let r = raw(order, "w2t")
    let h = routes(1)[0]
    endAction.store(2)
    need(observe(h) == cok())
    r.s.endRoute(ids[0], ecNotReady)
    sleep(2000)

  standinCase "W3":
    let r = raw(order, "w3")
    let h = routes(1)[0]
    endAction.store(1)
    need(observe(h) == cok())
    r.s.endRoute(ids[0], ecNotReady)
    sleep(2000)

  standinCase "W4 call":
    let r = raw(order, "w4c")
    let c = prepare(routes(1)[0], 4)
    c.release()
    c.release()

  standinCase "W4 handle":
    let r = raw(order, "w4h")
    let h = routes(1)[0]
    h.vtable.release(h)
    h.vtable.release(h)

  standinCase "W5":
    let r = raw(order, "w5")
    gCall = prepare(routes(1)[0], 4)
    gCall.hold.store(true)
    gCall.submit()
    waitUntil(
      "the completion",
      proc(): bool =
        gCall.inside.load,
    )
    discard spawnTask(releaseG)
    sleep(200)
    gCall.cancel()

  standinCase "W6":
    let r = raw(order, "w6")
    hA = routes(1)[0]
    discard prepare(hA, 4) # never released
    rawDestroyHook = destroyHandleOnly
    r.s.stop()

  standinCase "W8":
    let r = raw(order, "w8", n = 2)
    let hs = routes(2)
    hA = hs[0]
    ownSub = subscribe(hA)
    handlerAction.store(1)
    discard routeCall(hs[1], 15)

  standinCase "W9":
    let r = raw(order, "w9")
    hA = routes(1)[0]
    discard spawnTask(callA22)
    heldCalls(1)
    discard routeCall(hA, 4)

  standinCase "W10":
    let r = raw(order, "w10")
    let c = prepare(routes(1)[0], 4)
    c.submit()
    c.submit()

  standinCase "W11":
    let r = raw(order, "w11")
    let h = routes(1)[0]
    let p = readParams(4)
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    need(
      h.vtable.call(h, "read", bytesOf(p), csize_t(p.len), addr outp, addr n).code ==
        cok()
    )
    h.vtable.releaseResponse(h, outp, n)
    h.vtable.releaseResponse(h, outp, n)

  standinCase "W12":
    let r = raw(order, "w12")
    r.s.stop()
    discard rcCall("get_self", @[0xA0'u8])

  # `ledger`, the confined consumer, against the meter (§7.2, §8.1 item 4) ----------------

  type Led = object
    s: ptr Stage
    meter: ProviderId
    ledger: ConsumerId

  var
    ledgerDir: string ## the child's thread only
    gLed: Led

  proc led(order: Order, name: string): Led =
    ## The meter, and `ledger` with its `route.cmd`, both started.
    let s = newStage(order)
    meterDir = stateDirFor(name & "-" & $order & "-m")
    let m = s.provider(meterLib(), stateDir = meterDir)
    let (root, schema) = s.contract(m)
    ledgerDir = stateDirFor(name & "-" & $order & "-l")
    writeFile(ledgerDir / "route.cmd", hex(root) & "\n" & hex(schema) & "\n")
    let l = s.consumer(ledgerLib(), stateDir = ledgerDir)
    s.start()
    Led(s: s, meter: m, ledger: l)

  proc lprobe(l: Led, channel: uint32, value = 0'u64): string =
    let o = l.s.call(
      l.ledger, "probe", encode(LedgerProbeRequest(channel: channel, value: value)).get
    )
    need(
      o.status.isOk,
      "probe " & $channel & ": " & (if o.status.isErr: $o.status.error.code
      else: ""),
    )
    LedgerProbeResponse.decode(o.response).get.note

  proc lwait(l: Led, channel, millis: uint32, value: uint64): string =
    let o = l.s.call(
      l.ledger,
      "wait",
      encode(LedgerWaitRequest(channel: channel, millis: millis, value: value)).get,
    )
    need(
      o.status.isOk,
      "wait " & $channel & ": " & (if o.status.isErr: $o.status.error.code
      else: ""),
    )
    LedgerWaitResponse.decode(o.response).get.note

  proc reported(l: Led, needle: string, boundMs = 10_000): string =
    ## Probe 14's report, once it holds `needle`.
    for _ in 0 ..< boundMs:
      result = l.lprobe(14)
      if needle in result:
        return
      sleep(1)
    failCase("probe 14 never held " & needle & ": " & result)

  proc changedOf(v: uint64): seq[byte] =
    encode(MeterChangedEvent(value: v)).get

  proc holdLedger() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      discard gLed.lprobe(19)

  standinCase "ledger route":
    # 18 opens the route and subscribes; 13, 15 and 17 prepare, submit and
    # release calls; 98 tries an operation on its own handle from its handler,
    # which the kit refuses (the witness sees nothing); 99 unsubscribes its
    # own subscription
    let l = led(order, "lroute")
    need(l.lprobe(18) == "subscribed")
    need(l.s.publish(l.meter, changed, changedOf(5)) == ecOk)
    discard l.reported("seen=5 ")
    need(l.lprobe(13, 4) == "submitted")
    discard l.reported("done=ok:ch4")
    need(l.lprobe(15) == "ok")
    need(l.lprobe(17, 6).endsWith(" ok"))
    need(l.s.publish(l.meter, changed, changedOf(98)) == ecOk)
    discard l.reported("rule=NOT_READY")
    need(l.s.publish(l.meter, changed, changedOf(99)) == ecOk)
    discard l.reported("rule=ok")
    need(l.s.publish(l.meter, changed, changedOf(7)) == ecOk)
    sleep(100)
    discard l.reported("seen=5 ")
    l.s.stop()

  var ledgerWaited: Atomic[int] ## 1: `wait` answered TIMEOUT; 2: it did not

  proc waitLedger() {.gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      ledgerWaited.store(if gLed.lwait(10, 300, 23) == "TIMEOUT": 1 else: 2)

  standinCase "ledger deadline":
    # `wait` 10 with a deadline against the meter's channel 23, from a thread
    # of its own. Under `inline` the meter runs inside `submit`, on the
    # ledger's module thread, until the case lets the channel go once the
    # meter saw the cancel.
    let l = led(order, "ldead")
    gLed = l
    need(l.lprobe(18) == "subscribed")
    let w = spawnTask(waitLedger)
    waitUntil(
      "the meter's cancelled file",
      proc(): bool =
        fileExists(meterDir / "cancelled"),
    )
    writeFile(meterDir / "open", "")
    w.join()
    need(ledgerWaited.load == 1, $ledgerWaited.load)
    l.s.stop()

  standinCase "ledger bound":
    # [G339] the confined kit's own bound: with the module thread held, the
    # publications past it end the subscription MODULE_ERROR after the events
    # already queued, which run (not row 6's discard)
    let l = led(order, "lbound")
    gLed = l
    need(l.lprobe(18) == "subscribed")
    need(l.lprobe(16, 4) == "bound")
    let held = spawnTask(holdLedger)
    waitUntil(
      "the ledger's held file",
      proc(): bool =
        fileExists(ledgerDir / "held"),
    )
    for v in 1'u64 .. 6:
      need(l.s.publish(l.meter, changed, changedOf(v)) == ecOk)
    writeFile(ledgerDir / "open", "")
    held.join()
    let report = l.reported("end=MODULE_ERROR")
    need("seen=1,2,3,4 " in report, report)
    l.s.stop()

  standinCase "ledger close":
    # 20 closes the route through the set; the end it reports is NOT_READY
    let l = led(order, "lclose")
    need(l.lprobe(18) == "subscribed")
    need(l.lprobe(20).startsWith("ok "))
    discard l.reported("route=NOT_READY")
    l.s.stop()

  standinCase "ledger release":
    # 11 unsubscribes, 12 releases the handle 18 opened
    let l = led(order, "lrel")
    need(l.lprobe(18) == "subscribed")
    need(l.lprobe(11) == "ok")
    need(l.lprobe(12) == "ok")
    l.s.stop()

  if caseName().len > 0:
    failCase("no case is named " & caseName())

  # The parent -----------------------------------------------------------------------------

  let
    meterPath = buildKitLibrary("meter_impl.nim", "simeter", exports = "meter_module")
    watchPath = buildKitLibrary("watch_impl.nim", "siwatch", exports = "watch_module")
    ledgerPath =
      buildKitLibrary("ledger_lib.nim", "siledger", exports = "ledger_module")
    stateBase = createTempDir("lcn-si-", "", scratchBase())
    env = {
      meterVar: meterPath,
      watchVar: watchPath,
      ledgerVar: ledgerPath,
      stateVar: stateBase,
    }

  proc every(name: string, orders: set[Order] = {Order.low .. Order.high}): bool =
    ## Case `name` under each order in `orders`: every child passed.
    result = true
    for (o, c) in runOrders(name, orders, env):
      checkpoint(name & " under " & $o & ": " & c.describe)
      if not c.passed:
        result = false

  proc witnessed(name, line: string): bool =
    ## Case `name` under `runtime`: its child failed with the witness's line,
    ## and before its deadline (no hang).
    let (_, c) = runOrders(name, {Order.runtime}, env, deadlineMs = 60_000)[0]
    checkpoint(name & ": " & c.describe)
    c.exited and c.status == FailedStatus and not c.timedOut and
      ("stand-in witness: " & line) in c.output

  suite "logos_sdk/testing/standin: a raw-ABI consumer, no kit, under every order (SDK-2a §8.1 item 1) [IMPL]":
    test "init (plan §2.2): the members the Runtime fills, on a thread of its own":
      check every("raw init")
    test "a refused init is the consumer's failure":
      check every("raw init refused")
    test "threads (rows 1, 2, 5): the provider, its publication's handler, the completion":
      check every("raw threads")
    test "a deferred provider (row 1): its submit on a call worker":
      check every("raw deferred provider")
    test "decisions at submit (rows 2 to 4): early cancel, zero timeout, unsubmitted release, a completion's own cancel":
      check every("raw decisions")
    test "validation (row 10): requests checked first, with the detail; Runtime Control's too":
      check every("raw validation")
    test "materialize_route's refusal order (row 8)":
      check every("raw materialize")
    test "Runtime Control (row 8): get_self, report_failure, its subscriptions and their bound, the binding inside destroy":
      check every("raw runtime control")
    test "a route release waits for a running handler (row 11)":
      check every("raw release waits")
    test "unsubscribe (row 12): waits on other threads, not from its own handler":
      check every("raw unsubscribe")
    test "a consumer's stop (row 13): NOT_READY before destroy and inside it, an admitted call completing, none after; under endLast the end report suppressed":
      check every("raw stop")
    test "a consumer's stop (row 13): a completion inside destroy":
      # Not under `endLast`, where an end report begins only after the
      # admitted calls returned, so before destroy; nor under `inline`, where
      # the call to the meter is decided inside `submit`.
      check every(
        "raw stop completion in destroy",
        {Order.runtime, Order.endFirst, Order.endWithin},
      )
    test "the gate (row 5): the queue on the gate holder, a nested publication behind it":
      check every("raw gate and nested")
    test "the bound (row 6): 1 + 1024, the next ends it MODULE_ERROR, the queue discarded":
      check every("raw bound")
    test "the windows (row 7, plan §5): observe_end, before the registration, subscribe, unadmitted calls":
      check every("raw windows")

  suite "logos_sdk/testing/standin: the witness, one misuse each (SDK-2a §8.1 item 2) [IMPL]":
    test "W1: a call released from its own completion":
      check witnessed("W1", "a prepared call released from its own completion")
    test "W2: a handle released from its own event handler":
      check witnessed("W2", "a route handle released from its own event handler")
    test "W2: a handle released from its own end callback":
      check witnessed(
        "W2 terminal", "a route handle released from its own terminal callback"
      )
    test "W3: an operation from a handle's own end callback":
      check witnessed(
        "W3", "an operation (call) on a route handle from its own end callback"
      )
    test "W4: a call released twice":
      check witnessed("W4 call", "a second release of a prepared call")
    test "W4: a handle released twice":
      check witnessed("W4 handle", "a second release of a route handle")
    test "W5: a cancel while the call's release runs":
      check witnessed("W5", "a prepared call's cancel while its release runs")
    test "W6: a prepared call not released when destroy returned":
      check witnessed(
        "W6", "a prepared call of read not released when _MODULE_destroy returned"
      )
    test "W8: an operation on a handle from its own event handler":
      check witnessed(
        "W8", "an operation (call) on a route handle from its own event handler"
      )
    test "W9: two operations on one handle on two threads":
      check witnessed("W9", "two operations on one route handle overlap on two threads")
    test "W10: a second submit":
      check witnessed("W10", "a second submit of a prepared call")
    test "W11: a response buffer released twice":
      check witnessed("W11", "a response buffer released twice")
    test "W12: the binding used after destroy returned":
      check witnessed(
        "W12", "a Runtime Control operation after _MODULE_destroy returned"
      )

  suite "logos_sdk/testing/standin: ledger, the confined consumer, against the meter, under every order (SDK-2a §8.1 item 4) [IMPL]":
    # Not reachable through ledger's probes (§7.2): the second-route burst,
    # renew_route, and report_failure through prepareRc; `watch` covers them.
    test "18, 13, 15, 17, and events 98 (the kit refuses) and 99 (its own unsubscription)":
      check every("ledger route")
    test "wait 10 with a deadline against channel 23: TIMEOUT":
      check every("ledger deadline")
    test "G339: the confined kit's bound ends the subscription after the events queued":
      check every("ledger bound")
    test "20 closes the route; the end it reports is NOT_READY":
      check every("ledger close")
    test "11 and 12 unsubscribe and release; then the stop":
      check every("ledger release")

  suite "logos_sdk/testing/standin: watch against the meter, by path, under every order (SDK-2a §8.1 item 3) [IMPL]":
    test "reads: a synchronous one, the failures row 10 makes MODULE_ERROR, a prepared one":
      check every("watch reads")
    test "events (row 5): on the publishing thread, from the meter's own thread, refused publications, after an unsubscription none":
      check every("watch events")
    test "a deadline (row 3): TIMEOUT, the invocation cancelled, the late answer dropped":
      check every("watch deadline")
    test "cancel (row 2): CANCELLED first, the provider's answer dropped":
      check every("watch cancel")
    test "release of a submitted call (row 4): CANCELLED, and release waits for the completion":
      # Not under `inline`: there a dispatch provider's call is undecided only
      # while `submit` runs, and a release then is W5's misuse (l.2039).
      check every("watch release", {Order.low .. Order.high} - {Order.inline})
    test "route ends (row 7): revoked, closed, failed, each with a call admitted":
      check every("watch ends")
    test "renew_route, then close_route while a call is admitted (row 7)":
      check every("watch closure")
    test "report_failure through prepareRc reaches the stage with its reason (row 8)":
      check every("watch report")
    test "establish_route and materialize_route outcomes (plan §5)":
      check every("watch establish")
    test "a burst past the queue bound (row 6): the queue discarded, MODULE_ERROR, one handler ran":
      check every("watch burst")
    test "the subscribe window (l.1398)":
      check every("watch subscribe window")
    test "a route end before the end registration":
      check every("watch end before registration")
    test "a route end in the observe_end window (l.1450)":
      check every("watch end in the observe window")
    test "a route end while a call is admitted":
      check every("watch end while admitted")
    test "a route end while a handler runs":
      check every("watch end while a handler runs")
    test "a consumer's stop (row 13): NOT_READY before destroy (none under endLast), the counts after it":
      check every("watch stop")
    test "a provider's stop (row 13): its routes end NOT_READY":
      check every("watch provider stop")

  removeDir(stateBase)
else:
  import unittest2

  suite "logos_sdk/testing/standin: the consumer stand-in (SDK-2a) [IMPL]":
    test "[IMPL] the consumer stand-in is POSIX only":
      skip()
