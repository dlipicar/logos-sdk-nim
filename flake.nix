{
  description = "logos-sdk-nim: Logos Core's Nim module kit, typed call helpers, and lcn-gen";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/cd648d6ea62bc0ffba91e61fcfe5e33c1e2004b1";
    # Only for nph 0.7.0 (release-25.11 has 0.6.1, which formats differently).
    nixpkgs-nph.url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
    # The specs under implementation.
    logos-lips = {
      url = "git+https://github.com/logos-co/logos-lips?ref=draft/logos-core-module-specs&rev=6cac8335af8cea0e5d4e2f9ccb2e584c5b27a7c2";
      flake = false;
    };
    logos-sdk-common = {
      url = "github:logos-co/logos-sdk-common";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.nixpkgs-nph.follows = "nixpkgs-nph";
      inputs.logos-lips.follows = "logos-lips";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-nph,
      logos-lips,
      logos-sdk-common,
    }:
    let
      inherit (nixpkgs) lib;
      nimSources = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.difference ./. (
          lib.fileset.unions (
            map lib.fileset.maybeMissing [
              ./.github
              ./flake.nix
              ./flake.lock
            ]
          )
        );
      };
      sdk = import ./nix/sdk.nix {
        inherit nixpkgs logos-sdk-common;
        tree = {
          root = ./.;
          inherit nimSources;
          dir = ".";
          src = ".";
          srcPaths = [
            "logos_sdk"
            "logos_sdk.nim"
            "lcn_gen.nim"
          ];
          tests = "tests";
          nimble = "logos_sdk.nimble";
        };
      };

      perSystem =
        system:
        let
          t = sdk.lib.forSystem system;
          deps = sdk.lib.mkDeps {
            inherit (t) pkgs;
            lockFile = ./nimble.lock;
            hashesFile = ./nix/nimble-deps.json;
            overrides = {
              logos_sdk_common = logos-sdk-common;
            };
          };
          nimDerivation = t.mkNimDerivation {
            inherit (t) nim;
            inherit deps;
          };
        in
        {
          inherit (t) pkgs nim;
          android = t.android {
            inherit nimDerivation nimSources;
            inherit (sdk) testFiles;
            mobileList = ./tests/mobile.list;
            packageRoots = {
              LCN_COMMON_ROOT = logos-sdk-common.tree.nimSources;
              LCN_SDK_NIM_ROOT = nimSources;
            };
          };
          ios = t.ios {
            inherit (t) nim;
            inherit deps nimSources;
            inherit (sdk) testFiles;
            mobileList = ./tests/mobile.list;
          };
        };
      bySystem = sdk.lib.forAllSystems perSystem;
    in
    sdk
    // {
      packages = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        sdk.packages.${system}
        // lib.optionalAttrs (s.android != null) {
          android-sdk = s.android.sdk.androidsdk;
          android-suites-x86_64 = s.android.suites-x86_64;
          android-suites-arm64 = s.android.suites-arm64;
        }
      );

      apps = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        sdk.apps.${system}
        // lib.optionalAttrs (s.android != null) {
          test-android = {
            type = "app";
            program = lib.getExe s.android.testAndroid;
          };
        }
        // lib.optionalAttrs (s.ios != null) {
          test-ios = {
            type = "app";
            program = lib.getExe s.ios.testIos;
          };
        }
      );

      checks = sdk.lib.forAllSystems (
        system:
        sdk.checks.${system}
        // sdk.lib.repoChecks {
          inherit system;
          package = "sdk";
          inherit (sdk) tree;
          mobileList = ./tests/mobile.list;
          baseNimbles = [
            (logos-sdk-common.tree.root + "/${logos-sdk-common.tree.nimble}")
          ];
          baseLocks = [
            (logos-sdk-common.tree.root + "/nimble.lock")
          ];
        }
      );

      legacyPackages = sdk.lib.forAllSystems (
        system:
        sdk.lib.ciLayout {
          inherit (bySystem.${system}) pkgs;
          checks = self.checks.${system};
          shardCount = _: 1;
          headMinutes = null;
          weights =
            if builtins.pathExists ./nix/ci-weights.json then lib.importJSON ./nix/ci-weights.json else { };
        }
      );

      devShells = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        sdk.devShells.${system}
        // lib.optionalAttrs (s.android != null) {
          android = s.pkgs.mkShell {
            packages = [
              s.nim
              s.pkgs.nimble
              s.android.sdk.androidsdk
            ];
            ANDROID_SDK_ROOT = "${s.android.sdk.androidsdk}/libexec/android-sdk";
            ANDROID_NDK_ROOT = "${s.android.sdk.ndk-bundle}/libexec/android-sdk/ndk-bundle";
          };
        }
      );
    };
}
