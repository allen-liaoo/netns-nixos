# Evaluation-only check: evaluates one host with a few namespaces and checks
# what only an evaluation can show, quickly and on every system:
#   - which upstream units move into a namespace (harvesting),
#   - the warnings and assertions users get,
#   - configuration that guards against what a VM test can't reliably
#     provoke (a boot race).
# The one exception to evaluation-only is the drop-in check, which NixOS's
# own decision makes a build-time check (dropInChecks below): it builds two
# namespaces' unit directories, no system.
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
import ../../../lib/eval.nix { inherit nixpkgs system module; } {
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
    { cfg, h, ... }:
    {
      # Builds two namespaces' drop-in checks (system.checks, namespace.nix),
      # which only building can run: vpn's must pass (only upstream units,
      # including network.target, which merges into the namespace's own
      # target), and dp's must fail, naming its drop-in (harvest.nix).
      dropInChecks =
        let
          check =
            n:
            lib.findFirst (
              c: c.name == "netns-${n}-harvested-unit-files"
            ) (throw "no drop-in check for namespace ${n}") cfg.system.checks;
        in
        [
          (check "vpn")
          (h.pkgs.runCommand "netns-dp-drop-in-check-fails"
            { failed = h.pkgs.testers.testBuildFailure (check "dp"); }
            ''
              grep -qF "dp-pkg.service can't run in the namespace, because it's a drop-in" "$failed/testBuildFailure.log"
              touch "$out"
            ''
          )
        ];
      harvested = lib.mapAttrs (_: ns: lib.attrNames ns.harvested) cfg.networking.namespaces;
      inherit (cfg) warnings;
      # Forces evaluation of every unit this module generates, plus a
      # attached service (attach.nix). Not the whole system: on some platforms
      # (armv6l, armv7l, powerpc64le) nixpkgs' default NixOS system doesn't
      # evaluate, for reasons unrelated to this module.
      units = map (u: builtins.unsafeDiscardStringContext cfg.systemd.units.${u}.unit.drvPath) (
        lib.filter (u: lib.hasPrefix "netns" u || u == "torrent.service") (lib.attrNames cfg.systemd.units)
      );
    };
}
