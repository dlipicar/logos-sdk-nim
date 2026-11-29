## Rewrites the Nim SDK's committed lcn-gen outputs: the common mirrors and the
## fixtures' Nim types, kits, calls, calls headers, and kit export lists, from
## tests/support/genfixtures.nim. Run from the repository root, by `nimble regen`.

import results
import ../tests/support/genfixtures

proc main() =
  writeFile(commonMirrorsPath, generatedCommonMirrors().get)
  echo commonMirrorsPath
  for f in nimFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  for f in headerFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  for f in exportFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath

main()
