## The stand-in's Runtime Control binding (SDK-2a, I181; `stepSDK-2a-plan.md`
## §3 rows 8 and 13, §5) [IMPL]: the binding each consumer's init input
## carries.
##
## - `call` and `prepare_call` serve `establish_route`, `renew_route`,
##   `close_route`, `get_self` and `report_failure`, read and answered through
##   the kit's `kit/rc_types`. A name the Runtime Control contract does not
##   declare is METHOD_NOT_FOUND; one it declares that the stage does not serve
##   is refused as `kitruntime` refuses, so a test never passes on an answer
##   the Runtime would not give. A request that does not decode is
##   INVALID_PARAMS without detail [IMPL]; a response that does not encode is
##   MODULE_ERROR.
## - `materialize_route` checks, in the Runtime's order: the shape and the
##   construction input (INVALID_PARAMS), ownership (NOT_AUTHORISED), a revoked
##   route, readiness, the route's end code, then the roots (VERSION_MISMATCH)
##   (`engine.materialize`).
## - Its subscriptions get the Runtime Control events a test publishes
##   (`publishRc`), and only those: the stage emits none of its own.
## - `release` of the module's own binding is ignored; `connect_remote` is
##   refused.
## - [row 13] Once its stop is committed, a request answers NOT_READY.

{.push raises: [], gcsafe.}

import std/strutils
import results
import ../../kit/rc_types
import ../../iface/surface
from ../kitruntime import runtimeId
import ../sdk_mirrored_names
import ./[calls, core, ends, events, route, witness]

const
  Served =
    ["establish_route", "renew_route", "close_route", "get_self", "report_failure"]
  RcNamespace = "logos.runtime_control."

proc declared(name: string): bool =
  for n in MirroredNames:
    if n == name:
      return true

proc isRcMethod(bare: string): bool =
  ## Declared by the mirrored Runtime Control contract.
  bare.len > 0 and declared(RcNamespace & bare & "_request") and
    declared(RcNamespace & bare & "_response")

proc isRcEvent(name: string): bool =
  name.startsWith(RcNamespace) and name.endsWith("_event") and declared(name)

# Records ----------------------------------------------------------------------------------

proc recordOf(r: int): LogosNSRuntimeControlRouteRecord =
  ## Under the lock: [SPEC RUNTIME §9.3] as `routes.record` makes it for a
  ## direct route: no `invocation`, no `expires_at`.
  let x = addr stage.routes[r]
  let p = addr stage.providers[x.provider]
  let c = addr stage.consumers[x.consumer]
  LogosNSRuntimeControlRouteRecord(
    route: $x.id,
    consumer: LogosNSRuntimeModuleInstanceAddress(
      runtime_instance_id: runtimeId, module_instance_id: $c.id
    ),
    target_provider: LogosNSRuntimeModuleProviderAddress(
      provider: $p.id, runtime_instance_id: Opt.some(runtimeId)
    ),
    module: $p.module,
    instance: Opt.some($p.id),
    expected_contract: Opt.some(SchemaCommitment(schema_root: @(p.root))),
    state: LogosNSRuntimeControlRouteState(
      kind:
        case x.kind
        of rkReady: LogosNSRuntimeControlRouteStateKind.Ready
        of rkClosed: LogosNSRuntimeControlRouteStateKind.Closed
        of rkFailed: LogosNSRuntimeControlRouteStateKind.Failed
        of rkRevoked: LogosNSRuntimeControlRouteStateKind.Revoked
    ),
  )

proc routeOf(c: int, id: string): int =
  ## Under the lock: consumer `c`'s route `id`, or -1.
  let n = toName(id)
  for r in 0 ..< stage.nRoutes:
    if stage.routes[r].id == n and stage.routes[r].consumer == c:
      return r
  -1

proc newRoute(c, p: int, kind: RouteKind): int =
  ## Under the lock.
  if stage.nRoutes >= MaxRoutes:
    fault("its route table is full")
  result = stage.nRoutes
  inc stage.nRoutes
  let r = addr stage.routes[result]
  r.used = true
  r.id = toName("route-" & $result)
  r.consumer = c
  r.provider = p
  r.kind = kind

# The methods ------------------------------------------------------------------------------

proc encoded[T](x: T): Result[seq[byte], InvocationFailure] =
  let b = encode(x)
  if b.isErr:
    return err(failure(ecModule, "the response does not match its schema"))
  ok(b.get)

proc badRequest(bare: string): InvocationFailure =
  failure(ecInvalidParams, "the " & bare & " request does not decode")

proc establish(
    c: int, req: LogosNSRuntimeControlEstablishRouteRequest
): Result[seq[byte], InvocationFailure] =
  ## [SPEC RUNTIME §9.3] The Runtime's choice, unless the script sets another
  ## (plan §5).
  if req.contract.schema_root.len != 32:
    return err(failure(ecInvalidParams, "the contract root is not 32 bytes"))
  let single =
    req.cardinality.kind ==
    LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
  if req.provider.isSome and not single:
    return
      err(failure(ecInvalidParams, "a provider selector requires single cardinality"))
  var resp = LogosNSRuntimeControlEstablishRouteResponse()
  locked:
    let sc = addr stage.script
    if sc.establishFail != CErrorCode(0):
      return err(
        failure(ErrorCode(sc.establishFail), "establish_route failed as the test set")
      )
    var matches: seq[int]
    for p in 0 ..< stage.nProviders:
      let x = addr stage.providers[p]
      if not x.started or x.stopping or x.destroyed:
        continue
      if @(x.root) != req.contract.schema_root:
        continue
      if req.provider.isSome and req.provider.get.provider != $x.id:
        continue
      matches.add(p)
    let n =
      if sc.establishRoutes >= 0:
        sc.establishRoutes
      elif single:
        min(1, matches.len)
      else:
        matches.len
    if n > 0 and matches.len == 0:
      return err(failure(ecNotReady, "no provider of the contract is ready"))
    for i in 0 ..< n:
      let r = newRoute(c, matches[i mod matches.len], sc.establishState)
      var rec = recordOf(r)
      rec.access = req.access
      resp.routes.add(rec)
    resp.partial = sc.establishPartial
    if sc.establishContinuation and matches.len > 0:
      resp.continuations.add(
        LogosNSRuntimeControlRouteContinuation(
          provider: LogosNSRuntimeModuleProviderAddress(
            provider: $stage.providers[matches[0]].id
          ),
          target: LogosNSRuntimeControlRemoteProviderTarget(
            runtime: LogosNSRuntimeControlRuntimeEndpoint(
              address: LogosNSRuntimeControlRuntimeAddress(
                kind:
                  LogosNSRuntimeControlRuntimeAddressKind.logos_NS_runtime_control_Unix_stream_runtime_address,
                arm_logos_NS_runtime_control_Unix_stream_runtime_address:
                  LogosNSRuntimeControlUnixStreamRuntimeAddress(path: "/standin/remote"),
              )
            )
          ),
        )
      )
  encoded(resp)

proc serve(
    c: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] =
  ## [row 8] One Runtime Control method of consumer `c`.
  if bare notin Served:
    if isRcMethod(bare):
      refused("Runtime Control's " & bare)
    return err(InvocationFailure(code: ecMethodNotFound))
  case bare
  of "get_self":
    discard LogosNSRuntimeControlGetSelfRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var id: string
    locked:
      id = $stage.consumers[c].id
    encoded(
      LogosNSRuntimeControlGetSelfResponse(
        consumer: LogosNSRuntimeModuleInstanceAddress(
          module_instance_id: id, runtime_instance_id: runtimeId
        )
      )
    )
  of "report_failure":
    let req = LogosNSRuntimeControlReportFailureRequest.decode(params).valueOr:
      return err(badRequest(bare))
    locked:
      let x = addr stage.consumers[c]
      inc x.reports
      x.lastReportSome = req.reason.isSome
      x.lastReport = toName(req.reason.get(""))
      changed()
    encoded(LogosNSRuntimeControlReportFailureResponse())
  of "establish_route":
    let req = LogosNSRuntimeControlEstablishRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    establish(c, req)
  of "renew_route":
    let req = LogosNSRuntimeControlRenewRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var rec: LogosNSRuntimeControlRouteRecord
    locked:
      let r = routeOf(c, req.route)
      if r < 0:
        return err(failure(ecNotAuthorised, "not authorised"))
      rec = recordOf(r)
    encoded(LogosNSRuntimeControlRenewRouteResponse(route: rec))
  else: # close_route
    let req = LogosNSRuntimeControlCloseRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var resp: LogosNSRuntimeControlCloseRouteResponse
    locked:
      let r = routeOf(c, req.route)
      if r < 0:
        return err(failure(ecNotAuthorised, "not authorised"))
      endRouteLocked(r, CErrorCode(ord(ecNotReady)))
      resp = LogosNSRuntimeControlCloseRouteResponse(
        route: req.route, state: recordOf(r).state
      )
    encoded(resp)

proc serveHook(
    c: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] {.nimcall, gcsafe, raises: [].} =
  serve(c, bare, params)

rcServe = serveHook

# The vtable -------------------------------------------------------------------------------

proc enterRc(binding: ptr LogosRuntimeControlBinding, release = false): int =
  ## After the op's own `bindingEnter`.
  result = consumerIndex(binding)
  locked:
    checkBinding(result, release)

proc ready(c: int): bool =
  locked:
    result = stage.consumers[c].rcValid

proc rcCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  if outBuf.isNil or outLen.isNil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method`.isNil or (params.isNil and paramsLen != 0):
    return status(ecInvalidParams, "null method or request")
  if not ready(c):
    return status(ecNotReady, "the module is stopping")
  let bytes = (if params.isNil: newSeq[byte]() else: view(params, paramsLen))
  let r = serve(c, $`method`, bytes)
  if r.isErr:
    return status(r.error)
  give(c, -1, r.get, outBuf, outLen)

proc rcReleaseResponseOp(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
) {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  locked:
    takeBuffer(c, -1, response)
  releaseGiven(response)

proc rcSubscribeOp(
    binding: ptr LogosRuntimeControlBinding,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  if outId.isNil or eventName.isNil or handler.isNil:
    return status(ecInvalidParams, "a null event, handler or subscription output")
  if not ready(c):
    return status(ecNotReady, "the module is stopping")
  if not isRcEvent($eventName):
    return status(ecInvalidParams, "unknown event " & $eventName)
  locked:
    let s = newSub(c, -1, eventName, handler, userData)
    outId[] = stage.subs[s].id
  LogosResult()

proc rcUnsubscribeOp(
    binding: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  var s: int
  locked:
    s = subOf(c, -1, id)
  if s < 0:
    return status(ecInvalidParams, "unknown subscription")
  unsubscribe(s)

proc rcMaterializeOp(
    binding: ptr LogosRuntimeControlBinding,
    routeId: cstring,
    expectedRoot: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
    outRoute: ptr LogosRouteHandle,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §5.2 l.3880-3911] As `bindings.rcMaterializeOp` and
  ## `engine.materialize`.
  bindingEnter()
  let c = enterRc(binding)
  if outRoute.isNil:
    return status(ecInvalidParams, "null route output")
  outRoute.vtable = nil
  outRoute.state = nil
  checkMaterializeInput(routeId, expectedRoot, schema, schemaLen).isOkOr:
    return status(error)
  let id = $routeId
  if id.len == 0 or id.len > 128:
    return status(ecInvalidParams, "a route id has 1 to 128 UTF-8 bytes")
  let root = expectedRoot[]
  let bytes = view(schema, schemaLen)
  var rebuilt: ContractRoot
  block:
    var set: Result[ContractSet, string]
    {.cast(gcsafe).}:
      set = acceptSchemaResponse(bytes, AcceptOptions(system: true))
    if set.isErr:
      return status(ecInvalidParams, "invalid construction input: " & set.error)
    rebuilt = set.get.primary.root
  var h = -1
  locked:
    let r = routeOf(c, id)
    if r < 0:
      return status(ecNotAuthorised, "not authorised")
    let x = addr stage.routes[r]
    let sc = addr stage.script
    if sc.materializeFail != CErrorCode(0) and
        (sc.materializeRoute.len == 0 or sc.materializeRoute == x.id):
      return status(
        ErrorCode(sc.materializeFail), "materialize_route failed as the test set"
      )
    if x.endCode == CErrorCode(ord(ecNotAuthorised)):
      return status(ecNotAuthorised, "the route is " & $x.kind)
    if not stage.consumers[c].rcValid:
      return status(ecNotReady, "the module is stopping")
    if x.endCode != CErrorCode(0):
      return status(ErrorCode(x.endCode), "the route is " & $x.kind)
    if x.kind != rkReady:
      return status(ecNotReady, "the route is " & $x.kind)
    if stage.providers[x.provider].root != root or rebuilt != root:
      return status(
        ecVersionMismatch, "the expected contract root is not the route's contract"
      )
    if stage.nHandles >= MaxHandles:
      fault("its handle table is full")
    h = stage.nHandles
    inc stage.nHandles
    let hr = addr stage.handles[h]
    hr.used = true
    hr.route = r
    hr.consumer = c
    hr.provider = x.provider
    hr.schema = copyBuf(bytes)
    hr.root = root
  outRoute.vtable = addr routeVtable
  outRoute.state = addr stage.handles[h]
  LogosResult()

proc rcConnectRemoteOp(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    expectedRoot: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  refused("connect_remote")

proc rcReleaseOp(
    binding: ptr LogosRuntimeControlBinding
) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §5.2 l.3864] The init input's binding is borrowed; its
  ## release is ignored, after the witness's W2.
  bindingEnter()
  discard enterRc(binding, release = true)

proc rcPrepareCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  prepare(c, -1, `method`, params, paramsLen, options, callbacks, outCall)

proc rcObserveSubscriptionEndOp(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    userData: pointer,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one registration.
  bindingEnter()
  let c = enterRc(binding)
  if handler.isNil:
    return status(ecInvalidParams, "a null subscription-end handler")
  locked:
    let x = addr stage.consumers[c]
    if not x.subEnd.isNil:
      return status(ecInvalidParams, "a second subscription-end registration")
    x.subEnd = handler
    x.subEndUser = userData
  LogosResult()

var stageRcVtable* = LogosRuntimeControlVtable(
  abiVersion: RuntimeControlVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
  call: rcCallOp,
  releaseResponse: rcReleaseResponseOp,
  subscribe: rcSubscribeOp,
  unsubscribe: rcUnsubscribeOp,
  materializeRoute: rcMaterializeOp,
  connectRemote: rcConnectRemoteOp,
  release: rcReleaseOp,
  prepareCall: rcPrepareCallOp,
  observeSubscriptionEnd: rcObserveSubscriptionEndOp,
)

proc publishRcLocked*(event: string, payload: openArray[byte]) =
  ## Under the lock: [row 8] a Runtime Control event to every active
  ## subscription to it.
  let n = toName(event)
  for s in 0 ..< stage.nSubs:
    let x = addr stage.subs[s]
    if x.handle < 0 and x.active and x.event == n:
      postRcEvent(s, event, payload)

{.pop.}
