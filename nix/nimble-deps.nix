# The Nim dependencies for Nix builds: nimble.lock decides every package and
# revision; nimble-deps.json only adds the content hash Nix needs to fetch each
# one as a fixed-output derivation. A mismatch between the two fails evaluation.
{
  lib,
  fetchgit,
  lockFile ? null,
  # Optional pre-parsed lock attrset, used by pure-eval checks (nimble-deps-dirnames) so
  # `nix flake check --no-build` never reads a `builtins.toFile` store path before realization.
  lock ? builtins.fromJSON (builtins.readFile lockFile),
  hashesFile,
  # [DECISIONS G462; stepW2-X-plan §6] Packages a flake input provides instead of a fetch, as
  # { logos_sdk = <input>; }: a dependent's own packages from its upstream's flake, never fetched
  # by Nix. Each must be in the lock. When the input has a revision (a `github:` or `git+file:`
  # input), it must be the one the lock holds; a `path:` input has none and is not checked, so it
  # is for local work only. Inside the monorepo the lock holds none of ours (G434), and there are
  # none.
  overrides ? { },
}:
let
  allPackages = lock.packages;
  overridden = lib.filterAttrs (n: _: overrides ? ${n}) allPackages;
  packages = removeAttrs allPackages (builtins.attrNames overrides);
  unknownOverrides = lib.filter (n: !(allPackages ? ${n})) (builtins.attrNames overrides);
  revProblems = lib.filter (
    n: (overrides.${n}.rev or "") != "" && overrides.${n}.rev != allPackages.${n}.vcsRevision
  ) (builtins.attrNames overridden);
  # [G436] What Nimble 0.26.2 writes, refused here rather than built wrong:
  # - a `nim` entry: locks are made with --useSystemNim, which writes none (lint-packaging refuses it too);
  # - an empty `url`, which a requirement by `file://` writes;
  # - an empty `vcsRevision`, which a failed read of a remote writes, with exit status 0;
  # - task requirements, which this reader would drop.
  emptyField =
    field: lib.filter (n: (packages.${n}.${field} or "") == "") (builtins.attrNames packages);
  locked =
    if packages ? nim then
      throw "nimble.lock has a nim entry, so it was made without --useSystemNim. Lock again with the flag."
    else if emptyField "url" != [ ] then
      throw (
        "nimble.lock has an empty url for: "
        + lib.concatStringsSep ", " (emptyField "url")
        + ". Require it by name or URL, never by file://, and lock again."
      )
    else if emptyField "vcsRevision" != [ ] then
      throw (
        "nimble.lock has an empty vcsRevision for: "
        + lib.concatStringsSep ", " (emptyField "vcsRevision")
        + ". Nimble could not read its remote; lock again once it can."
      )
    else if (lock.tasks or { }) != { } then
      throw "nimble.lock has task requirements, which Nix does not build. Use requires, not taskRequires."
    else
      packages;
  pinned = builtins.fromJSON (builtins.readFile hashesFile);

  matches =
    name: pkg:
    pkg.downloadMethod == "git"
    && pinned ? ${name}
    && pinned.${name}.url == pkg.url
    && pinned.${name}.rev == pkg.vcsRevision;

  # A hash for a package the lock does not hold. An overridden package is the lock's, whether or
  # not the hashes file still lists it.
  problems =
    lib.filter (n: !(matches n locked.${n})) (builtins.attrNames locked)
    ++ lib.filter (n: !(allPackages ? ${n})) (builtins.attrNames pinned);

  # [G651] A dependency's directory under nimbledeps/pkgs2/. An entry pinned by version keeps
  # `<name>-<version>`. An entry pinned by revision has Nimble's VCS version `#<rev>`, and make
  # reads a `#` in a path as the start of a comment (leopard's cmake build fails in it), so its
  # directory is `<name>-rev-<vcsRevision>`: the same for the same lock, one per locked revision,
  # and never a version-pinned name. A name a build cannot use as it is fails evaluation.
  dirNameOf =
    name: pkg:
    let
      d =
        if lib.hasPrefix "#" pkg.version then
          "${name}-rev-${pkg.vcsRevision}"
        else
          "${name}-${pkg.version}";
    in
    if builtins.match "[A-Za-z0-9._+-]+" d == null then
      throw (
        "nimble.lock: the directory for ${name}, `${d}`, would hold a character outside "
        + "[A-Za-z0-9._+-]. Lock it by a plain version or by a revision."
      )
    else
      d;
in
if unknownOverrides != [ ] then
  throw (
    "overrides name packages nimble.lock does not hold: "
    + lib.concatStringsSep ", " unknownOverrides
  )
else if revProblems != [ ] then
  throw (
    "the flake input's revision is not the one nimble.lock holds for: "
    + lib.concatMapStringsSep ", " (
      n: "${n} (input ${overrides.${n}.rev}, lock ${allPackages.${n}.vcsRevision})"
    ) revProblems
    + ". Lock again against that revision, or point the input at it."
  )
else if problems != [ ] then
  throw (
    "nix/nimble-deps.json does not match nimble.lock for: "
    + lib.concatStringsSep ", " problems
    + ". Run `nix run .#update-nimble-deps`."
  )
else
  lib.mapAttrs (name: pkg: {
    inherit name;
    inherit (pkg) version;
    dirName = dirNameOf name pkg;
    src = fetchgit {
      inherit (pinned.${name}) url rev hash;
      fetchSubmodules = true;
    };
  }) locked
  # An overridden package is laid out under the name the lock gives it (G651), as a fetched one.
  // lib.mapAttrs (name: pkg: {
    inherit name;
    inherit (pkg) version;
    dirName = dirNameOf name pkg;
    src = overrides.${name}.outPath;
  }) overridden
