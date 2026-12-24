# The extras module's VM tests, each a check named netns-extras-<name>. `vm`
# builds one (tests/lib/vm.nix).
vm: {
  kill-switch = vm ./kill-switch.nix;
  port-forwards = vm ./port-forwards.nix;
  veths = vm ./veths.nix;
}
