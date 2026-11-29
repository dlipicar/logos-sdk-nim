## [BCP-0104] for the SDK's sources (stepW2-X-plan §4 X0.3): every `logos.` identifier they name is
## one a Logos specification assigns, a name in the SDK's mirrors or its namespace. Core's sources
## and the daemon's are their own packages' cases, against their own mirrors and the SDK's.

import std/[os, sequtils, strutils]
import unittest2
import logos_sdk_common/testing/[namescan, sdk_mirrored_names, specdata]
import logos_sdk/testing/kitdirs

proc sdkSources(): seq[string] =
  ## The Nim SDK's Nim and CDDL sources: `logos_sdk/` and the top modules beside it.
  for f in walkDirRec(kitSrcDir / "logos_sdk"):
    result.add f
  for f in walkFiles(kitSrcDir / "*.nim"):
    result.add f

suite "sdk.names: the `logos.` identifiers of the SDK's sources (BCP §5.5)":
  test "the mirrored names are the SDK's mirrors' names, as this tokenizer reads them (run `spectrace pins --write` if not)":
    check mirroredTokens(MirroredFiles.mapIt(mirror(it))) == @MirroredNames

  test "[BCP-0104] [TXT-0351] [TXT-0349] [TXT-0368] [TXT-0369] every `logos.` identifier the SDK names is one a Logos specification assigns: a mirrored name or its namespace; none names a provenance profile":
    var scanned, seen = 0
    for f in sdkSources():
      inc scanned
      for t in codeTokens(f):
        checkpoint f & ": " & t
        check t.isAssigned(MirroredNames)
        check not t.startsWith("logos.package-provenance")
        inc seen
    check scanned > 20
    check seen > 0
