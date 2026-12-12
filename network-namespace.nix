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
  modulesPath,
  ...
}:
let
  inherit (lib) mkOption types;
 
  cfg = config.networking.namespaces;
  enabled = lib.filterAttrs (_: ns: builtins.seq ns.name ns.enable) cfg;
 
  ip = "${pkgs.iproute2}/bin/ip";
  nsPath = n: "/run/netns/${n}";
  anchor = n: "netns@${n}.service";
  preTarget = n: "netns-${n}-pre.target";
  onlineTarget = n: "netns-${n}-online.target";
  useNsncd = config.services.nscd.enable && config.services.nscd.enableNsncd;
 
  # ------------------------------------------------------- nested evaluation
 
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
        {
          # Share the host's package set: no second nixpkgs evaluation, and
          # harvested units reference the same store paths as the host.
          nixpkgs.pkgs = pkgs;
          # The scripted backend then skips udev .device dependencies, which
          # never appear for links inside a namespace (udev only sees root).
          boot.isContainer = true;
          system.stateVersion = config.system.stateVersion;
          networking.hostName = lib.mkDefault config.networking.hostName;
          networking.useDHCP = lib.mkDefault false;
          networking.nftables.enable = lib.mkDefault true;
          # resolvconf would write the host's /etc/resolv.conf.
          networking.resolvconf.enable = lib.mkDefault false;
          # devconf_inherit_init_net=0: a new namespace copies root's IPv4
          # conf/{all,default}. Reset forwarding at mkDefault, so upstream
          # modules that need it (networking.nat: mkOverride 99) still win.
          boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = lib.mkDefault false;
          boot.kernel.sysctl."net.ipv4.conf.default.forwarding" = lib.mkDefault false;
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

  # Service name -> files that define it in the nested evaluation. Top-level
  # mkIf/mkMerge are already discharged in definitionsWithLocations, so the
  # definitions of disabled modules don't appear.
  serviceFiles =
    nested:
    lib.zipAttrs (
      map (d: lib.mapAttrs (_: _: d.file) d.value) nested.options.systemd.services.definitionsWithLocations
    );

  harvestedOf =
    ns:
    let
      files = serviceFiles ns.eval;
    in
    lib.filterAttrs (
      u: svc:
      svc.enable
      && (
        lib.any fromNetworkingModule (files.${u} or [ ])
        || lib.any (re: builtins.match re u != null) ns.extraHarvest
      )
    ) ns.eval.config.systemd.services;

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
    let
      base = lib.removeSuffix ".service" u;
    in
    if lib.hasSuffix ".service" u && ns.harvested ? ${base} then
      "netns-${n}-${u}"
    else
      {
        "network-pre.target" = preTarget n;
        "network.target" = onlineTarget n;
        "network-online.target" = onlineTarget n;
        "networking-scripted.target" = onlineTarget n;
        "multi-user.target" = onlineTarget n;
      }
      .${u} or u;
 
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
            // lib.optionalAttrs (runtimeDirs != [ ]) { RuntimeDirectory = map perNs runtimeDirs; }
            // lib.optionalAttrs (stateDirs != [ ]) { StateDirectory = map perNs stateDirs; };
        }
        // lib.genAttrs depOptions (o: map (mapUnit n ns) svc.${o})
        // {
          after = map (mapUnit n ns) svc.after ++ [ (anchor n) ];
          bindsTo = map (mapUnit n ns) svc.bindsTo ++ [ (anchor n) ];
        }
      )
    ) ns.harvested;
 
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
          readOnly = true;
          internal = true;
          default = evalNs name [ config.config ];
          description = "The nested evaluation (`config`, `options`, ...).";
        };
        harvested = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvestedOf config;
          description = "The nested evaluation's services that are redefined on the host.";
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
    wants = [ (onlineTarget n) ];
    after = [
      (anchor n)
      (onlineTarget n)
    ];
    serviceConfig = {
      NetworkNamespacePath = nsPath n;
      BindReadOnlyPaths = lib.optional (
        enabled.${n}.nameservers != [ ]
      ) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
      BindPaths = lib.optional useNsncd "/run/nscd-netns/${n}:/run/nscd";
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
          after = [ "systemd-sysctl.service" ];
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
                before = [ (onlineTarget n) ];
                wantedBy = [ (onlineTarget n) ];
              };
            }
            // lib.mapAttrs' (
              v: veth:
              let
                peerNs = if veth.peer.namespace != null && enabled ? ${veth.peer.namespace} then veth.peer.namespace else null;
                peerIp = if peerNs == null then ip else "${ip} -n ${peerNs}";
                nsNft = m: lib.optional (enabled.${m}.harvested ? "nftables") "netns-${m}-nftables.service";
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
 
        systemd.targets = lib.mkMerge (
          lib.mapAttrsToList (n: ns: {
            "netns-${n}-pre" = {
              description = "Before netns ${n} links are configured";
              bindsTo = [ (anchor n) ];
              after = [ (anchor n) ];
            };
            "netns-${n}-online" = {
              description = "netns ${n} is configured";
              wantedBy = [ "multi-user.target" ];
              wants = [ (preTarget n) ];
              bindsTo = [ (anchor n) ];
              after = [
                (anchor n)
                (preTarget n)
                "netns-${n}-sysctl-links.service"
              ]
              ++ map (u: "${u}.service") (lib.attrNames (harvestedServices n ns));
            };
          }) enabled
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
 
