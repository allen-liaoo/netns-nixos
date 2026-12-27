# The core module's VM tests, each a check named netns-<name>. `vm` builds
# one (tests/lib/vm.nix).
vm: {
  lifecycle = vm ./lifecycle.nix;
  firewall = vm ./firewall.nix;
  dns = vm ./dns.nix;
  mdns = vm ./mdns.nix;
  wireguard = vm ./wireguard.nix;
  containers = vm ./containers.nix;
  sockets = vm ./sockets.nix;
  tuntap = vm ./tuntap.nix;
  switch = vm ./switch.nix;
  veth = vm ./veth.nix;
  wifi = vm ./wifi.nix;
}
