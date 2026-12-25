# Checks that the examples under examples/ run, each named examples-<name> in
# the flake. They're VM tests only: `vm` builds one (tests/lib/vm.nix), or is
# null where NixOS VM tests don't run, which leaves no checks.
{
  nixpkgs,
  vm,
  ...
}:
nixpkgs.lib.optionalAttrs (vm != null) (import ./vm vm)
