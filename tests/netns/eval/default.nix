# Evaluation-only check: evaluates one host with a few namespaces and checks
# what only an evaluation can show, quickly and on every system:
#   - which upstream units move into a namespace (harvesting),
#   - the warnings and assertions users get,
#   - configuration that guards against what a VM test can't reliably
#     provoke (a boot race).
# Whatever a VM test can show by running it (traffic, DNS, start and stop,
# ordering cycles) is tested there instead. How pieces become one check:
# tests/lib/eval.nix.
{
  nixpkgs,
  system,
  module,
}:
let
  inherit (nixpkgs) lib;
in
import ../../lib/eval.nix { inherit nixpkgs system module; } {
  name = "netns-eval";
  pieces = [
    ./host.nix
    ./harvest.nix
    ./interfaces.nix
    ./sysctl.nix
    ./attach.nix
    ./warnings.nix
  ];
  output =
    { cfg, ... }:
    {
      harvested = lib.mapAttrs (_: ns: lib.attrNames ns.harvested) cfg.networking.namespaces;
      inherit (cfg) warnings;
      # Forces evaluation of every unit this module generates, plus a
      # consumer (attach.nix). Not the whole system: on some platforms
      # (armv6l, armv7l, powerpc64le) nixpkgs' default NixOS system doesn't
      # evaluate, for reasons unrelated to this module.
      units = map (u: builtins.unsafeDiscardStringContext cfg.systemd.units.${u}.unit.drvPath) (
        lib.filter (u: lib.hasPrefix "netns" u || u == "torrent.service") (lib.attrNames cfg.systemd.units)
      );
    };
}
