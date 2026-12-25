# Evaluation-only check of the extras module: the assertions users get for
# configuration that can't work. How pieces become one check:
# tests/lib/eval.nix.
{
  nixpkgs,
  system,
  module,
}:
import ../../../lib/eval.nix { inherit nixpkgs system module; } {
  name = "netns-extras-eval";
  pieces = [
    ./kill-switch.nix
    ./port-forwards.nix
    ./veths.nix
  ];
  output =
    { bad, h, ... }:
    {
      assertions = h.failedAssertions bad;
    };
}
