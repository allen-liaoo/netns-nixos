# This repo's test suites, by check name prefix: each module's checks, listed
# in <dir>/default.nix and named <prefix>-<name> in the flake. Read by
# flake.nix and by the coverage scanner (coverage/scan.nix).
{
  netns = {
    dir = ./netns;
    module = ../modules/netns;
  };
  netns-extras = {
    dir = ./extras;
    module = ../modules/extras;
  };
}
