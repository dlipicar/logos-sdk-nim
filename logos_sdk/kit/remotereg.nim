## The registry of one module instance's `connect_remote` bindings [IMPL]
## (INTERFACE §5.2 l.3871-3899; Tier 5 step 5-7a-4, S1). `kit/remote` is the
## API a module uses. This is what the kit runtime keeps in each instance's
## `ModuleServices` (`codegen/kitrt`, `codegen/confinedrt`) and ends when the
## instance ends.
##
## - Each acquired binding is a `Gate`: the Runtime-owned binding the module
##   now owns, the count of its vtable operations that have not returned, and
##   its state (open, closing, released).
## - Each call prepared on a gate is a `PreparedNode` and each handler given
##   to it a `HandlerNode`. Their addresses are stable: they are the
##   trampolines' user data, and the Runtime keeps a prepared call by address.
## - `endRegistry` is the glue's part of IFC-0503 and IFC-0504. It releases
##   every call not yet released, then every binding not yet released, each
##   once, then frees the memory. It runs after the author's `destroyModule`
##   and before `_MODULE_destroy` returns, and before a failed `_MODULE_init`
##   returns that failure. Then nothing of the instance runs, so nothing it
##   frees is reachable.
##
## The C allocator, as for the kit's context: an instance may end on a thread
## other than the one that acquired its bindings, after that thread has exited.

{.push raises: [], gcsafe.}

import std/locks
import logos_sdk_common/abi/types

proc cCalloc(n, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

type
  GateState* = enum
    gsOpen ## operations are admitted
    gsClosing ## `release` has begun: none is admitted, and it waits for the active ones
    gsReleased ## the Runtime's `release` has been called, once

  Gate* = object ## One acquired binding.
    binding*: LogosRuntimeControlBinding
      ## caller-owned; its vtable and state are the Runtime's
    lock*: Lock
    idle*: Cond ## signalled when `active` drops to 0 while closing
    active*: int ## vtable operations on `binding` that have not returned
    state*: GateState
    calls*: ptr PreparedNode
    handlers*: ptr HandlerNode
    next*: ptr Gate

  PreparedNode* = object ## One call prepared on a gate.
    call*: LogosAsyncCall
    gate*: ptr Gate
    complete*: LogosAsyncCompleteFn ## the author's completion
    userData*: pointer
    released*: bool ## under the gate's lock
    next*: ptr PreparedNode

  HandlerNode* = object ## One event or subscription-end handler given to a gate.
    gate*: ptr Gate
    event*: LogosEventHandler
    ended*: LogosSubscriptionEndHandler
    userData*: pointer
    next*: ptr HandlerNode

  Registry* = object
    lock*: Lock
    gates*: ptr Gate

proc newRegistry*(): pointer =
  ## A registry for one instance, or nil when memory ran out.
  let r = cast[ptr Registry](cCalloc(1, csize_t(sizeof(Registry))))
  if r != nil:
    initLock(r.lock)
  r

proc newGate*(): ptr Gate =
  result = cast[ptr Gate](cCalloc(1, csize_t(sizeof(Gate))))
  if result != nil:
    initLock(result.lock)
    initCond(result.idle)

proc freeGate*(g: ptr Gate) =
  ## A gate with no nodes, never registered or already unlinked.
  deinitCond(g.idle)
  deinitLock(g.lock)
  cFree(g)

proc newNode*[T](): ptr T =
  cast[ptr T](cCalloc(1, csize_t(sizeof(T))))

proc freeNode*(p: pointer) =
  cFree(p)

proc register*(r: pointer, g: ptr Gate) =
  let reg = cast[ptr Registry](r)
  acquire(reg.lock)
  g.next = reg.gates
  reg.gates = g
  release(reg.lock)

proc endRegistry*(r: pointer) =
  ## [SPEC INTERFACE l.3891-3892, l.2005; IFC-0503, IFC-0504] Every call and
  ## every binding the instance has not released, released once, then the
  ## memory. Called once, when no operation of the instance runs.
  if r == nil:
    return
  let reg = cast[ptr Registry](r)
  var g = reg.gates
  while g != nil:
    let nextGate = g.next
    var c = g.calls
    while c != nil:
      let nextCall = c.next
      if not c.released and c.call.vtable != nil:
        c.call.vtable.release(addr c.call)
      cFree(c)
      c = nextCall
    if g.state == gsOpen:
      g.state = gsClosing
      g.binding.vtable.release(addr g.binding)
    g.state = gsReleased
    var h = g.handlers
    while h != nil:
      let nextHandler = h.next
      cFree(h)
      h = nextHandler
    freeGate(g)
    g = nextGate
  deinitLock(reg.lock)
  cFree(reg)

{.pop.}
