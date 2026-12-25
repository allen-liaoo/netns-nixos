# The examples' VM tests, each a check named examples-<name>. `vm` builds one
# (tests/lib/vm.nix).
vm: {
  isolating-services-router = vm ./isolating-services-router.nix;
  isolating-services-veth-pairs = vm ./isolating-services-veth-pairs.nix;
  vpn-tunnel = vm ./vpn-tunnel.nix;
}
