# CI's groups and shards of a flake's checks (the SDK's `lib.ciLayout`; stepW2-X-plan §3.1, §7):
# every check in exactly one group, so CI can run each leg as parallel jobs
# (.github/workflows/ci.yml): one runner took over two hours for all of them on x86_64. A check
# whose name ends in no known variant goes to `orc-spec`, so a new variant is still built.
# `nix build .#ciGroups.asan` builds one group locally.
#
# [IMPL] `ciShards` splits each group into `shardCount group` parts, `<group>-1` to `<group>-N`:
# heaviest check first, each to the part with the least weight so far (ties to the lower part,
# equal weights by name). A part whose heaviest check weighs at least `headMinutes` (null for
# none) has it as its head (`ciShardHeads.<label>`) and the rest as its tail
# (`ciShardTails.<label>`); CI builds the head on one build slot from the job's start and the tail
# beside it on the runner's other three. Nix starts a build's checks in no order of weight, and
# every job first spends about 8 minutes building Nim, so a shard took about as long as its
# heaviest check's start plus its length: on 0a459c9 (2026-11-21, run 44888184613) the x86_64 asan
# and msan shards that held test_lcn_call (80 and 73 minutes) and orc-spec's with kit-toolchains
# (57 minutes, now one check per switch set) passed the 90-minute limit, and the slowest tsan
# shard took 83. A simulation of that run's weights with random start orders put each group's
# slowest shard, 9 times in 10, at 59 to 69 minutes with these counts and heads, asan's at 87 and
# msan's at 80 while test_lcn_call alone takes as long. Every check is placed exactly once
# whatever the weights say: evaluation fails if a group's heads and tails do not hold its checks
# exactly once, or if a check heads two shards. The repository's flake.nix gives the counts, which
# must match the `shard` lists in its ci.yml.
#
# [IMPL] A check's weight: its minutes on x86_64 Linux CI, from its first to its last
# `nix build -L` line in the job that built it (`weights`, nix/ci-weights.json, which
# tools/ci_weights.py writes from a run's job logs; see its header for refreshing it). A suite
# costs very differently per group (test_lcn_call: over 80 minutes under asan, 15 under
# orc-release on 0a459c9), so each check has its own. A check the file lacks weighs its group's
# mean there, and 6 minutes without one or without the file: a weight missing or gone stale only
# balances the parts worse, and never fails evaluation.
{ lib }:
{
  pkgs,
  checks,
  shardCount,
  headMinutes,
  weights,
}:
let
  variant =
    name:
    lib.findFirst (v: lib.hasSuffix "-${v}" name) null [
      "asan"
      "tsan"
      "msan"
      "refc"
      "orc-release"
    ];
  groupOf =
    name:
    let
      v = variant name;
    in
    if v == null then "orc-spec" else v;
  groups = lib.groupBy groupOf (builtins.attrNames checks);
  farm =
    label: names:
    pkgs.linkFarm "ci-${label}" (
      map (name: {
        inherit name;
        path = checks.${name};
      }) names
    );
  weight = name: weights.minutes.${name} or weights.groupMeans.${groupOf name} or 6;
  shardOf =
    n: names:
    let
      heaviestFirst = lib.sort (a: b: weight a > weight b || (weight a == weight b && a < b)) names;
      lightest =
        loads:
        lib.foldl' (best: i: if builtins.elemAt loads i < builtins.elemAt loads best then i else best) 0 (
          lib.range 1 (n - 1)
        );
      place =
        acc: name:
        let
          k = lightest acc.loads;
        in
        {
          loads = lib.imap0 (i: l: if i == k then l + weight name else l) acc.loads;
          parts = lib.imap0 (i: p: if i == k then p ++ [ name ] else p) acc.parts;
        };
      parts =
        (builtins.foldl' place {
          loads = lib.genList (_: 0) n;
          parts = lib.genList (_: [ ]) n;
        } heaviestFirst).parts;
      # A part's head is its first check, the heaviest, when it weighs `headMinutes`.
      split =
        part:
        let
          first = builtins.head part;
          headed = part != [ ] && headMinutes != null && weight first >= headMinutes;
        in
        {
          head = if headed then first else null;
          tail = if headed then builtins.tail part else part;
        };
      shards = map split parts;
      members = s: lib.optional (s.head != null) s.head ++ s.tail;
    in
    assert lib.sort lib.lessThan (lib.concatMap members shards) == lib.sort lib.lessThan names;
    shards;
  # Each shard's head and tail, by label `<group>-<i>`. Evaluating any one evaluates its
  # group's parts with the assertion above, and every head with the one below.
  layout =
    let
      byLabel = lib.concatMapAttrs (
        group: names:
        lib.listToAttrs (
          lib.imap0 (i: shard: lib.nameValuePair "${group}-${toString (i + 1)}" shard) (
            shardOf (shardCount group) names
          )
        )
      ) groups;
      heads = lib.filter (h: h != null) (lib.mapAttrsToList (_: s: s.head) byLabel);
    in
    assert lib.length (lib.unique heads) == lib.length heads;
    byLabel;
  sum = names: lib.foldl' (total: name: total + weight name) 0 names;
in
{
  ciGroups = lib.mapAttrs farm groups;
  ciShards = lib.mapAttrs (label: s: farm label (lib.optional (s.head != null) s.head ++ s.tail)) layout;
  ciShardHeads = lib.mapAttrs (_: s: checks.${s.head}) (lib.filterAttrs (_: s: s.head != null) layout);
  ciShardTails = lib.mapAttrs (label: s: farm "${label}-tail" s.tail) layout;
  # The same parts as data, with their weights: `nix eval --json
  # <flake>#legacyPackages.x86_64-linux.ciLayout` shows how a change spreads the checks.
  # `head` is "" for a part without one; CI reads it to choose how to build the part.
  ciLayout = lib.mapAttrs (_: s: rec {
    head = if s.head == null then "" else s.head;
    headMinutes = if s.head == null then 0 else weight s.head;
    tailMinutes = sum s.tail;
    minutes = headMinutes + tailMinutes;
    checks = lib.optional (s.head != null) s.head ++ s.tail;
  }) layout;
}
