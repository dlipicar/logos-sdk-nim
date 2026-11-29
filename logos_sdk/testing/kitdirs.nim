## Where the Nim module-kit SDK's own test fixtures and generated files live [IMPL].
## Separate from `logos_sdk_common/testing/testdirs`, which locates the language-neutral
## `.cddl` fixtures, C headers, `.lcnbd` descriptions, and canonical export lists.

import std/os

const
  kitTestingDir* = currentSourcePath().parentDir
    ## `logos_sdk/testing/`, wherever the package is
  kitSrcDir* = kitTestingDir.parentDir.parentDir
    ## the directory that holds `logos_sdk/` and `lcn_gen.nim`, wherever the package is
  kitFixtureDir* = kitTestingDir / "fixtures"
    ## Nim kit fixture sources (`meter_impl.nim`, ...) that core's suites also build
  kitGeneratedDir* = kitTestingDir / "generated"
    ## generated Nim kits, types, calls, and kit export lists of those fixtures
