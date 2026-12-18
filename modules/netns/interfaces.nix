# The network interfaces this module creates in or moves into a namespace,
# since no upstream module can put an interface in another namespace:
#   - veth pairs (networking.namespaces.<name>.veths),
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
  inherit (units) anchor preTarget moveUnit;

  enabled = units.enabledNamespaces config.networking.namespaces;
  ip = "${pkgs.iproute2}/bin/ip";
  # Interfaces appear after the namespace's pre-network units (i.e. the firewall).
  nsPreNetwork = m: units.preNetworkUnits m enabled.${m};
  # The namespace a veth's peer end is created in, or null for the host.
  peerNsOf =
    veth:
    if veth.peer.namespace != null && enabled ? ${veth.peer.namespace} then veth.peer.namespace else null;

  veth =
    n: v: veth:
    let
      peerNs = peerNsOf veth;
      peerIp = if peerNs == null then ip else "${ip} -n ${peerNs}";
    in
    lib.nameValuePair "netns-${n}-veth-${v}" {
      description = "veth ${v} (netns ${n}) <-> ${veth.peer.name}";
      bindsTo = [ (anchor n) ] ++ lib.optional (peerNs != null) (anchor peerNs);
      # Interfaces appear after the pre-network units (i.e. the firewall), before addresses.
      after = [ (anchor n) "netns-${n}-sysctl.service" ] ++ nsPreNetwork n
        ++ lib.optionals (peerNs != null) ([ (anchor peerNs) ] ++ nsPreNetwork peerNs);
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

  # Every veth end, by the namespace it's created in (null: the host). Each
  # end's unit deletes an interface of that name before creating the pair,
  # so two declarations of one end, such as a pair declared from both of its
  # namespaces, tear down each other's pair.
  vethEnds = lib.concatLists (
    lib.mapAttrsToList (
      n: ns:
      lib.concatLists (
        lib.mapAttrsToList (v: veth: [
          {
            ns = n;
            name = v;
            opt = "networking.namespaces.${n}.veths.${v}";
          }
          {
            ns = peerNsOf veth;
            name = veth.peer.name;
            opt = "networking.namespaces.${n}.veths.${v}.peer.name";
          }
        ]) ns.veths
      )
    ) enabled
  );
  vethEndClaims = lib.groupBy (e: builtins.toJSON [ e.ns e.name ]) vethEnds;
in
{
  config = lib.mkIf (enabled != { }) {
    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        n: ns: lib.mapAttrs' (veth n) ns.veths // lib.listToAttrs (map (move n) ns.interfaces)
      ) enabled
    );

    # Root's dhcpcd mustn't grab a NIC in the window before it's moved.
    networking.dhcpcd.denyInterfaces = moved;

    assertions =
      lib.concatLists (
        lib.mapAttrsToList (
          n: ns:
          lib.mapAttrsToList (v: veth: {
            assertion = veth.peer.namespace == null || enabled ? ${veth.peer.namespace};
            message = "networking.namespaces.${n}.veths.${v}.peer.namespace is not declared.";
          }) ns.veths
        ) enabled
      )
      ++ lib.concatLists (
        lib.mapAttrsToList (
          n: ns:
          lib.concatLists (
            lib.mapAttrsToList (
              v: veth:
              map (x: {
                assertion = validIfname x.name;
                message = "networking.namespaces.${n}.${x.opt}: \"${x.name}\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace.";
              }) [
                { opt = "veths.${v}"; name = v; }
                { opt = "veths.${v}.peer.name"; name = veth.peer.name; }
              ]
            ) ns.veths
          )
        ) enabled
      )
      ++ lib.mapAttrsToList (
        _: es:
        let
          e = lib.head es;
        in
        {
          assertion = lib.length es == 1;
          message = "${e.name} ${
            if e.ns == null then "on the host" else "in namespace ${e.ns}"
          } is declared as a veth end more than once: ${
            lib.concatMapStringsSep ", " (x: x.opt) es
          }. Declare each veth pair only once, in one of its namespaces, and configure each end's addresses where the veth is declareed.";
        }
      ) vethEndClaims
      ++ map (nic: {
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
