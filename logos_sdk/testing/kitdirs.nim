## Where the Nim module-kit SDK's own test fixtures and generated files live [IMPL].
## Separate from `logos_sdk_common/testing/testdirs`, which locates the language-neutral
## `.cddl` fixtures, C headers, `.lcnbd` descriptions, and canonical export lists.
## Like that module's, the directories follow a variable at run time, `LCN_SDK_NIM_ROOT`
## (`logos_sdk_common/testing/repopaths`).

import std/os
import logos_sdk_common/testing/repopaths

export repopaths

const kitRootBuilt = sourceDir(2)

template kitSrcDir*(): string =
  ## the directory that holds `logos_sdk/` and `lcn_gen.nim`, wherever the package is
  rootIn("LCN_SDK_NIM_ROOT", kitRootBuilt)

template kitTestingDir*(): string =
  ## `logos_sdk/testing/`, wherever the package is
  kitSrcDir / "logos_sdk" / "testing"

template kitFixtureDir*(): string =
  ## Nim kit fixture sources (`meter_impl.nim`, ...) that core's suites also build
  kitTestingDir / "fixtures"

template kitGeneratedDir*(): string =
  ## generated Nim kits, types, calls, and kit export lists of those fixtures
  kitTestingDir / "generated"
