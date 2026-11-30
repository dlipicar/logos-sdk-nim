## The kit's `connect_remote` wrapper, `logos_sdk/kit/remote` (Tier 5 step
## 5-7a-4, S2): the caller's duties of INTERFACE l.3885-3899, kept for a Nim
## module, against a fake Runtime (`support/fakeremote`). The fake answers as a
## Runtime would and counts each misuse it sees.
##
## The instance is made and ended by the kit runtime's own `kitInit` and
## `kitDestroy`, so the glue that releases what the author left is the one a
## generated kit runs.

import std/[atomics, os, typedthreads]
import unittest2
import logos_sdk/kit/remote
import logos_sdk/codegen/kitrt
import logos_sdk_common/testing/kitruntime
import ./support/fakeremote

const Root = default(ContractRoot)
let endpoint = @[0xa0'u8] # the fake reads no endpoint

type CreateMode = enum
  cmConnectNone ## the instance acquires nothing at init
  cmConnectThenFail ## it acquires one binding, then its init fails

var
  services: ModuleServices
  createMode: CreateMode
  disposed: Atomic[int]

proc create(init: ModuleInit): Result[pointer, InvocationFailure] {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    services = init.services
    if createMode == cmConnectThenFail:
      discard connectRemote(init.services, endpoint, Root)
      return err(moduleError("the author's init fails after a connect"))
  ok(cast[pointer](1))

proc dispose(instance: pointer) {.nimcall, gcsafe.} =
  disposed.atomicInc()

proc start(mode = cmConnectNone): (ptr LogosModuleContext, LogosResult) =
  resetFake()
  disposed.store(0)
  createMode = mode
  var inp = kitruntime.input()
  inp.runtimeControl = addr localBinding
  var ctx: ptr LogosModuleContext
  let r = kitInit(addr inp, addr ctx, false, create)
  (ctx, r)

proc started(): ptr LogosModuleContext =
  let (ctx, r) = start()
  doAssert int(r.code) == 0 and ctx != nil
  ctx

# Callbacks the cases give the binding -----------------------------------------------------

var
  current: RemoteBinding
  currentCall: RemoteCall
  insideRelease: Atomic[int] ## the code a release inside a callback got, + 1
  insideCallRelease: Atomic[int]
  inCallback: Atomic[bool]
  releaseDone: Atomic[bool]

proc releaseInside() =
  {.cast(gcsafe).}:
    let r = release(current)
  insideRelease.store(
    if r.isOk:
      1
    else:
      ord(r.error.code) + 1
  )

proc completeAndRelease(
    userData: pointer,
    status: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.lcnCallback.} =
  var (_, copy) = readCompletion(status, response, len, owner)
  copy.free()
  releaseInside()
  {.cast(gcsafe).}:
    let r = release(currentCall)
  insideCallRelease.store(
    if r.isOk:
      1
    else:
      ord(r.error.code) + 1
  )

proc completeAndWait(
    userData: pointer,
    status: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.lcnCallback.} =
  var (_, copy) = readCompletion(status, response, len, owner)
  copy.free()
  inCallback.store(true)
  for _ in 0 ..< 400:
    if releaseDone.load():
      break
    sleep(5)

proc onEvent(
    eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t, userData: pointer
) {.lcnCallback.} =
  releaseInside()

proc onEnded(
    id: LogosSubscriptionId, reason: CErrorCode, userData: pointer
) {.lcnCallback.} =
  releaseInside()

proc heldCall(rb: RemoteBinding) {.thread.} =
  {.cast(gcsafe).}:
    doAssert rb.callBytes("get_self", [0xa0'u8]).isOk

proc releaser(rb: RemoteBinding) {.thread.} =
  {.cast(gcsafe).}:
    doAssert release(rb).isOk

proc waitFor(cond: proc(): bool {.gcsafe, raises: [].}): bool =
  for _ in 0 ..< 400:
    if cond():
      return true
    sleep(5)

suite "kit/remote: the caller's duties of connect_remote (INTERFACE l.3885-3899)":
  test "[IFC-0501] the output's two fields are null when connect_remote is called":
    let ctx = started()
    let rb = connectRemote(services, endpoint, Root)
    check rb.isOk
    check connects.load() == 1
    check nullOnEntry.load() == 1
    kitDestroy(ctx, dispose)

  test "[IFC-0503] each binding is released once: by its release, or by the kit before destroy returns":
    let ctx = started()
    let a = connectRemote(services, endpoint, Root).get
    discard connectRemote(services, endpoint, Root).get
    check release(a).isOk
    let again = release(a)
    check again.isErr and again.error.code == ecNotReady
    check rem(0).releases.load() == 1
    check rem(1).releases.load() == 0
    kitDestroy(ctx, dispose)
    check disposed.load() == 1
    check rem(0).releases.load() == 1
    check rem(1).releases.load() == 1

  test "[IFC-0503] a failed binding (TRANSPORT_ERROR / G575) is still released once":
    let ctx = started()
    let a = connectRemote(services, endpoint, Root).get
    let b = connectRemote(services, endpoint, Root).get
    failRemote(0)
    failRemote(1)
    let ra = a.callBytes("get_self", [0xa0'u8])
    check ra.isErr and ra.error.code == ecTransport
    let rb = b.callBytes("get_self", [0xa0'u8])
    check rb.isErr and rb.error.code == ecTransport
    # Explicit release of a failed binding succeeds once; second is refused.
    check release(a).isOk
    check release(a).isErr
    check rem(0).releases.load() == 1
    # Unreleased failed binding is released once by the kit on destroy.
    check rem(1).releases.load() == 0
    kitDestroy(ctx, dispose)
    check rem(0).releases.load() == 1
    check rem(1).releases.load() == 1
    check rem(0).opsAfterRelease.load() == 0
    check rem(1).opsAfterRelease.load() == 0

  test "[IFC-0504] a failed init releases what it acquired before the failure returns":
    let (ctx, r) = start(cmConnectThenFail)
    check int(r.code) != 0
    check ctx == nil
    check handedOut() == 1
    check rem(0).releases.load() == 1

  test "[IMPL] a refusal keeps its code; a success with a null field is MODULE_ERROR, never used":
    let ctx = started()
    connectMode = cmRefuse
    let refused = connectRemote(services, endpoint, Root)
    check refused.isErr and refused.error.code == ecNotAuthorised
    connectMode = cmNullState
    let faulty = connectRemote(services, endpoint, Root)
    check faulty.isErr and faulty.error.code == ecModule
    check handedOut() == 0
    kitDestroy(ctx, dispose)

  test "[IFC-0505] release refuses new operations, waits for the running one, and leaves no buffer out":
    let ctx = started()
    let rb = connectRemote(services, endpoint, Root).get
    holdCalls()
    var a, r: Thread[RemoteBinding]
    createThread(a, heldCall, rb)
    check waitFor(
      proc(): bool =
        waitingCalls.load() == 1
    )
    createThread(r, releaser, rb)
    check waitFor(
      proc(): bool =
        {.cast(gcsafe).}:
          rb.isReleased
    )
    # Closing: a new operation is refused here, and the release still waits.
    let late = rb.callBytes("get_self", [0xa0'u8])
    check late.isErr and late.error.code == ecNotReady
    sleep(50)
    check rem(0).releases.load() == 0
    openCalls()
    joinThread(a)
    joinThread(r)
    check rem(0).releases.load() == 1
    check rem(0).releasedInFlight.load() == 0
    check rem(0).releasedWithBuffers.load() == 0
    check rem(0).buffersOut.load() == 0
    check rem(0).opsAfterRelease.load() == 0
    kitDestroy(ctx, dispose)

  test "[IFC-0505] a prepared call is not waited for, and the kit releases it before destroy returns":
    let ctx = started()
    let rb = connectRemote(services, endpoint, Root).get
    discard rb.prepareBytes("get_self", [0xa0'u8], entered(completeAndWait), nil).get
    check release(rb).isOk
    check rem(0).callsPrepared.load() == 1
    check rem(0).callsReleased.load() == 0
    kitDestroy(ctx, dispose)
    check rem(0).callsReleased.load() == 1

  test "[IFC-0506] a completion that runs inline before submit returns cannot release its binding or its call":
    let ctx = started()
    completeMode = cmInline
    current = connectRemote(services, endpoint, Root).get
    currentCall =
      current.prepareBytes("get_self", [0xa0'u8], entered(completeAndRelease), nil).get
    insideRelease.store(0)
    insideCallRelease.store(0)
    currentCall.submit()
    check insideRelease.load() == ord(ecNotReady) + 1
    check insideCallRelease.load() == ord(ecNotReady) + 1
    check rem(0).releases.load() == 0
    check rem(0).buffersOut.load() == 0
    # Outside the callback, both releases are allowed.
    check release(currentCall).isOk
    check release(current).isOk
    check rem(0).releases.load() == 1
    check rem(0).releasedInOwnCallback.load() == 0
    kitDestroy(ctx, dispose)

  test "[IFC-0506] an event handler and a subscription-end handler cannot release their binding":
    let ctx = started()
    current = connectRemote(services, endpoint, Root).get
    check current.subscribe("logos.runtime_control.e_event", entered(onEvent), nil).isOk
    check current.observeSubscriptionEnd(entered(onEnded), nil).isOk
    insideRelease.store(0)
    deliver(0, "logos.runtime_control.e_event")
    check insideRelease.load() == ord(ecNotReady) + 1
    insideRelease.store(0)
    endSub(0)
    check insideRelease.load() == ord(ecNotReady) + 1
    check rem(0).releases.load() == 0
    check release(current).isOk
    check rem(0).releasedInOwnCallback.load() == 0
    kitDestroy(ctx, dispose)

  test "[IFC-0506] a release on another thread while a callback of the binding runs is allowed":
    let ctx = started()
    completeMode = cmThread
    inCallback.store(false)
    releaseDone.store(false)
    let rb = connectRemote(services, endpoint, Root).get
    let c = rb.prepareBytes("get_self", [0xa0'u8], entered(completeAndWait), nil).get
    c.submit()
    check waitFor(
      proc(): bool =
        inCallback.load()
    )
    check release(rb).isOk
    releaseDone.store(true)
    joinCompleters()
    check rem(0).releases.load() == 1
    check rem(0).releasedInOwnCallback.load() == 0
    check release(c).isOk
    kitDestroy(ctx, dispose)

  test "[IFC-0507] once release has begun, every operation is refused and reaches no Runtime":
    let ctx = started()
    let rb = connectRemote(services, endpoint, Root).get
    check release(rb).isOk
    check rb.callBytes("get_self", [0xa0'u8]).error.code == ecNotReady
    check rb.prepareBytes("get_self", [0xa0'u8], entered(completeAndWait), nil).error.code ==
      ecNotReady
    check rb.subscribe("logos.runtime_control.e_event", entered(onEvent), nil).error.code ==
      ecNotReady
    check rb.unsubscribe(1).error.code == ecNotReady
    check rb.observeSubscriptionEnd(entered(onEnded), nil).error.code == ecNotReady
    check rb.beginOp().error.code == ecNotReady
    check rem(0).opsAfterRelease.load() == 0
    check rem(0).releases.load() == 1
    kitDestroy(ctx, dispose)

  test "[IMPL] a RemoteBinding is made only by connectRemote, and offers no connect_remote":
    check not compiles(RemoteBinding(gate: nil))
    let ctx = started()
    let rb = connectRemote(services, endpoint, Root).get
    check not compiles(connectRemote(rb, endpoint, Root))
    kitDestroy(ctx, dispose)
