# The veth pairs of networking.veths, and their ends. Plain functions, not a
# module.
{ lib }:
rec {
  # The key of a pair's end on the host. Every other key is the name of the
  # namespace the end is in; namespace names can't start with "_".
  hostKey = "_host";

  # Whether `end` is on the host or in an enabled namespace of a host with
  # `config`.
  endUp =
    config: end:
    end.namespace == null
    || (config.networking.namespaces ? ${end.namespace} && config.networking.namespaces.${end.namespace}.enable);

  # The end of pair `pair` (its value `p`) at key `key`: its own options, plus
  # its pair's name, its key, its namespace (null: the host), its interface
  # name with the default filled in, and its option path.
  describeEnd =
    pair: p: key:
    p.${key}
    // {
      inherit pair key;
      namespace = if key == hostKey then null else key;
      name = if p.${key}.interface != null then p.${key}.interface else "ve-${pair}";
      opt = "networking.veths.${pair}.${key}";
    };

  # Pair `p`'s ends, each described by describeEnd, with the other end as
  # `peer`. Empty unless the pair has exactly two (an assertion reports it
  # otherwise).
  endsOf =
    pair: p:
    let
      keys = lib.attrNames p;
      endAt = key: describeEnd pair p key // { peer = describeEnd pair p (lib.head (lib.remove key keys)); };
    in
    lib.optionals (lib.length keys == 2) (map endAt keys);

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

  # The ends in namespace `n` (null: the host) that set `config`.
  configuredIn = config: n: lib.filter (e: e.config != null) (endsIn config n);

  # An end's `config`, as a networking.interfaces.<name> definition.
  # Upstream's interface submodule reads an attribute set as config only
  # (shorthandOnlyDefinesConfig), so the deferred module, `{ imports = …; }`,
  # is passed as a function, which it reads as a module.
  interfaceDef = e: { ... }: { imports = [ e.config ]; };

  # Their networking.interfaces.<name> definitions, as modules for namespace
  # `n`'s nested evaluation.
  interfaceModules =
    config: n:
    map (e: {
      _file = "${e.opt}.config";
      networking.interfaces.${e.name} = interfaceDef e;
    }) (configuredIn config n);

  # The host ends' definitions, as values of the host's networking.interfaces.
  hostInterfaces = config: map (e: { ${e.name} = interfaceDef e; }) (configuredIn config null);
}
