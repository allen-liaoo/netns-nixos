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

  # Input: a namespace's options `ns`. Output: its harvested services and
  # targets, by nested name with suffix, with their merged definitions:
  # { "<name>.<type>" = <definition>; }. ns.harvested and
  # ns.harvestedTargets are keyed without suffix, as in systemd.services.
  harvestedUnits =
    ns:
    lib.mapAttrs' (u: lib.nameValuePair "${u}.service") ns.harvested
    // lib.mapAttrs' (u: lib.nameValuePair "${u}.target") ns.harvestedTargets;

  # Input: a namespace's options `ns`. Output: every name its harvested units
  # have in the nested evaluation (their own names and their aliases, with
  # suffix), each with the unit's own name:
  # { "<name or alias>.<type>" = "<name>.<type>"; }.
  harvestedNames =
    ns:
    let
      # Harvested unit `name`'s names (its own and its aliases), each paired
      # with its own name.
      namesOf = name: unit: map (alias: lib.nameValuePair alias name) ([ name ] ++ unit.aliases);
    in
    lib.pipe (harvestedUnits ns) [
      (lib.mapAttrsToList namesOf)
      lib.concatLists
      lib.listToAttrs
    ];

  # Nested unit name `u`, with an alias of a harvested unit replaced by the
  # unit's own name.
  canonicalName = ns: u: (harvestedNames ns).${u} or u;

  # The template unit name `u` is an instance of ("foo@bar.service" ->
  # "foo@.service"), or null.
  templateOf =
    u:
    let
      m = builtins.match "([^@]+@).+\\.([^.]+)" u;
    in
    if m == null then null else "${builtins.elemAt m 0}.${builtins.elemAt m 1}";

  # Whether nested unit name `u` is an instance of a harvested template (or
  # of an alias of one). systemd loads such an instance from the template,
  # so it's the namespace's, whether or not it's defined itself.
  isInstanceOfHarvested = ns: u: templateOf u != null && harvestedNames ns ? ${templateOf u};

  # ------------------------------------------------------ what a name names

  # Whether nested unit name `u` is a name of the namespace's own units: a
  # harvested unit, an alias of one, or an instance of a harvested template.
  # These names get the netns-<n>- prefix on the host.
  isNamespaceUnitName = ns: u: harvestedNames ns ? ${u} || isInstanceOfHarvested ns u;

  # sys-subsystem-net-devices-<if>.device is the device unit systemd creates
  # when udev reports interface <if>.
  isNetDevice = u: lib.hasPrefix "sys-subsystem-net-devices-" u && lib.hasSuffix ".device" u;

  # dev-net-tun.device is the device unit of /dev/net/tun, the host device
  # that tun/tap interfaces are created through.
  isTunDevice = u: u == "dev-net-tun.device";

  # Input: the units only the host has (`hostOnly`, see hostOnlyUnits),
  # namespace `n`, its options `ns`, and nested unit name `u`. Output: what
  # `u` names, one of:
  #   "special"   one of root's targets that the namespace has its own copy
  #               of (specialTargets);
  #   "harvested" one of the namespace's own units (isNamespaceUnitName);
  #   "netDevice" an interface's device unit (isNetDevice);
  #   "tunDevice" /dev/net/tun (isTunDevice);
  #   "hostOnly"  a unit only the host has;
  #   "host"      any other unit, which keeps its host meaning.
  # "hostOnly" is tested after the names the namespace renames, because a
  # renamed name never means the host's unit.
  kindOf =
    hostOnly: n: ns: u:
    if specialTargets n ? ${u} then
      "special"
    else if isNamespaceUnitName ns u then
      "harvested"
    else if isNetDevice u then
      "netDevice"
    else if isTunDevice u then
      "tunDevice"
    else if hostOnly ? ${u} then
      "hostOnly"
    else
      "host";

  # Nested unit name `u` -> its name on the host. Only the special targets
  # and the namespace's own units are renamed.
  mapUnit =
    n: ns: u:
    (specialTargets n).${u} or (if isNamespaceUnitName ns u then "netns-${n}-${u}" else u);

  # Input: namespace `n` and its options `ns`. Output: for each harvested
  # service whose scripts name a unit that has another name on the host (one
  # of the root targets the namespace has its own copy of, or one of the
  # namespace's own units), the names they use (nested names, with suffix):
  # { "<name>.service" = [ "<unit>" ... ]; }.
  #
  # A script reaches a unit by name at runtime (systemctl), and the host's
  # systemd knows the renamed unit only by its host name, so these names
  # can't work. Names that aren't renamed keep their host meaning, as in unit
  # files, so they're left alone. The scripts are the merged script options
  # and the Exec* settings, as text; names built at runtime can't be seen.
  scriptReferences =
    n: ns:
    let
      scriptOptions = [
        "script"
        "preStart"
        "postStart"
        "reload"
        "preStop"
        "postStop"
      ];
      textsOf =
        svc:
        map (o: svc.${o} or "") scriptOptions
        ++ lib.pipe svc.serviceConfig [
          (lib.filterAttrs (key: _: lib.hasPrefix "Exec" key))
          lib.attrValues
          (lib.concatMap lib.toList)
          (lib.filter builtins.isString)
        ];
      # The words of a text that could be unit names: runs of the characters
      # unit names are made of.
      wordsOf = text: lib.filter builtins.isString (builtins.split "[^A-Za-z0-9:_.@\\-]+" text);
      # Whether word `w` names a unit that has another name on the host.
      isRenamed = w: specialTargets n ? ${w} || isNamespaceUnitName ns w;
    in
    lib.filterAttrs (_: refs: refs != [ ]) (
      lib.mapAttrs' (
        u: svc:
        lib.nameValuePair "${u}.service" (
          lib.pipe (textsOf svc) [
            (lib.concatMap wordsOf)
            (lib.filter isRenamed)
            lib.unique
          ]
        )
      ) ns.harvested
    );

  # Input: namespace `n` and its options `ns`. Output: the harvested units
  # that need a unit file of their own on the host, by nested name with
  # suffix, with their merged definitions. That's every harvested unit
  # except two kinds, which extend a unit the host has: those that merge into
  # the namespace's own targets (specialTargets), and instances of a
  # harvested template, which extend the renamed template.
  unitsNeedingOwnFile =
    n: ns:
    lib.filterAttrs (u: _: !(specialTargets n ? ${u}) && !isInstanceOfHarvested ns u) (
      harvestedUnits ns
    );

  # Whether nested unit name `u` is a name of one of the namespace's own
  # services (isNamespaceUnitName). An alias names the unit it's an alias
  # of, so the type is read from the unit's own name.
  isHarvestedService =
    ns: u: isNamespaceUnitName ns u && lib.hasSuffix ".service" (canonicalName ns u);

  # The directives whose value names units (systemd.unit(5),
  # systemd.service(5), systemd.resource-control(5)). NixOS writes its
  # dependency options (after, wants, ...) into these unitConfig keys, so the
  # merged keys hold every unit a directive names, however it was set.
  # Sockets, timers and paths aren't harvested; if they ever are, add their
  # Service= and Unit=.
  unitNameDirectives = [
    "Requires"
    "Wants"
    "Upholds"
    "After"
    "Before"
    "BindsTo"
    "PartOf"
    "Conflicts"
    "Requisite"
    "OnFailure"
    "OnSuccess"
    "PropagatesReloadTo"
    "ReloadPropagatedFrom"
    "PropagatesStopTo"
    "StopPropagatedFrom"
    "JoinsNamespaceOf"
    "Sockets"
    "Slice"
  ];

  # Input: a unit section (unitConfig or serviceConfig) and a directive name.
  # Output: the unit names the directive holds, as a list.
  directiveUnits = section: key: lib.concatMap asList (lib.toList (section.${key} or [ ]));

  # The directives in unitNameDirectives that do nothing for a unit that
  # doesn't exist: Wants= says so (systemd.unit(5)), Upholds= is a lasting
  # Wants=, and the others only relate to the named unit if it runs. The rest
  # (Requires=, Requisite= and BindsTo= fail; systemd doesn't document
  # Sockets= and Slice=) can't drop a missing unit without changing meaning.
  toleratesMissingUnits = [
    "Wants"
    "Upholds"
    "After"
    "Before"
    "PartOf"
    "Conflicts"
    "OnFailure"
    "OnSuccess"
    "PropagatesReloadTo"
    "ReloadPropagatedFrom"
    "PropagatesStopTo"
    "StopPropagatedFrom"
    "JoinsNamespaceOf"
  ];

  # Input: the host's config and a namespace's options `ns`. Output: the
  # units the host's config enables and the nested evaluation's doesn't, as
  # { "<name>.<type>" = true; }. Upstream's system doesn't have them, so a
  # harvested unit's reference to one means nothing upstream, while on the
  # host it would name the host's unit.
  hostOnlyUnits =
    hostConfig: ns:
    let
      enabledNames = units: lib.attrNames (lib.filterAttrs (_: u: u.enable) units);
    in
    removeAttrs (lib.genAttrs (enabledNames hostConfig.systemd.units) (_: true)) (
      enabledNames ns.eval.config.systemd.units
    );

  # The options that name the units that pull a unit in: each listed unit
  # wants, requires or upholds it. NixOS turns them into symlinks
  # (<unit>.wants/, ...), not unitConfig keys.
  pulledInByOptions = [
    "wantedBy"
    "requiredBy"
    "upheldBy"
  ];

  # Input: the units only the host has (`hostOnly`), namespace `n`, its
  # options `ns`, a harvested unit's merged definition `unit`, a relation
  # through which `unit` names other units, and a name `u` it names there. A
  # relation is a directive in unitNameDirectives (After, Requires, ...) or
  # one of pulledInByOptions (wantedBy, requiredBy, upheldBy). Output: the
  # host names that take `u`'s place in that relation: none, one or two.
  mapEntry =
    hostOnly: n: ns: unit: relation: u:
    let
      kind = kindOf hostOnly n ns u;
      # Whether `unit` is bound to `u` (BindsTo=), by any of `u`'s names, and
      # `u` is a harvested service: `unit` is built on what `u` creates.
      isBuiltOn =
        isHarvestedService ns u
        && lib.elem (canonicalName ns u) (map (canonicalName ns) (directiveUnits unit.unitConfig "BindsTo"));
    in
    # A device unit stands for a device the host's udev reports. udev never
    # reports the namespace's interfaces, so the name means a host interface
    # of the same name, or nothing; /dev/net/tun is a host device. A
    # dependency on either would let host device events start or stop the
    # namespace's units, so it's dropped. The interfaces the module provides
    # have creator units, which `unit` follows instead (harvestedServices).
    if kind == "tunDevice" || (kind == "netDevice" && relation != "wantedBy") then
      [ ]
    # A unit wanted by an interface's device configures that interface,
    # which is part of the namespace's networking. So the namespace's
    # network target wants it
    else if kind == "netDevice" then
      [ (networkTarget n) ]
    # The same holds for a unit wanted by a harvested service it's built on
    # (a VLAN by its bridge's netdev unit): the network target wants it too.
    else if relation == "wantedBy" && isBuiltOn then
      [
        (mapUnit n ns u)
        (networkTarget n)
      ]
    # A name means the unit of that name in the namespace's own system,
    # which doesn't have this unit. This relation does nothing for a
    # missing unit, so dropping the name keeps its meaning. In the other
    # directives, it fails evaluation (missingRequired).
    else if kind == "hostOnly" && lib.elem relation toleratesMissingUnits then
      [ ]
    # A host unit that pulls `unit` in would start it, and with it the
    # namespace, since every harvested unit is bound to netns@<n>. Only the
    # namespace decides when it comes up, so the namespace's up target takes
    # the host unit's place. For a boot target (sysinit.target), that keeps
    # the meaning "start as the system comes up". A unit only the host has
    # is handled the same way, rather than dropped like a missing unit in a
    # directive: `unit` was meant to be started, so it still starts once the
    # namespace is up.
    else if (kind == "host" || kind == "hostOnly") && lib.elem relation pulledInByOptions then
      [ (upTarget n) ]
    else
      [ (mapUnit n ns u) ];

  # A section of harvested unit `unit` (its unitConfig or serviceConfig),
  # with every directive that names units mapped (mapEntry). The section's
  # other settings are kept as they are.
  mapDirectives =
    hostOnly: n: ns: unit: section:
    lib.mapAttrs (
      key: v:
      if lib.elem key unitNameDirectives then
        lib.concatMap (mapEntry hostOnly n ns unit key) (directiveUnits section key)
      else
        v
    ) section;

  # One of harvested unit `unit`'s pulledInByOptions (`option`), mapped
  # (mapEntry). Several host units can each become the namespace's up
  # target, so the result is deduplicated.
  mapPulledInBy =
    hostOnly: n: ns: unit: option:
    lib.unique (lib.concatMap (mapEntry hostOnly n ns unit option) unit.${option});

  # Input: the units only the host has (`hostOnly`), namespace `n` and its
  # options `ns`. Output: the references to them in directives that don't
  # tolerate a missing unit, as
  # [ { unit = "<name>.<type>"; directive = "Requires"; entry = "<unit>"; } ].
  missingRequired =
    hostOnly: n: ns:
    let
      # The directives that don't tolerate a missing unit.
      checked = lib.subtractLists toleratesMissingUnits unitNameDirectives;
      # The units only the host has that harvested unit `unit` (merged
      # definition `v`) names in `directive`. Targets have no serviceConfig.
      hostOnlyIn =
        unit: v: directive:
        lib.pipe (directiveUnits v.unitConfig directive ++ directiveUnits (v.serviceConfig or { }) directive) [
          (lib.filter (u: kindOf hostOnly n ns u == "hostOnly"))
          (map (entry: { inherit unit directive entry; }))
        ];
    in
    lib.concatLists (
      lib.mapAttrsToList (unit: v: lib.concatMap (hostOnlyIn unit v) checked) (harvestedUnits ns)
    );

  # Directive `key` of a mapped section (mapDirectives), with this module's
  # own units `added`.
  withAddedUnits = section: key: added: lib.unique ((section.${key} or [ ]) ++ added);

  # Input: the units only the host has (`hostOnly`), namespace `n` and its
  # options `ns`. Output: the units that pull a harvested unit in and are
  # host units other than targets, as
  # [ { unit = "<name>.<type>"; option = "wantedBy"; entry = "<unit>"; } ].
  # The namespace has no counterpart for "start with that host service", so
  # mapEntry starts such a unit with the namespace instead.
  pulledInByHostUnits =
    hostOnly: n: ns:
    let
      # Whether nested unit name `u` is a host unit (kindOf) other than a
      # target. A target such as sysinit.target keeps its meaning under the
      # namespace's up target, so it isn't warned about.
      isHostNonTarget =
        u:
        let
          kind = kindOf hostOnly n ns u;
        in
        (kind == "host" || kind == "hostOnly") && !lib.hasSuffix ".target" u;
      # The host units other than targets that harvested unit `unit` (merged
      # definition `v`) names in `option`.
      hostUnitsIn =
        unit: v: option:
        lib.pipe v.${option} [
          (lib.filter isHostNonTarget)
          (map (entry: { inherit unit option entry; }))
        ];
    in
    lib.concatLists (
      lib.mapAttrsToList (unit: v: lib.concatMap (hostUnitsIn unit v) pulledInByOptions) (
        harvestedUnits ns
      )
    );

  # A namespace's pre-network units: the harvested services upstream orders
  # before network-pre.target, as host unit names (i.e. the firewall:
  # nftables, or firewall for iptables). Only the namespace's firewall target
  # names them.
  preNetworkUnits =
    n: ns:
    map (u: mapUnit n ns "${u}.service") (
      lib.attrNames (
        lib.filterAttrs (
          _: svc: lib.elem "network-pre.target" (directiveUnits svc.unitConfig "Before")
        ) ns.harvested
      )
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
  # (unitConfig, serviceConfig, environment, the X-* flags, pulledInByOptions),
  # in the form systemd reads:
  #   - unitConfig and serviceConfig are copied with the directives that name
  #     units mapped (mapDirectives). The high-level dependency options,
  #     description and documentation aren't passed: NixOS already wrote them
  #     into unitConfig. This module's own dependencies (on netns@<n>, on
  #     creator units) are added to the copied directives.
  #   - environment.PATH was derived from `path`; it is kept with mkForce,
  #     because the host would derive another one from its default path.
  # `script`, `preStop`, ... are not passed: the copied serviceConfig.Exec*
  # already points at the scripts the nested evaluation built.
  # If upstream starts deriving another field from an option that is passed,
  # evaluation fails with a conflict instead of silently producing a wrong
  # unit.

  # Input: a namespace (`ns`). Output: the harvested units that starting the
  # namespace starts, as { "<unit>.service" = true; "<unit>.target" = true; },
  # with names as in the nested evaluation.
  #
  # Every name that isn't harvested counts as started: the special targets
  # become the namespace's target chain, device units are interfaces that
  # exist once it's up, and other names are host units. /dev/net/tun is the
  # exception: it's dropped from every list (isTunDevice), so it starts
  # nothing. A harvested unit starts if a started unit pulls it in, through
  # either side's options.
  unitsFollowingNamespaceStart =
    ns:
    let
      units = harvestedUnits ns;
      # A harvested unit's merged definition, by nested name. An instance
      # that isn't defined itself is loaded from its template, so it has
      # the template's definition.
      unitOf = x: units.${x} or (if templateOf x != null then units.${templateOf x} or null else null);
      isHarvested = x: unitOf x != null;
      # The units that pull unit `v` in (its pulledInByOptions): starting
      # one of them starts it. Aliases are replaced by the units' own names,
      # as in pullsIn. /dev/net/tun is left out: it's dropped from every list
      # on the host, so it never starts the unit there.
      pulledInBy =
        v: map (canonicalName ns) (lib.filter (u: !isTunDevice u) (v.wantedBy ++ v.requiredBy ++ v.upheldBy));
      # The units that unit `v` pulls in through its own directives.
      pullsIn =
        v:
        map (canonicalName ns) (
          lib.concatMap (directiveUnits v.unitConfig) [
            "Wants"
            "Requires"
            "Upholds"
            "BindsTo"
          ]
        );
      # Unit name -> the harvested units whose pulledInBy names it.
      reversePulledInBy = lib.pipe units [
        (lib.mapAttrsToList (u: v: map (x: { ${x} = u; }) (pulledInBy v)))
        lib.concatLists
        lib.zipAttrs
      ];
      # Started directly: pulled in by a unit that isn't harvested.
      first = lib.attrNames (lib.filterAttrs (_: v: lib.any (x: !isHarvested x) (pulledInBy v)) units);
      # The harvested units that harvested unit `u` starts in turn.
      startedBy = u: lib.filter isHarvested (pullsIn (unitOf u)) ++ reversePulledInBy.${u} or [ ];
      started = lib.genericClosure {
        startSet = map (key: { inherit key; }) first;
        operator = { key }: map (k: { key = k; }) (startedBy key);
      };
    in
    lib.genAttrs (map (x: x.key) started) (_: true);

  # `hostOnly`: the units only the host has (hostOnlyUnits).
  # `nsncd`: whether the host uses nsncd (useNsncd), so the namespace has one.
  # `creators`: device unit -> creator unit, for the interfaces a unit of this
  # module puts in the namespace (namespace.nix).
  harvestedServices =
    hostOnly: nsncd: creators: n: ns:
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
        # whose device unit appears in any of its directives that name
        # units, or its pulledInByOptions.
        followed = lib.pipe unitNameDirectives [
          (lib.concatMap (directiveUnits svc.unitConfig))
          (names: names ++ lib.concatMap (o: svc.${o}) pulledInByOptions)
          (lib.filter hasCreator)
          (map (d: creators.${d}))
          lib.unique
        ];
        # What it's requisite on and ordered after: those creator units, and
        # the namespace's pre target, when it has any.
        follow = lib.optionals (followed != [ ]) (followed ++ [ (preTarget n) ]);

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
            restartIfChanged
            reloadIfChanged
            stopIfChanged
            notSocketActivated
            # NixOS decides from it between a unit file and a drop-in.
            # Copied, the host makes the decision the nested evaluation
            # made, between renamed names: an instance's drop-in extends
            # the renamed template.
            overrideStrategy
            ;
          # Names of the namespace's unit, so they get its prefix too.
          aliases = map (mapUnit n ns) svc.aliases;
          unitConfig =
            let
              copied = mapDirectives hostOnly n ns svc svc.unitConfig;
              withAdded = withAddedUnits copied;
            in
            copied
            // {
              After = withAdded "After" ([ (anchor n) ] ++ follow);
              BindsTo = withAdded "BindsTo" [ (anchor n) ];
              # Never starts the creator unit, nor a namespace that isn't
              # being brought up.
              Requisite = withAdded "Requisite" follow;
              # Stops and restarts with the creator unit.
              PartOf = withAdded "PartOf" followed;
            };
          environment =
            removeAttrs svc.environment [ "PATH" ]
            // lib.optionalAttrs (svc.environment ? PATH) { PATH = lib.mkForce svc.environment.PATH; };
          serviceConfig =
            mapDirectives hostOnly n ns svc (
              removeAttrs sc [
                "RuntimeDirectory"
                "StateDirectory"
                "BindPaths"
                "BindReadOnlyPaths"
              ]
            )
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
        // (
          let
            # The harvested services it's bound to (a VLAN over br0 to
            # br0-netdev). Upstream binds to them without wanting them.
            boundHarvested = lib.filter (isHarvestedService ns) (directiveUnits svc.unitConfig "BindsTo");
          in
          {
            # Upstream's pulledInByOptions, mapped. A unit that starts with the
            # namespace is also started by its creator units and by the
            # harvested services it's bound to, since partOf/bindsTo already
            # stop it with them. A unit started on demand isn't: wantedBy
            # would start it on its own.
            wantedBy = lib.unique (
              mapPulledInBy hostOnly n ns svc "wantedBy"
              ++ lib.optionals (followsNamespaceStart ? "${u}.service") (
                followed ++ map (mapUnit n ns) boundHarvested
              )
            );
            requiredBy = mapPulledInBy hostOnly n ns svc "requiredBy";
            upheldBy = mapPulledInBy hostOnly n ns svc "upheldBy";
          }
        )
      )
    ) ns.harvested;

  # A harvested target, rebuilt on the host like a harvested service. One
  # that maps to a special target (network.target) merges into the
  # namespace's copy of it, whose own description wins.
  harvestedTargetUnits =
    hostOnly: n: ns:
    lib.mapAttrs' (
      u: t:
      lib.nameValuePair (lib.removeSuffix ".target" (mapUnit n ns "${u}.target")) (
        {
          unitConfig =
            let
              copied = mapDirectives hostOnly n ns t t.unitConfig;
            in
            copied
            // {
              After = withAddedUnits copied "After" [ (anchor n) ];
              BindsTo = withAddedUnits copied "BindsTo" [ (anchor n) ];
            }
            // lib.optionalAttrs (t.unitConfig ? Description) {
              Description = lib.mkDefault t.unitConfig.Description;
            };
          aliases = map (mapUnit n ns) t.aliases;
          inherit (t) overrideStrategy;
        }
        // lib.genAttrs pulledInByOptions (mapPulledInBy hostOnly n ns t)
      )
    ) ns.harvestedTargets;
}
