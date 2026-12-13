# Run upstream NixOS networking VM tests with each node's networking inside a
# network namespace.
#
# For every node of an upstream test, the same upstream configuration is
# evaluated twice:
#   - as the namespace: the upstream node plus base.nix's `required`
#     defaults. Its networking services are harvested as usual.
#   - as the host: the upstream node without its networking.* definitions
#     (withoutNetworking), as a user would write it on the host, plus this
#     module and `adapter`, which
#     masks root's copies of the harvested services, gives the namespace
#     copies their upstream names as aliases, runs the test shell
#     (backdoor.service) as a namespace consumer, and attaches the node's
#     other services to the namespace. The adjustments in adjustments.nix
#     add what users are told to provide on the host themselves.
# Upstream's test script then runs unchanged, except that network target
# names in its commands are rewritten from the module's unitMap. After it,
# ../lib/no-ordering-cycles.py checks the journal, as in this module's own tests.
#
# Whether a case is expected to pass comes from the module's `unsupported`
# checks.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  base = import ../../modules/netns/lib/base.nix { inherit lib; };
  adjustments = import ./adjustments.nix { inherit lib; };
  ns = "sut";

  # Exposes a node's `options`, which provenance-based harvesting needs.
  exportOptions =
    { options, lib, ... }:
    {
      options.netnsTest.options = lib.mkOption {
        type = lib.types.raw;
        internal = true;
      };
      config.netnsTest.options = options;
    };

  # Services a test node has without any test-specific configuration, under
  # the same conditions as the namespace side.
  frameworkServices =
    (pkgs.testers.runNixOSTest {
      name = "netns-framework-baseline";
      nodes.n.imports = [ base.required ];
      testScript = "";
    }).config.nodes.n.systemd.services;

  # The node's own non-networking services (httpd, kea on a router, ...):
  # they run on the host, inside the namespace. Computed from the namespace
  # side, so it can't recurse into the host's systemd.services.
  attachable =
    nested: harvested:
    lib.attrNames (
      lib.filterAttrs (
        u: s: s.enable && !(frameworkServices ? ${u}) && !(harvested ? ${u}) && u != "backdoor"
      ) nested.config.systemd.services
    );

  # An upstream node module as a user would write it on the host: the same
  # module without its networking.* definitions, which go in the namespace
  # instead. Only attribute names are read, as the module system reads them.
  # NixOS's own modules in `imports` are kept as they are.
  withoutNetworking =
    let
      nixosModules = "${toString pkgs.path}/nixos/modules/";
      dropNet =
        v:
        let
          t = v._type or null;
        in
        if t == "merge" then
          v // { contents = map dropNet v.contents; }
        else if
          lib.elem t [
            "if"
            "override"
            "order"
          ]
        then
          v // { content = dropNet v.content; }
        else
          removeAttrs v [ "networking" ];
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

  # Marks the harness's own definitions of `nodes`, which keep their
  # networking.
  harnessFile = "netns upstream harness";

  # The host side's node type: upstream's, with each of the test's own node
  # definitions passed through withoutNetworking. The test framework's
  # definitions (VLAN addresses, /etc/hosts, hostname) are test
  # infrastructure and stay. Test-level `defaults` are part of the base
  # type's modules and aren't stripped; no case uses them.
  hostNodeType =
    base:
    let
      strip =
        d:
        if d.file == harnessFile || lib.hasPrefix "${toString pkgs.path}/nixos/lib/testing/" d.file then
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

  adapter =
    { case, nested }:
    { config, lib, ... }:
    let
      me = config.networking.namespaces.${ns};
    in
    {
      imports = lib.catAttrs "host" (lib.attrValues (adjustments.of case));
      networking.namespaces.${ns} = {
        eval = nested;
        # The test NICs (eth1, ...). QEMU's user-mode eth0 isn't one of them
        # and stays in root.
        interfaces = lib.attrNames config.virtualisation.allInterfaces;
      };
      # No networking of the host's own: NixOS's default DHCP would start
      # dhcpcd on root and create its user, hiding what the namespace's
      # networking needs from the host.
      networking.useDHCP = lib.mkDefault false;
      systemd.services = lib.mkMerge [
        # Root's copies of everything that now runs in the namespace.
        (lib.mapAttrs (_: _: { enable = lib.mkForce false; }) me.harvested)
        # Each namespace copy answers to its upstream name, so the test
        # script's `systemctl stop network-addresses-tap0` or
        # wait_for_unit("dhcpcd.service") reach it. NixOS writes aliases after
        # masked units, so the alias replaces root's /dev/null mask.
        (lib.mapAttrs' (
          u: _: lib.nameValuePair me.unitMap.${u} { aliases = [ "${u}.service" ]; }
        ) me.harvested)
        # The test shell runs as a consumer, so every machine.succeed() runs
        # in the namespace, with its resolv.conf, nsncd and /run directories.
        { backdoor.networkNamespace = ns; }
        (lib.genAttrs (attachable nested me.harvested) (_: {
          networkNamespace = ns;
        }))
      ];
    };

  # Python run before upstream's script: per machine, rewrite the network
  # targets in every command to the namespace's. Root has its own
  # network.target, so these can't be aliases like the services; the
  # script always spells them out with `.target`, so a literal match can't
  # hit a command name. All driver commands, including systemctl calls
  # behind wait_for_unit(), go through Machine._execute.
  preamble = maps: ''
    import json
    import re
    from typing import Any

    _netns_maps: dict[str, dict[str, str]] = json.loads(r"""${builtins.toJSON maps}""")


    def _netns_wrap(m: Any) -> None:
        table: dict[str, str] = _netns_maps.get(m.name, {})
        if not table:
            return
        pat = re.compile("|".join(re.escape(k) for k in sorted(table, key=len, reverse=True)))
        orig = m._execute

        def _execute(command: str, *args: Any, **kwargs: Any) -> Any:
            return orig(pat.sub(lambda x: table[x.group(0)], command), *args, **kwargs)

        setattr(m, "_execute", _execute)


    for _m in machines:
        _netns_wrap(_m)

  '';

  inNamespace =
    case: test:
    let
      names = lib.attrNames test.config.nodes;
      forAll = m: { nodes = lib.genAttrs names (_: m); };

      # Evaluation 1: the upstream node plus the required defaults.
      nestedTest = test.extend {
        modules = [
          (forAll {
            imports = [
              base.required
              exportOptions
            ];
          })
        ];
      };
      nested = n: {
        config = nestedTest.config.nodes.${n};
        options = nestedTest.config.nodes.${n}.netnsTest.options;
      };

      # Evaluation 2: the upstream node without its networking, plus this
      # module and the adapter.
      wrapped = test.extend {
        modules = [
          (
            { options, ... }:
            {
              node.type = lib.mkForce (hostNodeType options.node.type.default);
            }
          )
          {
            _file = harnessFile;
            nodes = lib.genAttrs names (n: {
              imports = [
                netnsModule
                (adapter {
                  inherit case;
                  nested = nested n;
                })
              ];
            });
          }
          (
            { config, ... }:
            {
              testScript = lib.mkForce (
                preamble (
                  lib.mapAttrs (
                    _: c: lib.filterAttrs (u: _: lib.hasSuffix ".target" u) c.networking.namespaces.${ns}.unitMap
                  ) config.nodes
                )
                + test.config.testScriptString
                + builtins.readFile ../lib/no-ordering-cycles.py
              );
            }
          )
        ];
      };
    in
    {
      inherit wrapped;
      # The adjustments (adjustments.nix) the case runs with.
      adjustments = lib.attrNames (adjustments.of case);
      unsupported = lib.unique (
        lib.concatMap (n: wrapped.config.nodes.${n}.networking.namespaces.${ns}.unsupported) names
      );
    };

  # Cases the config can't reveal as unsupported, each with its reason.
  # Keep this short: an entry is a gap in `unsupported`, not a case list.
  # (While every user .link file is unsupported, `link` is also caught by the
  # module; this entry matters once that rule is narrowed to interfaces created
  # inside the namespace.)
  knownFailures = {
    link = "the test script creates foo inside the namespace, so udev never applies its .link file";
    dhcpSimple = "the test checks resolvconf for the nameservers dhcpcd learned, and DHCP nameservers aren't published from a namespace";
  };

  # Every case of an upstream suite: expected to pass unless the module
  # reports it unsupported, or it's a known failure.
  suite =
    tests:
    let
      all = lib.mapAttrs (
        k: t:
        let
          r = inNamespace k t;
        in
        r // { unsupported = r.unsupported ++ lib.optional (knownFailures ? ${k}) knownFailures.${k}; }
      ) (lib.filterAttrs (_: t: t.config.nodes != { }) tests);
    in
    {
      # Every case, whether it's expected to pass or not. Building one of
      # these evaluates only that case; `passing` and `expectedFailures`
      # evaluate every case's `unsupported` to sort them. See
      # ../lib/build-upstream.sh.
      cases = lib.mapAttrs (_: r: r.wrapped) all;
      passing = lib.mapAttrs (_: r: r.wrapped) (lib.filterAttrs (_: r: r.unsupported == [ ]) all);
      # Built separately: a failing case can wait out the driver's timeouts.
      expectedFailures = lib.mapAttrs (
        # The test itself is a lazy wrapper; testBuildFailure needs the derivation.
        _: r: pkgs.testers.testBuildFailure r.wrapped.config.rawTestDerivation // { inherit (r) unsupported; }
      ) (lib.filterAttrs (_: r: r.unsupported != [ ]) all);
      # Per case, the ids of the adjustments it runs with.
      adjustments = lib.mapAttrs (_: r: r.adjustments) all;
    };
in
{
  scripted = suite (
    import (pkgs.path + "/nixos/tests/networking/networkd-and-scripted.nix") {
      inherit pkgs;
      inherit (pkgs.stdenv.hostPlatform) system;
      networkd = false;
    }
  );
}
