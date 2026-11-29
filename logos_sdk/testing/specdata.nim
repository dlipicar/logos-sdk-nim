## Test access to spec/mirrors and spec/pins.toml. Tests run from the repository
## root under both nimble and Nix.
##
## [DECISIONS G459] A mirror or a pin is looked up in the suite's repository
## first, the working directory, then beside the SDK (`sdkSpecDirs`), which
## installs its share of the spec data as test data: a suite of core's or of a
## module repository reads the SDK's mirrors and data pins from the installed
## SDK, with no copy of its own. The first place that has it wins, so
## `spectrace mirror` and `spectrace pins` check that the SDK's set and core's
## are disjoint: a stale copy cannot shadow the pinned one. A pin is looked up
## by name, each place's `pins.toml` in turn.

import std/[os, parsecfg, streams, strutils]
import results
import logos_sdk/base/hex

const
  sdkSrcRoot = currentSourcePath().parentDir.parentDir.parentDir
    ## the directory that holds `logos_sdk/`
  sdkSpecDirs* = [sdkSrcRoot / "spec", sdkSrcRoot.parentDir / "spec"]
    ## the SDK's own spec data, beside the directory that holds `logos_sdk/`:
    ## that directory itself in an installed package or the SDK's repository,
    ## its parent when Nimble nests the sources under `src/`

proc repoPath*(rel: string): string =
  rel

proc readRepoFile*(rel: string): string =
  readFile(repoPath(rel))

proc specPlaces*(): seq[string] =
  ## Where spec data is looked up, in order: the suite's repository, then the
  ## SDK's own directories that exist.
  result = @["spec"]
  for dir in sdkSpecDirs:
    if dirExists(dir) and absolutePath(dir) != absolutePath("spec"):
      result.add(dir)

proc findSpecFile*(places: openArray[string], rel: string): string =
  ## `rel` under the first of `places` that has it, or "".
  for place in places:
    if fileExists(place / rel):
      return place / rel
  ""

proc findPin*(places: openArray[string], name, field: string): string =
  ## A field of the `[name]` table in the first of `places` whose `pins.toml`
  ## has it, or "".
  for place in places:
    let file = place / "pins.toml"
    if fileExists(file):
      let cfg = loadConfig(newStringStream(readFile(file)))
      let value = cfg.getSectionValue(name, field)
      if value.len > 0:
        return value
  ""

proc mirror*(rel: string): string =
  let places = specPlaces()
  let file = findSpecFile(places, "mirrors" / rel)
  doAssert file.len > 0, "no mirror " & rel & " under " & places.join(", ")
  readFile(file)

proc hexBytes*(s: string): seq[byte] =
  ## Hex digits with any whitespace in between.
  hex.fromHex(s.multiReplace((" ", ""), ("\n", ""), ("\t", ""), ("\r", ""))).get()

proc mirrorHex*(rel: string): seq[byte] =
  hexBytes(mirror(rel))

proc pin*(name: string, field = "value"): string =
  ## A field of the `[name]` table in spec/pins.toml.
  let places = specPlaces()
  let value = findPin(places, name, field)
  doAssert value.len > 0,
    "no " & name & "." & field & " in pins.toml under " & places.join(", ")
  value
