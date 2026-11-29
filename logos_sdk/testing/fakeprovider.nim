## Provider invocations a test builds, as a Runtime keeps them (INTERFACE
## §2.9.2; DECISIONS G338): fixed slots and C memory, never GC'd memory, so the
## module's threads write the completion here and the test's thread reads it.
## The context's operations count any use after the release; its caller is the
## invocation's own id.
##
## [IMPL; N-5d T1] Installed for module repositories' suites (with
## `logos_sdk/testing/bypath`). The method name, the request and the response
## copy are exactly as long as what they hold, so a library that reads past them
## reads past a C allocation. Every callback counts itself in `inside` while it
## runs, as the Runtime counts admitted entries (`runtime/asynccall.nim`): a
## harness waits for a released invocation's last callback to return before
## `_MODULE_destroy`.

{.push raises: [], gcsafe.}

import std/[atomics, os]
import results
import logos_sdk/abi/[checks, cstatus, types]
import logos_sdk/iface/outcome
import logos_sdk/testing/kitruntime

export atomics

type
  ContextPublish* = proc(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [].}

  FakeInvocation* = object
    inv*: LogosProviderInvocation ## first: the kit's pointer is the fake's
    context*: LogosInvocationContext
    id: array[24, char] ## the caller's module instance, NUL-terminated
    methodName*: ptr UncheckedArray[char] ## C memory: `methodLen` bytes, then NUL
    methodLen*: int
    params*: ptr UncheckedArray[uint8]
      ## C memory: `paramsLen` bytes (at least one allocated)
    paramsLen*: int
    completes*, releases*, lateUses*: Atomic[int]
    inside*: Atomic[int] ## callbacks of this invocation running now
    released*, cancelled*, outOfOrder*: Atomic[bool]
    result*: LogosResult ## as completed: its message and detail are the owner's
    response*: ptr UncheckedArray[uint8]
    responseLen*: int
    owner*: LogosResponseOwner
    messageCopy: array[1200, char]
      ## taken at completion: the ABI bounds a message at `MaxMessageBytes` (512)
    messageLen: int
    responseCopy: ptr UncheckedArray[uint8] ## C memory, taken at completion
    responseCopyLen: int
    completeThread*: uint64
    atCompletion*: int ## what `completionProbe` returned when it completed

var
  fakes*: array[72, FakeInvocation]
  fakePublish*: ContextPublish ## the context's `publish`; nil answers LOGOS_OK
  completionProbe*: proc(): int {.nimcall, gcsafe, raises: [].}
    ## read when an invocation completes, into `atCompletion`
  onComplete*: proc(fi: ptr FakeInvocation) {.nimcall, gcsafe, raises: [].}
    ## [IMPL; SDK-2a] When set, called on the completing thread at the end of
    ## each `complete`, once the record is written and counted, while the
    ## callback still counts in `inside`: a harness that stands in for the
    ## Runtime makes its terminal decision there. Nil by default, and then
    ## nothing changes.

proc here(): uint64 =
  uint64(getThreadId())

proc view(s: cstring): LogosUtf8View =
  LogosUtf8View(data: cast[ptr UncheckedArray[uint8]](s), len: csize_t(s.len))

proc fakeOf(c: ptr LogosInvocationContext): ptr FakeInvocation =
  cast[ptr FakeInvocation](c.state)

proc late(fi: ptr FakeInvocation) =
  if fi.released.load:
    fi.lateUses += 1

proc fiCaller(
    invocation: ptr LogosInvocationContext, outCaller: ptr LogosCallerView
): LogosResult {.
    cdecl, gcsafe, raises: [], lcnNoNimHeap: "atomics and the slot's fields"
.} =
  let fi = fakeOf(invocation)
  fi.inside += 1
  defer:
    fi.inside -= 1
  fi.late()
  outCaller[] = LogosCallerView(
    kind: CallerModule,
    runtimeInstanceId: view(cstring(runtimeId)),
    moduleInstanceId: view(cast[cstring](addr fi.id[0])),
  )
  LogosResult()

proc fiCancelled(
    invocation: ptr LogosInvocationContext
): bool {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "atomics only".} =
  let fi = fakeOf(invocation)
  fi.inside += 1
  defer:
    fi.inside -= 1
  fi.late()
  fi.cancelled.load

proc fiPublish(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter() # it runs the suite's `fakePublish`
  let fi = fakeOf(invocation)
  fi.inside += 1
  defer:
    fi.inside -= 1
  fi.late()
  {.cast(gcsafe).}:
    let p = fakePublish
  if p.isNil:
    LogosResult()
  else:
    p(invocation, eventName, cborData, cborDataLen)

var fiVtable = LogosInvocationContextVtable(
  abiVersion: 1,
  structSize: csize_t(sizeof(LogosInvocationContextVtable)),
  caller: fiCaller,
  isCancelled: fiCancelled,
  publish: fiPublish,
)

proc fiComplete(
    inv: ptr LogosProviderInvocation,
    r: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.cdecl, gcsafe, raises: [].} =
  bindingEnter() # it runs the suite's `completionProbe`
  let fi = cast[ptr FakeInvocation](inv)
  fi.inside += 1
  defer:
    fi.inside -= 1
  fi.late()
  fi.result = r
  fi.response = response
  fi.responseLen = int(len)
  fi.owner = owner
  fi.messageLen = -1
  if r.message != nil:
    var n = 0
    while n < fi.messageCopy.high and r.message[n] != '\0':
      fi.messageCopy[n] = r.message[n]
      inc n
    fi.messageLen = n
  # [T1] Exactly the response's length, so `unchanged` compares all of it.
  let copy = cast[ptr UncheckedArray[uint8]](cMalloc(csize_t(max(int(len), 1))))
  doAssert not copy.isNil, "fakeprovider: no memory for the response copy"
  for i in 0 ..< int(len):
    copy[i] = response[i]
  fi.responseCopy = copy
    # a second completion's copy replaces the first: `completes` says so
  fi.responseCopyLen = int(len)
  fi.completeThread = here()
  {.cast(gcsafe).}:
    let probe = completionProbe
  if not probe.isNil:
    fi.atCompletion = probe()
  fi.completes += 1
  {.cast(gcsafe).}:
    let hook = onComplete
  if not hook.isNil:
    hook(fi)

proc fiRelease(
    inv: ptr LogosProviderInvocation
) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "atomics only".} =
  let fi = cast[ptr FakeInvocation](inv)
  fi.inside += 1
  defer:
    fi.inside -= 1
  if fi.completes.load != 1:
    fi.outOfOrder.store(true)
  fi.releases += 1
  fi.released.store(true)

proc prepareFake*(
    i: int, bare: string, params: openArray[byte], id = "deferred"
): ptr FakeInvocation =
  ## `fakes[i]`, cleared, as an invocation of `bare` with `params` from the
  ## caller `id`. The C memory an earlier invocation of the slot left is freed
  ## first: reuse a slot only once that invocation was released.
  {.cast(gcsafe).}:
    let fi = addr fakes[i]
  for p in [pointer(fi.methodName), pointer(fi.params), pointer(fi.responseCopy)]:
    if not p.isNil:
      cFree(p)
  zeroMem(fi, sizeof(FakeInvocation))
  doAssert id.len < fi.id.len
  for k, c in id:
    fi.id[k] = c
  fi.methodName = cast[ptr UncheckedArray[char]](cMalloc(csize_t(bare.len + 1)))
  fi.params = cast[ptr UncheckedArray[uint8]](cMalloc(csize_t(max(params.len, 1))))
  doAssert not fi.methodName.isNil and not fi.params.isNil, "fakeprovider: no memory"
  fi.methodLen = bare.len
  for k, c in bare:
    fi.methodName[k] = c
  fi.methodName[bare.len] = '\0'
  fi.paramsLen = params.len
  for k, b in params:
    fi.params[k] = b
  fi.messageLen = -1
  fi.context = LogosInvocationContext(vtable: addr fiVtable, state: fi)
  fi.inv = LogosProviderInvocation(
    abiVersion: AsyncProviderAbiVersion,
    structSize: csize_t(sizeof(LogosProviderInvocation)),
    `method`: cast[cstring](fi.methodName),
    paramsCbor: fi.params,
    paramsCborLen: csize_t(params.len),
    context: addr fi.context,
    complete: fiComplete,
    executionRelease: fiRelease,
  )
  fi

proc submit*(
    api: ptr LogosAsyncProviderApi,
    module: ptr LogosModuleContext,
    fi: ptr FakeInvocation,
) =
  api.submit(module, addr fi.inv)

proc cancel*(
    api: ptr LogosAsyncProviderApi,
    module: ptr LogosModuleContext,
    fi: ptr FakeInvocation,
): bool {.discardable.} =
  ## As a Runtime cancels: the context says so first, then the hook (l.2109).
  ## The hook may be null (INTERFACE l.2068): then the flag alone, and false.
  fi.cancelled.store(true)
  if api.requestCancel.isNil:
    return false
  api.requestCancel(module, addr fi.inv)
  true

proc settledIn*(fi: ptr FakeInvocation, ms = 10_000): bool =
  ## Whether `fi` was released within `ms`.
  var waited = 0
  while fi.releases.load == 0 and waited < ms:
    sleep(1)
    inc waited
  fi.releases.load > 0

proc status*(fi: ptr FakeInvocation): AbiCheck =
  ## The completion as the Runtime reads it (l.2087-2091).
  checkOutcome(
    fi.result, completionShape(fi.response, csize_t(fi.responseLen), fi.owner)
  )

proc message*(fi: ptr FakeInvocation): string =
  let st = fi.status
  if st.isErr:
    st.error.message.get("")
  else:
    ""

proc responseOf*(fi: ptr FakeInvocation): seq[byte] =
  for i in 0 ..< fi.responseLen:
    result.add(fi.response[i])

proc unchanged*(fi: ptr FakeInvocation): bool =
  ## The regions the owner governs still hold what the completion held.
  if (fi.messageLen >= 0) != (fi.result.message != nil):
    return false
  for i in 0 ..< max(fi.messageLen, 0):
    if fi.result.message[i] != fi.messageCopy[i]:
      return false
  if fi.responseLen != fi.responseCopyLen or
      (fi.responseLen > 0 and fi.responseCopy.isNil):
    return false
  for i in 0 ..< fi.responseLen:
    if fi.response[i] != fi.responseCopy[i]:
      return false
  true

proc clearFake*(fi: ptr FakeInvocation) =
  ## Clears the completion's owner, on this thread.
  let o = fi.owner
  fi.owner = LogosResponseOwner()
  if not o.release.isNil:
    o.release(o.state)

proc quiet*(fi: ptr FakeInvocation): bool =
  ## Released, and no callback of it still running.
  fi.released.load and fi.inside.load == 0

proc methodOf*(fi: ptr FakeInvocation): string =
  ## The method name it was prepared with.
  if fi.methodName.isNil:
    ""
  else:
    $cast[cstring](fi.methodName)

proc exactlyOnce*(fi: ptr FakeInvocation): bool =
  ## One completion, then one release, and no use after it.
  fi.completes.load == 1 and fi.releases.load == 1 and not fi.outOfOrder.load and
    fi.lateUses.load == 0

proc same*(a, b: AbiCheck): bool =
  ## The same outcome: success, or one code with the same diagnostics.
  if a.isOk or b.isOk:
    return a.isOk == b.isOk
  a.error.code == b.error.code and a.error.message == b.error.message and
    a.error.detail == b.error.detail

{.pop.}
