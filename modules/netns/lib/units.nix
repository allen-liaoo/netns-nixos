# How a namespace's units are named on the host, and how the nested
# evaluation's units are rebuilt there. Plain functions, not a module.
{ lib }:
let
  veths = import ./veths.nix { inherit lib; };
in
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

  # Interface name -> the name of the device unit systemd gives it when udev
  # reports it, as upstream's units name it.
  netDevice = utils: i: "sys-subsystem-net-devices-${utils.escapeSystemdPath i}.device";

  # Input: `utils` and the host's `config`, namespace `n` and its options
  # `ns`. Output: the creator units of the interfaces this module puts in n,
  # as { "<device unit>" = "<creator unit>.service"; }.
  interfaceCreators =
    utils: config: n: ns:
    let
      creator = i: u: lib.nameValuePair (netDevice utils i) "${u}.service";
    in
    lib.listToAttrs (
      # Veth ends in n.
      map (e: creator e.name (vethUnit e.pair)) (veths.endsIn config n)
      # Interfaces moved into n.
      ++ map (nic: creator nic (moveUnit n nic)) ns.interfaces
      # Host WireGuard with interfaceNamespace = n (wireguard.nix).
      ++ lib.mapAttrsToList (i: _: creator i "wireguard-${i}") (
        lib.filterAttrs (_: w: w.interfaceNamespace == n) config.networking.wireguard.interfaces
      )
      # WireGuard in n's config, when its unit is harvested (not with
      # networking.wireguard.useNetworkd). Upstream's deviceDependency
      # doesn't know WireGuard interfaces, so units on one name its device.
      ++ lib.pipe ns.eval.config.networking.wireguard.interfaces [
        lib.attrNames
        (lib.filter (i: ns.harvested ? "wireguard-${i}"))
        (map (i: creator i (lib.removeSuffix ".service" (mapUnit n ns "wireguard-${i}.service"))))
      ]
    );

  preTarget = n: "netns-${n}-pre.target";
  # Active while the namespace's pre-network units (i.e. the firewall) are.
  # Units that depend on the firewall name this target, not those units, so
  # their unit files don't change with the firewall backend.
  firewallTarget = n: "netns-${n}-firewall.target";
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

  # Input: namespace `n` and its options `ns`. Output: the names the
  # namespace's harvested units have in the nested evaluation, and the
  # names they get on the host, as { "<name>.<type>" = "netns-<n>-<name>.<type>"; }.
  renamedUnits =
    n: ns:
    let
      withPrefix = type: u: _: lib.nameValuePair "${u}.${type}" "netns-${n}-${u}.${type}";
    in
    lib.mapAttrs' (withPrefix "service") ns.harvested
    // lib.mapAttrs' (withPrefix "target") ns.harvestedTargets;

  # Unit names inside the nested evaluation -> names on the host.
  mapUnit = n: ns: u: (specialTargets n).${u} or (renamedUnits n ns).${u} or u;

  # Whether nested unit name `u` is a harvested service.
  isHarvestedService = ns: u: lib.hasSuffix ".service" u && ns.harvested ? ${lib.removeSuffix ".service" u};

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

  # Input: namespace `n`, its options `ns`, and a harvested unit's merged
  # definition `svc`. Output: its wantedBy, mapped to host names.
  #
  # Upstream has an address unit wanted by the interface it's built on: the
  # interface's device unit, or the netdev unit NixOS creates it with. In a
  # container, upstream has network.target want it as well (for a device,
  # instead). Here too, an entry that names the unit's interface also makes
  # the namespace's network target want the unit, so the target waits for it:
  #   - a device unit is replaced by the target (it would name a host
  #     interface);
  #   - a harvested service the unit is also bound to is kept, and the
  #     target added.
  # For a netdev unit wanted by its own device, that's a target it's
  # already wanted by.
  mapWantedBy =
    n: ns: svc:
    let
      isBuiltOn = u: isHarvestedService ns u && lib.elem u svc.bindsTo;
    in
    lib.unique (
      lib.concatMap (
        u:
        if isNetDevice u then
          [ (networkTarget n) ]
        else if isBuiltOn u then
          [
            (mapUnit n ns u)
            (networkTarget n)
          ]
        else
          [ (mapUnit n ns u) ]
      ) svc.wantedBy
    );

  # A namespace's pre-network units: the harvested services upstream orders
  # before network-pre.target, as host unit names (i.e. the firewall:
  # nftables, or firewall for iptables). Only the namespace's firewall target
  # names them.
  preNetworkUnits =
    n: ns:
    map (u: mapUnit n ns "${u}.service") (
      lib.attrNames (lib.filterAttrs (_: svc: lib.elem "network-pre.target" svc.before) ns.harvested)
    );

  # What services and sockets attached to namespace n (networkNamespace) are
  # bound to, to enforce requireFirewall: the namespace's firewall target, or
  # nothing when requireFirewall is false.
  #
  # Callers put these in both bindsTo and after. With BindsTo= alone, systemd
  # would stop the attached unit when the firewall stops, but could still
  # start it while the firewall is starting or after it failed to start.
  # BindsTo= together with After= on the same unit means the firewall must be
  # active for the attached unit to be active, so it fails closed: no
  # firewall, no service.
  requiredFirewall = n: ns: lib.optional ns.requireFirewall (firewallTarget n);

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

  # Input: a namespace (`ns`). Output: the harvested units that starting the
  # namespace starts, as { "<unit>.service" = true; "<unit>.target" = true; },
  # with names as in the nested evaluation.
  #
  # Every name that isn't harvested counts as started: the special targets
  # become the namespace's target chain, device units are interfaces that
  # exist once it's up, and other names are host units. A harvested unit
  # starts if it's installed in a started unit, or a started unit pulls it in.
  unitsFollowingNamespaceStart =
    ns:
    let
      # Every harvested service and target, by its name with suffix.
      units =
        lib.mapAttrs' (u: lib.nameValuePair "${u}.service") ns.harvested
        // lib.mapAttrs' (u: lib.nameValuePair "${u}.target") ns.harvestedTargets;
      isHarvested = x: units ? ${x};
      # The units a unit is installed in: starting one of them starts it.
      installedIn = v: v.wantedBy ++ v.requiredBy ++ v.upheldBy;
      # The units a unit starts when it starts.
      pulledIn = v: v.wants ++ v.requires ++ v.upholds ++ v.bindsTo;
      # Unit name -> the harvested units installed in it (installedIn,
      # reversed).
      installedInto = lib.pipe units [
        (lib.mapAttrsToList (u: v: map (x: { ${x} = u; }) (installedIn v)))
        lib.concatLists
        lib.zipAttrs
      ];
      # Started directly: installed in a unit that isn't harvested.
      first = lib.attrNames (lib.filterAttrs (_: v: lib.any (x: !isHarvested x) (installedIn v)) units);
      # The harvested units that harvested unit `u` starts in turn.
      startedBy = u: lib.filter isHarvested (pulledIn units.${u}) ++ installedInto.${u} or [ ];
      started = lib.genericClosure {
        startSet = map (key: { inherit key; }) first;
        operator = { key }: map (k: { key = k; }) (startedBy key);
      };
    in
    lib.genAttrs (map (x: x.key) started) (_: true);

  # `nsncd`: whether the host uses nsncd (useNsncd), so the namespace has one.
  # `creators`: device unit -> creator unit, for the interfaces a unit of this
  # module puts in the namespace (namespace.nix).
  harvestedServices =
    nsncd: creators: n: ns:
    let
      followsNamespaceStart = unitsFollowingNamespaceStart ns;
    in
    lib.mapAttrs' (
      u: svc:
      let
        # Device rule: a unit built on an interface with a creator unit
        # follows the creator unit instead of the interface's device unit.
        hasCreator = d: creators ? ${d};
        # The creator units of the interfaces this unit is built on: those
        # whose device unit appears in any of its dependency lists.
        followed = lib.pipe depOptions [
          (lib.concatMap (o: svc.${o}))
          (lib.filter hasCreator)
          (map (d: creators.${d}))
          lib.unique
        ];
        # What it's requisite on and ordered after: those creator units, and
        # the namespace's pre target, when it has any.
        follow = lib.optionals (followed != [ ]) (followed ++ [ (preTarget n) ]);
        # Dependency list `o` without the device units that have a creator
        # unit; the rule above replaces them.
        others = o: lib.filter (d: !hasCreator d) svc.${o};
        # Dependency list `o`, mapped to host names (mapDeps drops the other
        # device units).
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
      lib.nameValuePair (lib.removeSuffix ".service" (mapUnit n ns "${u}.service")) (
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
            # The harvested services it's bound to (a VLAN over br0 to
            # br0-netdev). Upstream binds to them without wanting them.
            boundHarvested = lib.filter (isHarvestedService ns) svc.bindsTo;
          in
          {
            after = lib.unique (deps "after" ++ [ (anchor n) ] ++ follow);
            bindsTo = deps "bindsTo" ++ [ (anchor n) ];
            # Upstream's install lists, mapped. A unit that starts with the
            # namespace is also started by its creator units and by the
            # harvested services it's bound to, since partOf/bindsTo already
            # stop it with them. A unit started on demand isn't: wantedBy
            # would start it on its own.
            wantedBy = lib.unique (
              mapWantedBy n ns svc
              ++ lib.optionals (followsNamespaceStart ? "${u}.service") (
                followed ++ map (mapUnit n ns) boundHarvested
              )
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
