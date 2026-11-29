# Package

version = "0.1.0"
author = "Dario Gabriel Lipicar"
description =
  "Logos Core layer 1: CBOR, CDDL, hashing, commitments, INTERFACE, the generators and the module kit"
license = "MIT OR Apache-2.0"
# [stepW2-X-plan §3.1, option (c)] No srcDir: the sources sit at the root. Nimble ignores skipDirs
# once an install list is set, so the list names what it installs: the package, the spec data the
# SDK installs as test data (DECISIONS G459), and the root modules.
installDirs = @["logos_sdk", "spec"]
installFiles = @["logos_sdk.nim", "lcn_gen.nim"]
bin = @["lcn_gen"]
namedBin["lcn_gen"] = "lcn-gen"

when (NimbleMajor, NimbleMinor) < (0, 26):
  {.error: "logos_sdk needs Nimble >= 0.26".}

# Dependencies (DECISIONS G341, G433, G434)
#
# Ranges, because a module repository resolves them against its own libraries' locks. Each
# is a subset of what core pins exactly (logos_core.nimble), and lint-packaging checks that
# core's lock lies inside them. No unittest2: nothing under sdk/src imports it. A dependent
# whose tests use it requires it itself.

requires "nim >= 2.2.14 & < 2.3.0"
requires "results >= 0.5.0 & < 0.6.0"
requires "chronos >= 4.4.0 & < 4.5.0"

import std/[algorithm, os, strutils]

proc shardOf(spec: string): (int, int) =
  if spec.len == 0:
    return (1, 1)
  let parts = spec.split('/')
  var k, n = 0
  if parts.len == 2:
    try:
      k = parseInt(parts[0])
      n = parseInt(parts[1])
    except ValueError:
      discard
  if n < 1 or k < 1 or k > n:
    echo "LCN_SHARD must be k/n with 1 <= k <= n, got '" & spec & "'"
    quit(QuitFailure)
  (k, n)

proc checkInstalls() =
  # [DECISIONS G436] Nimble 0.26.2 checks none of nimble.lock's checksums (draft #191), so every
  # install nimble.paths names is first compared with the lock's.
  exec "nim r --hints:off tools/check_installs.nim"

before build:
  if dirExists(thisDir() / "nimbledeps") and
      fileExists(thisDir() / "tools" / "check_installs.nim"):
    checkInstalls()

proc runSuites(flags, outDir: string, sanitizer = false) =
  checkInstalls()
  var suites: seq[string]
  for file in listFiles("tests"):
    let name = file.extractFilename
    if name.startsWith("test_") and name.endsWith(".nim"):
      suites.add file
  suites.sort()
  let (k, n) = shardOf(getEnv("LCN_SHARD"))
  if n > 1:
    echo "Shard " & $k & "/" & $n & " of " & $suites.len & " suites"
  for i, file in suites:
    if i mod n == k - 1:
      let command = "nim c -r " & flags & " --outdir:build/tests/" & outDir & " " & file
      if sanitizer:
        let suite = file.extractFilename.changeFileExt("")
        exec "bash tools/sanitizer/reports.sh run --suite " & suite &
          " --dir build/tests/" & outDir & "/sanitizer-reports/" & suite & " -- " &
          command
      else:
        exec command

task test, "Run every SDK test suite under --mm:orc":
  runSuites("--mm:orc", "orc")

task test_release, "Run every SDK test suite under --mm:orc -d:release":
  runSuites("--mm:orc -d:release", "orc-release")

task test_refc, "Run every SDK test suite under --mm:refc":
  runSuites("--mm:refc", "refc")

task test_asan, "Run every SDK test suite under AddressSanitizer and UBSan":
  runSuites("--mm:orc -d:asan", "asan", sanitizer = true)

task test_tsan, "Run every SDK test suite under ThreadSanitizer":
  runSuites("--mm:orc -d:tsan", "tsan", sanitizer = true)

task test_msan, "Run every SDK test suite under MemorySanitizer (clang on Linux)":
  runSuites("--mm:orc -d:msan", "msan", sanitizer = true)

task regen, "Rewrite the committed SDK lcn-gen outputs":
  exec "nim r --hints:off --outdir:build/tools tools/regen_sdk.nim"
