import ./isolating-services.nix {
  name = "veth-pairs";
  implementation = ../../../../examples/isolating-services/veth-pairs.nix;
}
