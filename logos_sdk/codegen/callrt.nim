## Runtime support for the module kit's typed provider functions [IMPL]
## (INTERFACE §2.4, §2.7, §2.7.1).
##
## A typed call (`logos_<module-C>_CALL_<namespace>_<Method>`) converts its C
## inputs to the request's CBOR value and validates it exactly as
## `_MODULE_dispatch` does. Once the handler's response has been checked against
## the response schema, the call writes it into C outputs. lcn-gen generates
## the converters between the two (`cmirror`): Nim objects with the C layout of
## the §2.3 declarations ("mirrors"), filled from and read into checked CBOR
## values.
##
## Response storage comes from one `CallArena` per call:
##
## - Blocks come from the C allocator and are chained through their first word.
##   Each block's 16-byte header keeps the payload aligned for every member
##   type; its second word is the payload's size, so the release zeroes the
##   whole block before freeing it (DECISIONS G276).
## - On success the arena becomes the response owner (§2.7.1). Its state is the
##   newest block and its release function frees the chain. That needs no Nim
##   runtime, so a caller may clear owners on any thread, concurrently.
## - A response that allocated nothing gets the empty owner.
## - On failure the call releases the arena before it returns, and it leaves
##   the owner and every output as the caller initialized them (§2.4). Outputs
##   are first written to locals and copied only on success.
##
## Empty byte strings and lists [IMPL]:
##
## - An empty output points to static storage, never null: every reading of
##   §2.3 accepts a non-null pointer with zero length.
## - An input with zero length or count may have any pointer, null included.
##
## Every other null input pointer is INVALID_PARAMS. That includes a text, a
## struct or array passed by pointer, a byte string or list with a nonzero
## length, and a required recursive pointer (§2.3).
##
## Stack [IMPL] (DECISIONS I79): a converter is a step over a frame
## (`OutFrame`, `InFrame`) that runs until it reaches a nested aggregate, hands
## that aggregate's frame to the driver (`runOut`, `runIn`) and resumes where it
## stopped once the nested one is done. The frames are a heap stack, so the
## native stack does not grow with the payload depth, and every member is still
## visited depth first in declaration order: the first failure is the one the
## recursive converters met.

{.push raises: [], gcsafe.}

import std/atomics
import results
import logos_sdk_common/cbor
import logos_sdk_common/abi/types
import logos_sdk_common/base/[entrymarks, wipe]

export results, cbor, types

proc cCalloc(n, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

const
  MaxConvertDepth* = DefaultMaxDepth
    ## [SPEC INTERFACE §4.5.1] Converter nesting at most the payload depth
    ## limit: each level is at least one CBOR container, so a deeper C value
    ## could only encode a payload the validator rejects. The bound also keeps a
    ## cyclic C input from recursing without end.
  MaxCount* = high(int32)
    ## [IMPL] The largest byte-string length or list count a typed input may
    ## state.
  BlockHeader = 16

type CallArena* = object ## The storage behind one typed response.
  head: pointer ## the newest block; each block's first word links the previous

var
  liveBlocks: Atomic[int]
  failCountdown {.threadvar.}: int
  emptyStorage {.align(16).}: array[16, uint8]
    ## what empty byte strings and lists point to; never written

proc arenaBlocks*(): int =
  ## Blocks allocated and not yet released, across all threads (tests).
  liveBlocks.load

proc failArenaAllocation*(n: int) =
  ## Test hook: the `n`th arena allocation from now on this thread fails as if
  ## out of memory; 0 disables it.
  failCountdown = n

proc alloc*(a: var CallArena, size: int): Result[pointer, string] =
  ## `size` zeroed bytes owned by the arena.
  if failCountdown > 0:
    dec failCountdown
    if failCountdown == 0:
      return err("out of memory for the response (test hook)")
  if size < 0 or size > high(int) - BlockHeader:
    return err("a response allocation of " & $size & " bytes")
  let p = cCalloc(1, csize_t(BlockHeader + size))
  if p == nil:
    return err("out of memory for the response")
  cast[ptr pointer](p)[] = a.head
  cast[ptr uint64](cast[uint](p) + 8)[] = uint64(size)
  a.head = p
  discard liveBlocks.fetchAdd(1)
  ok(cast[pointer](cast[uint](p) + BlockHeader))

proc releaseBlocks(
    state: pointer
) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "the C allocator only".} =
  ## [SPEC INTERFACE §2.7.1] The owner's release: the C allocator only, so any
  ## thread may call it, and distinct owners concurrently. Each block is
  ## zeroed first: it may hold a marked response.
  var p = state
  while p != nil:
    let next = cast[ptr pointer](p)[]
    let size = int(cast[ptr uint64](cast[uint](p) + 8)[])
    secureZero(p, BlockHeader + size)
    cFree(p)
    discard liveBlocks.fetchSub(1)
    p = next

proc release*(a: var CallArena) =
  ## Frees everything the arena holds (a failed call).
  releaseBlocks(a.head)
  a.head = nil

proc owner*(a: var CallArena): LogosResponseOwner =
  ## [SPEC INTERFACE §2.4, §2.7.1] Transfers the arena to a response owner: the
  ## empty owner when it holds nothing.
  if a.head == nil:
    return LogosResponseOwner()
  result = LogosResponseOwner(state: a.head, release: releaseBlocks)
  a.head = nil

# Outputs -------------------------------------------------------------------------

proc empty[T](): ptr UncheckedArray[T] =
  cast[ptr UncheckedArray[T]](addr emptyStorage)

proc text*(a: var CallArena, s: string): Result[cstring, string] =
  ## [SPEC INTERFACE §2.2] A NUL-terminated copy. A text containing U+0000 has
  ## no canonical C value.
  if '\0' in s:
    return err("a text value contains U+0000")
  let p = ?a.alloc(s.len + 1)
  if s.len > 0:
    copyMem(p, unsafeAddr s[0], s.len)
  ok(cast[cstring](p))

proc bytes*(
    a: var CallArena,
    b: openArray[byte],
    data: var ptr UncheckedArray[uint8],
    len: var csize_t,
): Result[void, string] =
  ## [SPEC INTERFACE §2.2, §2.3] An unbounded or ranged byte string's pointer
  ## and length.
  if b.len == 0:
    data = empty[uint8]()
    len = 0
    return ok()
  let p = ?a.alloc(b.len)
  copyMem(p, unsafeAddr b[0], b.len)
  data = cast[ptr UncheckedArray[uint8]](p)
  len = csize_t(b.len)
  ok()

proc fill*[N: static int](
    b: openArray[byte], dst: var array[N, uint8]
): Result[void, string] =
  ## [SPEC INTERFACE §2.2] A positive exact-size byte string.
  if b.len != N:
    return err("a byte string of " & $b.len & " bytes for " & $N)
  for i in 0 ..< N:
    dst[i] = b[i]
  ok()

proc list*(
    a: var CallArena, T: typedesc, n: int
): Result[ptr UncheckedArray[T], string] =
  ## [SPEC INTERFACE §2.3] Zeroed storage for `n` list elements.
  if n == 0:
    return ok(empty[T]())
  if n > high(int) div sizeof(T):
    return err("a list of " & $n & " elements")
  ok(cast[ptr UncheckedArray[T]](?a.alloc(n * sizeof(T))))

proc boxed*(a: var CallArena, T: typedesc): Result[ptr T, string] =
  ## [SPEC INTERFACE §2.3] Zeroed storage for a recursive pointer's target.
  ok(cast[ptr T](?a.alloc(sizeof(T))))

# Inputs --------------------------------------------------------------------------

proc depthCheck*(depth: int): Result[void, string] =
  if depth > MaxConvertDepth:
    return err("a value nested deeper than " & $MaxConvertDepth & " levels")
  ok()

proc inText*(p: cstring): Result[CborValue, string] =
  ## [SPEC INTERFACE §3.1] An accepted text argument: NUL-terminated. Its UTF-8
  ## is checked with the rest of the request.
  if p == nil:
    return err("a null text pointer")
  # Built in place, so no copy of the text is left unwiped (DECISIONS G276).
  ok(CborValue(kind: ckText, text: $p, validUtf8: true))

proc counted*(p: pointer, n: csize_t): Result[int, string] =
  ## A byte string's length or a list's count, with its pointer.
  if n > csize_t(MaxCount):
    return err("a length or count of " & $n)
  if n > 0 and p == nil:
    return err("a null pointer with a nonzero length or count")
  ok(int(n))

proc inBytes*(p: ptr UncheckedArray[uint8], n: csize_t): Result[CborValue, string] =
  ## [SPEC INTERFACE §2.2] An unbounded or ranged byte string.
  let len = ?counted(p, n)
  if len == 0:
    return ok(cbor(newSeq[byte]()))
  ok(cbor(p.toOpenArray(0, len - 1)))

proc present*[T](p: ptr T): Result[ptr T, string] =
  ## A struct, array or recursive target passed by pointer.
  if p == nil:
    return err("a null pointer")
  ok(p)

# Frames --------------------------------------------------------------------------

type
  OutStep* = proc(
    a: var CallArena, f: var OutFrame, child: var OutFrame
  ): Result[bool, string] {.nimcall, gcsafe, raises: [].}
    ## Runs `f` until it is done (false) or until it has set `child` to a nested
    ## aggregate to write first (true); `f.pc` says where it resumes.

  OutFrame* = object ## One `cOut` converter writing a checked value into its mirror.
    step*: OutStep
    v*: CborValue ## the checked value
    dst*: pointer ## the mirror
    depth*: int
    pc*: int ## the block the step resumes at
    i*: int ## the next element of the list in progress
    cur*: CborValue ## the list in progress, if any

  InStep* = proc(f: var InFrame, child: var InFrame): Result[bool, string] {.
    nimcall, gcsafe, raises: []
  .} ## As `OutStep`, for a `cIn` converter.

  InFrame* = object ## One `cIn` converter reading a mirror into a CBOR value.
    step*: InStep
    src*: pointer ## the mirror
    dst*: ptr CborValue ## where its value goes: a slot its parent made
    depth*: int
    pc*: int
    i*: int
    cur*: CborValue ## the array in progress, if any

proc runOut*(a: var CallArena, root: OutFrame): Result[void, string] =
  ## Runs a converter and every converter it starts, depth first, on a heap
  ## stack; the first failure ends them all.
  var stack = @[root]
  while stack.len > 0:
    var child: OutFrame
    if ?stack[^1].step(a, stack[^1], child):
      stack.add(move child)
    else:
      stack.setLen(stack.len - 1)
  ok()

proc runIn*(step: InStep, src: pointer, depth: int): Result[CborValue, string] =
  ## As `runOut`: the value of the mirror at `src`. A conversion that fails
  ## wipes what it built (DECISIONS G276): it may be part of a marked request.
  var root: CborValue
  var stack = @[InFrame(step: step, src: src, dst: addr root, depth: depth)]
  while stack.len > 0:
    var child: InFrame
    let more = stack[^1].step(stack[^1], child).valueOr:
      wipe(child.cur)
      for f in stack:
        wipe(f.cur)
      wipe(root)
      return err(error)
    if more:
      stack.add(move child)
    else:
      stack.setLen(stack.len - 1)
  ok(root)
