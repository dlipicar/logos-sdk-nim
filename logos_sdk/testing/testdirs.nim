## Where the SDK's test data lives [IMPL]. The fixtures and their generated files belong to the
## package, so their directories are absolute, under this file's own directory, in a checkout and in
## an installed package alike (DECISIONS G435). The others belong to the SDK's repository and are
## paths from its root, the working directory of every suite; `absolutePath` makes one absolute
## for a lookup that must not depend on the working directory. Move a directory by changing its
## value here.

import std/[os, strutils]

const
  sdkTestingDir* = currentSourcePath().parentDir
    ## `logos_sdk/testing/`, wherever the package is
  sdkSrcDir* = sdkTestingDir.parentDir.parentDir
    ## the directory that holds `logos_sdk/` and the SDK's top modules, wherever the package is
  fixtureDir* = sdkTestingDir / "fixtures"
    ## fixture sources and contracts that core's suites and module repositories also use
  generatedDir* = sdkTestingDir / "generated"
    ## the generated kits, headers and export lists of those fixtures
  sdkContractDir* = sdkSrcDir / "logos_sdk" / "contracts"
    ## the contract documents the SDK installs (`lcn_storage_fetch.cddl`), wherever the package is
    ## (DECISIONS G690)
  sdkKitDir* = "tests/kit" ## fixture sources only the SDK's suites use
  sdkGeneratedDir* = "tests/generated" ## generated files only the SDK's suites use
  vectorDir* = "tests/vectors" ## the SDK's test vectors

proc hostPath*(path: string): string {.compileTime.} =
  ## [IMPL] `path` as the compiling host opens it, for a read at compile time (`staticRead`, or
  ## `fileExists` in a `const`). The directories above come from `currentSourcePath()` through
  ## `std/os`, which joins with the target's separator. Under the Windows type check (`nim check
  ## --os:windows` on macOS or Linux, the quick gate's point 8) they hold `\`, which a POSIX host
  ## does not read. A path that exists is returned as it is, so a native build, on any host,
  ## reads what it always did.
  if fileExists(path) or dirExists(path):
    path
  else:
    path.replace('\\', '/')
