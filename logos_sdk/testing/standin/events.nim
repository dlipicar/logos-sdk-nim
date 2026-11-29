## The stand-in's events (SDK-2a, I181; `stepSDK-2a-plan.md` §3 rows 5, 6, 8,
## 10 and 12) [IMPL]: subscriptions, the gate and its queue, the bounds,
## publications and subscription-end reports.
##
## - [SPEC INTERFACE l.1402, l.1406-1407, l.1918-1920] A handler runs on the
##   publishing thread, inside `publish`. One thread at a time is in a
##   subscription's handler (the gate). A delivery that finds another thread
##   at the gate is copied into the subscription's queue, and the gate holder
##   runs the queue in publication order before it lets the gate go. A nested
##   publication from inside the handler, for the same subscription, joins the
##   queue behind what waits, and its thread runs the queue from its head
##   until its own delivery has begun (`events.nim` `runNested`).
## - [G176; SPEC INTERFACE l.1408] 1024 queued and 16 MiB of copies, the first
##   queued always taken. The next one deactivates the subscription, discards
##   the queue, so none of it runs, and ends it MODULE_ERROR through the
##   subscription-end report on a lifecycle worker.
## - [G178] A Runtime Control subscription's deliveries go through one event
##   worker, at most 256 waiting; one more ends it MODULE_ERROR.
## - [row 10] A publication is checked against the publisher's surface
##   (INVALID_PARAMS to the publisher), then against each subscriber's
##   contract: a refusal drops it for that route alone.

{.push raises: [], gcsafe.}

import ../../abi/types
import ../fakeprovider
import ./[contracts, core]

# Records ----------------------------------------------------------------------------------

proc newSub*(
    c, h: int, event: cstring, handler: LogosEventHandler, user: pointer
): int =
  ## Under the lock: an active subscription.
  if stage.nSubs >= MaxSubs:
    fault("its subscription table is full")
  result = stage.nSubs
  inc stage.nSubs
  let s = addr stage.subs[result]
  s.used = true
  s.active = true
  s.consumer = c
  s.handle = h
  s.id = LogosSubscriptionId(result + 1)
  s.event = toName(event)
  s.handler = handler
  s.user = user

proc subOf*(c, h: int, id: LogosSubscriptionId): int =
  ## Under the lock: the subscription `id` of handle `h` (or the binding's, for
  ## -1) of consumer `c`, or -1.
  let s = int(id) - 1
  if s < 0 or s >= stage.nSubs:
    return -1
  let r = addr stage.subs[s]
  if r.consumer != c or r.handle != h:
    return -1
  s

proc discardQueue*(s: int) =
  ## Under the lock.
  let r = addr stage.subs[s]
  var d = r.head
  while not d.isNil:
    let next = d.next
    free(d.data)
    deallocShared(d)
    d = next
  r.head = nil
  r.tail = nil
  r.qLen = 0
  r.qBytes = 0

proc deactivate*(s: int) =
  ## Under the lock: no delivery begins any more; what waits is discarded.
  stage.subs[s].active = false
  discardQueue(s)
  changed()

proc scheduleSubEnd*(s: int, code: CErrorCode) =
  ## Under the lock: the subscription ended by the binding (l.1476-1483). Its
  ## report goes to the registration installed now (l.1481), on a worker.
  let r = addr stage.subs[s]
  if r.ended:
    return
  r.ended = true
  deactivate(s)
  let installed =
    if r.handle >= 0:
      not stage.handles[r.handle].subEnd.isNil
    else:
      not stage.consumers[r.consumer].subEnd.isNil
  if installed:
    r.endState = esScheduled
    postLife(Job(kind: jkSubEnd, a: s, code: code))

proc runSubEnd(j: Job) =
  ## A lifecycle worker: one subscription-end report, unless a release took it.
  let s = j.a
  var fn: LogosSubscriptionEndHandler
  var user: pointer
  var frame: int
  var id: LogosSubscriptionId
  locked:
    let r = addr stage.subs[s]
    if r.endState != esScheduled:
      return
    if r.handle >= 0:
      let h = addr stage.handles[r.handle]
      if h.released:
        r.endState = esSuppressed
        return
      fn = h.subEnd
      user = h.subEndUser
      frame = r.handle
    else:
      let c = addr stage.consumers[r.consumer]
      if c.destroyed:
        r.endState = esSuppressed
        return
      fn = c.subEnd
      user = c.subEndUser
      frame = -1 - r.consumer
    r.endState = esRunning
    id = r.id
  push(fkSubEnd, frame)
  fn(id, j.code, user)
  pop()
  locked:
    stage.subs[s].endState = esDone
    changed()

runners[jkSubEnd] = runSubEnd

# The gate ---------------------------------------------------------------------------------

proc invoke(s: int, name: cstring, data: ptr UncheckedArray[uint8], len: int) =
  ## One handler invocation, on this thread, the gate held.
  var fn: LogosEventHandler
  var user: pointer
  locked:
    fn = stage.subs[s].handler
    user = stage.subs[s].user
  push(fkHandler, s)
  fn(name, data, csize_t(len), user)
  pop()

proc enqueue(s: int, name: cstring, data: ptr UncheckedArray[uint8], len: int): int =
  ## Under the lock: a copy behind what waits, its sequence; or -1 when the
  ## bound ended the subscription (row 6).
  let r = addr stage.subs[s]
  let full =
    r.qLen >= stage.limits.eventQueue or
    (r.qLen > 0 and r.qBytes + len > stage.limits.eventQueueBytes)
  if full:
    scheduleSubEnd(s, CErrorCode(ord(ecModule)))
    return -1
  let d = cast[ptr Delivery](allocShared0(sizeof(Delivery)))
  d.seq = r.nextSeq
  inc r.nextSeq
  d.name = toName(name)
  d.data = copyBuf(data, len)
  if r.tail.isNil:
    r.head = d
  else:
    r.tail.next = d
  r.tail = d
  inc r.qLen
  r.qBytes += len
  d.seq

proc popHead(s: int): ptr Delivery =
  ## Under the lock: the next queued delivery, begun, or nil.
  let r = addr stage.subs[s]
  if not r.active or r.head.isNil:
    return nil
  result = r.head
  r.head = result.next
  if r.head.isNil:
    r.tail = nil
  dec r.qLen
  r.qBytes -= result.data.len
  inc r.ran

proc runQueued(d: ptr Delivery, s: int) =
  var n = d.name
  invoke(s, cstr(addr n), ptrOf(d.data), d.data.len)
  var b = d.data
  free(b)
  deallocShared(d)

type BeforeHandler* = proc(s: int) {.nimcall, gcsafe, raises: [].}

var beforeHandler*: BeforeHandler
  ## [plan §5] Set by `route`: a scripted end while a handler runs, and the
  ## `endFirst` wait.

proc deliver*(s: int, name: cstring, data: ptr UncheckedArray[uint8], len: int) =
  ## [row 5] One delivery to subscription `s` on this, the publishing, thread.
  ## Admitted again as it begins.
  let me = here()
  var run, nested: bool
  var mine = -1
  locked:
    let r = addr stage.subs[s]
    if not r.active:
      return
    if r.gate == 0:
      r.gate = me
      inc r.ran
      run = true
    elif r.gate == me:
      mine = enqueue(s, name, data, len)
      nested = mine >= 0
    else:
      discard enqueue(s, name, data, len)
      return
  if run:
    let hook = beforeHandler
    if not hook.isNil:
      hook(s)
    invoke(s, name, data, len)
    while true:
      var d: ptr Delivery
      locked:
        d = popHead(s)
        if d.isNil:
          stage.subs[s].gate = 0
          changed()
      if d.isNil:
        break
      runQueued(d, s)
  elif nested:
    # [events.nim runNested] From the head, until its own delivery has begun.
    while true:
      var d: ptr Delivery
      locked:
        d = popHead(s)
      if d.isNil:
        break
      let own = d.seq == mine
      runQueued(d, s)
      if own:
        break

proc waitHandlers*(s: int) =
  ## Under the lock: until no other thread is in `s`'s handler.
  let me = here()
  while stage.subs[s].gate != 0 and stage.subs[s].gate != me:
    waitStage()

proc unsubscribe*(s: int): LogosResult =
  ## [row 12] Deactivates `s` and waits for its running handlers on other
  ## threads only; from its own handler it does not wait for its own frame.
  ## Neither suppresses nor waits for subscription-end reports (l.1424-1427).
  locked:
    let r = addr stage.subs[s]
    r.released = true
    if r.ended or not r.active:
      return LogosResult() # [l.1482] a later unsubscribe of an ended one is OK
    deactivate(s)
    waitHandlers(s)
  LogosResult()

# Runtime Control deliveries (row 8) -----------------------------------------------------

proc postRcEvent*(s: int, name: string, payload: openArray[byte]) =
  ## Under the lock: one delivery for the event worker, or the end at the bound.
  let r = addr stage.subs[s]
  if not r.active:
    return
  if r.pending >= stage.limits.rcQueue:
    scheduleSubEnd(s, CErrorCode(ord(ecModule)))
    return
  inc r.pending
  let d = cast[ptr Delivery](allocShared0(sizeof(Delivery)))
  d.name = toName(name)
  d.data = copyBuf(payload)
  postRc(Job(kind: jkRcEvent, a: s, b: d))

proc runRcEvent(j: Job) =
  let s = j.a
  let d = cast[ptr Delivery](j.b)
  var run = false
  locked:
    let r = addr stage.subs[s]
    dec r.pending
    if r.active and not stage.consumers[r.consumer].destroyed:
      r.gate = here()
      inc r.ran
      run = true
  if run:
    var n = d.name
    invoke(s, cstr(addr n), ptrOf(d.data), d.data.len)
    locked:
      stage.subs[s].gate = 0
      changed()
  var b = d.data
  free(b)
  deallocShared(d)

runners[jkRcEvent] = runRcEvent

# Publications -----------------------------------------------------------------------------

proc fanOut(
    p: int, onlyHandle: int, name: cstring, data: ptr UncheckedArray[uint8], len: int
) =
  ## Every active subscription to `name` on a live handle to provider `p` (or
  ## on `onlyHandle` alone), each checked against its route's contract.
  var targets: seq[int]
  let event = toName(name)
  locked:
    for s in 0 ..< stage.nSubs:
      let r = addr stage.subs[s]
      if not r.active or r.handle < 0 or not (r.event == event):
        continue
      let h = addr stage.handles[r.handle]
      if h.released or h.endCode != 0 or h.provider != p:
        continue
      if onlyHandle >= 0 and r.handle != onlyHandle:
        continue
      targets.add(s)
  let ename = $name
  let bytes =
    if len == 0:
      @[]
    else:
      @(data.toOpenArray(0, len - 1))
  for s in targets:
    var h: int
    locked:
      h = stage.subs[s].handle
    let v = handleValidator(h)
    if not v.knowsEvent(ename) or v.eventFailure(ename, bytes).isSome:
      locked:
        inc stage.dropped
      say("standin: " & ename & " dropped for handle " & $h & ": outside its contract")
      continue
    deliver(s, name, data, len)

proc stagePublishOp*(
    userData: pointer, eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t
): CErrorCode {.cdecl, gcsafe, raises: [].} =
  ## The init input's `publish` for a provider or a consumer: `userData` is
  ## its record. [SPEC RUNTIME §7.3] The publisher-side result.
  bindingEnter()
  var p = -1
  var c = -1
  locked:
    for i in 0 ..< stage.nProviders:
      if userData == addr stage.providers[i]:
        p = i
    for i in 0 ..< stage.nConsumers:
      if userData == addr stage.consumers[i]:
        c = i
    if p >= 0 and stage.providers[p].destroyed:
      finding("a publication after _MODULE_destroy returned", "l.1957-1958, l.1962")
    if c >= 0 and stage.consumers[c].destroyed:
      finding("a publication after _MODULE_destroy returned", "l.1957-1958, l.1962")
  if p < 0 and c < 0:
    finding("a publication with a user data the stage never gave", "l.3926")
  if eventName.isNil or (data.isNil and len != 0):
    return CErrorCode(ord(ecInvalidParams))
  let name = $eventName
  let bytes =
    if len == 0:
      @[]
    else:
      @(data.toOpenArray(0, int(len) - 1))
  if p >= 0:
    let v = providerValidator(p)
    if not v.knowsEvent(name) or v.eventFailure(name, bytes).isSome:
      return CErrorCode(ord(ecInvalidParams))
    fanOut(p, -1, eventName, data, int(len))
  else:
    let v = consumerValidator(c)
    if not v.isNil and (not v.knowsEvent(name) or v.eventFailure(name, bytes).isSome):
      return CErrorCode(ord(ecInvalidParams))
    locked:
      inc stage.consumers[c].published
  CErrorCode(0)

proc slotOf(fi: ptr FakeInvocation): int =
  {.cast(gcsafe).}:
    let base = cast[uint](addr fakes[0])
  let x = cast[uint](fi)
  int((x - base) div uint(sizeof(FakeInvocation)))

proc stageScopedPublishOp*(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    data: ptr UncheckedArray[uint8],
    len: csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## `fakeprovider`'s context `publish`: a provider's publication in its
  ## invocation's scope reaches that invocation's route alone.
  bindingEnter()
  let slot = slotOf(cast[ptr FakeInvocation](invocation.state))
  var h = -1
  var use: SlotUse
  locked:
    use = stage.slots[slot]
    let k = stage.slotCall[slot]
    if use == suProvider:
      h = (if k <= -2: -2 - k else: stage.calls[k].handle)
  if use != suProvider or h < 0:
    return LogosResult() # the test's own call of a consumer: nobody listens
  if eventName.isNil or (data.isNil and len != 0):
    return status(ecInvalidParams, "a null event or payload")
  var p: int
  locked:
    p = stage.handles[h].provider
  let name = $eventName
  let bytes =
    if len == 0:
      @[]
    else:
      @(data.toOpenArray(0, int(len) - 1))
  let v = providerValidator(p)
  if not v.knowsEvent(name):
    return status(ecInvalidParams, "unknown event " & name)
  let f = v.eventFailure(name, bytes)
  if f.isSome:
    return status(f.get)
  fanOut(p, h, eventName, data, int(len))
  LogosResult()

{.pop.}
