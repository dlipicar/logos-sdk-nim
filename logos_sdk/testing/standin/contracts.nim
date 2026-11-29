## The stand-in's contract checks (SDK-2a, I181; `stepSDK-2a-plan.md` §3 row
## 10) [IMPL]. The stage checks against what the Runtime checks against, with
## the same functions: a provider's call surface accepted through
## `iface/provider`, and a route's construction input accepted as
## `materialize_route` accepts it (`iface/surface.acceptSchemaResponse`).
##
## Validators are GC'd, so each thread builds its own from the shared bytes
## the first time it needs one, and keeps it in a thread variable: the stage
## holds no GC'd value across threads (refc).

{.push raises: [], gcsafe.}

import results
import ../../iface/[payload, provider, surface]
import ./core

export payload, results

type Cached = ref object ## a ref: its address stays while the cache grows
  key: int
  v: ContractValidator

var cache {.threadvar.}: seq[Cached]

proc build(
    bytes: seq[byte], module: string, schema: bool, root: ContractRoot
): Result[ContractValidator, string] =
  {.cast(gcsafe).}:
    if schema:
      let set = ?acceptSchemaResponse(bytes, root, AcceptOptions(system: true))
      ok(validator(set))
    else:
      let b = ?acceptCallSurfaceDescriptor(bytes, module)
      ok(validator(b))

proc cached(key: int): ptr ContractValidator =
  for i in 0 ..< cache.len:
    if cache[i].key == key:
      return addr cache[i].v
  nil

proc providerValidator*(p: int): ptr ContractValidator =
  ## Provider `p`'s call surface, as the Runtime accepted it (row 10).
  let key = p
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var module: string
  locked:
    bytes = stage.providers[p].surface.bytes
    module = $stage.providers[p].module
  let v = build(bytes, module, false, default(ContractRoot)).valueOr:
    fault("provider " & module & "'s call surface no longer accepts: " & error)
  cache.add(Cached(key: key, v: v))
  result = addr cache[^1].v

proc consumerValidator*(c: int): ptr ContractValidator =
  ## Consumer `c`'s own call surface, for its own publications; nil when it
  ## has none the stage accepted.
  let key = 1000 + c
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var module: string
  locked:
    bytes = stage.consumers[c].surface.bytes
    module = $stage.consumers[c].module
  if bytes.len == 0:
    return nil
  let v = build(bytes, module, false, default(ContractRoot)).valueOr:
    return nil
  cache.add(Cached(key: key, v: v))
  result = addr cache[^1].v

proc handleValidator*(h: int): ptr ContractValidator =
  ## Handle `h`'s selected contract, from the construction input its consumer
  ## gave `materialize_route`.
  let key = 2000 + h
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var root: ContractRoot
  locked:
    bytes = stage.handles[h].schema.bytes
    root = stage.handles[h].root
  let v = build(bytes, "", true, root).valueOr:
    fault("handle " & $h & "'s construction input no longer accepts: " & error)
  cache.add(Cached(key: key, v: v))
  result = addr cache[^1].v

proc knowsMethod*(v: ptr ContractValidator, bare: string): bool =
  v.surface.findMethod(bare).isSome

proc knowsEvent*(v: ptr ContractValidator, name: string): bool =
  v.surface.findEvent(name).isSome

proc requestFailure*(
    v: ptr ContractValidator, bare: string, params: openArray[byte]
): Opt[InvocationFailure] =
  ## [SPEC RUNTIME §4.1 l.833-841] METHOD_NOT_FOUND or INVALID_PARAMS with
  ## its detail, before provider code runs.
  let r = v[].checkParams(bare, params)
  if r.isErr:
    return Opt.some(toFailure(r.error))
  Opt.none(InvocationFailure)

proc responseFailure*(
    v: ptr ContractValidator, bare: string, bytes: openArray[byte]
): Opt[InvocationFailure] =
  ## [SPEC RUNTIME §4.1 l.838-840] MODULE_ERROR for a response outside its
  ## schema, as `callcheck.checkResponse` answers.
  let r = v[].checkResult(bare, bytes)
  if r.isErr:
    return
      Opt.some(failure(ecModule, "the provider's response does not match its schema"))
  Opt.none(InvocationFailure)

proc eventFailure*(
    v: ptr ContractValidator, name: string, data: openArray[byte]
): Opt[InvocationFailure] =
  let r = v[].checkEvent(name, data)
  if r.isErr:
    return Opt.some(toFailure(r.error))
  Opt.none(InvocationFailure)

{.pop.}
