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
      nixosModules.default = ./modules;
      nixosModules.network-namespaces = self.nixosModules.default;

      checks = forAllSystems (
        system:
        {
          eval = import ./tests/eval.nix {
            inherit nixpkgs system;
            module = self.nixosModules.default;
          };
        }
        # VM tests, only where NixOS VM tests run: this module's own (each
        # tests/vm/<name>.nix is the check netns-<name>), and the upstream
        # ones expected to pass. The upstream ones are one check, so listing
        # the checks doesn't evaluate every upstream test to find which pass.
        // lib.optionalAttrs (lib.elem system vmTestSystems) (
          lib.mapAttrs' (
            file: _:
            lib.nameValuePair "netns-${lib.removeSuffix ".nix" file}" (
              import ./tests/lib/vm.nix {
                pkgs = nixpkgs.legacyPackages.${system};
                module = self.nixosModules.default;
              } ./tests/vm/${file}
            )
          ) (lib.filterAttrs (file: type: type == "regular" && lib.hasSuffix ".nix" file) (builtins.readDir ./tests/vm))
          // {
            upstream-scripted =
              nixpkgs.legacyPackages.${system}.linkFarm "upstream-scripted"
                self.legacyPackages.${system}.upstreamTests.scripted.passing;
          }
        )
      );

      # One CI job per x86_64-linux check. (GitHub's arm64 runners have no
      # KVM, so aarch64's VM tests aren't run there.)
      githubActions = nix-github-actions.lib.mkGithubMatrix {
        # Not upstream-scripted: evaluating every upstream case at once needs
        # more memory than a CI runner has. CI builds the cases one by one
        # instead (tests/lib/build-upstream.sh).
        checks = lib.mapAttrs (_: c: removeAttrs c [ "upstream-scripted" ]) (
          lib.getAttrs [ "x86_64-linux" ] self.checks
        );
      };

      # Upstream NixOS VM tests run inside a namespace, including expected
      # failures (which can take hours), e.g.
      #   nix build .#upstreamTests.scripted.passing.loopback
      #   nix build .#upstreamTests.scripted.expectedFailures.virtual
      legacyPackages = forAllSystems (system: {
        upstreamTests = import ./tests/upstream {
          inherit lib;
          pkgs = nixpkgs.legacyPackages.${system};
          netnsModule = self.nixosModules.default;
        };
      });
    };
}
