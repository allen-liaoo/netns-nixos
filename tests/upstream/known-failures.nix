# Cases the configuration can't reveal as unsupported, by case id (see
# default.nix), each with its reason. Keep this short: an entry is a gap in
# the module's `unsupported` checks, not a list of cases. Review it on every
# nixpkgs bump.
{
  # While every user .link file is unsupported, the module also catches this
  # one; the entry matters once that rule is narrowed to interfaces created
  # inside the namespace.
  "networking.scripted.link" =
    "the test script creates foo inside the namespace, so udev never applies its .link file";
  "networking.scripted.dhcpSimple" =
    "the test checks resolvconf for the nameservers dhcpcd learned, and DHCP nameservers aren't published from a namespace";
}
