{
  description = "Declarative network namespaces for NixOS, configured with NixOS's own networking options";

  inputs = {
    # Only used by the checks and tests. The module itself runs against the importing
    # system's nixpkgs (through modulesPath), so it needs no nixpkgs pin.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    {
      self,
      nixpkgs,
    }:
    let
      inherit (nixpkgs) lib;
      # The Linux systems nixpkgs exposes in its own flake outputs
      forAllSystems = lib.genAttrs (lib.filter (lib.hasSuffix "-linux") lib.systems.flakeExposed);
      # The systems nixpkgs' own CI runs NixOS VM tests on
      vmTestSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
    in
    {
      nixosModules.netns = ./modules/netns;
      nixosModules.netns-extras = ./modules/netns-extras;
      nixosModules.default = self.nixosModules.netns;

      checks = forAllSystems (
        system:
        let
          vmTests = lib.elem system vmTestSystems;
          # The suites made of this repo's checks; upstream is added below.
          checkSuites = lib.filterAttrs (_: s: s.checks or true) (import ./tests/suites);
          # Each suite's <dir>/default.nix lists its checks, which become
          # <prefix>-<name> (tests/suites/default.nix). VM tests are only listed
          # where NixOS VM tests run.
          testsOf =
            prefix:
            { dir, module }:
            lib.mapAttrs' (name: lib.nameValuePair "${prefix}-${name}") (
              import dir {
                inherit nixpkgs system module;
                vm =
                  if vmTests then
                    import ./tests/lib/vm.nix {
                      inherit module;
                      pkgs = nixpkgs.legacyPackages.${system};
                    }
                  else
                    null;
              }
            );
        in
        lib.concatMapAttrs testsOf checkSuites
        # The upstream VM tests expected to work, as one check, so listing
        # the checks doesn't evaluate every upstream test to find which do.
        // lib.optionalAttrs vmTests {
          upstream =
            let
              t = self.legacyPackages.${system}.upstreamTests;
            in
            nixpkgs.legacyPackages.${system}.linkFarm "upstream" (
              lib.genAttrs t.worksIds (id: lib.getAttrFromPath (lib.splitString "." id) t.works)
            );
        }
      );

      # The documentation site (site/), e.g.
      #   nix build .#site && python3 -m http.server -d result
      packages = forAllSystems (system: {
        site = lib.makeOverridable (import ./site) {
          inherit (nixpkgs) lib;
          pkgs = nixpkgs.legacyPackages.${system};
          inherit self;
        };
      });

      # The repository's scripts (scripts/), e.g.
      #   nix run .#generate-catalog
      #   nix run .#run-set -- upstream nat
      apps = forAllSystems (
        system:
        lib.mapAttrs (_: drv: {
          type = "app";
          program = lib.getExe drv;
          inherit (drv) meta;
        }) (import ./scripts { pkgs = nixpkgs.legacyPackages.${system}; })
      );

      # Upstream NixOS VM tests run inside a namespace, including the cases
      # expected not to work (which can take hours), e.g.
      #   nix build .#upstreamTests.works.networking.scripted.loopback
      #   nix build .#upstreamTests.notWorking.networking.scripted.virtual
      legacyPackages = forAllSystems (system: {
        upstreamTests = import ./tests/suites/upstream {
          inherit lib;
          pkgs = nixpkgs.legacyPackages.${system};
          netnsModule = self.nixosModules.netns;
        };
        # The suites' sets of cases, for scripts/run-set.sh and CI.
        testSuites = import ./tests/sets.nix {
          inherit lib system;
          checks = self.checks.${system};
          inherit (self.legacyPackages.${system}) upstreamTests;
        };
      });
    };
}
