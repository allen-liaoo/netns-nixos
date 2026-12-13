# The core module's checks (nixosModules.netns), each named netns-<name> in
# the flake. `vm` builds a VM test (tests/lib/vm.nix), or is null where NixOS
# VM tests don't run, which leaves only the evaluation check.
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
  lifecycle = vm ./lifecycle.nix;
  firewall = vm ./firewall.nix;
  dns = vm ./dns.nix;
  wireguard = vm ./wireguard.nix;
  containers = vm ./containers.nix;
  sockets = vm ./sockets.nix;
}
