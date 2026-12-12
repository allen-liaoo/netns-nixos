# Configuration that evaluates but can't work inside a namespace, mostly
# because it relies on udev, which never sees interfaces in a namespace. Each
# reason becomes a warning. Plain functions, not a module.
{ lib }:
let
  harvest = import ./harvest.nix { inherit lib; };
in
{
  # The reasons namespace `n` (`ns`) of a host with `hostConfig` can't work
  # as configured.
  unsupportedOf =
    hostConfig: n: ns:
    let
      c = ns.eval.config.networking;
      # Interfaces that something creates inside this namespace.
      createdHere =
        lib.attrNames ns.veths
        ++ lib.concatLists (
          lib.mapAttrsToList (
            _: other: lib.mapAttrsToList (_: v: v.peer.name) (lib.filterAttrs (_: v: v.peer.namespace == n) other.veths)
          ) hostConfig.networking.namespaces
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
      # Interfaces moved in from root.
      movedIn =
        ns.interfaces
        ++ lib.attrNames (
          lib.filterAttrs (_: w: w.interfaceNamespace == n) hostConfig.networking.wireguard.interfaces
        );
      configured = lib.filter (i: i != "lo") (lib.attrNames c.interfaces);
      # Applied by udev .link files: on the host, before a NIC is moved, and
      # never to interfaces created inside a namespace.
      udevSettings = i: i.macAddress != null || i.mtu != null || i.wakeOnLan.enable;
      hostIfs = hostConfig.networking.interfaces;
    in
    map (
      i:
      "networking.interfaces.${i} is configured, but nothing creates it in the namespace. Add networking.namespaces.${n}.veths.${i}, or set virtual = true. (If networking.localCommands creates it, its address setup may still race.)"
    ) (lib.subtractLists (createdHere ++ movedIn) configured)
    ++ map (
      i:
      "networking.interfaces.${i}: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace."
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
      l: "systemd.network.links.${l} is applied by udev, which never sees interfaces inside a namespace."
    ) (harvest.userNetworkEntries ns.eval "links")
    ++ map (
      k: "systemd.network.${k} is read by systemd-networkd, which doesn't run in a namespace."
    ) (
      lib.concatMap (kind: map (e: "${kind}.${e}") (harvest.userNetworkEntries ns.eval kind)) [
        "netdevs"
        "networks"
      ]
    );
}
