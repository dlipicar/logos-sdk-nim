{
  description = "logos-sdk-nim: Logos Core's layer 1, its generators and the module kit, in Nim";

  inputs = {
    # The monorepo's pins at the lift, carried over as they were.
    nixpkgs.url = "github:NixOS/nixpkgs/cd648d6ea62bc0ffba91e61fcfe5e33c1e2004b1";
    # Only for nph 0.7.0 (release-25.11 has 0.6.1, which formats differently).
    nixpkgs-nph.url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
    # The specs under implementation.
    logos-lips = {
      url = "git+https://github.com/logos-co/logos-lips?ref=draft/logos-core-module-specs&rev=6cac8335af8cea0e5d4e2f9ccb2e584c5b27a7c2";
      flake = false;
    };
  };

  # [stepW2-X-plan §3.1, §5, §7; DECISIONS G462] Written at the lift by logos-core-nim's
  # tools/extract/lift.py. nix/sdk.nix is the SDK's flake body, unchanged from the monorepo, called
  # with this repository's tree, and its outputs are this flake's: core and the daemon take the SDK
  # as an input and read the body's `lib`, `tree` and `testFiles` from it. This file adds what the
  # monorepo's root flake did for the SDK: the mobile runners over its suites, CI's groups and the
  # Android shell.
  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-nph,
      logos-lips,
    }:
    let
      inherit (nixpkgs) lib;
      # Every Nim derivation's source: the repository without its CI and flake files, so a change
      # there rebuilds nothing.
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
        inherit nixpkgs nixpkgs-nph logos-lips;
        tree = {
          root = ./.;
          inherit nimSources;
          dir = ".";
          # Option (c): the sources sit at the root, beside the tools (stepW2-X-plan §3.1).
          src = ".";
          srcPaths = [
            "logos_sdk"
            "logos_sdk.nim"
            "lcn_gen.nim"
          ];
          tests = "tests";
          nimble = "logos_sdk.nimble";
          spec = "spec";
        };
      };

      # The mobile runners over the SDK's suites, exported (planning's ruling; stepW2-X-plan §7).
      # Android: x86_64 Linux hosts only, where the emulator has KVM. iOS: Apple silicon hosts with
      # Xcode. Not part of `checks`.
      perSystem =
        system:
        let
          t = sdk.lib.forSystem system;
          deps = sdk.lib.mkDeps {
            inherit (t) pkgs;
            lockFile = ./nimble.lock;
            hashesFile = ./nix/nimble-deps.json;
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
          };
          ios = t.ios {
            inherit (t) nim;
            inherit deps nimSources;
            inherit (sdk) testFiles;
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
        }
      );

      # CI's groups (nix/ci-layout.nix). Small: one shard each, with weights from
      # tools/ci_weights.py (stepW2-X-plan §7); the counts match .github/workflows/ci.yml's.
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
          # adb, the emulator and the NDK, for working on a device by hand.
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
