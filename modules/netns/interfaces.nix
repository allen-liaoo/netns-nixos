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
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  veths = import ./lib/veths.nix { inherit lib; };
  inherit (namespaces)
    anchor
    preTarget
    firewallTarget
    moveUnit
    vethUnit
    ;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
  ip = "${pkgs.iproute2}/bin/ip";

  # How each end of a pair orders the pair's unit. An end in a namespace:
  # bound to the namespace, after its firewall target, before its addresses. An end on the host: before root's addresses.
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
          (firewallTarget e.namespace)
        ];
        before = [ (preTarget e.namespace) ];
        wantedBy = [ (preTarget e.namespace) ];
      };

  # A pair's unit, from its two ends (lib/veths.nix, endsOf).
  vethService =
    pair: es:
    let
      a = lib.elemAt es 0;
      b = lib.elemAt es 1;
      ipIn = e: if e.namespace == null then ip else "${ip} -n ${e.namespace}";
      netnsOf = e: lib.optionalString (e.namespace != null) " netns ${e.namespace}";
      where = e: if e.namespace == null then "host" else "netns ${e.namespace}";
      deps = o: lib.concatMap (e: (endDeps e).${o} or [ ]) es;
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

  # The kernel won't move a Wi-Fi interface by itself: it moves the
  # interface's phy (the radio), with every interface on it. Only Wi-Fi
  # interfaces have a phy80211 link in sysfs, and `iw dev <if> info` only
  # works for them. Phy names (phy0, ...) can change between boots, so the phy
  # is looked up when the unit runs: by name from root's sysfs going in, and
  # by index ("wiphy <n>") from inside the namespace going back.
  moveService =
    n: nic:
    let
      dev = "sys-subsystem-net-devices-${utils.escapeSystemdPath nic}.device";
      iw = "${pkgs.iw}/bin/iw";
      inNamespace = "${pkgs.util-linux}/bin/nsenter --net=${namespaces.nsPath n}";
      moveBack = pkgs.writeShellScript "${moveUnit n nic}-back" ''
        if info=$(${inNamespace} ${iw} dev ${nic} info 2>/dev/null); then
          phy=$(echo "$info" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*wiphy //p')
          ${inNamespace} ${iw} "phy#$phy" set netns 1
        else
          ${ip} -n ${n} link set dev ${nic} netns 1
        fi
      '';
    in
    lib.nameValuePair (moveUnit n nic) {
      description = "Move ${nic} into netns ${n}";
      # Not bindsTo/requires: the root .device unit goes away as
      # soon as the move succeeds.
      wants = [ dev ];
      bindsTo = [ (anchor n) ];
      # Interfaces appear after the firewall, before addresses.
      after = [
        dev
        (anchor n)
        (firewallTarget n)
      ];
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
        ExecStop = "-${moveBack}";
      };
      script = ''
        if ${ip} -n ${n} link show dev ${nic} >/dev/null 2>&1; then
          exit 0
        fi
        if [ -e /sys/class/net/${nic}/phy80211 ]; then
          ${iw} phy "$(cat /sys/class/net/${nic}/phy80211/name)" set netns name ${n}
        else
          ${ip} link set dev ${nic} netns ${n}
        fi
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
      [ (lib.mapAttrs' vethService (veths.activePairs config)) ]
      ++ lib.mapAttrsToList (n: ns: lib.listToAttrs (map (moveService n) ns.interfaces)) enabled
    );

    # Host ends' `config`. Namespace ends' go into the namespace's nested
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
          ]
          ++ lib.concatMap (
            key:
            let
              e = veths.describeEnd pair p key;
            in
            [
              {
                assertion = e.namespace == null || config.networking.namespaces ? ${e.namespace};
                message = "networking.veths.${pair}.${key}: \"${key}\" isn't declared in networking.namespaces. An end's attribute name is the namespace it's in, or `${veths.hostKey}` for the host. Declare the namespace, or fix the name.";
              }
              {
                assertion = validIfname e.name;
                message = "networking.veths.${pair}.${key}.interface: \"${e.name}\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace.${
                  lib.optionalString (p.${key}.interface == null) " It's the default name, ve-<pair>, so set a shorter `interface` or use a shorter pair name."
                }";
              }
            ]
          ) keys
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
          }: ${lib.concatMapStringsSep ", " (e: "${e.opt}.interface") clash}.";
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
