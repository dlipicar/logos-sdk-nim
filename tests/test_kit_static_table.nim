## The Nim kit's own registration table and `lcn-common static-table`'s (mobile plan
## M2.1; RUNTIME §13.3; LOADER §3) name the same symbols for the kit's test modules.
##
## The tables are generated at compile time from the export lists the kits are linked
## with (a kit's `<header>_kit.exports` or `_kit.map`; beacon's, which has none, from the
## canonical list `lcn-common exports` writes) and compiled into this suite beside the
## kits, so each C entry resolves to the function the kit exports: its name and address
## are the kit's `<module>StaticSymbols()` entry. Every committed kit list, the confined
## and configured kits' included, gives the names `kitSymbols` gives, which are the
## names of `StaticSymbols()`.

import std/[compilesettings, os, sequtils]
import unittest2
import logos_sdk_common/abi/host
import logos_sdk_common/codegen/[exports, statictable]
import logos_sdk_common/testing/testdirs
import logos_sdk/codegen/kitgen
import logos_sdk/testing/kitdirs
import ./support/genfixtures
import
  logos_sdk/testing/fixtures/
    [meter_impl, sensor_impl, shapes_impl, tuner_impl, beacon_impl],
  ./kit/[metrics_only_impl, gauge_impl, tally_impl, idle_impl]

type Linked = tuple[module, list, other: string]

const
  linked: array[9, Linked] = [
    (
      "meter_module",
      kitGeneratedDir / "meter_module_kit.exports",
      kitGeneratedDir / "meter_module_kit.map",
    ),
    (
      "sensor_module",
      kitGeneratedDir / "sensor_module_kit.map",
      kitGeneratedDir / "sensor_module_kit.exports",
    ),
    (
      "shapes_module",
      kitGeneratedDir / "shapes_module_kit.exports",
      kitGeneratedDir / "shapes_module_kit.map",
    ),
    (
      "tuner_module",
      kitGeneratedDir / "tuner_module_kit.map",
      kitGeneratedDir / "tuner_module_kit.exports",
    ),
    (
      "beacon_module",
      commonGeneratedDir / "beacon_module.exports",
      commonGeneratedDir / "beacon_module.map",
    ),
    (
      "metrics_only_module",
      sdkGeneratedDir / "metrics_only_module_kit.exports",
      sdkGeneratedDir / "metrics_only_module_kit.map",
    ),
    (
      "gauge_module",
      sdkGeneratedDir / "gauge_module_kit.map",
      sdkGeneratedDir / "gauge_module_kit.exports",
    ),
    (
      "tally_module",
      sdkGeneratedDir / "tally_module_kit.exports",
      sdkGeneratedDir / "tally_module_kit.map",
    ),
    (
      "idle_module",
      sdkGeneratedDir / "idle_module_kit.map",
      sdkGeneratedDir / "idle_module_kit.exports",
    ),
  ]
  tableDir = querySetting(nimcacheDir) / "static_tables"

proc readAtCompileTime(path: string): string {.compileTime.} =
  staticRead(
    if path.isAbsolute:
      hostPath(path)
    else:
      querySetting(projectPath).parentDir / path
  )

static:
  # [IMPL] Each kit's table, as `lcn-common static-table` writes it, and one C
  # function that hands this suite the bindings in `linked`'s order.
  createDir(tableDir)
  var index =
    "#include <stddef.h>\n#include \"logos_runtime.h\"\n" &
    "const logos_runtime_native_binding_t *lcn_test_static_binding(size_t i);\n"
  var cases = ""
  for i, k in linked:
    let t = staticTable(
      k.module,
      readAtCompileTime(k.list),
      linkerListKind(k.list).get,
      listName = extractFilename(k.list),
    ).get
    writeFile(tableDir / t.headerName, t.header)
    writeFile(tableDir / t.sourceName, t.source)
    index.add("#include \"" & t.headerName & "\"\n")
    cases.add("  case " & $i & ": return &" & t.bindingName & ";\n")
  index.add(
    "const logos_runtime_native_binding_t *lcn_test_static_binding(size_t i) {\n" &
      "  switch (i) {\n" & cases & "  default: return NULL;\n  }\n}\n"
  )
  writeFile(tableDir / "static_index.c", index)

{.passc: "-I" & tableDir & " -I" & commonGeneratedDir.}
{.compile: tableDir / "meter_module_static.c".}
{.compile: tableDir / "sensor_module_static.c".}
{.compile: tableDir / "shapes_module_static.c".}
{.compile: tableDir / "tuner_module_static.c".}
{.compile: tableDir / "beacon_module_static.c".}
{.compile: tableDir / "metrics_only_module_static.c".}
{.compile: tableDir / "gauge_module_static.c".}
{.compile: tableDir / "tally_module_static.c".}
{.compile: tableDir / "idle_module_static.c".}
{.compile: tableDir / "static_index.c".}

proc staticBinding(
  i: csize_t
): ptr LogosRuntimeNativeBinding {.importc: "lcn_test_static_binding", cdecl.}

proc kitTable(module: string): seq[(string, pointer)] =
  case module
  of "meter_module":
    meterModuleStaticSymbols()
  of "sensor_module":
    sensorModuleStaticSymbols()
  of "shapes_module":
    shapesModuleStaticSymbols()
  of "tuner_module":
    tunerModuleStaticSymbols()
  of "beacon_module":
    beaconModuleStaticSymbols()
  of "metrics_only_module":
    metricsOnlyModuleStaticSymbols()
  of "gauge_module":
    gaugeModuleStaticSymbols()
  of "tally_module":
    tallyModuleStaticSymbols()
  of "idle_module":
    idleModuleStaticSymbols()
  else:
    @[]

proc generated(path, module: string): seq[string] =
  let text = readFile(path)
  staticTable(module, text, linkerListKind(path).get).get.symbols

suite "kit.static-table: the kit's StaticSymbols() and lcn-common static-table's table":
  test "[IMPL] linked beside the kits, each generated table holds the kit's own names and addresses, in its order":
    for i, k in linked:
      checkpoint k.module
      let b = staticBinding(csize_t(i))
      require b != nil
      check b.abiVersion == RuntimeHostAbiVersion
      check b.structSize == csize_t(sizeof(LogosRuntimeNativeBinding))
      check $b.binding == k.module
      let kit = kitTable(k.module)
      check kit.len > 0
      check int(b.symbolCount) == kit.len
      var table: seq[(string, pointer)]
      for j in 0 ..< int(b.symbolCount):
        table.add(($b.symbols[j].name, cast[pointer](b.symbols[j].address)))
      check table == kit
      # The kit's other list names the same symbols.
      check generated(k.other, k.module) == kit.mapIt(it[0])

  test "[IMPL] [DECISIONS G341] every kit list, and the one lcn-gen would write for a kit without one, gives the names of the kit's table":
    var seen = 0
    for f in exportFixtures:
      checkpoint f.fixturePath
      for k in nimFixtures:
        if k.module == f.kit and k.home == f.home and k.kit:
          let (b, opts) = fixtureBinding(k).get
          check generated(f.fixturePath, b.module) == kitSymbols(b, opts, k.system).get
          inc seen
    check seen == exportFixtures.len
    # The kits with no committed list: the list lcn-gen kit writes for them.
    var unlisted = 0
    for k in nimFixtures:
      if not k.kit or k.configurationTypes or
          exportFixtures.anyIt(it.kit == k.module and it.home == k.home):
        continue
      checkpoint k.module
      let (b, opts) = fixtureBinding(k).get
      let names = kitSymbols(b, opts, k.system).get
      for kind in ExportListKind:
        let list = exportList(exportListName(b, kind), names, kind)
        check parseLinkerList(list, kind).get == names
        check staticTable(b.module, list, kind).get.symbols == names
      inc unlisted
    check unlisted > 0
