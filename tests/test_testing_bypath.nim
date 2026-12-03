## `logos_sdk/testing/bypath` and the moved `fakeprovider` (N-5d T1) [IMPL]: a
## module library loaded by path with the Runtime's flags and driven as a Module
## Host drives it, every case in a child process (`childCase`, `runChild`).
##
## The libraries are core's test kits: the meter (`meter_impl.nim`, no async
## API: the dispatch surface) and the confined ledger (`ledger_lib.nim`,
## `--async-api`: the deferred one). The parent builds them; a child gets their
## paths in its environment and loads what its case needs, so its first load is
## its case's.

when defined(posix):
  import std/[exitprocs, os, sets, strutils, tempfiles]
  import unittest2
  import results
  import logos_sdk_common/base/entry
  import logos_sdk_common/testing/[bypath, freshthread, kitruntime]
  import logos_sdk/testing/kitbuild
  import logos_sdk/testing/generated/[ledger_module_types, meter_module_types]

  import std/posix

  const
    meterVar = "LCN_BYPATH_METER"
    ledgerVar = "LCN_BYPATH_LEDGER"
    stateVar = "LCN_BYPATH_STATE"

  proc cAbort() {.importc: "abort", header: "<stdlib.h>", noreturn.}

  let rtldDefault =
    when defined(macosx):
      cast[pointer](-2)
    else:
      pointer(nil) ## `RTLD_DEFAULT`: every image's global symbols

  proc meterLib(): Library =
    load(getEnv(meterVar), "meter_module")

  proc ledgerLib(): Library =
    load(getEnv(ledgerVar), "ledger_module")

  proc read(channel: uint32): seq[byte] =
    encode(MeterReadRequest(channel: channel)).get

  proc probe(channel: uint32, value = 0'u64): seq[byte] =
    encode(LedgerProbeRequest(channel: channel, value: value)).get

  proc wait(channel, millis: uint32): seq[byte] =
    encode(LedgerWaitRequest(channel: channel, millis: millis)).get

  proc started(lib: Library, inp = input(), deadlineMs = 30_000): Instance =
    let s = lib.start(inp, deadlineMs)
    need(s.isOk, "init failed: " & (if s.isErr: s.error.reason else: ""))
    s.get

  proc stateDirFor(name: string): string =
    ## A state directory of the child's own, 0700.
    result = getEnv(stateVar) / name
    createDir(result)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc freshAndDistinct(threads: seq[int]): bool =
    ## Every entry on its own thread, none of them the suite's.
    threads.toHashSet.len == threads.len and getThreadId() notin threads

  var badApi = LogosAsyncProviderApi(abiVersion: 0) ## no version, no extent, no submit

  proc badAsyncApi(): ptr LogosAsyncProviderApi {.
      cdecl, gcsafe, raises: [], lcnNoNimHeap: "returns a global"
  .} =
    {.cast(gcsafe).}:
      addr badApi

  proc abortHere(arg: pointer) {.cdecl, lcnNoNimHeap: "aborts".} =
    cAbort()

  # The cases, each run by a child ---------------------------------------------------------

  childCase "dispatch":
    var m = started(meterLib())
    need(m.surface == viaDispatch)
    let ok4 = m.call("read", read(4))
    need(
      ok4.surface == viaDispatch and ok4.code == ecOk and ok4.response.len > 0,
      $ok4.code,
    )
    let broken = m.call("read", read(13))
    need(broken.code == ecModule, $broken.code)
    need(broken.message == "channel 13 is broken", broken.message)
    m.stop()
    need(m.threads.len == 4 and m.threads.freshAndDistinct, $m.threads)
    echo "threads: ", m.threads.len

  childCase "deferred":
    var l = started(ledgerLib())
    need(l.surface == viaDeferred)
    let p = l.call("probe", probe(27))
    need(p.surface == viaDeferred and p.code == ecOk, $p.code & " " & p.message)
    let note = LedgerProbeResponse.decode(p.response)
    need(note.isOk and note.get.note.len > 0)
    need(p.invocation.exactlyOnce)
    let failed = l.call("wait", wait(5, 0))
    need(failed.code != ecOk and failed.message.len > 0, $failed.code)
    l.stop()
    need(l.threads.len == 4 and l.threads.freshAndDistinct, $l.threads)
    echo "chronos: ", note.get.note

  var
    hooked: Atomic[int] ## `onComplete`'s calls
    hookSaw: Atomic[int] ## what it saw: 1 for one completion counted and recorded
    hookThread: Atomic[uint64]

  proc hook(fi: ptr FakeInvocation) {.nimcall, gcsafe, raises: [].} =
    hooked += 1
    hookThread.store(fi.completeThread)
    if fi.completes.load == 1 and fi.inside.load > 0 and fi.result.code == CErrorCode(0) and
        not fi.response.isNil:
      hookSaw.store(1)

  childCase "completion hook":
    var l = started(ledgerLib())
    let before = l.call("probe", probe(27))
    need(before.code == ecOk and hooked.load == 0, "a hook ran while none was set")
    onComplete = hook
    let p = l.call("probe", probe(27))
    onComplete = nil
    need(p.code == ecOk, $p.code & " " & p.message)
    need(hooked.load == 1, "the hook ran " & $hooked.load & " times")
    need(hookSaw.load == 1, "the hook ran before the record was written and counted")
    need(hookThread.load == p.invocation.completeThread)
    need(p.invocation.exactlyOnce)
    l.stop()

  childCase "invalid descriptor":
    var lib = ledgerLib()
    lib.asyncApi = badAsyncApi
    discard lib.start(input())
    echo "init ran"

  childCase "null cancel hook":
    var l = started(ledgerLib())
    var hookless = l.api[]
    hookless.requestCancel = nil
    l.api = addr hookless
    let fi = l.submit("wait", wait(1, 200))
    need(not l.cancel(fi), "a null hook was reported as run")
    need(fi.cancelled.load)
    discard l.settle(fi)
    need(fi.exactlyOnce)
    l.stop()

  childCase "flags":
    let l = meterLib()
    need(l.handle.symAddr("logos_meter_module_MODULE_init") != nil)
    need(
      dlsym(rtldDefault, "logos_meter_module_MODULE_init") == nil,
      "the library's symbols are global",
    )
    when defined(macosx):
      # The control: Nim's `loadLib` alone makes them global on macOS.
      doAssert loadLib(getEnv(ledgerVar)) != nil
      need(dlsym(rtldDefault, "logos_ledger_module_MODULE_init") != nil, "no control")

  childCase "failed check":
    addExitProc(
      proc() =
        echo "exit procedures ran"
    )
    need(1 + 1 == 3, "on purpose")

  childCase "exception":
    if getEnv(stateVar).len > 0:
      raise newException(ValueError, "on purpose")

  childCase "dispatch past its deadline":
    let dir = stateDirFor("held")
    var l = started(ledgerLib(), input(stateDir = cstring(dir)), deadlineMs = 500)
    l.api = nil # the confined kit's dispatch waits for its module thread
    discard l.call("probe", probe(19))
    echo "after the call"

  childCase "deferred past its deadline":
    var l = started(ledgerLib(), deadlineMs = 300)
    discard l.call("wait", wait(1, 5000))
    echo "after the call"

  childCase "hang":
    sleep(60_000)

  childCase "abort":
    discard onFreshThread(abortHere, nil)
    echo "returned"

  childCase "refused":
    let dir = stateDirFor("refused")
    writeFile(dir / "route.cmd", repeat("00", 32) & "\na0\n")
    var l = started(ledgerLib(), input(stateDir = cstring(dir)))
    discard l.call("probe", probe(18))
    echo "returned"

  childCase "in flight at destroy":
    var l = started(ledgerLib())
    discard l.submit("wait", wait(1, 3000))
    l.stop(boundMs = 200)
    echo "destroyed"

  childCase "released inside the bound":
    var l = started(ledgerLib())
    let fi = l.submit("wait", wait(1, 300))
    l.stop(boundMs = 10_000)
    need(fi.exactlyOnce)
    echo "destroyed"

  childCase "a long method name":
    var m = started(meterLib())
    let o = m.call("remember_keystore_password", read(1))
    need(o.invocation.methodOf == "remember_keystore_password")
    need(o.invocation.methodLen == 26 and o.invocation.inv.`method`.len == 26)
    need(o.code == ecMethodNotFound, $o.code)
    m.stop()

  childCase "a long response":
    let fi = prepareFake(3, "big", @[1'u8, 2, 3])
    var big = newSeq[byte](3000)
    for i, b in big.mpairs:
      b = byte(i mod 251)
    fi.inv.complete(
      addr fi.inv,
      LogosResult(),
      cast[ptr UncheckedArray[uint8]](addr big[0]),
      csize_t(big.len),
      LogosResponseOwner(),
    )
    need(fi.completes.load == 1 and fi.unchanged)
    big[2500] = big[2500] xor 0xFF
    need(not fi.unchanged, "a change past byte 1024 went unseen")

  childCase "a reused slot":
    let a = prepareFake(4, "get_registry_parameters", newSeq[byte](700))
    need(a.methodLen == 23 and a.paramsLen == 700 and a.inv.paramsCborLen == 700)
    let b = prepareFake(4, "x", @[7'u8, 8])
    need(b == a and b.methodOf == "x" and b.methodLen == 1)
    need(b.paramsLen == 2 and b.params[0] == 7 and b.params[1] == 8)
    need(b.inv.paramsCborLen == 2 and b.inv.`method`.len == 1)

  if caseName().len > 0:
    failCase("no case is named " & caseName())

  # The parent -----------------------------------------------------------------------------

  let
    meterPath = buildKitLibrary("meter_impl.nim", "bpmeter", exports = "meter_module")
    ledgerPath =
      buildKitLibrary("ledger_lib.nim", "bpledger", exports = "ledger_module")
    stateBase = createTempDir("lcn-bypath-", "", scratchBase())

  proc run(name: string, deadlineMs = 120_000): ChildEnd =
    result = runChild(
      name,
      {meterVar: meterPath, ledgerVar: ledgerPath, stateVar: stateBase},
      deadlineMs,
    )
    checkpoint(name & ": " & result.describe)

  proc expired(c: ChildEnd, what: string): bool =
    c.exited and c.status == ExpiredStatus and ("past its deadline: " & what) in c.output and
      "after the call" notin c.output

  suite "logos_sdk/testing/bypath: a library by path, driven as a Module Host drives it (N-5d T1) [IMPL]":
    test "no async API: the dispatch surface; init, the calls and destroy each on a fresh thread; a failure's message":
      let c = run("dispatch")
      check c.passed and "threads: 4" in c.output

    test "a confined kit's valid descriptor: the deferred surface":
      let c = run("deferred")
      check c.passed and "chronos: " in c.output

    test "fakeprovider.onComplete (SDK-2a): unset, nothing runs; set, once per completion, on its thread, after the record":
      check run("completion hook").passed

    test "an invalid descriptor fails the case before init, with no fallback to dispatch (INTERFACE §2.9.2)":
      let c = run("invalid descriptor")
      check c.exited and c.status == FailedStatus
      check "async API descriptor is invalid" in c.output and "init ran" notin c.output

    test "a null cancel hook (INTERFACE l.2068): the flag alone, and the call still ends":
      check run("null cancel hook").passed

    test "the Runtime's flags: the library's symbols are not global after the load":
      check run("flags").passed

    test "a failed check leaves by _exit: no exit procedure runs":
      let c = run("failed check")
      check c.exited and c.status == FailedStatus
      check "on purpose" in c.output and "exit procedures ran" notin c.output

    test "an exception fails the case":
      let c = run("exception")
      check c.exited and c.status == FailedStatus and "ValueError" in c.output

    test "an entry past its deadline leaves at once, without destroy: a blocked dispatch":
      check run("dispatch past its deadline").expired("_MODULE_dispatch of probe")

    test "an entry past its deadline leaves at once, without destroy: a deferred completion":
      check run("deferred past its deadline").expired(
        "the completion and release of wait"
      )

    test "the parent's deadline kills a hung child":
      let c = run("hang", deadlineMs = 500)
      check c.timedOut and c.signal == int(SIGKILL)

    test "an abort on a thread the test image never saw ends the child by SIGABRT":
      let c = run("abort")
      check c.signal == int(SIGABRT) and "returned" notin c.output

    test "kitruntime's stand-in: a Runtime Control operation the library calls from its own thread ends the child by SIGABRT, named on stderr":
      let c = run("refused")
      check c.signal == int(SIGABRT) and "returned" notin c.output
      check "kitruntime: the kit called Runtime Control's " in c.output
      check ", which this stand-in does not serve" in c.output

    test "before destroy: an invocation still in flight past the bound fails the case first":
      let c = run("in flight at destroy")
      check c.exited and c.status == FailedStatus
      check "still in flight" in c.output and "destroyed" notin c.output

    test "before destroy: a release inside the bound is waited for":
      let c = run("released inside the bound")
      check c.passed and "destroyed" in c.output

    test "the fake's sizes: a 26-byte method name, exactly as long":
      check run("a long method name").passed

    test "the fake's sizes: a response past 1024 bytes is compared whole":
      check run("a long response").passed

    test "the fake's sizes: a reused slot holds the new name and request only":
      check run("a reused slot").passed

  removeDir(stateBase)
else:
  import unittest2

  suite "logos_sdk/testing/bypath: a library by path, driven as a Module Host drives it (N-5d T1) [IMPL]":
    test "[IMPL] the by-path harness is POSIX only":
      skip()
