# Run upstream NixOS networking VM tests with each node's networking inside a
# network namespace.
#
# For every node of an upstream test, the same upstream configuration is
# evaluated twice:
#   - as the namespace: the upstream node plus nested-base.nix's `required`
#     defaults. Its networking services are harvested as usual.
#   - as the host: the upstream node plus this module and `adapter`, which
#     masks root's copies of the harvested services, runs the test shell
#     (backdoor.service) as a namespace consumer, and attaches the node's
#     other services to the namespace.
# Upstream's test script then runs unchanged, except that unit names in its
# commands are rewritten from the module's unitMap.
#
# Whether a case is expected to pass comes from the module's `unsupported`
# checks.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  base = import ../../nested-base.nix { inherit lib; };
  ns = "sut";

  # Phase A only: NICs can't be moved into a namespace yet, so test NICs
  # aren't created at all. Applied to every evaluation. Remove with NIC moves.
  noNics =
    { lib, ... }:
    {
      virtualisation.vlans = lib.mkForce [ ];
      virtualisation.interfaces = lib.mkForce { };
    };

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
      nodes.n.imports = [
        base.required
        noNics
      ];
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

  adapter =
    { nested }:
    { config, lib, ... }:
    let
      me = config.networking.namespaces.${ns};
    in
    {
      networking.namespaces.${ns}.eval = nested;
      systemd.services = lib.mkMerge [
        # Root's copies of everything that now runs in the namespace.
        (lib.mapAttrs (_: _: { enable = lib.mkForce false; }) me.harvested)
        # The test shell runs as a consumer, so every machine.succeed() runs
        # in the namespace, with its resolv.conf, nsncd and /run directories.
        { backdoor.networkNamespace = ns; }
        (lib.genAttrs (attachable nested me.harvested) (_: {
          networkNamespace = ns;
        }))
      ];
    };

  # Python run before upstream's script: per machine, rewrite unit names in
  # every command from the module's unitMap. All driver commands, including
  # systemctl calls behind wait_for_unit(), go through Machine._execute.
  preamble = maps: ''
    import json
    import re
    from typing import Any

    _netns_maps: dict[str, dict[str, str]] = json.loads(r"""${builtins.toJSON maps}""")


    def _netns_wrap(m: Any) -> None:
        table: dict[str, str] = _netns_maps.get(m.name, {})
        if not table:
            return
        keys: list[str] = sorted(table, key=len, reverse=True)
        names = "|".join(re.escape(k) for k in keys)
        pat = re.compile(r"(?<![\w.@/-])(" + names + r")(?![\w@/-])")
        orig = m._execute

        def _execute(command: str, *args: Any, **kwargs: Any) -> Any:
            return orig(pat.sub(lambda x: table[x.group(1)], command), *args, **kwargs)

        setattr(m, "_execute", _execute)


    for _m in machines:
        _netns_wrap(_m)

  '';

  inNamespace =
    test:
    let
      names = lib.attrNames test.config.nodes;
      forAll = m: { nodes = lib.genAttrs names (_: m); };

      # Evaluation 1: the upstream node plus the required defaults.
      nestedTest = test.extend {
        modules = [
          (forAll {
            imports = [
              base.required
              noNics
              exportOptions
            ];
          })
        ];
      };
      nested = n: {
        config = nestedTest.config.nodes.${n};
        options = nestedTest.config.nodes.${n}.netnsTest.options;
      };

      # Evaluation 2: the upstream node plus this module and the adapter.
      wrapped = test.extend {
        modules = [
          {
            nodes = lib.genAttrs names (n: {
              imports = [
                netnsModule
                noNics
                (adapter { nested = nested n; })
              ];
            });
          }
          (
            { config, ... }:
            {
              testScript = lib.mkForce (
                preamble (lib.mapAttrs (_: c: c.networking.namespaces.${ns}.unitMap) config.nodes)
                + test.config.testScriptString
              );
            }
          )
        ];
      };

      script = test.config.testScriptString;
      # Phase A only: a script that uses a test NIC can't pass without NIC
      # moves, even when the config never names it (caseSensitiveRenaming).
      nicsInScript = lib.concatMap (
        n:
        lib.filter (nic: lib.hasInfix nic script) (
          lib.attrNames test.config.nodes.${n}.virtualisation.allInterfaces
        )
      ) names;
    in
    {
      inherit wrapped;
      unsupported = lib.unique (
        lib.concatMap (n: wrapped.config.nodes.${n}.networking.namespaces.${ns}.unsupported) names
        ++ map (nic: "the test script uses ${nic}, and NICs can't be moved into a namespace yet") nicsInScript
      );
    };

  # Cases the config can't reveal as unsupported, each with its reason.
  # Keep this short: an entry is a gap in `unsupported`, not a case list.
  # (While every user .link file is unsupported, `link` is also caught by the
  # module; this entry matters once that rule is narrowed to links created
  # inside the namespace.)
  knownFailures = {
    link = "the test script creates foo inside the namespace, so udev never applies its .link file";
  };

  # Every case of an upstream suite: expected to pass unless the module
  # reports it unsupported, or it's a known failure.
  suite =
    tests:
    let
      all = lib.mapAttrs (
        k: t:
        let
          r = inNamespace t;
        in
        r // { unsupported = r.unsupported ++ lib.optional (knownFailures ? ${k}) knownFailures.${k}; }
      ) (lib.filterAttrs (_: t: t.config.nodes != { }) tests);
    in
    {
      passing = lib.mapAttrs (_: r: r.wrapped) (lib.filterAttrs (_: r: r.unsupported == [ ]) all);
      # Built separately: a failing case can wait out the driver's timeouts.
      expectedFailures = lib.mapAttrs (
        # The test itself is a lazy wrapper; testBuildFailure needs the derivation.
        _: r: pkgs.testers.testBuildFailure r.wrapped.config.rawTestDerivation // { inherit (r) unsupported; }
      ) (lib.filterAttrs (_: r: r.unsupported != [ ]) all);
    };
in
{
  scripted = suite (
    import "${pkgs.path}/nixos/tests/networking/networkd-and-scripted.nix" {
      inherit pkgs;
      inherit (pkgs.stdenv.hostPlatform) system;
      networkd = false;
    }
  );
}
