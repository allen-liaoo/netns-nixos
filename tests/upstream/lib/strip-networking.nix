# The machinery behind the host side's "no networking of the node's own"
# rule (../harness.nix, stage 2): every node definition a test makes loses
# its networking.* definitions, in the node and its specialisations, as a
# user would write the node on the host.
#
# A test's node definitions are inside its own modules, which `extend` can
# only add to, so they're filtered where they're merged: in the test
# framework's node type. Its definitions (VLAN addresses, /etc/hosts,
# hostname) are test infrastructure and stay, and so do the harness's own,
# marked with keepNetworking. Test-level `defaults` are part of the node
# type's own modules, which this doesn't see; the harness reports them
# instead.
{ pkgs, lib }:
let
  harnessFile = "netns upstream harness";
  fromFramework = file: lib.hasPrefix "${toString pkgs.path}/nixos/lib/testing/" file;

  # Applies `f` to a definition's value, through mkMerge, mkIf, mkOverride
  # and mkOrder.
  through =
    f: v:
    let
      t = v._type or null;
    in
    if t == "merge" then
      v // { contents = map (through f) v.contents; }
    else if
      lib.elem t [
        "if"
        "override"
        "order"
      ]
    then
      v // { content = through f v.content; }
    else
      f v;

  # A node module without its networking.* definitions, in the node and in
  # each of its specialisations (specialisation.<s>.configuration, itself a
  # node module). Only attribute names are read, as the module system reads
  # them. NixOS's own modules in `imports` are kept as they are.
  withoutNetworking =
    let
      nixosModules = "${toString pkgs.path}/nixos/modules/";
      inSpecialisation = through (
        s: s // lib.optionalAttrs (s ? configuration) { configuration = withoutNetworking s.configuration; }
      );
      dropNet = through (
        v:
        removeAttrs v [ "networking" ]
        // lib.optionalAttrs (v ? specialisation) {
          specialisation = through (lib.mapAttrs (_: inSpecialisation)) v.specialisation;
        }
      );
      importable =
        i: !((builtins.isPath i || builtins.isString i) && lib.hasPrefix nixosModules (toString i));
      attrs =
        m:
        (if m ? config || m ? options then m // { config = dropNet (m.config or { }); } else dropNet m)
        // lib.optionalAttrs (m ? imports) {
          imports = map (i: if importable i then withoutNetworking i else i) m.imports;
        };
    in
    m:
    if builtins.isPath m || builtins.isString m then
      # Keyed by its path, so a file imported twice is still deduplicated.
      {
        key = toString m;
        _file = toString m;
        imports = [ (withoutNetworking (import m)) ];
      }
    else if lib.isFunction m then
      lib.setFunctionArgs (args: attrs (m args)) (lib.functionArgs m)
    else
      attrs m;

  # The framework's node type, with the test's own definitions filtered.
  hostNodeType =
    base:
    let
      strip =
        d:
        if d.file == harnessFile || fromFramework d.file then
          d
        else
          d // { value = withoutNetworking d.value; };
    in
    base
    // {
      merge = {
        __functor = _: loc: defs: base.merge loc (map strip defs);
        v2 = { loc, defs }: base.merge.v2 { inherit loc; defs = map strip defs; };
      };
      # The module system rebuilds a submodule option's type through this
      # (mergeOptionDecls), which would otherwise drop the merge above.
      substSubModules = m: hostNodeType (base.substSubModules m);
    };
in
{
  inherit fromFramework;

  # A test module that applies the rule to every node.
  module =
    { options, ... }:
    {
      node.type = lib.mkForce (hostNodeType options.node.type.default);
    };

  # A test module whose node definitions keep their networking.
  keepNetworking = m: m // { _file = harnessFile; };
}
