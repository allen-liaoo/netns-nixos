# How a namespace's units are named on the host, and how the nested
# evaluation's units are rebuilt there. Plain functions, not a module.
{ lib }:
rec {
  # The declared namespaces that are enabled.
  enabledNamespaces = namespaces: lib.filterAttrs (_: ns: builtins.seq ns.name ns.enable) namespaces;

  # Whether the host resolves names through nsncd, so each namespace gets its
  # own.
  useNsncd = config: config.services.nscd.enable && config.services.nscd.enableNsncd;

  # Namespace n's nsncd socket directory on the host. Every unit in the
  # namespace, harvested or attached, sees it as /run/nscd, so glibc asks the
  # namespace's nsncd rather than the host's, which resolves in the host's
  # namespace. tmpfiles creates it at boot, not nsncd's RuntimeDirectory=, so
  # it exists before nsncd starts and survives nsncd restarts: a bind mount
  # holds on to the directory it was given, and RuntimeDirectory= would
  # replace it on every restart. While nsncd isn't running, the directory has
  # no socket, and glibc resolves in-process, with the namespace's
  # resolv.conf: on NixOS only nscd can load NSS modules such as `resolve`.
  nscdDir = n: "/run/nscd-netns/${n}";

  nsPath = n: "/run/netns/${n}";
  # Every unit of a namespace is bound to this one.
  anchor = n: "netns@${n}.service";
  moveUnit = n: nic: "netns-${n}-move-${nic}";
  # Not netns-*: a pair isn't in one namespace, and netns-<x>-* would collide
  # with the units of a namespace named <x>.
  vethUnit = pair: "veth-${pair}";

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

  # sys-subsystem-net-devices-<if>.device is the device unit systemd creates
  # when udev reports interface <if>. 
  isNetDevice = u: lib.hasPrefix "sys-subsystem-net-devices-" u && lib.hasSuffix ".device" u;

  # dev-net-tun.device is /dev/net/tun, which upstream's tun/tap netdev units
  # wait for on a host (not in a container)
  isTunDevice = u: u == "dev-net-tun.device";

  # A harvested unit's dependency list (after, bindsTo, …), mapped to host
  # names. Device units are dropped: those of interfaces with a creator unit
  # are handled before (harvestedServices), the others would name a host
  # interface.
  mapDeps =
    n: ns: deps:
    map (mapUnit n ns) (lib.filter (u: !isNetDevice u && !isTunDevice u) deps);

  # A harvested unit's wantedBy, mapped to host names. Upstream's address
  # units are wanted by their interface's device, so that they run whenever
  # the interface appears; in a container, upstream has them wanted by
  # network.target instead. A device here is replaced by the namespace's
  # network target, the container behaviour, so those units still start and
  # the target waits for them. For a netdev unit wanted by its own device,
  # that's a target it's already wanted by.
  mapWantedBy =
    n: ns: deps:
    lib.unique (map (u: if isNetDevice u then networkTarget n else mapUnit n ns u) deps);

  # A namespace's pre-network units: the harvested services upstream orders
  # before network-pre.target, as host unit names (i.e. the firewall:
  # nftables, or firewall for iptables). Interfaces created in or moved into
  # the namespace come up after them, so they never exist without the rules.
  preNetworkUnits =
    n: ns:
    map (u: "netns-${n}-${u}.service") (
      lib.attrNames (lib.filterAttrs (_: svc: lib.elem "network-pre.target" svc.before) ns.harvested)
    );

  # What services and sockets attached to namespace n (networkNamespace) are
  # bound to, to enforce requireFirewall: the namespace's pre-network units
  # (i.e. the firewall), or nothing when requireFirewall is false.
  #
  # Callers put these in both bindsTo and after. With BindsTo= alone, systemd
  # would stop the attached unit when the firewall stops, but could still
  # start it while the firewall is starting or after it failed to start.
  # BindsTo= together with After= on the same unit means the firewall must be
  # active for the attached unit to be active, so it fails closed: no
  # firewall, no service.
  requiredFirewall = n: ns: lib.optionals ns.requireFirewall (preNetworkUnits n ns);

  asList = x: if builtins.isList x then x else lib.filter (w: w != "") (lib.splitString " " (toString x));

  # ------------------------------------------------------- rebuilding units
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

  # `nsncd`: whether the host uses nsncd (useNsncd), so the namespace has one.
  # `creators`: device unit -> creator unit, for the interfaces a unit of this
  # module puts in the namespace (namespace.nix).
  harvestedServices =
    nsncd: creators: n: ns:
    lib.mapAttrs' (
      u: svc:
      let
        # Device rule: a unit built on an interface with a creator unit
        # follows the creator unit instead of the device.
        hasCreator = d: creators ? ${d};
        followed = lib.unique (
          map (d: creators.${d}) (lib.filter hasCreator (lib.concatMap (o: svc.${o}) depOptions))
        );
        follow = lib.optionals (followed != [ ]) (followed ++ [ (preTarget n) ]);
        # A dependency list without the devices that have a creator unit.
        others = o: lib.filter (d: !hasCreator d) svc.${o};
        deps = o: mapDeps n ns (others o);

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
                ++ lib.optional nsncd "${nscdDir n}:/run/nscd"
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
        # Every dependency list, mapped; those below also get additions.
        // lib.genAttrs depOptions deps
        // (
          let
            # Moved NICs: the address unit is bound to the move unit, in place
            # of the NIC's device unit, which mapDeps drops.
            nic = lib.removePrefix "network-addresses-" u;
            moved = lib.optional (lib.elem nic ns.interfaces) "${moveUnit n nic}.service";
            # The harvested services it's bound to (a VLAN over br0 to
            # br0-netdev). Upstream binds to them without wanting them.
            boundHarvested = lib.filter (
              d: lib.hasSuffix ".service" d && ns.harvested ? ${lib.removeSuffix ".service" d}
            ) svc.bindsTo;
          in
          {
            after = lib.unique (deps "after" ++ [ (anchor n) ] ++ moved ++ follow);
            bindsTo = deps "bindsTo" ++ [ (anchor n) ] ++ moved;
            # Also starts again when the creator unit, or a harvested service
            # it's bound to, does.
            wantedBy = lib.unique (
              mapWantedBy n ns svc.wantedBy ++ followed ++ map (mapUnit n ns) boundHarvested
            );
            # Never starts the creator unit, nor a namespace that isn't
            # being brought up.
            requisite = deps "requisite" ++ follow;
            # Stops and restarts with the creator unit.
            partOf = deps "partOf" ++ followed;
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
        // lib.genAttrs depOptions (o: mapDeps n ns t.${o})
        // {
          after = mapDeps n ns t.after ++ [ (anchor n) ];
          bindsTo = mapDeps n ns t.bindsTo ++ [ (anchor n) ];
        }
      )
    ) ns.harvestedTargets;
}
