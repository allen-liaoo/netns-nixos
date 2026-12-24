# Util per namespace
{ lib }:
{
  hostConfig,
  nsName,
}:
let
  veths = import ./veths.nix { inherit lib; };
  systemd = import ./systemd.nix { inherit lib; };
  namespaces = import ./namespaces.nix { inherit lib; };
  inherit (systemd)
    netDevice
    isNetDevice
    isTunDevice
    templateOf
    unitNameDirectives
    toleratesMissingUnits
    pulledInByOptions
    directiveUnits
    asList
    withAddedUnits
    ;
  inherit (namespaces)
    nscdDir
    nsPath
    anchor
    moveUnit
    vethUnit
    preTarget
    firewallTarget
    networkTarget
    upTarget
    specialTargets
    ;
  # The namespace's options (networking.namespaces.<nsName>).
  config = hostConfig.networking.namespaces.${nsName};
in
rec {
  # Input: `utils` (the NixOS module argument). Output: the creator units of
  # the interfaces this module puts in the namespace, as
  # { "<device unit>" = "<creator unit>.service"; }.
  interfaceCreators =
    utils:
    let
      creator = i: u: lib.nameValuePair (netDevice utils i) "${u}.service";
    in
    lib.listToAttrs (
      # Veth ends in the namespace.
      map (e: creator e.name (vethUnit e.pair)) (veths.endsIn hostConfig nsName)
      # Interfaces moved into the namespace.
      ++ map (nic: creator nic (moveUnit nsName nic)) config.interfaces
      # Host WireGuard with interfaceNamespace = the namespace (wireguard.nix).
      ++ lib.mapAttrsToList (i: _: creator i "wireguard-${i}") (
        lib.filterAttrs (_: w: w.interfaceNamespace == nsName) hostConfig.networking.wireguard.interfaces
      )
      # WireGuard in the namespace's config, when its unit is harvested (not
      # with networking.wireguard.useNetworkd). Upstream's deviceDependency
      # doesn't know WireGuard interfaces, so units on one name its device.
      ++ lib.pipe config.eval.config.networking.wireguard.interfaces [
        lib.attrNames
        (lib.filter (i: config.harvested ? "wireguard-${i}"))
        (map (i: creator i (lib.removeSuffix ".service" (mapUnit "wireguard-${i}.service"))))
      ]
    );

  # The namespace's harvested services and targets, by nested name with
  # suffix, with their merged definitions: { "<name>.<type>" = <definition>; }.
  # The options harvested and harvestedTargets are keyed without suffix, as
  # in systemd.services.
  harvestedUnits =
    lib.mapAttrs' (u: lib.nameValuePair "${u}.service") config.harvested
    // lib.mapAttrs' (u: lib.nameValuePair "${u}.target") config.harvestedTargets;

  # Every name the namespace's harvested units have in the nested evaluation
  # (their own names and their aliases, with suffix), each with the unit's
  # own name: { "<name or alias>.<type>" = "<name>.<type>"; }.
  harvestedNames =
    let
      # Harvested unit `name`'s names (its own and its aliases), each paired
      # with its own name.
      namesOf = name: unit: map (alias: lib.nameValuePair alias name) ([ name ] ++ unit.aliases);
    in
    lib.pipe harvestedUnits [
      (lib.mapAttrsToList namesOf)
      lib.concatLists
      lib.listToAttrs
    ];

  # Nested unit name `u`, with an alias of a harvested unit replaced by the
  # unit's own name.
  canonicalName = u: harvestedNames.${u} or u;

  # Whether nested unit name `u` is an instance of a harvested template (or
  # of an alias of one). systemd loads such an instance from the template,
  # so it's the namespace's, whether or not it's defined itself.
  isInstanceOfHarvested =
    u: templateOf u != null && harvestedNames ? ${templateOf u};

  # ------------------------------------------------------ what a name names

  # Whether nested unit name `u` is a name of the namespace's own units: a
  # harvested unit, an alias of one, or an instance of a harvested template.
  # These names get the netns-<n>- prefix on the host.
  isNamespaceUnitName =
    u: harvestedNames ? ${u} || isInstanceOfHarvested u;

  # Input: nested unit name `u`. Output: what `u` names, one of:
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
    u:
    if specialTargets nsName ? ${u} then
      "special"
    else if isNamespaceUnitName u then
      "harvested"
    else if isNetDevice u then
      "netDevice"
    else if isTunDevice u then
      "tunDevice"
    else if hostOnlyUnits ? ${u} then
      "hostOnly"
    else
      "host";

  # Nested unit name `u` -> its name on the host. Only the special targets and
  # the namespace's own units are renamed.
  mapUnit =
    u:
    (specialTargets nsName).${u}
      or (if isNamespaceUnitName u then "netns-${nsName}-${u}" else u);

  # For each harvested service whose scripts name a unit that has another
  # name on the host (one of the root targets the namespace has its own copy
  # of, or one of the namespace's own units), the names they use (nested
  # names, with suffix): { "<name>.service" = [ "<unit>" ... ]; }.
  #
  # A script reaches a unit by name at runtime (systemctl), and the host's
  # systemd knows the renamed unit only by its host name, so these names
  # can't work. Names that aren't renamed keep their host meaning, as in unit
  # files, so they're left alone. The scripts are the merged script options
  # and the Exec* settings, as text; names built at runtime can't be seen.
  scriptReferences =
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
      isRenamed = w: specialTargets nsName ? ${w} || isNamespaceUnitName w;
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
      ) config.harvested
    );

  # The harvested units that need a unit file of their own on the host, by
  # nested name with suffix, with their merged definitions. That's every
  # harvested unit except two kinds, which extend a unit the host has: those
  # that merge into the namespace's own targets (specialTargets), and
  # instances of a harvested template, which extend the renamed template.
  unitsNeedingOwnFile =
    lib.filterAttrs (
      u: _: !(specialTargets nsName ? ${u}) && !isInstanceOfHarvested u
    ) harvestedUnits;

  # Whether nested unit name `u` is a name of one of the namespace's own
  # services (isNamespaceUnitName). An alias names the unit it's an alias
  # of, so the type is read from the unit's own name.
  isHarvestedService =
    u:
    isNamespaceUnitName u && lib.hasSuffix ".service" (canonicalName u);

  # The units the host's config enables and the nested evaluation's doesn't,
  # as { "<name>.<type>" = true; }. Upstream's system doesn't have them, so a
  # harvested unit's reference to one means nothing upstream, while on the
  # host it would name the host's unit.
  hostOnlyUnits =
    let
      enabledNames = units: lib.attrNames (lib.filterAttrs (_: u: u.enable) units);
    in
    removeAttrs (lib.genAttrs (enabledNames hostConfig.systemd.units) (_: true)) (
      enabledNames config.eval.config.systemd.units
    );

  # Input: a harvested unit's merged definition `unit`, a directive through
  # which `unit` names other units, and a name `u` it names there. A directive
  # is a directive in unitNameDirectives (After, Requires, ...) or one of
  # pulledInByOptions (wantedBy, requiredBy, upheldBy). Output: the host
  # names that take `u`'s place in that directive, which could none, one, or two.
  mapEntry =
    unit: directive: u:
    let
      kind = kindOf u;
      # Whether `unit` is bound to `u` (BindsTo=), by any of `u`'s names, and
      # `u` is a harvested service: `unit` is built on what `u` creates.
      isBuiltOn =
        isHarvestedService u
        && lib.elem (canonicalName u) (
          map (canonicalName) (directiveUnits unit.unitConfig "BindsTo")
        );
    in
    # A device unit stands for a device the host's udev reports. udev never
    # reports the namespace's interfaces, so the name means a host interface
    # of the same name, or nothing; /dev/net/tun is a host device. A
    # dependency on either would let host device events start or stop the
    # namespace's units, so it's dropped. The interfaces the module provides
    # have creator units, which `unit` follows instead (harvestedServices).
    if kind == "tunDevice" || (kind == "netDevice" && directive != "wantedBy") then
      [ ]
    # A unit wanted by an interface's device configures that interface,
    # which is part of the namespace's networking. So the namespace's
    # network target wants it
    else if kind == "netDevice" then
      [ (networkTarget nsName) ]
    # The same holds for a unit wanted by a harvested service it's built on
    # (a VLAN by its bridge's netdev unit): the network target wants it too.
    else if directive == "wantedBy" && isBuiltOn then
      [
        (mapUnit u)
        (networkTarget nsName)
      ]
    # A name means the unit of that name in the namespace's own system,
    # which doesn't have this unit. This directive does nothing for a
    # missing unit, so dropping the name keeps its meaning. In the other
    # directives, it fails evaluation (missingRequired).
    else if kind == "hostOnly" && lib.elem directive toleratesMissingUnits then
      [ ]
    # A host unit that pulls `unit` in would start it, and with it the
    # namespace, since every harvested unit is bound to netns@<n>. Only the
    # namespace decides when it comes up, so the namespace's up target takes
    # the host unit's place. For a boot target (sysinit.target), that keeps
    # the meaning "start as the system comes up". A unit only the host has
    # is handled the same way, rather than dropped like a missing unit in a
    # directive: `unit` was meant to be started, so it still starts once the
    # namespace is up.
    else if (kind == "host" || kind == "hostOnly") && lib.elem directive pulledInByOptions then
      [ (upTarget nsName) ]
    else
      [ (mapUnit u) ];

  # A section of harvested unit `unit` (its unitConfig or serviceConfig),
  # with every directive that names units mapped (mapEntry). The section's
  # other settings are kept as they are.
  mapDirectives =
    unit: section:
    lib.mapAttrs (
      key: v:
      if lib.elem key unitNameDirectives then
        lib.concatMap (mapEntry unit key) (directiveUnits section key)
      else
        v
    ) section;

  # One of harvested unit `unit`'s pulledInByOptions (`option`), mapped
  # (mapEntry). Several host units can each become the namespace's up
  # target, so the result is deduplicated.
  mapPulledInBy =
    unit: option:
    lib.unique (lib.concatMap (mapEntry unit option) unit.${option});

  # The references to the units only the host has in directives that don't
  # tolerate a missing unit, as
  # [ { unit = "<name>.<type>"; directive = "Requires"; entry = "<unit>"; } ].
  missingRequired =
    let
      # The directives that don't tolerate a missing unit.
      checked = lib.subtractLists toleratesMissingUnits unitNameDirectives;
      # The units only the host has that harvested unit `unit` (merged
      # definition `v`) names in `directive`. Targets have no serviceConfig.
      hostOnlyIn =
        unit: v: directive:
        lib.pipe (directiveUnits v.unitConfig directive ++ directiveUnits (v.serviceConfig or { }) directive) [
          (lib.filter (u: kindOf u == "hostOnly"))
          (map (entry: { inherit unit directive entry; }))
        ];
    in
    lib.concatLists (
      lib.mapAttrsToList (unit: v: lib.concatMap (hostOnlyIn unit v) checked) harvestedUnits
    );

  # The units that pull a harvested unit in and are host units other than
  # targets, as
  # [ { unit = "<name>.<type>"; option = "wantedBy"; entry = "<unit>"; } ].
  # The namespace has no counterpart for "start with that host service", so
  # mapEntry starts such a unit with the namespace instead.
  pulledInByHostUnits =
    let
      # Whether nested unit name `u` is a host unit (kindOf) other than a
      # target. A target such as sysinit.target keeps its meaning under the
      # namespace's up target, so it isn't warned about.
      isHostNonTarget =
        u:
        let
          kind = kindOf u;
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
        harvestedUnits
      )
    );

  # A namespace's pre-network units: the harvested services upstream orders
  # before network-pre.target, as host unit names (i.e. the firewall:
  # nftables, or firewall for iptables). Only the namespace's firewall target
  # names them.
  preNetworkUnits =
    map (u: mapUnit "${u}.service") (
      lib.attrNames (
        lib.filterAttrs (
          _: svc: lib.elem "network-pre.target" (directiveUnits svc.unitConfig "Before")
        ) config.harvested
      )
    );

  # What services and sockets attached to the namespace (networkNamespace)
  # are bound to, to enforce requireFirewall: the namespace's firewall
  # target, or nothing when requireFirewall is false.
  #
  # Callers put these in both bindsTo and after. With BindsTo= alone, systemd
  # would stop the attached unit when the firewall stops, but could still
  # start it while the firewall is starting or after it failed to start.
  # BindsTo= together with After= on the same unit means the firewall must be
  # active for the attached unit to be active, so it fails closed: no
  # firewall, no service.
  requiredFirewall =
    lib.optional config.requireFirewall (firewallTarget nsName);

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

  # The harvested units that starting the namespace starts, as
  # { "<unit>.service" = true; "<unit>.target" = true; }, with names as in the
  # nested evaluation.
  #
  # Every name that isn't harvested counts as started: the special targets
  # become the namespace's target chain, device units are interfaces that
  # exist once it's up, and other names are host units. /dev/net/tun is the
  # exception: it's dropped from every list (isTunDevice), so it starts
  # nothing. A harvested unit starts if a started unit pulls it in, through
  # either side's options.
  unitsFollowingNsStart =
    let
      units = harvestedUnits;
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
        v:
        map (canonicalName) (lib.filter (u: !isTunDevice u) (v.wantedBy ++ v.requiredBy ++ v.upheldBy));
      # The units that unit `v` pulls in through its own directives.
      pullsIn =
        v:
        map (canonicalName) (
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

  # `nsncd`: whether the host uses nsncd (useNsncd), so the namespace has one.
  # `creators`: device unit -> creator unit, for the interfaces a unit of this
  # module puts in the namespace (interfaceCreators).
  harvestedServices =
    nsncd: creators:
    let
      followsNsStart = unitsFollowingNsStart;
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
        follow = lib.optionals (followed != [ ]) (followed ++ [ (preTarget nsName) ]);

        sc = svc.serviceConfig;
        runtimeDirs = asList (sc.RuntimeDirectory or [ ]);
        stateDirs = asList (sc.StateDirectory or [ ]);
        perNs = d: "nixos-netns/${nsName}/${d}";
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
      lib.nameValuePair (lib.removeSuffix ".service" (mapUnit "${u}.service")) (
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
          aliases = map (mapUnit) svc.aliases;
          unitConfig =
            let
              copied = mapDirectives svc svc.unitConfig;
              withAdded = withAddedUnits copied;
            in
            copied
            // {
              After = withAdded "After" ([ (anchor nsName) ] ++ follow);
              BindsTo = withAdded "BindsTo" [ (anchor nsName) ];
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
            mapDirectives svc (
              removeAttrs sc [
                "RuntimeDirectory"
                "StateDirectory"
                "BindPaths"
                "BindReadOnlyPaths"
              ]
            )
            // {
              NetworkNamespacePath = nsPath nsName;
              # Upstream scripts keep their literal /run and /var/lib paths;
              # each namespace gets its own copy behind a bind mount.
              BindPaths =
                asList (sc.BindPaths or [ ])
                ++ [ "/run/nixos/netns/${nsName}/network:/run/nixos/network" ]
                ++ lib.optional nsncd "${nscdDir nsName}:/run/nscd"
                ++ map (d: "/run/${perNs d}:/run/${d}") runtimeDirs
                ++ map (d: "/var/lib/${perNs d}:/var/lib/${d}") stateDirs;
              BindReadOnlyPaths =
                asList (sc.BindReadOnlyPaths or [ ])
                ++ lib.optional (config.nameservers != [ ]) "/etc/netns/${nsName}/resolv.conf:/etc/resolv.conf";
            }
            // lib.optionalAttrs (sc ? PIDFile) { PIDFile = redirectRun sc.PIDFile; }
            // lib.optionalAttrs (runtimeDirs != [ ]) { RuntimeDirectory = map perNs runtimeDirs; }
            // lib.optionalAttrs (stateDirs != [ ]) { StateDirectory = map perNs stateDirs; };
        }
        // (
          let
            # The harvested services it's bound to (a VLAN over br0 to
            # br0-netdev). Upstream binds to them without wanting them.
            boundHarvested = lib.filter (isHarvestedService) (directiveUnits svc.unitConfig "BindsTo");
          in
          {
            # Upstream's pulledInByOptions, mapped. A unit that starts with the
            # namespace is also started by its creator units and by the
            # harvested services it's bound to, since partOf/bindsTo already
            # stop it with them. A unit started on demand isn't: wantedBy
            # would start it on its own.
            wantedBy = lib.unique (
              mapPulledInBy svc "wantedBy"
              ++ lib.optionals (followsNsStart ? "${u}.service") (
                followed ++ map (mapUnit) boundHarvested
              )
            );
            requiredBy = mapPulledInBy svc "requiredBy";
            upheldBy = mapPulledInBy svc "upheldBy";
          }
        )
      )
    ) config.harvested;

  # A harvested target, rebuilt on the host like a harvested service. One
  # that maps to a special target (network.target) merges into the
  # namespace's copy of it, whose own description wins.
  harvestedTargetUnits =
    lib.mapAttrs' (
      u: t:
      lib.nameValuePair (lib.removeSuffix ".target" (mapUnit "${u}.target")) (
        {
          unitConfig =
            let
              copied = mapDirectives t t.unitConfig;
            in
            copied
            // {
              After = withAddedUnits copied "After" [ (anchor nsName) ];
              BindsTo = withAddedUnits copied "BindsTo" [ (anchor nsName) ];
            }
            // lib.optionalAttrs (t.unitConfig ? Description) {
              Description = lib.mkDefault t.unitConfig.Description;
            };
          aliases = map (mapUnit) t.aliases;
          inherit (t) overrideStrategy;
        }
        // lib.genAttrs pulledInByOptions (mapPulledInBy t)
      )
    ) config.harvestedTargets;
}
