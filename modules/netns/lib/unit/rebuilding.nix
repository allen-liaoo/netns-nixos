# One namespace's harvested units, rebuilt on the host.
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
#
# Opened for one namespace, like every file in lib/unit (see default.nix).
{ lib }:
{
  hostConfig,
  nsName,
}:
let
  systemd = import ../systemd.nix { inherit lib; };
  namespaces = import ../namespaces.nix { inherit lib; };
  names = import ./names.nix { inherit lib; } { inherit hostConfig nsName; };
  directives = import ./directives.nix { inherit lib; } { inherit hostConfig nsName; };
  inherit (systemd)
    isTunDevice
    templateOf
    unitNameDirectives
    pulledInByOptions
    directiveUnits
    asList
    withAddedUnits
    ;
  inherit (namespaces)
    nscdDir
    nsPath
    anchor
    preTarget
    firewallTarget
    creatorDir
    ;
  inherit (names)
    harvestedUnits
    canonicalName
    isHarvestedService
    mapUnitName
    ;
  inherit (directives)
    mapDirectives
    mapPulledInBy
    ;
  # The namespace's options (networking.namespaces.<nsName>).
  config = hostConfig.networking.namespaces.${nsName};
in
rec {
  # A namespace's pre-network units: the harvested services upstream orders
  # before network-pre.target, as host unit names (i.e. the firewall:
  # nftables, or firewall for iptables). Only the namespace's firewall target
  # names them.
  preNetworkUnits =
    map (u: mapUnitName "${u}.service") (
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
        # What it's ordered after: those creator units, and the namespace's
        # pre target, when it has any.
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
      lib.nameValuePair (lib.removeSuffix ".service" (mapUnitName "${u}.service")) (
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
          aliases = map mapUnitName svc.aliases;
          unitConfig =
            let
              copied = mapDirectives svc svc.unitConfig;
              withAdded = withAddedUnits copied;
            in
            copied
            // {
              After = withAdded "After" ([ (anchor nsName) ] ++ follow);
              BindsTo = withAdded "BindsTo" [ (anchor nsName) ];
              # Never starts a namespace that isn't being brought up.
              Requisite = withAdded "Requisite" (lib.optional (followed != [ ]) (preTarget nsName));
              # Stops and restarts with the creator unit.
              PartOf = withAdded "PartOf" followed;
              # Skipped, not failed, while a creator unit is down (creatorDir
              # in lib/namespaces.nix).
              ConditionPathExists =
                lib.toList (copied.ConditionPathExists or [ ]) ++ map (c: "/run/${creatorDir c}") followed;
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
                followed ++ map mapUnitName boundHarvested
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
      lib.nameValuePair (lib.removeSuffix ".target" (mapUnitName "${u}.target")) (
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
          aliases = map mapUnitName t.aliases;
          inherit (t) overrideStrategy;
        }
        // lib.genAttrs pulledInByOptions (mapPulledInBy t)
      )
    ) config.harvestedTargets;
}
