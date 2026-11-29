## SDK-1 (I180; DECISIONS G600, G601): the round trip through the Nim kit and
## cross-checks between `logos_sdk_common`'s binding descriptions (`.lcnbd`) and
## `logos-sdk-nim`'s emitters (`nimgen`, `kitgen`, `callsgen`).

import std/[algorithm, sequtils, strutils, tables]
import unittest2
import results
import logos_sdk_common/[cbor, hash]
import logos_sdk_common/commitment
import logos_sdk_common/iface/[accept, cmap, provider]
import logos_sdk_common/codegen/[describe, describeh, sdkroot]
import logos_sdk/codegen/[callsgen, kitgen, nimgen]
import ./support/genfixtures
from logos_sdk_common/codegen/common_types import nil

func field(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil or x.kind != ckText: "" else: x.text

func list(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil:
    @[]
  else:
    x.items

func toDescribed(c: KitConfiguration): DescribedConfiguration =
  DescribedConfiguration(set: c.set, root: c.root, live: c.live)

func toKit(c: DescribedConfiguration): KitConfiguration =
  KitConfiguration(set: c.set, root: c.root, live: c.live)

proc described(f: NimFixture): Result[(Described, KitOptions), string] =
  ## What `lcn-gen describe` describes for the inputs of `f`.
  if f.kit or f.configurationTypes or f.primary.len == 0 or f.binding.len > 0 or
      f.extends.len > 0:
    let (b, opts) = ?fixtureBinding(f)
    ok((described(b, f.system, opts.configuration.map(toDescribed)), opts))
  else:
    let (set, opts) = ?fixtureSet(f)
    ok((described(set, f.system, opts.configuration.map(toDescribed)), opts))

proc readBack(d: Described): Result[(Described, CborValue, seq[byte]), string] =
  let bytes = ?describe(d)
  let (back, v) = ?readDescription(bytes)
  ok((back, v, bytes))

proc regenerated(
    f: NimFixture, d: Described, opts: KitOptions
): Result[string, string] =
  ## `generated(f)` with every input taken from `d`, a model read back from a
  ## description alone.
  var o = opts
  o.configuration = d.configuration.map(toKit)
  if f.configurationTypes:
    configurationTypesModule(?d.binding, d.configuration.get.toKit, o)
  elif f.kit:
    kitModule(?d.binding, o, d.system)
  elif f.primary.len == 0:
    nimModule(?d.binding, NimOptions(importPrefix: commonFixturePrefix), d.system)
  elif f.calls:
    callsModule(?d.contractSet, CallsOptions(importPrefix: fixturePrefix), d.system)
  else:
    nimModule(
      ?d.contractSet,
      NimOptions(importPrefix: commonFixturePrefix, documentsAccessor: f.documents),
      d.system,
    )

proc kitBytes(kit, name: string): seq[byte] =
  ## The bytes of the array `name: [...]` a generated kit embeds.
  let start = kit.find(name & ": [")
  if start < 0:
    return
  let stop = kit.find("]", start)
  for token in kit[start + name.len + 3 ..< stop].split({',', ' ', '\n'}):
    let t = token.strip
    if t.startsWith("0x"):
      result.add(byte(parseHexInt(t[2 .. 3])))

suite "describe: cross-checks with the Nim kit (stepSDK §2.2, Fable S1)":
  test "<stem>_types.h printed from a description is lcn-gen types' header for every Nim fixture":
    for f in nimFixtures:
      checkpoint f.module
      let (d, _) = f.described.get
      let (_, v, _) = d.readBack.get
      check renderTypesHeader(v).get == contractHeader(d.cSchemaSet).get

  test "the binding's exports are the kit's, in its order, the deferred surface apart":
    for f in nimFixtures:
      if not f.kit:
        continue
      checkpoint f.module & " " & f.home
      let (d, opts) = f.described.get
      let (_, v, _) = d.readBack.get
      let b = v.field("binding")
      let kit = kitSymbols(fixtureBinding(f).get[0], opts, f.system).get
      let deferred = b.text("async_api")
      let exports = b.list("exports")
      check exports.mapIt(it.text("name")) == kit.filterIt(it != deferred)
      check (deferred.len > 0 and deferred in kit) == opts.asyncApi
      for s in exports:
        let (kind, name) = (s.text("kind"), s.text("name"))
        checkpoint kind & " " & name
        if kind == "call":
          check "_CALL_" in name
        else:
          check name.endsWith("_MODULE_" & kind)

  test "the configuration's schema and subtree roots are the ones the kit embeds":
    var seen: seq[string]
    for f in nimFixtures:
      if not f.kit or f.configuration.len == 0:
        continue
      checkpoint f.module & " " & f.home
      seen.add(f.module)
      let (d, _) = f.described.get
      let (_, v, _) = d.readBack.get
      let kit = f.generated.get
      let c = v.field("configuration")
      let doc = c.field("document")
      check kitBytes(kit, "schemaRoot").len == 32
      check doc.field("root").bytes == kitBytes(kit, "schemaRoot")
      var subtree: seq[byte]
      for decl in doc.list("declarations"):
        if decl.text("name") == c.text("root"):
          subtree = decl.field("subtree").bytes
      check subtree == kitBytes(kit, "subtreeRoot")
    check "tuner_module_kit.nim" in seen
    check "quiet_module_kit.nim" in seen

  test "every def's and half's local_stem matches the Nim kit's type names":
    func pascal(stem: string): string =
      for part in stem.split('_'):
        if part.len > 0:
          result.add(part[0].toUpperAscii & part[1 .. ^1])

    var (named, halves) = (0, 0)
    for f in nimFixtures:
      checkpoint f.module & " " & f.home
      let (d, _) = f.described.get
      let (_, v, _) = d.readBack.get
      let names =
        if d.module.isSome:
          nimTypeNames(d.binding.get)
        else:
          nimTypeNames(d.contractSet.get)
      let docs = v.list("documents")
      let c = v.field("c")
      for x in c.list("defs") & c.list("halves"):
        let isDef = x.lookup("key").isSome
        let key = (if isDef: x.text("key") else: x.text("name"))
        if '#' in key:
          continue
        checkpoint key
        let cns = docs[int(x.field("doc").uint)].text("c_namespace")
        check pascal(cns & "_" & x.text("local_stem")) == names.getOrDefault(key)
        if isDef:
          inc named
        else:
          inc halves
    check named > 0
    check halves > 0

  test "the common choices' words are the Nim kit's kind names, arm by arm":
    proc kitKind(key: string, x: CborValue): string =
      case key
      of "logos.invalid_params_reason":
        $common_types.fromChecked(common_types.InvalidParamsReason, x).kind
      of "logos.invalid_params_path_segment":
        $common_types.fromChecked(common_types.InvalidParamsPathSegment, x).kind
      else:
        ""

    func sample(a: SchemaNode): CborValue =
      if a.kind == snLiteral and a.literal.kind == skTstr:
        cbor(a.literal.text)
      elif a.kind == snPrimitive and a.scalar == skTstr:
        cbor("x")
      elif a.kind == snPrimitive and a.scalar == skUint64:
        cbor(7'u64)
      else:
        nil

    let d = commonDescribed()
    let (_, v, _) = d.readBack.get
    let model = d.primary.get.model
    var worded: seq[string]
    for def in v.field("c").list("defs"):
      if def.text("def") != "choice":
        continue
      let key = def.text("key")
      checkpoint key
      let arms = model.find(key).get.body.arms
      for c in def.list("cases"):
        let arm = int(c.field("arm").uint)
        checkpoint c.text("name")
        check c.field("value").uint == uint64(arm)
        check c.text("name").endsWith("_ARM_" & $arm)
        let x = sample(arms[arm])
        require not x.isNil
        check kitKind(key, x) == c.text("label")
      worded.add(key)
    check worded.sorted ==
      @["logos.invalid_params_path_segment", "logos.invalid_params_reason"]

suite "describe: the round trip through the Nim kit (Fable S1)":
  test "every generated Nim file, from the model read back alone":
    for f in nimFixtures:
      checkpoint f.module & " " & f.home
      let (d, opts) = f.described.get
      let (back, _, _) = d.readBack.get
      check regenerated(f, back, opts).get == f.generated.get

  test "every export list, from the model read back alone":
    for f in exportFixtures:
      checkpoint f.fixturePath
      for k in nimFixtures:
        if k.module == f.kit and k.home == f.home and k.kit:
          let (d, opts) = k.described.get
          let (back, _, _) = d.readBack.get
          let b = back.binding.get
          var o = opts
          o.configuration = back.configuration.map(toKit)
          let name = exportListName(b, f.kind)
          check exportList(name, kitSymbols(b, o, back.system).get, f.kind) ==
            f.generated.get

  test "every committed calls header, from the model read back alone":
    for f in headerFixtures:
      if f.primary.len == 0:
        continue
      checkpoint f.header
      let set = acceptContractSet(
        readFile(f.primary),
        f.interfaces.mapIt(readFile(it)),
        f.supporting.mapIt(readFile(it)),
      ).get
      let (back, _, _) = described(set).readBack.get
      let s = back.contractSet.get
      if f.calls:
        check callsHeaderFile(s).get == f.generated.get
      else:
        check contractHeader(s.cSchemaSet).get == f.generated.get

  test "the Runtime Control types, from the model read back alone":
    let set = acceptContractSet(
      readFile(rcPrimary),
      [],
      rcSupporting.mapIt(readFile(it)),
      AcceptOptions(system: true),
    ).get
    let (back, _, _) = described(set, system = true).readBack.get
    let module = nimModule(
      back.contractSet.get,
      NimOptions(
        importPrefix: CommonImportRoot,
        schemaAccessor: "rcSchema",
        documentsAccessor: "rcDocuments",
      ),
      back.system,
    )
    check module.get == generatedRcTypes().get

  test "a description of a description is the same description":
    for f in nimFixtures:
      checkpoint f.module & " " & f.home
      let (d, _) = f.described.get
      let (back, _, bytes) = d.readBack.get
      check describe(back).get == bytes
