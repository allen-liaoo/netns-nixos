# Tests that fail for a reason the module can't see in their configuration,
# so it doesn't warn about them. Usually the test script itself does
# something that can't work in a namespace.
#
# Each entry, by test id (see default.nix):
#   checks: what the test checks.
#   reason: why that can't work in a namespace. Shown to users like the
#     module's warnings, so it says what doesn't work, not what the test does.
#
# Keep this short. If the configuration can show the problem, a warning in
# the module is better, because users get it too. Review it on every nixpkgs
# bump.
{
  "networking.scripted.dhcpSimple" = {
    checks = "dhcpcd gets addresses on both NICs and the nameservers the router offers (resolvconf -l), and both VLANs reach the router.";
    reason = "Nameservers learned by DHCP aren't published from a namespace.";
  };

  # The module already warns about this test today, because it warns about
  # every user .link file. This entry keeps the test an expected failure once
  # that warning covers only interfaces created inside the namespace.
  "networking.scripted.link" = {
    checks = "A .link file sets the MTU of an interface the test script creates (foo).";
    reason = "udev never applies .link files to interfaces created inside a namespace.";
  };
}
