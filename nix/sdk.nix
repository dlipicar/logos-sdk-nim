# The SDK's flake body (stepW2-X-plan §3.1, §4 X0.6; DECISIONS G462): the toolchain every package
# builds with, the shared tooling as `lib`, lcn-gen and spectrace, and the SDK's own suites and lints.
# Inside the monorepo the root flake.nix calls it with the monorepo's tree; at the lift
# logos-sdk-nim's flake.nix calls it with its own, and this file does not change.
{
  nixpkgs,
  # Only for nph 0.7.0 (release-25.11 has 0.6.1, which formats differently).
  nixpkgs-nph,
  # The specs under implementation.
  logos-lips,
  # The tree this package builds from: `root`, the repository's root (a path, read at evaluation);
  # `nimSources`, the source set every Nim derivation builds from; and where the package's parts
  # sit in it, relative to `root`: `dir` (the package's own directory, the root `spectrace` takes
  # for it), `src`, `tests` and `nimble`. Optional, `srcPaths`: the package's sources for its
  # lints, `[ src ]` by default. A lifted SDK or daemon has its sources at the repository's root
  # beside its tools (stepW2-X-plan §3.1, option (c)), so `src` is the root and `srcPaths` names
  # the sources alone.
  tree,
}:
let
  inherit (nixpkgs) lib;

  systems = [
    "x86_64-linux"
    "aarch64-linux"
    "aarch64-darwin"
  ];
  forAllSystems = f: lib.genAttrs systems (system: f system);

  # [G433] Our packages' versions live in their nimble files, read here as the Nim pin is;
  # lint-packaging refuses a version written in a flake file.
  versionOf =
    file:
    let
      lines = lib.splitString "\n" (builtins.readFile file);
    in
    lib.head (lib.head (lib.remove null (map (builtins.match "^version = \"([0-9.]+)\".*") lines)));

  # [stepW2-X-plan §6] A nimble file's `nim` requirement, and whether a version meets it: core's is
  # exact (`== 2.2.14`), the SDK's and the daemon's a range (`>= 2.2.14 & < 2.3.0`).
  nimRequirementOf =
    file:
    lib.head (
      lib.head (
        lib.remove null (
          map (builtins.match "^requires \"nim ([^\"]+)\".*") (lib.splitString "\n" (builtins.readFile file))
        )
      )
    );
  meets =
    requirement: version:
    lib.all (
      clause:
      let
        m = builtins.match "(==|>=|<=|>|<) *([0-9.]+)" (lib.strings.trim clause);
        op = lib.elemAt m 0;
        c = builtins.compareVersions version (lib.elemAt m 1);
      in
      if m == null then
        throw "cannot read the Nim requirement `${requirement}`"
      else if op == "==" then
        c == 0
      else if op == ">=" then
        c >= 0
      else if op == ">" then
        c > 0
      else if op == "<=" then
        c <= 0
      else
        c < 0
    ) (lib.splitString "&" requirement);

  # [blocker 10; W2-P §3.4] A `path:` input has no revision, so `.rev` is never read bare.
  revOf = input: input.rev or "";

  # The Nim dependencies from a package's own lock (nix/nimble-deps.nix). `overrides` names the
  # packages a flake input provides instead of a fetch, as { logos_sdk = <input>; }.
  mkDeps =
    {
      pkgs,
      lockFile ? null,
      lock ? null,
      hashesFile,
      overrides ? { },
    }:
    import ./nimble-deps.nix (
      {
        inherit (pkgs) lib fetchgit;
        inherit lockFile hashesFile overrides;
      }
      // lib.optionalAttrs (lock != null) { inherit lock; }
    );

  # Each suite by its path from the repository root, where every suite runs.
  testFilesIn =
    root: dir:
    map (n: "${dir}/${n}") (
      lib.filter (n: lib.hasPrefix "test_" n && lib.hasSuffix ".nim" n) (
        builtins.attrNames (builtins.readDir (root + "/${dir}"))
      )
    );
  testFiles = testFilesIn tree.root tree.tests;
  srcPaths = tree.srcPaths or [ tree.src ];
  # [DECISIONS G670] What spectrace reads of a package, rooted at the package's directory: the
  # files `paths` names (relative to the tree's root). A package's spec checks run in its own, with
  # `--root .`, and a package below reads its upstreams' through `--sdk-root` and `--core-root`, so
  # each sees only what it will see after the lift. `specDataOf`: its spec data (`tree.spec`:
  # mirrors.toml, pins.toml, mirrors/), a source of its own, since inside the monorepo the one
  # spec/ is outside sdk/ and daemon/. `specClosedTiers`: the tiers no status may defer to (Tiers 1
  # to 4b are closed, docs/CONFORMANCE.md), for every package's gate.
  specTreeOf =
    tree: paths:
    lib.fileset.toSource {
      root = tree.root + "/${tree.dir}";
      fileset = lib.fileset.unions (map (p: tree.root + "/${p}") paths);
    };
  # [DECISIONS G676] A package's source directory relative to its own directory, as its tree
  # declares it: `src` in the monorepo and for core, `.` for the SDK and the daemon after the lift.
  # Its spec checks pass it to spectrace (`--src-dir`, and `--sdk-src-dir`/`--core-src-dir` below).
  srcDirOf =
    tree:
    if tree.src == tree.dir then
      "."
    else if tree.dir == "." then
      tree.src
    else
      assert lib.hasPrefix "${tree.dir}/" tree.src;
      lib.removePrefix "${tree.dir}/" tree.src;
  specDataOf =
    tree:
    let
      dir = tree.root + "/${tree.spec or "spec"}";
    in
    lib.fileset.toSource {
      root = dir;
      fileset = dir;
    };
  specClosedTiers = lib.concatMapStringsSep " " (t: "--closed-tier ${t}") [
    "1"
    "2"
    "3"
    "4"
    "4b"
  ];
  # The SDK's: its conformance tree (ledgers, the extract of core's, claims, inspection), its suites
  # and its sources (its two generated modules, and the code sites the re-pin's list names, G675);
  # and its spec data. The sources are `srcPaths`, not `src`: after the lift `src` is the SDK's
  # root (option (c)), which would bring its spec/ in a second time beside `specData`.
  specTree = specTreeOf tree (
    [
      "${tree.dir}/conformance"
      tree.tests
    ]
    ++ srcPaths
  );
  specData = specDataOf tree;
  specSrcDir = srcDirOf tree;
  # [DECISIONS I77 (8)] A tree's suites that load a Nim library at run time, which get no -msan
  # check on aarch64: its own nix/msan-dlopen-suites.json, written by
  # tools/sanitizer/dlopen_suites.py and compared by the affected-suites check.
  dlopenSuitesIn = root: (lib.importJSON (root + "/nix/msan-dlopen-suites.json")).suites;

  # The SDK's own Python tools bundled together so relative imports (`bump.py` -> `lint/packaging.py`,
  # `affected_suites.py` -> `lint/layers.py`, `dlopen_suites.py` -> `affected_suites.py`) resolve
  # inside the Nix store in both the monorepo and every lifted repository (stepW2-X-plan §4 X0.9).
  sdkTools = lib.fileset.toSource {
    root = ../tools;
    fileset = lib.fileset.unions [
      ../tools/affected_suites.py
      ../tools/lint/layers.py
      ../tools/lint/packaging.py
      ../tools/sanitizer/dlopen_suites.py
      ../tools/extract/bump.py
      ../tools/extract/overrides.py
    ];
  };

  sdkVersion = versionOf (tree.root + "/${tree.nimble}");

  perSystem =
    system:
    let
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ (import ./nim-overlay.nix) ];
      };
      # The overlay's Nim, asserted against a package's nimble file; the SDK's own below.
      nimFor =
        nimbleFile:
        let
          requirement = nimRequirementOf nimbleFile;
        in
        assert lib.assertMsg (meets requirement pkgs.nim-2_2.version)
          "${baseNameOf nimbleFile} requires Nim ${requirement}, but nix/nim-overlay.nix provides ${pkgs.nim-2_2.version}";
        pkgs.nim-2_2;
      nim = nimFor (tree.root + "/${tree.nimble}");
      nph = nixpkgs-nph.legacyPackages.${system}.nph;
      python = pkgs.python3.withPackages (ps: [
        ps.cbor2
        ps.blake3
      ]);
      mkNimDerivation = { nim, deps }: pkgs.callPackage ./nim-derivation.nix { inherit nim deps; };

      deps = mkDeps {
        inherit pkgs;
        lockFile = tree.root + "/nimble.lock";
        hashesFile = tree.root + "/nix/nimble-deps.json";
      };
      nimDerivation = mkNimDerivation { inherit nim deps; };

      # Both memory managers (refc modules link this code), and a release
      # build: INTERFACE §4.5 forbids build-mode-dependent bytes.
      baseVariants = [
        {
          suffix = "orc";
          flags = "--mm:orc";
        }
        {
          suffix = "refc";
          flags = "--mm:refc";
        }
        {
          suffix = "orc-release";
          flags = "--mm:orc -d:release";
        }
      ];
      # Sanitizers (switches in config.nims) on Linux: macOS has no MemorySanitizer, and
      # nixpkgs' clang 21 sanitizer runtimes do not start on macOS 27, so the Mac runs
      # `nimble test_asan` and `nimble test_tsan` with the Xcode toolchain instead.
      sanitizerVariants = lib.optionals pkgs.stdenv.hostPlatform.isLinux [
        {
          suffix = "asan";
          flags = "--mm:orc -d:asan";
          sanitizer = true;
        }
        {
          suffix = "tsan";
          flags = "--mm:orc -d:tsan";
          sanitizer = true;
        }
        {
          suffix = "msan";
          flags = "--mm:orc -d:msan";
          sanitizer = true;
          # llvm-symbolizer, for the reports' stack traces.
          nativeBuildInputs = [
            pkgs.clang
            pkgs.llvm
          ];
          # The Nix Nim build takes its C compiler from CC, which stdenv sets to gcc.
          setup = "export CC=clang";
          # On aarch64 a library loaded with dlopen reaches its thread-local variables
          # through TLS descriptors, which bypass the `__tls_get_addr` interceptor that
          # tells MemorySanitizer glibc initialized them: Nim's start-up in every such
          # library reads as uninitialized. x86_64 runs these suites (DECISIONS I77). The
          # list is every suite of the package's tree that loads a Nim library
          # (`dlopenSuites`, from tools/sanitizer/dlopen_suites.py), and the affected-suites
          # check fails when it is out of date.
          # Beside them, test_hosted_routes' run.mixed cases and test_kit_mixed's
          # cases skip themselves under MemorySanitizer on every architecture (DECISIONS
          # G342): their refc module libraries are built without the sanitizer, and an
          # uninstrumented library's writes read as uninitialized.
          skip =
            dlopenSuites: file:
            pkgs.stdenv.hostPlatform.isAarch64
            && lib.elem (lib.removeSuffix ".nim" (baseNameOf file)) dlopenSuites;
        }
      ];
      testVariants = baseVariants ++ sanitizerVariants;
      # [DECISIONS G442] Under a sanitizer the suite runs through tools/sanitizer/reports.sh: every
      # report, the suite's own and any child's (a Module Host's included), goes to a file in
      # the check's own directory, and the check fails on any, prints them, and fails if the
      # directory's marker is gone or a canary suite's canary is missing. A base variant's
      # command is the bare `nim c -r`, so its derivation does not change.
      sanitizerReports = ../tools/sanitizer/reports.sh;
      suiteRun =
        variant: file:
        if variant.sanitizer or false then
          "bash ${sanitizerReports} run --suite ${lib.removeSuffix ".nim" (baseNameOf file)} --dir \"$TMPDIR/sanitizer-reports\" -- "
        else
          "";

      # One check per suite and variant, `<suite>-<variant>`, each built from `src` and run from
      # its root. `extra` gives a suite's own attributes. `dlopenSuites` is the package's own list
      # of suites that load a Nim library (`lib.dlopenSuitesIn` of its tree).
      suiteChecks =
        {
          nimDerivation,
          src,
          files,
          dlopenSuites,
          extra ? (_: { }),
        }:
        lib.listToAttrs (
          lib.concatMap (
            file:
            map (
              variant:
              let
                name = "${lib.removeSuffix ".nim" (baseNameOf file)}-${variant.suffix}";
              in
              lib.nameValuePair name (
                nimDerivation (
                  {
                    inherit name src;
                    nativeBuildInputs = variant.nativeBuildInputs or [ ];
                    buildPhase = ''
                      runHook preBuild
                      ${variant.setup or ""}
                      ${suiteRun variant file}nim c -r ${variant.flags} --outdir:build ${file}
                      runHook postBuild
                    '';
                  }
                  // lib.optionalAttrs (variant.sanitizer or false) {
                    # The sanitizers do not intercept _FORTIFY_SOURCE's checked libc calls.
                    hardeningDisable = [
                      "fortify"
                      "fortify3"
                    ];
                  }
                  // extra file
                )
              )
            ) (lib.filter (variant: !(variant.skip or (_: _: false)) dlopenSuites file) testVariants)
          ) files
        );

      specRaw = "${logos-lips}/docs/logos-core/raw";

      # Requirement traceability and spec mirrors against the pinned specs;
      # pass --specs <dir> to compare with another revision.
      spectrace = pkgs.writeShellApplication {
        name = "spectrace";
        runtimeInputs = [ python ];
        text = ''
          export SPECTRACE_SPECS="''${SPECTRACE_SPECS:-${specRaw}}"
          export SPECTRACE_REV="''${SPECTRACE_REV:-${revOf logos-lips}}"
          exec python3 ${../tools/spectrace/spectrace.py} "$@"
        '';
      };
      # [DECISIONS G670] A package's spec check: `command` run in `src`, its `specTree`.
      specCheck =
        src: name: command:
        pkgs.runCommand name { nativeBuildInputs = [ spectrace python ]; } ''
          cd ${src}
          # A subshell: under `set -e` a failure before the last step of an
          # `a && b` list would not stop the script, and the check would pass.
          ( ${command} ) || exit 1
          touch $out
        '';
      sdkSpec =
        cmd: "spectrace --package sdk --root . --src-dir ${specSrcDir} --spec-dir ${specData} ${cmd}";

      # INTERFACE §2.1-§2.3, §2.5, §5.2 C type headers (types only, D29).
      lcnGen = nimDerivation {
        pname = "lcn-gen";
        version = sdkVersion;
        src = tree.nimSources;
        buildPhase = ''
          runHook preBuild
          nim c -d:release --outdir:build/bin ${tree.src}/lcn_gen.nim
          runHook postBuild
        '';
        installPhase = ''
          install -Dm755 build/bin/lcn_gen $out/bin/lcn-gen
        '';
        meta.mainProgram = "lcn-gen";
      };

      updateNimbleDeps = pkgs.writeShellApplication {
        name = "update-nimble-deps";
        runtimeInputs = [
          pkgs.jq
          pkgs.nix-prefetch-git
          pkgs.git
          pkgs.nix
        ];
        text = builtins.readFile ./update-nimble-deps.sh;
      };
      bump = pkgs.writeShellApplication {
        name = "bump";
        runtimeInputs = [
          python
          pkgs.git
          pkgs.nimble
          nim
        ];
        text = ''
          exec python3 -I ${sdkTools}/extract/bump.py "$@"
        '';
      };
      overrides = pkgs.writeShellApplication {
        name = "overrides";
        runtimeInputs = [
          python
          pkgs.git
        ];
        text = ''
          exec python3 -I ${sdkTools}/extract/overrides.py "$@"
        '';
      };

      # Repository-level checks for each lifted repository (`lint-packaging`, `lint-layers`,
      # `affected-suites`), built with the SDK's bundled tools (stepW2-X-plan §4 X0.9).
      repoChecks =
        {
          package,
          tree,
          baseNimbles ? [ ],
        }:
        let
          wholeTree = lib.cleanSourceWith {
            src = tree.root;
            filter =
              path: _:
              let
                name = baseNameOf path;
              in
              !(lib.elem name [ ".git" "build" "nimbledeps" "nimcache" ] || lib.hasPrefix "result" name);
          };
          baseFlags = lib.concatMapStringsSep " " (
            f: "--base-nimble ${lib.escapeShellArg "${f}"}"
          ) baseNimbles;
        in
        {
          lint-packaging = pkgs.runCommand "lint-packaging" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${wholeTree}
            python3 -I ${sdkTools}/lint/packaging.py --self-test
            python3 -I ${sdkTools}/lint/packaging.py --package ${lib.escapeShellArg package} ${baseFlags}
            touch $out
          '';
          lint-layers = pkgs.runCommand "lint-layers" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${tree.nimSources}
            python3 -I ${sdkTools}/lint/layers.py --self-test
            python3 -I ${sdkTools}/lint/layers.py --config ${tree.root + "/tools/lint/layers.toml"}
            touch $out
          '';
          affected-suites = pkgs.runCommand "affected-suites" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${tree.nimSources}
            python3 -I ${sdkTools}/affected_suites.py --self-test --root .
            python3 -I ${sdkTools}/sanitizer/dlopen_suites.py --self-test --root .
            python3 -I ${sdkTools}/sanitizer/dlopen_suites.py --root . --check ${tree.root + "/nix/msan-dlopen-suites.json"}
            touch $out
          '';
        };

      # The lints each package runs over its own tree, with the SDK's tools: nph, no `?` inside a
      # half-built constructor (I77), no local first written in a branch and written again after it
      # (I92; Nim#26725), and every C-callable procedure registering its thread first (G464-G467).
      # `code` is the package's Nim directories, `formatted` what nph checks, `callbacks` where
      # its C-callable procedures are.
      lintChecks =
        {
          src,
          code,
          formatted,
          callbacks,
        }:
        {
          nph = pkgs.runCommand "nph-check" { nativeBuildInputs = [ nph ]; } ''
            cd ${src}
            nph --check ${lib.escapeShellArgs formatted}
            touch $out
          '';
          lint-ctor-try = pkgs.runCommand "lint-ctor-try" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${src}
            python3 ${../tools/lint/ctortry.py} --self-test
            python3 ${../tools/lint/ctortry.py} ${lib.escapeShellArgs code}
            touch $out
          '';
          lint-first-write = pkgs.runCommand "lint-first-write" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            cd ${src}
            python3 ${../tools/lint/firstwrite.py} --self-test
            python3 ${../tools/lint/firstwrite.py} ${lib.escapeShellArgs code}
            touch $out
          '';
          lint-callbacks = pkgs.runCommand "lint-callbacks" { nativeBuildInputs = [ lcnGen ]; } ''
            cd ${src}
            lcn-gen lint-callbacks --self-test
            lcn-gen lint-callbacks ${lib.escapeShellArgs callbacks}
            touch $out
          '';
        };

      # The test-hook rule (sdk/src/logos_sdk/base/testhooks.nim; D27 revised 2026-11-13, I89):
      # no deployment output holds the marker, and a probe built with the define does, so the
      # search is not vacuous. Each package checks its own deployment outputs: its packages and
      # apps except the toolchain and the test runners, which are test builds. The probes are
      # built from the SDK's tree, whose marker they probe: its tests/support/ (stepW2-X-plan §4
      # X0.6, X0.8). [IMPL]
      probes = "${tree.tests}/support";
      noTestHooks =
        deployed:
        nimDerivation {
          name = "no-test-hooks";
          src = tree.nimSources;
          buildPhase = ''
            runHook preBuild
            marker=LCN_TEST_HOOKS_BUILD
            for p in ${lib.escapeShellArgs (map toString deployed)}; do
              if grep -rlaF "$marker" "$p"; then
                echo "a deployment output holds test hooks: $p"
                exit 1
              fi
            done
            nim c --hints:off -d:lcnTestHooks --outdir:build ${probes}/hookprobe.nim
            if ! grep -qaF "$marker" build/hookprobe; then
              echo "the probe built with the define holds no marker"
              exit 1
            fi
            # [DECISIONS G438] The same for a strict confined kit's marker.
            strict=LCN_KIT_STRICT_DESTROY_BUILD
            for p in ${lib.escapeShellArgs (map toString deployed)}; do
              if grep -rlaF "$strict" "$p"; then
                echo "a deployment output is a strict-destroy kit build: $p"
                exit 1
              fi
            done
            nim c --hints:off -d:lcnKitStrictDestroy --outdir:build ${probes}/strictprobe.nim
            if ! grep -qaF "$strict" build/strictprobe; then
              echo "the probe built with lcnKitStrictDestroy holds no marker"
              exit 1
            fi
            runHook postBuild
          '';
        };
      # A package's deployment outputs, from its packages and apps.
      deployedOf =
        packages: apps:
        let
          notDeployed = [
            "nim"
            "nph"
          ];
        in
        lib.attrValues (removeAttrs packages notDeployed)
        ++ map (a: a.program) (lib.attrValues (removeAttrs apps notDeployed));

      # The mobile runners, each a function of a package's suites (stepW2-X-plan §3.1, §7).
      # Android: its SDK and emulator runner (nix/android.nix), on x86_64 Linux hosts only, where
      # the emulator has KVM. Not part of `checks`.
      android =
        {
          nimDerivation,
          nimSources,
          testFiles,
        }:
        if system == "x86_64-linux" then
          import ./android.nix {
            inherit
              lib
              pkgs
              nixpkgs
              system
              nimDerivation
              nimSources
              testFiles
              ;
            # Not the host's sanitizers (DECISIONS I46): the NDK's clang has no
            # MemorySanitizer for Android, and links the others' runtimes as shared
            # libraries, which the suites' static check refuses (G124).
            testVariants = baseVariants;
          }
        else
          null;
      # iOS simulator runner (nix/ios.nix); Apple silicon hosts with Xcode.
      ios =
        {
          nim,
          deps,
          nimSources,
          testFiles,
        }:
        if system == "aarch64-darwin" then
          import ./ios.nix {
            inherit
              lib
              pkgs
              nim
              nimSources
              testVariants
              deps
              testFiles
              ;
          }
        else
          null;

      packages = {
        inherit nim nph spectrace;
        lcn-gen = lcnGen;
      };
      apps = {
        update-nimble-deps = {
          type = "app";
          program = lib.getExe updateNimbleDeps;
        };
        spectrace = {
          type = "app";
          program = lib.getExe spectrace;
        };
        lcn-gen = {
          type = "app";
          program = lib.getExe lcnGen;
        };
        bump = {
          type = "app";
          program = lib.getExe bump;
        };
        overrides = {
          type = "app";
          program = lib.getExe overrides;
        };
      };
      checks =
        suiteChecks {
          inherit nimDerivation;
          src = tree.nimSources;
          files = testFiles;
          dlopenSuites = dlopenSuitesIn tree.root;
        }
        // lintChecks {
          src = tree.nimSources;
          code = srcPaths ++ [ tree.tests ];
          formatted = srcPaths ++ [
            tree.tests
            tree.nimble
          ];
          callbacks = srcPaths;
        }
        // {
          no-test-hooks = noTestHooks (deployedOf packages apps);
          # [DECISIONS G442] The sanitizer checks' report script over made-up directories and stub
          # suites, without a sanitizer: the causes, the printing, the marker, the canaries.
          sanitizer-reports = pkgs.runCommand "sanitizer-reports" { } ''
            bash ${../tools/sanitizer/reports.sh} self-test
            touch $out
          '';
          # [DECISIONS G651] The lock reader's dependency directories (`mkDeps`), laid out by
          # nim-derivation.nix from a fixture lock: results pinned by version, unittest2 by revision
          # (version `#<rev>`), both at core's own locked revisions. No directory holds a `#` or
          # whitespace, nimble.paths names exactly those directories, and a version a build cannot
          # use fails evaluation. The SDK's, since the reader and the layout are its tooling
          # (stepW2-X-plan §4 X0.6).
          nimble-deps-dirnames =
            let
              readFixture =
                args:
                mkDeps (
                  {
                    inherit pkgs;
                    hashesFile = ./tests/dirnames/fixture-deps.json;
                  }
                  // args
                );
              fixtureDeps = readFixture { lockFile = ./tests/dirnames/fixture.lock; };
              fixture = builtins.fromJSON (builtins.readFile ./tests/dirnames/fixture.lock);
              withVersion = version:
                fixture
                // {
                  packages = fixture.packages // {
                    results = fixture.packages.results // {
                      inherit version;
                    };
                  };
                };
              # A control first, so the refusal below is the directory name's and not the hashes'.
              control = (readFixture { lock = withVersion "0.5.1"; }).results.dirName;
              spaced = builtins.tryEval (readFixture { lock = withVersion "0.5.1 beta"; }).results.dirName;
              fixtureDerivation = mkNimDerivation {
                inherit nim;
                deps = fixtureDeps;
              };
            in
            assert lib.assertMsg (control == "results-0.5.1") "the control fixture names results-0.5.1";
            assert lib.assertMsg (!spaced.success) "a version with a space must fail evaluation";
            fixtureDerivation {
              pname = "nimble-deps-dirnames";
              version = "0";
              dontUnpack = true;
              buildPhase = ''
                runHook preBuild
                ls nimbledeps/pkgs2 | sort > dirs.txt
                cat dirs.txt
                if grep -nE '[#[:space:]]' dirs.txt; then
                  echo "a dependency directory holds a # or whitespace"; exit 1
                fi
                # The fixture's two names: the version-pinned one unchanged, the revision-pinned one
                # by its revision.
                printf '%s\n' results-0.5.1 unittest2-rev-19701632b4f287b3012a5e435a9d829b0f66c605 \
                  | sort > expected.txt
                diff expected.txt dirs.txt
                [ "$(sed -n 1p nimble.paths)" = --noNimblePath ]
                sed -n '2,$p' nimble.paths \
                  | sed -nE "s|^--path:\"$PWD/nimbledeps/pkgs2/([^/\"]+)(/[^\"]*)?\"\$|\1|p" \
                  | sort > named.txt
                [ "$(sed -n '2,$p' nimble.paths | wc -l)" -eq "$(wc -l < named.txt)" ]
                diff dirs.txt named.txt
                runHook postBuild
              '';
            };
          # [DECISIONS G462, G651] The lock reader's `overrides`, on G651's fixture lock. An input at
          # the lock's revision replaces the fetch under the lock's directory name, a revision-pinned
          # one by its revision too. A package not overridden is still fetched, though the hashes
          # file lists both. An input at another revision, and a name the lock lacks, fail
          # evaluation; a `path:` input, with no revision, is taken unchecked. Then one layout on
          # disk: unittest2, pinned by revision, from a marked copy of its source as the input, beside
          # the fetched results, so the reader's overrides and G651's names meet in one build.
          nimble-deps-overrides =
            let
              lockFile = ./tests/dirnames/fixture.lock;
              fixture = builtins.fromJSON (builtins.readFile lockFile);
              read =
                overrides:
                mkDeps {
                  inherit pkgs lockFile overrides;
                  hashesFile = ./tests/dirnames/fixture-deps.json;
                };
              revOf = n: fixture.packages.${n}.vcsRevision;
              input = rev: {
                outPath = ./tests/dirnames;
                inherit rev;
              };
              fails = overrides: !(builtins.tryEval (read overrides)).success;
              byVersion = read { results = input (revOf "results"); };
              byRevision = read { unittest2 = input (revOf "unittest2"); };
              byPath = read { results.outPath = ./tests/dirnames; };
              # The input is the fetched source with a marker, so the build can tell it from the fetch.
              marked = pkgs.runCommand "unittest2-override-input" { } ''
                cp -r ${(read { }).unittest2.src} $out
                chmod -R u+w $out
                touch $out/override-input
              '';
              unittest2Dir = "unittest2-rev-${revOf "unittest2"}";
              layout = mkNimDerivation {
                inherit nim;
                deps = read {
                  unittest2 = {
                    outPath = "${marked}";
                    rev = revOf "unittest2";
                  };
                };
              };
            in
            assert lib.assertMsg (!(fails { })) "the control, no overrides, evaluates";
            assert lib.assertMsg (
              byVersion.results.src == ./tests/dirnames && byVersion.results.dirName == "results-0.5.1"
            ) "an input at the lock's revision replaces results' fetch, under results-0.5.1";
            assert lib.assertMsg (lib.isDerivation byVersion.unittest2.src) "a package not overridden is still fetched";
            assert lib.assertMsg (
              byRevision.unittest2.dirName == "unittest2-rev-${revOf "unittest2"}"
            ) "a revision-pinned override is laid out by its revision (G651)";
            assert lib.assertMsg (byPath.results.src == ./tests/dirnames) "a path input, with no revision, is taken";
            assert lib.assertMsg (fails {
              results = input "0000000000000000000000000000000000000000";
            }) "an input at another revision fails evaluation";
            assert lib.assertMsg (fails { nosuch = input "0"; }) "an override the lock lacks fails evaluation";
            layout {
              pname = "nimble-deps-overrides";
              version = "0";
              dontUnpack = true;
              buildPhase = ''
                runHook preBuild
                ls nimbledeps/pkgs2 | sort > dirs.txt
                cat dirs.txt
                printf '%s\n' results-0.5.1 ${unittest2Dir} | sort > expected.txt
                diff expected.txt dirs.txt
                # unittest2's directory holds the input, and results' the fetch.
                [ -e nimbledeps/pkgs2/${unittest2Dir}/override-input ]
                [ ! -e nimbledeps/pkgs2/results-0.5.1/override-input ]
                grep -qF "/nimbledeps/pkgs2/${unittest2Dir}" nimble.paths
                runHook postBuild
              '';
            };
          # [DECISIONS G670] The SDK's spec checks over its own tree; spectrace's self-tests run
          # here, beside the tool.
          spec-mirrors = specCheck specTree "spec-mirrors" "spectrace mirror --self-test && ${sdkSpec "mirror"}";
          spec-pins = specCheck specTree "spec-pins" "spectrace pins --self-test && ${sdkSpec "pins"}";
          spec-ledger = specCheck specTree "spec-ledger" (sdkSpec "check");
          spec-owners = specCheck specTree "spec-owners" "spectrace owners --self-test && ${sdkSpec "owners"}";
          spec-gate = specCheck specTree "spec-gate" "spectrace gate --self-test && ${sdkSpec "gate ${specClosedTiers}"}";
        };
    in
    {
      # What a dependent builds with (`lib.forSystem`).
      toolchain = {
        inherit
          pkgs
          nim
          nimFor
          nph
          python
          mkNimDerivation
          baseVariants
          testVariants
          suiteChecks
          lintChecks
          repoChecks
          noTestHooks
          deployedOf
          android
          ios
          spectrace
          specCheck
          lcnGen
          ;
      };
      inherit
        packages
        apps
        checks
        deps
        nimDerivation
        ;
      devShell = pkgs.mkShell {
        packages = [
          nim
          pkgs.nimble
          nph
          python
          pkgs.jq
          # Nimble shells out to git; on macOS the /usr/bin/git shim fails inside the shell.
          pkgs.git
          pkgs.nix-prefetch-git
          spectrace
        ];
      };
    };

  bySystem = forAllSystems perSystem;
in
{
  # The shared tooling, for core, the daemon and the module repositories (stepW2-X-plan §3.1):
  # dependents call it and never copy it.
  lib = {
    inherit
      systems
      forAllSystems
      versionOf
      nimRequirementOf
      meets
      revOf
      mkDeps
      testFilesIn
      dlopenSuitesIn
      specTreeOf
      specDataOf
      srcDirOf
      specClosedTiers
      ;
    # The toolchain and the check builders for one system.
    forSystem = system: bySystem.${system}.toolchain;
    repoChecks =
      {
        system,
        package,
        tree,
        baseNimbles ? [ ],
      }:
      bySystem.${system}.toolchain.repoChecks { inherit package tree baseNimbles; };
    ciLayout = import ./ci-layout.nix { inherit lib; };
  };
  overlays.default = import ./nim-overlay.nix;
  inherit
    tree
    specTree
    specData
    specSrcDir
    ;
  version = sdkVersion;
  inherit testFiles;
  packages = forAllSystems (system: bySystem.${system}.packages);
  apps = forAllSystems (system: bySystem.${system}.apps);
  checks = forAllSystems (system: bySystem.${system}.checks);
  devShells = forAllSystems (system: {
    default = bySystem.${system}.devShell;
  });
  formatter = forAllSystems (system: bySystem.${system}.toolchain.nph);
}
