{
  description = "envsubst for systemd credentials";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    advisory-db = {
      url = "github:rustsec/advisory-db";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      advisory-db,
      ...
    }:
    let
      lib = nixpkgs.lib;
      recursiveMerge = with lib; foldl recursiveUpdate { };
    in
    recursiveMerge [
      (flake-utils.lib.eachDefaultSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};

          llvmCovEnv = {
            LLVM_COV = "${pkgs.rustc.llvmPackages.llvm}/bin/llvm-cov";
            LLVM_PROFDATA = "${pkgs.rustc.llvmPackages.llvm}/bin/llvm-profdata";
          };

          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./Cargo.toml
              ./Cargo.lock
              ./deny.toml
              ./src
              ./tests
            ];
          };

          cargoCheck =
            name: nativeBuildInputs: command:
            pkgs.stdenv.mkDerivation {
              name = "systemd-credsubst-${name}";
              inherit src;
              strictDeps = true;
              env = llvmCovEnv;
              cargoDeps = pkgs.rustPlatform.importCargoLock { lockFile = ./Cargo.lock; };
              nativeBuildInputs = [
                pkgs.cargo
                pkgs.clippy
                pkgs.rustc
                pkgs.rustfmt
                pkgs.rustPlatform.cargoSetupHook
              ]
              ++ nativeBuildInputs;
              buildPhase = ''
                runHook preBuild
                export CARGO_HOME=$(mktemp -d)
                mkdir -p $out
                ${command}
                runHook postBuild
              '';
              dontInstall = true;
            };
        in
        {
          packages.systemd-credsubst = pkgs.callPackage ./default.nix { };

          packages.default = self.packages.${system}.systemd-credsubst;

          packages.install = pkgs.${if pkgs.stdenv.isLinux then "pkgsStatic" else "pkgs"}.callPackage (
            { uutils-coreutils, rustPlatform }:
            rustPlatform.buildRustPackage (finalAttrs: {
              inherit (uutils-coreutils) version src doCheck;
              pname = "install";
              cargoLock.lockFile = "${finalAttrs.src}/Cargo.lock";
              cargoBuildFlags = "-p uu_${finalAttrs.pname}";
              meta.mainProgram = finalAttrs.pname;
            })
          ) { };

          checks = {
            packages = pkgs.linkFarmFromDrvs "build-all-packages" (lib.attrValues self.packages.${system});

            systemd-credsubst-clippy = cargoCheck "clippy" [ ] ''
              cargo clippy --release --locked --all-targets -- --warn clippy::pedantic --deny warnings
            '';

            systemd-credsubst-doc = cargoCheck "doc" [ ] ''
              cargo doc --release --locked --no-deps
            '';

            systemd-credsubst-fmt = cargoCheck "fmt" [ ] ''
              cargo fmt -- --check
            '';

            systemd-credsubst-audit = cargoCheck "audit" [ pkgs.cargo-audit ] ''
              cargo audit --no-fetch --db ${advisory-db} --ignore yanked
            '';

            systemd-credsubst-deny = cargoCheck "deny" [ pkgs.cargo-deny ] ''
              cargo --offline deny check bans licenses sources
            '';

            # On Linux, also collect coverage for Codecov
            systemd-credsubst-nextest =
              if pkgs.stdenv.hostPlatform.isLinux then
                cargoCheck "nextest" [ pkgs.cargo-nextest pkgs.cargo-llvm-cov ] ''
                  cargo llvm-cov nextest --cargo-profile release --codecov --output-path $out/codecov.json
                ''
              else
                cargoCheck "nextest" [ pkgs.cargo-nextest ] ''
                  cargo nextest run --cargo-profile release
                '';
          };

          devShells.default = pkgs.mkShell {
            inputsFrom = lib.attrValues self.checks.${system};
            env = llvmCovEnv // {
              RUST_SRC_PATH = pkgs.rustPlatform.rustLibSrc;
            };
          };
        }
      ))

      #
      # LINUX OUTPUTS
      #
      (flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          packages.systemd-credsubst-static = pkgs.pkgsStatic.callPackage ./default.nix { };

          packages.default = self.packages.${system}.systemd-credsubst-static;

          checks.systemd-credsubst-nixos-test =
            pkgs.callPackage ./nixos/tests/nixos-test-systemd-credsubst.nix
              {
                systemd-credsubst = self.packages.${system}.default;
              };

          checks.systemd-credsubst-nixos-test-mk-load-credential-option =
            pkgs.callPackage ./nixos/tests/nixos-test-mk-load-credential-option
              {
                systemdCredsubstOverlay = self.overlays.default;
              };
        }
      ))

      #
      # FORMATTER
      #
      (flake-utils.lib.eachDefaultSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          formatter = pkgs.nixfmt-tree;
        }
      ))

      {
        lib = import ./nixos/lib { inherit (nixpkgs) lib; };
      }

      #
      # SYSTEM-INDEPENDENT OUTPUTS
      #
      {
        overlays.default = final: _prev: {
          systemd-credsubst = self.packages.${final.stdenv.hostPlatform.system}.default;
          systemd-credsubst-lib = self.lib;
        };
      }
    ];
}
