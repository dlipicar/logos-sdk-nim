## Thread-confined Nim kit fixture implementing `conform_probe_module`
## (SDK-2b; stepSDK-plan §6.2; DECISIONS G130, G337, G338, G339).
##
## Exposes the Nim-applicable probes (`gate`, `publish`, `counts`, `fatal`) over
## the C ABI so `lcn-conform` proves the confined kit by path, including G337's
## 64-event and 1 MiB byte bounds, G437 destroy draining, G338 outstanding
## invocations, and the Nim kit child-abort fatal path.

{.used.}
import std/[tables]
import ../generated/conform_probe_module_kit

type ConformProbe* = ref object
  services*: ModuleServices
  gates: Table[uint32, seq[Future[void]]]
  outstanding: uint64

proc threadNumber(): uint64 =
  uint64(getThreadId())

proc initModule(
    _: type ConformProbe, init: ModuleInit
): Result[ConformProbe, InvocationFailure] =
  ok(ConformProbe(services: init.services))

proc destroyModule(m: ConformProbe) =
  for _, waiters in m.gates.mpairs:
    for f in waiters:
      if not f.finished():
        f.complete()
  m.gates.clear()

proc `capabilities`(
    m: ConformProbe, request: ConformProbeCapabilitiesRequest
): Result[ConformProbeCapabilitiesResponse, InvocationFailure] =
  ok(
    ConformProbeCapabilitiesResponse(
      mode: ConformProbeMode(kind: ConformProbeModeKind.Confined),
      probes: @[
        ConformProbeProbeKind(kind: ConformProbeProbeKindKind.Gate),
        ConformProbeProbeKind(kind: ConformProbeProbeKindKind.Publish),
        ConformProbeProbeKind(kind: ConformProbeProbeKindKind.Counts),
        ConformProbeProbeKind(kind: ConformProbeProbeKindKind.Fatal),
      ],
      async_api: true,
    )
  )

proc `hold_gate`(
    m: ConformProbe, request: ConformProbeHoldGateRequest, inv: Invocation
): Future[Result[ConformProbeHoldGateResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  inc m.outstanding
  defer:
    dec m.outstanding
  let fut = newFuture[void]("conform_probe.gate")
  m.gates.mgetOrPut(request.gate, @[]).add(fut)
  let ms = int(request.timeout_ms.get(30_000'u32))
  let timer = sleepAsync(ms.milliseconds)
  var cancelled = false
  var released = false
  try:
    discard await race(fut, timer)
    released = fut.finished()
  except CancelledError:
    cancelled = true
  if not timer.finished():
    timer.cancelSoon()
  if cancelled:
    return Result[ConformProbeHoldGateResponse, InvocationFailure].err(
      failure(ecCancelled, "hold_gate cancelled")
    )
  Result[ConformProbeHoldGateResponse, InvocationFailure].ok(
    ConformProbeHoldGateResponse(
      released: released, cancelled: false, thread: threadNumber()
    )
  )

proc `release_gate`(
    m: ConformProbe, request: ConformProbeReleaseGateRequest
): Result[ConformProbeReleaseGateResponse, InvocationFailure] =
  var n = 0'u32
  var waiters: seq[Future[void]]
  if m.gates.pop(request.gate, waiters):
    for f in waiters:
      if not f.finished():
        f.complete()
        inc n
  ok(ConformProbeReleaseGateResponse(released_waiters: n))

proc `publish_burst`(
    m: ConformProbe, request: ConformProbePublishBurstRequest
): Result[ConformProbePublishBurstResponse, InvocationFailure] =
  let sz = min(int(request.payload_size), 262_144)
  var payload = newSeq[byte](sz)
  for i in 0 ..< sz:
    payload[i] = byte(i and 0xFF)
  var
    accepted = 0'u32
    refused = 0'u32
    results: seq[uint32]
  for i in 0'u32 ..< request.count:
    let ev = ConformProbeBurstEvent(seq: uint64(i), data: payload)
    let r =
      if request.scoped:
        m.services.publishScoped(ev)
      else:
        m.services.publish(ev)
    if r.isOk:
      inc accepted
      results.add(0'u32)
    else:
      inc refused
      results.add(uint32(ord(r.unsafeError.code)))
  ok(
    ConformProbePublishBurstResponse(
      accepted: accepted, refused: refused, results: results
    )
  )

proc `lane_job`(
    m: ConformProbe, request: ConformProbeLaneJobRequest
): Result[ConformProbeLaneJobResponse, InvocationFailure] =
  err(failure(ecNotReady, "Nim kit has no blocking lanes"))

proc cAbort() {.importc: "abort", header: "<stdlib.h>", noreturn.}

proc `trigger_panic`(
    m: ConformProbe, request: ConformProbeTriggerPanicRequest
): Result[ConformProbeTriggerPanicResponse, InvocationFailure] =
  cAbort()

proc `counts`(
    m: ConformProbe, request: ConformProbeCountsRequest
): Result[ConformProbeCountsResponse, InvocationFailure] =
  let last = m.services.lastPublishRefusal()
  ok(
    ConformProbeCountsResponse(
      live_tasks: 0'u64,
      running_lane_jobs: 0'u64,
      posts_refused: 0'u64,
      invocations_outstanding: m.outstanding,
      publish_refusals: uint64(m.services.publishRefusals()),
      last_publish_refusal_code:
        if last.isSome:
          uint32(last.get.rc)
        else:
          0'u32,
    )
  )

exportConformProbeModule(ConformProbe)
