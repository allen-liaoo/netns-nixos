# Opinionated helpers built on the core module (../netns): shorthand for
# configuration that's possible with upstream options alone, and that the
# core leaves to the user. Not part of what's proposed upstream. Includes the
# core, so importing this module alone is enough.
{
  imports = [
    ../netns
    ./kill-switch.nix
    ./port-forwards.nix
    ./veths.nix
  ];
}
