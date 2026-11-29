## The stand-in's terminal decisions and completions (SDK-2a, I181;
## `stepSDK-2a-plan.md` §3 rows 2 to 4) [IMPL], as `runtime/asynccall.nim`
## makes them:
##
## - Under the stage's lock the first terminal decision wins: a result, a
##   local rejection, `cancel`, `release`, the timeout, or the end of the route
##   or the consumer.
## - The completion runs on a lifecycle worker, never inline in `submit` or in
##   a provider's `complete`, unless the order is `inline` and the decision was
##   made inside `submit` on its thread (l.2011). It is suppressed once the
##   consumer's realization has ended.
## - Its response owner frees the stage's copy, so it outlives the call.

{.push raises: [], gcsafe.}

import results
import ../fakeprovider
import ./[core, witness]

type Owned = object ## a completion's copies, freed by its owner's release
  message, detail, response: Buf

proc ownedRelease(state: pointer) {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let o = cast[ptr Owned](state)
  if o.isNil:
    return
  free(o.message)
  free(o.detail)
  free(o.response)
  deallocShared(o)

proc decideLocked*(k: int, r: Result[seq[byte], InvocationFailure]): bool =
  ## Under the lock: call `k`'s terminal outcome, if it has none; true when
  ## this one won. The completion is scheduled.
  let c = addr stage.calls[k]
  if c.phase != cpSubmitted:
    return false
  if r.isOk:
    c.code = CErrorCode(0)
    c.response = copyBuf(r.get)
  else:
    let f = r.error
    c.code = CErrorCode(ord(f.code))
    if f.message.isSome:
      c.message = copyText(clip(f.message.get))
    if f.code == ecInvalidParams and f.detail.isSome and f.detail.get.len > 0 and
        f.detail.get.len <= MaxDetailBytes:
      c.detail = copyBuf(f.detail.get)
  c.phase = cpDecided
  if stage.order == inline and c.submitThread == here():
    c.inlinePending = true
  else:
    postLife(Job(kind: jkComplete, a: k))
  changed()
  true

proc decideLocked*(k: int, f: InvocationFailure): bool =
  decideLocked(k, Result[seq[byte], InvocationFailure].err(f))

proc fakeOf*(slot: int): ptr FakeInvocation =
  {.cast(gcsafe).}:
    addr fakes[slot]

proc markCancelled*(k: int) =
  ## Under the lock: [row 3, row 7] the invocation is told it is cancelled, and
  ## a deferred provider gets one `request_cancel`.
  let c = addr stage.calls[k]
  if c.slot < 0:
    return
  let fi = fakeOf(c.slot)
  if fi.cancelled.load:
    return
  fi.cancelled.store(true)
  if c.handle >= 0:
    let p = stage.handles[c.handle].provider
    let api = stage.providers[p].api
    if not api.isNil and not api.requestCancel.isNil and not fi.released.load:
      postCall(Job(kind: jkCancel, a: k))

proc runCompletion*(k: int) =
  ## [row 2] Call `k`'s one completion callback, unless it was suppressed.
  var fn: LogosAsyncCompleteFn
  var user: pointer
  var res: LogosResult
  var response: ptr UncheckedArray[uint8]
  var len: csize_t
  var owner: LogosResponseOwner
  locked:
    let c = addr stage.calls[k]
    if stage.order == endFirst and c.handle >= 0:
      # [plan §6] What was admitted waits until the end report returned.
      while stage.handles[c.handle].endState in {esScheduled, esRunning} and
          c.phase == cpDecided:
        waitStage()
    if c.phase != cpDecided:
      return
    if stage.consumers[c.consumer].destroyed:
      c.phase = cpSuppressed
      free(c.message)
      free(c.detail)
      free(c.response)
      changed()
      return
    if c.completions > 0:
      fault("a second completion of one call (W7, l.2012)")
    if c.released:
      late("completion")
    c.phase = cpCompleting
    c.completeThread = here()
    inc c.completions
    let o = cast[ptr Owned](allocShared0(sizeof(Owned)))
    o.message = c.message
    o.detail = c.detail
    o.response = c.response
    c.message = Buf()
    c.detail = Buf()
    c.response = Buf()
    res.code = c.code
    if c.code == CErrorCode(0):
      response = o.response.p
      len = csize_t(o.response.len)
    else:
      if not o.message.p.isNil:
        res.message = cast[cstring](o.message.p)
      if not o.detail.p.isNil:
        res.detail = o.detail.p
        res.detailLen = csize_t(o.detail.len)
    owner = LogosResponseOwner(state: o, release: ownedRelease)
    fn = c.complete
    user = c.user
  push(fkCompletion, k)
  fn(user, res, response, len, owner)
  pop()
  locked:
    let c = addr stage.calls[k]
    c.phase = cpCompleted
    c.completeThread = 0
    changed()

proc runComplete(j: Job) =
  runCompletion(j.a)

runners[jkComplete] = runComplete

proc suppressAll*(c: int) =
  ## Under the lock: [row 13] consumer `c`'s realization ended: a completion,
  ## end report or subscription-end report not yet begun never will.
  for k in 0 ..< stage.nCalls:
    let x = addr stage.calls[k]
    if x.consumer == c and x.phase == cpDecided:
      x.phase = cpSuppressed
      free(x.message)
      free(x.detail)
      free(x.response)
  for h in 0 ..< stage.nHandles:
    let x = addr stage.handles[h]
    if x.consumer == c and x.endState == esScheduled:
      x.endState = esSuppressed
  for s in 0 ..< stage.nSubs:
    let x = addr stage.subs[s]
    if x.consumer == c and x.endState == esScheduled:
      x.endState = esSuppressed
  changed()

{.pop.}
