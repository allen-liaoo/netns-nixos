{
  description = "Declarative network namespaces for NixOS, configured with NixOS's own networking options";

  inputs = {
    # Only used by the checks and tests. The module itself runs against the importing
    # system's nixpkgs (through modulesPath), so it needs no nixpkgs pin.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # Only used by CI, to turn the checks into a GitHub Actions job matrix.
    nix-github-actions = {
      url = "github:nix-community/nix-github-actions";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nix-github-actions,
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
      nixosModules.netns-extras = ./modules/extras;
      nixosModules.default = self.nixosModules.netns;

      checks = forAllSystems (
        system:
        let
          vmTests = lib.elem system vmTestSystems;
          # Each suite's <dir>/default.nix lists its checks, which become
          # <prefix>-<name> (tests/suites.nix). VM tests are only listed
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
        lib.concatMapAttrs testsOf (import ./tests/suites.nix)
        # The upstream VM tests expected to pass, as one check, so listing
        # the checks doesn't evaluate every upstream test to find which pass.
        // lib.optionalAttrs vmTests {
          upstream =
            let
              t = self.legacyPackages.${system}.upstreamTests;
            in
            nixpkgs.legacyPackages.${system}.linkFarm "upstream" (
              lib.genAttrs t.passingIds (id: lib.getAttrFromPath (lib.splitString "." id) t.passing)
            );
        }
      );

      # One CI job per x86_64-linux check. (GitHub's arm64 runners have no
      # KVM, so aarch64's VM tests aren't run there.)
      githubActions = nix-github-actions.lib.mkGithubMatrix {
        # Not upstream: evaluating every upstream case at once needs
        # more memory than a CI runner has. CI builds the cases one by one
        # instead (tests/lib/build-upstream.sh).
        checks = lib.mapAttrs (_: c: removeAttrs c [ "upstream" ]) (
          lib.getAttrs [ "x86_64-linux" ] self.checks
        );
      };

      # Upstream NixOS VM tests run inside a namespace, including expected
      # failures (which can take hours), e.g.
      #   nix build .#upstreamTests.passing.networking.scripted.loopback
      #   nix build .#upstreamTests.expectedFailures.networking.scripted.virtual
      legacyPackages = forAllSystems (system: {
        upstreamTests = import ./tests/upstream {
          inherit lib;
          pkgs = nixpkgs.legacyPackages.${system};
          netnsModule = self.nixosModules.netns;
        };
        # The suites' sets of cases, for tests/lib/run-set.sh and CI.
        testSuites = import ./tests/sets.nix {
          inherit lib system;
          checks = self.checks.${system};
          inherit (self.legacyPackages.${system}) upstreamTests;
        };
      });
    };
}
