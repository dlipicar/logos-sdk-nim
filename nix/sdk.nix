# The Nim module-kit SDK's flake body: delegates the shared toolchain, lock reader,
# spectrace, and lint machinery to `logos-sdk-common`, builds `lcn-gen`, and wires
# the Nim SDK's own suites, lints, and spec checks.
{
  nixpkgs,
  logos-sdk-common,
  tree,
}:
let
  inherit (nixpkgs) lib;
  commonLib = logos-sdk-common.lib;
  inherit (commonLib)
    forAllSystems
    versionOf
    mkDeps
    testFilesIn
    dlopenSuitesIn
    specTreeOf
    srcDirOf
    specClosedTiers
    ;

  testFiles = testFilesIn tree.root tree.tests;
  srcPaths = tree.srcPaths or [ tree.src ];
  specTree = specTreeOf tree (
    [
      "${tree.dir}/conformance"
      tree.tests
    ]
    ++ srcPaths
  );
  specSrcDir = srcDirOf tree;
  sdkVersion = versionOf (tree.root + "/${tree.nimble}");

  perSystem =
    system:
    let
      t = commonLib.forSystem system;
      inherit (t)
        pkgs
        nimFor
        mkNimDerivation
        suiteChecks
        lintChecks
        noTestHooks
        deployedOf
        specCheck
        ;
      nim = nimFor (tree.root + "/${tree.nimble}");
      deps = mkDeps {
        inherit pkgs;
        lockFile = tree.root + "/nimble.lock";
        hashesFile = tree.root + "/nix/nimble-deps.json";
        overrides = {
          logos_sdk_common = logos-sdk-common;
        };
      };
      nimDerivation = mkNimDerivation { inherit nim deps; };

      sdkSpec =
        cmd:
        "spectrace --package sdk --root . --common-root ${logos-sdk-common.specTree} --common-src-dir ${logos-sdk-common.specSrcDir} --src-dir ${specSrcDir} ${cmd}";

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

      packages = {
        inherit (t) nim nph spectrace;
        lcn-common = t.lcnCommon;
        lcn-conform = logos-sdk-common.packages.${system}.lcn-conform;
        lcn-gen = lcnGen;
      };
      # Without common's mobile runners: `no-test-hooks` reads every app's program, and
      # test-android's closure is every suite of common, built for two Android ABIs.
      apps =
        removeAttrs logos-sdk-common.apps.${system} [
          "test-android"
          "test-ios"
        ]
        // {
          lcn-gen = {
            type = "app";
            program = lib.getExe lcnGen;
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
          spec-ledger = specCheck specTree "spec-ledger" (sdkSpec "check");
          spec-owners = specCheck specTree "spec-owners" (sdkSpec "owners");
          spec-gate = specCheck specTree "spec-gate" (sdkSpec "gate ${specClosedTiers}");
        };
    in
    {
      toolchain = t // {
        inherit nim lcnGen;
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
          t.nph
          t.python
          pkgs.jq
          pkgs.git
          pkgs.nix-prefetch-git
          t.spectrace
        ];
      };
    };

  bySystem = forAllSystems perSystem;
in
{
  lib = commonLib // {
    forSystem = system: bySystem.${system}.toolchain;
  };
  overlays = logos-sdk-common.overlays;
  inherit
    tree
    specTree
    specSrcDir
    ;
  specData = logos-sdk-common.specData;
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
