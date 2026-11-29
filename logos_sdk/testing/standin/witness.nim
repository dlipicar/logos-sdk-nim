## The stand-in's witness (SDK-2a, I181; `stepSDK-2a-plan.md` §4) [IMPL]:
## where it is stricter than the Runtime. Every operation the stage serves
## checks first, under the stage's lock, which callback this thread runs
## (`core.frames`) and what else runs on the handle, and fails the case on a
## misuse before any wait it would deadlock (S15 items 1 and 3).
##
## Allowed, and not flagged: a subscription's own unsubscription from its
## handler (INTERFACE l.1424-1427, l.1937-1938); concurrent operations through
## the Runtime Control binding except its release (l.1911); a prepared call's
## operations beside its handle's (l.2001-2004); `submit` and `cancel`
## overlapping on one call (l.2038), and a `cancel` from its inline
## completion.

{.push raises: [], gcsafe.}

import ./core

type HandleOp* = enum
  hoCall = "call"
  hoReleaseResponse = "release_response"
  hoSubscribe = "subscribe"
  hoUnsubscribe = "unsubscribe"
  hoRelease = "release"
  hoPrepare = "prepare_call"
  hoObserveEnd = "observe_end"
  hoObserveSubscriptionEnd = "observe_subscription_end"

type CallOp* = enum
  coSubmit = "submit"
  coCancel = "cancel"
  coRelease = "release"

proc indexIn[T](base: ptr T, n, size: int, p: pointer): int =
  ## The record `p` names in an array of `n` records at `base`, or -1.
  let a = cast[uint](base)
  let x = cast[uint](p)
  if x < a or x >= a + uint(n * size) or (x - a) mod uint(size) != 0:
    return -1
  int((x - a) div uint(size))

proc handleIndex*(route: ptr LogosRouteHandle): int =
  ## The handle `route` names. A null or foreign one is a finding: no Runtime
  ## gave it (INTERFACE l.3926).
  if route.isNil or route.state.isNil:
    finding("a route operation on a null handle", "l.3926")
  locked:
    result =
      indexIn(addr stage.handles[0], stage.nHandles, sizeof(HandleRec), route.state)
  if result < 0:
    finding("a route operation on a handle the stage never gave", "l.3926")

proc callIndex*(call: ptr LogosAsyncCall): int =
  if call.isNil or call.state.isNil:
    finding("an operation on a null prepared call", "l.2044")
  locked:
    result = indexIn(addr stage.calls[0], stage.nCalls, sizeof(CallRec), call.state)
  if result < 0:
    finding("an operation on a prepared call the stage never gave", "l.2044")

proc consumerIndex*(binding: ptr LogosRuntimeControlBinding): int =
  if binding.isNil or binding.state.isNil:
    finding("a Runtime Control operation on a null binding", "l.3926")
  locked:
    result = indexIn(
      addr stage.consumers[0], stage.nConsumers, sizeof(ConsumerRec), binding.state
    )
  if result < 0:
    finding("a Runtime Control operation on a binding the stage never gave", "l.3926")

proc runningHandlerOn(h: int): int =
  ## Under the lock: a subscription of handle `h` whose handler this thread
  ## runs, or -1.
  for i in 0 ..< min(nFrames, frames.len):
    if frames[i].kind == fkHandler:
      let s = frames[i].id
      if stage.subs[s].handle == h:
        return s
  -1

proc runningBindingHandler(c: int): bool =
  for i in 0 ..< min(nFrames, frames.len):
    if frames[i].kind == fkHandler:
      let s = frames[i].id
      if stage.subs[s].handle < 0 and stage.subs[s].consumer == c:
        return true

proc checkHandle*(h: int, op: HandleOp, selfUnsub: bool) =
  ## Under the lock: W2, W3, W4, W8, W9 and W12 for operation `op` on `h`.
  let r = addr stage.handles[h]
  let me = here()
  if r.released:
    if op == hoRelease:
      finding("a second release of a route handle", "l.3929")
    finding("a use after release of a route handle (" & $op & ")", "l.3926")
  if stage.consumers[r.consumer].destroyed:
    finding(
      "a route handle used after _MODULE_destroy returned (" & $op & ")", "l.1957-1958"
    )
  let ownEnd = inFrame(fkRouteEnd, h) or inFrame(fkSubEnd, h)
  if ownEnd:
    if op == hoRelease:
      finding("a route handle released from its own terminal callback", "l.1485")
    finding(
      "an operation (" & $op & ") on a route handle from its own end callback",
      "l.1468, l.1480",
    )
  let s = runningHandlerOn(h)
  if s >= 0:
    if op == hoRelease:
      finding("a route handle released from its own event handler", "l.1485")
    if not (op == hoUnsubscribe and selfUnsub):
      finding(
        "an operation (" & $op & ") on a route handle from its own event handler",
        "l.1937-1940",
      )
  if r.ops > 0 and r.opThread != me and not selfUnsub:
    finding(
      "two operations on one route handle overlap on two threads (" & $op & ")",
      "l.1935",
    )

proc checkBinding*(c: int, release: bool) =
  ## Under the lock: W2, W3 and W12 for an operation through consumer `c`'s
  ## Runtime Control binding.
  let r = addr stage.consumers[c]
  if r.destroyed:
    finding(
      "a Runtime Control operation after _MODULE_destroy returned",
      "l.1957-1958, l.1962",
    )
  let ownEnd = inFrame(fkSubEnd, -1 - c)
  if release and (ownEnd or runningBindingHandler(c)):
    finding(
      "the Runtime Control binding released from its own event handler or terminal callback",
      "l.1485",
    )
  if ownEnd:
    finding(
      "a Runtime Control operation from the binding's subscription-end callback",
      "l.1480",
    )

proc checkCall*(k: int, op: CallOp) =
  ## Under the lock: W1, W4, W5 and W12 for operation `op` on call `k`.
  let c = addr stage.calls[k]
  if c.released:
    if op == coRelease:
      finding("a second release of a prepared call", "l.2044")
    finding("a use after release of a prepared call (" & $op & ")", "l.2044")
  if stage.consumers[c.consumer].destroyed:
    finding(
      "a prepared call used after _MODULE_destroy returned (" & $op & ")", "l.1957-1958"
    )
  case op
  of coRelease:
    if inFrame(fkCompletion, k):
      finding("a prepared call released from its own completion", "l.2043")
    if c.releasing:
      finding("a second release of a prepared call while the first runs", "l.2044")
    if c.ops > 0:
      finding("a prepared call released while its submit or cancel runs", "l.2039")
  of coSubmit, coCancel:
    if c.releasing:
      finding("a prepared call's " & $op & " while its release runs", "l.2039")

proc checkDestroyed*(c: int) =
  ## [W6] Under the lock, once consumer `c`'s `_MODULE_destroy` returned:
  ## anything it did not release.
  for k in 0 ..< stage.nCalls:
    let x = addr stage.calls[k]
    if x.consumer == c and not x.released:
      finding(
        "a prepared call of " & $x.meth & " not released when _MODULE_destroy returned",
        "l.1959-1962, l.2005",
      )
  for h in 0 ..< stage.nHandles:
    let x = addr stage.handles[h]
    if x.consumer == c and not x.released:
      finding(
        "a route handle not released when _MODULE_destroy returned",
        "l.1959-1962, l.3891",
      )
  for s in 0 ..< stage.nSubs:
    let x = addr stage.subs[s]
    if x.consumer == c and x.handle < 0 and not x.released:
      finding(
        "a Runtime Control subscription to " & $x.event &
          " not unsubscribed when _MODULE_destroy returned",
        "l.1959-1962",
      )
  for b in 0 ..< stage.nBufs:
    let x = addr stage.bufs[b]
    if x.consumer == c and not x.released:
      finding(
        "a response buffer not released when _MODULE_destroy returned",
        "l.1959-1962, l.3891",
      )

proc late*(what: string) {.noreturn.} =
  ## [S15 item 3] A callback that began after its release returned.
  finding("a " & what & " began after its release returned", "l.1484, l.2041")

{.pop.}
