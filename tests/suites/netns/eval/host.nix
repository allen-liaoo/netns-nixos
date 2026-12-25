# The host as a whole, which every other piece adds to.
{ h, ... }:
{
  # Namespaces use nftables unless their config says otherwise.
  module.networking.nftables.enable = true;

  tests =
    { cfg, ... }:
    {
      # A failed assertion stops nixos-rebuild: this configuration must be
      # accepted as is.
      testNoAssertionFails = {
        expr = h.failedAssertions cfg;
        expected = [ ];
      };
    };
}
