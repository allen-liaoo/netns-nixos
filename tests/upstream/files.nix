# The upstream NixOS tests for networking.* options, by path under
# nixos/tests. A test belongs to the set if its nodes are written in one of
# these files (a trailing "/" means every file below it), whichever
# all-tests.nix attributes and variants call it. Files whose features don't
# work in a namespace stay listed, so they show up with 0% coverage.
#
# A test is listed if its subject is a networking.* option, whether the
# namespace's configuration implements it (harvestFiles,
# modules/netns/lib/harvest.nix) or not, including options that configure a
# tool (networking.ucarp, networking.wireless). A test whose subject is a
# services.* option (tinc) isn't: users attach such a service to a namespace
# with networkNamespace.
#
# Which cases these files yield, and what each runs with, is in cases.nix.
# The non-networking services the harness attaches to each node's namespace
# are in `upstreamTests.explain.<id>`.
[
  "networking/networkd-and-scripted.nix"
  "networking/networkmanager.nix"
  "networking-proxy.nix"
  "firewall.nix"
  "nat.nix"
  "ipv6.nix"
  "containers-macvlans.nix"
  "rstp.nix"
  "openvswitch.nix"
  "wireguard/"
  "hostname.nix"
  "ifstate/"
  "jool.nix"
  "rxe.nix"
  "ucarp.nix"
  "wpa_supplicant.nix"
]
