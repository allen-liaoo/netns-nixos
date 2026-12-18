# The veth pairs of networking.veths, and their ends. Plain functions, not a
# module.
{ lib }:
rec {
  # Whether `end` is on the host or in an enabled namespace of a host with
  # `config`.
  endUp =
    config: end:
    end.namespace == null
    || (config.networking.namespaces ? ${end.namespace} && config.networking.namespaces.${end.namespace}.enable);

  # Pair `p`'s ends: each end's own options (namespace, name, interface),
  # plus its pair's name, its key, its option path and the other end. Empty
  # unless the pair has exactly two (an assertion reports it otherwise).
  endsOf =
    pair: p:
    let
      keys = lib.attrNames p;
    in
    lib.optionals (lib.length keys == 2) (
      map (key: p.${key} // {
        inherit pair key;
        opt = "networking.veths.${pair}.${key}";
        peer = p.${lib.head (lib.remove key keys)};
      }) keys
    );

  # The pairs that are created, each as its two ends: both on the host or in
  # enabled namespaces. A pair with an end in a disabled namespace is left
  # out, like the rest of that namespace; one with an end in an undeclared
  # namespace fails an assertion (interfaces.nix).
  activePairs =
    config:
    lib.filterAttrs (_: es: es != [ ] && lib.all (endUp config) es) (
      lib.mapAttrs endsOf config.networking.veths
    );

  # Every end of the active pairs.
  ends = config: lib.concatLists (lib.attrValues (activePairs config));

  # The ends in namespace `n`, or on the host for null.
  endsIn = config: n: lib.filter (e: e.namespace == n) (ends config);

  # The ends in namespace `n` (null: the host) that set `interface`.
  configuredIn = config: n: lib.filter (e: e.interface != null) (endsIn config n);

  # An end's `interface`, as a networking.interfaces.<name> definition.
  # Upstream's interface submodule reads an attribute set as config only
  # (shorthandOnlyDefinesConfig), so the deferred module, `{ imports = …; }`,
  # is passed as a function, which it reads as a module.
  interfaceDef = e: { ... }: { imports = [ e.interface ]; };

  # Their networking.interfaces.<name> definitions, as modules for namespace
  # `n`'s nested evaluation.
  interfaceModules =
    config: n:
    map (e: {
      _file = "${e.opt}.interface";
      networking.interfaces.${e.name} = interfaceDef e;
    }) (configuredIn config n);

  # The host ends' definitions, as values of the host's networking.interfaces.
  hostInterfaces = config: map (e: { ${e.name} = interfaceDef e; }) (configuredIn config null);
}
