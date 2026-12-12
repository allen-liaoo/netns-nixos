{
  description = "Declarative network namespaces for NixOS, configured with NixOS's own networking options";

  inputs = {
    # Only used by the checks and tests. The module itself runs against the importing
    # system's nixpkgs (through modulesPath), so it needs no nixpkgs pin.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    { self, nixpkgs }:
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
      nixosModules.default = ./modules/netns.nix;
      nixosModules.network-namespaces = self.nixosModules.default;

      checks = forAllSystems (
        system:
        {
          eval = import ./tests/eval.nix {
            inherit nixpkgs system;
            module = self.nixosModules.default;
          };
        }
        # VM tests, only where NixOS VM tests run: this module's own, and
        # the upstream ones expected to pass. The upstream ones are one check,
        # so listing the checks doesn't evaluate every upstream test to find
        # which pass.
        // lib.optionalAttrs (lib.elem system vmTestSystems) (
          lib.genAttrs' [ "lifecycle" "firewall" "dns" ] (
            name:
            lib.nameValuePair "netns-${name}" (
              import ./tests/${name}.nix {
                pkgs = nixpkgs.legacyPackages.${system};
                module = self.nixosModules.default;
              }
            )
          )
          // {
            upstream-scripted =
              nixpkgs.legacyPackages.${system}.linkFarm "upstream-scripted"
                self.legacyPackages.${system}.upstreamTests.scripted.passing;
          }
        )
      );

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
