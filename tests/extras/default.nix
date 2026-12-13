# The extras module's checks (nixosModules.netns-extras), each named
# netns-extras-<name> in the flake. `vm` builds a VM test (tests/lib/vm.nix),
# or is null where NixOS VM tests don't run, which leaves only the evaluation
# check.
{
  nixpkgs,
  system,
  module,
  vm,
}:
{
  eval = import ./eval.nix { inherit nixpkgs system module; };
}
// nixpkgs.lib.optionalAttrs (vm != null) {
  port-forwards = vm ./port-forwards.nix;
}
