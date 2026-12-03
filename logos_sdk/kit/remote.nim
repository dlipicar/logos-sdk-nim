## A module's bindings to other Runtimes, for Nim modules [IMPL] (INTERFACE §5.2
## l.3871-3899; RUNTIME l.224-230; Tier 5 step 5-7a-4, S1).
##
## `connectRemote(services, endpoint, root)` acquires, through the instance's
## own binding, a binding to the Runtime Control contract of the Runtime the
## endpoint names. The Runtime authenticates that Runtime and checks its
## Hello against `root` before it answers. The binding acts on that Runtime's
## records under its rules, and grants nothing by itself (l.3880-3882).
##
## The kit keeps the caller's duties of l.3885-3899:
##
## - **IFC-0501.** The output's two fields are null before the call. A failure
##   gives no binding. A success that leaves either field null is MODULE_ERROR
##   and the binding is never used (l.3886-3887).
## - **IFC-0503, IFC-0504.** The kit runtime (`codegen/kitrt`,
##   `codegen/confinedrt`) releases every binding the instance has not
##   released, once. It does so after the author's `destroyModule` and before
##   `_MODULE_destroy` returns, and before a failed `_MODULE_init` returns that
##   failure (`kit/remotereg.endRegistry`). `release` ends one earlier. A second
##   release is refused, NOT_READY, and reaches no Runtime.
## - **IFC-0505.** `release` first refuses new operations, NOT_READY, then waits
##   for every vtable operation on the binding that has not returned:
##   `call`, `prepare_call`, `subscribe`, `unsubscribe`,
##   `observe_subscription_end`, and whatever runs between `beginOp` and
##   `endOp`, `materialize_route` included. It does not wait for completions.
##   A prepared call is not released by binding release (l.2004-2005), and
##   the kit releases the calls still prepared on a remote binding before
##   `_MODULE_destroy` returns (l.2005). No response buffer is outstanding at
##   release: a response is copied and its buffer released inside the call
##   (`rcclient.callBytes`) and inside the completion that reads it
##   (`rcclient.readCompletion`). So release never frees a buffer the module
##   still reads.
## - **IFC-0506.** A release from a callback of that binding is refused,
##   NOT_READY. That covers the completion of a call prepared on it, and an
##   event or subscription-end handler of a subscription on it. The kit's
##   trampolines mark the thread around the native callback's entry, on
##   whichever thread it runs, inline before `submit` returns included
##   (l.2011). A release on another thread while such a callback runs is
##   allowed: the Runtime's release waits for that callback (l.3895).
##   **Invariant:** no native callback of the kit waits on the module thread,
##   or a release there would wait for a callback that waits for it.
## - **IFC-0507.** Once release begins, every operation on the binding is
##   refused, NOT_READY, and reaches no Runtime.
## - **A `RemoteBinding` is made only by `connectRemote`.** It cannot hold the
##   instance's own binding, which is borrowed and never released (l.3899).
##   Nor does it offer `connect_remote`, which a remote binding refuses
##   (l.3873).
## - **A synchronous call a stop leaves running** is failed by the Runtime
##   shortly before the instance's stop deadline (DECISIONS G575). So the wait before
##   `_MODULE_destroy` never depends on a remote Runtime past it.
##
## Operations on one binding may run concurrently, from any thread. A release
## of one prepared call from that call's own completion is refused
## (l.2043).

{.push raises: [], gcsafe.}

import std/locks
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/base/entry
import logos_sdk_common/iface/outcome
import ../codegen/kitrt
import ./[rcclient, remotereg]

export results, rcclient

type
  RemoteBinding* = object
    ## A binding `connectRemote` acquired. Copies share it: a release through
    ## one is seen by all.
    gate: ptr Gate

  RemoteCall* = object ## A call prepared on a remote binding.
    node: ptr PreparedNode

  Frame = object ## One native callback of the kit's running on this thread.
    gate: ptr Gate
    node: pointer ## the call whose completion this is, or nil
    prev: ptr Frame

var frames {.threadvar.}: ptr Frame

func failureOf(f: AbiFailure): RcFailure =
  rcFailure(f.code, if f.message.isSome: f.message.get else: f.reason)

proc inCallbackOf(g: ptr Gate): bool =
  var f = frames
  while f != nil:
    if f.gate == g:
      return true
    f = f.prev

proc inCompletionOf(n: ptr PreparedNode): bool =
  var f = frames
  while f != nil:
    if f.node == n:
      return true
    f = f.prev

template framed(g: ptr Gate, n: pointer, body: untyped) =
  var f = Frame(gate: g, node: n, prev: frames)
  frames = addr f
  body
  frames = f.prev

# The trampolines: the kit's native callbacks around the author's ---------------------------

proc remoteComplete(
    userData: pointer,
    status: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.lcnCallback.} =
  let n = cast[ptr PreparedNode](userData)
  framed(n.gate, n):
    n.complete(n.userData, status, response, len, owner)

proc remoteEvent(
    eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t, userData: pointer
) {.lcnCallback.} =
  let h = cast[ptr HandlerNode](userData)
  framed(h.gate, nil):
    h.event(eventName, data, len, h.userData)

proc remoteEnded(
    id: LogosSubscriptionId, reason: CErrorCode, userData: pointer
) {.lcnCallback.} =
  let h = cast[ptr HandlerNode](userData)
  framed(h.gate, nil):
    h.ended(id, reason, h.userData)

# Acquisition ---------------------------------------------------------------------------------

proc connectRemote*(
    s: ModuleServices, endpoint: openArray[byte], expectedRoot: ContractRoot
): Result[RemoteBinding, RcFailure] =
  ## [SPEC INTERFACE §5.2 l.3871-3887] A binding to the Runtime that
  ## `endpoint` names: one deterministic-CBOR
  ## `logos.runtime_control.runtime_endpoint`. `expectedRoot` is the Runtime
  ## Control schema root its Hello must carry. The Runtime's refusal keeps its
  ## code (l.3878).
  let reg = s.remoteRegistry
  if reg == nil:
    return err(rcFailure(ecModule, "these services were not made by the kit's init"))
  let local = s.runtimeControl
  ?checkBinding(local)
  let g = newGate()
  if g == nil:
    return err(rcFailure(ecModule, "out of memory for a remote binding"))
  # [SPEC l.3885; IFC-0501]
  g.binding.vtable = nil
  g.binding.state = nil
  var root = expectedRoot
  let p =
    if endpoint.len == 0:
      nil
    else:
      cast[ptr UncheckedArray[uint8]](unsafeAddr endpoint[0])
  let r = local.vtable.connectRemote(
    local, p, csize_t(endpoint.len), addr root, addr g.binding
  )
  let st = readStatus(r)
  if st.isErr:
    # [l.3887] A failure leaves no binding. One that left a field set holds
    # nothing the kit may use or release.
    freeGate(g)
    return err(failureOf(st.error))
  if g.binding.vtable == nil or g.binding.state == nil:
    # [l.3886] Success requires both fields: anything else is a fault.
    freeGate(g)
    return err(rcFailure(ecModule, "connect_remote succeeded with a null field"))
  let shaped = checkRuntimeControl(addr g.binding)
  if shaped.isErr:
    # A success-shaped binding that fails the check is still one to release.
    if g.binding.vtable.release != nil:
      g.binding.vtable.release(addr g.binding)
    freeGate(g)
    return err(
      rcFailure(ecModule, "the remote binding fails the check: " & shaped.error.reason)
    )
  register(reg, g)
  ok(RemoteBinding(gate: g))

proc connectRemote*(
    s: ModuleServices,
    endpoint: LogosNSRuntimeControlRuntimeEndpoint,
    expectedRoot: ContractRoot,
): Result[RemoteBinding, RcFailure] =
  ## The endpoint as a typed value, encoded deterministically.
  let bytes = encode(endpoint).valueOr:
    return err(rcFailure(ecInvalidParams, "the endpoint has no encoding: " & error))
  connectRemote(s, bytes, expectedRoot)

# Operations ----------------------------------------------------------------------------------

proc refusedReleased(): RcFailure =
  rcFailure(ecNotReady, "the remote binding is released")

proc beginOp*(rb: RemoteBinding): Result[ptr LogosRuntimeControlBinding, RcFailure] =
  ## [SPEC l.3893; IFC-0505, IFC-0507] One operation on the binding begins:
  ## refused once release has begun. Every `beginOp` that succeeds is paired
  ## with one `endOp`, after the vtable operation returns.
  let g = rb.gate
  if g == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote binding"))
  acquire(g.lock)
  if g.state != gsOpen:
    release(g.lock)
    return err(refusedReleased())
  inc g.active
  release(g.lock)
  ok(addr g.binding)

proc endOp*(rb: RemoteBinding) =
  let g = rb.gate
  acquire(g.lock)
  dec g.active
  if g.active == 0 and g.state == gsClosing:
    broadcast(g.idle)
  release(g.lock)

proc callBytes*(
    rb: RemoteBinding, bare: string, params: openArray[byte]
): Result[seq[byte], RcFailure] =
  ## One synchronous call on the remote binding: the response's bytes, copied
  ## before the buffer is released.
  let b = ?rb.beginOp()
  result = callBytes(b, bare, params)
  rb.endOp()

proc call*[Req, Resp](
    rb: RemoteBinding, bare: string, req: Req, resp: typedesc[Resp]
): Result[Resp, RcFailure] =
  ## One typed synchronous call on the remote binding.
  let b = ?rb.beginOp()
  result = call(b, bare, req, resp)
  rb.endOp()

proc prepareBytes*(
    rb: RemoteBinding,
    bare: string,
    params: openArray[byte],
    complete: Entered[LogosAsyncCompleteFn],
    userData: pointer,
    timeoutMs: uint64 = 0,
): Result[RemoteCall, RcFailure] =
  ## [SPEC INTERFACE §2.9.1] An asynchronous call on the remote binding,
  ## prepared and not yet submitted. Its completion runs inside the kit's
  ## trampoline (IFC-0506).
  let n = newNode[PreparedNode]()
  if n == nil:
    return err(rcFailure(ecModule, "out of memory for a remote call"))
  let b = rb.beginOp().valueOr:
    freeNode(n)
    return err(error)
  n.gate = rb.gate
  n.complete = complete.fn
  n.userData = userData
  let r = prepareBytes(b, bare, params, entered(remoteComplete), n, n.call, timeoutMs)
  if r.isErr:
    rb.endOp()
    freeNode(n)
    return err(r.error)
  acquire(rb.gate.lock)
  n.next = rb.gate.calls
  rb.gate.calls = n
  release(rb.gate.lock)
  rb.endOp()
  ok(RemoteCall(node: n))

proc prepare*[Req](
    rb: RemoteBinding,
    bare: string,
    req: Req,
    complete: Entered[LogosAsyncCompleteFn],
    userData: pointer,
    timeoutMs: uint64 = 0,
): Result[RemoteCall, RcFailure] =
  ## A typed request, prepared asynchronously on the remote binding.
  let params = encode(req).valueOr:
    return err(rcFailure(ecInvalidParams, "the request has no encoding: " & error))
  prepareBytes(rb, bare, params, complete, userData, timeoutMs)

proc submit*(c: RemoteCall) =
  ## Its completion may run before this returns, on this thread (l.2011).
  c.node.call.vtable.submit(addr c.node.call)

proc cancel*(c: RemoteCall) =
  c.node.call.vtable.cancel(addr c.node.call)

proc release*(c: RemoteCall): Result[void, RcFailure] =
  ## [SPEC INTERFACE l.2038-2046] Ends the call, once: refused from its own
  ## completion (l.2043), and after a first release.
  let n = c.node
  if n == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote call"))
  if inCompletionOf(n):
    return err(rcFailure(ecNotReady, "a call released from its own completion"))
  acquire(n.gate.lock)
  let first = not n.released
  n.released = true
  release(n.gate.lock)
  if not first:
    return err(rcFailure(ecNotReady, "the remote call is released"))
  n.call.vtable.release(addr n.call)
  ok()

proc subscribe*(
    rb: RemoteBinding,
    event: string,
    handler: Entered[LogosEventHandler],
    userData: pointer,
): Result[LogosSubscriptionId, RcFailure] =
  ## [SPEC INTERFACE l.3868] A Runtime Control event of the remote Runtime.
  ## The handler runs inside the kit's trampoline (IFC-0506).
  let h = newNode[HandlerNode]()
  if h == nil:
    return err(rcFailure(ecModule, "out of memory for a remote handler"))
  let b = rb.beginOp().valueOr:
    freeNode(h)
    return err(error)
  h.gate = rb.gate
  h.event = handler.fn
  h.userData = userData
  # Linked before the call: a delivery may run before `subscribe` returns.
  acquire(rb.gate.lock)
  h.next = rb.gate.handlers
  rb.gate.handlers = h
  release(rb.gate.lock)
  result = subscribe(b, event, entered(remoteEvent), h)
  rb.endOp()

proc unsubscribe*(rb: RemoteBinding, id: LogosSubscriptionId): Result[void, RcFailure] =
  let b = ?rb.beginOp()
  result = unsubscribe(b, id)
  rb.endOp()

proc observeSubscriptionEnd*(
    rb: RemoteBinding, handler: Entered[LogosSubscriptionEndHandler], userData: pointer
): Result[void, RcFailure] =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one subscription-end
  ## registration, run inside the kit's trampoline (IFC-0506).
  let h = newNode[HandlerNode]()
  if h == nil:
    return err(rcFailure(ecModule, "out of memory for a remote handler"))
  let b = rb.beginOp().valueOr:
    freeNode(h)
    return err(error)
  h.gate = rb.gate
  h.ended = handler.fn
  h.userData = userData
  acquire(rb.gate.lock)
  h.next = rb.gate.handlers
  rb.gate.handlers = h
  release(rb.gate.lock)
  let r = b.vtable.observeSubscriptionEnd(b, remoteEnded, h)
  rb.endOp()
  readStatus(r).mapErr(failureOf)

# Release -------------------------------------------------------------------------------------

proc release*(rb: RemoteBinding): Result[void, RcFailure] =
  ## [SPEC INTERFACE l.3891-3898; IFC-0503, IFC-0505 to IFC-0507] Ends the
  ## binding, once: new operations are refused from now on, the ones running
  ## are waited for, then the Runtime's `release` runs. Refused from a
  ## callback of this binding, and after a first release. The binding's
  ## provider sessions, route handles and logical routes stay (l.3897).
  let g = rb.gate
  if g == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote binding"))
  if inCallbackOf(g):
    return err(rcFailure(ecNotReady, "a release from a callback of this binding"))
  acquire(g.lock)
  if g.state != gsOpen:
    release(g.lock)
    return err(refusedReleased())
  g.state = gsClosing
  while g.active > 0:
    wait(g.idle, g.lock)
  release(g.lock)
  g.binding.vtable.release(addr g.binding)
  acquire(g.lock)
  g.state = gsReleased
  release(g.lock)
  ok()

proc isReleased*(rb: RemoteBinding): bool =
  ## Whether release has begun.
  let g = rb.gate
  if g == nil:
    return true
  acquire(g.lock)
  result = g.state != gsOpen
  release(g.lock)

{.pop.}
