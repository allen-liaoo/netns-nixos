# Tests that pass even though the module warns about their configuration.
#
# The module warns about configuration that can't work in a namespace, and a
# test that gets a warning is expected to fail. Sometimes the warning is
# about a part of the test's configuration that the test never looks at:
# what the test does check works, and the test passes. Those tests are
# listed here, so they count as passing.
#
# An entry doesn't make the warned-about configuration supported. The
# warning stays, because it's still true: anyone with the same
# configuration gets it, and the same broken part.
#
# Each entry, by test id (see default.nix):
#   checks: what the test checks, which works in a namespace.
#   ignoredWarnings: the start of each warning that doesn't affect that.
#     Any other warning still makes the test an expected failure. A listed
#     warning the test no longer gets fails evaluation, so the entry is
#     kept up to date.
#   why: why those warnings don't affect what the test checks.
{
  "networking.scripted.bridge" = {
    checks = "A bridge over the router's two NICs: every machine pings every other through it.";
    ignoredWarnings = [
      "networking.namespaces.sut.config: networking.interfaces.eth1: eth1 is configured but isn't in the namespace"
      "networking.namespaces.sut.config: networking.interfaces.eth2: eth2 is configured but isn't in the namespace"
    ];
    why = ''
      The router's config still mentions eth1 and eth2 (to clear their addresses), left over from
      before upstream renamed its NICs to enp1s0 and enp2s0. No such interfaces exist, in a
      namespace or not. On a host, their setup units wait for them forever; in a namespace, they
      fail. Either way they're unused, and the bridge is built over enp1s0 and enp2s0.
    '';
  };
}
