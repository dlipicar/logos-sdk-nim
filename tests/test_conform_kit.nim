## SDK-2b proof on Nim kits (stepSDK-plan §6.2; DECISIONS G130, G337, G339) [IMPL]:
## drives the built Nim kit shared libraries through `lcn-conform`'s by-path
## runner (`logos_sdk_common/testing/conform/runner`), proving every applicable
## §6.2 row on the Nim kits first (including G337's 64-event and 1 MiB publish
## bounds, G437 destroy order, G338 outstanding invocations, Nim kit child-abort
## fatal path, full-width C typed calls, 5-order consumer stand-in, and coload).

when not defined(posix):
  import unittest2
  suite "lcn-conform on Nim kits (POSIX only)":
    test "skipped on non-POSIX":
      skip()
else:
  import std/os
  import unittest2
  import results
  import logos_sdk_common/codegen/describe
  import logos_sdk_common/iface/accept
  import logos_sdk_common/testing/[standin, testdirs]
  import logos_sdk_common/testing/conform/runner
  import logos_sdk/testing/kitbuild

  # Child entry point before building any shared libraries.
  dispatchChildIfSet()

  const
    commonGenDir = commonSrcDir / "logos_sdk_common/testing/generated"
    metricsIfacePath = commonSrcDir / "spec/mirrors/IFC/3.9.2.interface.cddl"

  proc writeTempDesc(name: string, bytes: seq[byte]): string =
    result = getTempDir() / ("lcn_conform_" & name & ".lcnbd")
    var text = newString(bytes.len)
    for i, b in bytes:
      text[i] = char(b)
    writeFile(result, text)

  let
    meterPath = buildKitLibrary("meter_impl.nim", "cfmeter", exports = "meter_module")
    sensorPath =
      buildKitLibrary("sensor_impl.nim", "cfsensor", exports = "sensor_module")
    shapesPath =
      buildKitLibrary("shapes_impl.nim", "cfshapes", exports = "shapes_module")
    metricsOnlyPath = buildKitLibrary(
      "metrics_only_impl.nim", "cfmetricsonly", exports = "metrics_only_module"
    )
    idlePath = buildKitLibrary("idle_impl.nim", "cfidle", exports = "idle_module")
    watchPath = buildKitLibrary("watch_impl.nim", "cfwatch", exports = "watch_module")
    probePath = buildKitLibrary(
      "conform_probe_impl.nim", "cfprobe", exports = "conform_probe_module"
    )
    metricsOnlyDesc = writeTempDesc(
      "metrics_only_module",
      describe(
        described(
          acceptBinding(
            "metrics_only_module", Opt.none(string), @[readFile(metricsIfacePath)]
          ).get
        )
      ).get,
    )
    idleDesc = writeTempDesc(
      "idle_module",
      describe(described(acceptBinding("idle_module", Opt.none(string), @[]).get)).get,
    )

  proc assertAllPassed(rows: seq[RowResult], expectedPassRows: openArray[string]) =
    var passedRows: seq[string]
    for r in rows:
      checkpoint r.row & " [" & $r.status & "]: " & r.detail
      check r.status != rsFail
      if r.status == rsPass:
        passedRows.add(r.row)
    for want in expectedPassRows:
      checkpoint "expected passing row: " & want
      check want in passedRows

  suite "lcn-conform: by-path conformance on Nim kit libraries (SDK-2b, G130) [IMPL]":
    test "conform_probe_module (confined): exports, call_surface, init, dispatch, diagnostics, async_provider, publish (G337 64-event + 1 MiB), destroy_order, outstanding_invocations, fatal abort":
      let rows = runCheckSuite(
        CheckConfig(
          libPath: probePath,
          moduleName: "conform_probe_module",
          descPath: commonGenDir / "conform_probe_module.lcnbd",
          deadlineMs: 60_000,
        )
      )
      assertAllPassed(
        rows,
        [
          "exports", "call_surface", "init", "dispatch", "diagnostics",
          "async_provider", "publish", "destroy_order", "outstanding_invocations",
          "panics",
        ],
      )

    test "meter_module, sensor_module, shapes_module, metrics_only_module, idle_module pass lcn-conform (with C full-width typed harness and validation vectors)":
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: meterPath,
            moduleName: "meter_module",
            descPath: commonGenDir / "meter_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: sensorPath,
            moduleName: "sensor_module",
            descPath: commonGenDir / "sensor_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: shapesPath,
            moduleName: "shapes_module",
            descPath: commonGenDir / "shapes_module.lcnbd",
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: metricsOnlyPath,
            moduleName: "metrics_only_module",
            descPath: metricsOnlyDesc,
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init", "dispatch", "diagnostics", "typed"],
      )
      assertAllPassed(
        runCheckSuite(
          CheckConfig(
            libPath: idlePath,
            moduleName: "idle_module",
            descPath: idleDesc,
            deadlineMs: 60_000,
          )
        ),
        ["exports", "call_surface", "init"],
      )

    test "consumer conformance: watch_module against meter_module across all 5 standin orders and coload":
      assertAllPassed(
        runConsumerSuite(
          watchPath,
          "watch_module",
          meterPath,
          "meter_module",
          {Order.low .. Order.high},
          checkDeliveryBound = false,
          deadlineMs = 120_000,
        ),
        [
          "consumer[runtime]", "consumer[endFirst]", "consumer[endLast]",
          "consumer[endWithin]", "consumer[inline]",
        ],
      )
      assertAllPassed(
        runColoadSuite(meterPath, "meter_module", shapesPath, "shapes_module"),
        ["coload[A->B]", "coload[B->A]"],
      )
