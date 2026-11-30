{
  description = "OUTSCALE guest agent";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    fenix = {
      url = "github:nix-community/fenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    crane.url = "github:ipetkov/crane";

    libzmq = {
      url = "github:zeromq/libzmq/46493370217ac135246617fa2f6ac819d8b61bfc";
      flake = false;
    };
  };

  outputs = {
    self,
    nixpkgs,
    fenix,
    crane,
    libzmq,
  }: let
    systems = [
      "x86_64-linux"
    ];
    eachSystem = nixpkgs.lib.genAttrs systems;

    pkgsFor = system: rec {
      pkgs = nixpkgs.legacyPackages.${system};
      toolchain = fenix.packages.${system}.stable.completeToolchain;
      craneLib = (crane.mkLib pkgs).overrideToolchain toolchain;

      buildTools = with pkgs; [
        cmake
        pkg-config
        libclang
      ];
      libclangPath = "${pkgs.lib.getLib pkgs.libclang}/lib";
      bindgenExtraClangArgs = "-isystem ${pkgs.lib.getDev pkgs.stdenv.cc.libc}/include";
      sodium = pkgs.libsodium.overrideAttrs (_: {
        dontDisableStatic = true;
      });

      src = pkgs.runCommand "guest-agent-src" {} ''
        cp -r ${./.}/. $out
        chmod -R u+w $out
        mkdir -p $out/zmq-src/vendor
        cp -r ${libzmq}/. $out/zmq-src/vendor
        chmod -R u+w $out/zmq-src/vendor
        patch -p1 -d $out/zmq-src/vendor < $out/zmq-src/zmq.diff
      '';
    };
  in {
    devShells = eachSystem (
      system: let
        p = pkgsFor system;
      in {
        default = p.pkgs.mkShell {
          packages = [p.toolchain] ++ p.buildTools ++ [p.pkgs.cargo-deb];
          buildInputs = [p.sodium];
          LIBCLANG_PATH = p.libclangPath;
          BINDGEN_EXTRA_CLANG_ARGS = p.bindgenExtraClangArgs;

          shellHook = ''
            if [ -f zmq-src/vendor/CMakeLists.txt ] && git -C zmq-src/vendor apply --check ../zmq.diff 2>/dev/null; then
              git -C zmq-src/vendor apply ../zmq.diff
              echo "guest-agent: patched vendored libzmq with zmq-src/zmq.diff (as CI does)"
            fi
          '';
        };
      }
    );

    packages = eachSystem (
      system: let
        p = pkgsFor system;
        commonArgs = {
          inherit (p) src;
          strictDeps = true;
          nativeBuildInputs = p.buildTools;
          buildInputs = [p.sodium];
          LIBCLANG_PATH = p.libclangPath;
          BINDGEN_EXTRA_CLANG_ARGS = p.bindgenExtraClangArgs;
          cargoExtraArgs = "--locked -p guest-agent";
        };
      in {
        default = p.craneLib.buildPackage (
          commonArgs
          // {
            pname = "guest-agent";
            version = "0.1.0";
            cargoArtifacts = p.craneLib.buildDepsOnly commonArgs;
          }
        );
      }
    );
  };
}
