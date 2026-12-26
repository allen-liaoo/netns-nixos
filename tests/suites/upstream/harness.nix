# Runs an upstream NixOS VM test with each node's networking inside a network
# namespace, `sut`: `adjust: test: { wrapped, unsupported, failedAssertions,
# explain }`, where `adjust` is the adjustments (adjustments.nix) the test
# runs with and `test` its pkgs.nixosTests entry. Everything else here
# applies to every test.
#
# Where a node's module ends up. Upstream's `nodes.<n>` is evaluated twice,
# with the test framework's own definitions for <n> (VLAN addresses,
# /etc/hosts, hostname) in both:
#
#   upstream nodes.<n>
#     ├─► stage 1: stage1.config.nodes.<n>
#     │     the whole node, plus namespaceRules. Never booted: stage 2 only
#     │     reads it, as the configuration of namespace `sut`.
#     └─► stage 2: stage2.config.nodes.<n>, the VM that boots
#           the node without its networking.* (lib/strip-networking.nix),
#           plus netnsModule and hostRules. hostRules' `namespace` points
#           networking.namespaces.sut.eval at stage 1's node, and the module
#           runs that node's networking services in the namespace.
#
# A specialisation of <n> is split the same way: stage 1 evaluates it with
# its networking, stage 2 without, and hostRules' `specialisations` makes
# the first the second's namespace.
#
# Stages 3 and 4 extend stage 2: stage 3 drives its VMs with upstream's test
# script, and stage 4 adds reasons a case is expected not to work.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  base = import ../../../modules/netns/lib/base.nix { inherit lib; };
  adjustments = import ./adjustments.nix { inherit lib; };
  stripNetworking = import ./lib/strip-networking.nix { inherit pkgs lib; };
  ns = "sut";

  # Stage 1: the namespace side. Each node as upstream wrote it, evaluated on
  # its own; stage 2 makes it the namespace's configuration.
  namespaceRules = {
    # The module's required defaults, not its `defaults`, so the test keeps
    # its own choices (firewall backend, DHCP).
    required = base.required;
    rootNamespaceIs = base.rootNamespaceIs ns;

    # Store options to refer to later when adding them into nested netns module
    exportOptions =
      { options, lib, ... }:
      {
        options.netnsTest.options = lib.mkOption {
          type = lib.types.raw;
          internal = true;
        };
        config.netnsTest.options = options;
      };
  };

  # Stage 2: the host side. Each node as a user would write it on the host,
  # with its stage-1 collected modules (`nested`) in namespace `sut`. Besides these,
  # the node's own definitions lose their networking.* (lib/strip-networking.nix):
  # a user writes networking in the namespace, and anything else would leak
  # what the namespace's networking needs onto the host.
  hostRules =
    { adjust, nested }:
    {
      # Stage 1's evaluation of this node becomes namespace `sut`'s
      # configuration, as if the user had written it in
      # networking.namespaces.sut.config. The module harvests its networking
      # services, sysctls and DNS from it.
      namespace = {
        networking.namespaces.${ns}.eval = nested;
      };

      # Each specialisation's namespace is stage 1's evaluation of the same
      # specialisation, so switching to it (switch-to-configuration) switches
      # the namespace's networking too. A specialisation starts from the
      # whole host side, `namespace` included, so this overrides it.
      specialisations = {
        specialisation = lib.mapAttrs (_: s: {
          configuration.networking.namespaces.${ns}.eval = lib.mkForce (asEval s.configuration);
        }) nested.config.specialisation;
      };

      # The test NICs (eth1, enp1s0, ...) moves into the namespaces.
      # QEMU's user-mode eth0 isn't one of them and stays in root.
      moveTestNics =
        { config, ... }:
        {
          networking.namespaces.${ns}.interfaces = lib.attrNames config.virtualisation.allInterfaces;
        };

      # NixOS's default DHCP would start dhcpcd on root and create its user,
      # hiding what the namespace's networking needs from the host.
      noHostDhcp = {
        networking.useDHCP = lib.mkDefault false;
      };

      # Likewise NixOS's default firewall, which would put its tools on the
      # host (nixos-firewall-tool, iptables) for the namespace's firewall.
      noHostFirewall = {
        networking.firewall.enable = lib.mkDefault false;
      };

      # Root's copies of everything that now runs in the namespace.
      maskHarvested =
        { config, ... }:
        {
          systemd.services = lib.mapAttrs (_: _: {
            enable = lib.mkForce false;
          }) config.networking.namespaces.${ns}.harvested;
        };

      # Each namespace copy answers to its upstream name, so the test script's
      # `systemctl stop network-addresses-tap0` or
      # wait_for_unit("dhcpcd.service") reach it. NixOS writes aliases after
      # masked units, so the alias replaces root's /dev/null mask.
      aliasHarvested =
        { config, ... }:
        let
          me = config.networking.namespaces.${ns};
        in
        {
          systemd.services = lib.mapAttrs' (
            u: _: lib.nameValuePair me.unitMap.${u} { aliases = [ "${u}.service" ]; }
          ) me.harvested;
        };

      # The test shell is an attached service, so every machine.succeed() runs in
      # the namespace, with its resolv.conf, nsncd and /run directories.
      shellInNamespace = {
        systemd.services.backdoor.networkNamespace = ns;
      };

      # The node's own non-networking services (httpd, kea on a router, ...)
      # run on the host, attached to the namespace. Read from the namespace
      # in use, so a specialisation attaches its own.
      attachServices =
        { config, ... }:
        let
          me = config.networking.namespaces.${ns};
        in
        {
          systemd.services = lib.genAttrs (attachable me.eval me.harvested) (_: {
            networkNamespace = ns;
          });
        };

      # The test's adjustments (adjustments.nix), workarounds users are told
      # about: host config, NICs to move besides the test NICs, and settings
      # of the namespace.
      adjustments =
        let
          placed = map adjustments.place adjust;
        in
        {
          imports = lib.catAttrs "host" placed;
          networking.namespaces.${ns} = lib.mkMerge (
            [ { interfaces = lib.concatLists (lib.catAttrs "nics" placed); } ]
            ++ lib.catAttrs "namespace" placed
          );
        };
    };

  # Stage 3: the test script, upstream's unchanged between two additions.
  testScript =
    { nodes, upstream }:
    # Root keeps its own network.target, so the namespace's targets can't be
    # aliases like its services. Instead, each machine's commands get the
    # namespace's target names, from the module's unitMap.
    builtins.replaceStrings
      [ "@targets@" ]
      [
        (builtins.toJSON (
          lib.mapAttrs (
            _: c: lib.filterAttrs (u: _: lib.hasSuffix ".target" u) c.networking.namespaces.${ns}.unitMap
          ) nodes
        ))
      ]
      (builtins.readFile ./lib/rewrite-targets.py)
    + upstream
    # Ordering cycles that systemd broke, as in this module's own tests.
    + builtins.readFile ../../lib/no-ordering-cycles.py;

  # Stage 4: what the harness can't do for a test, found from its test-level
  # configuration. Each is a reason the case is expected not to work, next to
  # the module's own (networking.namespaces.<name>.unsupported).
  limits =
    { options, config, ... }:
    {
      options.netnsLimits = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        internal = true;
      };
      config.netnsLimits =
        # Part of the node type's own modules, which stage 2 doesn't see, so
        # their networking isn't stripped from the host side.
        map
          (
            d:
            "harness: the test sets `defaults` (config for every node, in ${d.file}), which the harness can't strip networking from, so any networking in it would also apply on the host, not only in the namespace"
          )
          (
            lib.filter (
              d: !stripNetworking.fromFramework d.file && !isEmptyModule d.value
            ) options.defaults.definitionsWithLocations
          )
        ++
          lib.optional (config.containers or { } != { })
            "harness: the test runs nspawn test machines (`containers`: ${lib.concatStringsSep ", " (lib.attrNames config.containers)}), which the harness doesn't put in a namespace, only `nodes`";
    };

  # Applies the stages to `test`, in order.
  inNamespace =
    adjust: test:
    let
      names = lib.attrNames test.config.nodes;
      forAll = m: { nodes = lib.genAttrs names (_: m); };

      # Stage 1: every upstream nodes.<n>, unchanged, plus namespaceRules.
      # Only read, through `nested`; nothing of stage 1 is built.
      stage1 = test.extend {
        modules = [
          (forAll { imports = lib.attrValues namespaceRules; })
          # dhcpcd without udev, as evalNs does (base.dhcpcdWithoutUdev).
          # Test nodes don't go through evalNs. When the test sets node.pkgs,
          # each node uses that package set and nixpkgs.overlays are
          # read-only, so the `pkgs` module argument is replaced, as in
          # evalNs. Otherwise each node builds its own package set, and an
          # overlay changes dhcpcd in it.
          (
            { config, ... }:
            forAll (
              # prefer override because overlay is innefficient
              if config.node.pkgs != null then
                { _module.args.pkgs = lib.mkForce (base.dhcpcdWithoutUdev config.node.pkgs); }
              else
                {
                  nixpkgs.overlays = [ (_: prev: { dhcpcd = prev.dhcpcd.override { withUdev = false; }; }) ];
                }
            )
          )
        ];
      };
      # Stage 1's node <n>, as namespace `sut`'s configuration.
      nested = n: asEval stage1.config.nodes.${n};

      # Stage 2: upstream's nodes.<n> definitions lose their networking.*,
      # and every node gets the netns module and hostRules, kept whole, with
      # stage 1's node as the namespace. Extends `test`, not stage 1:
      # `extend` only adds, so stage 1's namespaceRules and dhcpcd override
      # would reach the host VMs.
      stage2 = test.extend {
        modules = [
          stripNetworking.module
          (stripNetworking.keepNetworking {
            nodes = lib.genAttrs names (n: {
              imports = [
                netnsModule
              ]
              ++ lib.attrValues (hostRules {
                inherit adjust;
                nested = nested n;
              });
            });
          })
        ];
      };

      # Stage 3: upstream's script, run against the stage-2 nodes.
      stage3 = stage2.extend {
        modules = [
          (
            { config, ... }:
            {
              testScript = lib.mkForce (testScript {
                inherit (config) nodes;
                upstream = test.config.testScriptString;
              });
            }
          )
        ];
      };

      # Stage 4: the test that's built, with the harness's limits.
      stage4 = stage3.extend { modules = [ limits ]; };
    in
    {
      wrapped = stage4;
      # The harness's limits, and the module's own reasons from every node
      # and its specialisations.
      unsupported = lib.unique (
        stage4.config.netnsLimits ++ lib.concatMap (n: reasons stage4.config.nodes.${n}) names
      );
      # The messages of the assertions any node or specialisation fails, which
      # stop the test from being evaluated.
      failedAssertions = lib.unique (
        lib.concatMap (n: failedAssertionsOf stage4.config.nodes.${n}) names
      );
      # What the rules above amount to, per node.
      explain = lib.genAttrs names (n: explain stage4.config.nodes.${n});
    };

  # Helpers.

  # A stage-1 configuration (a node, or one of its specialisations), in the
  # form networking.namespaces.<name>.eval takes.
  asEval = config: {
    inherit config;
    options = config.netnsTest.options;
  };

  # The module's reasons from a stage-2 node and its specialisations.
  reasons =
    node:
    node.networking.namespaces.${ns}.unsupported
    ++ lib.concatMap (s: reasons s.configuration) (lib.attrValues node.specialisation);

  # The messages of the assertions a stage-2 node and its specialisations fail.
  failedAssertionsOf =
    node:
    map (a: a.message) (lib.filter (a: !a.assertion) node.assertions)
    ++ lib.concatMap (s: failedAssertionsOf s.configuration) (lib.attrValues node.specialisation);

  # A stage-2 node (or specialisation) as the harness set it up: the NICs in
  # the namespace, the services harvested into it (by their upstream names),
  # the node's own services attached to it, and the same for each
  # specialisation. Exposed per case and node as upstreamTests.explain, e.g.
  #   nix eval --json .#upstreamTests.explain.networking.scripted.loopback
  # which evaluates the case's nodes, but builds nothing.
  explain =
    node:
    let
      me = node.networking.namespaces.${ns};
    in
    {
      interfaces = me.interfaces;
      harvested = lib.attrNames me.harvested;
      attached = attachable me.eval me.harvested;
    }
    // lib.optionalAttrs (node.specialisation != { }) {
      specialisations = lib.mapAttrs (_: s: explain s.configuration) node.specialisation;
    };

  # Services a test node has without any test-specific configuration, under
  # the same conditions as the namespace side.
  frameworkServices =
    (pkgs.testers.runNixOSTest {
      name = "netns-framework-baseline";
      nodes.n.imports = [ base.required ];
      testScript = "";
    }).config.nodes.n.systemd.services;

  # The node's services that are neither the framework's nor harvested.
  # Computed from the namespace side, so it can't recurse into the host's
  # systemd.services.
  attachable =
    nested: harvested:
    lib.attrNames (
      lib.filterAttrs (
        u: s: s.enable && !(frameworkServices ? ${u}) && !(harvested ? ${u}) && u != "backdoor"
      ) nested.config.systemd.services
    );

  # A module with nothing in it but (nested) empty imports, like legacy
  # makeTest's `defaults` when it's given no extraConfigurations.
  isEmptyModule =
    m:
    builtins.isAttrs m
    && lib.all (
      k:
      lib.elem k [
        "_file"
        "key"
        "imports"
      ]
    ) (lib.attrNames m)
    && lib.all isEmptyModule (m.imports or [ ]);
in
inNamespace
