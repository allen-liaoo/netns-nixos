# This repo's test suites, one directory each, by name. A suite of checks
# lists them in <dir>/default.nix, each named <suite>-<name> in the flake.
# Read by flake.nix, sets.nix and the coverage scanner (catalog/scan.nix).
{
  netns = {
    dir = ./netns;
    module = ../../modules/netns;
  };
  netns-extras = {
    dir = ./netns-extras;
    module = ../../modules/netns-extras;
  };
  # The examples under examples/ use the extras.
  examples = {
    dir = ./examples;
    module = ../../modules/netns-extras;
  };
  # NixOS's own tests, run with each node's networking in a namespace
  # (upstream/default.nix). They aren't one check each, since listing the
  # checks would then evaluate every case: the flake exposes them as
  # legacyPackages.upstreamTests, and the ones expected to work as the
  # `upstream` check.
  upstream = {
    dir = ./upstream;
    module = ../../modules/netns;
    checks = false;
  };
}
