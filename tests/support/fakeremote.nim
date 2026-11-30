## Test support for `test_kit_remote` (Tier 5 step 5-7a-4, S2): a local Runtime
## Control binding whose `connect_remote` hands out fake remote bindings, and
## the fake's record of how the kit used each one.
##
## The fake is the witness of the caller's duties (INTERFACE l.3885-3898). It
## answers what a Runtime would, and counts each misuse it sees instead of
## failing on it:
## - IFC-0501: the output's fields on entry to `connect_remote`;
## - IFC-0503: releases per binding;
## - IFC-0505: a release while a vtable operation of the binding is still in
##   it, or while a response buffer it handed over is not released;
## - IFC-0506: a release on a thread that is inside one of that binding's
##   callbacks, which the fake runs;
## - IFC-0507: an operation after the binding's release.
##
## One fake per process, reset by `resetFake`. Callbacks run inline on the
## thread that triggers them (`submit` in `cmInline`, `deliver`, `endSub`), or
## on a fresh thread after `delayMs` (`cmThread`).

{.push raises: [], gcsafe.}

import std/[atomics, locks, os, typedthreads]
import logos_sdk_common/abi/[cstatus, types]
import logos_sdk_common/base/entry
import logos_sdk_common/iface/outcome

export atomics

const MaxRemotes* = 8

type
  ConnectMode* = enum
    cmOk ## a binding
    cmRefuse ## NOT_AUTHORISED, fields left null
    cmNullState ## LOGOS_OK with a null state: a Runtime fault

  CompleteMode* = enum
    cmInline ## the completion runs inside `submit`, before it returns (l.2011)
    cmThread ## on a fresh thread, after `delayMs`

  FakeRemote* = object ## One remote binding the fake handed out.
    used*: bool
    failed*: Atomic[bool] ## simulates a connection-lost / G575 failed binding
    releases*: Atomic[int]
    inFlight*: Atomic[int] ## vtable operations of this binding not yet returned
    buffersOut*: Atomic[int] ## response buffers handed over, not released
    opsAfterRelease*: Atomic[int]
    releasedInFlight*: Atomic[int]
    releasedWithBuffers*: Atomic[int]
    releasedInOwnCallback*: Atomic[int]
    callsPrepared*: Atomic[int]
    callsReleased*: Atomic[int]
    handler: LogosEventHandler
    handlerUser: pointer
    ended: LogosSubscriptionEndHandler
    endedUser: pointer

  FakeCall = object
    remote: int
    complete: LogosAsyncCompleteFn
    userData: pointer
    released: bool

var
  fakeLock: Lock
  holdCond: Cond
  holding: bool ## a `call` waits while this is set
  connectMode*: ConnectMode
  completeMode*: CompleteMode
  delayMs*: int
  connects*: Atomic[int]
  nullOnEntry*: Atomic[int] ## connects whose two output fields were null on entry
  waitingCalls*: Atomic[int] ## calls inside the fake, held
  remotes*: array[MaxRemotes, FakeRemote]
  nRemotes: Atomic[int]
  calls: array[64, FakeCall]
  nCalls: Atomic[int]
  inCallbackOf {.threadvar.}: int ## 1 + the remote whose callback runs here, else 0

initLock(fakeLock)
initCond(holdCond)

proc resetFake*() =
  {.cast(gcsafe).}:
    zeroMem(addr remotes[0], sizeof(remotes))
    zeroMem(addr calls[0], sizeof(calls))
    nRemotes.store(0)
    nCalls.store(0)
    connects.store(0)
    nullOnEntry.store(0)
    waitingCalls.store(0)
    connectMode = cmOk
    completeMode = cmInline
    delayMs = 0
    holding = false

proc holdCalls*() =
  {.cast(gcsafe).}:
    acquire(fakeLock)
    holding = true
    release(fakeLock)

proc openCalls*() =
  {.cast(gcsafe).}:
    acquire(fakeLock)
    holding = false
    broadcast(holdCond)
    release(fakeLock)

proc remoteOf(b: ptr LogosRuntimeControlBinding): int =
  int(cast[uint](b.state)) - 1

proc rem*(i: int): ptr FakeRemote =
  {.cast(gcsafe).}:
    result = addr remotes[i]

proc failRemote*(i: int) =
  ## Marks remote binding `i` as failed (connection lost / G575 stop deadline).
  rem(i).failed.store(true)

proc callAt(c: int): ptr FakeCall =
  {.cast(gcsafe).}:
    result = addr calls[c]

template guard(i: int) =
  ## [IFC-0507] An operation after release is counted, and refused.
  if rem(i).releases.load() > 0:
    rem(i).opsAfterRelease.atomicInc()
    return status(ecNotReady, "the fake remote binding is released")

# The response buffers ---------------------------------------------------------------------

proc newBuffer(i: int, bytes: openArray[byte]): ptr UncheckedArray[uint8] =
  let n = max(bytes.len, 1)
  result = cast[ptr UncheckedArray[uint8]](allocShared0(n))
  for k in 0 ..< bytes.len:
    result[k] = bytes[k]
  rem(i).buffersOut.atomicInc()

proc ownerRelease(state: pointer) {.lcnCallback.} =
  rem(int(cast[uint](state)) - 1).buffersOut.atomicDec()

# The remote binding's vtable --------------------------------------------------------------

proc remoteCall(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outResponse: ptr ptr UncheckedArray[uint8],
    outResponseLen: ptr csize_t,
): LogosResult {.cdecl.} =
  ## Answers with the request's own bytes. Held while `holdCalls` is in force.
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  if rem(i).failed.load():
    return status(ecTransport, "the fake remote binding has failed")
  rem(i).inFlight.atomicInc()
  {.cast(gcsafe).}:
    acquire(fakeLock)
    if holding:
      waitingCalls.atomicInc()
      while holding:
        wait(holdCond, fakeLock)
      waitingCalls.atomicDec()
    release(fakeLock)
  if rem(i).failed.load():
    rem(i).inFlight.atomicDec()
    return status(ecTransport, "the fake remote binding failed in flight")
  var bytes = newSeq[byte](int(paramsLen))
  for k in 0 ..< int(paramsLen):
    bytes[k] = params[k]
  if bytes.len == 0:
    bytes = @[0xf6'u8] # CBOR null: a response is never empty
  outResponse[] = newBuffer(i, bytes)
  outResponseLen[] = csize_t(bytes.len)
  rem(i).inFlight.atomicDec()
  LogosResult()

proc remoteReleaseResponse(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
) {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  rem(i).buffersOut.atomicDec()
  deallocShared(response)

proc remoteSubscribe(
    binding: ptr LogosRuntimeControlBinding,
    event: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  if rem(i).failed.load():
    return status(ecTransport, "the fake remote binding has failed")
  rem(i).handler = handler
  rem(i).handlerUser = userData
  outId[] = LogosSubscriptionId(i + 1)
  LogosResult()

proc remoteUnsubscribe(
    binding: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  rem(i).handler = nil
  LogosResult()

proc remoteMaterialize(
    binding: ptr LogosRuntimeControlBinding,
    routeId: cstring,
    root: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
    outRoute: ptr LogosRouteHandle,
): LogosResult {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  status(ecNotReady, "the fake serves no routes")

proc remoteConnectRemote(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    root: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
): LogosResult {.cdecl.} =
  ## [SPEC INTERFACE l.3873] Through a remote binding: INVALID_PARAMS.
  bindingEnter()
  status(ecInvalidParams, "connect_remote through a remote binding")

proc remoteRelease(binding: ptr LogosRuntimeControlBinding) {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  let r = rem(i)
  if r.inFlight.load() > 0:
    r.releasedInFlight.atomicInc()
  if r.buffersOut.load() > 0:
    r.releasedWithBuffers.atomicInc()
  {.cast(gcsafe).}:
    if inCallbackOf == i + 1:
      r.releasedInOwnCallback.atomicInc()
  r.releases.atomicInc()

# Prepared calls -----------------------------------------------------------------------------

proc runCompletion(c: int) =
  let fc = callAt(c)
  let buffer = newBuffer(fc.remote, [0xf6'u8])
  let owner =
    LogosResponseOwner(state: cast[pointer](uint(fc.remote + 1)), release: ownerRelease)
  {.cast(gcsafe).}:
    let before = inCallbackOf
    inCallbackOf = fc.remote + 1
  fc.complete(fc.userData, LogosResult(), buffer, 1, owner)
  {.cast(gcsafe).}:
    inCallbackOf = before
  deallocShared(buffer)

var
  completers: array[16, Thread[int]]
  nCompleters: int

proc completer(c: int) {.thread.} =
  {.cast(gcsafe).}:
    sleep(delayMs)
  runCompletion(c)

proc callSubmit(call: ptr LogosAsyncCall) {.cdecl.} =
  bindingEnter()
  let c = int(cast[uint](call.state)) - 1
  {.cast(gcsafe).}:
    if completeMode == cmInline:
      runCompletion(c)
    else:
      try:
        createThread(completers[nCompleters], completer, c)
        inc nCompleters
      except ResourceExhaustedError:
        discard

proc joinCompleters*() =
  ## Waits for every completion `cmThread` started.
  {.cast(gcsafe).}:
    for k in 0 ..< nCompleters:
      joinThread(completers[k])
    nCompleters = 0

proc callCancel(call: ptr LogosAsyncCall) {.cdecl.} =
  bindingEnter()

proc callRelease(call: ptr LogosAsyncCall) {.cdecl.} =
  bindingEnter()
  let fc = callAt(int(cast[uint](call.state)) - 1)
  fc.released = true
  rem(fc.remote).callsReleased.atomicInc()

var callVtable = LogosAsyncCallVtable(
  abiVersion: AsyncCallAbiVersion,
  structSize: csize_t(sizeof(LogosAsyncCallVtable)),
  submit: callSubmit,
  cancel: callCancel,
  release: callRelease,
)

proc remotePrepare(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  if rem(i).failed.load():
    return status(ecTransport, "the fake remote binding has failed")
  rem(i).inFlight.atomicInc()
  let c = nCalls.fetchAdd(1)
  let fc = callAt(c)
  fc.remote = i
  fc.complete = callbacks.complete
  fc.userData = callbacks.userData
  {.cast(gcsafe).}:
    outCall.vtable = addr callVtable
  outCall.state = cast[pointer](uint(c + 1))
  rem(i).callsPrepared.atomicInc()
  rem(i).inFlight.atomicDec()
  LogosResult()

proc remoteObserveEnd(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    userData: pointer,
): LogosResult {.cdecl.} =
  bindingEnter()
  let i = remoteOf(binding)
  guard(i)
  rem(i).ended = handler
  rem(i).endedUser = userData
  LogosResult()

var remoteVtable = LogosRuntimeControlVtable(
  abiVersion: RuntimeControlVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
  call: remoteCall,
  releaseResponse: remoteReleaseResponse,
  subscribe: remoteSubscribe,
  unsubscribe: remoteUnsubscribe,
  materializeRoute: remoteMaterialize,
  connectRemote: remoteConnectRemote,
  release: remoteRelease,
  prepareCall: remotePrepare,
  observeSubscriptionEnd: remoteObserveEnd,
)

# The local binding ------------------------------------------------------------------------

proc localConnectRemote(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    root: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
): LogosResult {.cdecl.} =
  bindingEnter()
  connects.atomicInc()
  if outBinding.vtable == nil and outBinding.state == nil:
    nullOnEntry.atomicInc()
  {.cast(gcsafe).}:
    case connectMode
    of cmRefuse:
      return status(ecNotAuthorised, "not authorised")
    of cmNullState:
      outBinding.vtable = addr remoteVtable
      return LogosResult()
    of cmOk:
      discard
  let i = nRemotes.fetchAdd(1)
  rem(i).used = true
  {.cast(gcsafe).}:
    outBinding.vtable = addr remoteVtable
  outBinding.state = cast[pointer](uint(i + 1))
  LogosResult()

proc localRefused(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outResponse: ptr ptr UncheckedArray[uint8],
    outResponseLen: ptr csize_t,
): LogosResult {.cdecl.} =
  bindingEnter()
  status(ecNotReady, "the fake's local binding serves only connect_remote")

var localVtable* = remoteVtable
localVtable.call = localRefused
localVtable.connectRemote = localConnectRemote
localVtable.release = proc(b: ptr LogosRuntimeControlBinding) {.cdecl.} =
  bindingEnter()

var stateByte: byte
var localBinding* = LogosRuntimeControlBinding(vtable: addr localVtable)
localBinding.state = addr stateByte

# Driving the callbacks ----------------------------------------------------------------------

proc deliver*(i: int, event: cstring) =
  ## Runs the remote binding's event handler on this thread.
  let r = rem(i)
  if r.handler.isNil:
    return
  {.cast(gcsafe).}:
    let before = inCallbackOf
    inCallbackOf = i + 1
  var data = [0xf6'u8]
  r.handler(event, cast[ptr UncheckedArray[uint8]](addr data[0]), 1, r.handlerUser)
  {.cast(gcsafe).}:
    inCallbackOf = before

proc endSub*(i: int) =
  ## Runs the remote binding's subscription-end handler on this thread.
  let r = rem(i)
  if r.ended.isNil:
    return
  {.cast(gcsafe).}:
    let before = inCallbackOf
    inCallbackOf = i + 1
  r.ended(LogosSubscriptionId(i + 1), CErrorCode(5), r.endedUser)
  {.cast(gcsafe).}:
    inCallbackOf = before

proc handedOut*(): int =
  nRemotes.load()

{.pop.}
