# The network interfaces this module creates in or moves into a namespace,
# since no upstream module can put an interface in another namespace:
#   - veth pairs (networking.veths),
#   - existing host interfaces, such as NICs, moved in
#     (networking.namespaces.<name>.interfaces).
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  units = import ./lib/units.nix { inherit lib; };
  veths = import ./lib/veths.nix { inherit lib; };
  inherit (units) anchor preTarget moveUnit vethUnit;

  enabled = units.enabledNamespaces config.networking.namespaces;
  ip = "${pkgs.iproute2}/bin/ip";
  # Interfaces appear after the namespace's pre-network units (i.e. the firewall).
  nsPreNetwork = m: units.preNetworkUnits m enabled.${m};

  # How each end of a pair orders the pair's unit. An end in a namespace:
  # bound to the namespace, after its pre-network units (i.e. the firewall),
  # before its addresses. An end on the host: before root's addresses.
  endDeps =
    e:
    if e.namespace == null then
      {
        before = [ "network-pre.target" ];
      }
    else
      {
        bindsTo = [ (anchor e.namespace) ];
        after = [
          (anchor e.namespace)
          "netns-${e.namespace}-sysctl.service"
        ]
        ++ nsPreNetwork e.namespace;
        before = [ (preTarget e.namespace) ];
        wantedBy = [ (preTarget e.namespace) ];
      };

  # A pair's unit, from its two ends (lib/veths.nix, endsOf).
  veth =
    pair: es:
    let
      a = lib.elemAt es 0;
      b = lib.elemAt es 1;
      ipIn = e: if e.namespace == null then ip else "${ip} -n ${e.namespace}";
      netnsOf = e: lib.optionalString (e.namespace != null) " netns ${e.namespace}";
      where = e: if e.namespace == null then "host" else "netns ${e.namespace}";
      # unique: a pair with both ends in one namespace names it once.
      deps = o: lib.unique (lib.concatMap (e: (endDeps e).${o} or [ ]) es);
    in
    lib.nameValuePair (vethUnit pair) {
      description = "veth ${a.name} (${where a}) <-> ${b.name} (${where b})";
      bindsTo = deps "bindsTo";
      after = deps "after";
      before = deps "before";
      wantedBy = deps "wantedBy";
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${ipIn a} link del dev ${a.name} 2>/dev/null || true
        ${ipIn b} link del dev ${b.name} 2>/dev/null || true
        ${ip} link add name ${a.name}${netnsOf a} type veth peer name ${b.name}${netnsOf b}
      '';
      preStop = "${ipIn a} link del dev ${a.name} || true";
    };

  move =
    n: nic:
    let
      dev = "sys-subsystem-net-devices-${utils.escapeSystemdPath nic}.device";
    in
    lib.nameValuePair (moveUnit n nic) {
      description = "Move ${nic} into netns ${n}";
      # Not bindsTo/requires: the root .device unit goes away as
      # soon as the move succeeds.
      wants = [ dev ];
      bindsTo = [ (anchor n) ];
      # Interfaces appear after the pre-network units (i.e. the firewall), before addresses.
      after = [
        dev
        (anchor n)
        "netns-${n}-sysctl.service"
      ]
      ++ nsPreNetwork n;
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
    };

  # The kernel's dev_valid_name: anything else evaluates, and then
  # `ip link add` fails at boot. 15 characters: IFNAMSIZ is 16, with the NUL.
  validIfname =
    name:
    name != ""
    && name != "."
    && name != ".."
    && lib.stringLength name <= 15
    && builtins.match ".*[/:[:space:]].*" name == null;

  moves = lib.concatLists (lib.mapAttrsToList (n: ns: map (nic: { inherit n nic; }) ns.interfaces) enabled);
  moved = map (m: m.nic) moves;

  ends = veths.ends config;
  where = ns: if ns == null then "on the host" else "in namespace ${ns}";
  # A pair's unit deletes an interface of each end's name before creating
  # the pair, so two pairs with the same end tear down each other's pair.
  endClaims = lib.groupBy (e: builtins.toJSON [ e.namespace e.name ]) ends;
in
{
  config = lib.mkIf (enabled != { }) {
    systemd.services = lib.mkMerge (
      [ (lib.mapAttrs' veth (veths.activePairs config)) ]
      ++ lib.mapAttrsToList (n: ns: lib.listToAttrs (map (move n) ns.interfaces)) enabled
    );

    # Host ends' `interface`. Namespace ends' go into the namespace's nested
    # evaluation (options.nix, eval).
    networking.interfaces = lib.mkMerge (veths.hostInterfaces config);

    # Root's dhcpcd mustn't grab a NIC in the window before it's moved.
    networking.dhcpcd.denyInterfaces = moved;

    assertions =
      lib.concatLists (
        lib.mapAttrsToList (
          pair: p:
          let
            keys = lib.attrNames p;
          in
          [
            {
              assertion = builtins.match "[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}" pair != null;
              message = "networking.veths.${pair}: \"${pair}\" isn't a valid pair name: letters, digits, \"_\" and \"-\", starting with a letter or digit, at most 64 characters.";
            }
            {
              assertion = lib.length keys == 2;
              message = "networking.veths.${pair}: a veth has exactly two ends, but this one has ${toString (lib.length keys)}${
                lib.optionalString (keys != [ ]) ": ${lib.concatStringsSep ", " keys}"
              }.";
            }
            {
              assertion = lib.length keys != 2 || lib.any (e: e.namespace != null) (lib.attrValues p);
              message = "networking.veths.${pair}: both ends are on the host. Set `namespace` on one of them.";
            }
          ]
          ++ lib.concatLists (
            lib.mapAttrsToList (key: e: [
              {
                assertion = e.namespace == null || config.networking.namespaces ? ${e.namespace};
                message = "networking.veths.${pair}.${key}.namespace: \"${toString e.namespace}\" isn't declared in networking.namespaces.";
              }
              {
                assertion = validIfname e.name;
                message = "networking.veths.${pair}.${key}.name: \"${e.name}\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace.";
              }
            ]) p
          )
        ) config.networking.veths
      )
      ++ lib.mapAttrsToList (
        _: es:
        let
          e = lib.head es;
        in
        {
          assertion = lib.length es == 1;
          message = "${e.name} ${where e.namespace} is an end of more than one veth: ${
            lib.concatMapStringsSep ", " (x: x.opt) es
          }.";
        }
      ) endClaims
      ++ map (nic: {
        assertion = lib.count (x: x == nic) moved == 1;
        message = "${nic} is moved into more than one namespace: ${
          lib.concatMapStringsSep ", " (m: m.n) (lib.filter (m: m.nic == nic) moves)
        }.";
      }) (lib.unique moved)
      # On the host, the move would take the veth end instead of the NIC; in
      # the namespace, the pair's unit would delete the NIC.
      ++ map (
        m:
        let
          clash = lib.filter (e: e.name == m.nic && (e.namespace == null || e.namespace == m.n)) ends;
        in
        {
          assertion = clash == [ ];
          message = "networking.namespaces.${m.n}.interfaces: ${m.nic} is moved in, but it's also the name of a veth end ${
            where (lib.head clash).namespace
          }: ${lib.concatMapStringsSep ", " (e: "${e.opt}.name") clash}.";
        }
      ) moves;

    # The kernel drops an interface's addresses and routes when it moves.
    warnings = map (
      m:
      "networking.namespaces.${m.n}.interfaces: ${m.nic} is moved into the namespace, but the host's networking.interfaces.${m.nic} has addresses, routes or DHCP, which the kernel drops on the move. Configure them in networking.namespaces.<n>.config.networking.interfaces.${m.nic}."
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
  };
}
