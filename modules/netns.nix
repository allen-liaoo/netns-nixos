# networking.namespaces MVP: reuse upstream networking code unchanged.
#
# Each namespace is a nested NixOS evaluation (the same mechanism as
# containers.<name>.config) that contains only networking configuration.
# Every option type, default, apply function and implementation therefore
# comes from upstream. This module only:
#   1. creates the namespace (netns@.service),
#   2. "harvests" the systemd services the upstream networking modules
#      defined in the nested evaluation, and redefines them on the host as
#      ordinary systemd.services entries, with the namespace name prefixed,
#      NetworkNamespacePath= added, and their hard-coded /run and /var/lib
#      paths bind-mounted per namespace,
#   3. applies the nested evaluation's net.* sysctls inside the namespace,
#   4. creates veth pairs (no upstream module can create a cross-namespace
#      link) and attaches services to a namespace.
{
  config,
  lib,
  pkgs,
  utils,
  modulesPath,
  ...
}:
let
  inherit (lib) mkOption types;
 
  hostConfig = config;
  cfg = config.networking.namespaces;
  enabled = lib.filterAttrs (_: ns: builtins.seq ns.name ns.enable) cfg;
 
  ip = "${pkgs.iproute2}/bin/ip";
  nsPath = n: "/run/netns/${n}";
  anchor = n: "netns@${n}.service";
  preTarget = n: "netns-${n}-pre.target";
  networkTarget = n: "netns-${n}-network.target";
  onlineTarget = n: "netns-${n}-online.target";
  upTarget = n: "netns-${n}.target";
  # The root targets upstream's networking units hang off -> each namespace's
  # own copy, with the same meaning: systemd's network targets
  # (systemd.special(7)), and multi-user.target for "the namespace is up".
  specialTargets = n: {
    "network-pre.target" = preTarget n;
    "network.target" = networkTarget n;
    "network-online.target" = onlineTarget n;
    "multi-user.target" = upTarget n;
  };
  useNsncd = config.services.nscd.enable && config.services.nscd.enableNsncd;
  moveUnit = n: nic: "netns-${n}-move-${nic}";
  nsNft = m: lib.optional (enabled.${m}.harvested ? "nftables") "netns-${m}-nftables.service";
 
  # ------------------------------------------------------- nested evaluation

  nestedBase = import ./base.nix { inherit lib; };

  evalNs =
    n: defs:
    (import "${modulesPath}/../lib/eval-config.nix" {
      system = null;
      prefix = [
        "networking"
        "namespaces"
        n
        "config"
      ];
      modules = [
        nestedBase.required
        nestedBase.defaults
        {
          # Share the host's package set: no second nixpkgs evaluation, and
          # harvested units reference the same store paths as the host.
          nixpkgs.pkgs = pkgs;
          system.stateVersion = config.system.stateVersion;
          networking.hostName = lib.mkDefault config.networking.hostName;
        }
      ]
      ++ defs;
    });

  # Services are harvested by provenance: a service is redefined on the host
  # if at least one of its definitions comes from one of these upstream
  # module files (relative to nixos/modules, without .nix). New services
  # upstream adds to these files are picked up without changes here.
  # Everything else the nested evaluation generates (journald, getty, ...) is
  # ignored; see `dropped` for the warning when that loses something.
  harvestFiles = [
    "tasks/network-interfaces(-scripted)?"
    "services/networking/nftables"
    "services/networking/firewall(-iptables|-nftables)?"
    "services/networking/nat(-iptables|-nftables)?"
    "services/networking/wireguard"
    "services/networking/dhcpcd"
  ];

  fromNetworkingModule =
    file:
    lib.any (re: builtins.match ".*/nixos/modules/(${re})\\.nix" (toString file) != null) harvestFiles;

  # Unit name -> files that define it in the nested evaluation's
  # systemd.<kind> (services, targets). Top-level mkIf/mkMerge are already
  # discharged in definitionsWithLocations, so the definitions of disabled
  # modules don't appear.
  unitFiles =
    nested: kind:
    lib.zipAttrs (
      map (d: lib.mapAttrs (_: _: d.file) d.value) nested.options.systemd.${kind}.definitionsWithLocations
    );

  harvestedOf =
    ns:
    let
      files = unitFiles ns.eval "services";
    in
    lib.filterAttrs (
      u: svc:
      svc.enable
      && (
        lib.any fromNetworkingModule (files.${u} or [ ])
        || lib.any (re: builtins.match re u != null) ns.extraHarvest
      )
    ) ns.eval.config.systemd.services;

  # Targets the upstream networking modules define, picked like services:
  # wireguard-<name>.target (what pulls in wireguard-<name>.service),
  # networking-scripted.target, and their additions to network.target.
  harvestedTargetsOf =
    ns:
    let
      files = unitFiles ns.eval "targets";
    in
    lib.filterAttrs (
      u: t: t.enable && lib.any fromNetworkingModule (files.${u} or [ ])
    ) ns.eval.config.systemd.targets;

  # The nested evaluation with no user modules. The base module only reads
  # host-wide values, so one baseline serves every namespace. It is only
  # used for the warning below.
  baseline = (evalNs "_baseline" [ ]).config.systemd.services;

  # Services the user's `config` enabled that are neither harvested nor part
  # of the baseline: they would silently not run.
  dropped =
    ns:
    lib.attrNames (
      lib.filterAttrs (
        u: svc: svc.enable && !(baseline.${u}.enable or false) && !(ns.harvested ? ${u})
      ) ns.eval.config.systemd.services
    );
 
  # ------------------------------------------------------- unsupported config
  #
  # Configuration that evaluates but can't work inside a namespace, mostly
  # because it relies on udev, which never sees links in a namespace.

  # systemd.network.<kind> entry name -> files that define it in the nested
  # evaluation.
  networkFiles =
    nested: kind:
    lib.zipAttrs (
      map (d: lib.mapAttrs (_: _: d.file) d.value) nested.options.systemd.network.${kind}.definitionsWithLocations
    );
  # Entries something other than the harvested upstream modules defines.
  userNetworkEntries =
    nested: kind:
    lib.attrNames (lib.filterAttrs (_: files: !lib.all fromNetworkingModule files) (networkFiles nested kind));

  unsupportedOf =
    n: ns:
    let
      c = ns.eval.config.networking;
      # Links that something creates inside this namespace.
      createdHere =
        lib.attrNames ns.veths
        ++ lib.concatLists (
          lib.mapAttrsToList (
            _: other: lib.mapAttrsToList (_: v: v.peer.name) (lib.filterAttrs (_: v: v.peer.namespace == n) other.veths)
          ) cfg
        )
        ++ lib.attrNames (lib.filterAttrs (_: i: i.virtual) c.interfaces)
        ++ lib.concatMap lib.attrNames [
          c.bridges
          c.bonds
          c.vlans
          c.macvlans
          c.ipvlans
          c.sits
          c.ipips
          c.greTunnels
          c.wireguard.interfaces
        ];
      # Links moved in from root.
      movedIn =
        ns.interfaces
        ++ lib.attrNames (
          lib.filterAttrs (_: w: w.interfaceNamespace == n) hostConfig.networking.wireguard.interfaces
        );
      configured = lib.filter (i: i != "lo") (lib.attrNames c.interfaces);
      # Applied by udev .link files: on the host, before a NIC is moved, and
      # never to links created inside a namespace.
      udevSettings = i: i.macAddress != null || i.mtu != null || i.wakeOnLan.enable;
      hostIfs = hostConfig.networking.interfaces;
    in
    map (
      i:
      "networking.interfaces.${i} is configured, but nothing creates it in the namespace. Add networking.namespaces.${n}.veths.${i}, or set virtual = true. (If networking.localCommands creates it, its address setup may still race.)"
    ) (lib.subtractLists (createdHere ++ movedIn) configured)
    ++ map (
      i:
      "networking.interfaces.${i}: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to links created inside a namespace."
    ) (lib.filter (i: lib.elem i createdHere && udevSettings c.interfaces.${i}) configured)
    ++ map (
      i:
      "networking.interfaces.${i}: macAddress, mtu and wakeOnLan are applied by udev .link files, which are dropped inside a namespace. Set them in the host's networking.interfaces.${i} instead; root's udev applies them before ${i} is moved."
    ) (
      lib.filter (
        i: c.interfaces ? ${i} && udevSettings c.interfaces.${i} && !(hostIfs ? ${i} && udevSettings hostIfs.${i})
      ) ns.interfaces
    )
    ++ lib.optional (c.wlanInterfaces != { }) "networking.wlanInterfaces are created by udev rules, which never run in a namespace."
    ++ lib.optional (c.hostName != hostConfig.networking.hostName) "networking.hostName is ignored: a network namespace shares the host's hostname (\"${hostConfig.networking.hostName}\")."
    # The hostname is per UTS namespace, so it's the host's. dhcpcd only
    # changes it while it's one of these, checked at run time.
    ++ lib.optional (
      ns.harvested ? dhcpcd
      && c.dhcpcd.setHostname
      && lib.elem hostConfig.networking.hostName [ "" "localhost" "nixos" ]
    ) "networking.dhcpcd.setHostname would let this namespace's DHCP lease set the host's hostname (\"${hostConfig.networking.hostName}\" on the host). Set networking.dhcpcd.setHostname = false here, or give the host a hostname."
    ++ lib.optional (c.vswitches != { }) "networking.vswitches needs Open vSwitch, a single global daemon."
    ++ map (
      l: "systemd.network.links.${l} is applied by udev, which never sees links inside a namespace."
    ) (userNetworkEntries ns.eval "links")
    ++ map (
      k: "systemd.network.${k} is read by systemd-networkd, which doesn't run in a namespace."
    ) (
      lib.concatMap (kind: map (e: "${kind}.${e}") (userNetworkEntries ns.eval kind)) [
        "netdevs"
        "networks"
      ]
    );

  # ------------------------------------------------------- service harvest
  #
  # A harvested service is rebuilt on the host from the nested evaluation's
  # merged systemd.services.<u> value. We copy exactly the fields that
  # systemd-lib's serviceToUnit/commonUnitText read to produce the unit file
  # (unitConfig, serviceConfig, environment, the X-* flags, install lists),
  # with two adjustments for fields the host would otherwise compute a second
  # time:
  #   - unitConfig keys that systemd-lib.nix derives from the high-level
  #     options (after -> After, description -> Description, ...) are dropped;
  #     the high-level options are passed instead, renamed, and the host
  #     derives the keys again.
  #   - environment.PATH was derived from `path`; it is kept with mkForce,
  #     because the host would derive another one from its default path.
  # `script`, `preStop`, ... are not passed: the copied serviceConfig.Exec*
  # already points at the scripts the nested evaluation built.
  # If upstream adds another derived field, evaluation fails with a conflict
  # instead of silently producing a wrong unit.
 
  derivedUnitKeys = [
    "Requires"
    "Wants"
    "Upholds"
    "After"
    "Before"
    "BindsTo"
    "PartOf"
    "Conflicts"
    "Requisite"
    "Description"
    "Documentation"
    "OnFailure"
    "OnSuccess"
  ];
 
  depOptions = [
    "after"
    "before"
    "wants"
    "requires"
    "bindsTo"
    "partOf"
    "conflicts"
    "requisite"
    "upholds"
    "onFailure"
    "onSuccess"
    "wantedBy"
    "requiredBy"
    "upheldBy"
  ];
 
  # Unit names inside the nested evaluation -> names on the host.
  mapUnit =
    n: ns: u:
    if specialTargets n ? ${u} then
      (specialTargets n).${u}
    else if lib.hasSuffix ".service" u && ns.harvested ? ${lib.removeSuffix ".service" u} then
      "netns-${n}-${u}"
    else if lib.hasSuffix ".target" u && ns.harvestedTargets ? ${lib.removeSuffix ".target" u} then
      "netns-${n}-${u}"
    else
      u;
 
  asList = x: if builtins.isList x then x else lib.filter (w: w != "") (lib.splitString " " (toString x));
 
  harvestedServices =
    n: ns:
    lib.mapAttrs' (
      u: svc:
      let
        sc = svc.serviceConfig;
        runtimeDirs = asList (sc.RuntimeDirectory or [ ]);
        stateDirs = asList (sc.StateDirectory or [ ]);
        perNs = d: "nixos-netns/${n}/${d}";
        # PID 1 reads PIDFile= itself, outside the service's bind mounts, so
        # a PID file under a redirected RuntimeDirectory must name the
        # per-namespace path. (dhcpcd: /run/dhcpcd/pid.)
        redirectRun =
          p:
          let
            hit = lib.findFirst (
              d: lib.hasPrefix "/run/${d}/" p || lib.hasPrefix "/var/run/${d}/" p
            ) null runtimeDirs;
          in
          if hit == null then
            p
          else
            "/run/${perNs hit}/"
            + lib.removePrefix "/run/${hit}/" (lib.removePrefix "/var/run/${hit}/" p);
      in
      lib.nameValuePair "netns-${n}-${u}" (
        {
          inherit (svc)
            description
            documentation
            restartIfChanged
            reloadIfChanged
            stopIfChanged
            notSocketActivated
            aliases
            ;
          unitConfig = removeAttrs svc.unitConfig derivedUnitKeys;
          environment =
            removeAttrs svc.environment [ "PATH" ]
            // lib.optionalAttrs (svc.environment ? PATH) { PATH = lib.mkForce svc.environment.PATH; };
          serviceConfig =
            removeAttrs sc [
              "RuntimeDirectory"
              "StateDirectory"
              "BindPaths"
              "BindReadOnlyPaths"
            ]
            // {
              NetworkNamespacePath = nsPath n;
              # Upstream scripts keep their literal /run and /var/lib paths;
              # each namespace gets its own copy behind a bind mount.
              BindPaths =
                asList (sc.BindPaths or [ ])
                ++ [ "/run/nixos/netns/${n}/network:/run/nixos/network" ]
                ++ map (d: "/run/${perNs d}:/run/${d}") runtimeDirs
                ++ map (d: "/var/lib/${perNs d}:/var/lib/${d}") stateDirs;
              BindReadOnlyPaths =
                asList (sc.BindReadOnlyPaths or [ ])
                ++ lib.optional (ns.nameservers != [ ]) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
            }
            // lib.optionalAttrs (sc ? PIDFile) { PIDFile = redirectRun sc.PIDFile; }
            // lib.optionalAttrs (runtimeDirs != [ ]) { RuntimeDirectory = map perNs runtimeDirs; }
            // lib.optionalAttrs (stateDirs != [ ]) { StateDirectory = map perNs stateDirs; };
        }
        // lib.genAttrs depOptions (o: map (mapUnit n ns) svc.${o})
        // (
          let
            # Moved NICs: stand-in for the .device dependency upstream drops
            # under boot.isContainer, so addresses come back if the NIC does.
            nic = lib.removePrefix "network-addresses-" u;
            moved = lib.optional (lib.elem nic ns.interfaces) "${moveUnit n nic}.service";
          in
          {
            after = map (mapUnit n ns) svc.after ++ [ (anchor n) ] ++ moved;
            bindsTo = map (mapUnit n ns) svc.bindsTo ++ [ (anchor n) ] ++ moved;
          }
        )
      )
    ) ns.harvested;

  # A harvested target, rebuilt on the host like a harvested service. One
  # that maps to a special target (network.target) merges into the
  # namespace's copy of it.
  harvestedTargetUnits =
    n: ns:
    lib.mapAttrs' (
      u: t:
      lib.nameValuePair (lib.removeSuffix ".target" (mapUnit n ns "${u}.target")) (
        {
          description = lib.mkDefault t.description;
          inherit (t) documentation;
          unitConfig = removeAttrs t.unitConfig derivedUnitKeys;
        }
        // lib.genAttrs depOptions (o: map (mapUnit n ns) t.${o})
        // {
          after = map (mapUnit n ns) t.after ++ [ (anchor n) ];
          bindsTo = map (mapUnit n ns) t.bindsTo ++ [ (anchor n) ];
        }
      )
    ) ns.harvestedTargets;

  sysctlValue =
    v:
    if v == true then
      "1"
    else if v == false then
      "0"
    else
      toString v;
 
  nsSysctl =
    ns:
    lib.filterAttrs (k: v: lib.hasPrefix "net." k && v != null) ns.eval.config.boot.kernel.sysctl
    // ns.sysctl;
 
  # net.ipv{4,6}.conf.<link>.* needs the link; root re-applies these from a
  # udev rule, which never fires inside a namespace.
  isLinkKey =
    k:
    let
      m = builtins.match "net\\.ipv[46]\\.conf\\.([^.]+)\\..*" k;
    in
    m != null && !(lib.elem (lib.head m) [ "all" "default" ]);
 
  sysctlUnit =
    n: ns: suffix: attrs: extra:
    lib.mkMerge [
      {
        description = "net.* sysctls of netns ${n} (${suffix})";
        bindsTo = [ (anchor n) ];
        after = [ (anchor n) ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          NetworkNamespacePath = nsPath n;
          # -e: skip keys that do not exist in a non-init namespace.
          ExecStart = "${pkgs.procps}/bin/sysctl -e -p ${pkgs.writeText "netns-${n}-sysctl-${suffix}.conf" (
            lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${sysctlValue v}\n") attrs)
          )}";
        };
      }
      extra
    ];
 
  nsOpts =
    { name, config, ... }:
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
        };
        name = mkOption {
          type = types.strMatching "[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}";
          default = name;
          readOnly = true;
        };
        config = mkOption {
          type = types.deferredModule;
          default = { };
          description = ''
            NixOS networking configuration of this namespace: `networking.interfaces`,
            `networking.firewall`, `networking.nftables`, `networking.nat`,
            `networking.wireguard`, `networking.nameservers`, `networking.localCommands`, ...
            exactly as for the host.
          '';
          example = lib.literalExpression ''
            {
              networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
              networking.firewall.allowedTCPPorts = [ 8080 ];
            }
          '';
        };
        eval = mkOption {
          type = types.raw;
          internal = true;
          default = evalNs name [ config.config ];
          description = ''
            The nested evaluation: an attribute set with at least `config` and `options`.
            Overridden by the upstream-test harness, which supplies an existing evaluation.
          '';
        };
        unitMap = mkOption {
          type = types.attrsOf types.str;
          readOnly = true;
          internal = true;
          default =
            lib.mapAttrs' (u: _: lib.nameValuePair u "netns-${name}-${u}") config.harvested
            // removeAttrs (lib.genAttrs (
              lib.attrNames (specialTargets name) ++ map (u: "${u}.target") (lib.attrNames config.harvestedTargets)
            ) (mapUnit name config)) [ "multi-user.target" ];
          description = ''
            Unit names in the nested evaluation (services without `.service`, targets with
            `.target`) -> unit names on the host. The same renaming harvested units'
            dependencies get, except `multi-user.target`, which stays root's.
          '';
        };
        unsupported = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          internal = true;
          default = unsupportedOf name config;
          description = "Reasons this namespace's configuration can't work in a namespace. Emitted as warnings.";
        };
        harvested = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvestedOf config;
          description = "The nested evaluation's services that are redefined on the host.";
        };
        harvestedTargets = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvestedTargetsOf config;
          description = "The nested evaluation's targets that are redefined on the host.";
        };
        extraHarvest = mkOption {
          type = types.listOf types.str;
          internal = true;
          default = [ ];
          description = ''
            Regexes of extra service names (without `.service`) in the nested evaluation's
            systemd.services to redefine on the host, for networking services defined outside
            the upstream modules this module knows about. Services from those modules are
            always harvested.
          '';
        };
        sysctl = mkOption {
          type = types.attrsOf (types.nullOr (types.oneOf [ types.bool types.str types.int ]));
          default = { };
          description = "Extra net.* sysctls; merged over the nested evaluation's net.* boot.kernel.sysctl.";
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = config.eval.config.networking.nameservers;
        };
        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth1" ];
          description = ''
            Existing root-namespace interfaces, such as physical NICs, to move into this
            namespace. Configure them in `config.networking.interfaces`. They return to the
            root namespace when the namespace is stopped.
          '';
        };
        veths = mkOption {
          default = { };
          description = "veth pairs with one end in this namespace. Configure addresses in `config.networking.interfaces`.";
          type = types.attrsOf (
            types.submodule {
              options.peer = {
                name = mkOption { type = types.str; };
                namespace = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                };
              };
            }
          );
        };
      };
 
    };
 
  consumer = n: {
    bindsTo = [ (anchor n) ];
    # The whole namespace, including its firewall, not only what's needed
    # to be online.
    wants = [ (upTarget n) ];
    after = [
      (anchor n)
      (onlineTarget n)
    ];
    serviceConfig = {
      NetworkNamespacePath = nsPath n;
      BindReadOnlyPaths = lib.optional (
        enabled.${n}.nameservers != [ ]
      ) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
      BindPaths =
        lib.optional useNsncd "/run/nscd-netns/${n}:/run/nscd"
        # The namespace's own /run and /var/lib directories (dhcpcd's control
        # socket, ...), as its harvested services see them. "-": a directory
        # that doesn't exist yet is skipped.
        ++ lib.concatMap (
          svc:
          map (d: "-/run/nixos-netns/${n}/${d}:/run/${d}") (asList (svc.serviceConfig.RuntimeDirectory or [ ]))
          ++ map (d: "-/var/lib/nixos-netns/${n}/${d}:/var/lib/${d}") (
            asList (svc.serviceConfig.StateDirectory or [ ])
          )
        ) (lib.attrValues enabled.${n}.harvested);
    };
  };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
    default = { };
  };
 
  options.systemd.services = mkOption {
    type = types.attrsOf (
      types.submodule (
        { config, ... }:
        {
          options.networkNamespace = mkOption {
            type = types.nullOr types.str;
            default = null;
          };
          config = lib.mkIf (config.networkNamespace != null && enabled ? ${config.networkNamespace}) (
            consumer config.networkNamespace
          );
        }
      )
    );
  };
 
  config = lib.mkIf (enabled != { }) (
    lib.mkMerge [
      {
        # Nested-evaluation assertions and warnings surface on the host.
        assertions = lib.concatLists (
          lib.mapAttrsToList (
            n: ns:
            map (a: a // { message = "networking.namespaces.${n}.config: ${a.message}"; }) ns.eval.config.assertions
            ++ lib.mapAttrsToList (v: veth: {
              assertion = veth.peer.namespace == null || enabled ? ${veth.peer.namespace};
              message = "networking.namespaces.${n}.veths.${v}.peer.namespace is not declared.";
            }) ns.veths
          ) enabled
        );
        warnings = lib.concatLists (
          lib.mapAttrsToList (
            n: ns:
            map (w: "networking.namespaces.${n}.config: ${w}") ns.eval.config.warnings
            ++ map (m: "networking.namespaces.${n}.config: ${m}") ns.unsupported
            ++ lib.optional (dropped ns != [ ]) (
              "networking.namespaces.${n}.config enables services that don't run in the namespace: "
              + lib.concatMapStringsSep ", " (u: "${u}.service") (dropped ns)
              + ". Run them on the host with systemd.services.<name>.networkNamespace = \"${n}\", or add them to networking.namespaces.${n}.extraHarvest."
            )
          ) enabled
        );
 
        systemd.services."netns@" = {
          description = "Network namespace %i";
          restartIfChanged = false;
          # `ip netns add` uses /var/run/netns. /var/run is a symlink that
          # systemd-tmpfiles-setup creates, so on a fresh or ephemeral root
          # it doesn't exist before that.
          after = [
            "systemd-sysctl.service"
            "systemd-tmpfiles-setup.service"
          ];
          before = [ "shutdown.target" ];
          conflicts = [ "shutdown.target" ];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.writeShellScript "netns-up" ''
              set -eu
              ns="$1"; p="/run/netns/$ns"
              if ! ${pkgs.util-linux}/bin/mountpoint -q "$p"; then
                ${pkgs.coreutils}/bin/rm -f "$p"
                ${ip} netns add "$ns"
              fi
              ${ip} -n "$ns" link set lo up
            ''} %i";
            ExecStop = "${pkgs.iproute2}/bin/ip netns delete %i";
          };
        };
      }
      {
        systemd.services = lib.mkMerge (
          lib.mapAttrsToList (
            n: ns:
            harvestedServices n ns
            // {
              "netns@${n}" = {
                overrideStrategy = "asDropin";
                wantedBy = [ "multi-user.target" ];
              };
              "netns-${n}-sysctl" = sysctlUnit n ns "global" (lib.filterAttrs (k: _: !isLinkKey k) (nsSysctl ns)) {
                before = [ (preTarget n) ];
                wantedBy = [ (preTarget n) ];
              };
              "netns-${n}-sysctl-links" = sysctlUnit n ns "links" (lib.filterAttrs (k: _: isLinkKey k) (nsSysctl ns)) {
                after = [ (preTarget n) ];
                before = [ (networkTarget n) ];
                wantedBy = [ (networkTarget n) ];
              };
            }
            // lib.mapAttrs' (
              v: veth:
              let
                peerNs = if veth.peer.namespace != null && enabled ? ${veth.peer.namespace} then veth.peer.namespace else null;
                peerIp = if peerNs == null then ip else "${ip} -n ${peerNs}";
              in
              lib.nameValuePair "netns-${n}-veth-${v}" {
                description = "veth ${v} (netns ${n}) <-> ${veth.peer.name}";
                bindsTo = [ (anchor n) ] ++ lib.optional (peerNs != null) (anchor peerNs);
                # Links appear after the firewall is loaded, before addresses.
                after = [ (anchor n) "netns-${n}-sysctl.service" ] ++ nsNft n
                  ++ lib.optionals (peerNs != null) ([ (anchor peerNs) ] ++ nsNft peerNs);
                before = [ (preTarget n) ] ++ (if peerNs == null then [ "network-pre.target" ] else [ (preTarget peerNs) ]);
                wantedBy = [ (preTarget n) ] ++ lib.optional (peerNs != null) (preTarget peerNs);
                unitConfig.DefaultDependencies = false;
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                };
                script = ''
                  ${ip} -n ${n} link del dev ${v} 2>/dev/null || true
                  ${peerIp} link del dev ${veth.peer.name} 2>/dev/null || true
                  ${ip} link add name ${v} netns ${n} type veth peer name ${veth.peer.name}${
                    lib.optionalString (peerNs != null) " netns ${peerNs}"
                  }
                '';
                preStop = "${ip} -n ${n} link del dev ${v} || true";
              }
            ) ns.veths
            // lib.listToAttrs (
              map (
                nic:
                let
                  dev = "sys-subsystem-net-devices-${utils.escapeSystemdPath nic}.device";
                in
                lib.nameValuePair (moveUnit n nic) {
                  description = "Move ${nic} into netns ${n}";
                  # Not bindsTo/requires: the root .device unit goes away as
                  # soon as the move succeeds.
                  wants = [ dev ];
                  bindsTo = [ (anchor n) ];
                  # Links appear after the firewall is loaded, before addresses.
                  after = [
                    dev
                    (anchor n)
                    "netns-${n}-sysctl.service"
                  ]
                  ++ nsNft n;
                  before = [ (preTarget n) ];
                  wantedBy = [ (preTarget n) ];
                  # A restart would bounce the NIC and drop its addresses.
                  restartIfChanged = false;
                  unitConfig.DefaultDependencies = false;
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    # PID 1's namespace is root: hand the NIC back even if a
                    # stray process keeps the namespace alive.
                    ExecStop = "-${ip} -n ${n} link set dev ${nic} netns 1";
                  };
                  script = ''
                    if ${ip} -n ${n} link show dev ${nic} >/dev/null 2>&1; then
                      exit 0
                    fi
                    ${ip} link set dev ${nic} netns ${n}
                  '';
                }
              ) ns.interfaces
            )
            // lib.optionalAttrs useNsncd {
              "netns-${n}-nsncd" = {
                description = "nsncd for netns ${n}";
                bindsTo = [ (anchor n) ];
                after = [ (anchor n) ];
                wantedBy = [ (onlineTarget n) ];
                before = [ (onlineTarget n) ];
                # take nscd's path, so the host
                # doesn't derive a second, conflicting one for this unit
                environment = removeAttrs config.systemd.services.nscd.environment [ "PATH" ];
                inherit (config.systemd.services.nscd) path;
                serviceConfig = {
                  inherit (config.systemd.services.nscd.serviceConfig) ExecStart User Group Environment;
                  Type = "notify";
                  Restart = "always";
                  NetworkNamespacePath = nsPath n;
                  RuntimeDirectory = "nscd-netns/${n}";
                  BindPaths = [ "/run/nscd-netns/${n}:/run/nscd" ];
                  BindReadOnlyPaths = [
                    "${pkgs.writeText "nsswitch-netns.conf" (
                      builtins.replaceStrings [ "hosts:" ] [ "hosts:     files myhostname dns\n#hosts:" ]
                        config.environment.etc."nsswitch.conf".text
                    )}:/etc/nsswitch.conf"
                  ]
                  ++ lib.optional (ns.nameservers != [ ]) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
                };
              };
            }
          ) enabled
        );
 
        # The namespace's copies of root's targets, in root's order:
        # pre -> network -> online, and up (multi-user.target) wanting it all.
        # A target is implicitly after the units it wants, so each one waits
        # for what upstream hangs off its root counterpart.
        systemd.targets = lib.mkMerge (
          lib.concatLists (
            lib.mapAttrsToList (n: ns: [
              (harvestedTargetUnits n ns)
              {
                "netns-${n}-pre" = {
                  description = "Before netns ${n} links are configured";
                  bindsTo = [ (anchor n) ];
                  after = [ (anchor n) ];
                };
                "netns-${n}-network" = {
                  description = "netns ${n} network";
                  # The namespace's links hang off pre.
                  wants = [ (preTarget n) ];
                  bindsTo = [ (anchor n) ];
                  after = [
                    (anchor n)
                    (preTarget n)
                  ];
                };
                "netns-${n}-online" = {
                  description = "netns ${n} is online";
                  wants = [ (networkTarget n) ];
                  bindsTo = [ (anchor n) ];
                  after = [
                    (anchor n)
                    (networkTarget n)
                  ];
                };
                "netns-${n}" = {
                  description = "netns ${n} is up";
                  wantedBy = [ "multi-user.target" ];
                  wants = [ (onlineTarget n) ];
                  bindsTo = [ (anchor n) ];
                  after = [ (anchor n) ];
                };
              }
            ]) enabled
          )
        );
 
        systemd.tmpfiles.rules = lib.mapAttrsToList (n: _: "d /run/nixos/netns/${n}/network 0755 root root -") enabled;
 
        environment.etc = lib.mkMerge (
          lib.mapAttrsToList (
            n: ns:
            lib.optionalAttrs (ns.nameservers != [ ]) {
              "netns/${n}/resolv.conf".text =
                lib.optionalString (ns.eval.config.networking.search != [ ]) "search ${lib.concatStringsSep " " ns.eval.config.networking.search}\n"
                + lib.concatMapStrings (s: "nameserver ${s}\n") ns.nameservers;
            }
          ) enabled
        );
      }
      (
        let
          moves = lib.concatLists (
            lib.mapAttrsToList (n: ns: map (nic: { inherit n nic; }) ns.interfaces) enabled
          );
          moved = map (m: m.nic) moves;
        in
        {
          # Root's dhcpcd mustn't grab a NIC in the window before it's moved.
          networking.dhcpcd.denyInterfaces = moved;
          assertions =
            map (nic: {
              assertion = lib.count (x: x == nic) moved == 1;
              message = "${nic} is moved into more than one namespace: ${
                lib.concatMapStringsSep ", " (m: m.n) (lib.filter (m: m.nic == nic) moves)
              }.";
            }) (lib.unique moved)
            ++ map (m: {
              assertion =
                !(enabled.${m.n}.veths ? ${m.nic})
                && !lib.any (v: v.peer.name == m.nic) (lib.attrValues enabled.${m.n}.veths);
              message = "networking.namespaces.${m.n}: ${m.nic} is both moved in (interfaces) and a veth name.";
            }) moves;
          # The kernel drops a link's addresses and routes when it moves.
          warnings = map (
            m:
            "networking.interfaces.${m.nic} has addresses, routes or DHCP on the host, but ${m.nic} is moved into netns ${m.n}. Configure them in networking.namespaces.${m.n}.config.networking.interfaces.${m.nic}."
          ) (
            lib.filter (
              m:
              let
                i = config.networking.interfaces.${m.nic} or null;
              in
              i != null
              && (
                i.ipv4.addresses != [ ]
                || i.ipv6.addresses != [ ]
                || i.ipv4.routes != [ ]
                || i.ipv6.routes != [ ]
                || i.useDHCP == true
              )
            ) moves
          );
        }
      )
      {
        # Host-level WireGuard with interfaceNamespace = <declared ns>: add
        # the ordering upstream lacks. (WireGuard declared inside `config`
        # is harvested instead and runs entirely in the namespace.)
        systemd.services = lib.mkMerge (
          lib.mapAttrsToList (
            i: w:
            let
              n = w.interfaceNamespace;
            in
            lib.optionalAttrs (n != null && enabled ? ${n}) {
              "wireguard-${i}" = {
                bindsTo = [ (anchor n) ];
                after = [ (anchor n) ] ++ lib.optional (enabled.${n}.harvested ? "nftables") "netns-${n}-nftables.service";
                before = [ (preTarget n) ];
                wantedBy = [ (preTarget n) ];
              };
            }
          ) config.networking.wireguard.interfaces
        );
      }
    ]
  );
}
 
