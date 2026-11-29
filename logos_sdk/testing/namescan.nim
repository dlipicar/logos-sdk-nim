## The `logos.` names a text holds, for each package's [BCP-0104] case (stepW2-X-plan §4 X0.3).
## [SPEC BCP §5.5 l.425] No implementation may define an identifier with the `logos.` prefix: every
## one the code names must be one a Logos specification assigns. Each package's case scans its own
## tree against its own mirrored names and its bases' (`sdk_mirrored_names`, and core's
## `core_mirrored_names`, written by `spectrace pins --write`), so no package reads another's
## mirrors. `spectrace`'s `logos_tokens` is this module's `logosTokens(text, quoted = false)`, which
## each case checks over its own mirrors.

import std/[algorithm, sequtils, strutils]

const NameChars* = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_', '.', '-'}

func logosTokens*(text: string, quoted: bool): seq[string] =
  ## Each whole `logos.` token: starting a string literal (`quoted`), or not inside a longer name.
  ## A trailing dot, as in the bare prefix `"logos."`, leaves a namespace.
  var i = text.find("logos.")
  while i >= 0:
    var j = i + "logos.".len
    while j < text.len and text[j] in NameChars:
      inc j
    let before = (if i == 0: ' ' else: text[i - 1])
    if (quoted and before == '"') or (not quoted and before notin NameChars):
      result.add text[i ..< j].strip(leading = false, chars = {'.'})
    i = text.find("logos.", j)

proc codeTokens*(path: string): seq[string] {.raises: [IOError].} =
  ## The names a source file names: a `.nim` file's string literals, a `.cddl` file's text outside
  ## comments; none for any other file.
  if path.endsWith(".nim"):
    result = readFile(path).logosTokens(quoted = true)
  elif path.endsWith(".cddl"):
    for line in readFile(path).splitLines:
      result.add line.split(';', 1)[0].logosTokens(quoted = false)

func isAssigned*(name: string, names: openArray[string]): bool =
  ## Whether `name` is one of `names` or the namespace of one.
  name in names or names.anyIt(it.startsWith(name & "."))

proc mirroredTokens*(texts: openArray[string]): seq[string] =
  ## Every name the mirrors' texts hold, once each, sorted: what `spectrace pins --write` wrote.
  for t in texts:
    for n in t.logosTokens(quoted = false):
      if n notin result:
        result.add n
  result.sort()
