{
  description = "Declarative network namespaces for NixOS, configured with NixOS's own networking options";

  inputs = {
    # Only used by the checks. The module itself runs against the importing
    # system's nixpkgs (through modulesPath), so it needs no nixpkgs pin.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      # The Linux systems nixpkgs exposes in its own flake outputs.
      forAllSystems = lib.genAttrs (lib.filter (lib.hasSuffix "-linux") lib.systems.flakeExposed);
    in
    {
      nixosModules.default = ./network-namespace.nix;
      nixosModules.network-namespaces = self.nixosModules.default;

      checks = forAllSystems (system: {
        eval = import ./tests/eval.nix {
          inherit nixpkgs system;
          module = self.nixosModules.default;
        };
      });
    };
}
