# The options page (reference/options.md): the options this repo declares,
# in two sections, one per module. An option counts as this repo's only if
# every declaration of it is under modules/, so options it only extends with
# a sub-option (systemd.services) aren't listed, but the sub-option
# (systemd.services.<name>.networkNamespace) is. An option both modules
# declare (networking.namespaces) is in the base module's section.
{
  pkgs,
  lib,
  self,
  # The commit declarations link to.
  rev,
}:
let
  root = toString self;

  eval = lib.nixosSystem {
    inherit (pkgs.stdenv.hostPlatform) system;
    modules = [
      self.nixosModules.netns-extras
      {
        boot.isContainer = true;
        system.stateVersion = lib.trivial.release;
      }
    ];
  };

  # A declaration relative to the repo, or null for one outside it.
  relative =
    d:
    let
      s = toString d;
    in
    if lib.hasPrefix "${root}/" s then lib.removePrefix "${root}/" s else null;

  ours = decls: decls != [ ] && lib.all (d: d != null && lib.hasPrefix "modules/" d) decls;
  inBase = lib.any (lib.hasPrefix "modules/netns/");

  # The options of one section: `belongs` decides from their declarations.
  doc =
    belongs:
    pkgs.nixosOptionsDoc {
      inherit (eval) options;
      transformOptions =
        opt:
        let
          decls = map relative opt.declarations;
        in
        opt
        // {
          visible = opt.visible && ours decls && belongs decls;
          declarations = map (
            d:
            if d == null then
              "<nixpkgs>"
            else
              {
                name = d;
                url = "https://github.com/allen-liaoo/netns-nixos/blob/${rev}/${d}";
              }
          ) decls;
        };
    };
in
pkgs.runCommand "netns-options.md" { } ''
  {
    echo '# Options'
    echo
    echo 'The options this module adds to NixOS. `nixosModules.netns`, the default, declares the'
    echo 'first section. `nixosModules.netns-extras` includes it, and declares the second.'
    echo
    echo '## netns'
    echo
    sed 's/^## /### /' ${(doc inBase).optionsCommonMark}
    echo
    echo '## netns-extras'
    echo
    sed 's/^## /### /' ${(doc (decls: !inBase decls)).optionsCommonMark}
  } > $out
''
