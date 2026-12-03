## lcn-gen's module kit [IMPL]: a module written in Nim (`tests/kit/`) exports
## the INTERFACE §2.6 identity, lifecycle and provider symbols, and an ABI
## caller that knows only those C symbols gets what §2.6-§2.8 promise. Every
## call goes through the exported C functions; their results are checked with
## the ABI caller's own rules (`abi/checks`).

import std/[algorithm, os, osproc, sequtils, strutils, typedthreads]
import unittest2
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, cmap, provider]
from logos_sdk/codegen/callrt import
  arenaBlocks, failArenaAllocation, CallArena, text, release
from logos_sdk/codegen/common_mirrors import
  commonMirrorLayout, logos_invalid_params_reason_t, cIn_logos_invalid_params_reason_t,
  cOut_logos_invalid_params_reason_t
from logos_sdk_common/codegen/sdkroot import SdkImportRoot
import
  logos_sdk_common/testing/[kitruntime, specdata, tunerconfig], ./support/typedharness
import logos_sdk_common/testing/[hosttools, testdirs]
import logos_sdk/testing/generated/meter_module_kit
from logos_sdk/testing/generated/sensor_module_kit import sensorModuleLayout
from logos_sdk/testing/generated/shapes_module_kit import shapesModuleLayout
from logos_sdk/testing/generated/tuner_module_kit import nil
from ./generated/quiet_module_kit import nil
import
  logos_sdk/testing/fixtures/
    [meter_impl, sensor_impl, shapes_impl, tuner_impl, beacon_impl],
  ./kit/[quiet_impl, metrics_only_impl, gauge_impl, tally_impl, idle_impl]
import logos_sdk_common/pins
from logos_sdk/codegen/kitgen import
  KitConfiguration, KitOptions, configurationSet, kitModule, kitSymbols

{.compile("kit/typed_linked.c", "-Werror=incompatible-pointer-types").}

# The exported symbols, as an ABI caller declares them -------------------------------

proc meterName(): cstring {.
  importc: "logos_meter_module_MODULE_name", cdecl, gcsafe, raises: []
.}

proc meterInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_meter_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc meterDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_meter_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc meterCallSurface(
  outLen: ptr csize_t
): ptr uint8 {.
  importc: "logos_meter_module_MODULE_call_surface", cdecl, gcsafe, raises: []
.}

proc meterFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_meter_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc meterDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_meter_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

proc sensorInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_sensor_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc sensorDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_sensor_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc sensorDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_sensor_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

proc sensorFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_sensor_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc shapesInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_shapes_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc shapesDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_shapes_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc tunerInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_tuner_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc tunerApply(
  module: ptr LogosModuleContext, configuration: ptr UncheckedArray[uint8], len: csize_t
): LogosResult {.
  importc: "logos_tuner_module_MODULE_apply_configuration", cdecl, gcsafe, raises: []
.}

proc tunerDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_tuner_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc quietInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_quiet_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc quietDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_quiet_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc beaconInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_beacon_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc beaconDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_beacon_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc beaconDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_beacon_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

# [DECISIONS G339] The INTERFACE l.2833-2840 cases' kits (`tests/kit/`).
proc metricsOnlyName(): cstring {.
  importc: "logos_metrics_only_module_MODULE_name", cdecl, gcsafe, raises: []
.}

proc metricsOnlyInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.
  importc: "logos_metrics_only_module_MODULE_init", cdecl, gcsafe, raises: []
.}

proc metricsOnlyDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_metrics_only_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc metricsOnlyCallSurface(
  outLen: ptr csize_t
): ptr uint8 {.
  importc: "logos_metrics_only_module_MODULE_call_surface", cdecl, gcsafe, raises: []
.}

proc metricsOnlyFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_metrics_only_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc metricsOnlyDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_metrics_only_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

proc metricsOnlySnapshot(
  module: ptr LogosModuleContext, owner: ptr LogosResponseOwner, outCount: ptr uint64
): LogosResult {.
  importc: "logos_metrics_only_module_CALL_metrics_provider_Snapshot",
  cdecl,
  gcsafe,
  raises: []
.}

proc gaugeInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_gauge_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc gaugeDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_gauge_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc gaugeCallSurface(
  outLen: ptr csize_t
): ptr uint8 {.
  importc: "logos_gauge_module_MODULE_call_surface", cdecl, gcsafe, raises: []
.}

proc gaugeFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_gauge_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc gaugeDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_gauge_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

proc tallyInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_tally_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc tallyDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_tally_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc tallyCallSurface(
  outLen: ptr csize_t
): ptr uint8 {.
  importc: "logos_tally_module_MODULE_call_surface", cdecl, gcsafe, raises: []
.}

proc tallyFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_tally_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc tallyDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_tally_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

proc tallySnapshot(
  module: ptr LogosModuleContext, owner: ptr LogosResponseOwner, outCount: ptr uint64
): LogosResult {.
  importc: "logos_tally_module_CALL_metrics_provider_Snapshot",
  cdecl,
  gcsafe,
  raises: []
.}

proc idleName(): cstring {.
  importc: "logos_idle_module_MODULE_name", cdecl, gcsafe, raises: []
.}

proc idleInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.importc: "logos_idle_module_MODULE_init", cdecl, gcsafe, raises: [].}

proc idleDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_idle_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc thLinked(f: ptr ThFns) {.importc: "th_linked", cdecl, gcsafe, raises: [].}
  ## The typed provider functions of the modules linked in, by their header
  ## names (`tests/kit/typed_linked.c`).

# Calling helpers ------------------------------------------------------------------------

proc newMeter(i: LogosModuleInitInput): ptr LogosModuleContext {.gcsafe.} =
  var i = i
  var ctx: ptr LogosModuleContext = nil
  let r = meterInit(addr i, addr ctx)
  doAssert checkOutcome(r, contextShape(ctx)).isOk, "meter init failed"
  ctx

proc newInstance(
    init: proc(
      input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
    ): LogosResult {.cdecl, gcsafe, raises: [].}
): ptr LogosModuleContext {.gcsafe.} =
  ## An instance of a module without events.
  var i = input(publish = false)
  let r = init(addr i, addr result)
  doAssert checkOutcome(r, contextShape(result)).isOk, "init failed"

proc meterCall(
    ctx: ptr LogosModuleContext, bare: string, params: openArray[byte]
): Call {.gcsafe.} =
  call(meterDispatch, meterFree, ctx, bare, params)

proc read(channel: uint32): seq[byte] =
  encode(MeterReadRequest(channel: channel)).get

proc decoded(c: Call): MeterReadResponse =
  MeterReadResponse.decode(c.response).get

template withInstance(ctx: ptr LogosModuleContext, T: typedesc, name, body: untyped) =
  ## The author's instance behind a kit context (white-box: tests only),
  ## borrowed: the kit's `GC_ref` keeps it alive.
  block:
    let name {.cursor.} = cast[T](instanceOf(ctx))
    body

proc configInput(
    value: seq[byte],
    revision = 1'u64,
    schemaRoot = tuner_module_kit.configurationRoots.schemaRoot,
    model = CommitmentModelId,
): seq[byte] =
  ## One `logos.module_configuration.configuration_input` for the tuner kits.
  encodeCbor(
    cborMap(
      (cbor("value"), cbor(value)),
      (
        cbor("schema_commitment"),
        cborMap(
          (cbor("commitment_model"), cbor(model)),
          (cbor("schema_root"), cbor(schemaRoot)),
          (
            cbor("schema_subtree_root"),
            cbor(tuner_module_kit.configurationRoots.subtreeRoot),
          ),
          (cbor("hash_profile"), cbor(HashProfileId)),
          (cbor("hash_suite"), cbor(HashSuiteId)),
        ),
      ),
      (cbor("value_revision"), cbor(revision)),
    )
  )

proc initWith(
    init: proc(
      input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
    ): LogosResult {.cdecl, gcsafe, raises: [].},
    configuration: seq[byte],
    ctx: var ptr LogosModuleContext,
): AbiCheck =
  ## `_MODULE_init` with `configuration` (none when empty), as the ABI caller
  ## reads its result.
  var i = input(configuration = configuration)
  ctx = nil
  checkOutcome(init(addr i, addr ctx), contextShape(ctx))

proc applyWith(ctx: ptr LogosModuleContext, configuration: seq[byte]): AbiCheck =
  let r =
    if configuration.len == 0:
      tunerApply(ctx, nil, 0)
    else:
      tunerApply(
        ctx,
        cast[ptr UncheckedArray[uint8]](unsafeAddr configuration[0]),
        csize_t(configuration.len),
      )
  readStatus(r)

func names(table: seq[(string, pointer)]): seq[string] =
  for (n, _) in table:
    result.add(n)

# Tests ------------------------------------------------------------------------------------

suite "ifc.kit: module identity and the call surface (INTERFACE §2.6) [IMPL]":
  test "[IFC-0194] [IFC-0195] [IFC-0224] [IFC-0262] the module name is one static string":
    let a = meterName()
    check $a == "meter_module"
    check meterName() == a # the same static storage on every call
    let ctx = newMeter(input())
    check meterName() == a # an instance changes nothing
    meterDestroy(ctx)

  test "[IFC-0198] [IFC-0199] [IFC-0233] [IFC-0262] the call surface is the binding's descriptor, the same bytes every call":
    var n1, n2: csize_t
    let p1 = meterCallSurface(addr n1)
    let ctx = newMeter(input())
    let p2 = meterCallSurface(addr n2)
    meterDestroy(ctx)
    check p1 == p2 and n1 == n2 and n1 > 0
    let bytes = @(cast[ptr UncheckedArray[uint8]](p1).toOpenArray(0, int(n1) - 1))
    let b = acceptBinding(
      "meter_module", Opt.some(mirror("IFC/3.9.1.module.cddl")), [], []
    ).get
    check bytes == callSurfaceDescriptor(b).get
    let accepted = acceptCallSurfaceDescriptor(bytes, $meterName())
    check accepted.isOk

suite "ifc.kit: lifecycle (INTERFACE §2.6) [IMPL]":
  test "[IFC-0196] [IFC-0197] [IFC-0211] [IFC-0212] [RUN-0074] each initialization returns a distinct context; destroy runs the author's hook":
    let before = destroyed.load
    let a = newMeter(input())
    let b = newMeter(input())
    check a != nil and b != nil and a != b
    check instanceOf(a) != instanceOf(b)
    meterDestroy(a)
    meterDestroy(b)
    check destroyed.load == before + 2

  test "[IFC-0217] [IFC-0218] [IFC-0219] the state directory and configuration are copied, not retained":
    var dir = "/var/lib/meter"
    let ctx = newMeter(input(stateDir = cstring(dir)))
    dir[1] = 'X'
    withInstance(ctx, Meter, m):
      check m.stateDir == Opt.some("/var/lib/meter")
      check m.configuration.isNone
    meterDestroy(ctx)
    # A configured kit copies the configuration it checked (DECISIONS I87).
    var config = configInput(tunerValue("radio-3"))
    var expected = config # a refc `let` would share the buffer (I87)
    var i = input(configuration = config)
    var t: ptr LogosModuleContext
    check checkOutcome(tunerInit(addr i, addr t), contextShape(t)).isOk
    config[^1] = config[^1] xor 1
    withInstance(t, Tuner, m):
      check m.station == "radio-3"
    tunerDestroy(t)
    check expected != config

  test "[IFC-0222] a failed initialization returns a nonzero code and a null context":
    let notOneValue = @[0xFF'u8] # a break code: not one CBOR value
    # `input` borrows the state directory, so it outlives each call.
    var refusing = "/refuse" # the author refuses this state directory
    var i = input(stateDir = cstring(refusing))
    var ctx = cast[ptr LogosModuleContext](addr rcState) # not null on purpose
    var r = meterInit(addr i, addr ctx)
    check ctx == nil
    let st = checkOutcome(r, contextShape(ctx))
    check st.isErr and st.error.code == ecModule
    check st.error.message == Opt.some("the state directory says no")
    i = input()
    i.abiVersion = 1 # [SPEC INTERFACE §5.2] an older input
    r = meterInit(addr i, addr ctx)
    check ctx == nil and
      checkOutcome(r, contextShape(ctx)).error.code == ecVersionMismatch
    i = input()
    i.runtimeControl = nil
    r = meterInit(addr i, addr ctx)
    check ctx == nil and checkOutcome(r, contextShape(ctx)).error.code == ecModule
    i = input(configuration = notOneValue)
    r = meterInit(addr i, addr ctx)
    check ctx == nil and checkOutcome(r, contextShape(ctx)).error.code == ecInvalidParams

suite "ifc.kit: configuration (CONFIG §2, §6, §8; DECISIONS I87) [IMPL]":
  test "[CFG-0017] [CFG-0068] [CFG-0069] [CFG-0070] the kit embeds the commitment recomputed from its document; init gives the author the typed value and its revision":
    let (schemaRoot, subtreeRoot) = rootsOf(tunerDocument, TunerRoot)
    for roots in [
      tuner_module_kit.configurationRoots, quiet_module_kit.configurationRoots
    ]:
      check @(roots.schemaRoot) == schemaRoot
      check @(roots.subtreeRoot) == subtreeRoot
    check tuner_module_kit.configurationRoot == TunerRoot
    check tuner_module_kit.liveReconfiguration
    check not quiet_module_kit.liveReconfiguration
    var ctx: ptr LogosModuleContext
    check initWith(tunerInit, configInput(tunerValue("radio-7", 9), 4), ctx).isOk
    withInstance(ctx, Tuner, t):
      check t.station == "radio-7" and t.volume == 9'u32 and t.revision == 4
    tunerDestroy(ctx)
    let before = quietInits.load
    check initWith(quietInit, configInput(tunerValue("q", 3), 1), ctx).isOk
    check quietInits.load == before + 1
    withInstance(ctx, Quiet, q):
      check q.volume == 3'u32 and q.revision == 1
    quietDestroy(ctx)

  test "[CFG-0068] [CFG-0069] [CFG-0070] another commitment is VERSION_MISMATCH before the value is read; input that is not a configuration_input, or a value outside the schema, is INVALID_PARAMS; no author code runs":
    let before = quietInits.load
    var ctx: ptr LogosModuleContext
    var other = tuner_module_kit.configurationRoots.schemaRoot
    other[0] = other[0] xor 1
    for bad in [
      configInput(tunerValue(), schemaRoot = other),
      configInput(tunerValue(), model = "logos.commitment-model.2026-09"),
      # The commitment is checked first: the value is never read.
      configInput(@[0xFF'u8], schemaRoot = other),
    ]:
      let st = initWith(quietInit, bad, ctx)
      check st.isErr and st.error.code == ecVersionMismatch and ctx == nil
    for bad in [
      configInput(encodeCbor(cbor(1'u64))), # not a tuner.config
      configInput(encodeCbor(cborMap((cbor("station"), cbor("x"))))),
      configInput(@[0x18'u8, 0x01]), # not deterministic
      tunerValue(), # a value, not a configuration_input
      encodeCbor(cborMap((cbor("value"), cbor(tunerValue())))),
    ]:
      let st = initWith(quietInit, bad, ctx)
      check st.isErr and st.error.code == ecInvalidParams and ctx == nil
    check quietInits.load == before
    # The author's own refusal comes after the checks.
    let st = initWith(tunerInit, configInput(tunerValue("broken")), ctx)
    check st.isErr and st.error.code == ecModule and ctx == nil
    check st.error.message == Opt.some("the tuner is broken")

  test "[CFG-0063] [IMPL] a configured kit given no configuration, and an unconfigured kit given one, are INVALID_PARAMS before any author code":
    let before = quietInits.load
    var ctx: ptr LogosModuleContext
    var st = initWith(quietInit, @[], ctx)
    check st.isErr and st.error.code == ecInvalidParams and ctx == nil
    check quietInits.load == before
    st = initWith(meterInit, configInput(tunerValue()), ctx)
    check st.isErr and st.error.code == ecInvalidParams and ctx == nil

  test "[CFG-0096] [CFG-0097] [CFG-0098] apply_configuration runs the same checks, then the author's hook: OK once the new value governs, the author's failure with the old value in force":
    var ctx: ptr LogosModuleContext
    check initWith(tunerInit, configInput(tunerValue("a"), 1), ctx).isOk
    check applyWith(ctx, configInput(tunerValue("b", 7), 2)).isOk
    withInstance(ctx, Tuner, t):
      check t.station == "b" and t.volume == 7'u32 and t.applied.load == 1
    let refused = applyWith(ctx, configInput(tunerValue("refuse"), 3))
    check refused.isErr and refused.error.code == ecModule
    check refused.error.message == Opt.some("the tuner refuses")
    var other = tuner_module_kit.configurationRoots.schemaRoot
    other[0] = other[0] xor 1
    let mismatch = applyWith(ctx, configInput(tunerValue("c"), 3, schemaRoot = other))
    check mismatch.isErr and mismatch.error.code == ecVersionMismatch
    let invalid = applyWith(ctx, configInput(encodeCbor(cbor(1'u64)), 3))
    check invalid.isErr and invalid.error.code == ecInvalidParams
    let absent = applyWith(ctx, @[])
    check absent.isErr and absent.error.code == ecInvalidParams
    withInstance(ctx, Tuner, t):
      check t.station == "b" and t.applied.load == 1
    tunerDestroy(ctx)
    # [SPEC RUNTIME §2.3, §13.3] Only a live kit registers the hook.
    check "logos_tuner_module_MODULE_apply_configuration" in
      tunerModuleStaticSymbols().names
    check "logos_quiet_module_MODULE_apply_configuration" notin
      quietModuleStaticSymbols().names
    check quietModuleStaticSymbols().names.len == 3

  test "[CFG-0071] checkConfigurationInput gives a handwritten module the same checks":
    let schema = loadSchema(tunerDocument, [], [])
    let roots = tuner_module_kit.configurationRoots
    let (v, revision) = checkConfigurationInput(
      configInput(tunerValue("hand", 2), 9), roots, schema, TunerRoot
    ).tryGet
    check revision == 9
    check v.lookup("station").get.getText == Opt.some("hand")
    var other = roots
    other.subtreeRoot[31] = other.subtreeRoot[31] xor 1
    check checkConfigurationInput(configInput(tunerValue()), other, schema, TunerRoot).error.code ==
      ecVersionMismatch
    check checkConfigurationInput(
      configInput(tunerValue()), roots, schema, "tuner.station"
    ).error.code == ecInvalidParams

  test "[CFG-0019] [IMPL] generation: a root that is not a type of its schema, a schema that is not supporting and a Nim name shared with the module are errors":
    let module = acceptContractSet(readFile(fixtureDir / "tuner_module.cddl")).tryGet
    let config = configurationSet(tunerDocument).tryGet
    proc kit(c: ContractSet, root: string): Result[string, string] =
      kitModule(
        module,
        KitOptions(
          importPrefix: SdkImportRoot,
          configuration: Opt.some(KitConfiguration(set: c, root: root)),
        ),
      )

    check kit(config, TunerRoot).isOk
    check kit(config, "tuner.nothing").error ==
      "the configuration root tuner.nothing is not a type of its schema"
    check configurationSet(readFile(fixtureDir / "tuner_module.cddl")).error ==
      "the configuration schema is not a supporting schema"
    let clash = configurationSet("radio.band = { x: uint32 }\n").tryGet
    check "have one Nim name, RadioBand" in kit(clash, "radio.band").error

suite "ifc.kit: dispatch (INTERFACE §2.6, §2.7, §4.5, App A.3) [IMPL]":
  test "[IFC-0201] [IFC-0672] [IFC-0256] [IFC-0263] a call returns one response map that the instance's free releases":
    let ctx = newMeter(input())
    let c = meterCall(ctx, "read", read(4))
    check c.status.isOk
    check c.response == diag("{\"label\": \"ch4\", \"reading\": {\"value\": 40}}")
    check c.decoded.reading.value == 40
    meterFree(ctx, nil) # a no-op
    withInstance(ctx, Meter, m):
      check m.reads.load == 1
    meterDestroy(ctx)

  test "[IFC-0250] [IFC-0977] [IFC-0978] the module dispatch layer repeats the validation: a rejected request never reaches the handler and leaves the outputs null":
    let ctx = newMeter(input())
    check meterCall(ctx, "write", read(1)).code == ecMethodNotFound
    check meterCall(ctx, "schema", diag("{}")).code == ecMethodNotFound # App A.3
    let malformed = meterCall(ctx, "read", @[0xA1'u8])
    check malformed.code == ecInvalidParams
    check malformed.status.error.detail ==
      Opt.some(invalidParamsDetail(iprMalformedCbor))
    let nondet = meterCall(
      ctx,
      "read",
      @[0xA1'u8, 0x67] & @(toOpenArrayByte("channel", 0, 6)) & @[0x18'u8, 0x04],
    )
    check nondet.code == ecInvalidParams
    check nondet.status.error.detail ==
      Opt.some(invalidParamsDetail(iprNonDeterministicCbor))
    let mismatch = meterCall(ctx, "read", diag("{\"channel\": \"four\"}"))
    check mismatch.code == ecInvalidParams
    check mismatch.status.error.detail ==
      Opt.some(invalidParamsDetail(iprSchemaMismatch, Opt.some(@[cbor("channel")])))
    check meterCall(ctx, "read", []).code == ecInvalidParams
    withInstance(ctx, Meter, m):
      check m.reads.load == 0
    meterDestroy(ctx)

  test "a handler's failure, an invalid response and an invalid failure":
    let ctx = newMeter(input())
    let failed = meterCall(ctx, "read", read(13))
    check failed.code == ecModule
    check failed.status.error.message == Opt.some("channel 13 is broken")
    let invalid = meterCall(ctx, "read", read(14)) # label outside 1..64 bytes
    check invalid.code == ecModule
    check invalid.response.len == 0
    let bogus = meterCall(ctx, "read", read(16)) # a failure with code OK
    check bogus.code == ecModule
    check bogus.status.error.message.isNone
    meterDestroy(ctx)

  test "[IFC-0206] a module with _implements dispatches its own and its interface's methods":
    var i = input(publish = false)
    var ctx: ptr LogosModuleContext = nil
    check checkOutcome(sensorInit(addr i, addr ctx), contextShape(ctx)).isOk
    let snap0 = call(sensorDispatch, sensorFree, ctx, "snapshot", diag("{}"))
    check snap0.status.isOk and snap0.response == diag("{\"count\": 0}")
    let conf = call(
      sensorDispatch,
      sensorFree,
      ctx,
      "configure",
      diag("{\"settings\": {\"kind\": \"sensor\", \"limit\": 9}}"),
    )
    check conf.status.isOk and conf.response == diag("{}")
    check call(
      sensorDispatch,
      sensorFree,
      ctx,
      "configure",
      diag("{\"settings\": {\"kind\": \"meter\", \"limit\": 9}}"),
    ).code == ecInvalidParams # the literal `kind`
    let snap1 = call(sensorDispatch, sensorFree, ctx, "snapshot", diag("{}"))
    check snap1.response == diag("{\"count\": 1}")
    withInstance(ctx, Sensor, sensor):
      check sensor.limit.load == 9
    sensorDestroy(ctx)

  test "[IFC-0204] a provider with one event and no method answers every dispatch METHOD_NOT_FOUND, its outputs null and zero (INTERFACE §2.6 l.1534)":
    var i = input()
    var ctx: ptr LogosModuleContext = nil
    check checkOutcome(beaconInit(addr i, addr ctx), contextShape(ctx)).isOk
    let names = [
      cstring("beacon.flashed_event"), # the event, by its identifier
      cstring("flashed"),
      cstring("schema"), # App A.3: never the kit's
      cstring(""),
      cstring("read"),
      nil,
    ]
    var payloads = @[newSeq[byte](), diag("{}"), diag("{\"count\": 1}"), @[0xFF'u8]]
    for name in names:
      for p in payloads.mitems:
        var buf: ptr UncheckedArray[uint8] = nil
        var len: csize_t = 0
        let params =
          if p.len == 0:
            nil
          else:
            cast[ptr UncheckedArray[uint8]](addr p[0])
        let r = beaconDispatch(ctx, name, params, csize_t(p.len), addr buf, addr len)
        check buf == nil and len == 0
        check checkOutcome(r, bufferShape(buf, len)).error.code == ecMethodNotFound
    beaconDestroy(ctx)

var contextUses: Atomic[int] ## operations through `countedVtable`'s context

proc countedCaller(
    invocation: ptr LogosInvocationContext, outCaller: ptr LogosCallerView
): LogosResult {.cdecl, gcsafe, raises: [].} =
  contextUses += 1
  callerOp(invocation, outCaller)

proc countedCancelled(
    invocation: ptr LogosInvocationContext
): bool {.cdecl, gcsafe, raises: [].} =
  contextUses += 1
  cancelledOp(invocation)

proc countedPublish(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  contextUses += 1
  scopedPublishOp(invocation, eventName, cborData, cborDataLen)

var countedVtable = LogosInvocationContextVtable(
  abiVersion: 1,
  structSize: csize_t(sizeof(LogosInvocationContextVtable)),
  caller: countedCaller,
  isCancelled: countedCancelled,
  publish: countedPublish,
)

suite "ifc.kit: events and the invocation context (INTERFACE §2.5, §2.9.3, App A.4) [IMPL]":
  test "[IFC-0220] [IFC-0522] a typed publish helper encodes the event; a null callback is never called":
    ## A module whose call surface declares events refuses a null callback at
    ## `_MODULE_init` (`checkInitInput`), so the kit never holds one it could
    ## call; a module without events has no publish helper at all.
    withLock publishedLock:
      published.setLen(0)
    let ctx = newMeter(input())
    check meterCall(ctx, "read", read(15)).status.isOk
    withLock publishedLock:
      check published == @[("meter.changed_event", diag("{\"value\": 150}"), "plain")]
      published.setLen(0)
    meterDestroy(ctx)
    var i = input(publish = false)
    var quiet: ptr LogosModuleContext = nil
    let r = meterInit(addr i, addr quiet)
    check quiet == nil and checkOutcome(r, contextShape(quiet)).error.code == ecModule
    var si = input(publish = false)
    var sensor: ptr LogosModuleContext = nil
    check checkOutcome(sensorInit(addr si, addr sensor), contextShape(sensor)).isOk
    sensorDestroy(sensor)
    withLock publishedLock:
      check published.len == 0

  test "[TXT-0061] [TXT-0568] [RUN-0242] the typed publish helper returns the callback's result":
    ## [SPEC INTERFACE App A.4 l.4113; RUNTIME §7.3] `meter` channel 15 returns
    ## its publish helper's failure as the read's; a code outside the shared
    ## registry is MODULE_ERROR (§5.1).
    let ctx = newMeter(input())
    publishResult.store(int32(ord(ecInvalidParams)))
    let refused = meterCall(ctx, "read", read(15))
    check refused.code == ecInvalidParams
    publishResult.store(42)
    check meterCall(ctx, "read", read(15)).code == ecModule
    publishResult.store(int32(ord(ecOk)))
    check meterCall(ctx, "read", read(15)).status.isOk
    meterDestroy(ctx)
    withLock publishedLock:
      check published.len == 3
      published.setLen(0)

  test "the caller, cancellation and scoped publication come from the current invocation":
    withLock publishedLock:
      published.setLen(0)
    let ctx = newMeter(input())
    check meterCall(ctx, "read", read(17)).code == ecNotReady # no provider entry
    var invocation =
      LogosInvocationContext(vtable: addr contextVtable, state: addr contextState)
    activeContext = addr invocation
    cancelled.store(true)
    let c = meterCall(ctx, "read", read(17))
    activeContext = nil
    cancelled.store(false)
    check c.status.isOk
    check c.decoded.label == consumerId
    check c.decoded.reading.label == Opt.some(runtimeId)
    check c.decoded.reading.value == 1 # cancelled
    withLock publishedLock:
      check published == @[("meter.changed_event", diag("{\"value\": 170}"), "scoped")]
      published.setLen(0)
    meterDestroy(ctx)

  test "[IFC-0776] the kit keeps no context `current` returned once its provider entry ends":
    withLock publishedLock:
      published.setLen(0)
    let ctx = newMeter(input())
    var invocation =
      LogosInvocationContext(vtable: addr countedVtable, state: addr contextState)
    contextUses.store(0)
    activeContext = addr invocation
    let c = meterCall(ctx, "read", read(17))
    activeContext = nil
    check c.status.isOk and c.decoded.label == consumerId
    let during = contextUses.load
    check during >= 3 # its caller, its scoped publication and its cancellation
    # The next entry has no current context: NOT_READY, and the earlier one is
    # never reached again.
    check meterCall(ctx, "read", read(17)).code == ecNotReady
    check meterCall(ctx, "read", read(17)).code == ecNotReady
    check contextUses.load == during
    withLock publishedLock:
      check published.len == 1 # the first entry's only
      published.setLen(0)
    meterDestroy(ctx)
    check contextUses.load == during

# Concurrency ---------------------------------------------------------------------------

const
  workers = 4
  rounds = 150

var
  sharedMeter: ptr LogosModuleContext
  concurrentFailures: Atomic[int]

proc worker(id: int) {.thread.} =
  ## Calls on one shared context from several threads at once (§2.8), plus the
  ## context-free symbols and an instance of the thread's own.
  let own = newMeter(input())
  for i in 0 ..< rounds:
    let channel = uint32(100 + id * rounds + i)
    let c = meterCall(sharedMeter, "read", read(channel))
    if c.status.isErr or
        MeterReadResponse.decode(c.response).get.label != "ch" & $channel:
      concurrentFailures += 1
    let f = meterCall(sharedMeter, "read", read(13))
    if f.status.isOk or f.status.error.message != Opt.some("channel 13 is broken"):
      concurrentFailures += 1
    if $meterName() != "meter_module":
      concurrentFailures += 1
    var n: csize_t
    if meterCallSurface(addr n) == nil or n == 0:
      concurrentFailures += 1
    if meterCall(own, "read", read(1)).status.isErr:
      concurrentFailures += 1
  meterDestroy(own)

suite "ifc.kit: concurrency (INTERFACE §2.7, §2.8) [IMPL]":
  test "[IFC-0259] [IFC-0265] [IFC-0266] [IFC-0267] [IFC-0268] [IFC-0269] [IFC-0271] [IFC-0272] [IFC-0273] [IFC-0274] [IFC-0286] calls on one context from several threads at once":
    sharedMeter = newMeter(input())
    var threads: array[workers, Thread[int]]
    for i in 0 ..< workers:
      createThread(threads[i], worker, i)
    joinThreads(threads)
    check concurrentFailures.load == 0
    withInstance(sharedMeter, Meter, m):
      check m.reads.load == workers * rounds * 2
    meterDestroy(sharedMeter)

# Typed provider functions ------------------------------------------------------------------

var linked: ThFns
thLinked(addr linked)

template shapesCalls(ctx: ptr LogosModuleContext): int =
  var n: int
  withInstance(ctx, Shapes, s):
    n = s.calls.load
  n

suite "ifc.kit: typed provider functions (INTERFACE §2.3, §2.4, §2.7.1) [IMPL]":
  test "the harness's Nim mirrors have its C structs' sizes":
    check harnessMatches()

  test "[IFC-0164] [IFC-0203] [IFC-0648] [IFC-0676] [IFC-0677] [IFC-0690] a typed call reads C inputs and writes complete C outputs its owner holds":
    let ctx = newMeter(input())
    let base = arenaBlocks()
    var t = typedRead(linked, ctx, 4, keep = true)
    check t.status.isOk
    check t.text == "label=\"ch4\" reading=(absent,40)"
    check t.owned and ownerValid(t.owner)
    check arenaBlocks() > base
    clear(t.owner)
    check arenaBlocks() == base
    check meterCall(ctx, "read", read(4)).decoded.label == "ch4" # the same handler
    withInstance(ctx, Meter, m):
      check m.reads.load == 2
    meterDestroy(ctx)

  test "[IFC-0161] [IFC-0162] a failure leaves the owner and every output as the caller set them":
    let ctx = newMeter(input())
    let base = arenaBlocks()
    let failed = typedRead(linked, ctx, 13)
    check failed.code == ecModule and failed.untouched
    check failed.message == "channel 13 is broken"
    let invalid = typedRead(linked, ctx, 14) # label outside 1..64 bytes
    check invalid.code == ecModule and invalid.untouched
    let bogus = typedRead(linked, ctx, 16) # a failure with code OK
    check bogus.code == ecModule and bogus.untouched
    check arenaBlocks() == base
    meterDestroy(ctx)

  test "[IFC-0045] [IFC-0141] [IFC-0650] [IFC-0689] the primary and the implemented interface's methods; an empty response's empty owner":
    let ctx = newInstance(sensorInit)
    let conf = typedConfigure(linked, ctx, "sensor", 9)
    check conf.status.isOk and not conf.owned
    let wrong = typedConfigure(linked, ctx, "meter", 9) # the literal `kind`
    check wrong.code == ecInvalidParams and wrong.untouched
    let snap = typedSnapshot(linked, ctx)
    check snap.status.isOk and not snap.owned
    check snap.text == "count=1"
    let viaDispatch = call(sensorDispatch, sensorFree, ctx, "snapshot", diag("{}"))
    check viaDispatch.response == diag("{\"count\": 1}") # one instance behind both
    withInstance(ctx, Sensor, sensor):
      check sensor.limit.load == 9
    sensorDestroy(ctx)
    let shapes = newInstance(shapesInit)
    let ping = typedPing(linked, shapes)
    check ping.status.isOk and not ping.owned
    withInstance(shapes, Shapes, s):
      check s.pings.load == 1
    shapesDestroy(shapes)

  test "[IFC-0137] [IFC-0636] [IFC-0910] every C shape converts in both directions":
    let ctx = newInstance(shapesInit)
    let base = arenaBlocks()
    let full = typedReflect(linked, ctx, rvFull)
    check full.status.isOk and full.same and full.owned
    check full.text == fullReflect
    let deep = typedReflect(linked, ctx, rvDeep)
    check deep.status.isOk and deep.same
    check deep.text.count("left=") == 99 and "g=value:true" in deep.text
    let absent = typedReflect(linked, ctx, rvAbsent)
    check absent.status.isOk and absent.same
    for part in [
      " g=[5] ", " h=absent ", " q=absent ", " u={kids=[] tag=\"leaf\"} ",
      " v=(true,absent) ",
    ]:
      check part in absent.text
    let empty = typedReflect(linked, ctx, rvEmpty)
    check empty.status.isOk and empty.same # empty outputs point to storage
    for part in [" e=[] f=[] g=[3,4] ", " r=[] s=h'' t=[] u={kids=[] "]:
      check part in empty.text
    let numbers = typedReflect(linked, ctx, rvNumbers)
    check numbers.status.isOk and numbers.same
    for part in [
      " b=-9223372036854775808 ", " g=value:18446744073709551615 ",
      " m=-128 n=0 o=4294967295 p=0 ",
    ]:
      check part in numbers.text
    for t in [full, deep, absent, empty, numbers]:
      check t.text.endsWith(" empty=0/0")
    check shapesCalls(ctx) == 5
    check arenaBlocks() == base
    shapesDestroy(ctx)

  test "[IFC-0139] [IFC-0140] [IFC-0141] [IFC-0636] an input without a canonical value is INVALID_PARAMS and never reaches the handler":
    let ctx = newInstance(shapesInit)
    for v in [
      rvNullText, rvBadKind, rvNullList, rvBadUtf8, rvLongName, rvWrongLiteral, rvCycle,
      rvNullArray, rvNullBytes, rvNullRecursive, rvBadCode, rvNullStruct, rvTooDeep,
      rvBadEntry,
    ]:
      let t = typedReflect(linked, ctx, v)
      checkpoint $v & ": " & t.message
      check t.code == ecInvalidParams and t.untouched
    for v in [pvBadKind, pvNull, pvWrongTag]:
      let t = typedPick(linked, ctx, v)
      checkpoint $v & ": " & t.message
      check t.code == ecInvalidParams and t.untouched
    check shapesCalls(ctx) == 0
    shapesDestroy(ctx)

  test "[IFC-0925] [IFC-0926] [IFC-0927] [IFC-0928] [IFC-0929] the payload depth limit holds for typed inputs, on a thread with 512 KiB of stack [IMPL]":
    ## The converters and the dispatch codecs keep their frames on the heap, so
    ## a provider entry at the limit fits in a macOS or iOS secondary thread's
    ## default stack (I79).
    let ctx = newInstance(shapesInit)
    let base = arenaBlocks()
    let deepest = typedReflectOnStack(linked, ctx, rvDeepest, 512 * 1024)
    check deepest.status.isOk and deepest.same
    check deepest.text.count("left=") == 1021
    for v in [rvTooDeep, rvCycle]:
      let t = typedReflectOnStack(linked, ctx, v, 512 * 1024)
      check t.code == ecInvalidParams and t.untouched
      check t.status.error.detail.isNone
    check shapesCalls(ctx) == 1
    check arenaBlocks() == base
    shapesDestroy(ctx)

  test "a handler's failure and a response outside its schema":
    let ctx = newInstance(shapesInit)
    let fails = typedReflect(linked, ctx, rvFails)
    check fails.code == ecModule and fails.untouched and fails.message == "thirteen"
    let bad = typedReflect(linked, ctx, rvBadResponse)
    check bad.code == ecModule and bad.untouched
    check shapesCalls(ctx) == 2
    shapesDestroy(ctx)

  test "a null module, owner or output is refused before the handler [IMPL]":
    let ctx = newInstance(shapesInit)
    for v in [rvNullOutput, rvNullOwner]:
      let t = typedReflect(linked, ctx, v)
      check t.code == ecModule and t.untouched
    check typedPing(linked, nil).code == ecModule
    check shapesCalls(ctx) == 0
    withInstance(ctx, Shapes, s):
      check s.pings.load == 0
    shapesDestroy(ctx)

  test "[IFC-0425] a choice-valued request and response, including a schema-defined miss":
    let ctx = newInstance(shapesInit)
    let byId = typedPick(linked, ctx, pvId)
    check byId.status.isOk and byId.owned
    check byId.text == "found=true entry=file{kind=\"file\" path=\"/id/5\"}"
    let missing = typedPick(linked, ctx, pvMissing)
    check missing.status.isOk and not missing.owned
    check missing.text == "found=false"
    let byName = typedPick(linked, ctx, pvName)
    check byName.status.isOk
    check byName.text ==
      "found=true entry=dir{kind=\"dir\" path=\"/nm\" entries=[\"nm\",\"nm\"]}"
    shapesDestroy(ctx)

  test "[IFC-0162] an allocation failure anywhere in the response rolls it back":
    let ctx = newInstance(shapesInit)
    let base = arenaBlocks()
    var n = 1
    while n <= 500:
      failArenaAllocation(n)
      let t = typedReflect(linked, ctx, rvFull)
      failArenaAllocation(0)
      if t.status.isOk:
        check t.same
        break
      checkpoint "allocation " & $n & ": " & t.message
      check t.code == ecModule and t.untouched
      check "out of memory" in t.message
      check arenaBlocks() == base
      inc n
    check n > 20 and n <= 500 # every allocation of a full response failed once
    check arenaBlocks() == base
    shapesDestroy(ctx)

  test "a text with U+0000 has no canonical C value":
    var a: CallArena
    check a.text("a\0b").isErr
    check a.text("ab").isOk
    a.release()

  test "[IFC-0675] [IFC-0678] [IFC-0685] [IFC-0686] [IFC-0688] [IFC-0692] the owner keeps the response readable until cleared and frees only its own storage":
    let ctx = newInstance(shapesInit)
    let base = arenaBlocks()
    let t = typedReflectCleared(linked, ctx)
    check t.status.isOk and t.same
    check t.text & " empty=0/0" == fullReflect
    check arenaBlocks() == base
    shapesDestroy(ctx)

  test "[IFC-0649] [IFC-0694] distinct owners are released concurrently on threads other than the call's":
    const owners = 40
    let ctx = newInstance(shapesInit)
    let base = arenaBlocks()
    var held = newSeq[LogosResponseOwner](owners)
    for i in 0 ..< owners:
      let t =
        typedReflect(linked, ctx, if i mod 2 == 0: rvFull else: rvDeep, keep = true)
      check t.status.isOk
      held[i] = t.owner
    check arenaBlocks() > base

    proc releaser(args: (ptr UncheckedArray[LogosResponseOwner], int)) {.thread.} =
      for i in 0 ..< 10:
        clear(args[0][args[1] * 10 + i])

    var threads:
      array[owners div 10, Thread[(ptr UncheckedArray[LogosResponseOwner], int)]]
    let all = cast[ptr UncheckedArray[LogosResponseOwner]](addr held[0])
    for k in 0 ..< threads.len:
      createThread(threads[k], releaser, (all, k))
    joinThreads(threads)
    check arenaBlocks() == base
    shapesDestroy(ctx)

const typedRounds = 60

var
  sharedShapes: ptr LogosModuleContext
  typedFailures: Atomic[int]

proc typedWorker(id: int) {.thread.} =
  for i in 0 ..< typedRounds:
    let full = typedReflect(linked, sharedShapes, rvFull)
    if not (full.status.isOk and full.same):
      typedFailures += 1
    let pick = typedPick(linked, sharedShapes, pvName)
    if not pick.status.isOk or "\"/nm\"" notin pick.text:
      typedFailures += 1
    let bad = typedReflect(linked, sharedShapes, rvNullText)
    if bad.code != ecInvalidParams or not bad.untouched:
      typedFailures += 1
    let channel = uint32(1000 + id * typedRounds + i)
    let r = typedRead(linked, sharedMeter, channel)
    if not r.status.isOk or
        r.text != "label=\"ch" & $channel & "\" reading=(absent," & $(channel * 10) & ")":
      typedFailures += 1

suite "ifc.kit: typed calls on shared contexts (INTERFACE §2.7.1, §2.8) [IMPL]":
  test "[IFC-0265] [IFC-0694] typed calls on one context from several threads at once":
    sharedShapes = newInstance(shapesInit)
    sharedMeter = newMeter(input())
    let base = arenaBlocks()
    var threads: array[workers, Thread[int]]
    for i in 0 ..< workers:
      createThread(threads[i], typedWorker, i)
    joinThreads(threads)
    check typedFailures.load == 0
    check arenaBlocks() == base
    check shapesCalls(sharedShapes) == workers * typedRounds * 2
    shapesDestroy(sharedShapes)
    meterDestroy(sharedMeter)

# Layout --------------------------------------------------------------------------------------

proc cCompiler(): string =
  result = getEnv("CC")
  for name in ["cc", "gcc", "clang"]:
    if result.len == 0:
      result = findExe(name)

proc cExpr(key: string): string =
  ## A layout fact's key (`T`, `T@align`, `T.m`, `T.m@size`) as a C expression.
  if key.endsWith("@align"):
    return "_Alignof(" & key[0 ..^ 7] & ")"
  let dot = key.find('.')
  if dot < 0:
    return "sizeof(" & key & ")"
  let (t, m) = (key[0 ..< dot], key[dot + 1 .. ^1])
  if m.endsWith("@size"):
    "sizeof(((" & t & "*)0)->" & m[0 ..^ 6] & ")"
  else:
    "offsetof(" & t & ", " & m & ")"

proc cRun(statements: seq[string], name = "layout"): Result[seq[string], string] =
  ## The output lines of `statements` run in `main`, compiled against the
  ## generated headers.
  let cc = cCompiler()
  if cc.len == 0:
    return err("no C compiler on PATH")
  let dir = scratchBase("build") / "kit-layout"
  createDir(dir)
  var src =
    "#include <stdio.h>\n#include <stddef.h>\n" &
    "#include \"meter_module_types.h\"\n#include \"sensor_module_types.h\"\n" &
    "#include \"shapes_module_types.h\"\nint main(void) {\n"
  for stmt in statements:
    src.add "  " & stmt & "\n"
  src.add "  return 0;\n}\n"
  let base = dir / name
  writeFile(base & ".c", src)
  let exe = base & (when defined(windows): ".exe" else: "")
  let generated = generatedDir
  let (o, rc) = execCmdEx(
    quoteShell(cc) & " -std=c17 -Wall -Werror -I " & quoteShell(generated) & " " &
      quoteShell(base & ".c") & " -o " & quoteShell(exe)
  )
  if rc != 0:
    return err(o)
  let (run, rc2) = execCmdEx(quoteShell(exe))
  if rc2 != 0:
    return err(run)
  ok(run.strip.splitLines)

proc cFacts(facts: seq[(string, int)]): Result[seq[string], string] =
  ## Each fact as the C compiler computes it from the generated headers.
  var statements: seq[string]
  for (key, _) in facts:
    statements.add "printf(\"" & key & " %zu\\n\", (size_t)" & cExpr(key) & ");"
  cRun(statements)

suite "ifc.kit: the common choices' discriminants (INTERFACE §2.3, §5.2)":
  test "[TXT-0578] invalid_params_reason: the listing's arm constants, its literals and the converters agree":
    ## [SPEC INTERFACE §2.3 l.1128, §5.2] The common choices use the canonical arm
    ## index as the discriminant: malformed-cbor 0, schema-mismatch 1,
    ## non-deterministic-cbor 2, configuration-schema-mismatch 3.
    const literals = [
      "malformed-cbor", "schema-mismatch", "non-deterministic-cbor",
      "configuration-schema-mismatch",
    ]
    var want: seq[string]
    var statements: seq[string]
    for k, lit in literals:
      let c = cIn_logos_invalid_params_reason_t(
        logos_invalid_params_reason_t(kind: uint32(k)), 0
      )
      check c.isOk and c.get == cbor(lit)
      var a: CallArena
      var dst: logos_invalid_params_reason_t
      check cOut_logos_invalid_params_reason_t(a, cbor(lit), dst, 0).isOk
      check dst.kind == uint32(k)
      a.release()
      want.add($k & " " & lit)
      statements.add(
        "printf(\"%u %s\\n\", (unsigned)LOGOS_INVALID_PARAMS_REASON_ARM_" & $k &
          ", LOGOS_INVALID_PARAMS_REASON_ARM_" & $k & "_LITERAL);"
      )
    check cIn_logos_invalid_params_reason_t(logos_invalid_params_reason_t(kind: 4), 0).isErr
    when deviceTarget:
      skipWithout "the host's C compiler"
    else:
      let got = cRun(statements, "reasons")
      if got.isErr:
        checkpoint got.error
        fail()
      else:
        check got.get == want

suite "ifc.kit: the converters' C layout (INTERFACE §2.3) [IMPL]":
  test "[IFC-0934] every mirror's size, alignment and member offsets match the generated headers":
    let facts =
      commonMirrorLayout() & meterModuleLayout() & sensorModuleLayout() &
      shapesModuleLayout()
    check facts.len > 100
    when deviceTarget:
      skipWithout "the host's C compiler"
    else:
      let got = cFacts(facts)
      if got.isErr:
        checkpoint got.error
        fail()
      else:
        check got.get.len == facts.len
        for i, (key, n) in facts:
          if i < got.get.len and got.get[i] != key & " " & $n:
            checkpoint "C: " & got.get[i] & "  Nim: " & key & " " & $n
            fail()

# Interface-only providers and earlier contracts (DECISIONS G339) -------------------------

proc kitDocument(name: string): string =
  readFile(sdkKitDir / name)

proc surfaceOf(
    fn: proc(outLen: ptr csize_t): ptr uint8 {.cdecl, gcsafe, raises: [].}
): seq[byte] =
  var n: csize_t
  let p = fn(addr n)
  @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))

proc bindingOf(
    module: string,
    primary = Opt.none(string),
    ifaces: openArray[string] = [],
    extends: openArray[string] = [],
): ModuleBinding =
  let r = acceptBinding(module, primary, ifaces, [], AcceptOptions(), extends)
  if r.isErr:
    checkpoint r.error
  r.get

proc metricsOnlyBinding(): ModuleBinding =
  bindingOf("metrics_only_module", ifaces = [mirror("IFC/3.9.2.interface.cddl")])

proc gaugeBinding(): ModuleBinding =
  bindingOf(
    "gauge_module",
    ifaces = [kitDocument("gauge_interface.cddl")],
    extends = [kitDocument("gauge_interface_v1.cddl")],
  )

proc tallyBinding(): ModuleBinding =
  bindingOf(
    "tally_module",
    Opt.some(kitDocument("tally_module.cddl")),
    [mirror("IFC/3.9.2.interface.cddl")],
  )

const moduleEntries = [
  "name", "init", "destroy", "apply_configuration", "call_surface", "free", "dispatch",
  "async_api",
]

func abiOnly(names: openArray[string], module: string): bool =
  ## [SPEC INTERFACE §2.4, §2.6] Each name is one of `module`'s `_MODULE_`
  ## entries or a `_CALL_` provider function: none sets a callback after
  ## initialization (l.1566).
  let stem = "logos_" & module & "_"
  for n in names:
    if not n.startsWith(stem):
      return false
    let rest = n[stem.len .. ^1]
    if rest.startsWith("CALL_") and rest.len > "CALL_".len:
      continue
    if not rest.startsWith("MODULE_") or rest["MODULE_".len .. ^1] notin moduleEntries:
      return false
  names.len > 0

proc declaredFunctions(header, module: string): seq[string] =
  ## The functions `header` declares for `module`: each `logos_<module>_…(`.
  let stem = "logos_" & module & "_"
  var i = 0
  while true:
    let at = header.find(stem, i)
    if at < 0:
      break
    var j = at
    while j < header.len and header[j] in IdentChars:
      inc j
    if j < header.len and header[j] == '(' and
        (at == 0 or header[at - 1] notin IdentChars):
      result.add(header[at ..< j])
    i = j

proc typedCount(
    fn: proc(
      module: ptr LogosModuleContext,
      owner: ptr LogosResponseOwner,
      outCount: ptr uint64,
    ): LogosResult {.cdecl, gcsafe, raises: [].},
    ctx: ptr LogosModuleContext,
): Result[uint64, AbiFailure] =
  ## A typed `metrics_provider.snapshot` call's count, its owner released.
  var owner: LogosResponseOwner
  var n: uint64
  let st = readStatus(fn(ctx, addr owner, addr n))
  if not owner.release.isNil:
    owner.release(owner.state)
  if st.isErr:
    return err(st.error)
  ok(n)

suite "ifc.kit: interface-only providers and earlier contracts (INTERFACE §2.6, §3.9.2; DECISIONS G339) [IMPL]":
  test "[IMPL-DECISION G339] [IFC-0231] [IFC-0880] [IFC-0881] an interface-only kit describes no primary document and exactly its interface":
    check $metricsOnlyName() == "metrics_only_module"
    let bytes = surfaceOf(metricsOnlyCallSurface)
    let b = metricsOnlyBinding()
    check bytes == callSurfaceDescriptor(b).get
    check decodeCbor(bytes).get.lookup("primary").isNone
    let accepted = acceptCallSurfaceDescriptor(bytes, $metricsOnlyName())
    check accepted.isOk
    check accepted.get.primary.isNone and accepted.get.extends.len == 0
    check accepted.get.interfaces.mapIt(it.root) == b.interfaces.mapIt(it.root)

  test "[IMPL-DECISION G339] [IFC-0880] an interface-only kit answers its interface's method by dispatch and by its typed function, and nothing else":
    let ctx = newInstance(metricsOnlyInit)
    let viaDispatch =
      call(metricsOnlyDispatch, metricsOnlyFree, ctx, "snapshot", diag("{}"))
    check viaDispatch.status.isOk
    check viaDispatch.response == diag("{\"count\": 1}")
    check typedCount(metricsOnlySnapshot, ctx) == Result[uint64, AbiFailure].ok(2)
    # The §3.9.2 sensor's primary method is no method of this binding.
    let configure = call(
      metricsOnlyDispatch,
      metricsOnlyFree,
      ctx,
      "configure",
      diag("{\"settings\": {\"kind\": \"sensor\", \"limit\": 9}}"),
    )
    check configure.code == ecMethodNotFound
    let invalid =
      call(metricsOnlyDispatch, metricsOnlyFree, ctx, "snapshot", diag("{\"x\": 1}"))
    check invalid.code == ecInvalidParams
    withInstance(ctx, MetricsOnly, m):
      check m.snapshots.load == 2
    metricsOnlyDestroy(ctx)

  test "[IMPL-DECISION G339] [IFC-0880] [IFC-0230] an events-only interface: typed publication, every dispatch METHOD_NOT_FOUND, and the earlier contract in `extends`":
    let bytes = surfaceOf(gaugeCallSurface)
    let b = gaugeBinding()
    check b.extends.len == 1
    check bytes == callSurfaceDescriptor(b).get
    let accepted = acceptCallSurfaceDescriptor(bytes, "gauge_module")
    check accepted.isOk
    check accepted.get.primary.isNone
    check accepted.get.interfaces.mapIt(it.root) == b.interfaces.mapIt(it.root)
    check accepted.get.extends.mapIt(it.root) == b.extends.mapIt(it.root)
    check b.extends[0].root != b.interfaces[0].root
    withLock publishedLock:
      published.setLen(0)
    var i = input()
    var ctx: ptr LogosModuleContext = nil
    check checkOutcome(gaugeInit(addr i, addr ctx), contextShape(ctx)).isOk
    withInstance(ctx, Gauge, g):
      check g.measure(40).isOk
      check g.measure(150).isOk
    withLock publishedLock:
      check published ==
        @[
          ("gauge.level_event", diag("{\"level\": 40}"), "plain"),
          ("gauge.level_event", diag("{\"level\": 150}"), "plain"),
          ("gauge.alarm_event", diag("{\"bound\": 100, \"level\": 150}"), "plain"),
        ]
      published.setLen(0)
    for name in ["gauge.level_event", "level", "measure", "snapshot"]:
      check call(gaugeDispatch, gaugeFree, ctx, name, diag("{}")).code ==
        ecMethodNotFound
    gaugeDestroy(ctx)

  test "[IMPL-DECISION G339] [IFC-0880] [IFC-0881] a types-only primary document with an implemented callable interface":
    let bytes = surfaceOf(tallyCallSurface)
    let b = tallyBinding()
    check bytes == callSurfaceDescriptor(b).get
    let accepted = acceptCallSurfaceDescriptor(bytes, "tally_module")
    check accepted.isOk
    check accepted.get.primary.isSome
    check accepted.get.primary.get.root == b.primary.get.root
    check accepted.get.interfaces.mapIt(it.root) == b.interfaces.mapIt(it.root)
    let ctx = newInstance(tallyInit)
    check call(tallyDispatch, tallyFree, ctx, "snapshot", diag("{}")).response ==
      diag("{\"count\": 3}")
    check typedCount(tallySnapshot, ctx) == Result[uint64, AbiFailure].ok(6)
    tallyDestroy(ctx)

  test "[IMPL-DECISION G339] [IFC-0880] [IFC-0881] a module with lifecycle declarations and no contract is no provider":
    check $idleName() == "idle_module"
    check idleModuleStaticSymbols().names ==
      @[
        "logos_idle_module_MODULE_name", "logos_idle_module_MODULE_init",
        "logos_idle_module_MODULE_destroy",
      ]
    let (inits, destroys) = (idleInits.load, idleDestroys.load)
    let ctx = newInstance(idleInit)
    idleDestroy(ctx)
    check idleInits.load == inits + 1 and idleDestroys.load == destroys + 1
    check not bindingOf("idle_module").isProvider

  test "[IMPL-DECISION G339] [IFC-0210] [IFC-0878] each kit exports exactly the functions the header of its binding declares, and no callback setter":
    for (b, table) in [
      (metricsOnlyBinding(), metricsOnlyModuleStaticSymbols()),
      (gaugeBinding(), gaugeModuleStaticSymbols()),
      (tallyBinding(), tallyModuleStaticSymbols()),
      (bindingOf("idle_module"), idleModuleStaticSymbols()),
    ]:
      checkpoint b.module
      let header = contractHeader(b.cSchemaSet).get
      let declared = declaredFunctions(header, b.module)
      check declared.len >= 3
      check sorted(table.names) == sorted(declared)
      check kitSymbols(b).get == table.names
      check abiOnly(table.names, b.module)
    # The kits with a configuration hook, an implemented interface and events.
    check abiOnly(meterModuleStaticSymbols().names, "meter_module")
    check abiOnly(sensorModuleStaticSymbols().names, "sensor_module")
    check abiOnly(tunerModuleStaticSymbols().names, "tuner_module")
    # A confined, deferred interface-only kit exports the same and
    # `_MODULE_async_api` (DECISIONS G338).
    let b = metricsOnlyBinding()
    let confined = kitSymbols(
      b, KitOptions(importPrefix: SdkImportRoot, confined: true, asyncApi: true)
    )
    check confined.isOk
    check sorted(confined.get) ==
      sorted(
        metricsOnlyModuleStaticSymbols().names &
          "logos_metrics_only_module_MODULE_async_api"
      )
    check abiOnly(confined.get, "metrics_only_module")
    let text = kitModule(
      b, KitOptions(importPrefix: SdkImportRoot, confined: true, asyncApi: true)
    )
    check text.isOk and "loadBindingValidator(moduleName, " in text.get

suite "ifc.kit: pre-encoded responses (DECISIONS G494) [IMPL]":
  test "[IMPL-DECISION G494] a pre-encoded response needs a confined kit with the asynchronous API, a method of the module, an unmarked response and each name once":
    let b =
      bindingOf("ledger_module", Opt.some(readFile(fixtureDir / "ledger_module.cddl")))
    proc kit(
        confined, asyncApi: bool, names: openArray[string]
    ): Result[string, string] =
      kitModule(
        b,
        KitOptions(
          importPrefix: SdkImportRoot,
          confined: confined,
          asyncApi: asyncApi,
          encodedResponses: @names,
        ),
      )

    let listed = kit(true, true, ["post"])
    check listed.isOk
    check "Result[PreEncoded, InvocationFailure]" in listed.get
    check "takeEncoded(" in listed.get
    # Without the option nothing in the kit is pre-encoded.
    check "PreEncoded" notin kit(true, true, []).get
    const notAsync =
      "pre-encoded responses are generated for a confined provider's kit with the asynchronous API only"
    check kit(true, false, ["post"]).error == notAsync
    check kit(false, false, ["post"]).error == notAsync
    check kit(true, true, ["nothing"]).error ==
      "pre-encoded response: nothing is not a method of ledger_module"
    # `seal`'s response is marked (`_sensitive`): its bytes would need a wipe of their own.
    check kit(true, true, ["seal"]).error ==
      "pre-encoded response: seal's response is marked sensitive, and bytes would need a wipe of their own"
    check kit(true, true, ["post", "wait", "post"]).error ==
      "pre-encoded response: post is named twice"
