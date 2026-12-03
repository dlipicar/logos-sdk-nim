## Routes and Runtime Control subscriptions for module code [IMPL] (DECISIONS
## G339; INTERFACE §2.5, §2.9, §5.2; RUNTIME §9.3).
##
## Module code imports this module; generated code never does. It reaches the
## Runtime Control types through `rcclient`, which a generated `_calls.nim`
## must not import (`tools/lint/layers.toml`, `kit_facade`).
##
## - A `RouteSet` belongs to one module instance and its Runtime Control
##   binding. It holds the route handles and prepared calls the instance gives
##   it, and its Runtime Control subscriptions, and `close` releases all of
##   them: in `_MODULE_destroy` (INTERFACE l.1959-1960), and before
##   `_MODULE_init` returns a failure (l.1607, l.3892). A handle or call the set
##   holds is released through the set, never directly.
## - `openRoute` establishes routes to one contract (`establish_route`, RUNTIME
##   §9.3), then materializes and wraps each returned route
##   (`consumert.wrapRoute`). Each route has its own outcome: a failed
##   materialization or wrap does not release the others. The `request_key` is
##   fresh unless the caller gives one, so a retry after a lost response can
##   replay the result (R l.3072-3080). A replayed route record has no
##   invocation (R l.3080): `renewRoute` it, then `materialize` it.
## - `renewRoute` and `closeRoute` act on a route by its identifier.
## - `prepareRc(set, method, request, <Response>, onDone, …)` prepares one
##   Runtime Control method's asynchronous call, typed as a route's
##   `prepareInvoke` is: the set holds it, and `onDone` runs where a route's
##   completion would (DECISIONS G464). No completion procedure of the
##   module's own reaches the binding.
## - `subscribe(set, eventId, <Event>, onEvent, …)` subscribes to one Runtime
##   Control event (INTERFACE l.3868), typed as a route's events are, with `onEnd` for a
##   subscription the binding ended (l.1476-1483). The binding's
##   `observe_subscription_end` is registered once, before the first one
##   (`consumert.BindingEvents`); a module uses these subscriptions or its own
##   registration, not both, and one `RouteSet` per binding.
##
## **On the module's own binding** the establishment response has no
## continuations and only ready routes (R l.3019-3020); anything else is a
## Runtime fault and fails MODULE_ERROR before any route is materialized.
## `partial` is returned as it is (R l.3047). Continuations through a
## `connect_remote` binding (R l.3031) are not handled here.
##
## **Inside the binding's subscription-end callback** every operation of this
## module through the same binding is refused NOT_READY (l.1480); a plain
## module defers its reaction to another thread.
##
## Operations through one Runtime Control binding may run concurrently
## (l.1911); the set's bookkeeping is locked. A module's own threads must be out of
## the set's operations when `close` begins. A handler or completion cannot keep
## that rule, so `close` provides for it: it waits for what the set holds, for a
## release of one of its items on another thread too, and releases what they add
## meanwhile. From then on every new operation on the set but `adopt` is refused
## NOT_READY. It does not wait for the handlers and completions of what the set does
## not hold: release those items first.

{.push raises: [], gcsafe.}

import std/[atomics, locks, monotimes, sysrand]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/base/ptrset
import ../codegen/consumert
import ./rcclient

export consumert, rcclient

type
  HeldKind = enum
    hkHandle
    hkCall

  Held = object
    next: ptr Held
    releasing: bool
      ## under `lock`: one `release` has it, which unlinks it or gives it back
    kind: HeldKind
    handle: RouteHandle ## `hkHandle`
    call: PreparedCall ## `hkCall`

  RouteSetObj = object
    rc: ptr LogosRuntimeControlBinding
    lock: Lock ## `held`; never held across a binding call
    given: Cond ## with `lock`: a `release` unlinked its item or gave it back
    closing: bool ## under `setsLock`: `close` began
    held: ptr Held
    events: BindingEvents
    dispatch: Dispatcher ## a confined kit's module thread, or none (G339)

  RouteSet* = ptr RouteSetObj ## One module instance's routes; `close` it once.

  OpenedRoute* = object ## One route `openRoute` established.
    record*: LogosNSRuntimeControlRouteRecord
      ## As the Runtime returned it, without its one-time `invocation`.
    handle*: Result[RouteHandle, InvocationFailure]
      ## The wrapped handle, held by the set; or why it could not be made.

  OpenedRoutes* = object
    partial*: bool ## a provider of `all-runtime-visible` was omitted (R l.3047)
    routes*: seq[OpenedRoute]

  Cardinality* = LogosNSRuntimeControlProviderRequirementCardinalityKind

# Helpers ---------------------------------------------------------------------------

func toFailure(f: RcFailure): InvocationFailure =
  failure(f.code, f.message)

var
  setsLock: Lock
  liveSets: RawPtrSet

initLock(setsLock)

proc usable(s: RouteSet, what: static string): Result[void, InvocationFailure] =
  ## Whether an operation on `s` may begin. While `close` runs, NOT_READY without a
  ## misuse line: a handler cannot know of it. Afterwards `s` is gone.
  acquire(setsLock)
  let known = liveSets.contains(s)
  let closing = known and s.closing
  release(setsLock)
  if closing:
    return err(failure(ecNotReady, "the route set is being closed"))
  if not known:
    writeDiagnostic(
      "[logos-sdk] misuse: " & what & " on already-closed or unknown RouteSet"
    )
    return err(failure(ecInvalidParams, "route set already closed"))
  ok()

proc admit(s: RouteSet): Result[void, InvocationFailure] =
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("operation")
  if insideBindingEnd(s.rc):
    return err(
      failure(
        ecNotReady,
        "a Runtime Control operation from the binding's subscription-end callback (INTERFACE l.1480)",
      )
    )
  ok()

var keyCounter: Atomic[int64]

proc freshKey*(): string =
  ## A fresh `request_key` (RUNTIME l.3072): 128 random bits, hex.
  var b: array[16, byte]
  if not urandom(b):
    # [IMPL] Without system randomness: a counter and the time, unique within
    # this process.
    let v = keyCounter.fetchAdd(1) + 1
    let t = getMonoTime().ticks
    for i in 0 ..< 8:
      b[i] = byte((v shr (8 * i)) and 0xff)
      b[8 + i] = byte((t shr (8 * i)) and 0xff)
  const hex = "0123456789abcdef"
  result = "lcn-"
  for x in b:
    result.add hex[int(x shr 4)]
    result.add hex[int(x and 0xf)]

# The set ------------------------------------------------------------------------------

proc newRouteSet*(
    rc: ptr LogosRuntimeControlBinding, dispatcher = Dispatcher()
): Result[RouteSet, InvocationFailure] =
  ## A set over the instance's binding, checked as INTERFACE §5.2 requires.
  ## With a confined kit's `dispatcher`, the handles and subscriptions it
  ## makes run their callbacks on the kit's module thread (G339).
  checkBinding(rc).isOkOr:
    return err(toFailure(error))
  let s = cast[RouteSet](allocShared0(sizeof(RouteSetObj)))
  s.rc = rc
  initLock(s.lock)
  initCond(s.given)
  s.dispatch = dispatcher
  s.events = newBindingEvents(rc, dispatcher)
  acquire(setsLock)
  discard liveSets.insert(s)
  release(setsLock)
  ok(s)

proc newRouteSet*(services: ModuleServices): Result[RouteSet, InvocationFailure] =
  ## The set of the instance `services` belong to: over its Runtime Control
  ## binding, with its dispatcher (a confined kit's module thread, or none).
  newRouteSet(services.runtimeControl, services.dispatcher)

proc binding*(s: RouteSet): ptr LogosRuntimeControlBinding =
  s.rc

proc hold(s: RouteSet, x: Held) =
  let n = cast[ptr Held](allocShared0(sizeof(Held)))
  n[] = x
  acquire(s.lock)
  n.next = s.held
  s.held = n
  release(s.lock)

proc take(
    s: RouteSet, h: RouteHandle, c: PreparedCall
): Result[ptr Held, InvocationFailure] =
  ## The item that holds `h` (or `c`), if any, for one release of it. It stays in
  ## the list meanwhile, where `insideItem` and `close` see it.
  acquire(s.lock)
  var n = s.held
  while n != nil:
    let same =
      case n.kind
      of hkHandle:
        not h.isNil and n.handle == h
      of hkCall:
        not c.isNil and n.call == c
    if same:
      break
    n = n.next
  let busy = n != nil and n.releasing
  if n != nil:
    n.releasing = true
  release(s.lock)
  if busy:
    return err(failure(ecNotReady, "another release of it is in progress"))
  ok(n)

proc give(s: RouteSet, n: ptr Held, released: bool) =
  ## Ends what `take` began. `s` may be gone once its lock is.
  acquire(s.lock)
  n.releasing = false
  if released:
    var at = addr s.held
    while at[] != n:
      at = addr at[].next
    at[] = n.next
  broadcast(s.given)
  release(s.lock)
  if released:
    deallocShared(n)

proc adopted(s: RouteSet, h: RouteHandle): bool =
  ## Whether `s` holds `h` now. A set whose `close` runs takes it too, and
  ## releases it: an operation of a handler may have begun before that.
  acquire(setsLock)
  result = liveSets.contains(s) and adoptHandle(h, cast[pointer](s))
  if result:
    s.hold(Held(kind: hkHandle, handle: h))
  release(setsLock)

proc adopted(s: RouteSet, c: PreparedCall): bool =
  ## The same for a prepared call.
  acquire(setsLock)
  result = liveSets.contains(s) and adoptCall(c, cast[pointer](s))
  if result:
    s.hold(Held(kind: hkCall, call: c))
  release(setsLock)

proc closedMeanwhile(): InvocationFailure =
  failure(ecNotReady, "the route set was closed on another thread meanwhile")

proc adopt*(s: RouteSet, h: RouteHandle) =
  ## The set holds `h` from now on; release it with `s.release(h)`.
  if s.isNil or h.isNil:
    return
  if not s.adopted(h):
    writeDiagnostic(
      "[logos-sdk] misuse: RouteSet.adopt on a closed RouteSet, or of a dead or already-adopted RouteHandle"
    )

proc adopt*(s: RouteSet, c: PreparedCall) =
  ## The set holds `c` from now on; release it with `s.release(c)`.
  if s.isNil or c.isNil:
    return
  if not s.adopted(c):
    writeDiagnostic(
      "[logos-sdk] misuse: RouteSet.adopt on a closed RouteSet, or of a dead or already-adopted PreparedCall"
    )

proc release*(s: RouteSet, h: RouteHandle): Result[void, InvocationFailure] =
  ## Releases a handle the set holds (`consumert.releaseFromSet`). A refused
  ## release leaves it held. NOT_READY while another release of it runs.
  if h.isNil:
    return ok()
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("release")
  let n = ?s.take(h, PreparedCall())
  let r = h.releaseFromSet(cast[pointer](s))
  if n != nil:
    s.give(n, released = r.isOk)
  r

proc release*(s: RouteSet, c: PreparedCall): Result[void, InvocationFailure] =
  ## Releases a prepared call the set holds (`consumert.releaseFromSet`). A
  ## refused release leaves it held. NOT_READY while another release of it runs.
  if c.isNil:
    return ok()
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("release")
  let n = ?s.take(nil, c)
  let r = c.releaseFromSet(cast[pointer](s))
  if n != nil:
    s.give(n, released = r.isOk)
  r

proc insideItem(s: RouteSet): bool =
  ## Whether a callback of something the set holds runs on this thread, or a
  ## `submit` or `cancel` of a call it holds.
  acquire(s.lock)
  var n = s.held
  while n != nil and not result:
    result =
      case n.kind
      of hkHandle:
        insideCallbackOf(n.handle)
      of hkCall:
        insideCallOf(n.call)
    n = n.next
  release(s.lock)

proc drain(s: RouteSet, first: var Result[void, InvocationFailure]) =
  ## Releases the set's items, calls before handles, until it has none: a handler
  ## that still ran may have added one, and a `release` on another thread may give
  ## one back. Each item stays in the list until it is released, as in `release`.
  while true:
    acquire(s.lock)
    var n: ptr Held
    while true:
      var m = s.held
      while m != nil:
        if not m.releasing and (n == nil or (m.kind == hkCall and n.kind != hkCall)):
          n = m
        m = m.next
      if n != nil or s.held == nil:
        break
      wait(s.given, s.lock)
    if n != nil:
      n.releasing = true
    release(s.lock)
    if n == nil:
      return
    let r =
      case n.kind
      of hkCall:
        n.call.releaseFromSet(cast[pointer](s))
      of hkHandle:
        n.handle.releaseFromSet(cast[pointer](s))
    if r.isErr and first.isOk:
      first = r
    s.give(n, released = true)

proc close*(s: RouteSet, initFailed = false): Result[void, InvocationFailure] =
  ## Releases everything the set still holds: prepared calls first (each waits
  ## for a running completion), then route handles (each waits for its
  ## handlers), then the Runtime Control subscriptions (each waits for its
  ## handlers), then what any of those added meanwhile. It waits for a release of
  ## one of its items on another thread too. In `_MODULE_destroy` (l.1959-1960)
  ## and, with `initFailed`, before `_MODULE_init` returns a failure, when the
  ## binding's end registration is kept (l.1954). Every item is released; the
  ## first failure is returned. `s` is not used again.
  ##
  ## Refused NOT_READY where an item could not be released: from a handler or
  ## end callback of a handle the set holds (l.1485), from the completion, a
  ## `submit` or a `cancel` of a call it holds (l.2043, l.2039), and from a handler
  ## or the end callback of its Runtime Control subscriptions. Nothing is released
  ## then, and `s` stays usable: `close` it again from outside. NOT_READY too while
  ## another `close` runs, which this one does not wait for; nothing is left to do
  ## then.
  if s.isNil:
    return ok()
  acquire(setsLock)
  if not liveSets.contains(s):
    release(setsLock)
    writeDiagnostic("[logos-sdk] misuse: double close of RouteSet")
    return err(failure(ecInvalidParams, "route set already closed"))
  if s.closing:
    release(setsLock)
    return err(failure(ecNotReady, "the route set is being closed"))
  if insideBindingEnd(s.rc):
    release(setsLock)
    return err(
      failure(
        ecNotReady,
        "a Runtime Control operation from the binding's subscription-end callback (INTERFACE l.1480)",
      )
    )
  if insideHandlerOf(s.events):
    release(setsLock)
    return err(refusedInHandler())
  if s.insideItem:
    release(setsLock)
    return err(
      failure(
        ecNotReady,
        "closing a route set from a callback of a handle or call it holds (INTERFACE l.1485, l.2043)",
      )
    )
  s.closing = true
  release(setsLock)
  var first = Result[void, InvocationFailure].ok()
  s.drain(first)
  let r = s.events.close(keepRegistration = initFailed)
  if r.isErr and first.isOk:
    first = r
  while true:
    s.drain(first) # what a Runtime Control handler added before it returned
    acquire(setsLock)
    let over = s.held == nil
    if over:
      discard liveSets.remove(s)
    release(setsLock)
    if over:
      break
  deinitCond(s.given)
  deinitLock(s.lock)
  deallocShared(s)
  first

# Opening routes -------------------------------------------------------------------------

proc materialize*(
    s: RouteSet,
    route: string,
    root: ContractRoot,
    schema: openArray[byte],
    onRouteEnd: RouteEndProc = nil,
    user: pointer = nil,
): Result[RouteHandle, InvocationFailure] =
  ## [SPEC INTERFACE §5.2; RUNTIME l.3033-3034] Materializes a ready route as
  ## a handle, wraps it and holds it. `root` is the contract the caller
  ## expects and `schema` its construction input. With no dispatcher,
  ## `onRouteEnd` may run before this returns, and also when it then fails
  ## (INTERFACE l.1450, l.1467).
  ?s.admit()
  if schema.len == 0:
    return err(failure(ecInvalidParams, "an empty schema"))
  var expected = root
  var raw = LogosRouteHandle()
  let r = s.rc.vtable.materializeRoute(
    s.rc,
    cstring(route),
    addr expected,
    cast[ptr UncheckedArray[uint8]](unsafeAddr schema[0]),
    csize_t(schema.len),
    addr raw,
  )
  readStatus(r).isOkOr:
    let f = error
    return err(InvocationFailure(code: f.code, message: f.message, detail: f.detail))
  let h = ?wrapRoute(raw, onRouteEnd, user, s.dispatch)
  if not s.adopted(h):
    discard h.release()
    return err(closedMeanwhile())
  ok(h)

proc openRoute*(
    s: RouteSet,
    root: ContractRoot,
    schema: openArray[byte],
    access = LogosNSRuntimeControlRouteAccess(),
    cardinality = Cardinality.Single,
    provider = Opt.none(LogosNSRuntimeModuleProviderAddress),
    requestKey = "",
    onRouteEnd: RouteEndProc = nil,
    user: pointer = nil,
): Result[OpenedRoutes, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Establishes routes to the contract `root` and
  ## materializes each one (`materialize`). `requestKey` is fresh when empty.
  ## The establishment's own failure fails the whole; after it, each route has
  ## its own outcome in `routes`.
  ?s.admit()
  let req = LogosNSRuntimeControlEstablishRouteRequest(
    request_key:
      if requestKey.len == 0:
        freshKey()
      else:
        requestKey,
    contract: SchemaCommitment(schema_root: @root),
    cardinality: LogosNSRuntimeControlProviderRequirementCardinality(kind: cardinality),
    provider: provider,
    access: access,
  )
  let resp = call(
    s.rc, "establish_route", req, LogosNSRuntimeControlEstablishRouteResponse
  ).valueOr:
    return err(toFailure(error))
  # [SPEC RUNTIME l.3019-3020] The module-facing response.
  if resp.continuations.len > 0:
    return err(
      moduleError(
        "establish_route returned continuations to a module's own binding (RUNTIME l.3020)"
      )
    )
  for rec in resp.routes:
    if rec.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
      return err(
        moduleError(
          "establish_route returned route " & rec.route & " in state " & $rec.state.kind &
            " (RUNTIME l.3020)"
        )
      )
  var opened = OpenedRoutes(partial: resp.partial)
  for rec in resp.routes:
    var o = OpenedRoute(
      record: rec, handle: s.materialize(rec.route, root, schema, onRouteEnd, user)
    )
    o.record.invocation = Opt.none(LogosNSRuntimeControlInvocationDescriptor)
    opened.routes.add o
  ok(opened)

proc renewRoute*(
    s: RouteSet, route: string, requestKey = ""
): Result[LogosNSRuntimeControlRouteRecord, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Renews a route; `requestKey` is fresh when empty. The
  ## record's `invocation` is what a later `materialize` uses.
  ?s.admit()
  let req = LogosNSRuntimeControlRenewRouteRequest(
    request_key:
      if requestKey.len == 0:
        freshKey()
      else:
        requestKey,
    route: route,
  )
  let resp = call(s.rc, "renew_route", req, LogosNSRuntimeControlRenewRouteResponse).valueOr:
    return err(toFailure(error))
  ok(resp.route)

proc closeRoute*(
    s: RouteSet, route: string, reason = Opt.none(string)
): Result[LogosNSRuntimeControlCloseRouteResponse, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Closes a route. Its handle, if the set holds one,
  ## reports the end (`onRouteEnd`, NOT_READY, l.1455) and is still released
  ## through the set.
  ?s.admit()
  let req = LogosNSRuntimeControlCloseRouteRequest(route: route, reason: reason)
  call(s.rc, "close_route", req, LogosNSRuntimeControlCloseRouteResponse).mapErr(
    toFailure
  )

# Runtime Control calls --------------------------------------------------------------------

proc prepareRc*[Req, R](
    s: RouteSet,
    bare: string,
    req: Req,
    T: typedesc[R],
    onDone: CallDone[R],
    user: pointer = nil,
    timeoutMs: uint64 = 0,
    marked = false,
): Result[PreparedCall, InvocationFailure] =
  ## [DECISIONS G339, G464] A Runtime Control method's asynchronous call by its
  ## bare name, such as `get_self` (INTERFACE §2.9.1; RUNTIME §9.3), prepared
  ## through the set's binding (`consumert.prepareRc`): `req` is encoded, and
  ## the completion is decoded as `R` and handed to `onDone`, on the kit's
  ## module thread for a confined kit. A nonzero `timeoutMs` is its deadline.
  ## The set holds the call: `submit` it, and release it with `s.release(c)`
  ## or `close`, never from `onDone` (INTERFACE l.2043).
  mixin encode
  ?s.admit()
  let params = encode(req).valueOr:
    return err(failure(ecInvalidParams, "the request has no encoding: " & error))
  let c = ?prepareRc(s.events, bare, params, T, onDone, user, timeoutMs, marked)
  if not s.adopted(c):
    discard c.release()
    return err(closedMeanwhile())
  ok(c)

# Runtime Control subscriptions ------------------------------------------------------------

proc subscribe*[E](
    s: RouteSet,
    event: string,
    T: typedesc[E],
    onEvent: EventProc[E],
    onEnd: SubscriptionEndProc = nil,
    onInvalid: InvalidEventProc = nil,
    user: pointer = nil,
): Result[Subscription, InvocationFailure] =
  ## A Runtime Control event (INTERFACE l.3868) by its schema event identifier,
  ## such as `logos.runtime_control.module_state_changed_event`, decoded as `E`.
  ## `unsubscribe` it, or `close` the set.
  ?s.admit()
  subscribeTyped(s.events, event, T, onEvent, onEnd, onInvalid, user)
