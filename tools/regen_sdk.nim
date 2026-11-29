## Rewrites the SDK's committed lcn-gen outputs (stepW2-X-plan §3.1, §4 X0.3): the common types and
## mirrors, the Runtime Control types, the fixtures' kits, headers and export lists, and the storage
## fetch contract's root, from tests/support/genfixtures.nim. Run from the repository root, by
## `nimble regen`.

import results
import ../tests/support/genfixtures

proc main() =
  writeFile(commonTypesPath, generatedCommon().get)
  echo commonTypesPath
  writeFile(commonMirrorsPath, generatedCommonMirrors().get)
  echo commonMirrorsPath
  writeFile(rcTypesPath, generatedRcTypes().get)
  echo rcTypesPath
  for f in nimFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  for f in headerFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  for f in exportFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  writeFile(storageFetchRootPath, generatedStorageFetchRoot().get)
  echo storageFetchRootPath

main()
